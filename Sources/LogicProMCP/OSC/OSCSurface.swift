import Darwin
import Foundation

/// The last value Logic sent for one address, stamped with the receive sequence number so a
/// caller can tell an echo of its own write from a value cached before it.
struct OSCEcho: Equatable, Sendable {
    let sequence: UInt64
    let arguments: [OSCArgument]
}

/// The link to Logic's OSC control-surface plug-in. The production link is `UDPOSCSurface`; tests
/// drive the channel through a scripted fake that plays Logic's side.
protocol OSCSurfaceLink: Sendable {
    func start() async throws
    func stop() async
    /// Logic has talked to this surface recently, or still holds a socket to it.
    func isConnected() async -> Bool
    func send(_ address: String, _ arguments: [OSCArgument]) async -> Bool
    /// Sequence number of the newest message received so far.
    func sequence() async -> UInt64
    func latest(_ address: String) async -> OSCEcho?
    /// The first value for `address` received after `sequence`, or nil on timeout.
    func echo(_ address: String, after sequence: UInt64, timeoutMs: Int) async -> OSCEcho?
    func pause(milliseconds: Int) async
}

extension OSCSurfaceLink {
    func echo(_ address: String, after sequence: UInt64, timeoutMs: Int) async -> OSCEcho? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1_000)
        while true {
            if let value = await latest(address), value.sequence > sequence { return value }
            if Date() >= deadline { return nil }
            await pause(milliseconds: 20)
        }
    }

    func pause(milliseconds: Int) async {
        try? await Task.sleep(nanoseconds: UInt64(milliseconds) * 1_000_000)
    }
}

/// A TouchOSC "LogicPad" surface over UDP.
///
/// How Logic binds it (facts measured by rosasynthesiz/logic-pro-mcp on Logic 12.3, see #1906):
/// - Logic browses Bonjour `_osc._udp` and binds a service whose NAME ends in `[iPad] (TouchOSC)`.
///   The record must be a proxy with a host name that is not this Mac's own, on the LAN address
///   (loopback is refused), hence `dns-sd -P`.
/// - Logic receives on UDP 7000. The first press (value 1.0) from the resolved host:port raises
///   "OSC app … wants to connect"; after Connect the device is persisted and re-binds silently.
/// - Withdrawing the Bonjour record while Logic has the device bound crashes Logic, so an
///   existing advert is adopted and never killed.
/// - Logic sends a value only when it changed since it last sent it to this device.
final class UDPOSCSurface: OSCSurfaceLink, @unchecked Sendable {
    static let serviceName = "LogicProMCP [iPad] (TouchOSC)"
    static let serviceType = "_osc._udp"
    static let proxyHost = "logicpromcp-osc.local"
    static let logicReceivePort: UInt16 = 7000
    static let defaultPort: UInt16 = 9000
    /// Logic only sends on change, so silence is normal; after this long we ask the socket table.
    static let liveWindow: TimeInterval = 90

    private let port: UInt16
    private let lock = NSLock()
    private var socketFD: Int32 = -1
    private var hostIP: String?
    private var cache: [String: OSCEcho] = [:]
    private var receiveCount: UInt64 = 0
    private var lastReceive: Date?
    private var reader: Thread?
    private var running = false

    init(port: UInt16 = UDPOSCSurface.configuredPort) {
        self.port = port
    }

    static var configuredPort: UInt16 {
        ProcessInfo.processInfo.environment["LOGIC_MCP_OSC_PORT"].flatMap(UInt16.init) ?? defaultPort
    }

