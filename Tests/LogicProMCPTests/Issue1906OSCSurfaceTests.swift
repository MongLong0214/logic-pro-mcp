import Foundation
import Testing
@testable import LogicProMCP

/// Plays Logic's side of the TouchOSC surface: page pushes, per-address de-duplication, a track
/// selection the surface steps, insert bypass toggles and one Channel EQ control (Peak 1
/// frequency, 20 Hz × 1000^norm, shown as whole Hz).
private actor FakeLogicSurface: OSCSurfaceLink {
    var tracks: [String]
    var selected: Int
    var inserts: [[String]]
    var bypassed: [[Bool]]
    var eqNorm: [Double]
    var echoes = true
    var sent: [String] = []
    private var lastSent: [String: [OSCArgument]] = [:]
    private var cache: [String: OSCEcho] = [:]
    private var seq: UInt64 = 0
    private var page = 1

    init(tracks: [String], selected: Int, inserts: [[String]], eqNorm: Double = 0.5) {
        self.tracks = tracks
        self.selected = selected
        self.inserts = inserts.map { $0 + Array(repeating: "", count: 12 - $0.count) }
        self.bypassed = tracks.map { _ in Array(repeating: false, count: 12) }
        self.eqNorm = tracks.map { _ in eqNorm }
    }

    static func hz(_ norm: Double) -> String { String(Int((20 * pow(1000, norm)).rounded())) }

    func setEchoes(_ on: Bool) { echoes = on }
    func headerNames() -> [Int: String] { Dictionary(uniqueKeysWithValues: tracks.enumerated().map { ($0, $1) }) }
    func selectedTrack() -> Int { selected }
    func norm(of track: Int) -> Double { eqNorm[track] }
    func isBypassed(track: Int, slot: Int) -> Bool { bypassed[track][slot] }
    func bypassStates(of name: String) -> [Int: Bool]? {
        tracks.firstIndex(of: name).map { Dictionary(uniqueKeysWithValues: bypassed[$0].enumerated().map { ($0, $1) }) }
    }
    func controlSends() -> [String] { sent.filter { $0.hasPrefix("/4/lo") || $0.contains("insertbypass") } }

    private func emit(_ address: String, _ arguments: [OSCArgument]) {
        guard lastSent[address] != arguments else { return }
        lastSent[address] = arguments
        seq += 1
        cache[address] = OSCEcho(sequence: seq, arguments: arguments)
    }

    private func push() {
        switch page {
        case 3:
            emit("/3/trackname", [.string(tracks[selected])])
            emit("/3/track#", [.string(String(selected + 1))])
            for slot in 0..<12 {
                let name = inserts[selected][slot]
                emit("/3/insertname\(slot + 1)", [.string(bypassed[selected][slot] && !name.isEmpty ? "*" + name : name)])
                emit(OSCChannel.insertBypassAddress(slot: slot), [.float(bypassed[selected][slot] ? 0 : 1)])
            }
        case 4:
            emit("/4/trackname", [.string(tracks[selected])])
            emit("/4/lofrq", [.float(Float(eqNorm[selected]))])
            emit("/4/lofrqval", [.string(Self.hz(eqNorm[selected]))])
        default:
            break
        }
    }

    func start() async throws {}
    func stop() async {}
    private var offlineChecks = 0
    func delayConnection(_ checks: Int) { offlineChecks = checks }
    func isConnected() async -> Bool {
        guard offlineChecks > 0 else { return true }
        offlineChecks -= 1
        return false
    }
    func sequence() async -> UInt64 { seq }
    func latest(_ address: String) async -> OSCEcho? { cache[address] }
    func pause(milliseconds: Int) async { await Task.yield() }

    func send(_ address: String, _ arguments: [OSCArgument]) async -> Bool {
        sent.append(address)
        guard echoes else { return true }
        switch address {
        case "/2", "/3", "/4": page = Int(address.dropFirst()) ?? page
        case "/3/track+", "/4/track+": selected = min(tracks.count - 1, selected + 1)
        case "/3/track-", "/4/track-": selected = max(0, selected - 1)
        case "/4/lofrq": eqNorm[selected] = arguments.first?.number ?? eqNorm[selected]
        default:
            if address.hasPrefix("/3/insertbypass/"), let column = Int(address.split(separator: "/")[2]) {
                bypassed[selected][12 - column].toggle()
            }
        }
        push()
        return true
    }
}

