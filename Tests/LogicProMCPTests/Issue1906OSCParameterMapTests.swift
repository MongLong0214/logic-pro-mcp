import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// Logic's surface with every Channel EQ control on page 4, sent at once and de-duplicated.
private actor ChannelEQSurface: OSCSurfaceLink {
    var tracks: [String]
    var selected: Int
    var inserts: [[String]]
    /// Page-4 display addresses Logic never sends (an address map that does not match).
    var silent: Set<String> = []
    private var lastSent: [String: [OSCArgument]] = [:]
    private var cache: [String: OSCEcho] = [:]
    private var seq: UInt64 = 0
    private var page = 1
    /// The next track step lands, but Logic sends its echo only later (on the next pause).
    var lateTrackSteps = 0
    private var latePushAt: Date?
    /// Tracks whose EQ is set alike share a setting; default: every track its own.
    private var settings: [Int: Int] = [:]
    func setEQ(track: Int, setting: Int) { settings[track] = setting }
    /// Answers whose fourth EQ value is lost.
    private var losingAnswers = 0
    func loseAValue(inAnswers count: Int) { losingAnswers = count }
    /// Every page-4 answer comes in two datagrams, and the one with the controls is lost.
    private var losingControls = false
    func loseControls() { losingControls = true }
    func setLateTrackSteps(_ count: Int) { lateTrackSteps = count }

    init(tracks: [String], selected: Int, inserts: [[String]], silent: Set<String> = []) {
        self.tracks = tracks
        self.selected = selected
        self.inserts = inserts.map { $0 + Array(repeating: "", count: 12 - $0.count) }
        self.silent = silent
    }

    func headerNames() -> [Int: String] { Dictionary(uniqueKeysWithValues: tracks.enumerated().map { ($0, $1) }) }
    func selectedTrack() -> Int { selected }

    private func emit(_ address: String, _ arguments: [OSCArgument]) {
        guard !silent.contains(address), lastSent[address] != arguments else { return }
        lastSent[address] = arguments
        seq += 1
        cache[address] = OSCEcho(sequence: seq, arguments: arguments)
    }

    private func push() {
        switch page {
        case 3:
            emit("/3/trackname", [.string(tracks[selected])])
            emit("/3/track#", [.string(String(selected + 1))])
            for slot in 0..<12 { emit("/3/insertname\(slot + 1)", [.string(inserts[selected][slot])]) }
        case 4:
            emit("/4/trackname", [.string(tracks[selected])])
            emit("/4/track#", [.string(String(selected + 1))])
            // A strip without a Channel EQ blanks the page.
            let hasEQ = inserts[selected].contains("Channel EQ"), setting = settings[selected] ?? selected
            let lose = losingAnswers > 0 && hasEQ
            if lose { losingAnswers -= 1 }
            for (index, row) in OSCChannel.channelEQStateAddresses.enumerated() {
                let control: [OSCArgument] = [.float(hasEQ ? Float(index + setting) / 64 : 0)]
                let display: [OSCArgument] = [.string(hasEQ ? String(100 + index + setting) : "")]
                if lose, index == 3 { lastSent[row.control] = control; lastSent[row.display] = display }
                if losingControls, hasEQ { lastSent[row.control] = control }
                emit(row.control, control)
                emit(row.display, display)
            }
        default: break
        }
    }

    func start() async throws {}
    func stop() async {}
    func isConnected() async -> Bool { true }
    func sequence() async -> UInt64 { seq }
    func latest(_ address: String) async -> OSCEcho? { cache[address] }
    func pause(milliseconds: Int) async {
        if let due = latePushAt, Date() >= due { latePushAt = nil; push() }
        await Task.yield()
    }

    func send(_ address: String, _ arguments: [OSCArgument]) async -> Bool {
        switch address {
        case "/3", "/4": page = Int(address.dropFirst()) ?? page
        case "/3/track+", "/4/track+": selected = min(tracks.count - 1, selected + 1)
        case "/3/track-", "/4/track-": selected = max(0, selected - 1)
        default: break
        }
        if address.hasPrefix("/3/track"), lateTrackSteps > 0 {
            lateTrackSteps -= 1
            // Later than the whole step window (4 × 150 ms echo timeout + latency bound).
            latePushAt = Date().addingTimeInterval(1.2)
            return true
        }
        push()
        return true
    }
}

private let mapProjectPath = "/tmp/issue1906-osc-map.logicx"

private func mapChannel(_ link: any OSCSurfaceLink, headers: @escaping @Sendable () async -> [Int: String]?,
                        logic: (count: Int, version: String?) = (1, "13.0"),
                        frontDocument: String? = mapProjectPath, echoTimeoutMs: Int = 150) -> OSCChannel {
    OSCChannel(link: link, host: OSCChannel.Host(
        enabled: { true },
        trackNames: headers,
        boundStrip: { nil },
        frontDocumentPath: { frontDocument },
        enable: {},
        pageSettleMs: 20,
        echoTimeoutMs: echoTimeoutMs,
        quietMs: 40,
        parameterSpec: { pluginID, key in
            pluginID == "logic.stock.effect.compressor" && key == "threshold"
                ? .init(displayName: "Threshold", unit: "%", tolerance: 1) : nil
        },
        logicInstances: { logic }
    ))
}


private func paramRequest(plugin: String = "Compressor", param: String, value: Double? = nil,
                          unit: String? = OSCChannel.controlUnit, insert: Int = 0) -> [String: String] {
    var params = ["track": "0", "insert": String(insert), "plugin": plugin, "param": param,
                  "mode": "duplicate_applyback", "project_expected_path": mapProjectPath]
    if let value { params["value"] = String(value) }
    if let unit { params["unit"] = unit }
    return params
}

private func body(_ result: ChannelResult) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any] ?? [:]
}

@Suite("#1906 WP2 — OSC parameter index map, echo reads and plans")
struct Issue1906OSCParameterMapTests {
    // MARK: Index map and identity fixtures

    @Test("the index map finds a name on its page, reports duplicates and unknown names")
    func indexMapLookup() {
        var map = PluginParamIndexMap(pluginName: "*Compressor")
        map.record(page: 1, names: [1: "Attack", 2: "Threshold", 3: " "])
        map.record(page: 2, names: [1: "Ratio", 2: "Make Up"])
        #expect(map.pluginName == "Compressor")
        #expect(map.pageCount == 2)
        #expect(map.parameterNames == ["Attack", "Threshold", "Ratio", "Make Up"])
        #expect(map.lookup(["threshold"]) == .found(.init(page: 1, slot: 2)))
        #expect(map.lookup(["MAKEUP"]) == .found(.init(page: 2, slot: 2)))
        #expect(map.lookup(["Knee"]) == .unknown)
        map.record(page: 3, names: [5: "Ratio"])
        #expect(map.lookup(["Ratio"]) == .ambiguous([.init(page: 2, slot: 1), .init(page: 3, slot: 5)]))
        let korean = PluginParamIndexMap(pluginName: "Compressor", pages: [1: [1: "어택", 2: "스레숄드"]])
        #expect(korean.lookup(["스레숄드"]) == .found(.init(page: 1, slot: 2)))
    }

