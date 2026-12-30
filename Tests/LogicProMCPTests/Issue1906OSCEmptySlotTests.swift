import Foundation
import Testing
@testable import LogicProMCP

/// Answers with the messages Logic 13.0 sent the LogicTouch surface on 2026-12-20 (project
/// QualFixtureR11: track 3 "Deluxe Classic" has no inserts, track 4 "Studio Grand" has Channel EQ
/// (bypassed), Compressor and ChromaVerb), delivered through the production receive path.
/// The bypass answer is what the surface sent on 2026-12-22, when a build first reached that press.
/// Page 4 and the shelf Q readings are from the sweep of the same day.
private actor CapturedSurface: OSCSurfaceLink {
    private let surface = UDPOSCSurface(port: 9000, resolveLogicPorts: { _, _ in [58837] })
    private var sent: [String] = []
    private var shown = false
    private var page = 1
    /// The Arrange selection (0-based): Logic moves it with the surface's track.
    private var track = 3
    private var arrangeOverride: [Int]??
    /// Page messages a newly connected surface sends before Logic answers one.
    private var deafPages = 0
    /// Logic came to the front: it ignores presses until a page is sent. `forever`: also after that.
    private var pageLost = false, lostForever = false
    private var shelfStep = 40
    private var arrangeStuck = false

    func connectSlowly(ignoring pages: Int) { deafPages = pages }
    func losePage(forever: Bool = false) { pageLost = true; lostForever = forever }
    private var loseAfterPage = false
    func losePageAfterNextPage() { loseAfterPage = true }
    /// The bypass cells of the next answers are lost.
    private var bypassLost = false
    func keepBypassUnsent() { bypassLost = true }
    func stickArrange() { arrangeStuck = true }
    func setArrange(_ selection: [Int]?) { arrangeOverride = .some(selection) }
    private var arrange = 2
    func arrangeSelection() -> [Int]? { arrangeOverride ?? [arrange] }
    func presses(_ prefix: String) -> Int { sent.filter { $0.hasPrefix(prefix) }.count }

    /// Q shown at a step of the 52-step shelf Q control; a step between two readings shows the lower one.
    static func shelfQ(_ step: Int) -> String {
        let read = [0: "0.10", 13: "0.21", 26: "0.45", 31: "0.60", 34: "0.71", 36: "0.80", 39: "0.95", 40: "1.00", 41: "1.10",
                    44: "1.30", 47: "1.50", 49: "1.70", 52: "2.00"]
        return read[read.keys.filter { $0 <= step }.max()!]!
    }
    private var shelfSent: Int?
    private func sendShelf() {
        guard shelfSent != shelfStep else { return }
        shelfSent = shelfStep
        receive([OSCMessage(address: "/4/loslvq", arguments: [.float(Float(shelfStep) / 52)]),
                 OSCMessage(address: "/4/loslvqval", arguments: [.string(Self.shelfQ(shelfStep))])])
    }
    private func move(_ direction: Int) {
        guard (1...4).contains(track + direction) else { return }
        track += direction
        if !arrangeStuck || direction > 0 { arrange = track - 1 }
        receive((track == 4 ? Self.stepToFour : Self.stepToThree).filter { !bypassLost || !$0.address.hasPrefix("/3/insertbypass/") })
    }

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
        if arguments.isEmpty {
            page = Int(address.dropFirst()) ?? page
            pageLost = lostForever || loseAfterPage
            loseAfterPage = false
            if deafPages > 0 { deafPages -= 1; return true }
        } else if pageLost {
            return true
        }
        switch address {
        case "/3" where !shown:
            shown = true
            receive(Self.connect + Self.trackThree)
        case "/4":
            receive([OSCMessage(address: "/4/trackname", arguments: [.string("Studio Grand")])])
            sendShelf()
        case "/4/loslvq":
            // Logic holds the nearest step and sends nothing when that is the one it is on.
            let step = Int((arguments[0].number! * 52).rounded())
            if step != shelfStep { shelfStep = step; sendShelf() }
        // On page 4 a step resends the whole page; track 3 has no Channel EQ and shows it blank (LB-55).
        case "/4/track-" where track == 4:
            track = 3; arrange = 2; shelfSent = nil
            receive([OSCMessage(address: "/4/trackname", arguments: [.string("Deluxe Classic")]),
                     OSCMessage(address: "/4/loslvq", arguments: [.float(0)]),
                     OSCMessage(address: "/4/loslvqval", arguments: [.string("")])])
        case "/4/track+" where track == 3:
            track = 4; arrange = 3
            receive([OSCMessage(address: "/4/trackname", arguments: [.string("Studio Grand")])])
            sendShelf()
        case "/3/track+": move(1)
        case "/3/track-": move(-1)
        case "/3/insertbypass/11/1":
            receive([OSCMessage(address: address, arguments: [.float(0)]),
                     OSCMessage(address: "/3/insertname2", arguments: [.string("*Compressor")])])
        default: break
        }
        return true
    }
}

