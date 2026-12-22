import Foundation
import Testing
@testable import LogicProMCP

/// Plays Logic's side of the TouchOSC surface for page 3's inserts and sends, page 1's transport,
/// and the first-connection alert. Sends show dB = -60 + 66·norm (0.1 dB steps), -∞ at 0.
private actor FakeSendSurface: OSCSurfaceLink {
    var tracks: [String]
    var selected: Int
    var inserts: [[String]]
    var bypassed: [[Bool]]
    var sendNames: [[String]]
    var sendNorm: [[Double]]
    private let sendCount: [Int]
    /// Logic 13's Mixer shows an empty send slot before the occupied ones (live 2026-12-22).
    var mixerLeadsWithEmptySlot = false
    /// The Mixer keeps showing this: the surface's send belongs to something else.
    private var mixerHeld: [SendSlotObservation]?
    func detachMixer(of name: String) { mixerHeld = mixerSends(of: name) }
    /// Sends of a track the surface does not report.
    private var unreported: Set<Int> = []
    func hideFromSurface(send: Int) { unreported.insert(send) }
    func leadWithEmptySlot() { mixerLeadsWithEmptySlot = true }
    func setNorm(track: Int, send: Int, _ norm: Double) { sendNorm[track][send] = norm }

    /// The strip's send slots as the Mixer shows them.
    func mixerSends(of name: String) -> [SendSlotObservation]? {
        if let mixerHeld { return mixerHeld }
        guard let track = tracks.firstIndex(of: name) else { return nil }
        let empty = mixerLeadsWithEmptySlot ? 1 : 0
        let occupied = (0..<sendCount[track]).map { send in
            SendSlotObservation(ordinal: send + empty, state: .occupiedUnknownDestination, levelRaw: nil,
                                levelDescription: sendNorm[track][send] <= 0 ? "-∞" : Self.db(sendNorm[track][send]))
        }
        return (0..<empty).map { SendSlotObservation(ordinal: $0, state: .observedEmpty) } + occupied
            + (occupied.count + empty..<8).map { SendSlotObservation(ordinal: $0, state: .observedEmpty) }
    }
    var displayFrozen = false
    var sent: [String] = []
    private var lastSent: [String: [OSCArgument]] = [:]
    private var cache: [String: OSCEcho] = [:]
    private var seq: UInt64 = 0
    private var page = 1
    let gate: ConnectGate?

    init(tracks: [String], selected: Int, inserts: [[String]], bypassed: [[Bool]]? = nil,
         sends: [[String]] = [], sendNorm: Double = 0.5, gate: ConnectGate? = nil) {
        self.tracks = tracks
        self.selected = selected
        self.inserts = inserts.map { $0 + Array(repeating: "", count: 12 - $0.count) }
        self.bypassed = bypassed?.map { $0 + Array(repeating: false, count: 12 - $0.count) }
            ?? tracks.map { _ in Array(repeating: false, count: 12) }
        self.sendNames = tracks.indices.map { index in
            let names = index < sends.count ? sends[index] : []
            return names + Array(repeating: "", count: 8 - names.count)
        }
        self.sendCount = tracks.indices.map { $0 < sends.count ? sends[$0].count : 0 }
        self.sendNorm = tracks.map { _ in Array(repeating: sendNorm, count: 8) }
        self.gate = gate
    }

    static func db(_ norm: Double) -> String {
        norm <= 0 ? "-oo dB" : String(format: "%.1f", ((-60 + 66 * norm) * 10).rounded() / 10)
    }

    func freezeDisplay() { displayFrozen = true }
    func headerNames() -> [Int: String] { Dictionary(uniqueKeysWithValues: tracks.enumerated().map { ($0, $1) }) }
    func selectedTrack() -> Int { selected }
    func norm(track: Int, send: Int) -> Double { sendNorm[track][send] }
    func levelWrites() -> [String] { sent.filter { $0.hasPrefix("/3/sendlevel") } }
    func emitTransport(playing: Bool, bar: String) {
        emit("/1/play", [.float(playing ? 1 : 0)])
        emit("/1/bar", [.string(bar)])
    }

    private func emit(_ address: String, _ arguments: [OSCArgument]) {
        guard lastSent[address] != arguments else { return }
        lastSent[address] = arguments
        seq += 1
        cache[address] = OSCEcho(sequence: seq, arguments: arguments)
    }

    private func push() {
        guard page == 3 else { return }
        emit("/3/trackname", [.string(tracks[selected])])
        emit("/3/track#", [.string(String(selected + 1))])
        for slot in 0..<12 {
            let name = inserts[selected][slot]
            emit("/3/insertname\(slot + 1)", [.string(bypassed[selected][slot] && !name.isEmpty ? "*" + name : name)])
            emit(OSCChannel.insertBypassAddress(slot: slot), [.float(bypassed[selected][slot] ? 0 : 1)])
        }
        for n in 0..<8 {
            emit("/3/sendname\(n + 1)", [.string(sendNames[selected][n])])
            emit("/3/sendlevel\(n + 1)", [.float(Float(sendNorm[selected][n]))])
            if !displayFrozen { emit("/3/sendval\(n + 1)", [.string(n < sendCount[selected] && !unreported.contains(n) ? Self.db(sendNorm[selected][n]) : "")]) }
        }
    }

    func start() async throws {}
    func stop() async {}
    func isConnected() async -> Bool { true }
    func sequence() async -> UInt64 { seq }
    func latest(_ address: String) async -> OSCEcho? { cache[address] }
    func pause(milliseconds: Int) async { await Task.yield() }

    func send(_ address: String, _ arguments: [OSCArgument]) async -> Bool {
        sent.append(address)
        if let gate {
            // Before the alert is answered Logic sends nothing back.
            guard gate.isOpen else { return true }
            if address == "/1/bank-" { emit("/1/bank", [.float(Float(sent.count))]) }
            return true
        }
        switch address {
        case "/1", "/2", "/3", "/4": page = Int(address.dropFirst()) ?? page
        case "/3/track+": selected = min(tracks.count - 1, selected + 1)
        case "/3/track-": selected = max(0, selected - 1)
        default:
            if address.hasPrefix("/3/sendlevel"), let n = Int(address.dropFirst("/3/sendlevel".count)) {
                sendNorm[selected][n - 1] = arguments.first?.number ?? sendNorm[selected][n - 1]
            }
        }
        push()
        return true
    }
}