private let projectPath = "/tmp/issue1906-osc.logicx"

private func makeChannel(_ fake: FakeLogicSurface, readyMs: Int = 0, strip: (name: String, inserts: [Int: String])? = nil) -> OSCChannel {
    OSCChannel(link: fake, host: OSCChannel.Host(
        enabled: { true },
        trackNames: { await fake.headerNames() },
        boundStrip: { strip },
        boundBypass: { if let strip { await fake.bypassStates(of: strip.name) } else { nil } },
        frontDocumentPath: { projectPath },
        enable: {},
        pageSettleMs: 0,
        echoTimeoutMs: 40, surfaceReadyMs: readyMs
    ))
}

private func eqParams(track: Int, value: Double, unit: String = "Hz") -> [String: String] {
    ["track": String(track), "insert": "0", "band": "Peak 1", "parameter": "Frequency", "value": String(value),
     "unit": unit, "mode": "duplicate_applyback", "project_expected_path": projectPath]
}

private func envelope(_ result: ChannelResult) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any] ?? [:]
}

@Suite("#1906 Phase 2 — OSC surface")
struct Issue1906OSCSurfaceTests {
    @Test("OSC messages and bundles round-trip; Logic's display strings parse in base units")
    func codec() throws {
        let message = OSCMessage(address: "/4/lofrq", arguments: [.float(0.25), .int(-3), .string("Peak"), .bool(true)])
        #expect(try OSCCodec.decode(OSCCodec.encode(message)) == [message])
        var bundle = Data("#bundle".utf8) + Data([0]) + Data(count: 8)
        for inner in [OSCMessage(address: "/1/play", arguments: [.float(1)]), OSCMessage(address: "/3/trackname", arguments: [.string("Bass")])] {
            let encoded = OSCCodec.encode(inner)
            withUnsafeBytes(of: UInt32(encoded.count).bigEndian) { bundle.append(contentsOf: $0) }
            bundle.append(encoded)
        }
        #expect(try OSCCodec.decode(bundle).map(\.address) == ["/1/play", "/3/trackname"])
        #expect(throws: OSCCodecError.self) { try OSCCodec.decode(Data("/x\0\0,q\0\0".utf8)) }
        #expect(OSCDisplayValue.number("1.20k") == 1_200)
        #expect(OSCDisplayValue.number("2.500sec") == 2_500)
        #expect(OSCDisplayValue.number("-3.5 dB") == -3.5)
        #expect(OSCDisplayValue.number("-∞") == -.infinity)
        #expect(OSCDisplayValue.number("Off") == nil)
    }

    @Test("Channel EQ addresses carry Logic's quirks: gain is band-1, Peak 1's Q is lowq")
    func eqAddresses() {
        #expect(OSCChannel.eqAddresses(band: "Peak 1", parameter: "Q")! == ("/4/lowq", "/4/loqval"))
        #expect(OSCChannel.eqAddresses(band: "Peak 2", parameter: "Gain")! == ("/4/gain/3", "/4/lomidgainval"))
        #expect(OSCChannel.eqAddresses(band: "High Cut", parameter: "Frequency")! == ("/4/lpffrq", "/4/lpffrqval"))
        #expect(OSCChannel.eqAddresses(band: "Low Cut", parameter: "Gain") == nil)
        #expect(OSCChannel.insertBypassAddress(slot: 0) == "/3/insertbypass/12/1")
    }

