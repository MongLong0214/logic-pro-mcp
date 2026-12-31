import Foundation
import Testing
@testable import LogicProMCP

/// Automation (#884, #1723), selected notes (#302, #303), tempo events (#304) and Flex Pitch notes
/// (#305) of a closed project, on a synthetic stream laid out as Logic 13 saves are. The last test compares the lane
/// writer with logicxkit's on a local Logic save when both are named, and skips otherwise.
@Suite("Issue884 offline time line edits")
struct Issue884OfflineTimelineTests {
    typealias Base = Issue1906OfflineEditorTests
    typealias Regions = Issue1906OfflineRegionsTests
    typealias Plugins = Issue1906OfflinePluginsTests
    typealias Tracks = Issue1906OfflineTracksEditTests
    typealias Point = LogicProjectData.LanePoint

    // MARK: - Synthetic project

    static func fader(_ tick: Int, _ value: Int, _ number: Int = 7, type: [UInt8] = [0x50, 0]) -> [UInt8] {
        Regions.line([0: type[0], 1: type[1], 11: UInt8(value), 12: UInt8(number)], u32: [4: tick])
    }

    static func parameter(_ tick: Int, _ value: Double, slot: Int, number: Int) -> [UInt8] {
        Regions.line([0: UInt8(0x50 + slot), 12: UInt8(number)], u32: [4: tick, 8: Int(value * Double(1 << 31))])
    }

    static func sequence(_ name: String, slot: Int, object: Int, _ events: [UInt8]) -> [UInt8] {
        let n = Array(name.utf8)
        var after = [UInt8](repeating: 0, count: 279)
        LogicProjectData.put32(&after, 204, object)
        let head = [UInt8](repeating: 0, count: 16) + [UInt8(n.count), 0] + n + (n.count % 2 == 1 ? [0] : []) + after
        return Regions.record("qeSM", slot: slot, head) + Regions.record("qSvE", slot: slot, events + Regions.end)
    }

    /// Audio 1 (object 40: Channel EQ, Compressor), Inst 1 (object 44) and Regions' tempo, markers and
    /// regions. The folders carry a Korean Logic's name; `lanes` are Audio 1's points.
    static func projectBytes(lanes: [UInt8] = [], signature: (Int, Int)? = nil, tempos: [(Int, Double)] = [(38400, 120)],
                             timeWords: [Int]? = nil, regionLane: [UInt8]? = nil) throws -> [UInt8] {
        var body = Array(try Plugins.projectBytes()[24...])
        body += Tracks.record("ivnE", ver: 12, Tracks.object("Audio 1", id: 40, colour: 16, bound: 1))
        body += Tracks.record("ivnE", ver: 12, Tracks.object("Inst 1", id: 44, colour: 20, bound: 295))
        if let signature {
            body += Regions.record("qeSM", [UInt8](repeating: 0, count: 64))
                + Regions.record("qSvE", Regions.line([0: 0x30, 11: UInt8(signature.1), 12: UInt8(signature.0)], u32: [4: 38400]) + Regions.end)
        }
        body += Array(Regions.projectBytes(tempos: tempos, timeWords: timeWords)[24...])
        let references = [100, 104].flatMap { Regions.line([0: 0x20], u32: [4: 38400]) + Regions.line([7: 0x88], u32: [0: $0]) }
        body += sequence("Track Automation Root Folder", slot: 96, object: 0, references)
        body += sequence("*오토메이션", slot: 100, object: 40, lanes)
        body += sequence("*오토메이션", slot: 104, object: 44, fader(38400, 90))
        if let regionLane { body += sequence("*Automation of a region", slot: 108, object: 40, regionLane) }
        return Plugins.file(body)
    }

    static func project(_ lanes: [UInt8] = [], signature: (Int, Int)? = nil) throws -> LogicProjectData {
        try LogicProjectData(bytes: try projectBytes(lanes: lanes, signature: signature))
    }

    static func apply(_ fields: [String: Any], to d: inout LogicProjectData) throws {
        let field = try #require(fields["field"] as? String)
        let edit = try #require(try TimelineEdit.parse(field: field, fields))
        try edit.apply(to: &d)
        d = try LogicProjectData(bytes: d.bytes)
    }

    static func points(_ d: LogicProjectData, _ id: LogicProjectData.LaneID = .fader(number: 7, relative: false)) throws -> [Point] {
        d.lanes(of: try d.automationHome(channel: "Audio 1")).first { $0.id == id }?.points ?? []
    }

    /// `apply` must refuse with a text holding `text`, and leave the project as it was.
    static func refuses(_ fields: [String: Any], _ d: LogicProjectData, _ text: String, _ here: SourceLocation = #_sourceLocation) {
        var copy = d
        do {
            try apply(fields, to: &copy)
            Issue.record("not refused: \(fields)", sourceLocation: here)
        } catch { #expect("\(error)".contains(text), "\(error)", sourceLocation: here) }
        #expect(copy.bytes == d.bytes, sourceLocation: here)
    }

    static func volume(_ field: String, _ more: [String: Any]) -> [String: Any] {
        ["field": field, "channel": "Audio 1", "parameter": "volume"].merging(more) { _, b in b }
    }

    // MARK: - Reading

    @Test("lanes are read by the track's folder whatever its name's language, in dB and bars; a region's own are marked")
    func reads() throws {
        let d = try LogicProjectData(bytes: Self.projectBytes(
            lanes: Self.fader(38400, 90) + Self.fader(46080, 80) + Self.fader(46080, 64, 10) + Self.parameter(49920, 0.5, slot: 2, number: 0),
            regionLane: Self.fader(38400, 70)))
        let snapshot = d.automationSnapshot()
        #expect(snapshot.count == 3)
        let track = try #require(snapshot.first { $0["channel"] as? String == "Audio 1" && $0["source"] as? String == "track" })
        #expect(snapshot.contains { $0["source"] as? String == "region" })
        let lanes = try #require(track["lanes"] as? [[String: Any]])
        #expect(lanes.map { $0["parameter"] as? String } == ["volume", "pan", "Threshold"])
        #expect(lanes.map { $0["unit"] as? String } == ["dB", "pan", "dB"])
        let volume = try #require(lanes[0]["points"] as? [[String: Any]])
        #expect(volume.map { $0["bar"] as? Double } == [1, 3])
        #expect(volume.map { $0["value"] as? Double } == [0, -2.0461])
        #expect((lanes[1]["points"] as? [[String: Any]])?.first?["value"] as? Double == 0)
        #expect(lanes[2]["plugin"] as? String == "Compressor" && lanes[2]["slot"] as? Int == 2)
        #expect((lanes[2]["points"] as? [[String: Any]])?.first?["value"] as? Double == -18)
    }

    @Test("bars follow the project's time signature")
    func bars() throws {
        #expect(try Self.project().timeSignatures() == [.init(tick: 0, numerator: 4, denominator: 4)])
        let waltz = try Self.project(signature: (3, 2)).timeSignatures()
        #expect(waltz == [.init(tick: 38400, numerator: 3, denominator: 4)])
        #expect(LogicProjectData.tick(bar: 3, waltz) == 38400 + 2 * 2880)
        #expect(LogicProjectData.bar(tick: 38400 + 2880 + 1440, waltz) == 2.5)
        let mixed: [LogicProjectData.TimeSignature] = [.init(tick: 38400, numerator: 4, denominator: 4), .init(tick: 38400 + 7680, numerator: 6, denominator: 8)]
        #expect(LogicProjectData.tick(bar: 4, mixed) == 38400 + 7680 + 2880)
        #expect(LogicProjectData.bar(tick: Double(38400 + 7680 + 2880), mixed) == 4)
    }

    // MARK: - Automation edits

    @Test func delayedVolumePairStartsAtSavedLevel() throws {
        var d = try Self.project()
        try d.setFader("Audio 1", decibels: -6)
        let pair: [[String: Any]] = [["tick": 76800, "value": "-inf"], ["tick": 67200, "value": 0]]
        try Self.apply(Self.volume("automation_set", ["points": pair]), to: &d)
        let events = try d.automationHome(channel: "Audio 1").events
        var expected = Self.fader(38400, 64)
        for i in 0...640 {
            let word = (90 << 24) * (640 - i) / 640
            expected += Regions.line([0: 0x50, 12: 7, 15: i == 0 || i == 640 ? 0xa1 : 0x40],
                                     u32: [4: 67200 + i * 15, 8: word])
        }
        expected += Regions.end
        #expect(Array(d.bytes[events.payload..<events.end]) == expected)
    }

    @Test func measuredDonorWords() throws {
        let id = LogicProjectData.LaneID.fader(number: 7, relative: false)
        let line = try LogicProjectData.lineEvents(id, .init(position: 57600 << 16, value: 90),
            .init(position: 63360 << 16, value: Double(0x4bb9be7a) / 16777216))
        let heads = try line.map { try LogicProjectData.laneLine(id, $0).head }
        try #require(heads.count == 385)
        #expect(heads[1] == Regions.line([0: 80, 12: 7, 15: 0x40], u32: [4: 57615, 8: 0x59f67bd5]))
        #expect(heads[2] == Regions.line([0: 80, 12: 7, 15: 0x40], u32: [4: 57630, 8: 0x59ecf7a9]))
        #expect(heads.last == Regions.line([0: 80, 12: 7, 15: 0xa1], u32: [4: 63360, 8: 0x4bb9be7a]))
    }

    @Test func delayedStepAndHeldFadeStart() throws {
        var d = try Self.project()
        try d.setFader("Audio 1", decibels: -6)
        try Self.apply(Self.volume("automation_set", ["interpolation": "step",
            "points": [["bar": 2, "value": 0], ["bar": 4, "value": "-inf"]]]), to: &d)
        #expect(try Self.points(d).map(\.value) == [64, 90, 0])
        try Self.apply(Self.volume("automation_fade", ["from_bar": 3, "to_bar": 4, "to_value": "-inf"]), to: &d)
        #expect(try Self.points(d).first(where: { $0.node })?.value == 90)
    }

    @Test func volumeTrimRebuildsFractionalSamples() throws {
        var d = try Self.project()
        try Self.apply(Self.volume("automation_fade", ["from_tick": 38400, "to_tick": 48000,
            "from_value": -6, "to_value": "-inf"]), to: &d)
        try Self.apply(Self.volume("automation_trim", ["by": -5]), to: &d)
        let events = try Self.points(d)
        try #require(events.count == 641)
        #expect(events.first?.value == 48)
        #expect(events[630].value == 0.75)
        #expect(events.last?.value == 0)
    }

    @Test func hiddenDipIsNotALine() throws {
        let points = [["tick": 38400, "value": 90, "event_kind": 161],
                      ["tick": 38415, "value": 0, "event_kind": 64],
                      ["tick": 38430, "value": 90, "event_kind": 161]]
        Self.refuses(Self.volume("automation_set", ["unit": "raw", "points": points]), try Self.project(), "line")
        var bytes = Self.fader(38400, 90) + Self.fader(38415, 0) + Self.fader(38430, 90)
        bytes[15] = 161
        bytes[31] = 64
        bytes[47] = 161
        let d = try Self.project(bytes)
        let lanes = try #require(d.automationSnapshot().first?["lanes"] as? [[String: Any]])
        let rows = try #require(lanes.first?["points"] as? [[String: Any]])
        #expect(rows.map { $0["raw"] as? Double } == [90, 0, 90])
        #expect(rows.first?["interpolation"] == nil)
    }

    @Test func lineEditsAndStep() throws {
        var d = try Self.project()
        let pair = [["tick": 38400, "value": 0], ["tick": 38445, "value": -6]]
        try Self.apply(Self.volume("automation_set", ["points": pair, "interpolation": "step"]), to: &d)
        #expect(try Self.points(d).map(\.kind) == [0, 0])
        try Self.apply(Self.volume("automation_set", ["points": pair, "interpolation": "line"]), to: &d)
        let original = d.bytes
        let state = TimelineEdit.state(d)
        var plain = original
        let home = try d.automationHome(channel: "Audio 1")
        plain[home.events.payload + 15] = 0
        #expect(try TimelineEdit.state(LogicProjectData(bytes: plain)) != state)
        let rows = try #require(d.automationSnapshot().first { $0["channel"] as? String == "Audio 1" }?["lanes"] as? [[String: Any]])
        #expect(rows.first?["point_count"] as? Int == 2)
        let visible = try #require(rows.first?["points"] as? [[String: Any]])
        #expect(visible.first?["interpolation"] as? String == "line")
        Self.refuses(Self.volume("automation_delete", ["tick": 38415]), d, "0 points")
        let lane = TimelineEdit.Lane(channel: "Audio 1", parameter: "volume", slot: nil, raw: false)
        let undo = try lane.restoreEdit(in: d)
        #expect((undo["points"] as? [[String: Any]])?.count == 2)
        try Self.apply(Self.volume("automation_change", ["tick": 38445, "value": -12]), to: &d)
        #expect(try Self.points(d).map(\.value) == [90, 75, 60, 45])
        try Self.apply(Self.volume("automation_delete", ["tick": 38445]), to: &d)
        #expect(try Self.points(d).map(\.tick) == [38400])
        try Self.apply(undo, to: &d)
        #expect(d.bytes == original)
    }

    @Test func delayedVolumePairReportsExistingStartLevel() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let pair: [[String: Any]] = [["tick": 67200, "value": 0], ["tick": 76800, "value": "-inf"]]
        let (out, dst) = try await run(in: dir, [Self.volume("automation_set", ["points": pair])],
                                       Base.FakeLogic(), lanes: Self.fader(38400, 45))
        #expect(out.success)
        let added = try #require(out.json["added_points"] as? [[String: Any]])
        try #require(added.count == 1)
        #expect(added[0]["channel"] as? String == "Audio 1")
        #expect(added[0]["tick"] as? Int == 38400)
        #expect(added[0]["raw"] as? Double == 45)
        #expect(try Self.points(OfflineProjectEditor.load(dst)).filter({ $0.kind != 0x40 }).map(\.value) == [45, 90, 0])
    }

