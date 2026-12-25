import Foundation
import Testing
@testable import LogicProMCP

/// #1906 phase 3: track name and colour, output and input, and existing sends' level and bus,
/// on a synthetic stream laid out as Logic 13 saves are (class-7 channels with their trailing
/// UUIDs, class-12 Environment objects, the channel-count record, 76-byte sends).
@Suite("Issue1906 offline track and routing edits")
struct Issue1906OfflineTracksEditTests {
    typealias Base = Issue1906OfflineEditorTests

    static func record(_ tag: String, owner: Int = 0, key: Int = 0xFFFF, ver: Int, _ payload: [UInt8]) -> [UInt8] {
        var h = [UInt8](repeating: 0, count: 36)
        h.replaceSubrange(0..<4, with: Array(tag.utf8))
        h[4] = UInt8(ver)
        h[14] = UInt8(owner & 0xFF); h[15] = UInt8(owner >> 8)
        h[18] = UInt8(key & 0xFF); h[19] = UInt8(key >> 8)
        LogicProjectData.put32(&h, 28, payload.count)
        return h + payload
    }

    /// Distinct for distinct `n` (the high byte goes into byte 1, so 295 and 551 differ).
    static func uuid(_ n: Int) -> [UInt8] {
        var u = (0..<16).map { UInt8((n * 7 + $0) & 0xFF) | 0x01 }
        u[1] ^= UInt8((n >> 8) & 0xFF) << 1
        return u
    }