    @Test("an EQ band write selects the proved track and reports the value Logic echoed")
    func eqBandReachesEchoedValue() async {
        let fake = FakeLogicSurface(tracks: ["Drums", "Bass", "Keys"], selected: 0,
                                    inserts: [["Compressor"], ["Channel EQ", "Compressor"], []])
        let result = await makeChannel(fake).execute(operation: "plugin.set_eq_band_verified", params: eqParams(track: 1, value: 250))
        let json = envelope(result)
        #expect(result.isSuccess, "\(result.message)")
        #expect(json["state"] as? String == "A")
        #expect(json["observed_display"] as? String == "250")
        #expect(json["verify_source"] as? String == "osc_echo")
        #expect(await fake.selectedTrack() == 1)
        #expect(FakeLogicSurface.hz(await fake.norm(of: 1)) == "250")
        #expect(await fake.norm(of: 0) == 0.5, "another track's EQ was touched")
    }

    @Test("a value Logic cannot show exactly is a mismatch, restored, and never State A")
    func eqBandMismatchRestores() async throws {
        let fake = FakeLogicSurface(tracks: ["Bass"], selected: 0, inserts: [["Channel EQ"]])
        let result = await makeChannel(fake).execute(operation: "plugin.set_eq_band_verified", params: eqParams(track: 0, value: 250.5))
        let json = envelope(result)
        #expect(!result.isSuccess)
        #expect(json["error"] as? String == "readback_mismatch")
        #expect(try #require(json["write_attempted"] as? Bool))
        #expect(try #require(json["restored"] as? Bool))
        #expect(await fake.norm(of: 0) == 0.5)
    }

    @Test("writes Logic never echoes are never reported as done")
    func noEchoNoSuccess() async {
        let fake = FakeLogicSurface(tracks: ["Bass"], selected: 0, inserts: [["Channel EQ"]])
        let channel = makeChannel(fake)
        // Prime the page while Logic still answers, then go deaf.
        _ = await channel.execute(operation: "plugin.set_eq_band_verified", params: eqParams(track: 0, value: 632))
        await fake.setEchoes(false)
        let result = await channel.execute(operation: "plugin.set_eq_band_verified", params: eqParams(track: 0, value: 400))
        #expect(!result.isSuccess)
        #expect(envelope(result)["state"] as? String == "C")
    }

    @Test("nothing is sent when the target cannot be proved", arguments: [
        ("duplicate track name", ["Bass", "Bass"], [["Channel EQ"], ["Channel EQ"]], eqParams(track: 1, value: 250)),
        ("insert is not Channel EQ", ["Bass"], [["Compressor", "Channel EQ"]], eqParams(track: 0, value: 250)),
        ("two Channel EQs", ["Bass"], [["Channel EQ", "Channel EQ"]], eqParams(track: 0, value: 250)),
        ("raw AX unit", ["Bass"], [["Channel EQ"]], eqParams(track: 0, value: 250, unit: "raw_ax_value")),
        ("track out of range", ["Bass"], [["Channel EQ"]], eqParams(track: 4, value: 250)),
    ])
    func unprovableTargetSendsNothing(_ name: String, _ tracks: [String], _ inserts: [[String]], _ params: [String: String]) async throws {
        let fake = FakeLogicSurface(tracks: tracks, selected: 0, inserts: inserts)
        let result = await makeChannel(fake).execute(operation: "plugin.set_eq_band_verified", params: params)
        let json = envelope(result)
        #expect(json["error"] as? String == "surface_not_applicable", "\(name)")
        let attempted = try #require(json["write_attempted"] as? Bool, "\(name)")
        #expect(!attempted, "\(name)")
        #expect(result.isNotSent, "\(name): must fall back to Accessibility")
        #expect(await fake.controlSends().isEmpty, "\(name)")
        #expect(await fake.selectedTrack() == 0, "\(name): the selection was not walked back")
    }