    @Test("Logic's clamped last page shows a parameter twice: one parameter, not ambiguous (LB-43)")
    func clampedLastPageIsOneParameter() {
        // Compressor on Logic 13, read live (live1906/p2 osctee16.bin): page 2 is parameters 5…20.
        let page1 = ["CirctTyp", "Thrs", "Ratio", "Attack", "Release", "Auto Rel", "Make Up", "AutoGain",
                     "Knee", "Peak/RMS", "LimitrOn", "LimtThrs", "Distrton", "Mix", "SiChDetc", "State"]
        let page2 = Array(page1[4...]) + ["Mode", "Freq", "Q", "Gain"]
        func slots(_ names: [String]) -> [Int: String] {
            Dictionary(uniqueKeysWithValues: names.enumerated().map { ($0.offset + 1, $0.element) })
        }
        var map = PluginParamIndexMap(pluginName: "Compressor (s/s)")
        map.record(page: 1, names: slots(page1))
        map.record(page: 2, names: slots(page2))
        #expect(map.lookup(["Knee"]) == .found(.init(page: 1, slot: 9)))
        #expect(map.lookup(["Freq"]) == .found(.init(page: 2, slot: 14)))
        #expect(map.parameterIndex(of: .init(page: 2, slot: 5)) == 9)
        #expect(map.parameterNames == page1 + ["Mode", "Freq", "Q", "Gain"])
        #expect(!map.isLast(1))
        #expect(map.isLast(2))
        // Channel EQ, read live 2026-12-23: 42 parameters, the 39th blank; page 3 is parameters 27…42.
        var equaliser = PluginParamIndexMap(pluginName: "Channel EQ")
        let names = (1...42).map { $0 == 39 ? "" : "E\($0)" }
        func page(_ start: Int) -> [Int: String] { slots((0..<16).map { names[start + $0] }) }
        equaliser.record(page: 1, names: page(0)); equaliser.record(page: 2, names: page(16)); equaliser.record(page: 3, names: page(26))
        #expect(equaliser.lookup(["E27"]) == .found(.init(page: 2, slot: 11)))
        #expect(equaliser.lookup(["E32"]) == .found(.init(page: 2, slot: 16)))
        #expect(equaliser.parameterIndex(of: .init(page: 3, slot: 16)) == 42)
        #expect(equaliser.parameterNames.count == 41)
        #expect(equaliser.isLast(3))
        // A page that does not repeat the previous one in order stays distinct parameters.
        var other = PluginParamIndexMap(pluginName: "X")
        other.record(page: 1, names: slots(page1))
        other.record(page: 2, names: slots(page2.reversed()))
        if case .ambiguous = other.lookup(["Knee"]) {} else { Issue.record("distinct pages must stay ambiguous") }
    }

    @Test("plug-in identity: Linear Phase EQ is never Channel EQ; a bypassed name still matches")
    func pluginIdentity() throws {
        let channelEQ = try #require(OSCPluginTarget(requested: "Channel EQ"))
        #expect(channelEQ.matches(surfaceName: "Channel EQ"))
        #expect(channelEQ.matches(surfaceName: "*Channel EQ"))
        #expect(!channelEQ.matches(surfaceName: "Linear Phase EQ"))
        let linear = try #require(OSCPluginTarget(requested: "Linear Phase EQ"))
        #expect(linear.pluginID == nil)
        #expect(linear.matches(surfaceName: "Linear Phase EQ"))
        #expect(!linear.matches(surfaceName: "Channel EQ"))
        #expect(OSCPluginTarget(requested: "  ") == nil)
        for name in ["Sampler", "ChromaVerb", "logic.stock.effect.chromaverb"] {
            #expect(PluginParamIndexMaps.pageAccessUnverified(try #require(OSCPluginTarget(requested: name))), "\(name)")
        }
        #expect(!PluginParamIndexMaps.pageAccessUnverified(channelEQ))
    }

    @Test("OSC wire fixtures: a parameter write and a parameter name decode byte for byte")
    func wireFixtures() throws {
        let write = OSCCodec.encode(OSCMessage(address: "/3/par2", arguments: [.float(0.25)]))
        #expect(Array(write) == Array("/3/par2\0".utf8) + Array(",f\0\0".utf8) + [0x3E, 0x80, 0x00, 0x00])
        let name = Data("/3/parname1\0".utf8) + Data(",s\0\0".utf8) + Data("Threshold\0\0\0".utf8)
        #expect(try OSCCodec.decode(name) == [OSCMessage(address: "/3/parname1", arguments: [.string("Threshold")])])
        let page = OSCCodec.encode(OSCMessage(address: "/3/page#", arguments: [.string("2")]))
        #expect(try OSCCodec.decode(page).first?.arguments.first?.text == "2")
    }

    @Test("every Channel EQ band and parameter with a display unit has a page-4 address")
    func everyEQBandHasAnAddress() {
        let rows = OSCChannel.channelEQStateAddresses
        // 8 frequencies, 8 Qs and the six gain bands; the cut bands' order has no display unit.
        #expect(rows.count == 22)
        #expect(Set(rows.map(\.control)).count == rows.count)
        #expect(Set(rows.map(\.display)).count == rows.count)
        for entry in ChannelEQBandCatalog.parameters where entry.displayUnit != nil {
            #expect(OSCChannel.eqAddresses(band: entry.bandName, parameter: entry.parameterName) != nil, "\(entry.displayName)")
        }
    }

    // MARK: set / get beyond the catalog