/// The alert Logic raises for a new surface: answered once, then Logic talks to the surface.
private final class ConnectGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    private(set) var presses = 0
    let alertShown: Bool
    init(alertShown: Bool) { self.alertShown = alertShown }
    var isOpen: Bool { lock.withLock { open } }
    func press() -> Bool? {
        lock.withLock {
            guard alertShown, !open else { return nil }
            presses += 1
            open = true
            return true
        }
    }
}

private let projectPath = "/tmp/issue1906-wp3.logicx"

private func makeChannel(_ fake: FakeSendSurface, strip: (name: String, inserts: [Int: String])? = nil,
                         project: String? = projectPath,
                         logic: (count: Int, version: String?) = (1, "13.0"),
                         gate: ConnectGate? = nil) -> OSCChannel {
    OSCChannel(link: fake, host: OSCChannel.Host(
        enabled: { true },
        trackNames: { await fake.headerNames() },
        boundStrip: { strip },
        boundSends: { if let strip { await fake.mixerSends(of: strip.name) } else { nil } },
        frontDocumentPath: { project },
        enable: {},
        pageSettleMs: 0,
        echoTimeoutMs: 40,
        pressConnectAlert: { gate?.press() },
        logicInstances: { logic }
    ))
}

private func envelope(_ result: ChannelResult) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any] ?? [:]
}

private func sendParams(ordinal: Int, level: String, expected: String? = nil) -> [String: String] {
    var params = ["ordinal": String(ordinal), "level_db": level]
    params["expected_current"] = expected
    return params
}

@Suite("#1906 Phase 2 — OSC inventory, sends, echo cache, surface install")
struct Issue1906OSCInventorySendTests {

    // MARK: inventory

