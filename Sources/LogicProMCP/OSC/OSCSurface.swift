import Darwin
import Foundation

/// The last value Logic sent for one address, stamped with the receive sequence number so a
/// caller can tell an echo of its own write from a value cached before it.
struct OSCEcho: Equatable, Sendable {
    let sequence: UInt64
    let arguments: [OSCArgument]
    /// When it arrived: a reading older than the caller's staleness bound is not evidence.
    var receivedAt: Date = Date()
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
    func resourceValues(_ addresses: [String]) async -> [String: OSCEcho]?
    /// The first value for `address` received after `sequence`, or nil on timeout.
    func echo(_ address: String, after sequence: UInt64, timeoutMs: Int) async -> OSCEcho?
    func pause(milliseconds: Int) async
    /// Monotonic milliseconds on the clock `pause` and `echo` wait on; every deadline is read from it.
    func milliseconds() async -> Int
}

extension OSCSurfaceLink {
    func resourceValues(_ addresses: [String]) async -> [String: OSCEcho]? {
        let start = await sequence()
        var values: [String: OSCEcho] = [:]
        for address in addresses { values[address] = await latest(address) }
        guard await sequence() == start else { return nil }
        return values
    }

    func echo(_ address: String, after sequence: UInt64, timeoutMs: Int) async -> OSCEcho? {
        let deadline = await milliseconds() + timeoutMs
        while true {
            if let value = await latest(address), value.sequence > sequence { return value }
            if await milliseconds() >= deadline { return nil }
            await pause(milliseconds: 20)
        }
    }

    func pause(milliseconds: Int) async {
        try? await Task.sleep(nanoseconds: UInt64(milliseconds) * 1_000_000)
    }

    func milliseconds() async -> Int { Int(DispatchTime.now().uptimeNanoseconds / 1_000_000) }
}