    @Test("a parameter outside the catalog on page 2 is written from Logic's echo and the map is learned")
    func writeAnyParameter() async throws {
        let fake = DelayedLogicSurface(tracks: ["Bass"], selected: 0, inserts: [["Compressor"]],
                                       parameterPages: [["Attack", "Threshold"], ["Ratio", "Knee"]])
        let channel = mapChannel(fake, headers: { await fake.headerNames() })
        let result = await channel.execute(operation: "plugin.set_param_verified", params: paramRequest(param: "Knee", value: 0.3))
        #expect(result.isSuccess, "\(result.message)")
        let json = body(result)
        #expect(json["state"] as? String == "A")
        #expect(json["verify_source"] as? String == "osc_echo")
        let identity = try #require(json["target_identity"] as? [String: Any])
        #expect(identity["surface_parameter_page"] as? Int == 2)
        #expect(identity["surface_parameter_slot"] as? Int == 2)
        let knee = try #require(await fake.parameter("Knee"))
        #expect(abs(knee - 0.3) < 0.005)
        #expect(await fake.parameter("Ratio") == nil)
        let map = try #require(await channel.learnedMap("Compressor"))
        #expect(map.lookup(["Attack"]) == .found(.init(page: 1, slot: 1)))
        #expect(map.lookup(["Knee"]) == .found(.init(page: 2, slot: 2)))
    }

    @Test("Gain is read back in dB to the step Logic shows; a unit with no known step has no spec")
    func gainHasADisplaySpec() throws {
        let key = try #require(VerifiedPluginCatalog.canonicalParamKey(pluginID: "logic.stock.effect.gain", alias: "gain_db"))
        let spec = try #require(OSCChannel.catalogParameterSpec(pluginID: "logic.stock.effect.gain", paramKey: key))
        #expect(spec.unit == "dB")
        #expect(spec.tolerance == 0.05)
        #expect(OSCChannel.catalogParameterSpec(pluginID: "logic.stock.effect.compressor", paramKey: "knee") == nil)
    }

    @Test("a non-catalog plug-in (Linear Phase EQ) is addressed by its surface name")
    func nonCatalogPlugin() async {
        let fake = DelayedLogicSurface(tracks: ["Bass"], selected: 0, inserts: [["Linear Phase EQ"]],
                                       parameterPages: [["Low Cut", "Gain"]])
        let result = await mapChannel(fake, headers: { await fake.headerNames() })
            .execute(operation: "plugin.set_param_verified", params: paramRequest(plugin: "Linear Phase EQ", param: "Gain", value: 0.7, unit: nil))
        #expect(result.isSuccess, "\(result.message)")
        #expect(abs((await fake.parameter("Gain") ?? 0) - 0.7) < 0.005)
    }

    @Test("Korean parameter names are matched as Logic shows them")
    func koreanNames() async {
        let fake = DelayedLogicSurface(tracks: ["베이스"], selected: 0, inserts: [["Compressor"]],
                                       parameterPages: [["어택", "스레숄드"]])
        let result = await mapChannel(fake, headers: { await fake.headerNames() })
            .execute(operation: "plugin.set_param_verified", params: paramRequest(param: "어택", value: 0.2))
        #expect(result.isSuccess, "\(result.message)")
        #expect(abs((await fake.parameter("어택") ?? 0) - 0.2) < 0.005)
    }

    @Test("a parameter on no OSC page is refused before any value is sent")
    func parameterNotOnAnyPage() async {
        let fake = DelayedLogicSurface(tracks: ["Bass"], selected: 0, inserts: [["Compressor"]],
                                       parameterPages: [["Attack"], ["Ratio"]])
        let result = await mapChannel(fake, headers: { await fake.headerNames() })
            .execute(operation: "plugin.set_param_verified", params: paramRequest(param: "Sidechain Filter", value: 0.5))
        #expect(body(result)["error"] as? String == "surface_not_applicable")
        #expect(result.isNotSent)
        #expect(await fake.sends("/3/par").isEmpty)
        #expect(await fake.currentParameterPage() == 0, "the page walk was not walked back")
    }

    @Test("Sampler and ChromaVerb have no measured pages: refused with nothing sent", arguments: ["Sampler", "ChromaVerb"])
    func unverifiedPlugins(_ plugin: String) async {
        let fake = DelayedLogicSurface(tracks: ["Bass"], selected: 0, inserts: [[plugin]], parameterPages: [["Mix"]])
        let result = await mapChannel(fake, headers: { await fake.headerNames() })
            .execute(operation: "plugin.set_param_verified", params: paramRequest(plugin: plugin, param: "Mix", value: 0.5))
        #expect(body(result)["error"] as? String == "surface_not_applicable")
        #expect((body(result)["hint"] as? String ?? body(result)["message"] as? String ?? result.message).contains("unverified"))
        #expect(await fake.sent.isEmpty)
    }

    @Test("a control value outside 0…1 is refused before anything is sent")
    func controlRange() async {
        let fake = DelayedLogicSurface(tracks: ["Bass"], selected: 0, inserts: [["Compressor"]], parameterPages: [["Knee"]])
        let result = await mapChannel(fake, headers: { await fake.headerNames() })
            .execute(operation: "plugin.set_param_verified", params: paramRequest(param: "Knee", value: 1.5))
        #expect(body(result)["error"] as? String == "surface_not_applicable")
        #expect(await fake.sent.isEmpty)
    }

    @Test("get_param reads the echoed value, names the bypassed insert and restores the page")
    func readFromEcho() async throws {
        let fake = DelayedLogicSurface(tracks: ["Bass"], selected: 0, inserts: [["Compressor"]],
                                       parameterPages: [["Attack"], ["Ratio", "Knee"]])
        _ = await fake.send("/3/insertbypass/12/1", [.float(1)]) // the insert is bypassed
        await fake.pause(milliseconds: 30)
        let result = await mapChannel(fake, headers: { await fake.headerNames() })
            .execute(operation: "plugin.get_param_verified", params: paramRequest(param: "Knee"))
        #expect(result.isSuccess, "\(result.message)")
        let json = body(result)
        #expect(json["operation"] as? String == "logic_plugins.get_param_verified")
        #expect(json["parameter_read_status"] as? String == "read")
        #expect(json["raw_unit"] as? String == OSCChannel.controlUnit)
        #expect(abs((json["observed_raw"] as? Double ?? -1) - 0.5) < 0.005)
        let flag1 = try #require(json["write_attempted"] as? Bool)
        #expect(!flag1)
        let flag2 = try #require(json["navigation_restored"] as? Bool)
        #expect(flag2)
        let identity = try #require(json["target_identity"] as? [String: Any])
        let flag3 = try #require(identity["insert_bypassed"] as? Bool)
        #expect(flag3)
        #expect(await fake.currentParameterPage() == 0)
        #expect(await fake.sends("/3/par").isEmpty, "a read wrote a value")
    }