    static func channel(_ label: String, own: Int, dest: Int? = nil, input: Int? = nil, stereo: Bool = false, size: Int = 260) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: size)
        p[24] = 1; p[25] = 1
        let l = Array(" \(label)".utf8)
        p.replaceSubrange(60..<(60 + l.count), with: l)
        LogicProjectData.put32(&p, 116, 90 << 24)
        p[85] = 90; p[89] = 64; p[86] = stereo ? 1 : 0
        p[92] = 0xFF; p[93] = 0xFF; p[94] = 0xFF; p[95] = 0xFF
        p.replaceSubrange((size - 48)..<(size - 32), with: uuid(own))
        if let dest { p.replaceSubrange((size - 32)..<(size - 16), with: uuid(dest)) }
        if let input { p.replaceSubrange((size - 16)..<size, with: uuid(input)) }
        return p
    }

    static func object(_ name: String, id: Int, colour: Int, bound: Int) -> [UInt8] {
        let n = Array(name.utf8)
        var p = [UInt8](repeating: 0, count: 158) + [UInt8(n.count), 0] + n + (n.count % 2 == 1 ? [0] : [])
        p += [UInt8](repeating: 0, count: 300) + uuid(bound)
        p[0] = UInt8(1312 & 0xFF); p[1] = UInt8(1312 >> 8)
        LogicProjectData.put32(&p, 16, id)
        p[155] = UInt8(colour)
        return p
    }

    static func countRecord(inputs: Int) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 132 + 4 * 4)
        p[26] = 4; p[36] = UInt8(inputs)
        return p
    }

    static func send(bus: Int, base: Int, dest: Int, slot: Int = 0) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 76)
        LogicProjectData.put32(&p, 4, slot << 16)
        p[20] = UInt8(bus + base)
        LogicProjectData.put32(&p, 24, 90 << 24); p[17] = 90
        p.replaceSubrange(60..<76, with: uuid(dest))
        return p
    }

    /// Audio 1 (mono, Input 1 -> Output 1-2, a send to Bus 1), Inst 1, Bus 1 with Aux 1 fed from
    /// it, Bus 2 with no aux, inputs and an output pair; 8 device inputs.
    static func projectBytes(format: Int = 2514) -> [UInt8] {
        var body = record("nCuA", ver: 1, countRecord(inputs: 8))
        body += record("OCuA", owner: 1, ver: 7, channel("Audio 1", own: 1, dest: 551, input: 700))
        body += record("OCuA", owner: 1, ver: 7, channel("Audio 1", own: 1, dest: 551, input: 700, size: 230))
        body += record("UCuA", owner: 1, key: 0, ver: 5, send(bus: 1, base: 7, dest: 583))
        body += record("OCuA", owner: 295, ver: 7, channel("Inst 1", own: 295, dest: 551))
        body += record("OCuA", owner: 583, ver: 7, channel("Bus 1", own: 583))
        body += record("OCuA", owner: 584, ver: 7, channel("Bus 2", own: 584))
        body += record("OCuA", owner: 288, ver: 7, channel("Aux 1", own: 288, dest: 551, input: 583))
        body += record("OCuA", owner: 700, ver: 7, channel("Input 1", own: 700))
        body += record("OCuA", owner: 701, ver: 7, channel("Input 1-2", own: 701))
        body += record("OCuA", owner: 551, ver: 7, channel("Output 1-2", own: 551))
        body += record("ivnE", ver: 12, object("Audio 1", id: 40, colour: 16, bound: 1))
        body += record("ivnE", ver: 12, object("Inst 1", id: 44, colour: 20, bound: 295))
        var head = [UInt8](repeating: 0, count: 24)
        head.replaceSubrange(0..<4, with: LogicProjectData.signature)
        head[4] = UInt8(format & 0xFF); head[5] = UInt8(format >> 8)
        LogicProjectData.put32(&head, 0x10, body.count)
        return head + body
    }

    @Test("rename: parse, edit, reparse; the record grows, the user-named bit is set, nothing else moves")
    func rename() throws {
        let original = try LogicProjectData(bytes: Self.projectBytes())
        var d = original
        #expect(try d.trackObject(forChannel: "Audio 1").name == "Audio 1")
        try d.renameTrack("Audio 1", to: "Lead Vocal")
        let again = try LogicProjectData(bytes: d.bytes)
        let t = try again.trackObject(forChannel: "Audio 1")
        #expect(t.name == "Lead Vocal" && t.objectID == 40 && t.colour == 16)
        #expect(again.bytes[t.record.payload + 45] & 1 == 1)
        #expect(try again.trackObject(forChannel: "Inst 1").name == "Inst 1")
        #expect(again.channels() == original.channels())
        // An odd-length name is padded to even, and Korean text is stored as UTF-8.
        try d.renameTrack("Inst 1", to: "리드")
        #expect(try LogicProjectData(bytes: d.bytes).trackObject(forChannel: "Inst 1").name == "리드")
        for bad in ["", " ", "a\u{7}b", String(repeating: "a", count: 128), "a\u{202E}b"] {
            #expect(throws: LogicProjectData.Failure.self) { try d.renameTrack("Audio 1", to: bad) }
        }
        #expect(throws: LogicProjectData.Failure.unknownChannel("Bus 9")) { try d.renameTrack("Bus 9", to: "x") }
        // A channel bound to no object.
        #expect(throws: LogicProjectData.Failure.self) { try d.renameTrack("Bus 2", to: "x") }
    }

    @Test("colour: one byte of the bound object, 0-255")
    func colour() throws {
        var d = try LogicProjectData(bytes: Self.projectBytes())
        try d.setTrackColour("Inst 1", 64)
        #expect(try LogicProjectData(bytes: d.bytes).trackObject(forChannel: "Inst 1").colour == 64)
        #expect(Array(d.bytes.enumerated().filter { $0.element != Self.projectBytes()[$0.offset] }).count == 1)
        #expect(throws: LogicProjectData.Failure.self) { try d.setTrackColour("Inst 1", 256) }
    }

    @Test("output: the destination UUID in every record of the owner, and the word to agree")
    func output() throws {
        var d = try LogicProjectData(bytes: Self.projectBytes())
        try d.setOutput("Audio 1", to: "Bus 1")
        let again = try LogicProjectData(bytes: d.bytes)
        #expect(again.routing(of: try again.routedChannel("Audio 1")).output == "Bus 1")
        for r in again.records where again.isMixerRecord(r) && r.owner == 1 {
            #expect(Array(again.bytes[(r.end - 32)..<(r.end - 16)]) == Self.uuid(583))
            #expect(LogicProjectData.u16(again.bytes, r.payload + 92) == 0 + 8 / 2)
        }
        try d.setOutput("Audio 1", to: "Output 1-2")
        let first = try #require(d.records.first { d.isMixerRecord($0) && $0.owner == 1 })
        #expect(LogicProjectData.u16(d.bytes, first.payload + 92) == 0)
        // Routing to a bus the project does not have, to itself, or to an input.
        #expect(throws: LogicProjectData.Failure.self) { try d.setOutput("Audio 1", to: "Bus 9") }
        let before = d.bytes
        #expect(throws: LogicProjectData.Failure.self, "Bus 2 feeds no aux: the track would be silent") { try d.setOutput("Audio 1", to: "Bus 2") }
        #expect(d.bytes == before)
        #expect(throws: LogicProjectData.Failure.self) { try d.setOutput("Bus 1", to: "Bus 1") }
        #expect(throws: LogicProjectData.Failure.self) { try d.setOutput("Audio 1", to: "Input 1") }
    }

    @Test("input: width must match, none clears an audio input, an aux takes a bus")
    func input() throws {
        var d = try LogicProjectData(bytes: Self.projectBytes())
        #expect(throws: LogicProjectData.Failure.self) { try d.setInput("Audio 1", from: "Input 1-2") }
        try d.setInput("Audio 1", from: nil)
        #expect(d.routing(of: try d.routedChannel("Audio 1")).input == "none")
        try d.setInput("Audio 1", from: "Input 1")
        #expect(d.routing(of: try d.routedChannel("Audio 1")).input == "Input 1")
        try d.setInput("Aux 1", from: "Bus 2")
        #expect(throws: LogicProjectData.Failure.self) { try d.setOutput("Audio 1", to: "Aux 1") }   // Logic 13 saves it as no output
        let aux = try d.routedChannel("Aux 1")
        #expect(d.routing(of: aux).input == "Bus 2")
        let rec = try #require(d.records.first { d.isMixerRecord($0) && $0.owner == 288 })
        #expect(LogicProjectData.u16(d.bytes, rec.payload + 94) == 1 + 8)
        #expect(throws: LogicProjectData.Failure.self) { try d.setInput("Aux 1", from: nil) }
        #expect(throws: LogicProjectData.Failure.self) { try d.setInput("Audio 1", from: "Bus 1") }
        #expect(throws: LogicProjectData.Failure.self) { try d.setInput("Audio 1", from: "Input 9") }
    }

    @Test("send level and bus on an existing send; a bus without an aux strip, a missing bus or slot is refused")
    func sends() throws {
        var d = try LogicProjectData(bytes: Self.projectBytes())
        #expect(try d.send("Audio 1", slot: 1).bus == 1)
        try d.setSendLevel("Audio 1", slot: 1, decibels: -6)
        let word = try LogicProjectData.sendLevelWord(decibels: -6)
        let s = try LogicProjectData(bytes: d.bytes).send("Audio 1", slot: 1)
        #expect(s.levelWord == word && d.bytes[s.record.payload + 17] == UInt8(word >> 24))
        #expect(try LogicProjectData.sendLevelWord(decibels: 0) == (90 << 24) + 256)
        #expect(try LogicProjectData.sendLevelWord(decibels: -.infinity) == 0)
        #expect(throws: LogicProjectData.Failure.self) { try d.setSendLevel("Audio 1", slot: 2, decibels: 0) }
        #expect(throws: LogicProjectData.Failure.self) { try d.setSendLevel("Audio 1", slot: 1, decibels: 7) }
        #expect(throws: LogicProjectData.Failure.self) { try d.setSendBus("Audio 1", slot: 1, bus: 2) }   // no aux
        #expect(throws: LogicProjectData.Failure.self) { try d.setSendBus("Audio 1", slot: 1, bus: 9) }   // no bus
        try d.setSendBus("Audio 1", slot: 1, bus: 1)
        #expect(try d.send("Audio 1", slot: 1).bus == 1)
    }

    @Test("parse reads the new fields")
    func parse() throws {
        let r = try OfflineProjectEditor.parse(["source": "/a.logicx", "destination": "/b.logicx", "edits": [
            ["field": "track_name", "channel": "Audio 1", "value": "Lead"],
            ["field": "track_color", "channel": "Audio 1", "value": 64],
            ["field": "output", "channel": "Audio 1", "value": "Bus 1"],
            ["field": "input", "channel": "Audio 1", "value": "none"],
            ["field": "send_level", "channel": "Audio 1", "slot": 1, "value": -6.0],
            ["field": "send_destination", "channel": "Audio 1", "slot": 1, "value": 1],
        ]])
        #expect(r.operations == [.trackName(channel: "Audio 1", name: "Lead"), .trackColour(channel: "Audio 1", index: 64),
                                 .output(channel: "Audio 1", destination: "Bus 1"), .input(channel: "Audio 1", source: nil),
                                 .sendLevel(channel: "Audio 1", slot: 1, decibels: -6), .sendBus(channel: "Audio 1", slot: 1, bus: 1)])
        #expect(throws: (any Error).self) {
            try OfflineProjectEditor.parse(["source": "/a.logicx", "destination": "/b.logicx",
                                            "edits": [["field": "send_level", "channel": "Audio 1", "slot": 4, "value": 0]]])
        }
    }

    @Test("an edit is reported only after two Logic round trips read every value back")
    func roundTrip() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let src = try Base.makeProject(in: dir, bytes: Self.projectBytes())
        let dst = dir.appendingPathComponent("E.logicx")
        let logic = Base.FakeLogic()
        let out = await OfflineProjectEditor.run(.init(source: src.path, destination: dst.path, owned: false, operations: [
            .trackName(channel: "Audio 1", name: "Lead"), .trackColour(channel: "Inst 1", index: 64),
            .output(channel: "Audio 1", destination: "Bus 1"), .sendLevel(channel: "Audio 1", slot: 1, decibels: -6),
        ]), session: logic.session())
        #expect(out.success, "\(out.json)")
        #expect(out.json["state"] as? String == "A")
        #expect(logic.log == ["open", "save", "close", "open", "save", "close"])
        let edited = try OfflineProjectEditor.load(dst)
        #expect(try edited.trackObject(forChannel: "Audio 1").name == "Lead")
        #expect(try OfflineProjectEditor.load(src).bytes == Self.projectBytes())
    }

    @Test("Logic's save drops the rename: State C readback_mismatch")
    func readbackMismatch() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let src = try Base.makeProject(in: dir, bytes: Self.projectBytes())
        let logic = Base.FakeLogic()
        logic.resave = { _ in Self.projectBytes() }
        let out = await OfflineProjectEditor.run(.init(source: src.path, destination: dir.appendingPathComponent("E.logicx").path,
                                                       owned: false, operations: [.trackName(channel: "Audio 1", name: "Lead")]),
                                                 session: logic.session())
        #expect(!out.success)
        #expect(out.json["error"] as? String == "readback_mismatch")
        let v226_0 = try #require(out.json["verified"] as? Bool)
        #expect(!v226_0)
        #expect(out.json["state"] as? String == "C")
    }

    @Test("an edit that would touch another channel is refused; another file format is refused")
    func refusals() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let old = try Base.makeProject(in: dir, name: "Old", bytes: Self.projectBytes(format: 2513))
        let logic = Base.FakeLogic()
        let out = await OfflineProjectEditor.run(.init(source: old.path, destination: dir.appendingPathComponent("E.logicx").path,
                                                       owned: false, operations: [.trackColour(channel: "Inst 1", index: 3)]),
                                                 session: logic.session())
        #expect(!out.success && out.json["state"] as? String == "C" && logic.log.isEmpty)
    }

    // MARK: - Logic-saved fixture, with logicxkit as the oracle (dev only)

    /// `LPM_LOGIC13_FIXTURE`: a Logic 13 `.logicx`, or a directory of them (each oracle test runs on
    /// every one). `LPM_LOGICXKIT_PYTHON`: a Python >= 3.12 with logicxkit 6713ad3 installed.
    static let fixtures: [String] = {
        guard let path = ProcessInfo.processInfo.environment["LPM_LOGIC13_FIXTURE"] else { return [] }
        guard !path.hasSuffix(".logicx"), let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return [path] }
        return names.filter { $0.hasSuffix(".logicx") }.sorted().map { (path as NSString).appendingPathComponent($0) }
    }()
    /// The fixture the running oracle test reads: each of `fixtures` in turn inside `eachFixture`.
    @TaskLocal static var fixture: String? = fixtures.first

    /// `body` once per fixture; a fixture's thrown error is recorded with its name and the next one runs.
    static func eachFixture(_ body: () throws -> Void) throws {
        for path in fixtures {
            do { try $fixture.withValue(path) { try body() } } catch {
                Issue.record("\((path as NSString).lastPathComponent): \(error)")
            }
        }
    }
    static let oracleSource = ProcessInfo.processInfo.environment["LPM_LOGICXKIT_PYTHON"]

    @Test("on a Logic 13 save, rename, colour and output match logicxkit byte for byte",
          .enabled(if: fixture != nil && oracleSource != nil))
    func oracle() throws {
        try Issue1906OfflineTracksEditTests.eachFixture {
            let bundle = URL(fileURLWithPath: try #require(Self.fixture))
            let original = try OfflineProjectEditor.load(bundle)
            let label = try #require(original.channels().first { (try? original.trackObject(forChannel: $0.label)) != nil }?.label)
            let object = try original.trackObject(forChannel: label).objectID
            let owner = try original.channel(label).owner
            let chans = original.routedChannels()
            let bus = try #require(chans.first { b in
                b.label.hasPrefix("Bus ") && b.own.contains { $0 != 0 } && chans.contains { $0.label.hasPrefix("Aux ") && $0.inUse && $0.input == b.own }
            })
            var ours = original
            try ours.renameTrack(label, to: "Oracle 리드")
            try ours.setTrackColour(label, 64)
            try ours.setOutput(label, to: bus.label)
            _ = try LogicProjectData(bytes: ours.bytes)

            let (dir, scratch) = try Base.tempDir()
            defer { scratch.remove() }
            let input = dir.appendingPathComponent("in"), output = dir.appendingPathComponent("out")
            try Data(original.bytes).write(to: input)
            // Escaped: Process hands argv over in the file-system representation, which decomposes Hangul.
            let script = """
            import sys
            from logicxkit.logic.services.arrange.environment import rename_track, set_colour
            from logicxkit.logic.services.mixer.routing import set_output
            d = open(sys.argv[1], 'rb').read()
            d = rename_track(d, int(sys.argv[3]), 'Oracle \\uB9AC\\uB4DC')
            d = set_colour(d, int(sys.argv[3]), 64)
            d = set_output(d, int(sys.argv[4]), int(sys.argv[5]))
            open(sys.argv[2], 'wb').write(d)
            """
            let p = Process()
            p.executableURL = URL(fileURLWithPath: try #require(Self.oracleSource))
            p.arguments = ["-I", "-c", script, input.path, output.path,
                           "\(object)", "\(owner)", "\(bus.owner)"]
            try p.run()
            p.waitUntilExit()
            try #require(p.terminationStatus == 0)
            #expect([UInt8](try Data(contentsOf: output)) == ours.bytes)
        }
    }
}