/// A TouchOSC "LogicPad" surface over UDP.
///
/// How Logic binds it (facts measured by rosasynthesiz/logic-pro-mcp on Logic 12.3, see #1906):
/// - Logic browses Bonjour `_osc._udp` and binds a service whose NAME ends in `[iPad] (TouchOSC)`.
///   The record must be a proxy with a host name that is not this Mac's own, on the LAN address
///   (loopback is refused), hence `dns-sd -P`.
/// - Logic receives on UDP 7000. The first press (value 1.0) from the resolved host:port raises
///   "OSC app … wants to connect"; after Connect the device is persisted and re-binds silently.
/// - Withdrawing the Bonjour record while Logic has the device bound crashes Logic, so the advert
///   outlives this server while Logic runs; a supervisor shell ends it once neither this server
///   nor Logic is running, so no `dns-sd` is left behind (an orphan used to live until reboot).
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
    // For resource reads only. The page walker still needs the full change-only cache.
    private var resourceFloor: [String: UInt64] = [:]
    private var lastReceive: Date?
    private var reader: Thread?
    private var running = false
    private var advert: Process?
    /// Source ports of Logic's own socket to this surface, and when they were last looked up.
    private var logicPorts: Set<UInt16> = []
    private var logicPortsCheckedAt: Date?
    private let resolveLogicPorts: @Sendable (_ ip: String, _ port: UInt16) -> Set<UInt16>
    private let portRecheckInterval: TimeInterval

    /// Threat model (#1911 review): the echo cache is the evidence every State A rests on, so only
    /// Logic may write to it. Logic refuses a surface on loopback, so the socket must be on the LAN
    /// address, where any host or local process can send to it. A datagram is therefore accepted
    /// only from this Mac's LAN address AND from a source port that belongs to a socket Logic Pro
    /// itself holds connected to this surface (read from the socket table). Another process cannot
    /// send from that port while Logic holds it. Loopback is never trusted.
    init(port: UInt16 = UDPOSCSurface.configuredPort,
         resolveLogicPorts: @escaping @Sendable (_ ip: String, _ port: UInt16) -> Set<UInt16> = UDPOSCSurface.logicSourcePorts,
         portRecheckInterval: TimeInterval = 1) {
        self.port = port
        self.resolveLogicPorts = resolveLogicPorts
        self.portRecheckInterval = portRecheckInterval
    }

    static var configuredPort: UInt16 {
        ProcessInfo.processInfo.environment["LOGIC_MCP_OSC_PORT"].flatMap(UInt16.init) ?? defaultPort
    }

    /// Start-up runs `ipconfig`, `ps` and `dns-sd` and waits for them, so it runs on its own queue and
    /// never holds a Swift concurrency thread while it waits (#1911).
    private static let startQueue = DispatchQueue(label: "logic-pro-mcp.osc-start")

    func start() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Self.startQueue.async {
                do {
                    try self.startBlocking()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func startBlocking() throws {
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
        // Only the LAN address Logic was told about: no loopback, VPN or other interface.
        inet_pton(AF_INET, ip, &address.sin_addr)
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
        if let refusal = advertise(ip: ip) {
            close(fd)
            throw NSError(domain: "OSC", code: 3, userInfo: [NSLocalizedDescriptionKey: refusal])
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
    }

    func stop() async {
        let (fd, advert) = lock.withLock { () -> (Int32, Process?) in
            running = false
            lastReceive = nil
            cache.removeAll()
            resourceFloor.removeAll()
            logicPorts.removeAll()
            logicPortsCheckedAt = nil
            hostIP = nil
            let fd = socketFD
            socketFD = -1
            let advert = self.advert
            self.advert = nil
            return (fd, advert)
        }
        if fd >= 0 { close(fd) }
        // Logic crashes when a bound surface's Bonjour record disappears, so the advert this
        // process started is withdrawn now only while Logic is not running; otherwise its
        // supervisor shell withdraws it after Logic quits. `ps` is waited for off the pool.
        guard let advert, advert.isRunning else { return }
        if await BlockingWork.run({ !Self.logicIsRunning() }) { advert.terminate() }
    }

    func isConnected() async -> Bool {
        let (ip, last) = lock.withLock { (hostIP, lastReceive) }
        guard let ip, Self.localIPv4Addresses().contains(ip) else { return false }
        if let last, Date().timeIntervalSince(last) < Self.liveWindow { return true }
        // lsof is waited for off the cooperative pool (#1911 follow-up).
        let port = self.port
        return await BlockingWork.run { Self.logicHoldsSocket(ip: ip, port: port) }
    }

    func send(_ address: String, _ arguments: [OSCArgument]) async -> Bool {
        let (fd, ip) = lock.withLock { (socketFD, hostIP) }
        guard fd >= 0, let ip else { return false }
        let data = OSCCodec.encode(OSCMessage(address: address, arguments: arguments))
        var destination = sockaddr_in()
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = Self.logicReceivePort.bigEndian
        inet_pton(AF_INET, ip, &destination.sin_addr)
        Self.trace("T", OSCMessage(address: address, arguments: arguments))
        let sent = data.withUnsafeBytes { buffer in
            withUnsafePointer(to: &destination) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buffer.baseAddress, buffer.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return sent == data.count
    }

    /// Debug builds write every message with its time to the file LOGIC_MCP_OSC_TRACE names.
    private static func trace(_ direction: String, _ message: OSCMessage) {
        #if DEBUG
        guard let file = traceFile else { return }
        let values = message.arguments.map { $0.text ?? $0.number.map { String($0) } ?? "" }.joined(separator: " ")
        file.write(Data("\(DispatchTime.now().uptimeNanoseconds / 1_000_000) \(direction) \(message.address) \(values)\n".utf8))
        #endif
    }

    #if DEBUG
    private static let traceFile: FileHandle? = ProcessInfo.processInfo.environment["LOGIC_MCP_OSC_TRACE"].flatMap { path in
        FileManager.default.createFile(atPath: path, contents: nil) ? FileHandle(forWritingAtPath: path) : nil
    }
    #endif

    func sequence() async -> UInt64 { lock.withLock { receiveCount } }

    func latest(_ address: String) async -> OSCEcho? { lock.withLock { cache[address] } }

    /// One lock covers the entire snapshot, including when transport feedback arrives continuously.
    func resourceValues(_ addresses: [String]) async -> [String: OSCEcho]? {
        lock.withLock {
            var result: [String: OSCEcho] = [:]
            for address in addresses {
                guard let echo = cache[address], echo.sequence > (resourceFloor[address] ?? 0) else { continue }
                result[address] = echo
            }
            return result
        }
    }

    /// Retire only values from before this packet. The track number can follow the controls
    /// in the same bundle. A silent send level on the new strip proves nothing about it.
    private func retireStripValues(_ message: OSCMessage) {
        let address = message.address
        guard cache[address]?.arguments != message.stateArguments else { return }
        // The first half of a change invalidates the other half. A retired field
        // arriving second must not in turn invalidate the new first half.
        let replacing = (cache[address]?.sequence ?? 0) > (resourceFloor[address] ?? 0)
        if address.hasPrefix("/3/sendname"), let slot = Int(address.dropFirst("/3/sendname".count)),
           (1...OSCChannel.sendSlotCount).contains(slot) {
            resourceFloor["/3/sendval\(slot)"] = receiveCount
            resourceFloor["/3/sendlevel\(slot)"] = receiveCount
        } else if address == "/3/track#" || address == "/3/trackname" {
            if replacing {
                resourceFloor[address == "/3/track#" ? "/3/trackname" : "/3/track#"] = receiveCount
            }
            for key in OSCChannel.echoAddresses where key.hasPrefix("/3/") && key != "/3/track#" && key != "/3/trackname" {
                resourceFloor[key] = receiveCount
            }
        } else if address.hasPrefix("/1/track"), let digit = address.last, ("1"..."8").contains(String(digit)),
                  address == "/1/track#\(digit)" || address == "/1/trackname\(digit)" {
            if replacing {
                let partner = address.hasPrefix("/1/track#") ? "/1/trackname" : "/1/track#"
                resourceFloor[partner + String(digit)] = receiveCount
            }
            for prefix in ["/1/volume", "/1/select/1/", "/1/mute/1/", "/1/solo/1/"] {
                resourceFloor[prefix + String(digit)] = receiveCount
            }
        }
    }

    /// Only Logic on this Mac may feed the cache: every verified result is read from it, so a
    /// datagram from another host must not be able to forge a confirmation.
    func ingest(_ data: Data, from host: String, port sourcePort: UInt16) {
        guard isLogic(host: host, port: sourcePort), let messages = try? OSCCodec.decode(data) else { return }
        lock.withLock {
            lastReceive = Date()
            for message in messages { retireStripValues(message) }
            for message in messages {
                receiveCount += 1
                Self.trace("R", message)
                cache[message.address] = OSCEcho(sequence: receiveCount, arguments: message.stateArguments, receivedAt: Date())
            }
        }
    }

    private func isLogic(host: String, port sourcePort: UInt16) -> Bool {
        let (ip, known, checkedAt) = lock.withLock { (hostIP, logicPorts, logicPortsCheckedAt) }
        guard let ip, host == ip else { return false }
        if known.contains(sourcePort) { return true }
        // An unknown port is looked up at most once a second, so a flood cannot spawn lsof.
        // After a miss, the next datagram once the interval has passed looks again, so a socket
        // Logic opened later (a restart, a re-bind) is learned.
        if let checkedAt, Date().timeIntervalSince(checkedAt) < portRecheckInterval { return false }
        let ports = resolveLogicPorts(ip, port)
        lock.withLock {
            logicPorts = ports
            logicPortsCheckedAt = Date()
        }
        return ports.contains(sourcePort)
    }

    /// Test seam: the LAN address `start()` would have chosen.
    func adoptHostIP(_ ip: String) {
        lock.withLock { hostIP = ip }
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
            ingest(Data(buffer[0..<count]), from: String(cString: hostBuffer), port: UInt16(bigEndian: source.sin_port))
        }
    }

    // MARK: - Host facts

    /// Starts the Bonjour proxy record, or reuses one only when it advertises this port and
    /// address. A stale one is replaced while Logic is not running; while Logic runs it cannot be
    /// withdrawn safely, so start is refused with the reason.
    private func advertise(ip: String) -> String? {
        let wanted = "dns-sd -P \(Self.serviceName) \(Self.serviceType) local \(port) \(Self.proxyHost) \(ip)"
        let listing = (try? Self.run("/bin/ps", ["-axo", "pid=,command="])) ?? ""
        let existing = listing.split(separator: "\n").filter { $0.contains("dns-sd -P \(Self.serviceName) ") }
        let logicRunning = Self.logicIsRunning()
        // An advert left by an earlier server is adopted only while Logic runs (withdrawing it then
        // crashes Logic); otherwise it is replaced so the live one is always supervised by us.
        if logicRunning, existing.contains(where: { $0.hasSuffix(wanted) }) { return nil }
        if !existing.isEmpty {
            guard !logicRunning else {
                return "an earlier OSC advert names another port or address; quit Logic once so it can be replaced"
            }
            for line in existing {
                if let pid = Int32(line.trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "") { kill(pid, SIGTERM) }
            }
        }
        // dns-sd runs under a shell that ends it when this server and Logic are both gone, or on
        // SIGTERM from `stop()`. The shell's $0 is not "dns-sd", so the scan above never sees it.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", Self.advertSupervisor, "lpm-osc-advert",
                             "-P", Self.serviceName, Self.serviceType, "local", String(port), Self.proxyHost, ip]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return "dns-sd could not start: \(error.localizedDescription)" }
        lock.withLock { advert = process }
        return nil
    }

    /// Keeps `dns-sd "$@"` alive while its parent (this server) or Logic Pro is running, in either
    /// edition: matched by the app's path, because the process name differs (#1546).
    static let advertSupervisor = """
        server=$PPID
        /usr/bin/dns-sd "$@" & advert=$!
        trap 'kill $advert 2>/dev/null; exit 0' TERM INT HUP
        while kill -0 $advert 2>/dev/null && { kill -0 $server 2>/dev/null || /bin/ps -axo comm= | /usr/bin/grep -q "/Logic Pro[^/]*[.]app/Contents/MacOS/"; }; do
            sleep 2 & wait $!
        done
        kill $advert 2>/dev/null
        """

    static func logicIsRunning() -> Bool {
        let listing = (try? run("/bin/ps", ["-axo", "comm="])) ?? ""
        return listing.split(separator: "\n").contains { $0.contains("/Logic Pro") }
    }

    /// Local ports of UDP sockets Logic Pro holds connected to `ip:port`.
    @Sendable static func logicSourcePorts(ip: String, port: UInt16) -> Set<UInt16> {
        guard let output = try? run("/usr/sbin/lsof", ["-nP", "-iUDP@\(ip):\(port)"]) else { return [] }
        var ports: Set<UInt16> = []
        for line in output.split(separator: "\n") where line.hasPrefix("Logic") {
            // "... UDP 192.168.1.31:54101->192.168.1.31:9000"
            guard let pair = line.split(separator: " ").last(where: { $0.contains("->") }),
                  let local = pair.split(separator: "-").first,
                  let value = local.split(separator: ":").last.flatMap({ UInt16($0) }) else { continue }
            ports.insert(value)
        }
        return ports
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