    @Test("a one-page plug-in is read again and again when the neighbour track has the same one, so Logic resends no name", arguments: [
        ["Gain"], ["Gain", "Compressor"],
    ])
    func onePagePluginBesideTheSamePlugin(_ inserts: [String]) async throws {
        // Live 2026-12-22: a step from Gain (m/m) to Gain (s/s) sent pluginname, par1 and value1, not parname1.
        let fake = DelayedLogicSurface(tracks: ["Bass", "Keys"], selected: 0, inserts: [inserts, ["Gain"]], parameterPages: [["Gain"]])
        let channel = mapChannel(fake, headers: { await fake.headerNames() })
        for value in [0.5, 0.5, 0.7] {
            await fake.setParameter("Gain", value)
            let result = await channel.execute(operation: "plugin.get_param_verified", params: paramRequest(plugin: "Gain", param: "Gain"))
            #expect(result.isSuccess, "\(result.message)")
            let observed = try #require(body(result)["observed_raw"] as? Double)
            #expect(abs(observed - value) < 0.005, "a value from an earlier read was reported")
            #expect(await fake.sends("/3/par").isEmpty)
            #expect(await fake.selectedTrack() == 0)
        }
    }

    @Test("values arrive, a changed name is lost: the write goes to the slot Logic names again, never to the remembered one")
    func lostNameIsAskedForAgain() async throws {
        let fake = DelayedLogicSurface(tracks: ["Bass", "Keys"], selected: 0, inserts: [["Gain"], ["Gain"]], parameterPages: [["Gain", "Balance"]])
        let channel = mapChannel(fake, headers: { await fake.headerNames() })
        _ = await channel.execute(operation: "plugin.get_param_verified", params: paramRequest(plugin: "Gain", param: "Gain"))
        // The two parameters trade places, and the answer that says so arrives without its names.
        await fake.setParameterPages([["Balance", "Gain"]])
        await fake.loseNames(inAnswers: 1)
        let result = await channel.execute(operation: "plugin.set_param_verified", params: paramRequest(plugin: "Gain", param: "Gain", value: 0.3))
        #expect(result.isSuccess, "\(result.message)")
        #expect(abs((await fake.parameter("Gain") ?? 0) - 0.3) < 0.005)
        #expect(await fake.parameter("Balance") == nil, "the write went to the slot the lost name was remembered at")
    }

    @Test("names that never arrive again: read and write are refused, and nothing is written")
    func namesLostForGoodAreRefused() async throws {
        let fake = DelayedLogicSurface(tracks: ["Bass", "Keys"], selected: 0, inserts: [["Gain"], ["Gain"]], parameterPages: [["Gain", "Balance"]])
        let channel = mapChannel(fake, headers: { await fake.headerNames() })
        _ = await channel.execute(operation: "plugin.get_param_verified", params: paramRequest(plugin: "Gain", param: "Gain"))
        await fake.setParameterPages([["Balance", "Gain"]])
        await fake.loseNames(inAnswers: .max)
        for operation in ["plugin.set_param_verified", "plugin.get_param_verified"] {
            let result = await channel.execute(operation: operation, params: paramRequest(plugin: "Gain", param: "Gain", value: 0.3))
            let json = body(result)
            #expect(json["error"] as? String == "surface_not_applicable", "\(result.message)")
            let wrote = try #require(json["write_attempted"] as? Bool)
            #expect(!wrote)
        }
        #expect(await fake.sends("/3/par").isEmpty)
        #expect(await fake.selectedTrack() == 0)
    }

    /// Track 2's Gain at one value, track 3's at another; the value message of track 3 is lost, and
    /// what the surface still holds is track 2's.
    private static func neighbours(_ pages: [[String]] = [["Gain"]]) -> DelayedLogicSurface {
        DelayedLogicSurface(tracks: ["Bass", "Keys"], selected: 1, inserts: [["Gain"], ["Gain"]], parameterPages: pages)
    }