    func start() async throws {
        if lock.withLock({ running }) { return }
        guard let ip = Self.lanIPv4() else {
            throw NSError(domain: "OSC", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "no LAN IPv4 address; Logic does not bind an OSC surface on loopback"])
        }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            close(fd)
            throw NSError(domain: "OSC", code: 2, userInfo: [NSLocalizedDescriptionKey:
                "UDP port \(port) is in use (set LOGIC_MCP_OSC_PORT)"])
        }
        lock.withLock {
            socketFD = fd
            hostIP = ip
            running = true
        }
        let thread = Thread { [weak self] in self?.receiveLoop(fd: fd) }
        thread.name = "LogicProMCP.OSC"
        lock.withLock { reader = thread }
        thread.start()
        advertise(ip: ip)
    }

    func stop() async {
        // The Bonjour advert stays up on purpose: Logic crashes when a bound device's record goes.
        let fd = lock.withLock { () -> Int32 in
            running = false
            let fd = socketFD
            socketFD = -1
            return fd
        }
        if fd >= 0 { close(fd) }
    }

    func isConnected() async -> Bool {
        let (ip, last) = lock.withLock { (hostIP, lastReceive) }
        guard let ip, Self.localIPv4Addresses().contains(ip) else { return false }
        if let last, Date().timeIntervalSince(last) < Self.liveWindow { return true }
        return Self.logicHoldsSocket(ip: ip, port: port)
    }

    func send(_ address: String, _ arguments: [OSCArgument]) async -> Bool {
        let (fd, ip) = lock.withLock { (socketFD, hostIP) }
        guard fd >= 0, let ip else { return false }
        let data = OSCCodec.encode(OSCMessage(address: address, arguments: arguments))
        var destination = sockaddr_in()
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = Self.logicReceivePort.bigEndian
        inet_pton(AF_INET, ip, &destination.sin_addr)
        let sent = data.withUnsafeBytes { buffer in
            withUnsafePointer(to: &destination) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buffer.baseAddress, buffer.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return sent == data.count
    }

    func sequence() async -> UInt64 { lock.withLock { receiveCount } }

    func latest(_ address: String) async -> OSCEcho? { lock.withLock { cache[address] } }

    /// Only Logic on this Mac may feed the cache: every verified result is read from it, so a
    /// datagram from another host must not be able to forge a confirmation.
    func ingest(_ data: Data, from host: String) {
        let trusted = lock.withLock { host == hostIP } || host.hasPrefix("127.")
        guard trusted, let messages = try? OSCCodec.decode(data) else { return }
        lock.withLock {
            lastReceive = Date()
            for message in messages {
                receiveCount += 1
                cache[message.address] = OSCEcho(sequence: receiveCount, arguments: message.arguments)
            }
        }
    }

    private func receiveLoop(fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while lock.withLock({ running && socketFD == fd }) {
            var source = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &source) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, buffer.count, 0, $0, &length)
                }
            }
            guard count > 0 else {
                if count < 0, errno != EAGAIN, errno != EWOULDBLOCK, errno != EINTR { return }
                continue
            }
            var hostBuffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            inet_ntop(AF_INET, &source.sin_addr, &hostBuffer, socklen_t(INET_ADDRSTRLEN))
            ingest(Data(buffer[0..<count]), from: String(cString: hostBuffer))
        }
    }

    // MARK: - Host facts

    private func advertise(ip: String) {
        let running = (try? Self.run("/bin/ps", ["-axo", "command="])) ?? ""
        guard !running.contains("dns-sd -P \(Self.serviceName) ") else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/dns-sd")
        process.arguments = ["-P", Self.serviceName, Self.serviceType, "local", String(port), Self.proxyHost, ip]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
    }

    /// Physical interfaces first: a VPN's tunnel address would be advertised to Logic, which
    /// would then never reach us.
    static func lanIPv4() -> String? {
        for device in ["en0", "en1", "en2", "en3", "en4"] {
            if let ip = try? run("/usr/sbin/ipconfig", ["getifaddr", device])
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !ip.isEmpty, !ip.hasPrefix("127.") {
                return ip
            }
        }
        return nil
    }

    static func localIPv4Addresses() -> Set<String> {
        var result: Set<String> = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return result }
        defer { freeifaddrs(list) }
        var cursor = list
        while let entry = cursor?.pointee {
            if let address = entry.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    if !ip.hasPrefix("127.") { result.insert(ip) }
                }
            }
            cursor = entry.ifa_next
        }
        return result
    }

    /// Once bound, Logic keeps a UDP socket connected to our ip:port.
    static func logicHoldsSocket(ip: String, port: UInt16) -> Bool {
        guard let output = try? run("/usr/sbin/lsof", ["-nP", "-iUDP@\(ip):\(port)"]) else { return false }
        return output.split(separator: "\n").contains { $0.contains("->") && $0.hasSuffix(":\(port)") }
    }

    private static func run(_ path: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