    @Test("inventory lists the selected track's 12 inserts with bypass from the * prefix and hands the selection back")
    func inventoryReadsInserts() async throws {
        let fake = FakeSendSurface(tracks: ["Drums", "Bass"], selected: 0,
                                   inserts: [["Compressor"], ["Channel EQ", "Compressor"]],
                                   bypassed: [[false], [false, true]])
        let result = await makeChannel(fake).execute(operation: "plugin.get_inventory", params: ["track": "1"])
        let json = envelope(result)
        #expect(result.isSuccess, "\(result.message)")
        #expect(json["state"] as? String == "A")
        #expect(json["plugins_source"] as? String == "osc")
        #expect(json["track_name"] as? String == "Bass")
        let flag1 = try #require(json["complete"] as? Bool)
        #expect(flag1)
        #expect(json["project_file_path"] as? String == projectPath)
        let plugins = try #require(json["plugins"] as? [[String: Any]])
        #expect(plugins.count == 12)
        #expect(plugins[0]["name"] as? String == "Channel EQ")
        let flag2 = try #require(plugins[0]["bypassed"] as? Bool)
        #expect(!flag2)
        #expect(plugins[1]["name"] as? String == "Compressor")
        let flag3 = try #require(plugins[1]["bypassed"] as? Bool)
        #expect(flag3)
        let flag4 = try #require(plugins[2]["occupied"] as? Bool)
        #expect(!flag4)
        #expect(plugins[2]["read_status"] as? String == "empty")
        #expect(await fake.selectedTrack() == 0, "a read leaves the selection where it found it")
    }

    @Test("an untitled project still reads, without a project path")
    func inventoryUntitledProject() async {
        let fake = FakeSendSurface(tracks: ["Bass"], selected: 0, inserts: [["Compressor"]])
        let result = await makeChannel(fake, project: nil).execute(operation: "plugin.get_inventory", params: ["track": "0"])
        #expect(result.isSuccess, "\(result.message)")
        #expect(envelope(result)["project_file_path"] == nil)
    }

