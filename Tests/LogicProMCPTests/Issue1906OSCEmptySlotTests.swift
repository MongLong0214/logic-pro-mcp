import Foundation
import Testing
@testable import LogicProMCP

/// Answers with the messages Logic 13.0 sent the LogicTouch surface on 2026-12-20 (project
/// QualFixtureR11: track 3 "Deluxe Classic" has no inserts, track 4 "Studio Grand" has Channel EQ
/// (bypassed), Compressor and ChromaVerb), delivered through the production receive path.
/// Only the answer to a bypass press is not a capture: no build had reached that press.
private actor CapturedSurface: OSCSurfaceLink {
    private let surface = UDPOSCSurface(port: 9000, resolveLogicPorts: { _, _ in [58837] })
    private var sent: [String] = []
    private var shown = false

    init() { surface.adoptHostIP("192.0.2.1") }

    /// The blanks Logic sends while the surface connects, before it shows any track.
    static let connect: [OSCMessage] = (1...12).flatMap {
        [OSCMessage(address: "/3/insertname\($0)", arguments: [.string("")]),
         OSCMessage(address: "/3/insertbypass/\($0)/1", arguments: [.float(0)])]
    }
    /// The answer to the first `/3`.
    static let trackThree: [OSCMessage] = texts(["/3/track#": "3", "/3/trackname": "Deluxe Classic",
                                                 "/3/pluginname": "--", "/3/page#": "1"])
        + (1...12).map { OSCMessage(address: "/3/insertname\($0)", arguments: [.string("--")]) }
        + (1...5).map { OSCMessage(address: "/3/sendname\($0)", arguments: [.string("--")]) }
        + (1...16).map { OSCMessage(address: "/3/parname\($0)", arguments: [.string("-")]) }
    /// The answer to `/3/track+`: Logic resends only what changed, so slots 4…12 stay "--".
    static let stepToFour: [OSCMessage] = texts([
        "/3/track#": "4", "/3/trackname": "Studio Grand", "/3/pluginname": "*Channel EQ (s/s)",
        "/3/insertname1": "*Channel EQ", "/3/insertname2": "Compressor", "/3/insertname3": "ChromaVerb",
    ]) + [OSCMessage(address: "/3/insertbypass/10/1", arguments: [.float(1)]),
          OSCMessage(address: "/3/insertbypass/11/1", arguments: [.float(1)])]
    /// The answer to `/3/track-`.
    static let stepToThree: [OSCMessage] = texts([
        "/3/track#": "3", "/3/trackname": "Deluxe Classic", "/3/pluginname": "--",
        "/3/insertname1": "--", "/3/insertname2": "--", "/3/insertname3": "--",
    ]) + [OSCMessage(address: "/3/insertbypass/10/1", arguments: [.float(0)]),
          OSCMessage(address: "/3/insertbypass/11/1", arguments: [.float(0)])]

    private static func texts(_ values: [String: String]) -> [OSCMessage] {
        values.sorted { $0.key < $1.key }.map { OSCMessage(address: $0.key, arguments: [.string($0.value)]) }
    }

    private func receive(_ messages: [OSCMessage]) {
        for message in messages { surface.ingest(OSCCodec.encode(message), from: "192.0.2.1", port: 58837) }
    }

    func bypassPresses() -> [String] { sent.filter { $0.hasPrefix("/3/insertbypass/") } }

    func start() async throws {}
    func stop() async {}
    func isConnected() async -> Bool { true }
    func sequence() async -> UInt64 { await surface.sequence() }
    func latest(_ address: String) async -> OSCEcho? { await surface.latest(address) }
    func pause(milliseconds: Int) async { await Task.yield() }

    func send(_ address: String, _ arguments: [OSCArgument]) async -> Bool {
        sent.append(address)
        switch address {
        case "/3" where !shown:
            shown = true
            receive(Self.connect + Self.trackThree)
        case "/3/track+": receive(Self.stepToFour)
        case "/3/track-": receive(Self.stepToThree)
        case "/3/insertbypass/11/1":
            receive([OSCMessage(address: address, arguments: [.float(0)]),
                     OSCMessage(address: "/3/insertname2", arguments: [.string("*Compressor")])])
        default: break
        }
        return true
    }
}