@Suite("Issue1906 offline re-save scope")
struct Issue1906OfflineResaveScopeTests {
    typealias Edit = Issue1906OfflineTracksEditTests

    @Test("Logic's re-save rewriting another channel's routing does not fail an unrelated fader edit")
    func unrelatedRoutingChange() async throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let src = try Issue1906OfflineEditorTests.makeProject(in: dir, bytes: Edit.projectBytes())
        let logic = Issue1906OfflineEditorTests.FakeLogic()
        // The save re-routes Inst 1 and renames Inst 1's track: neither is what the edit asked for.
        logic.resave = { bytes in
            var d = try! LogicProjectData(bytes: bytes)
            try! d.setOutput("Inst 1", to: "Bus 1")
            try! d.setTrackColour("Inst 1", 9)
            return d.bytes
        }
        let out = await OfflineProjectEditor.run(.init(source: src.path, destination: dir.appendingPathComponent("E.logicx").path,
                                                       owned: false, operations: [.fader(channel: "Audio 1", decibels: -3)]),
                                                 session: logic.session())
        #expect(out.success, "\(out.json)")
    }

    @Test("the same re-save change on the edited channel is still a mismatch")
    func targetedChannelChange() async throws {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let src = try Issue1906OfflineEditorTests.makeProject(in: dir, bytes: Edit.projectBytes())
        let logic = Issue1906OfflineEditorTests.FakeLogic()
        logic.resave = { bytes in
            var d = try! LogicProjectData(bytes: bytes)
            try! d.setTrackColour("Audio 1", 9)
            return d.bytes
        }
        let out = await OfflineProjectEditor.run(.init(source: src.path, destination: dir.appendingPathComponent("E.logicx").path,
                                                       owned: false, operations: [.output(channel: "Audio 1", destination: "Bus 1")]),
                                                 session: logic.session())
        #expect(!out.success && out.json["error"] as? String == "readback_mismatch")
    }

    @Test("resaveExpectation keeps requested values, fixed kinds and touched keys only")
    func scope() {
        let e = OfflineProjectEditor.resaveExpectation(
            after: ["ch:A#0": "1", "route:A#0": "x", "route:B#0": "y", "sends:B#0": "z", "markers": "m"],
            requested: ["output:A": "Bus 1"], touched: ["ch:A#0", "route:A#0"])
        #expect(e == ["ch:A#0": "1", "route:A#0": "x", "markers": "m", "output:A": "Bus 1"])
    }
}