    @Test("an inventory is whole or refused: unreported names and a contradicting bypass grid are refused")
    func inventoryItemsAreWholeOrNothing() {
        var names: [String?] = ["Compressor"] + Array(repeating: "", count: 11)
        #expect(OSCChannel.inventoryItems(names: names, bypassActive: Array(repeating: nil, count: 12)) != nil)
        names[5] = nil
        #expect(OSCChannel.inventoryItems(names: names, bypassActive: []) == nil)
        let starred: [String?] = ["*Compressor"] + Array(repeating: "", count: 11)
        #expect(OSCChannel.inventoryItems(names: starred, bypassActive: [1] + Array(repeating: nil, count: 11)) == nil,
                "the grid says active while the name says bypassed")
        #expect(OSCChannel.inventoryItems(names: Array(repeating: "", count: 11), bypassActive: []) == nil)
    }

    @Test("a track the surface cannot reach is refused without terminating, so Accessibility may answer")
    func inventoryTrackOutOfRange() async {
        let fake = FakeSendSurface(tracks: ["Bass"], selected: 0, inserts: [["Compressor"]])
        let result = await makeChannel(fake).execute(operation: "plugin.get_inventory", params: ["track": "3"])
        #expect(envelope(result)["error"] as? String == "surface_not_applicable")
        #expect(!HonestContract.isTerminalStateC(result.message))
    }

    @Test("Logic not running, two Logic processes, or a Logic that is not 13.x: refused before anything is sent",
          arguments: [(0, nil as String?), (2, nil), (1, "12.3.1"), (1, nil)])
    func versionAndInstanceGate(_ count: Int, _ version: String?) async throws {
        for (operation, params) in [("plugin.get_inventory", ["track": "0"]),
                                    ("mixer.set_send_level_verified", sendParams(ordinal: 0, level: "-6"))] {
            let fake = FakeSendSurface(tracks: ["Bass"], selected: 0, inserts: [["Compressor"]], sends: [["Bus 1"]])
            let result = await makeChannel(fake, strip: ("Bass", [:]), logic: (count, version))
                .execute(operation: operation, params: params)
            let json = envelope(result)
            #expect(json["state"] as? String == "C", "\(operation) \(count) \(version ?? "nil")")
            #expect(json["error"] as? String == "surface_not_applicable")
            let flag5 = try #require(json["write_attempted"] as? Bool)
            #expect(!flag5)
            #expect(await fake.sent.isEmpty, "\(operation): nothing may be sent")
        }
    }

    // MARK: send level

    @Test("a send level is driven until Logic's display reads it, and reported from that echo")
    func sendLevelReachesEchoedValue() async throws {
        let fake = FakeSendSurface(tracks: ["Drums", "Bass"], selected: 0, inserts: [[], []],
                                   sends: [["Bus 1"], ["Bus 2", "Bus 3"]])
        await fake.setNorm(track: 1, send: 0, 0.4)
        let result = await makeChannel(fake, strip: ("Bass", [:]))
            .execute(operation: "mixer.set_send_level_verified", params: sendParams(ordinal: 1, level: "-6"))
        let json = envelope(result)
        #expect(result.isSuccess, "\(result.message)")
        #expect(json["state"] as? String == "A")
        #expect(json["observed_display"] as? String == "-6.0")
        #expect(json["verify_source"] as? String == "osc_echo")
        let identity = try #require(json["target_identity"] as? [String: Any])
        #expect(identity["send_name"] as? String == "Bus 3")
        #expect(FakeSendSurface.db(await fake.norm(track: 1, send: 1)) == "-6.0")
        #expect(await fake.norm(track: 1, send: 0) == 0.4, "another send was touched")
    }

    @Test("-∞ is one write of the control's bottom, proved by the display")
    func sendLevelSilence() async {
        let fake = FakeSendSurface(tracks: ["Bass"], selected: 0, inserts: [[]], sends: [["Bus 1"]])
        let result = await makeChannel(fake, strip: ("Bass", [:]))
            .execute(operation: "mixer.set_send_level_verified", params: sendParams(ordinal: 0, level: "-∞"))
        #expect(result.isSuccess, "\(result.message)")
        #expect(envelope(result)["observed_display"] as? String == "-oo dB")
        #expect(await fake.norm(track: 0, send: 0) == 0)
    }

    @Test("a nameless send behind an empty Mixer slot, at -oo dB, is found and set")
    func sendToStereoOutput() async throws {
        let fake = FakeSendSurface(tracks: ["Audio 1", "Audio 2"], selected: 1, inserts: [[], []], sends: [[""], []], sendNorm: 0)
        await fake.leadWithEmptySlot()
        let result = await makeChannel(fake, strip: ("Audio 1", [:]))
            .execute(operation: "mixer.set_send_level_verified", params: sendParams(ordinal: 1, level: "-6", expected: "-∞"))
        #expect(result.isSuccess, "\(result.message)")
        let json = envelope(result)
        #expect(json["observed_display"] as? String == "-6.0")
        let identity = try #require(json["target_identity"] as? [String: Any])
        #expect(identity["send_ordinal"] as? Int == 1)
        #expect(identity["surface_send"] as? Int == 1)
        #expect(FakeSendSurface.db(await fake.norm(track: 0, send: 0)) == "-6.0")
    }

    @Test("a send is matched by the level both sides show, and refused when that does not single one out")
    func surfaceSendIsMatchedByLevel() {
        func slot(_ ordinal: Int, _ level: String?) -> SendSlotObservation {
            SendSlotObservation(ordinal: ordinal, state: level == nil ? .observedEmpty : .occupiedUnknownDestination,
                                levelRaw: nil, levelDescription: level)
        }
        let slots = [slot(0, nil), slot(1, "-∞"), slot(2, "-6.0")]
        #expect(OSCDisplayValue.number("-oo dB") == -.infinity)
        #expect(OSCChannel.surfaceSend(of: slots[1], among: slots, shown: [1: -.infinity, 2: -6]) == 1)
        #expect(OSCChannel.surfaceSend(of: slots[1], among: slots, shown: [1: -6, 2: -.infinity]) == 2, "no order is assumed")
        #expect(OSCChannel.surfaceSend(of: slots[2], among: slots, shown: [1: -6, 2: -6]) == nil, "two at one level")
        #expect(OSCChannel.surfaceSend(of: slots[2], among: slots, shown: [1: -6]) == nil, "the counts differ")
        #expect(OSCChannel.surfaceSend(of: slots[2], among: slots, shown: [1: -7, 2: -8]) == nil)
    }

    @Test("the wanted send is not on the surface and another one shows its level: nothing is written")
    func unreportedSendIsNotReplacedByAnother() async throws {
        let fake = FakeSendSurface(tracks: ["Bass"], selected: 0, inserts: [[]], sends: [["Bus 1", "Bus 2"]])
        await fake.hideFromSurface(send: 1)
        let result = await makeChannel(fake, strip: ("Bass", [:]))
            .execute(operation: "mixer.set_send_level_verified", params: sendParams(ordinal: 1, level: "-6"))
        #expect(envelope(result)["error"] as? String == "surface_not_applicable", "\(result.message)")
        let wrote = try #require(envelope(result)["write_attempted"] as? Bool)
        #expect(!wrote)
        #expect(await fake.levelWrites().isEmpty)
        #expect(await fake.norm(track: 0, send: 0) == 0.5)
    }

    @Test("a write the Mixer does not show on the addressed send is put back and never State A", arguments: ["-6", "-∞"])
    func writeOnAnotherSendIsUndone(_ level: String) async throws {
        let fake = FakeSendSurface(tracks: ["Bass"], selected: 0, inserts: [[]], sends: [["Bus 1", "Bus 2"]])
        await fake.setNorm(track: 0, send: 0, 0.4)
        await fake.detachMixer(of: "Bass")
        let result = await makeChannel(fake, strip: ("Bass", [:]))
            .execute(operation: "mixer.set_send_level_verified", params: sendParams(ordinal: 1, level: level))
        let json = envelope(result)
        #expect(!result.isSuccess, "\(result.message)")
        #expect(json["error"] as? String == "readback_mismatch")
        #expect((json["hint"] as? String ?? "").hasPrefix("wrong send slot"))
        let restored = try #require(json["restored"] as? Bool)
        #expect(restored)
        #expect(await fake.norm(track: 0, send: 0) == 0.4)
        #expect(await fake.norm(track: 0, send: 1) == 0.5)
    }

    @Test("two sends at one level cannot be told apart: refused before any write")
    func equalSendsAreRefused() async {
        let fake = FakeSendSurface(tracks: ["Bass"], selected: 0, inserts: [[]], sends: [["Bus 1", "Bus 2"]])
        let result = await makeChannel(fake, strip: ("Bass", [:]))
            .execute(operation: "mixer.set_send_level_verified", params: sendParams(ordinal: 1, level: "-6"))
        #expect(envelope(result)["error"] as? String == "surface_not_applicable")
        #expect(await fake.levelWrites().isEmpty)
    }

    @Test("an expected level that is not the current one is a stale snapshot, and nothing is written")
    func sendLevelStaleExpectation() async {
        let fake = FakeSendSurface(tracks: ["Bass"], selected: 0, inserts: [[]], sends: [["Bus 1"]])
        let result = await makeChannel(fake, strip: ("Bass", [:]))
            .execute(operation: "mixer.set_send_level_verified", params: sendParams(ordinal: 0, level: "-6", expected: "-95"))
        #expect(envelope(result)["error"] as? String == "stale_snapshot")
        #expect(await fake.levelWrites().isEmpty)
    }

    @Test("an empty send slot is refused before any write")
    func sendLevelEmptySlot() async {
        let fake = FakeSendSurface(tracks: ["Bass"], selected: 0, inserts: [[]], sends: [["Bus 1"]])
        let result = await makeChannel(fake, strip: ("Bass", [:]))
            .execute(operation: "mixer.set_send_level_verified", params: sendParams(ordinal: 3, level: "-6"))
        #expect(envelope(result)["error"] as? String == "surface_not_applicable")
        #expect(await fake.levelWrites().isEmpty)
    }

    @Test("a display that never follows the write is a readback failure, never State A")
    func sendLevelReadbackMismatch() async throws {
        // Two tracks: re-proving an already selected track steps away and back.
        let fake = FakeSendSurface(tracks: ["Bass", "Keys"], selected: 0, inserts: [[], []], sends: [["Bus 1"], []])
        let channel = makeChannel(fake, strip: ("Bass", [:]))
        // Logic reports the page once, then its display stops following the control.
        _ = await channel.execute(operation: "plugin.get_inventory", params: ["track": "0"])
        await fake.freezeDisplay()
        let result = await channel.execute(operation: "mixer.set_send_level_verified", params: sendParams(ordinal: 0, level: "-6"))
        let json = envelope(result)
        #expect(!result.isSuccess)
        #expect(json["state"] as? String == "C")
        #expect(json["error"] as? String == "readback_mismatch")
        let flag6 = try #require(json["write_attempted"] as? Bool)
        #expect(flag6)
    }

    @Test("send levels parse dB numbers and -∞; anything else is not a level")
    func sendLevelParsing() {
        #expect(OSCChannel.sendLevel("-6") == -6)
        #expect(OSCChannel.sendLevel("-6.0 dB") == -6)
        #expect(OSCChannel.sendLevel("-∞") == -.infinity)
        #expect(OSCChannel.sendLevel("-inf") == -.infinity)
        #expect(OSCChannel.sendLevel("loud") == nil)
        #expect(OSCChannel.sameLevel(-6, -6.04))
        #expect(!OSCChannel.sameLevel(-6, -.infinity))
    }

    // MARK: echo cache

    @Test("the echo snapshot carries every value's age and marks old ones stale")
    func echoSnapshotAges() throws {
        let now = Date()
        let values: [String: OSCEcho] = [
            "/1/play": OSCEcho(sequence: 1, arguments: [.float(1)], receivedAt: now.addingTimeInterval(-1)),
            "/1/bar": OSCEcho(sequence: 2, arguments: [.string("5")], receivedAt: now.addingTimeInterval(-60)),
            "/1/trackname1": OSCEcho(sequence: 3, arguments: [.string("Bass")], receivedAt: now),
            "/1/track#1": OSCEcho(sequence: 4, arguments: [.float(2)], receivedAt: now),
            "/3/sendname1": OSCEcho(sequence: 5, arguments: [.string("Bus 1")], receivedAt: now),
            "/3/sendname2": OSCEcho(sequence: 6, arguments: [.string("")], receivedAt: now),
            "/3/sendname3": OSCEcho(sequence: 7, arguments: [.string("")], receivedAt: now),
            "/3/sendval3": OSCEcho(sequence: 8, arguments: [.string("-oo dB")], receivedAt: now),
        ]
        let snapshot = OSCChannel.echoSnapshot(values, maxAgeMs: 5_000, now: now)
        let transport = try #require(snapshot["transport"] as? [String: Any])
        let playing = try #require(transport["playing"] as? [String: Any])
        let flag7 = try #require(playing["value"] as? Bool)
        #expect(flag7)
        let flag8 = try #require(playing["stale"] as? Bool)
        #expect(!flag8)
        let bar = try #require(transport["bar"] as? [String: Any])
        let flag9 = try #require(bar["stale"] as? Bool)
        #expect(flag9)
        #expect(transport["recording"] is NSNull, "never reported is null, not false")
        #expect((snapshot["bank"] as? [[String: Any]])?.count == 1)
        let selected = try #require(snapshot["selected_strip"] as? [String: Any])
        #expect((selected["sends"] as? [[String: Any]])?.map { $0["ordinal"] as? Int } == [0, 2],
                "a nameless send with a level is a send; no name and no level is none")
    }

    @Test("a strip's echo is the selected strip or the bank entry with its track number, and a name that disagrees is dropped")
    func stripEchoMatching() throws {
        func field(_ value: Any) -> [String: Any] { ["value": value, "age_ms": 0, "stale": false] }
        let echo: [String: Any] = [
            "selected_strip": ["name": field("Bass"), "track_number": field(2.0)],
            "bank": [["name": field("Drums"), "track_number": field(1.0)]],
        ]
        let flag10 = try #require(ResourceHandlers.oscStripEcho(echo, trackIndex: 1, name: "Bass")?["selected"] as? Bool)
        #expect(flag10)
        let flag11 = try #require(ResourceHandlers.oscStripEcho(echo, trackIndex: 0, name: "Drums")?["selected"] as? Bool)
        #expect(!flag11)
        #expect(ResourceHandlers.oscStripEcho(echo, trackIndex: 1, name: "Keys") == nil)
        #expect(ResourceHandlers.oscStripEcho(echo, trackIndex: 5, name: nil) == nil)
    }

    @Test("a surface Logic is not connected to publishes no echo")
    func noEchoWhenDisconnected() async {
        let fake = FakeSendSurface(tracks: ["Bass"], selected: 0, inserts: [[]])
        let channel = OSCChannel(link: fake, host: OSCChannel.Host(
            enabled: { false }, trackNames: { [:] }, boundStrip: { nil }, frontDocumentPath: { nil },
            enable: {}, pageSettleMs: 0, echoTimeoutMs: 40))
        #expect(await channel.echoSnapshot() == nil)
    }

    // MARK: surface install

    @Test("setup answers Logic's connect alert itself and reports it")
    func setupPressesConnectAlert() async {
        let gate = ConnectGate(alertShown: true)
        let fake = FakeSendSurface(tracks: ["Bass"], selected: 0, inserts: [[]], gate: gate)
        let outcome = await makeChannel(fake, gate: gate).setUp(timeoutMs: 2_000)
        guard case .connected(_, _, let pressed, _) = outcome else {
            Issue.record("expected connected, got \(outcome)")
            return
        }
        #expect(pressed)
        #expect(gate.presses == 1)
    }

    @Test("with no alert to answer and no answer from Logic, setup waits and claims nothing")
    func setupWithoutAlertWaits() async {
        let gate = ConnectGate(alertShown: false)
        let fake = FakeSendSurface(tracks: ["Bass"], selected: 0, inserts: [[]], gate: gate)
        #expect(await makeChannel(fake, gate: gate).setUp(timeoutMs: 300) == .waitingForConnect)
        #expect(gate.presses == 0)
    }

    @Test("only an alert naming this surface is answered, in English or Korean; Don't Connect never matches")
    func connectAlertIdentityAndLocale() {
        #expect(ControlSurfaceSetup.isOwnOSCConnectAlert(texts: [
            "OSC app \"TouchOSC\" on \"LogicProMCP\" wants to connect to Logic Pro."]))
        #expect(ControlSurfaceSetup.isOwnOSCConnectAlert(texts: [
            "\"logicpromcp-osc.local\"의 OSC 앱 \"TouchOSC\"이(가) Logic Pro에 연결하려고 합니다."]))
        #expect(!ControlSurfaceSetup.isOwnOSCConnectAlert(texts: [
            "OSC app \"TouchOSC\" on \"Someone's iPad\" wants to connect to Logic Pro."]))
        #expect(!ControlSurfaceSetup.isOwnOSCConnectAlert(texts: ["LogicProMCP"]))
        #expect(AXLocalePolicy.oscConnectAlertButton.matches("Connect"))
        #expect(AXLocalePolicy.oscConnectAlertButton.matches("연결"))
        #expect(!AXLocalePolicy.oscConnectAlertButton.matches("Don't Connect"))
        #expect(!AXLocalePolicy.oscConnectAlertButton.matches("연결 안 함"))
    }
}

