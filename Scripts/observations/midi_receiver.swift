// Compile with swiftc. Report each packet separately, including packets coalesced in one callback.
import CoreMIDI
import Foundation

final class Capture: @unchecked Sendable {
    private let lock = NSLock()
    private var packets: [[UInt8]] = []

    func append(_ list: UnsafePointer<MIDIPacketList>) {
        lock.lock()
        defer { lock.unlock() }
        let offset = MemoryLayout<MIDIPacketList>.offset(of: \.packet)!
        var packet = UnsafeRawPointer(list).advanced(by: offset).assumingMemoryBound(to: MIDIPacket.self)
        for _ in 0..<list.pointee.numPackets {
            let bytes = UnsafeRawPointer(packet).advanced(by: MemoryLayout<MIDIPacket>.offset(of: \.data)!)
            packets.append(Array(UnsafeRawBufferPointer(start: bytes, count: Int(packet.pointee.length))))
            packet = UnsafePointer(MIDIPacketNext(packet))
        }
    }

    func take() -> [[UInt8]] {
        lock.lock()
        defer { packets.removeAll(); lock.unlock() }
        return packets
    }
}

func run() throws {
    var client = MIDIClientRef()
    var port = MIDIPortRef()
    let capture = Capture()
    guard MIDIClientCreateWithBlock("Boundary receiver" as CFString, &client, nil) == noErr else { exit(1) }
    defer { MIDIClientDispose(client) }
    let sources = (0..<MIDIGetNumberOfSources()).map { MIDIGetSource($0) }.filter { endpoint in
        var name: Unmanaged<CFString>?
        guard MIDIObjectGetStringProperty(endpoint, kMIDIPropertyName, &name) == noErr else { return false }
        return name?.takeRetainedValue() as String? == "LogicProMCP-MIDI-Internal"
    }
    guard sources.count == 1,
          MIDIInputPortCreateWithBlock(client, "Receiver" as CFString, &port, { list, _ in
              capture.append(list)
          }) == noErr else { exit(2) }
    defer { MIDIPortDispose(port) }
    guard MIDIPortConnectSource(port, sources[0], nil) == noErr else { exit(3) }
    defer { MIDIPortDisconnectSource(port, sources[0]) }
    print("ready")
    fflush(stdout)
    while readLine() != nil {
        print(String(decoding: try JSONEncoder().encode(capture.take()), as: UTF8.self))
        fflush(stdout)
    }
}

try run()