    @Test("points are set, added, changed, deleted and cleared; every other lane and track keeps its bytes")
    func pointEdits() throws {
        let other = Self.fader(38400, 64, 10) + Self.fader(42240, 100, 10)
        var d = try Self.project(other)
        let inst = try d.automationHome(channel: "Inst 1")
        let instBytes = Array(d.bytes[inst.events.start..<inst.events.end])
        try Self.apply(Self.volume("automation_set", ["points": [["bar": 1, "value": 0], ["bar": 3, "value": -6], ["bar": 5, "value": "-inf"]]]), to: &d)
        #expect(try Self.points(d) == [.init(position: 38400 << 16, value: 90), .init(position: 46080 << 16, value: 64), .init(position: 53760 << 16, value: 0)])
        try Self.apply(Self.volume("automation_add", ["tick": 40000, "value": 3]), to: &d)
        try Self.apply(Self.volume("automation_change", ["bar": 3, "value": -12]), to: &d)
        try Self.apply(Self.volume("automation_delete", ["bar": 5]), to: &d)
        #expect(try Self.points(d).map(\.tick) == [38400, 40000, 46080])
        #expect(try Self.points(d).map(\.value) == [90, 107, 45])
        #expect(try Self.points(d, .fader(number: 10, relative: false)).map(\.value) == [64, 100])
        let after = try d.automationHome(channel: "Inst 1")
        #expect(Array(d.bytes[after.events.start..<after.events.end]) == instBytes)
        try Self.apply(Self.volume("automation_clear", ["from_tick": 39000, "to_tick": 41000]), to: &d)
        #expect(try Self.points(d).map(\.tick) == [38400, 46080])
        try Self.apply(Self.volume("automation_clear", [:]), to: &d)
        #expect(try Self.points(d).isEmpty)
        #expect(try d.bytes == Self.project(other).bytes)
    }

    /// The points among `points` at these ticks.
    static func at(_ ticks: [Double], _ points: [Point]) -> [Double] { ticks.compactMap { t in points.first { Double($0.position) / 65536 == t }?.value } }

    /// Logic holds a point's value until the next one: what is heard stays within one step of the drawn line.
    static func glides(_ points: [Point], from: Int, to: Int, step: Double, _ line: (Int) -> Double) -> Bool {
        stride(from: from, through: to, by: 97).allSatisfy { t in
            guard let held = points.last(where: { $0.position <= t << 16 }) else { return false }
            return abs(held.value - line(t)) <= step
        }
    }

    @Test("a fade glides in single fader steps between its two values, and the lane before the range keeps its course")
    func fade() throws {
        var fresh = try Self.project()
        try fresh.setFader("Audio 1", decibels: -6)
        try Self.apply(Self.volume("automation_fade", ["from_bar": 2, "to_bar": 4, "from_value": 0, "to_value": "-inf"]), to: &fresh)
        let lane = try Self.points(fresh)
        #expect(lane.first == .init(position: 38400 << 16, value: 64))
        let faded = Array(lane.dropFirst())
        #expect(faded.first == .init(position: 42240 << 16, value: 90, kind: 0xa1) && faded.last == .init(position: 49920 << 16, value: 0, kind: 0xa1))
        #expect(faded.map(\.value) == (0...512).map { 90 * Double(512 - $0) / 512 })
        #expect(Self.glides(faded, from: 42240, to: 49920, step: 1.01) { 90 - 90 * Double($0 - 42240) / 7680 })

        var d = try Self.project(Self.fader(38400, 90) + Self.fader(44160, 70) + Self.fader(61440, 90))
        try Self.apply(Self.volume("automation_fade", ["from_marker": "Intro", "to_marker": "Verse", "to_value": -6]), to: &d)
        #expect(try Self.points(d).filter({ $0.kind != 0x40 }).map(\.value) == [90, 64])
        d = try Self.project(Self.fader(38400, 90) + Self.fader(46080, 70) + Self.fader(61440, 90))
        try Self.apply(Self.volume("automation_fade", ["from_tick": 42240, "to_tick": 49920, "to_value": -6]), to: &d)
        #expect(try Self.at([38400, 42239.5, 42240, 49920, 61440], Self.points(d)) == [90, 90, 90, 64, 90])
    }