    @Test("a neighbour's value is never reported as this track's: a lost value is asked for again, then refused", arguments: [1, 2, .max])
    func lostValueIsNotTheNeighbours(_ lost: Int) async throws {
        let fake = Self.neighbours()
        await fake.setParameter("Gain", track: 1, 0.2)
        await fake.setParameter("Gain", track: 0, 0.8)
        let channel = mapChannel(fake, headers: { await fake.headerNames() })
        _ = await channel.execute(operation: "plugin.get_param_verified", params: paramRequest(plugin: "Gain", param: "Gain"))
        await fake.loseValues(track: 0, answers: lost)
        for operation in ["plugin.get_param_verified", "plugin.plan_parameter_changes", "plugin.set_param_verified"] {
            if lost != .max { await fake.loseValues(track: 0, answers: lost) }
            var params = paramRequest(plugin: "Gain", param: "Gain", value: 0.8)
            params["changes"] = #"[{"param":"Gain","value":0.8,"unit":"osc_control"}]"#
            let result = await channel.execute(operation: operation, params: params)
            let json = body(result), entry = (json["entries"] as? [[String: Any]])?.first
            let observed = json["observed_raw"] as? Double ?? entry?["observed_before"] as? Double ?? json["observed_control"] as? Double
            if let observed { #expect(abs(observed - 0.8) < 0.005, "\(operation) lost \(lost): track 2's value was reported") }
            if lost == 1 { #expect(result.isSuccess, "\(operation): \(result.message)") }
            if lost == .max {
                #expect(json["state"] as? String != "A", "\(operation): \(result.message)")
                #expect(observed == nil)
            }
        }
        #expect(await fake.parameter("Gain", track: 0) == 0.8)
        #expect(await fake.parameter("Gain", track: 1) == 0.2)
        if lost == .max { #expect(await fake.sends("/3/par").isEmpty) }
    }

    @Test("a value lost on the second page is asked for on that page")
    func lostValueOnTheSecondPage() async throws {
        let fake = Self.neighbours([["Attack", "Knee"], ["Mix", "Depth"]])
        await fake.setParameter("Depth", track: 1, 0.2)
        await fake.setParameter("Depth", track: 0, 0.8)
        let channel = mapChannel(fake, headers: { await fake.headerNames() })
        _ = await channel.execute(operation: "plugin.get_param_verified", params: paramRequest(plugin: "Gain", param: "Depth"))
        // Lost: the answer to the step onto the track, and the one that turns to page 2.
        await fake.loseValues(track: 0, answers: 2)
        let result = await channel.execute(operation: "plugin.get_param_verified", params: paramRequest(plugin: "Gain", param: "Depth"))
        #expect(result.isSuccess, "\(result.message)")
        let json = body(result)
        #expect(abs((json["observed_raw"] as? Double ?? -1) - 0.8) < 0.005)
        let identity = try #require(json["target_identity"] as? [String: Any])
        #expect(identity["surface_parameter_page"] as? Int == 2)
        #expect(await fake.currentParameterPage() == 0, "the page was not turned back")
    }

    @Test("a control at 0 is State A: Logic leaves the number out after a blank page, its text arrives", arguments: [0.0, 0.5])
    func controlAtZeroAndEqualNeighbours(_ value: Double) async throws {
        let fake = Self.neighbours()
        await fake.setParameter("Gain", track: 0, value)
        await fake.setParameter("Gain", track: 1, value)
        let channel = mapChannel(fake, headers: { await fake.headerNames() })
        for _ in 1...3 {
            let json = body(await channel.execute(operation: "plugin.get_param_verified", params: paramRequest(plugin: "Gain", param: "Gain")))
            #expect(json["state"] as? String == "A", "\(json)")
            #expect(json["observed_raw"] as? Double == value)
            #expect(json["observed_display"] as? String == DelayedLogicSurface.percent(value))
        }
    }

    @Test("Channel EQ: a value the one neighbour shares is proved by the other; one both share, or lost for good, is refused", arguments: [
        ("both differ", 1, 3, 0, true), ("the right one is the same", 1, 2, 0, true), ("both are the same", 2, 2, 0, false),
        ("one answer lost", 1, 3, 1, true), ("every answer lost", 1, 3, 1_000, false),
    ])
    func channelEQValuesArrive(_ name: String, _ left: Int, _ right: Int, _ lost: Int, _ proved: Bool) async throws {
        let fake = ChannelEQSurface(tracks: ["Drums", "Bass", "Keys"], selected: 0, inserts: [["Channel EQ"], ["Channel EQ"], ["Channel EQ"]])
        for (track, setting) in [(0, left), (1, 2), (2, right)] { await fake.setEQ(track: track, setting: setting) }
        let channel = mapChannel(fake, headers: { await fake.headerNames() })
        let params = ["track": "1", "insert": "0", "plugin": "Channel EQ", "project_expected_path": mapProjectPath]
        _ = await channel.execute(operation: "plugin.get_channel_eq_state_verified", params: params)
        await fake.loseAValue(inAnswers: lost)
        let result = await channel.execute(operation: "plugin.get_channel_eq_state_verified", params: params)
        if proved {
            #expect(result.isSuccess, "\(name): \(result.message)")
        } else {
            #expect(!result.isSuccess, "\(name): \(result.message)")
        }
        if let bands = body(result)["bands"] as? [[String: Any]] {
            #expect(bands.map { $0["observed_display"] as? String } == (0..<22).map { String(102 + $0) }, "\(name)")
        } else {
            #expect(!proved, "\(name)")
        }
        #expect(await fake.selectedTrack() == 0, "\(name)")
    }

    @Test("Channel EQ: a control lost with its part of the answer is unknown, never 0, and nothing is written from it")
    func lostEQControlIsNotZero() async throws {
        // The neighbour has no EQ, so its page leaves every control at 0.
        let fake = ChannelEQSurface(tracks: ["Bass", "Keys"], selected: 1, inserts: [["Channel EQ"], []])
        await fake.setEQ(track: 0, setting: 5)
        await fake.loseControls()
        let channel = mapChannel(fake, headers: { await fake.headerNames() })
        for _ in 1...2 {
            let result = await channel.execute(operation: "plugin.get_channel_eq_state_verified",
                params: ["track": "0", "insert": "0", "plugin": "Channel EQ", "project_expected_path": mapProjectPath])
            #expect(result.isSuccess, "\(result.message)")
            let bands = try #require(body(result)["bands"] as? [[String: Any]])
            #expect(bands.map { $0["observed_display"] as? String } == (0..<22).map { String(105 + $0) })
            #expect(bands.allSatisfy { $0["observed_control"] is NSNull })
        }
        let write = body(await channel.execute(operation: "plugin.set_eq_band_verified", params: [
            "track": "0", "insert": "0", "band": "Peak 1", "parameter": "Gain", "value": "3", "unit": "dB",
            "mode": "duplicate_applyback", "project_expected_path": mapProjectPath]))
        #expect(write["state"] as? String == "C", "\(write)")
        let wrote = try #require(write["write_attempted"] as? Bool)
        #expect(!wrote)
        #expect((write["hint"] as? String ?? "").contains("no start position"), "\(write)")
    }

    // MARK: Plans

    @Test("plan: known names are diffed from the echo, unknown names reported, nothing written")
    func planAgainstMap() async throws {
        let fake = DelayedLogicSurface(tracks: ["Bass"], selected: 0, inserts: [["Compressor"]],
                                       parameterPages: [["Attack", "Threshold"], ["Ratio", "Knee"]])
        let changes = #"[{"param":"Ratio","value":0.5,"unit":"osc_control"},{"param":"Bogus","value":1,"unit":"osc_control"},{"param":"Attack","value":0.9,"unit":"osc_control"}]"#
        var params = paramRequest(param: "-")
        params["param"] = nil
        params["unit"] = nil
        params["changes"] = changes
        let result = await mapChannel(fake, headers: { await fake.headerNames() })
            .execute(operation: "plugin.plan_parameter_changes", params: params)
        #expect(result.isSuccess, "\(result.message)")
        let json = body(result)
        #expect(json["state"] as? String == "B")
        let flag4 = try #require(json["complete"] as? Bool)
        #expect(!flag4)
        let flag5 = try #require(json["application_authorized"] as? Bool)
        #expect(!flag5)
        let entries = try #require(json["entries"] as? [[String: Any]])
        let status = Dictionary(uniqueKeysWithValues: entries.map { ($0["param"] as? String ?? "", $0["status"] as? String ?? "") })
        #expect(status == ["Ratio": "unchanged", "Bogus": "unknown_parameter", "Attack": "change"])
        #expect(json["index_map_parameters"] as? [String] == ["Attack", "Threshold", "Ratio", "Knee"])
        #expect(await fake.sends("/3/par").isEmpty)
        #expect(await fake.currentParameterPage() == 0)
    }

    // MARK: Channel EQ state

    @Test("Channel EQ state reads all 22 controls from the echo")
    func channelEQState() async throws {
        let fake = ChannelEQSurface(tracks: ["Drums", "Bass"], selected: 0, inserts: [["Gain"], ["Channel EQ"]])
        let result = await mapChannel(fake, headers: { await fake.headerNames() }).execute(
            operation: "plugin.get_channel_eq_state_verified",
            params: ["track": "1", "insert": "0", "plugin": "Channel EQ", "project_expected_path": mapProjectPath])
        #expect(result.isSuccess, "\(result.message)")
        let bands = try #require(body(result)["bands"] as? [[String: Any]])
        #expect(bands.count == 22)
        #expect(await fake.selectedTrack() == 0, "the selection was not walked back")
    }

    @Test("a track step Logic answers late is found by sending the page again, and walked back")
    func lateTrackStepIsWalkedBack() async throws {
        let fake = ChannelEQSurface(tracks: ["Drums", "Bass", "Keys"], selected: 0, inserts: [["Gain"], ["Channel EQ"], []])
        await fake.setLateTrackSteps(1)
        let result = await mapChannel(fake, headers: { await fake.headerNames() }).execute(
            operation: "plugin.get_channel_eq_state_verified",
            params: ["track": "1", "insert": "0", "plugin": "Channel EQ", "project_expected_path": mapProjectPath])
        #expect(result.isSuccess, "\(result.message)")
        #expect(await fake.selectedTrack() == 0, "the late step left another track selected")
    }

    @Test("a second Channel EQ read makes Logic resend page 4 instead of reading old values")
    func secondChannelEQReadIsFresh() async throws {
        let fake = ChannelEQSurface(tracks: ["Drums", "Bass"], selected: 0, inserts: [["Gain"], ["Channel EQ"]])
        let channel = mapChannel(fake, headers: { await fake.headerNames() })
        for pass in 1...2 {
            let result = await channel.execute(operation: "plugin.get_channel_eq_state_verified",
                params: ["track": "1", "insert": "0", "plugin": "Channel EQ", "project_expected_path": mapProjectPath])
            #expect(result.isSuccess, "pass \(pass): \(result.message)")
            #expect(await fake.selectedTrack() == 0)
        }
    }

    @Test("Channel EQ state with an address Logic never sent is an honest refusal")
    func channelEQStateNoEcho() async throws {
        let fake = ChannelEQSurface(tracks: ["Bass"], selected: 0, inserts: [["Channel EQ"]], silent: ["/4/hislvgainval"])
        let result = await mapChannel(fake, headers: { await fake.headerNames() }).execute(
            operation: "plugin.get_channel_eq_state_verified",
            params: ["track": "0", "insert": "0", "plugin": "Channel EQ", "project_expected_path": mapProjectPath])
        let json = body(result)
        #expect(!result.isSuccess)
        #expect(json["osc_read_status"] as? String == "no_echo")
        let flag6 = try #require(json["write_attempted"] as? Bool)
        #expect(!flag6)
    }

    @Test("Channel EQ state and band writes refuse a Linear Phase EQ insert")
    func linearPhaseIsNotChannelEQ() async {
        let fake = ChannelEQSurface(tracks: ["Bass"], selected: 0, inserts: [["Linear Phase EQ"]])
        let channel = mapChannel(fake, headers: { await fake.headerNames() })
        let state = await channel.execute(operation: "plugin.get_channel_eq_state_verified",
            params: ["track": "0", "insert": "0", "plugin": "Channel EQ", "project_expected_path": mapProjectPath])
        let write = await channel.execute(operation: "plugin.set_eq_band_verified", params: [
            "track": "0", "insert": "0", "band": "Peak 1", "parameter": "Frequency", "value": "250", "unit": "Hz",
            "mode": "duplicate_applyback", "project_expected_path": mapProjectPath])
        #expect(body(state)["error"] as? String == "surface_not_applicable")
        #expect(body(write)["error"] as? String == "surface_not_applicable")
    }

    // MARK: Host edge cases

    @Test("no Logic, two Logics, Logic 12, an untitled or another project: refused before anything is sent", arguments: [
        ("Logic not running", 0, "13.0", mapProjectPath as String?),
        ("two Logic processes", 2, "13.0", mapProjectPath),
        ("Logic 12.3", 1, "12.3", mapProjectPath),
        ("unknown version", 1, nil, mapProjectPath),
        ("untitled project", 1, "13.1", nil),
        ("another project in front", 1, "13.1", "/tmp/other.logicx"),
    ] as [(String, Int, String?, String?)])
    func hostGates(_ name: String, _ count: Int, _ version: String?, _ document: String?) async throws {
        for operation in ["plugin.set_param_verified", "plugin.get_param_verified", "plugin.plan_parameter_changes",
                          "plugin.get_channel_eq_state_verified"] {
            let fake = DelayedLogicSurface(tracks: ["Bass"], selected: 0, inserts: [["Channel EQ"]], parameterPages: [["Gain"]])
            var params = paramRequest(plugin: "Channel EQ", param: "Gain", value: 0.5)
            params["changes"] = #"[{"param":"Gain","value":0.5,"unit":"osc_control"}]"#
            let result = await mapChannel(fake, headers: { await fake.headerNames() },
                                          logic: (count, version), frontDocument: document).execute(operation: operation, params: params)
            let json = body(result)
            #expect(json["error"] as? String == "surface_not_applicable", "\(name) \(operation)")
            let flag7 = try #require(json["success"] as? Bool)
            #expect(!flag7, "\(name) \(operation)")
            #expect(json["state"] as? String == "C", "\(name) \(operation)")
            #expect(await fake.sent.isEmpty, "\(name) \(operation)")
        }
    }

    @Test("Only Logic 13 has a measured surface address map")
    func versionGate() {
        #expect(OSCChannel.supportsLogicVersion("13.0"))
        #expect(OSCChannel.supportsLogicVersion("13.1.2"))
        #expect(!OSCChannel.supportsLogicVersion("12.3.1"))
        #expect(!OSCChannel.supportsLogicVersion("130.0"))
        #expect(!OSCChannel.supportsLogicVersion(nil))
    }

    @Test("bypass reaches every insert slot through its own address", arguments: Array(0..<12))
    func bypassEverySlot(_ slot: Int) async {
        let names = (0..<12).map { "Gain \($0)" }
        let fake = DelayedLogicSurface(tracks: ["Bass"], selected: 0, inserts: [names])
        let strip = (name: "Bass", inserts: Dictionary(uniqueKeysWithValues: names.enumerated().map { ($0, $1) }))
        let result = await raceChannel(fake, strip: strip, echoTimeoutMs: 150)
            .execute(operation: "plugin.set_bypass_verified", params: ["slot": String(slot), "bypassed": "true"])
        #expect(result.isSuccess, "slot \(slot): \(result.message)")
        #expect(await fake.isBypassed(track: 0, slot: slot))
        #expect(await fake.sends("/3/insertbypass/") == [OSCChannel.insertBypassAddress(slot: slot)])
    }

    @Test("a stepped parameter that snaps away from the request is a readback mismatch and the start value is put back")
    func steppedParameterMismatch() async throws {
        let fake = DelayedLogicSurface(tracks: ["Bass"], selected: 0, inserts: [["Compressor"]], parameterPages: [["Knee"]])
        await fake.setStepped("Knee", step: 0.25)
        let result = await mapChannel(fake, headers: { await fake.headerNames() })
            .execute(operation: "plugin.set_param_verified", params: paramRequest(param: "Knee", value: 0.7))
        #expect(!result.isSuccess)
        let json = body(result)
        #expect(json["error"] as? String == "readback_mismatch", "\(result.message)")
        let flag8 = try #require(json["write_attempted"] as? Bool)
        #expect(flag8)
        let flag9 = try #require(json["restored"] as? Bool)
        #expect(flag9)
        #expect(abs((await fake.parameter("Knee") ?? 0) - 0.5) < 0.005, "the start value was restored")
    }

    @Test("a bypass press Logic ignores is a readback mismatch, not success")
    func ignoredBypassMismatch() async throws {
        let fake = DelayedLogicSurface(tracks: ["Bass"], selected: 0, inserts: [["Gain"]])
        await fake.setStuckBypass(0)
        let result = await raceChannel(fake, strip: (name: "Bass", inserts: [0: "Gain"]), echoTimeoutMs: 150)
            .execute(operation: "plugin.set_bypass_verified", params: ["slot": "0", "bypassed": "true"])
        #expect(!result.isSuccess)
        let json = body(result)
        #expect(["readback_mismatch", "readback_unavailable"].contains(json["error"] as? String ?? ""), "\(result.message)")
        let flag10 = try #require(json["success"] as? Bool)
        #expect(!flag10)
        #expect(await !fake.isBypassed(track: 0, slot: 0))
    }

    @Test("bypass is refused while Logic is not running")
    func bypassNeedsLogic() async {
        let fake = DelayedLogicSurface(tracks: ["Bass"], selected: 0, inserts: [["Gain"]])
        let result = await mapChannel(fake, headers: { await fake.headerNames() }, logic: (0, nil))
            .execute(operation: "plugin.set_bypass_verified", params: ["slot": "0", "bypassed": "true"])
        #expect(body(result)["error"] as? String == "surface_not_applicable")
        #expect(await fake.sent.isEmpty)
    }
}

@Suite("#1906 follow-up — blocking work stays off the cooperative pool")
struct Issue1906BlockingWorkTests {
    @Test("blocking work runs on the dedicated queue")
    func runsOnDedicatedQueue() async {
        let label = await BlockingWork.run { BlockingWork.currentQueueLabel() }
        #expect(label == "logic-pro-mcp.blocking-process")
    }

    @Test("the body on the queue sees that its caller was cancelled (#2001)")
    func cancellationReachesTheQueue() async {
        let began = DispatchSemaphore(value: 0), asked = DispatchSemaphore(value: 0)
        let work = Task {
            await BlockingWork.run { () -> [Bool] in
                let before = AXHelpers.controlLookupStopped
                began.signal()
                _ = asked.wait(timeout: .now() + 30)
                return [before, AXHelpers.controlLookupStopped, OperationTraceContext.canPrepareMenu]
            }
        }
        await BlockingWork.run { _ = began.wait(timeout: .now() + 30) }
        work.cancel()
        asked.signal()
        #expect(await work.value == [false, true, false])
    }

    @Test("the body on the queue sees the deadline of its call (#2001)")
    func deadlineReachesTheQueue() async {
        for (deadline, stopped) in [(ContinuousClock.now - .seconds(1), true), (ContinuousClock.now + .seconds(600), false)] {
            let seen = await OperationTraceContext.$current.withValue(OperationTraceContext(deadline: deadline)) {
                await BlockingWork.run { AXHelpers.controlLookupStopped }
            }
            #expect(seen == stopped)
        }
    }

    @Test("the Accessibility channel's reads run on its own queue")
    func accessibilityRunsOnItsOwnQueue() async {
        func label(on _: isolated AccessibilityChannel) -> String { BlockingWork.currentQueueLabel() }
        #expect(await label(on: AccessibilityChannel()) == "logic-pro-mcp.AccessibilityChannel")
    }

    /// Only the other async work lets the waits go, so waits that held the async threads would never
    /// be let go. A clock cannot tell that apart from the rest of the suite using those threads.
    @Test("many blocked waits do not hold up other async work")
    func blockedWaitsDoNotStallThePool() async {
        let gate = DispatchSemaphore(value: 0)
        let blockers = (0..<32).map { _ in
            Task { await BlockingWork.run { gate.wait(timeout: .now() + 30) == .success } }
        }
        Task { for _ in blockers { gate.signal() } }
        for blocker in blockers { #expect(await blocker.value) }
    }

    @Test("AppleScript with no Logic answers without spawning anything")
    func appleScriptWithoutLogic() async {
        let result = await AppleScriptChannel.executeAppleScript("return 1", logicPresent: { false })
        #expect(!result.isSuccess)
    }
}

/// #1906 live 12-20: get_param_verified fell back from OSC with "the track, insert, plug-in focus or
/// parameter slot could not be proved", which hid the step. The refusal names it, and for the slot
/// search lists every page read with the names Logic sent for it and why the search stopped.
@Suite("#1906 live — OSC parameter refusals name their step")
struct Issue1906OSCLocateStepTests {
    @Test("a name on no page is refused at parameter_slot with the pages that were read")
    func slotSearchListsPages() async throws {
        let fake = DelayedLogicSurface(tracks: ["Bass"], selected: 0, inserts: [["Compressor"]],
                                       parameterPages: [["Attack", "Threshold"], ["Ratio"]])
        let result = await mapChannel(fake, headers: { await fake.headerNames() })
            .execute(operation: "plugin.get_param_verified", params: paramRequest(param: "Knee"))
        let json = body(result)
        #expect(json["error"] as? String == "surface_not_applicable")
        #expect(json["osc_locate_step"] as? String == "parameter_slot")
        #expect((json["hint"] as? String ?? "").hasPrefix("parameter_slot:"))
        let pages = try #require(json["osc_parameter_pages"] as? [[String: Any]])
        #expect(pages.compactMap { $0["fresh_names"] as? [String] } == [["Attack", "Threshold"], ["Ratio"]])
        #expect((json["osc_slot_search_stop"] as? String ?? "").contains("page+"))
        let restored = try #require(json["navigation_restored"] as? Bool)
        #expect(restored)
    }

    @Test("an insert that is not the plug-in is refused at insert_identity")
    func insertStepIsNamed() async {
        let fake = DelayedLogicSurface(tracks: ["Bass"], selected: 0, inserts: [["Channel EQ"]],
                                       parameterPages: [["Knee"]])
        let json = body(await mapChannel(fake, headers: { await fake.headerNames() })
            .execute(operation: "plugin.get_param_verified", params: paramRequest(param: "Knee")))
        #expect(json["osc_locate_step"] as? String == "insert_identity")
        #expect((json["hint"] as? String ?? "").hasPrefix("insert_identity:"))
    }
}

/// #1906 live 12-22: a State A inventory over OSC issued no insert reference, because its rows did
/// not follow the Accessibility inventory's contract, so every plug-in read that followed was
/// refused. Only the OSC channel is registered here: nothing can answer in its place.
@Suite("#1906 — an OSC inventory's references carry the reads that follow", .serialized)
struct Issue1906OSCInventoryReferenceChainTests {
    private static let tracks = ["Audio 1", "Audio 2", "Deluxe Classic", "Studio Grand"]
    private static let inserts = [[], [], [], ["Channel EQ", "Compressor"]]
    private static let path = ProjectReferenceIssuance.canonicalObservedProjectPath("/tmp/Issue1906Chain.logicx")!

    private struct Session {
        let router = ChannelRouter()
        let cache = StateCache()
        let registry = TargetRegistry()

        init(_ link: any OSCSurfaceLink, selected: @escaping @Sendable () async -> Int) async throws {
            let headers = Dictionary(uniqueKeysWithValues: Issue1906OSCInventoryReferenceChainTests.tracks.enumerated().map { ($0, $1) })
            let path = Issue1906OSCInventoryReferenceChainTests.path
            let channel = OSCChannel(link: link, host: OSCChannel.Host(
                enabled: { true }, trackNames: { headers }, boundStrip: { nil }, frontDocumentPath: { path },
                project: { .init(windowTitle: "Session - Tracks", filePath: path) },
                enable: {}, pageSettleMs: 20, echoTimeoutMs: 150, selectedTracks: { [await selected()] }))
            try await channel.start()
            await router.register(channel)
            await cache.updateProject(ProjectInfo(name: "Session", filePath: path))
            await cache.updateTracks(headers.sorted { $0.key < $1.key }.map { TrackState(id: $0.key, name: $0.value, type: .audio) })
        }

        func call(_ command: String, _ params: [String: Value]) async throws -> [String: Any] {
            try #require(sharedJSONObject(sharedToolText(await PluginsDispatcher.handle(
                verifiedGate: VerifiedOpGate(), command: command, params: params,
                router: router, cache: cache, targetRegistry: registry))))
        }

        /// The insert's own reference as get_inventory returned it, and the track's from logic://tracks.
        func references(insert: Int) async throws -> [[String: Value]] {
            let inventory = try await call("get_inventory", ["track": .int(3)])
            #expect(inventory["plugins_source"] as? String == "osc")
            #expect(inventory["state"] as? String == "A", "\(inventory)")
            let rows = try #require(inventory["plugins"] as? [[String: Any]])
            let row = try #require(rows.first { $0["insert"] as? Int == insert })
            let own = try #require(row["plugin_insert_ref"] as? String, "no reference was issued: \(inventory)")
            #expect(own.hasPrefix("ins_"))
            let resource = try await ResourceHandlers.read(uri: "logic://tracks", cache: cache, router: ChannelRouter(),
                                                           targetRegistry: registry, fileReader: .unavailable)
            let tracks = try #require(sharedJSONObject(sharedResourceText(resource))?["data"] as? [[String: Any]])
            let track = try #require(tracks.first { $0["id"] as? Int == 3 }?["track_ref"] as? String)
            return [["target_ref": .string(own)], ["target_ref": .string(track), "insert": .int(insert)]]
        }
    }