    @Test("a wrong project or a stale expected name is refused before any send")
    func projectAndNameGate() async {
        let fake = FakeLogicSurface(tracks: ["Bass"], selected: 0, inserts: [["Channel EQ"]])
        var params = eqParams(track: 0, value: 250)
        params["project_expected_path"] = "/tmp/other.logicx"
        let wrongProject = await makeChannel(fake).execute(operation: "plugin.set_eq_band_verified", params: params)
        params = eqParams(track: 0, value: 250)
        params["expected_track_name"] = "Keys"
        let staleName = await makeChannel(fake).execute(operation: "plugin.set_eq_band_verified", params: params)
        #expect(envelope(wrongProject)["error"] as? String == "surface_not_applicable")
        #expect(envelope(staleName)["error"] as? String == "surface_not_applicable")
        let sends = await fake.controlSends()
        #expect(sends.isEmpty)
    }

    @Test("a plug-in parameter without an OSC-readable unit stays on Accessibility")
    func parameterWithoutDisplayUnit() async {
        let fake = FakeLogicSurface(tracks: ["Bass"], selected: 0, inserts: [["Compressor"]])
        let result = await makeChannel(fake).execute(operation: "plugin.set_param_verified", params: [
            "track": "0", "insert": "0", "plugin": "Compressor", "param": "threshold", "value": "60",
            "unit": "normalized", "mode": "duplicate_applyback", "project_expected_path": projectPath,
        ])
        #expect(envelope(result)["error"] as? String == "surface_not_applicable")
        #expect(await fake.sent.isEmpty)
    }

    @Test("insert bypass is proved slot-for-slot against the Mixer strip and read from the echo")
    func bypassToggles() async throws {
        let fake = FakeLogicSurface(tracks: ["Drums", "Bass"], selected: 0,
                                    inserts: [["Gain"], ["Channel EQ", "Compressor"]])
        let channel = makeChannel(fake, strip: ("Bass", [0: "Channel EQ", 1: "Compressor"]))
        let result = await channel.execute(operation: "plugin.set_bypass_verified", params: ["slot": "1", "bypassed": "true"])
        #expect(result.isSuccess, "\(result.message)")
        #expect(envelope(result)["state"] as? String == "A")
        #expect(await fake.isBypassed(track: 1, slot: 1))
        #expect(await !fake.isBypassed(track: 1, slot: 0))
        let presses = await fake.controlSends().count
        let again = await channel.execute(operation: "plugin.set_bypass_verified", params: ["slot": "1", "bypassed": "true"])
        // Already bypassed: a no-op only from a state Logic sent during this call, else a refusal.
        // Either way, no second press.
        // The neighbour's slot differs, so the step back makes Logic resend it: a fresh no-op.
        #expect(again.isSuccess, "\(again.message)")
        let noOp = try #require(envelope(again)["no_op"] as? Bool)
        #expect(noOp)
        #expect(await fake.controlSends().count == presses)
        #expect(await fake.isBypassed(track: 1, slot: 1))
    }

    @Test("insert bypass refuses when the surface's inserts differ from the Mixer strip's")
    func bypassRefusesOnInsertDrift() async {
        let fake = FakeLogicSurface(tracks: ["Bass"], selected: 0, inserts: [["Channel EQ", "Compressor"]])
        let channel = makeChannel(fake, strip: ("Bass", [0: "Compressor", 1: "Channel EQ"]))
        let result = await channel.execute(operation: "plugin.set_bypass_verified", params: ["slot": "0", "bypassed": "true"])
        #expect(envelope(result)["error"] as? String == "surface_not_applicable")
        #expect(await fake.controlSends().isEmpty)
    }