    @Test func denseFadePreservesTheLeadAndReportsOnlyTheStartPoint() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let fade = Self.volume("automation_fade", ["from_tick": 67200, "to_tick": 76800,
                                                  "from_value": 0, "to_value": "-inf"])
        let (out, dst) = try await run(in: dir, [fade], Base.FakeLogic())
        #expect(out.success)
        let saved = try OfflineProjectEditor.load(dst)
        let events = try saved.automationHome(channel: "Audio 1").events
        var lead = Self.fader(38400, 90) + Self.fader(67200, 90)
        lead[31] = 0xa1
        #expect(Array(saved.bytes[events.payload..<(events.payload + lead.count)]) == lead)
        #expect(try Self.points(saved).count == 642)
        let track = try #require(saved.automationSnapshot().first(where: { $0["channel"] as? String == "Audio 1" }))
        let lanes = try #require(track["lanes"] as? [[String: Any]])
        #expect(lanes.first?["point_count"] as? Int == 2)
        #expect((lanes.first?["start_point"] as? [String: Any])?["tick"] as? Int == 38400)
        let added = try #require(out.json["added_points"] as? [[String: Any]])
        try #require(added.count == 1)
        #expect(added[0]["tick"] as? Int == 38400)
        #expect(added[0]["raw"] as? Double == 90)
    }

    @Test("a trim moves a range by dB and leaves the lane on both sides alone")
    func trim() throws {
        var d = try Self.project(Self.fader(38400, 90) + Self.fader(46080, 70) + Self.fader(61440, 90))
        let before = try Self.points(d)
        try Self.apply(Self.volume("automation_trim", ["from_tick": 42240, "to_tick": 49920, "by": -6]), to: &d)
        let after = try Self.points(d)
        #expect(Self.at([38400, 42239.5, 42240, 46080, 49920, 49920.5, 61440], after) == [90, 80, 57, 50, 53, 75, 90])
        #expect(Self.glides(after, from: 49921, to: 61440, step: 1.51) { 75 + 15 * Double($0 - 49920) / 11520 })
        for tick in [38400, 40000, 42239, 49921, 55000, 61440] {   // outside: at most one step of rounding
            let a = try LogicProjectData.laneValue(before, at: tick << 16, line: true, name: "volume")
            let b = try LogicProjectData.laneValue(after, at: tick << 16, line: true, name: "volume")
            #expect(abs(a - b) <= 1, "\(tick): \(a) \(b)")
        }
    }

    @Test("every matching marker starts a section, the next marker restores the held value, and the last section stays open")
    func repeatedMarkerTrim() throws {
        var d = try Self.project(Self.fader(38400, 90) + Self.fader(46080, 80) + Self.fader(170000, 90))
        try d.createMarker(named: "Chorus", atTick: 42240)
        try d.createMarker(named: "Chorus", atTick: 46080)
        try d.createMarker(named: "Chorus", atTick: 160000)
        let edit = Self.volume("automation_trim", ["marker": "Chorus", "by": -6])
        try Self.apply(edit, to: &d)
        let points = try Self.points(d)
        #expect(points.map(\.tick) == [38400, 42240, 46080, 153600, 160000, 170000])
        #expect(points.map(\.value) == [90, 64, 57, 80, 57, 64])
        Self.refuses(Self.volume("automation_trim", ["marker": "Missing", "by": -6]), d, "no marker")
        Self.refuses(Self.volume("automation_trim", ["marker": "Chorus", "from_bar": 1, "to_bar": 2, "by": -6]), d, "or a range")
        Self.refuses(Self.volume("automation_trim", ["from_marker": 5, "by": -6]), d, "needs a name")
        Self.refuses(Self.volume("automation_trim", ["from_marker": "Chorus", "to_marker": "Verse", "by": -6]), d, "3 markers")
        try d.createMarker(named: "Bridge", atTick: 42240)
        Self.refuses(edit, d, "ambiguous markers")
    }

    @Test("A conflicting embedded index cannot hide a second claim on Gain's physical slot")
    func conflictingAutomationSlot() throws {
        var d = try Self.project()
        try d.insertPlugin(channel: "Audio 1", at: 1, plugin: "Gain")
        let records = OfflinePlugins.records(d.bytes)
        let owner = try d.channel("Audio 1").owner
        let first = OfflinePlugins.slotIndexBase(records)
        let gain = try #require(records.first { $0.tagged(OfflinePlugins.ucua) && $0.owner == owner && $0.key == first })
        var conflict = gain.raw
        conflict[OfflinePlugins.header + OfflinePlugins.slotIndexAt] = 1
        var bytes = d.bytes + conflict
        LogicProjectData.put32(&bytes, 16, bytes.count - 24)
        let duplicate = try LogicProjectData(bytes: bytes)
        #expect(throws: LogicProjectData.Failure.self) {
            _ = try duplicate.laneTarget(channel: "Audio 1", parameter: "Gain", slot: 1)
        }
    }

    @Test("Parameter automation proves a single component and verifies it again on save")
    func automationComponent() throws {
        var d = try Self.project()
        try d.insertPlugin(channel: "Audio 1", at: 1, plugin: "Gain")
        let fields: [String: Any] = ["field": "automation_set", "channel": "Audio 1", "slot": 1,
            "parameter": "Gain", "points": [["bar": 1, "value": 0], ["bar": 2, "value": 1]]]
        let edit = try #require(try TimelineEdit.parse(field: "automation_set", fields))
        try edit.apply(to: &d)
        let keys = Set(try edit.touchedKeys(in: d))
        let expected = OfflineProjectEditor.resaveExpectation(after: OfflineProjectEditor.state(d),
            requested: [:], touched: keys)
        let key = "plugins:Audio 1#0"
        let inventory = try #require(expected[key])
        let records = OfflinePlugins.records(d.bytes)
        let owner = try d.channel("Audio 1").owner
        let slots = OfflinePlugins.channelSlots(records, owner, base: try OfflinePlugins.propertyKeyBase(records),
            first: OfflinePlugins.slotIndexBase(records))
        let slot = try #require(slots.first)
        let identity = try #require(OfflinePlugins.pluginIdentity(slot.payload))
        #expect(inventory.contains("[\(identity)]"))
        var bytes = d.bytes + slot.raw
        LogicProjectData.put32(&bytes, 16, bytes.count - 24)
        let duplicate = try LogicProjectData(bytes: bytes)
        #expect(throws: LogicProjectData.Failure.self) {
            _ = try duplicate.laneTarget(channel: "Audio 1", parameter: "Gain", slot: 1)
        }
        #expect(OfflineProjectEditor.observe([key], in: duplicate)[key] != inventory)
    }

    @Test("Gain automation matches Logic 13 Controls and trims each saved point in dB")
    func issue1723GainScale() throws {
        var d = try Self.project()
        try d.insertPlugin(channel: "Audio 1", at: 1, plugin: "Gain")
        let scale = try d.laneTarget(channel: "Audio 1", parameter: "Gain", slot: 1).scale
        #expect(scale.unit == "dB")
        let raw: [Double] = [0, 0.125, 0.25, 0.375, 0.5, 0.625, 0.75, 0.78125, 0.8125, 0.875, 0.9375, 1]
        let tenths = [-960, -809, -658, -507, -356, -205, -53, -16, 22, 98, 173, 240]
        #expect(raw.map { Int((scale.shown($0) * 10).rounded()) } == tenths)
        let target: [String: Any] = ["channel": "Audio 1", "parameter": "Gain", "slot": 1]
        let points: [[String: Any]] = [["bar": 1, "value": -2], ["bar": 2, "value": 0], ["bar": 3, "value": 2.2]]
        try Self.apply(target.merging(["field": "automation_set", "points": points]) { _, v in v }, to: &d)
        try Self.apply(target.merging(["field": "automation_trim", "by": -5]) { _, v in v }, to: &d)
        let saved = try Self.points(d, .parameter(slot: 1, index: 4))
        #expect(saved.map { Int((scale.shown($0.value) * 10).rounded()) } == [-70, -50, -28])
        #expect(throws: LogicProjectData.Failure.self) { try scale.raw(-96.1) }
        #expect(throws: LogicProjectData.Failure.self) { try scale.raw(24.1) }
    }

    @Test func gainLineTrim() throws {
        var d = try Self.project()
        try d.insertPlugin(channel: "Audio 1", at: 1, plugin: "Gain")
        let lane: [String: Any] = ["channel": "Audio 1", "parameter": "Gain", "slot": 1]
        try Self.apply(lane.merging(["field": "automation_fade", "from_tick": 38400, "to_tick": 38445,
                                     "from_value": -2, "to_value": 2]) { _, v in v }, to: &d)
        let id = LogicProjectData.LaneID.parameter(slot: 1, index: 4)
        let scale = d.laneTarget(channel: "Audio 1", id).scale
        let before = try Self.points(d, id)
        var section = d
        try section.createMarker(named: "Chorus", atTick: 38415)
        try section.createMarker(named: "Bridge", atTick: 38445)
        let restore = try TimelineEdit.Lane(channel: "Audio 1", parameter: "Gain", slot: 1, raw: false).restoreEdit(in: section)
        let original = section.bytes
        try Self.apply(lane.merging(["field": "automation_trim", "marker": "Chorus", "by": -5]) { _, v in v }, to: &section)
        let partial = try Self.points(section, id)
        let visible = partial.filter { !$0.generated }
        #expect(visible.map(\.position) == [38400, 38414.5, 38415, 38444.5, 38445].map { Int($0 * 65536) })
        let track = try #require(section.automationSnapshot().first(where: { $0["channel"] as? String == "Audio 1" }))
        let lanes = try #require(track["lanes"] as? [[String: Any]])
        let gain = try #require(lanes.first(where: { $0["parameter"] as? String == "Gain" }))
        let rows = try #require(gain["points"] as? [[String: Any]])
        #expect(rows.compactMap { $0["tick"] as? Int } == visible.map(\.tick))
        let reported = try #require(rows.first(where: { $0["tick"] as? Int == 38415 }))
        let trimmed = try #require(visible.first(where: { $0.tick == 38415 }))
        #expect(reported["interpolation"] as? String == "line")
        #expect(reported["value"] as? Double == (scale.shown(trimmed.value) * 1e4).rounded() / 1e4)
        #expect(abs(scale.shown(trimmed.value) - scale.shown(before[1].value) + 5) < 0.11)
        try Self.apply(lane.merging(["field": "automation_change", "tick": 38400, "value": -1]) { _, v in v }, to: &section)
        #expect(try Self.points(section, id).contains(trimmed))
        #expect(partial.first == before.first && partial.last == before.last)
        try Self.apply(restore, to: &section)
        #expect(section.bytes == original)
        try Self.apply(lane.merging(["field": "automation_trim", "by": -5]) { _, v in v }, to: &d)
        let after = try Self.points(d, id)
        #expect(after.map(\.kind) == [0xa1, 0x40, 0x40, 0xa1])
        #expect(partial.contains(where: { $0.generated && $0.tick == 38430 }))
        for (a, b) in zip(before, after) {
            #expect(abs(scale.shown(a.value) - scale.shown(b.value) - 5) < 0.11)
        }
    }

    @Test("whole plug-in trim preserves fractional positions and its inverse restores exact stored points")
    func wholePluginTrim() async throws {
        let id = LogicProjectData.LaneID.parameter(slot: 2, index: 0)
        var lane = Self.parameter(38400, 0.500000123, slot: 2, number: 0)
        lane[3] = 128
        lane += Self.parameter(46080, 0.75, slot: 2, number: 0)
        let original = try Self.project(lane)
        let before = try Self.points(original, id)
        let scale = try original.laneTarget(channel: "Audio 1", parameter: "Threshold", slot: 2).scale
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let (out, dst) = try await run(in: dir, [["field": "automation_trim", "channel": "Audio 1", "parameter": "Threshold",
                                         "slot": 2, "by": -5]], Base.FakeLogic(), lanes: lane)
        #expect(out.success, "\(out.json)")
        let d = try OfflineProjectEditor.load(dst)
        let after = try Self.points(d, id)
        #expect(after.map(\.position) == before.map(\.position))
        #expect(after.map { scale.shown($0.value) } == before.map { scale.shown($0.value) - 5 })
        let inverse = try #require(out.json["inverse_edits"] as? [[String: Any]])
        let restored = dst.deletingLastPathComponent().appendingPathComponent("Restored.logicx")
        let params: [String: Any] = ["source": dst.path, "destination": restored.path, "edits": inverse]
        let wire = try JSONSerialization.data(withJSONObject: params)
        let decoded = try #require(try JSONSerialization.jsonObject(with: wire) as? [String: Any])
        let request = try OfflineProjectEditor.parse(decoded)
        let undo = await OfflineProjectEditor.run(request, session: Base.FakeLogic().session())
        #expect(undo.success, "\(undo.json)")
        #expect(try Self.points(OfflineProjectEditor.load(restored), id) == before)
    }

    @Test(arguments: ["automation_change", "automation_delete"])
    func verifiedPointInverse(_ field: String) async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let lane = Self.fader(67200, 90) + Self.fader(76800, 0)
        let params: [String: Any] = field == "automation_delete" ? ["tick": 76800] : ["tick": 67200, "value": -6]
        let (out, dst) = try await run(in: dir, [Self.volume(field, params)], Base.FakeLogic(), lanes: lane)
        #expect(out.success)
        let inverse = try #require(out.json["inverse_edits"] as? [[String: Any]])
        let restored = dir.appendingPathComponent("Restored.logicx")
        let request = try OfflineProjectEditor.parse(["source": dst.path, "destination": restored.path, "edits": inverse])
        let undo = await OfflineProjectEditor.run(request, session: Base.FakeLogic().session())
        #expect(undo.success)
        #expect(try Self.points(OfflineProjectEditor.load(restored)) == Self.points(Self.project(lane)))
    }

    @Test("two offline track references resolve against the same snapshot and a stale or invalid batch writes nothing")
    func trimRefs() async throws {
        typealias Editor = OfflineProjectEditor
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let src = try Base.makeProject(in: dir, bytes: Self.projectBytes(lanes: Self.fader(38400, 90)))
        let dst = dir.appendingPathComponent("Trim.logicx")
        let project = try #require(Editor.read(path: src.path).json["project"] as? [String: Any])
        let rows = try #require(project["automation"] as? [[String: Any]])
        let refs = rows.compactMap { $0["target_ref"] as? String }
        try #require(Set(refs).count == 2)
        let edits = refs.map { ref -> [String: Any] in
            ["field": "automation_trim", "target_ref": ref, "parameter": "volume", "by": -6]
        }
        func request(_ source: URL, _ batch: [[String: Any]]) throws -> Editor.Request {
            try Editor.parse(["source": source.path, "destination": dst.path, "edits": batch])
        }
        let logic = Base.FakeLogic()
        var bad = edits
        bad[1]["by"] = 9
        let refused = await Editor.run(try request(src, bad), session: logic.session())
        #expect(!refused.success && logic.log.isEmpty && !FileManager.default.fileExists(atPath: dst.path))
        bad[1]["channel"] = "Audio 1"
        #expect(throws: LogicProjectData.Failure.self) { try request(src, bad) }
        let out = await Editor.run(try request(src, edits), session: logic.session())
        #expect(out.success, "\(out.json)")
        #expect(logic.closedPaths.count == 2)
        let d = try Editor.load(dst)
        for label in ["Audio 1", "Inst 1"] {
            let home = try d.automationHome(channel: label)
            #expect(d.lanes(of: home).first?.points.map(\.value) == [64])
        }
        #expect(throws: LogicProjectData.Failure.self) { try request(dst, edits) }
    }

    @Test("a single stored unit lost on save prevents State A and the inverse")
    func trimReadbackMismatch() async throws {
        let logic = Base.FakeLogic()
        logic.resave = { bytes in
            var d = try! LogicProjectData(bytes: bytes)
            let id = LogicProjectData.LaneID.parameter(slot: 2, index: 0)
            let p = try! Self.points(d, id)[0]
            let changed = Point(position: p.position, value: p.value + 1 / LogicProjectData.AutomationFormat.valueUnit)
            try! d.setLane(channel: "Audio 1", id, [changed])
            return d.bytes
        }
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let (out, _) = try await run(in: dir, [["field": "automation_trim", "channel": "Audio 1", "slot": 2,
                                       "parameter": "Threshold", "by": -5]], logic,
                                     lanes: Self.parameter(38400, 0.5, slot: 2, number: 0))
        #expect(!out.success && out.json["state"] as? String == "C")
        #expect(out.json["error"] as? String == "readback_mismatch")
        #expect(out.json["inverse_edits"] == nil)
    }

    @Test("a Compressor's threshold is edited by its name and in dB, between markers")
    func pluginLane() throws {
        let id = LogicProjectData.LaneID.parameter(slot: 2, index: 0)
        func shown(_ d: LogicProjectData) throws -> [Double] {
            let scale = try d.laneTarget(channel: "Audio 1", parameter: "threshold", slot: 2).scale
            return try Self.points(d, id).map { scale.shown($0.value) }
        }
        let lane: [String: Any] = ["channel": "Audio 1", "slot": 2, "parameter": "Threshold"]
        func edit(_ field: String, _ more: [String: Any]) -> [String: Any] { lane.merging(more) { _, b in b }.merging(["field": field]) { _, b in b } }
        var d = try Self.project()
        try Self.apply(edit("automation_set", ["points": [["marker": "Intro", "value": -20], ["marker": "Verse", "value": -30], ["tick": 200_000, "value": -10]]]), to: &d)
        #expect(try shown(d) == [-20, -30, -10])
        try Self.apply(edit("automation_trim", ["from_marker": "Intro", "to_marker": "Verse", "by": 5]), to: &d)
        let trimmed = try shown(d)
        #expect(trimmed.first == -15 && trimmed.last == -10 && trimmed.contains(-25) && trimmed.min() == -30)
        #expect(trimmed.count > 40)
        Self.refuses(edit("automation_add", ["bar": 9, "value": 5]), d, "is outside -50.0 to 0.0")
        Self.refuses(edit("automation_add", ["bar": 9, "value": -5, "parameter": "Thresh"]), d, "it has: Threshold, Ratio")
        Self.refuses(edit("automation_add", ["bar": 9, "value": -5, "slot": 3]), d, "has no plug-in in slot 3")
        Self.refuses(edit("automation_fade", ["from_bar": 2, "to_bar": 3, "from_value": 0, "to_value": 1, "parameter": "Limiter On"]), d, "moves in steps")
        try Self.apply(edit("automation_set", ["parameter": "Limiter On", "points": [["bar": 1, "value": 0], ["bar": 2, "value": 1]]]), to: &d)
        #expect(try Self.points(d, .parameter(slot: 2, index: 12)).map { $0.value.rounded() } == [0, 1])
        try Self.apply(edit("automation_set", ["unit": "raw", "points": [["bar": 1, "value": 0.25]]]), to: &d)
        #expect(try Self.points(d, id).map(\.value) == [0.25])
    }

    @Test("what an automation edit refuses, each leaving the project alone")
    func automationRefusals() throws {
        let d = try Self.project(Self.fader(38400, 90) + Self.fader(46080, 70) + Self.fader(42240, 127, 9))
        Self.refuses(Self.volume("automation_add", ["bar": 1, "value": 0]), d, "already has a point")
        Self.refuses(Self.volume("automation_change", ["bar": 2, "value": 0]), d, "has 0 points at tick 42240")
        Self.refuses(Self.volume("automation_delete", ["bar": 2]), d, "has 0 points")
        Self.refuses(Self.volume("automation_add", ["bar": 2, "value": 7]), d, "up to 6")
        Self.refuses(Self.volume("automation_add", ["value": 0]), d, "needs tick, bar or marker")
        Self.refuses(Self.volume("automation_add", ["bar": 2, "tick": 42240, "value": 0]), d, "takes one of")
        Self.refuses(Self.volume("automation_add", ["bar": 0.5, "value": 0]), d, "a bar is a number from 1")
        Self.refuses(Self.volume("automation_fade", ["from_bar": 3, "to_bar": 2, "to_value": 0]), d, "not after its start")
        Self.refuses(Self.volume("automation_fade", ["from_bar": 3, "to_value": 0]), d, "both ends")
        Self.refuses(Self.volume("automation_trim", ["from_bar": 1, "to_bar": 2, "by": 0.01]), d, "smaller than one step")
        Self.refuses(Self.volume("automation_trim", ["from_bar": 1, "to_bar": 2, "by": 9]), d, "up to 6")
        Self.refuses(Self.volume("automation_trim", ["from_bar": 1, "to_bar": 2, "by": 0]), d, "other than 0")
        Self.refuses(Self.volume("automation_set", ["points": [["bar": 1, "value": 0], ["bar": 1, "value": 1]]]), d, "two points at tick 38400")
        Self.refuses(Self.volume("automation_clear", ["from_bar": 5, "to_bar": 6]), d, "no automation points from")
        Self.refuses(Self.volume("automation_fade", ["from_bar": 1, "to_bar": 2, "to_value": 0, "parameter": "mute", "from_value": 127]), d, "moves in steps")
        Self.refuses(Self.volume("automation_add", ["bar": 1, "value": 0, "parameter": "width"]), d, "no automation parameter width")
        Self.refuses(Self.volume("automation_add", ["bar": 1, "value": 0, "channel": "Audio 2"]), d, "Audio 2")
        let empty = try Self.project()
        Self.refuses(Self.volume("automation_trim", ["from_bar": 1, "to_bar": 2, "by": 1]), empty, "no automation to trim")
        Self.refuses(Self.volume("automation_fade", ["from_bar": 1, "to_bar": 2, "to_value": 1]), empty, "from_value is needed")
        let unknown = try Self.project(Self.fader(38400, 90, type: [0x50, 0x40]))
        #expect(unknown.automationHomes().filter(\.isTrack).count == 2 && unknown.automationSnapshot().count == 1)
        // A lane with data lines or an unknown type bit is read, never rewritten.
        let withData = try Self.project(Self.parameter(38400, 0.5, slot: 2, number: 0) + Regions.line([7: 0x88]))
        Self.refuses(Self.volume("automation_add", ["bar": 3, "value": -20, "slot": 2, "parameter": "Threshold"]), withData, "not known")
    }

    // MARK: - Notes

    static func notes(_ d: LogicProjectData, _ region: String) throws -> [[Int]] {
        try d.region(region).notes.map { [$0.tick, $0.pitch, $0.velocity, $0.length] }
    }

    @Test("selected notes change; the others and the controllers keep their bytes")
    func noteEdits() throws {
        // Lead starts at bar 11 (tick 76800): notes 60, 62, 64, 65 at +0, +250, +490, +960.
        var d = try Self.project()
        let plain = try Self.notes(d, "Lead")
        try Self.apply(["field": "notes", "region": "Lead", "from_tick": 77000, "to_tick": 77760, "change": ["velocity_by": -10, "pitch_by": 12]], to: &d)
        #expect(try Self.notes(d, "Lead").map { $0[1] } == [60, 74, 76, 65])
        #expect(try Self.notes(d, "Lead").map { $0[2] } == [100, 90, 90, 100])
        d = try Self.project()
        try Self.apply(["field": "notes", "region": "Lead", "pitch_from": 62, "pitch_to": 64, "change": ["quantize_ticks": 240, "length_scale": 0.5]], to: &d)
        #expect(try Self.notes(d, "Lead").map { $0[0] - plain[0][0] } == [0, 240, 480, 960])
        #expect(try Self.notes(d, "Lead").map { $0[3] } == [240, 120, 120, 240])
        try Self.apply(["field": "notes", "region": "Lead", "from_bar": 11, "to_bar": 11.01, "change": ["delete": true]], to: &d)
        #expect(try Self.notes(d, "Lead").map { $0[1] } == [62, 64, 65])
        try Self.apply(["field": "notes", "region": "Lead", "pitch_from": 65, "change": ["move_ticks": -900, "velocity": 1]], to: &d)
        #expect(try Self.notes(d, "Lead").map { $0[1] } == [65, 62, 64])
        let state = TimelineEdit.state(d)
        #expect(state.contains { $0.key.hasPrefix("events:") && $0.value.contains(":90:7") })
        try Self.apply(["field": "notes", "region": "Bass", "change": ["velocity_scale": 0.5]], to: &d)
        #expect(try Self.notes(d, "Bass").map { $0[2] } == [50, 50])
        #expect(TimelineEdit.state(d) == state)
    }

    @Test("a region whose controllers came from a MIDI file is read and edited, a velocity as Logic keeps it")
    func importedControllers() throws {
        var d = try Self.project()
        let plain = try Self.notes(d, "Bass")
        let region = try d.regionEntry("Bass")
        let controllers = d.events(of: try #require(region.sequence).events).filter { $0.type & 0xF0 == 0xB0 }
        #expect(!controllers.isEmpty)
        for c in controllers { d.bytes[c.head + 1] = 0x20 }
        d = try LogicProjectData(bytes: d.bytes)
        #expect(try Self.notes(d, "Bass") == plain)
        #expect(d.regionEvents(try d.regionEntry("Bass")).filter { $0["kind"] as? String == "controller" }.count == controllers.count)
        try Self.apply(["field": "notes", "region": "Bass", "change": ["velocity": 88]], to: &d)
        let changed = try #require(try d.region("Bass").notes.last)
        #expect(Array(d.bytes[(changed.at + 8)..<(changed.at + 12)]) == [0x00, 0x80, 0x61, 0x58])
        #expect([1, 64, 98, 127].map { LogicProjectData.velocityWord($0) } == [0x0100_0000, 0x4000_0000, 0x628A_0000, 0x7FFF_8000])
    }

    @Test("a region's velocity and a new note are written with all 16 bits; a note that has the velocity keeps its own")
    func wholeVelocity() throws {
        var d = try Self.project()
        func words() throws -> [Int] { try d.region("Bass").notes.map { LogicProjectData.u32(d.bytes, $0.at + 8) } }
        let first = try #require(try d.region("Bass").notes.first)
        let finer = 88 << 24 | 0x12_3400
        LogicProjectData.put32(&d.bytes, first.at + 8, finer)
        try d.setNoteVelocity(region: "Bass", velocity: 88)
        let kept = try words()
        try #require(kept.count > 1)
        #expect(kept == [finer] + Array(repeating: 0x5861_8000, count: kept.count - 1))
        try d.setNoteVelocity(region: "Bass", velocity: 98)
        let changed = try words()
        #expect(changed == Array(repeating: 0x628A_0000, count: kept.count))
        let new = LogicProjectData.noteLines(tick: 38400, pitch: 60, velocity: 98, length: 240, channel: 1).head
        #expect(Array(new[8...12]) == [0x00, 0x00, 0x8A, 0x62, 60])
    }

    @Test("what a note edit refuses")
    func noteRefusals() throws {
        let d = try Self.project()
        func edit(_ change: [String: Any], _ more: [String: Any] = [:]) -> [String: Any] {
            ["field": "notes", "region": "Lead", "change": change].merging(more) { _, b in b }
        }
        Self.refuses(edit(["velocity_by": 40]), d, "velocity 140")
        Self.refuses(edit(["pitch_by": 70]), d, "pitch 130")
        Self.refuses(edit(["move_ticks": -10]), d, "outside region Lead")
        Self.refuses(edit(["velocity": 3], ["pitch_from": 100]), d, "no note of region Lead matches")
        Self.refuses(edit(["delete": true]), d, "would leave region Lead empty")
        Self.refuses(edit(["delete": true, "velocity": 3]), d, "delete: true alone")
        Self.refuses(edit(["velocity": 3, "velocity_by": 3]), d, "not both")
        Self.refuses(edit(["loudness": 3]), d, "does not know the change loudness")
        Self.refuses(edit(["velocity": 3], ["region": "#4"]), d, "alias")
        Self.refuses(edit(["length_ticks": 0]), d, "length of 0")
        Self.refuses(["field": "notes", "region": "Lead"], d, "needs change")
    }

    // MARK: - Tempo

    @Test("a tempo event is deleted and the later ones get the time the map now gives them")
    func tempoDelete() throws {
        let map = [(38400, 120.0), (46080, 60.0), (53760, 90.0), (61440, 150.0)]
        var d = try LogicProjectData(bytes: Self.projectBytes(tempos: map))
        try Self.apply(["field": "tempo_delete", "point": 2], to: &d)
        #expect(d.tempoEvents().map(\.bpm) == [120, 90, 150])
        let fresh = try LogicProjectData(bytes: Self.projectBytes(tempos: [map[0], map[2], map[3]]))
        let ours = try #require(d.tempoTrack()).0, model = try #require(fresh.tempoTrack()).0
        #expect(Array(d.bytes[ours.start..<ours.end]) == Array(fresh.bytes[model.start..<model.end]))
        Self.refuses(["field": "tempo_delete", "point": 1], d, "cannot be deleted")
        Self.refuses(["field": "tempo_delete", "point": 4], d, "there is no tempo event #4")
        let curve = try LogicProjectData(bytes: Self.projectBytes(tempos: map, timeWords: [7_200_000, 7_207_000, 7_220_000, 7_230_000]))
        Self.refuses(["field": "tempo_delete", "point": 2], curve, "drawn curve")
    }

    // MARK: - Flex Pitch (#305)

    static func bits(_ x: Double) -> Int { Int(Float(x).bitPattern) }

    /// A note block as measured on 13.0: a selected note has bit 7 at +6.
    static func flexBlock(frame: Int, tick: Int, frames: Int, pitch: Double, selected: Bool = false) -> [UInt8] {
        let flags: UInt8 = selected ? 0x80 : 0
        var out = Regions.line([5: 0x40, 6: flags, 7: 0xAA], u32: [0: frame, 12: tick])
        out += Regions.line([7: 0x88], u32: [0: frames])
        out += Regions.line([7: 0x88], u32: [8: bits(pitch)])
        for _ in 0..<2 { out += Regions.line([7: 0x88]) }
        return out
    }

    /// The project with an audio region at bar 1 holding notes at 57.0, 61.3 and 64.0 and Logic's end anchor.
    // Match the synthetic region record to the two-second, 44.1 kHz Flex source.
    static func flexSource(_ project: LogicProjectData) throws -> LogicProjectData {
        let region = try project.regionEntry("#1")
        var bytes = project.bytes
        if let audio = project.audioRegionRecord(entryHead: region.entryHead) {
            LogicProjectData.put32(&bytes, audio.payload + LogicProjectData.Audio.regionFramesAt, 88200)
        } else {
            var payload = [UInt8](repeating: 0, count: 160)
            LogicProjectData.put32(&payload, LogicProjectData.Audio.regionFramesAt, 88200)
            bytes += Regions.record("gRuA", payload)
            LogicProjectData.put32(&bytes, 16, bytes.count - 24)
        }
        return try LogicProjectData(bytes: bytes)
    }

    static func flexed() throws -> LogicProjectData {
        let d = try flexSource(project())
        let r = try #require(d.regions().first { $0.kind == .audio })
        var blocks = flexBlock(frame: 2304, tick: 100, frames: 24156, pitch: 57)
        blocks += flexBlock(frame: 31024, tick: 1350, frames: 24101, pitch: 61.3, selected: true)
        blocks += flexBlock(frame: 59734, tick: 2600, frames: 26261, pitch: 64)
        blocks += Regions.line([6: 3, 7: 0xAA], u32: [0: 88200, 12: 3840])
        for _ in 0..<4 { blocks += Regions.line([7: 0x88]) }
        let song = try #require(d.songContainer())
        var payload = Array(d.bytes[song.events.payload..<song.events.end])
        payload.insert(contentsOf: blocks, at: r.entryHead + 80 - song.events.payload)
        return try LogicProjectData(bytes: d.replacingPayload(of: song.events, with: payload).bytes)
    }

    static func flex(_ d: LogicProjectData) throws -> [LogicProjectData.FlexNote] {
        let r = try #require(d.regions().first { $0.kind == .audio })
        return d.flexNotes(entryHead: r.entryHead, regionStart: r.start)
    }

    @Test("Flex Pitch notes are read, and each change lands in the bytes Logic was seen to write")
    func flexNotes() throws {
        var d = try Self.flexed()
        #expect(try Self.flex(d).map(\.tick) == [38500, 39750, 41000])
        #expect(try Self.flex(d).map { ($0.pitch * 10).rounded() } == [570, 613, 640])
        let regions = d.regions().map(\.name), untouched = try Self.flex(d)
        func edit(_ change: [String: Any], _ more: [String: Any] = [:]) -> [String: Any] { ["field": "flex_notes", "region": "#1", "change": change].merging(more) { _, b in b } }
        try Self.apply(edit(["pitch_by": 1], ["note": 1]), to: &d)
        var n = try Self.flex(d)
        #expect(LogicProjectData.u32(d.bytes, n[0].at + 32) == 0x3F80_0000)
        #expect(Array(n[1...]) == Array(untouched[1...]))
        try Self.apply(edit(["correction_percent": 100, "gain_db": -21, "vibrato_percent": 124, "drift_in": 0.24, "drift_out": -0.36, "formant": 24], ["from_tick": 39000, "to_tick": 40000]), to: &d)
        n = try Self.flex(d)
        #expect(abs(n[1].pitch - 61) < 1e-4 && n[1].shift == 0 && n[1].gain == -21)
        #expect(LogicProjectData.u16(d.bytes, n[1].at + 20) == 0xFF2E)
        #expect(LogicProjectData.u32(d.bytes, n[1].at + 48) == Self.bits(1.24 - 1))
        #expect(LogicProjectData.u32(d.bytes, n[1].at + 64) == 0x3E75_C28F)
        #expect(LogicProjectData.u32(d.bytes, n[1].at + 72) == 0x3E75_C28F)
        #expect(LogicProjectData.u32(d.bytes, n[1].at + 76) == 0xBEB8_51EC)
        try Self.apply(edit(["pitch": 66.5], ["pitch_from": 64]), to: &d)
        #expect(try Self.flex(d)[2].pitch == 66.5)
        #expect(d.regions().map(\.name) == regions)
        try Self.apply(edit(["reset": true]), to: &d)
        #expect(try d.bytes == Self.flexed().bytes)
        let read = try #require((OfflineProjectEditor.snapshot(d)["regions"] as? [[String: Any]])?.first?["flex_notes"] as? [[String: Any]])
        #expect(read.count == 3 && read[1]["vibrato_percent"] as? Double == 100)

        Self.refuses(edit(["pitch_by": 80]), d, "a pitch is 0 to 127")
        Self.refuses(edit(["pitch_by": 1], ["note": 4]), d, "it has 3")
        Self.refuses(edit(["gain_db": 40]), d, "gain_db from -30")
        Self.refuses(edit(["pitch": 60, "pitch_by": 1]), d, "takes one of")
        Self.refuses(edit(["loud": 1]), d, "does not know the change loud")
        Self.refuses(edit(["reset": true]), d, "nothing to change")
        Self.refuses(edit(["pitch_by": 1], ["region": "Lead"]), d, "is not an audio region")
        Self.refuses(edit(["pitch_by": 1]), try Self.project(), "turn on Flex Pitch")
    }

    // MARK: - Flex Pitch timing (#305)

    /// (source frame, 1/65536 ticks from the region, length in frames, kind) of a block, as in the saves of Logic 13.0.
    struct Mark: Equatable, CustomStringConvertible {
        let frame: Int, place: Int, length: Int, kind: UInt8
        init(_ frame: Int, _ tick: Int, _ fraction: Int, _ length: Int, _ kind: UInt8 = 0) {
            self.frame = frame; self.place = tick << 16 | fraction; self.length = length; self.kind = kind
        }
        var description: String { "(\(frame), \(Double(place) / 65536), \(length), \(kind))" }
    }

    static let one = Mark(2304, 100, 0x4F69, 24156), two = Mark(31024, 1350, 0xB46B, 24101)
    static let three = Mark(59734, 2600, 0xA9F8, 26261), end = Mark(88200, 3840, 0, 0, 3)

    /// A flexed region with the three notes of the measured project; note 1 shifted and softer, note 3 with every edit.
    static func timed() throws -> LogicProjectData {
        var out = try installing([(one, 56.9862), (two, 61.2942), (three, 64.0216), (end, 0)], in: project())
        try apply(["field": "flex_notes", "region": "#1", "note": 1, "change": ["pitch_by": 3, "gain_db": -6]], to: &out)
        let every: [String: Any] = ["pitch_by": -2, "gain_db": 3, "vibrato_percent": 0, "drift_in": 0.5, "drift_out": -0.5, "formant": -100]
        try apply(["field": "flex_notes", "region": "#1", "note": 3, "change": every], to: &out)
        return out
    }

    static func installing(_ list: [(Mark, Double)], in project: LogicProjectData) throws -> LogicProjectData {
        let d = try flexSource(project)
        let r = try #require(d.regions().first { $0.kind == .audio })
        var blocks: [UInt8] = []
        for (mark, pitch) in list {
            let noteFlag: UInt8 = mark.length > 0 ? 0x40 : 0
            var head = Regions.line([5: noteFlag, 6: mark.kind, 7: 0xAA], u32: [0: mark.frame, 12: mark.place >> 16])
            head[10] = UInt8(mark.place & 0xFF); head[11] = UInt8((mark.place >> 8) & 0xFF)
            blocks += head
            blocks += Regions.line([7: 0x88], u32: [0: mark.length])
            blocks += Regions.line([7: 0x88], u32: [8: bits(pitch)])
            for _ in 0..<2 { blocks += Regions.line([7: 0x88]) }
        }
        let song = try #require(d.songContainer())
        var payload = Array(d.bytes[song.events.payload..<song.events.end])
        payload.insert(contentsOf: blocks, at: r.entryHead + 80 - song.events.payload)
        return try d.replacingPayload(of: song.events, with: payload)
    }

    static func marks(_ d: LogicProjectData) throws -> [Mark] {
        let r = try #require(d.regions().first { $0.kind == .audio })
        var out: [Mark] = [], at = r.entryHead + 80
        while d.bytes[at + 7] == 0xAA {
            let tick = LogicProjectData.u32(d.bytes, at + 12), fraction = LogicProjectData.u16(d.bytes, at + 10)
            out.append(Mark(LogicProjectData.u32(d.bytes, at), tick, fraction, LogicProjectData.u32(d.bytes, at + 16), d.bytes[at + 6] & 0x7F))
            at += 80
        }
        return out
    }

    struct Timing: Sendable {
        let field: String, note: Int, key: String, value: Int, marks: [Mark]
    }

    // Same distances as the editor drags. A plain mark holds each end, a second one the last 20 ms before an attack.
    static let firstEnd = Mark(26460, 1152, 0, 0, 0)
    static func hold(_ note: Int, by ticks: Int = 0) -> Mark {
        [Mark(1422, 61 + ticks, 59651, 0, 0), Mark(30142, 1312 + ticks, 19973, 0, 0), Mark(58852, 2562 + ticks, 17298, 0, 0)][note - 1]
    }
    static let timings: [Timing] = [
        Timing(field: "flex_move", note: 2, key: "by_ticks", value: -107, marks: [one, firstEnd, hold(2, by: -107), Mark(31024, 1243, 0xB46B, 24101), Mark(55125, 2293, 0, 0, 0), hold(3), three, end]),
        Timing(field: "flex_move", note: 3, key: "by_ticks", value: 95, marks: [one, two, Mark(55125, 2400, 0, 0, 0), hold(3, by: 95), Mark(59734, 2695, 0xA9F8, 26261), Mark(85995, 3839, 0, 0, 0), end]),
        Timing(field: "flex_resize", note: 2, key: "start_by_ticks", value: 134, marks: [one, firstEnd, hold(2, by: 134), Mark(31024, 1484, 0xB46B, 24101), Mark(55125, 2400, 0, 0, 0), hold(3), three, end]),
        Timing(field: "flex_resize", note: 2, key: "end_by_ticks", value: -162, marks: [one, two, Mark(55125, 2238, 0, 0, 0), hold(3), three, end]),
        Timing(field: "flex_resize", note: 3, key: "end_by_ticks", value: -160, marks: [one, two, three, Mark(85995, 3584, 0, 0, 0), end]),
    ]

    static func timing(_ field: String, _ note: Int, _ more: [String: Any] = [:]) -> [String: Any] {
        ["field": field, "region": "#1", "note": note].merging(more) { _, b in b }
    }

    @Test("moving and resizing keep adjacent starts and interpolated ends fixed", arguments: 0..<5)
    func flexTiming(index: Int) throws {
        let t = Self.timings[index]
        var d = try Self.timed()
        try Self.apply(Self.timing(t.field, t.note, [t.key: t.value]), to: &d)
        #expect(try Self.marks(d) == t.marks)
    }

    @Test func isolatedFirstNoteTiming() throws {
        for field in ["flex_move", "start_by_ticks", "end_by_ticks"] {
            var d = try Self.timed()
            let original = try Self.flex(d)
            let tail = Array(d.bytes[original[1].at..<(original[2].at + 160)])
            for direction in [1, -1] {
                let delta = direction * (field == "end_by_ticks" ? -72 : 72)
                let move = field == "flex_move"
                try Self.apply(Self.timing(move ? field : "flex_resize", 1, [move ? "by_ticks" : field: delta]), to: &d)
                let notes = try Self.flex(d)
                #expect(Array(d.bytes[notes[1].at..<(notes[2].at + 160)]) == tail)
                let offset = direction == 1 ? delta : 0
                let start = field == "end_by_ticks" ? 0 : offset
                let end = field == "start_by_ticks" ? 0 : offset
                let before = field == "end_by_ticks" ? [] : [Self.hold(1, by: start)]
                #expect(try Self.marks(d) == before + [Mark(2304, 100 + start, 0x4F69, 24156),
                                                       Mark(26460, 1152 + end, 0, 0, 0), Self.hold(2), Self.two, Self.three, Self.end])
                let region = try #require(d.regions().first { $0.kind == .audio })
                let issue = d.flexAnalysisIssue(region, notes: d.flexNotes(entryHead: region.entryHead, regionStart: region.start))
                #expect(issue != "unsupported_flex_marker" && issue != "overlapping_flex_markers")
            }
        }
    }

    @Test("a split copies gain and shift alone, a merge keeps the first note's edits, and merging undoes a split's marks")
    func flexSplitValues() throws {
        var d = try Self.timed()
        try d.changeFlexTiming("#1", note: 3, .split(.tick(38400 + 3169), project: nil)) { frame, frames, near in
            #expect([[59734, 13053], [72787, 13208]].contains([frame, frames]) && abs(near - 64.0216) < 1e-4)
            return frame == 59734 ? 64.0856 : 64.0011
        }
        #expect(try Self.marks(d) == [Self.one, Self.two, Mark(59734, 2600, 0xA9F8, 13053), Mark(72787, 3169, 0, 13208), Self.end])
        let halves = try Self.flex(d)
        try #require(halves.count == 4)
        #expect(abs(halves[2].detected - 64.0856) < 1e-4 && abs(halves[3].detected - 64.0011) < 1e-4)
        #expect(halves[2].vibrato == -1 && halves[2].driftOut == -0.5 && halves[2].formant == -1)
        #expect(halves[3].gain == 3 && halves[3].shift == -2 && halves[3].correction == 0)
        #expect(halves[3].vibrato == 0 && halves[3].driftIn == 0 && halves[3].driftOut == 0 && halves[3].formant == 0)
        try d.changeFlexTiming("#1", note: 3, .merge(project: nil)) { frame, frames, _ in
            #expect(frame == 59734 && frames == 26261)
            return 64.0433
        }
        #expect(try Self.marks(d) == [Self.one, Self.two, Self.three, Self.end])
        try d.changeFlexTiming("#1", note: 1, .merge(project: nil)) { _, _, _ in 59.8977 }
        #expect(try Self.marks(d) == [Mark(2304, 100, 0x4F69, 52821), Self.three, Self.end])
        let joined = try Self.flex(d)[0]
        #expect(joined.shift == 3 && joined.gain == -6 && abs(joined.detected - 59.8977) < 1e-4)
        // A note that nearly touches the next carries 0x20 and a byte in three lines; Logic keeps both on the first half only.
        d = try Self.timed()
        var raw = d.bytes
        let two = try Self.flex(d)[1].at
        raw[two + 5] = 0x60; raw[two + 38] = 189; raw[two + 54] = 217; raw[two + 70] = 237
        d = try LogicProjectData(bytes: raw)
        try d.changeFlexTiming("#1", note: 2, .split(.tick(38400 + 1800), project: nil)) { _, _, near in near }
        let at = try Self.flex(d).map(\.at)
        #expect(d.bytes[at[1] + 5] == 0x60 && d.bytes[at[1] + 38] == 189)
        #expect(d.bytes[at[2] + 5] == 0x40 && [38, 54, 70].allSatisfy { d.bytes[at[2] + $0] == 0 })
        // Moved, moved again and moved back is where it was; the mark behind the last note stays.
        d = try Self.timed()
        for by in [40, 40, -80] { try Self.apply(Self.timing("flex_move", 3, ["by_ticks": by]), to: &d) }
        #expect(try Self.marks(d) == [Self.one, Self.two, Mark(55125, 2400, 0, 0, 0), Self.hold(3), Self.three, Mark(85995, 3744, 0, 0, 0), Self.end])
        // Logic's own 04 does not sound: the end is measured without it, and a plain mark takes its place.
        d = try Self.timed()
        try Self.apply(Self.timing("flex_move", 3, ["by_ticks": 40]), to: &d)
        let mark = try #require(try Self.flex(d).last).at + 80
        let moved = try Self.marks(d)
        #expect(moved[5] == Mark(85995, 3784, 0, 0, 0) && d.bytes[mark + 6] == 0)
        d.bytes[mark + 6] = 4
        try Self.apply(Self.timing("flex_resize", 3, ["end_by_ticks": -20]), to: &d)
        let now = try Self.marks(d), heard = moved[4].place + Int((Double(moved[6].place - moved[4].place) * 26261 / 28466).rounded())
        #expect(now.count == 7 && Array(now[..<5]) == Array(moved[..<5]) && now[6] == Self.end)
        #expect(now[5].frame == 85995 && now[5].kind == 0 && now[5].place == heard - (20 << 16))
        let region = try #require(d.regions().first { $0.kind == .audio })
        #expect(d.flexAnalysisIssue(region, notes: d.flexNotes(entryHead: region.entryHead, regionStart: region.start)) != "unsupported_flex_marker")
    }

    @Test("the pitch of a stretch of audio is measured: steady, with vibrato, on both sides of a slide, not in noise")
    func flexPitchMeasured() throws {
        let rate = 44_100.0
        func sung(_ seconds: Double, _ pitch: (Double) -> Double) -> [Float] {
            var phase = 0.0
            return (0..<Int(seconds * rate)).map { i in
                phase += 2 * Double.pi * 440 * pow(2, (pitch(Double(i) / rate) - 69) / 12) / rate
                let tone = (1...5).reduce(0.0) { $0 + sin(phase * Double($1)) / Double($1) }
                return Float(0.2 * tone)
            }
        }
        let steady = try #require(OfflineFlexAudio.pitch(sung(0.4) { _ in 57 }, rate: rate, near: 57.3))
        #expect(abs(steady - 57) < 0.01)
        let wavy = try #require(OfflineFlexAudio.pitch(sung(0.6) { 64 + 0.6 * sin(2 * Double.pi * 5 * $0) }, rate: rate, near: 64))
        #expect(abs(wavy - 64) < 0.05)
        let slide = sung(0.8) { $0 < 0.4 ? 60 : 64 }, half = slide.count / 2
        let low = try #require(OfflineFlexAudio.pitch(Array(slide[..<half]), rate: rate, near: 62)), high = try #require(OfflineFlexAudio.pitch(Array(slide[half...]), rate: rate, near: 62))
        #expect(abs(low - 60) < 0.02 && abs(high - 64) < 0.02)
        #expect(OfflineFlexAudio.pitch([Float](repeating: 0, count: 20_000), rate: rate, near: 60) == nil)
        #expect(OfflineFlexAudio.pitch(sung(0.02) { _ in 60 }, rate: rate, near: 60) == nil)
    }

    /// (start, end, pitch, vibrato in cents), in seconds: the lines played to Logic 13.0, made here by the same formula.
    typealias Sung = (Double, Double, Double, Double)
    static let lineA: [Sung] = [(0.05, 0.60, 57, 0), (0.70, 1.25, 61.3, 0), (1.35, 1.95, 64, 60)]
    static let lineB: [Sung] = [(0.05, 0.45, 57, 0), (0.70, 1.10, 59, 0), (1.30, 1.62, 62, 0), (1.62, 1.95, 64, 0)]

    static func played(_ notes: [Sung]) -> [Float] {
        let rate = 44_100.0
        var out = [Float](repeating: 0, count: 88_200)
        for (start, end, pitch, cents) in notes {
            let first = Int(start * rate), last = Int(end * rate), base = 440 * pow(2, (pitch - 69) / 12)
            var phase = 0.0
            for i in first..<min(last, out.count) {
                let t = Double(i - first) / rate, bend = cents / 1200 * sin(2 * Double.pi * 5.5 * t)
                phase += 2 * Double.pi * base * pow(2, bend) / rate
                let envelope = min(1, t / 0.02, Double(last - i) / rate / 0.03)
                let tone = (1...6).reduce(0.0) { $0 + sin(phase * Double($1)) / pow(Double($1), 1.3) }
                out[i] = Float(Int(max(-1, min(1, 0.35 * envelope * tone)) * 32_000)) / 32_768
            }
        }
        return out
    }

    // Python random.Random with one positive 32-bit seed. Reproduce the actual PCM that
    // Logic heard in flex_gap.py and flex_unseen.py, including the 53-bit uniform draws.
    private struct FixtureRandom {
        var words = [UInt32](repeating: 0, count: 624)
        var index = 0

        init(_ seed: UInt32) {
            words[0] = 19_650_218
            for i in 1..<624 {
                let v = words[i - 1]
                words[i] = 1_812_433_253 &* (v ^ (v >> 30)) &+ UInt32(i)
            }
            var i = 1
            for pass in 0...1 {
                let factor: UInt32 = pass == 0 ? 1_664_525 : 1_566_083_941
                for _ in 0..<(624 - pass) {
                    let v = words[i - 1]
                    let mixed = words[i] ^ ((v ^ (v >> 30)) &* factor)
                    words[i] = pass == 0 ? mixed &+ seed : mixed &- UInt32(i)
                    i += 1
                    if i == 624 { words[0] = words[623]; i = 1 }
                }
            }
            words[0] = 0x8000_0000
        }

        mutating func next() -> UInt32 {
            let i = index
            index = (i + 1) % 624
            let v = (words[i] & 0x8000_0000) | (words[index] & 0x7fff_ffff)
            var y = words[(i + 397) % 624] ^ (v >> 1)
            if v & 1 != 0 { y ^= 0x9908_b0df }
            words[i] = y
            y ^= y >> 11
            y ^= (y << 7) & 0x9d2c_5680
            y ^= (y << 15) & 0xefc6_0000
            return y ^ (y >> 18)
        }

        mutating func uniform() -> Double {
            let high = Double(next() >> 5)
            let low = Double(next() >> 6)
            return 2 * (high * 67_108_864 + low) / 9_007_199_254_740_992 - 1
        }
    }

    static func noisyLine() -> [Float] {
        var b = played(lineB), random = FixtureRandom(5)
        for i in Int(1.10 * 44100)..<Int(1.30 * 44100) {
            b[i] = Float(Int(random.uniform() * 900)) / 32768
        }
        return b
    }

    static func unseenLine() -> [Float] {
        var x = played([(0.03, 0.33, 55, 0), (0.45, 0.78, 60.2, 0), (0.93, 1.25, 57, 40),
                        (1.40, 1.66, 63, 0), (1.80, 1.97, 59, 0)])
        var random = FixtureRandom(11)
        for (lo, hi, level) in [(0.33, 0.45, 2500.0), (0.78, 0.93, 250.0), (1.25, 1.40, 1200.0)] {
            var soft = 0.0
            for i in Int(lo * 44100)..<Int(hi * 44100) {
                soft += 0.3 * (random.uniform() * level - soft)
                x[i] = Float(Int(soft)) / 32768
            }
        }
        return x
    }

    @Test("frozen merge estimates against Logic 13 and a half-step grid")
    func flexMergedPitch() throws {
        let a = Self.played(Self.lineA), b = Self.noisyLine(), u = Self.unseenLine()
        // Logic Join pitch and frozen Python estimate. Noisy spans exercise the estimator
        // alone, including multi-note spans that would require a refused intermediate join.
        let rows: [([Float], Int, Int, Double, Double, Bool)] = [
            (a, 2304, 52821, 59.8977, 59.8960, true), (a, 2304, 83691, 61.6628, 61.6345, true),
            (a, 59734, 26261, 64.0433, 64.0422, true), (b, 2304, 46647, 60.5092, 60.5427, true),
            (b, 57554, 28882, 63.0563, 63.0455, true), (b, 2304, 84132, 62.1635, 62.2073, false),
            (b, 31047, 40395, 61.9751, 62.1330, false), (u, 1434, 32964, 59.2070, 59.3785, false),
            (u, 20094, 35031, 60.4386, 60.4596, false), (u, 41112, 31653, 61.5277, 61.4781, false),
            (u, 61951, 25367, 63.1623, 63.0736, true), (u, 1434, 85884, 61.4458, 61.4518, false),
        ]
        for (x, start, frames, logic, frozen, writable) in rows {
            let span = start..<(start + frames)
            let pitch = try #require(OfflineFlexAudio.mergedPitch(x, rate: 44100, span: span))
            let fine = try #require(OfflineFlexAudio.mergedPitch(x, rate: 44100, span: span, stepSeconds: 0.0025))
            #expect(abs(pitch - frozen) < 0.001, "span \(span)")
            #expect(abs(pitch - fine) < 0.05, "span \(span)")
            if writable { #expect(abs(Double(Float(pitch)) - logic) <= 0.1, "span \(span)") }
        }
        #expect(OfflineFlexAudio.mergedPitch([], rate: 44100) == nil)
        #expect(OfflineFlexAudio.mergedPitch([Float](repeating: 0.1, count: 5000), rate: 44100) == 69)
    }

    @Test("the three unseen breaths and known noise refuse before writing, silence and legato merge")
    func flexGapPolicy() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let media = dir.appendingPathComponent("Media/Audio Files")
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        func fixture(_ x: [Float], _ notes: [(Int, Int, Double)], near: Int? = nil) throws -> LogicProjectData {
            var wav = Regions.wav(frames: x.count)
            for (i, sample) in x.enumerated() {
                let word = UInt16(bitPattern: Int16(sample * 32768))
                wav[44 + 2 * i] = UInt8(truncatingIfNeeded: word)
                wav[45 + 2 * i] = UInt8(word >> 8)
            }
            try Data(wav).write(to: media.appendingPathComponent("tone.wav"))
            var list: [(Mark, Double)] = []
            for (frame, length, pitch) in notes {
                list.append((Mark(frame, frame * 3840 / 88200, 0, length), pitch))
            }
            list.append((Self.end, 0))
            let d = try Self.installing(list, in: LogicProjectData(bytes: Regions.audioProjectBytes()))
            guard let near else { return d }
            var raw = d.bytes
            let at = try Self.flex(d)[near].at
            raw[at + 5] |= 0x20
            return try LogicProjectData(bytes: raw)
        }
        @discardableResult
        func join(_ original: LogicProjectData, _ number: Int, _ logic: Double?) throws -> LogicProjectData {
            var d = original
            do {
                try d.changeFlexTiming("#1", note: number, .merge(project: dir.path))
                let wanted = try #require(logic)
                let note = try Self.flex(d)[number - 1]
                #expect(abs(note.detected - wanted) <= 0.1)
                let before = try Self.flex(original)
                #expect(try Self.flex(d).count == before.count - 1)
            } catch LogicProjectData.Failure.outOfRange(let why) {
                #expect(logic == nil && why.contains("sound") && why.contains("Join"), "\(why)")
                #expect(d.bytes == original.bytes)
            }
            return d
        }
        var a = try fixture(Self.played(Self.lineA), [(2304, 24156, 57), (31024, 24101, 61.3),
                                                     (59734, 13053, 64), (72787, 13208, 64)])
        a = try join(a, 3, 64.0433)
        a = try join(a, 1, 59.8977)
        try join(a, 1, 61.6628)

        let u = try fixture(Self.unseenLine(), [(1434, 13119, 55), (20094, 14304, 60.2), (41112, 14013, 57),
                                              (61951, 10814, 63), (79558, 7760, 59)])
        for n in 1...3 { try join(u, n, nil) }
        try join(u, 4, 63.1623)
        let source = try Base.makeProject(in: dir, bytes: u.bytes)
        try FileManager.default.copyItem(at: media.deletingLastPathComponent(), to: source.appendingPathComponent("Media"))
        let dest = dir.appendingPathComponent("Refused.logicx")
        let request = try OfflineProjectEditor.parse(["source": source.path, "destination": dest.path,
                                                      "edits": [Self.timing("flex_merge", 2)]])
        let logic = Base.FakeLogic()
        let out = await OfflineProjectEditor.run(request, session: logic.session())
        let writeAttempted = try #require(out.json["write_attempted"] as? Bool)
        #expect(!writeAttempted)
        let mentionsSound = try #require((out.json["hint"] as? String)?.contains("sound between"))
        #expect(mentionsSound)
        #expect(logic.log.isEmpty && !FileManager.default.fileExists(atPath: dest.path))

        let b = try fixture(Self.noisyLine(), [(2304, 17541, 57), (31047, 17904, 59), (57554, 13888, 62),
                                             (71909, 14527, 64)], near: 2)
        try join(b, 1, 60.5092)
        try join(b, 2, nil)
        try join(b, 3, 63.0563)
    }

    @Test("the gap gate measures peaks, keeps short gaps and allows marked legato only up to 15 ms")
    func flexGapEdges() throws {
        func check(_ count: Int, _ peak: Float, at frame: Int, near: Bool = false) throws {
            try OfflineFlexAudio.checkGap(0..<count, rate: 48000, near: near) { $0 == frame ? peak : 0 }
        }
        try check(0, 1, at: 0)
        try check(1, -0.00099, at: 0)
        try check(2000, 1, at: 479)
        try check(720, 1, at: 360, near: true)
        #expect(throws: LogicProjectData.Failure.self) { try check(1, -0.001, at: 0) }
        #expect(throws: LogicProjectData.Failure.self) { try check(2000, 1, at: 480) }
        #expect(throws: LogicProjectData.Failure.self) { try check(721, 1, at: 360, near: true) }
    }

    @Test("what a Flex timing edit refuses")
    func flexTimingRefusals() throws {
        let d = try Self.timed()
        Self.refuses(Self.timing("flex_move", 1, ["by_ticks": 199]), d, "would reach")
        Self.refuses(Self.timing("flex_move", 2, ["by_ticks": -199]), d, "on or before")
        var split = d
        try split.changeFlexTiming("#1", note: 1, .split(.tick(38400 + 500), project: nil)) { _, _, near in near }
        Self.refuses(Self.timing("flex_resize", 1, ["end_by_ticks": -10]), split, "shares its end")
        Self.refuses(Self.timing("flex_resize", 2, ["start_by_ticks": 10]), split, "shares its start")
        Self.refuses(Self.timing("flex_move", 1, ["by_ticks": -101]), d, "before the region")
        Self.refuses(Self.timing("flex_move", 2, ["by_ticks": -1251]), d, "on or before the marker before it")
        Self.refuses(Self.timing("flex_move", 2, ["by_ticks": 1239]), d, "would reach the next note or the region's end")
        Self.refuses(Self.timing("flex_move", 3, ["by_ticks": 96]), d, "the region's end")
        Self.refuses(Self.timing("flex_resize", 2, ["start_by_ticks": 1100]), d, "would reach")
        Self.refuses(Self.timing("flex_resize", 2, ["end_by_ticks": -1250]), d, "on or before")
        Self.refuses(Self.timing("flex_resize", 3, ["end_by_ticks": 96]), d, "the region's end")
        Self.refuses(Self.timing("flex_resize", 2, ["start_by_ticks": 5, "end_by_ticks": 5]), d, "one of them")
        Self.refuses(Self.timing("flex_split", 2, ["tick": 38400 + 2500]), d, "is not inside Flex Pitch note 2")
        Self.refuses(Self.timing("flex_split", 2, ["tick": 38400 + 1800]), d, "audio file is not recorded")
        Self.refuses(Self.timing("flex_merge", 1), d, "audio file is not recorded")
        Self.refuses(Self.timing("flex_merge", 3), d, "is the last one")
        Self.refuses(Self.timing("flex_move", 4, ["by_ticks": 5]), d, "it has 3")
        Self.refuses(Self.timing("flex_move", 1), d, "needs by_ticks")
        Self.refuses(Self.timing("flex_move", 1, ["by_ticks": 5]), try Self.project(), "turn on Flex Pitch")
        Self.refuses(Self.timing("flex_move", 1, ["by_ticks": 5, "region": "Lead"]), d, "is not an audio region")
    }

    // MARK: - Through the editor

    private func run(in dir: URL, _ edits: [[String: Any]], _ logic: Base.FakeLogic, lanes: [UInt8] = []) async throws -> (OfflineProjectEditor.Outcome, URL) {
        let src = try Base.makeProject(in: dir, bytes: Self.projectBytes(lanes: lanes, tempos: [(38400, 120), (46080, 60), (53760, 90)]))
        let dst = dir.appendingPathComponent("E.logicx")
        let request = try OfflineProjectEditor.parse(["source": src.path, "destination": dst.path, "edits": edits])
        return (await OfflineProjectEditor.run(request, session: logic.session()), dst)
    }

    @Test("Flex survives 120 to 110, distinguishing live failure from both changed tempo keys", arguments: [0, 1, 2])
    func flexTempo(mode: Int) async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let original = try Self.timed()
        let src = try Base.makeProject(in: dir, bytes: original.bytes)
        let dst = dir.appendingPathComponent("Tempo.logicx")
        let request = OfflineProjectEditor.Request(source: src.path, destination: dst.path, owned: false, operations: [.tempo(bpm: 110)])
        let logic = Base.FakeLogic()
        logic.tempo = mode == 1 ? 120 : 110
        if mode == 2 { logic.resave = { _ in original.bytes } }
        let out = await OfflineProjectEditor.run(request, session: logic.session())
        if mode == 0 {
            #expect(out.success)
            #expect(logic.log == ["open", "save", "close", "open", "save", "close"])
            let saved = try OfflineProjectEditor.load(dst)
            #expect(saved.tempo()?.bpm == 110)
            #expect(saved.flexState() == original.flexState())
        } else {
            #expect(!out.success)
            let detail = try #require(out.json["diagnostic"] as? String)
            #expect(detail.hasPrefix("Round 1:"))
            if mode == 1 {
                #expect(logic.log == ["open", "close"])
                #expect(detail.contains("live_tempo after opening: expected 110.0, observed 120.0"))
            } else {
                #expect(detail.contains("tempo expected 110.0000, observed 120.0000"))
                #expect(detail.contains("tempo_map expected 38400:110.0, observed 38400:120.0"))
            }
        }
    }

    @Test("automation, notes and a tempo deletion verify through two round trips, also when Logic sets the fader from its lane")
    func roundTrip() async throws {
        let logic = Base.FakeLogic()
        logic.tempo = 120
        logic.resave = { bytes in
            var d = try! LogicProjectData(bytes: bytes)
            try! d.setFader("Audio 1", decibels: -6)
            return d.bytes
        }
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let (out, dst) = try await run(in: dir, [
            Self.volume("automation_fade", ["from_bar": 1, "to_bar": 3, "from_value": -6, "to_value": 0]),
            ["field": "notes", "region": "Lead", "pitch_from": 62, "pitch_to": 62, "change": ["velocity": 20]],
            ["field": "tempo_delete", "point": 2],
        ], logic)
        #expect(out.success, "\(out.json)")
        let edited = try OfflineProjectEditor.load(dst)
        let ramp = try Self.points(edited)
        let actualRamp: [Double] = ramp.map(\.value)
        let expectedRamp: [Double] = (0...512).map { (index: Int) -> Double in
            let offset = 26.0 * Double(index) / 512.0
            return 64.0 + offset
        }
        #expect(actualRamp == expectedRamp)
        #expect(ramp.filter({ $0.node }).map(\.value) == [64, 90])
        #expect(edited.tempoEvents().map(\.bpm) == [120, 90])
        #expect(try Self.notes(edited, "Lead").map { $0[2] } == [100, 20, 100, 100])
    }

    @Test("a save that drops the points, or moves another value, fails verification", arguments: [true, false])
    func roundTripMismatch(dropsPoints: Bool) async throws {
        let logic = Base.FakeLogic()
        logic.tempo = 120
        logic.resave = { bytes in
            var d = try! LogicProjectData(bytes: bytes)
            if dropsPoints { try! d.setLane(channel: "Audio 1", .fader(number: 7, relative: false), []) } else { try! d.setPan("Audio 1", 5) }
            return d.bytes
        }
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let (out, _) = try await run(in: dir, [Self.volume("automation_set", ["points": [["bar": 1, "value": -3]]])], logic)
        #expect(!out.success)
        #expect(out.json["error"] as? String == "readback_mismatch")
        let hint = try #require(out.json["hint"] as? String)
        #expect(hint.contains(dropsPoints ? "automation:Audio 1" : "pan:Audio 1"), "\(hint)")
    }

    @Test("a plug-in inserted above an automated one takes its lane along, in a Korean Logic's project too")
    func laneFollowsPlugin() async throws {
        let logic = Base.FakeLogic()
        logic.tempo = 120
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let (out, dst) = try await run(in: dir, [["field": "plugin_insert", "channel": "Audio 1", "slot": 1, "value": "Chorus"]], logic,
                                       lanes: Self.parameter(38400, 0.5, slot: 2, number: 0))
        #expect(out.success, "\(out.json)")
        #expect(try Self.points(OfflineProjectEditor.load(dst), .parameter(slot: 3, index: 0)).map(\.value) == [0.5])
    }

    // MARK: - The oracle

    @Test("on a Logic 13 save, fader and plug-in lanes match logicxkit byte for byte",
          .enabled(if: Tracks.fixture != nil && Tracks.oracleSource != nil))
    func oracle() throws {
        var compared = 0
        try Tracks.eachFixture {
            let original = try OfflineProjectEditor.load(URL(fileURLWithPath: try #require(Tracks.fixture)))
            guard let label = original.channels().map(\.label).first(where: { (try? original.automationHome(channel: $0)) != nil }) else { return }
            let object = try original.automationHome(channel: label).object
            var ours = original
            try ours.setLane(channel: label, .fader(number: 7, relative: false), [.init(position: 38400 << 16, value: 90), .init(position: 46080 << 16 | 0x8000, value: 31)])
            try ours.setLane(channel: label, .fader(number: 10, relative: false), [.init(position: 40000 << 16, value: 64)])
            try ours.setLane(channel: label, .parameter(slot: 3, index: 9), [.init(position: 38400 << 16, value: 0.25), .init(position: 50000 << 16, value: 1)])
            try ours.setLane(channel: label, .fader(number: 10, relative: false), [])
            let (dir, scratch) = try Base.tempDir()
            defer { scratch.remove() }
            let input = dir.appendingPathComponent("in"), output = dir.appendingPathComponent("out")
            try Data(original.bytes).write(to: input)
            let script = """
            import sys
            from logicxkit.logic.services.regions.automation_write import set_lane, set_param_lane, clear_lane
            d = open(sys.argv[1], 'rb').read(); o = int(sys.argv[3])
            d = set_lane(d, o, 7, [(38400, 90), (46080, 31, 0x8000)])
            d = set_lane(d, o, 10, [(40000, 64)])
            d = set_param_lane(d, o, 9, [(38400, 0.25), (50000, 1.0)], 3)
            d = clear_lane(d, o, 10)
            open(sys.argv[2], 'wb').write(d)
            """
            let p = Process()
            p.executableURL = URL(fileURLWithPath: try #require(Tracks.oracleSource))
            p.arguments = ["-I", "-c", script, input.path, output.path, "\(object)"]
            try p.run()
            p.waitUntilExit()
            try #require(p.terminationStatus == 0)
            #expect([UInt8](try Data(contentsOf: output)) == ours.bytes)
            compared += 1
        }
        #expect(compared > 0)
    }
}