private func makeChannel(_ link: CapturedSurface, strip: [Int: String] = [:], bypass: [Int: Bool]? = [0: true, 1: false, 2: false],
                         readyMs: Int = 0,
                         names: @escaping @Sendable () async -> [Int: String]? = { headers }) -> OSCChannel {
    OSCChannel(link: link, host: OSCChannel.Host(
        enabled: { true },
        trackNames: names,
        boundStrip: { (name: "Studio Grand", inserts: strip) },
        boundBypass: { bypass },
        frontDocumentPath: { "/tmp/issue1906-empty.logicx" },
        enable: {},
        pageSettleMs: 0,
        echoTimeoutMs: 40,
        selectedTracks: { await link.arrangeSelection() },
        surfaceReadyMs: readyMs
    ))
}

private let headers = [0: "Audio 1", 1: "Audio 2", 2: "Deluxe Classic", 3: "Studio Grand"]
private let strip = [0: "Channel EQ", 1: "Compressor", 2: "ChromaVerb"]
private func shelfQ(_ value: Double) -> [String: String] {
    ["track": "3", "insert": "0", "band": "Low Shelf", "parameter": "Q", "value": String(value), "unit": "Q",
     "mode": "duplicate_applyback", "project_expected_path": "/tmp/issue1906-empty.logicx"]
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
        // The write left its target's track selected and says so.
        #expect(envelope(result)["observed_track_selection"] as? [String: [Int]] == ["before": [2], "after": [3]], "\(result.message)")
    }

    @Test("a bypass press is not made from a remembered state the Mixer contradicts or cannot show", arguments: [[1: true], nil] as [[Int: Bool]?])
    func rememberedBypassIsNotToggled(_ bypass: [Int: Bool]?) async {
        let link = CapturedSurface()
        let channel = makeChannel(link, strip: strip, bypass: bypass)
        // The state arrives with the first step to the track; afterwards the surface stands on it and nothing is resent.
        _ = await channel.execute(operation: "plugin.set_eq_band_verified", params: shelfQ(1.0))
        await link.keepBypassUnsent()
        let result = await channel.execute(operation: "plugin.set_bypass_verified", params: ["slot": "1", "bypassed": "true"])
        #expect(!result.isSuccess, "\(result.message)")
        #expect(await link.bypassPresses().isEmpty)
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
        let occupied = plugins.filter { $0["read_status"] as? String == "ok" }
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

/// What the 2026-12-22 live runs showed the surface to do (LB-50, LB-51, LB-53, LB-54).
@Suite("#1906 — the OSC surface as measured on 2026-12-22")
struct Issue1906OSCMeasuredSurfaceTests {
    @Test("a read that moved the surface is State A when the Arrange headers are back as they were")
    func restoredSelectionIsProved() async throws {
        let link = CapturedSurface()
        let json = envelope(await makeChannel(link).execute(operation: "plugin.get_inventory", params: ["track": "3"]))
        #expect(json["state"] as? String == "A", "\(json)")
        let restored = try #require(json["navigation_restored"] as? Bool)
        #expect(restored)
        #expect(await link.arrangeSelection() == [2])
    }

    @Test("a selection that is not back, is only partly back or cannot be read stays State B with its reason", arguments: [
        ("left on the target", nil as [Int]?, "not the one read before"),
        ("another selection", [2, 3], "not the one read before"),
        ("unreadable", [], "could not be read after"),
    ])
    func unrestoredSelectionIsUnverified(_ name: String, _ after: [Int]?, _ reason: String) async throws {
        let link = CapturedSurface()
        await link.stickArrange()
        let names: @Sendable () async -> [Int: String]? = {
            // The first step has been sent: from here on the headers answer as `after`.
            if await link.presses("/3/track-") > 0, let after {
                await link.setArrange(after.isEmpty ? nil : after)
            }
            return headers
        }
        let json = envelope(await makeChannel(link, names: names).execute(operation: "plugin.get_inventory", params: ["track": "3"]))
        #expect(json["state"] as? String == "B", "\(name): \(json)")
        let restored = try #require(json["navigation_restored"] as? Bool)
        #expect(!restored)
        #expect(json["arrange_selection_expected"] as? [Int] == [2])
        #expect((json["navigation_restore_reason"] as? String ?? "").contains(reason), "\(name): \(json)")
    }

    @Test("a track list that changed during the read is not a restored selection")
    func changedTrackListIsUnverified() async {
        let link = CapturedSurface()
        let names: @Sendable () async -> [Int: String]? = {
            await link.presses("/3/track-") > 0 ? headers.merging([4: "Bass"]) { $1 } : headers
        }
        let json = envelope(await makeChannel(link, names: names).execute(operation: "plugin.get_inventory", params: ["track": "3"]))
        #expect(json["state"] as? String == "B")
        #expect((json["navigation_restore_reason"] as? String ?? "").contains("track list changed"), "\(json)")
    }

    @Test("a track step Logic ignored after coming to the front is repeated once its page is sent again")
    func ignoredStepIsRepeated() async {
        let link = CapturedSurface()
        let channel = makeChannel(link, strip: strip)
        _ = await channel.execute(operation: "plugin.get_inventory", params: ["track": "2"])
        // Logic comes to the front between the operation's own page message and its first step.
        await link.losePageAfterNextPage()
        let result = await channel.execute(operation: "plugin.set_bypass_verified", params: ["slot": "1", "bypassed": "true"])
        #expect(result.isSuccess, "\(result.message)")
        #expect(await link.presses("/3/track+") == 2, "one ignored, one repeated")
        #expect(await link.bypassPresses() == ["/3/insertbypass/11/1"])
    }

    @Test("a surface that stays deaf is refused with nothing written, and Accessibility may act")
    func deafSurfaceIsRefused() async throws {
        let link = CapturedSurface()
        let channel = makeChannel(link, strip: strip)
        _ = await channel.execute(operation: "plugin.get_inventory", params: ["track": "2"])
        await link.losePage(forever: true)
        let result = await channel.execute(operation: "plugin.set_bypass_verified", params: ["slot": "1", "bypassed": "true"])
        let json = envelope(result)
        #expect(json["error"] as? String == "surface_not_applicable", "\(json)")
        #expect((json["hint"] as? String ?? "").contains("did not answer a track step"))
        let wrote = try #require(json["write_attempted"] as? Bool)
        #expect(!wrote)
        #expect(result.isNotSent)
        #expect(await link.bypassPresses().isEmpty)
        #expect(await link.arrangeSelection() == [2])
    }

    @Test("a newly connected surface is waited for until Logic names a track, or the refusal says it is not ready")
    func firstPagesAreUnanswered() async {
        let slow = CapturedSurface()
        await slow.connectSlowly(ignoring: 3)
        let read = await makeChannel(slow, readyMs: 2_000).execute(operation: "plugin.get_inventory", params: ["track": "3"])
        #expect(read.isSuccess, "\(read.message)")
        let silent = CapturedSurface()
        await silent.connectSlowly(ignoring: .max)
        let refused = await makeChannel(silent, readyMs: 100).execute(operation: "plugin.get_inventory", params: ["track": "3"])
        #expect((envelope(refused)["hint"] as? String ?? "").contains("surface not ready"), "\(refused.message)")
    }

    @Test("a refusal before any write says so, also when the selection could not be proved restored")
    func refusalBeforeWriteSaysSo() async throws {
        for stuck in [false, true] {
            let link = CapturedSurface()
            if stuck { await link.stickArrange() }
            let json = envelope(await makeChannel(link, strip: strip)
                .execute(operation: "plugin.set_bypass_verified", params: ["slot": "11", "bypassed": "true"]))
            #expect((json["hint"] as? String ?? "").contains("is empty"), "\(json)")
            let wrote = try #require(json["write_attempted"] as? Bool)
            #expect(!wrote, "stuck \(stuck)")
            #expect(json["error"] as? String == (stuck ? "readback_unavailable" : "surface_not_applicable"))
        }
    }

    @Test("a shelf Q write is proved by the step Logic rounds it to, and the held value is reported", arguments: [
        (1.0, "1.00"), (0.71, "0.71"), (2.0, "2.00"),
    ])
    func shelfQIsRounded(_ value: Double, _ display: String) async throws {
        let channel = makeChannel(CapturedSurface())
        // The second time the value is already held, so Logic resends it only after a nudge.
        for pass in 1...2 {
            let json = envelope(await channel.execute(operation: "plugin.set_eq_band_verified", params: shelfQ(value)))
            #expect(json["state"] as? String == "A", "pass \(pass): \(json)")
            #expect(json["observed_display"] as? String == display)
            let held = try #require(json["observed_control"] as? Double)
            #expect(CapturedSurface.shelfQ(Int((held * 52).rounded())) == display)
            #expect(abs(held * 52 - (held * 52).rounded()) < 0.001, "a value Logic holds is on its grid")
        }
        #expect(OSCChannel.landing("/4/loslvq", 0.7792) == 41.0 / 52)
        #expect(OSCChannel.landing("/4/lowq", 0.7792) == 0.7792, "only the measured controls are rounded")
    }

    @Test("a shelf Q Logic has no step for is a mismatch, put back")
    func shelfQBetweenSteps() async throws {
        let json = envelope(await makeChannel(CapturedSurface()).execute(operation: "plugin.set_eq_band_verified", params: shelfQ(1.05)))
        #expect(json["error"] as? String == "readback_mismatch", "\(json)")
        let restored = try #require(json["restored"] as? Bool)
        #expect(restored)
    }

    @Test("play, sent 260 s ago, is not presented as the current state")
    func staleTransportEchoHasNoCurrentValue() throws {
        let now = Date()
        let snapshot = OSCChannel.echoSnapshot(["/1/play": OSCEcho(sequence: 1, arguments: [.float(0)], receivedAt: now.addingTimeInterval(-260))],
                                               maxAgeMs: 5_000, now: now)
        let transport = try #require(snapshot["transport"] as? [String: Any])
        let playing = try #require(transport["playing"] as? [String: Any])
        #expect(playing["value"] is NSNull)
        let last = try #require(playing["last_value"] as? Bool), stale = try #require(playing["stale"] as? Bool)
        #expect(!last)
        #expect(stale)
    }
}