/// #1906 live 12-20 09:59 (LB-35): from a state with no OSC device, Logic activated itself to show
/// its connect alert, so after a correct setup the front app had gone Finder -> Logic Pro. The setup
/// reads the front app before advertising and, once the bind is proved and the Setup window closed,
/// asks that app to come back (no click, no key) and reads the front app again.
private final class FakeWorkspace: @unchecked Sendable {
    private let lock = NSLock()
    private var current: OSCChannel.FrontmostApp?
    private(set) var activations: [pid_t] = []
    let activationTakes: Bool
    init(front: OSCChannel.FrontmostApp?, activationTakes: Bool = true) {
        current = front
        self.activationTakes = activationTakes
    }
    var front: OSCChannel.FrontmostApp? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
    func activate(_ pid: pid_t, as app: OSCChannel.FrontmostApp) -> Bool {
        lock.withLock {
            activations.append(pid)
            if activationTakes { current = app }
        }
        return true
    }
}

private let finder = OSCChannel.FrontmostApp(pid: 501, bundleID: "com.apple.finder", name: "Finder")
private let logicPro = OSCChannel.FrontmostApp(pid: 777, bundleID: "com.apple.logic10", name: "Logic Pro")

private func setupChannel(_ fake: FakeSendSurface, gate: ConnectGate, workspace: FakeWorkspace) -> OSCChannel {
    OSCChannel(link: fake, host: OSCChannel.Host(
        enabled: { true }, trackNames: { await fake.headerNames() }, boundStrip: { nil }, frontDocumentPath: { nil },
        enable: {}, pageSettleMs: 0, echoTimeoutMs: 40,
        // Answering the alert is when Logic has taken the foreground.
        pressConnectAlert: {
            let pressed = gate.press()
            if pressed == true { workspace.front = logicPro }
            return pressed
        },
        frontmostApp: { workspace.front },
        activateApp: { pid in workspace.activate(pid, as: pid == finder.pid ? finder : logicPro) }
    ))
}