private func makeChannel(_ link: CapturedSurface, strip: [Int: String] = [:]) -> OSCChannel {
    OSCChannel(link: link, host: OSCChannel.Host(
        enabled: { true },
        trackNames: { [0: "Audio 1", 1: "Audio 2", 2: "Deluxe Classic", 3: "Studio Grand"] },
        boundStrip: { (name: "Studio Grand", inserts: strip) },
        frontDocumentPath: { "/tmp/issue1906-empty.logicx" },
        enable: {},
        pageSettleMs: 0,
        echoTimeoutMs: 40
    ))
}

private func envelope(_ result: ChannelResult) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any] ?? [:]
}

@Suite("#1906 — Logic's placeholder for an empty slot is an empty slot")
struct Issue1906OSCEmptySlotTests {
    @Test("bypass reaches its OSC press on a strip with empty slots")
    func bypassReachesItsWrite() async {
        let link = CapturedSurface()
        let result = await makeChannel(link, strip: [0: "Channel EQ", 1: "Compressor", 2: "ChromaVerb"])
            .execute(operation: "plugin.set_bypass_verified", params: ["slot": "1", "bypassed": "true"])
        #expect(result.isSuccess, "\(result.message)")
        #expect(envelope(result)["state"] as? String == "A")
        #expect(await link.bypassPresses() == ["/3/insertbypass/11/1"])
    }

    @Test("a strip whose inserts really differ is still refused before any press", arguments: [
        [0: "Channel EQ", 1: "Compressor", 2: "ChromaVerb", 3: "Limiter"],
        [0: "Channel EQ", 1: "Compressor"],
        [0: "Channel EQ", 1: "Gain", 2: "ChromaVerb"],
    ])
    func mismatchingStripIsRefused(_ strip: [Int: String]) async {
        let link = CapturedSurface()
        let result = await makeChannel(link, strip: strip)
            .execute(operation: "plugin.set_bypass_verified", params: ["slot": "1", "bypassed": "true"])
        #expect(!result.isSuccess)
        #expect(result.message.contains("differ from the Mixer strip's"), "\(result.message)")
        #expect(await link.bypassPresses().isEmpty)
    }

    @Test("the inventory lists exactly the occupied slots")
    func inventoryListsOccupiedSlots() async throws {
        let result = await makeChannel(CapturedSurface()).execute(operation: "plugin.get_inventory", params: ["track": "3"])
        #expect(result.isSuccess, "\(result.message)")
        let plugins = try #require(envelope(result)["plugins"] as? [[String: Any]])
        #expect(plugins.count == 12)
        let occupied = plugins.filter { $0["read_status"] as? String == "occupied_readable" }
        #expect(occupied.map { $0["insert"] as? Int } == [0, 1, 2])
        #expect(occupied.map { $0["name"] as? String } == ["Channel EQ", "Compressor", "ChromaVerb"])
        let bypassedInserts = try occupied.filter { try #require($0["bypassed"] as? Bool) }.map { $0["insert"] as? Int }
        #expect(bypassedInserts == [0])
        #expect(plugins.dropFirst(3).allSatisfy { $0["read_status"] as? String == "empty" })
    }

    @Test("a track without inserts has an empty inventory")
    func inventoryOfAnEmptyTrack() async throws {
        let result = await makeChannel(CapturedSurface()).execute(operation: "plugin.get_inventory", params: ["track": "2"])
        #expect(result.isSuccess, "\(result.message)")
        let plugins = try #require(envelope(result)["plugins"] as? [[String: Any]])
        #expect(plugins.map { $0["read_status"] as? String } == Array(repeating: "empty", count: 12))
    }

    @Test("only the captured placeholders are folded, each on its own addresses", arguments: [
        ("/3/insertname4", "--", ""), ("/3/pluginname", "--", ""), ("/3/sendname1", "--", ""), ("/2/sendname1", "--", ""),
        ("/3/parname16", "-", ""), ("/3/insertname1", "*Channel EQ", "*Channel EQ"), ("/3/insertname1", "-", "-"),
        ("/3/parname1", "--", "--"), ("/3/trackname", "--", "--"), ("/1/trackname1", "-", "-"), ("/3/value9", "-", "-"),
    ])
    func placeholders(_ address: String, _ text: String, _ state: String) {
        #expect(OSCMessage(address: address, arguments: [.string(text)]).stateArguments == [.string(state)])
    }
}