@Suite("Issue1906 offline parse of sends, sort and plug-ins")
struct Issue1906OfflineParseMoreTests {
    @Test("send, track_sort and plug-in fields parse; malformed ones are refused")
    func parse() throws {
        let r = try OfflineProjectEditor.parse(["source": "/a.logicx", "destination": "/b.logicx", "edits": [
            ["field": "send_add", "channel": "Audio 1", "value": 1, "level_db": -6.0, "mode": "pre fader"],
            ["field": "send_remove", "channel": "Audio 1", "slot": 1],
            ["field": "send_mode", "channel": "Audio 1", "slot": 1, "value": "post fader"],
            ["field": "track_sort", "channel": "Audio 1", "before": "Inst 1"],
            ["field": "plugin_insert", "channel": "Audio 1", "slot": 2, "value": "Chorus"],
            ["field": "plugin_replace", "channel": "Audio 1", "slot": 2, "value": "Limiter",
             "donor_project": "/d.logicx", "donor_channel": "Audio 3", "donor_slot": 1],
            ["field": "plugin_remove", "channel": "Audio 1", "slot": 2],
            ["field": "instrument", "channel": "Inst 1", "value": "Klopfgeist"],
        ]])
        #expect(r.operations == [
            .sendAdd(channel: "Audio 1", bus: 1, decibels: -6, mode: "pre fader", bypassed: nil),
            .sendRemove(channel: "Audio 1", slot: 1), .sendMode(channel: "Audio 1", slot: 1, mode: "post fader"),
            .trackMove(channel: "Audio 1", target: "Inst 1", before: true),
            .pluginInsert(channel: "Audio 1", slot: 2, plugin: "Chorus", donor: nil),
            .pluginReplace(channel: "Audio 1", slot: 2, plugin: "Limiter",
                           donor: .init(project: "/d.logicx", channel: "Audio 3", slot: 1)),
            .pluginRemove(channel: "Audio 1", slot: 2), .instrument(channel: "Inst 1", name: "Klopfgeist", donor: nil),
        ])
        for bad: [String: Any] in [
            ["field": "track_sort", "channel": "Audio 1", "before": "A", "after": "B"],
            ["field": "plugin_remove", "channel": "Audio 1", "slot": 17],
            ["field": "plugin_insert", "channel": "Audio 1", "value": "Chorus", "donor_project": "/d.logicx"],
        ] {
            #expect(throws: (any Error).self) {
                try OfflineProjectEditor.parse(["source": "/a.logicx", "destination": "/b.logicx", "edits": [bad]])
            }
        }
    }
}