@Suite("#1906 live — OSC setup hands the foreground back")
struct Issue1906OSCSetupFrontmostTests {
    @Test("Logic raised by the connect alert is sent back behind the app that was in front")
    func restoresTheFrontApp() async throws {
        let gate = ConnectGate(alertShown: true), workspace = FakeWorkspace(front: finder)
        let fake = FakeSendSurface(tracks: ["Bass"], selected: 0, inserts: [[]], gate: gate)
        let outcome = await setupChannel(fake, gate: gate, workspace: workspace).setUp(timeoutMs: 2_000)
        guard case .connected(_, _, let pressed, let frontmost?) = outcome else {
            Issue.record("expected connected with a frontmost report, got \(outcome)"); return
        }
        #expect(pressed)
        #expect(frontmost.before == finder)
        #expect(frontmost.after == finder)
        #expect(frontmost.restoreAttempted)
        let restored = try #require(frontmost.restored)
        #expect(restored)
        #expect(workspace.activations == [finder.pid])
    }

    @Test("a re-bind that never moved the front app asks nothing")
    func unchangedFrontAppIsLeftAlone() async throws {
        // Logic already knows the surface: it answers with no alert to press.
        let gate = ConnectGate(alertShown: true), workspace = FakeWorkspace(front: finder)
        _ = gate.press()
        let fake = FakeSendSurface(tracks: ["Bass"], selected: 0, inserts: [[]], gate: gate)
        let outcome = await setupChannel(fake, gate: gate, workspace: workspace).setUp(timeoutMs: 2_000)
        guard case .connected(_, _, _, let frontmost?) = outcome else {
            Issue.record("expected connected with a frontmost report, got \(outcome)"); return
        }
        #expect(!frontmost.restoreAttempted)
        let restored = try #require(frontmost.restored)
        #expect(restored)
        #expect(workspace.activations.isEmpty)
    }