    @Test("get_param and plan answer over OSC on the inventory's reference and on the track's")
    func parameterReads() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fake = DelayedLogicSurface(tracks: Self.tracks, selected: 2, inserts: Self.inserts, parameterPages: [["Attack", "Knee"]])
            let session = try await Session(fake) { await fake.selectedTrack() }
            for reference in try await session.references(insert: 1) {
                let read = try await session.call("get_param_verified", reference.merging(["param": .string("Knee")]) { $1 })
                #expect(read["state"] as? String == "A", "\(read)")
                #expect(read["verify_source"] as? String == "osc_echo")
                let plan = try await session.call("plan_parameter_changes", reference.merging(["changes": .array([.object([
                    "param": .string("Knee"), "value": .double(0.3), "unit": .string("osc_control")])])]) { $1 })
                #expect(plan["state"] as? String == "A", "\(plan)")
                #expect(plan["verify_source"] as? String == "osc_echo")
                #expect(await fake.selectedTrack() == 2, "a read leaves the selection where it found it")
            }
        }
    }

    @Test("get_channel_eq_state answers over OSC on the inventory's reference and on the track's")
    func channelEQReads() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let fake = ChannelEQSurface(tracks: Self.tracks, selected: 2, inserts: Self.inserts)
            let session = try await Session(fake) { await fake.selectedTrack() }
            for reference in try await session.references(insert: 0) {
                let read = try await session.call("get_channel_eq_state_verified", reference)
                #expect(read["state"] as? String == "A", "\(read)")
                #expect(read["verify_source"] as? String == "osc_echo")
                #expect((read["bands"] as? [[String: Any]])?.count == 22)
                #expect(await fake.selectedTrack() == 2)
            }
        }
    }

    @Test("an inventory whose surface was on another track number issues nothing")
    func anotherTrackNumberIssuesNothing() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let result = await PluginsDispatcher.addInventoryTargetReferences(
                to: toolTextResult(HonestContract.encodeV2StateA(extras: [
                    "track": 3, "track_name": "Studio Grand", "mixer_strip_index": NSNull(), "surface_track_number": 3,
                    "project_name": "Session", "project_file_path": Self.path, "complete": true,
                    "plugins": [["insert": 0, "read_status": "ok", "occupied": true, "name": "Gain",
                                 "plugin_id": "logic.stock.effect.gain"]],
                ])), cache: StateCache(), targetRegistry: TargetRegistry())
            let plugins = try #require(sharedJSONObject(sharedToolText(result))?["plugins"] as? [[String: Any]])
            #expect(plugins[0]["plugin_insert_ref"] == nil)
        }
    }
}