    @Test("only Logic's own socket on the LAN address reaches the echo cache; loopback never does")
    func untrustedSourceIgnored() async {
        let surface = UDPOSCSurface(port: 9000, resolveLogicPorts: { _, _ in [54101] })
        surface.adoptHostIP("192.0.2.1")
        let packet = OSCCodec.encode(OSCMessage(address: "/4/lofrqval", arguments: [.string("250")]))
        surface.ingest(packet, from: "192.0.2.7", port: 54101)   // another host
        surface.ingest(packet, from: "127.0.0.1", port: 54101)   // any local process
        surface.ingest(packet, from: "192.0.2.1", port: 50000)   // this Mac, not Logic's socket
        #expect(await surface.latest("/4/lofrqval") == nil)
        surface.ingest(packet, from: "192.0.2.1", port: 54101)   // Logic
        #expect(await surface.latest("/4/lofrqval")?.arguments == [.string("250")])
    }

    @Test("router: an OSC refusal leaves the Accessibility answer verbatim")
    func routerKeepsAccessibilityEnvelope() async {
        let axRefusal = HonestContract.encodeV2StateC(error: .readbackMismatch, extras: ["operation": "logic_plugins.set_eq_band_verified", "write_attempted": true])
        let oscRefusal = HonestContract.encodeStateC(error: .surfaceNotApplicable, hint: "unproved", extras: ["write_attempted": false])
        let router = ChannelRouter()
        await router.register(MockChannel(id: .osc, notSent: oscRefusal))
        await router.register(MockChannel(id: .accessibility, failWith: axRefusal))
        let result = await router.route(operation: "plugin.set_eq_band_verified", params: [:])
        #expect(result.message == axRefusal)
    }

    @Test("router: OSC State A answers without touching Accessibility; unset-up OSC is skipped")
    func routerPrefersOSC() async {
        let stateA = HonestContract.encodeV2StateA(extras: ["write_source": "osc_surface"])
        let ax = MockChannel(id: .accessibility, successEnvelope: HonestContract.encodeV2StateA(extras: ["write_source": "ax"]))
        let router = ChannelRouter()
        await router.register(MockChannel(id: .osc, successEnvelope: stateA))
        await router.register(ax)
        #expect(await router.route(operation: "plugin.set_eq_band_verified", params: [:]).message == stateA)
        #expect(await ax.executedOps.isEmpty)

        let fallbackRouter = ChannelRouter()
        await fallbackRouter.register(OSCChannel(link: FakeLogicSurface(tracks: [], selected: 0, inserts: []),
                                                 host: .init(enabled: { false }, trackNames: { nil }, boundStrip: { nil },
                                                             frontDocumentPath: { nil }, enable: {},
                                                             pageSettleMs: 0, echoTimeoutMs: 10)))
        await fallbackRouter.register(ax)
        let viaAX = await fallbackRouter.route(operation: "plugin.set_eq_band_verified", params: [:])
        #expect(viaAX.message.contains("\"write_source\":\"ax\""))
    }
}

@Test("a test process never starts the real surface, even with the user's marker set")
func issue1906TestProcessIgnoresSurfaceMarker() {
    #expect(!OSCChannel.Host.productionEnabled(isTestProcess: true, environment: ["LOGIC_MCP_OSC_SURFACE": "1"], markerExists: { true }))
    #expect(OSCChannel.Host.productionEnabled(isTestProcess: false, environment: [:], markerExists: { true }))
    #expect(!OSCChannel.Host.productionEnabled(isTestProcess: false, environment: [:], markerExists: { false }))
    #expect(MachineLockDirectory.testFrameworkIsLoaded())
    #expect(!OSCChannel.Host.production.enabled())
}

@Test func firstOSCRequestWaitsForDiscoveryWithoutSending() async throws {
    let link = FakeLogicSurface(tracks: ["One"], selected: 0, inserts: [[]])
    await link.delayConnection(3)
    let channel = makeChannel(link, readyMs: 8000)
    try await channel.start()
    #expect(!(await channel.healthCheck()).available)
    #expect((await channel.connectionHealthForRequest()).available)
    #expect(await link.sent.isEmpty)
}