    @Test("an app the user switched to during the setup keeps the focus")
    func userSwitchedAppIsNotActivatedAway() async throws {
        let gate = ConnectGate(alertShown: true), workspace = FakeWorkspace(front: finder)
        _ = gate.press()
        let fake = FakeSendSurface(tracks: ["Bass"], selected: 0, inserts: [[]], gate: gate)
        // Finder is in front when the setup starts; the user switches to Safari before Logic answers.
        final class Reads: @unchecked Sendable { var count = 0 }
        let reads = Reads(), safari = OSCChannel.FrontmostApp(pid: 900, bundleID: "com.apple.Safari", name: "Safari")
        let channel = OSCChannel(link: fake, host: OSCChannel.Host(
            enabled: { true }, trackNames: { await fake.headerNames() }, boundStrip: { nil }, frontDocumentPath: { nil },
            enable: {}, pageSettleMs: 0, echoTimeoutMs: 40, pressConnectAlert: { gate.press() },
            frontmostApp: { reads.count += 1; return reads.count == 1 ? finder : safari },
            activateApp: { pid in workspace.activate(pid, as: finder) }
        ))
        let outcome = await channel.setUp(timeoutMs: 2_000)
        guard case .connected(_, _, _, let frontmost?) = outcome else {
            Issue.record("expected connected with a frontmost report, got \(outcome)"); return
        }
        #expect(!frontmost.restoreAttempted)
        #expect(workspace.activations.isEmpty)
    }

    @Test("an activation that does not take is State B with both apps named")
    func failedRestoreIsStateB() async throws {
        let gate = ConnectGate(alertShown: true), workspace = FakeWorkspace(front: finder, activationTakes: false)
        let fake = FakeSendSurface(tracks: ["Bass"], selected: 0, inserts: [[]], gate: gate)
        let router = ChannelRouter()
        await router.register(setupChannel(fake, gate: gate, workspace: workspace))
        let result = await SystemDispatcher.setUpOSCSurface(router: router)
        let json = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(json["state"] as? String == "B")
        #expect(json["frontmost_before"] as? String == "Finder")
        #expect(json["frontmost_after"] as? String == "Logic Pro")
        let attempted = try #require(json["frontmost_restore_attempted"] as? Bool)
        #expect(attempted)
        let restored = try #require(json["frontmost_restored"] as? Bool)
        #expect(!restored)
        #expect(workspace.activations == [finder.pid])
    }
}