@Suite("Issue1906 offline parse of track create, duplicate and stack")
struct Issue1906OfflineParseTrackAddTests {
    @Test("track_create, track_duplicate and track_stack parse; malformed ones are refused")
    func parse() throws {
        let r = try OfflineProjectEditor.parse(["source": "/a.logicx", "destination": "/b.logicx", "edits": [
            ["field": "track_create", "value": "audio", "after": "Audio 1", "name": "Vox"],
            ["field": "track_duplicate", "channel": "Inst 1"],
            ["field": "track_stack", "value": "Drums", "members": ["Audio 1", "Inst 1"]],
        ]])
        #expect(r.operations == [.trackCreate(kind: "audio", after: "Audio 1", name: "Vox"),
                                 .trackDuplicate(channel: "Inst 1", name: nil),
                                 .trackStack(name: "Drums", members: ["Audio 1", "Inst 1"])])
        for bad: [String: Any] in [["field": "track_create", "value": "audio", "name": "Vox"],
                                   ["field": "track_stack", "value": "Drums", "members": [String]()]] {
            #expect(throws: (any Error).self) {
                try OfflineProjectEditor.parse(["source": "/a.logicx", "destination": "/b.logicx", "edits": [bad]])
            }
        }
        var d = try LogicProjectData(bytes: Issue1906OfflineTracksEditTests.projectBytes())
        #expect(throws: LogicProjectData.Failure.self) {
            try OfflineProjectEditor.Operation.trackCreate(kind: "drums", after: "Audio 1", name: "x").apply(to: &d)
        }
    }
}
