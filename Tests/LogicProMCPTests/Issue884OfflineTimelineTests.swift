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
        try Self.apply(Self.volume("automation_fade", ["from_bar": 2, "to_bar": 4, "from_value": 0, "to_value": "-inf"]), to: &fresh)
        let faded = try Self.points(fresh)
        #expect(faded.first == .init(position: 42240 << 16, value: 90) && faded.last == .init(position: 49920 << 16, value: 0))
        #expect(faded.map(\.value) == (0...90).reversed().map(Double.init))
        #expect(Self.glides(faded, from: 42240, to: 49920, step: 1.01) { 90 - 90 * Double($0 - 42240) / 7680 })

        var d = try Self.project(Self.fader(38400, 90) + Self.fader(44160, 70) + Self.fader(61440, 90))
        try Self.apply(Self.volume("automation_fade", ["from_marker": "Intro", "to_marker": "Verse", "to_value": -6]), to: &d)
        #expect(try Self.points(d).map(\.value) == (64...90).reversed().map(Double.init))
        d = try Self.project(Self.fader(38400, 90) + Self.fader(46080, 70) + Self.fader(61440, 90))
        try Self.apply(Self.volume("automation_fade", ["from_tick": 42240, "to_tick": 49920, "to_value": -6]), to: &d)
        #expect(try Self.at([38400, 42239.5, 42240, 49920, 61440], Self.points(d)) == [90, 80, 80, 64, 90])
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

    @Test("whole plug-in trim preserves fractional positions and its inverse restores exact stored points")
    func wholePluginTrim() async throws {
        let id = LogicProjectData.LaneID.parameter(slot: 2, index: 0)
        var lane = Self.parameter(38400, 0.500000123, slot: 2, number: 0)
        lane[3] = 128
        lane += Self.parameter(46080, 0.75, slot: 2, number: 0)
        let original = try Self.project(lane)
        let before = try Self.points(original, id)
        let scale = try original.laneTarget(channel: "Audio 1", parameter: "Threshold", slot: 2).scale
        let (out, dst) = try await run([["field": "automation_trim", "channel": "Audio 1", "parameter": "Threshold",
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

    @Test("two offline track references resolve against the same snapshot and a stale or invalid batch writes nothing")
    func trimRefs() async throws {
        typealias Editor = OfflineProjectEditor
        let dir = try Base.tempDir()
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
        let (out, _) = try await run([["field": "automation_trim", "channel": "Audio 1", "slot": 2,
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
    static func flexed() throws -> LogicProjectData {
        let d = try project()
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

    // MARK: - Through the editor

    private func run(_ edits: [[String: Any]], _ logic: Base.FakeLogic, lanes: [UInt8] = []) async throws -> (OfflineProjectEditor.Outcome, URL) {
        let dir = try Base.tempDir()
        let src = try Base.makeProject(in: dir, bytes: Self.projectBytes(lanes: lanes, tempos: [(38400, 120), (46080, 60), (53760, 90)]))
        let dst = dir.appendingPathComponent("E.logicx")
        let request = try OfflineProjectEditor.parse(["source": src.path, "destination": dst.path, "edits": edits])
        return (await OfflineProjectEditor.run(request, session: logic.session()), dst)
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
        let (out, dst) = try await run([
            Self.volume("automation_fade", ["from_bar": 1, "to_bar": 3, "from_value": -6, "to_value": 0]),
            ["field": "notes", "region": "Lead", "pitch_from": 62, "pitch_to": 62, "change": ["velocity": 20]],
            ["field": "tempo_delete", "point": 2],
        ], logic)
        #expect(out.success, "\(out.json)")
        let edited = try OfflineProjectEditor.load(dst)
        #expect(try Self.points(edited).map(\.value) == (64...90).map(Double.init))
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
        let (out, _) = try await run([Self.volume("automation_set", ["points": [["bar": 1, "value": -3]]])], logic)
        #expect(!out.success)
        #expect(out.json["error"] as? String == "readback_mismatch")
        let hint = try #require(out.json["hint"] as? String)
        #expect(hint.contains(dropsPoints ? "automation:Audio 1" : "pan:Audio 1"), "\(hint)")
    }

    @Test("a plug-in inserted above an automated one takes its lane along, in a Korean Logic's project too")
    func laneFollowsPlugin() async throws {
        let logic = Base.FakeLogic()
        logic.tempo = 120
        let (out, dst) = try await run([["field": "plugin_insert", "channel": "Audio 1", "slot": 1, "value": "Chorus"]], logic,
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
            let dir = try Base.tempDir(), input = dir.appendingPathComponent("in"), output = dir.appendingPathComponent("out")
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
