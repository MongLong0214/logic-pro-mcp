import Foundation
import Testing
@testable import LogicProMCP

/// #1906 phase 3: the arrange track list (reorder) and the refused track add, duplicate and stack,
/// on a synthetic stream laid out as Logic 13 saves are: a `gnoS` registry, the song container
/// (`qeSM`, the arrange `karT` run between markers, `qSvE` with a region placement), the
/// mixer-order run, class-7 channels and class-12 Environment objects bound by UUID.
@Suite("Issue1906 offline track list edits")
struct Issue1906OfflineTrackCreateTests {
    typealias Edit = Issue1906OfflineTracksEditTests
    typealias Failure = LogicProjectData.Failure

    static func row(object: Int, depth: Int, type: UInt8, uuid: Int) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 58)
        p[0] = 1
        LogicProjectData.put32(&p, 8, object)
        p[14] = UInt8(depth)
        p.replaceSubrange(24..<40, with: Edit.uuid(uuid))
        p[40] = depth == 0 ? 0x80 : 0
        p[51] = type
        return p
    }

    static func trackObject(_ name: String, id: Int, bound: Int, kind: UInt8) -> [UInt8] {
        var p = Edit.object(name, id: id, colour: 16, bound: bound)
        p[154] = kind
        return p
    }

    /// Arrange list: Audio 1, the folder stack "Drums" (Sub 1) holding Inst 1 and Audio 2, then
    /// Output. A region sits on Audio 2 (row 4). Audio 1 is selected.
    static func projectBytes(instInUse: Bool = true) -> [UInt8] {
        let r = Edit.record
        var gnos = [UInt8](repeating: 0, count: 920)
        LogicProjectData.put32(&gnos, 94, 40)
        gnos[210] = 1; LogicProjectData.put32(&gnos, 214, 1)
        gnos[910] = 1; LogicProjectData.put32(&gnos, 914, 1)
        var body = r("gnoS", 0, 0xFFFF, 3, gnos)
        body += r("nCuA", 0, 0xFFFF, 1, Edit.countRecord(inputs: 8))
        body += r("OCuA", 1, 0xFFFF, 7, Edit.channel("Audio 1", own: 1, dest: 551, input: 700))
        body += r("OCuA", 2, 0xFFFF, 7, Edit.channel("Audio 2", own: 2, dest: 551, input: 700))
        var inst = Edit.channel("Inst 1", own: 295, dest: 551)
        if !instInUse { inst[24] = 0; inst[25] = 0 }
        body += r("OCuA", 295, 0xFFFF, 7, inst)
        body += r("OCuA", 840, 0xFFFF, 7, Edit.channel("Sub 1", own: 840, dest: 551))
        body += r("OCuA", 700, 0xFFFF, 7, Edit.channel("Input 1", own: 700))
        body += r("OCuA", 551, 0xFFFF, 7, Edit.channel("Output 1-2", own: 551))
        var audio1 = trackObject("Audio 1", id: 40, bound: 1, kind: 9)
        audio1[80] = 1
        body += r("ivnE", 0, 0xFFFF, 12, audio1)
        body += r("ivnE", 0, 0xFFFF, 12, trackObject("Inst 1", id: 44, bound: 295, kind: 9))
        body += r("ivnE", 0, 0xFFFF, 12, trackObject("Audio 2", id: 48, bound: 2, kind: 9))
        body += r("ivnE", 0, 0xFFFF, 12, trackObject("Drums", id: 52, bound: 840, kind: 0))
        body += r("ivnE", 0, 0xFFFF, 12, trackObject("Output", id: 80, bound: 551, kind: 0))
        // The song container around the arrange list.
        body += r("qeSM", 0, 0xFFFF, 1, [UInt8](repeating: 0, count: 300))
        body += r("karT", 0, 0xFFFF, 1, [])
        let arrange: [(Int, Int, UInt8)] = [(40, 0, 0x07), (52, 0, 0x07), (44, 1, 0x85), (48, 1, 0x07), (80, 0, 0x07)]
        for (k, a) in arrange.enumerated() {
            var p = row(object: a.0, depth: a.1, type: a.2, uuid: 100 + k)
            if k == 0 { p[40] |= 0x20; p[43] = 0x40 }
            body += r("karT", 0, k, 1, p)
        }
        body += r("karT", 0, 0xFFFF, 1, [])
        var events = [UInt8](repeating: 0, count: 80 + 16)
        events[16] = 48; events[20] = 4
        body += r("qSvE", 0, 0xFFFF, 1, events)
        // The mixer-order list: every arranged object and one more.
        body += r("karT", 0, 0xFFFF, 1, [])
        for (k, id) in [40, 44, 48, 52, 80, 84].enumerated() {
            body += r("karT", 0, k, 1, row(object: id, depth: 0, type: 0x07, uuid: 200 + k))
        }
        body += r("karT", 0, 0xFFFF, 1, [])
        var head = [UInt8](repeating: 0, count: 24)
        head.replaceSubrange(0..<4, with: LogicProjectData.signature)
        head[4] = UInt8(2514 & 0xFF); head[5] = UInt8(2514 >> 8)
        LogicProjectData.put32(&head, 0x10, body.count)
        return head + body
    }

    static func order(_ d: LogicProjectData) throws -> [Int] { d.arrangeRows(try d.arrangeRun()).map(\.objectID) }

    /// The `outOfRange` reason an edit throws, or nil.
    static func reason(_ body: () throws -> Void) -> String? {
        do { try body() } catch Failure.outOfRange(let why) { return why } catch { return nil }
        return nil
    }

    @Test("reading: the arrange run, its rows and the folder stack")
    func read() throws {
        let d = try LogicProjectData(bytes: Self.projectBytes())
        let rows = d.arrangeRows(try d.arrangeRun())
        #expect(rows.map(\.objectID) == [40, 52, 44, 48, 80])
        #expect(rows.map(\.label) == ["Audio 1", "Sub 1", "Inst 1", "Audio 2", "Output 1-2"])
        let stacks = LogicProjectData.trackStacks(rows)
        #expect(stacks.count == 1 && stacks.first?.objectID == 52 && stacks.first?.members == [2, 3] && stacks.first?.summing == false)
    }

    @Test("reorder: parse, move, reparse; rows spliced and renumbered, the region's row, the selection")
    func moveAfterStack() throws {
        let original = try LogicProjectData(bytes: Self.projectBytes())
        var d = original
        try d.moveTrack("Audio 1", after: "Sub 1")
        let again = try LogicProjectData(bytes: d.bytes)
        #expect(again.bytes.count == original.bytes.count && again.records.count == original.records.count)
        let run = try again.arrangeRun()
        #expect(try Self.order(again) == [52, 44, 48, 40, 80])
        #expect(run.map { again.records[$0].key } == [0, 1, 2, 3, 4])
        #expect(again.arrangeRows(run).map(\.depth) == [0, 1, 1, 0, 0])
        // The region on Audio 2 now sits on row 3.
        let song = try #require(again.records.first { $0.tag == "qSvE" })
        #expect(LogicProjectData.u16(again.bytes, song.payload + 20) == 3)
        // Audio 1 stays the selection, now at row 4; an audio row takes no +0 flag.
        let moved = again.records[run[3]]
        #expect(again.bytes[moved.payload + 40] & 0x20 != 0 && again.bytes[moved.payload + 43] & 0x40 != 0)
        #expect(LogicProjectData.u32(again.bytes, moved.payload) & 0x10000 == 0)
        let gnos = try #require(again.records.first { $0.tag == "gnoS" })
        #expect(LogicProjectData.u32(again.bytes, gnos.payload + 94) == 40)
        #expect(LogicProjectData.u16(again.bytes, gnos.payload + 210) == 4 && LogicProjectData.u32(again.bytes, gnos.payload + 914) == 4)
        // Nothing else changed: channels, objects and the mixer-order run.
        #expect(again.channels() == original.channels())
        #expect(again.trackObjects().map(\.name) == original.trackObjects().map(\.name))
        let flat = { (x: LogicProjectData) in x.trackRuns().last.map { $0.map { Array(x.bytes[x.records[$0].start..<x.records[$0].end]) } } }
        #expect(flat(again) == flat(original))
    }

    @Test("reorder inside a stack selects the moved instrument row with its +0 flag; a dragged header keeps the selection")
    func moveInsideStackAndHeader() throws {
        var d = try LogicProjectData(bytes: Self.projectBytes())
        try d.moveTrack("Inst 1", after: "Audio 2")
        #expect(try Self.order(d) == [40, 52, 48, 44, 80])
        let run = try d.arrangeRun()
        let inst = d.records[run[3]], audio1 = d.records[run[0]]
        #expect(LogicProjectData.u32(d.bytes, inst.payload) & 0x10000 != 0 && d.bytes[inst.payload + 40] & 0x20 != 0)
        #expect(d.bytes[audio1.payload + 40] & 0x20 == 0 && d.bytes[audio1.payload + 43] & 0x40 == 0)
        let instObject = try d.trackObject(forChannel: "Inst 1"), a1 = try d.trackObject(forChannel: "Audio 1")
        #expect(d.bytes[instObject.record.payload + 80] == 1 && d.bytes[a1.record.payload + 80] == 0)

        var h = try LogicProjectData(bytes: Self.projectBytes())
        try h.moveTrack("Sub 1", before: "Audio 1")
        #expect(try Self.order(h) == [52, 44, 48, 40, 80])
        let gnos = try #require(h.records.first { $0.tag == "gnoS" })
        #expect(LogicProjectData.u32(h.bytes, gnos.payload + 94) == 40 && LogicProjectData.u16(h.bytes, gnos.payload + 210) == 1)
    }

    @Test("reorder refusals: unknown track, across parents, the closing row, itself; nothing written")
    func moveRefusals() throws {
        let original = try LogicProjectData(bytes: Self.projectBytes())
        var d = original
        #expect(throws: Failure.unknownChannel("Audio 9")) { try d.moveTrack("Audio 9", before: "Audio 1") }
        #expect(Self.reason { try d.moveTrack("Audio 1", before: "Inst 1") }?.contains("different parents") == true)
        #expect(Self.reason { try d.moveTrack("Output 1-2", before: "Audio 1") } != nil)
        #expect(Self.reason { try d.moveTrack("Audio 1", after: "Output 1-2") } != nil)
        #expect(Self.reason { try d.moveTrack("Audio 1", before: "Audio 1") } != nil)
        #expect(d == original)
    }

    @Test("create, duplicate and stack are refused after their inputs are checked; nothing written")
    func refusedWriters() throws {
        let original = try LogicProjectData(bytes: Self.projectBytes())
        var d = original
        #expect(throws: Failure.unknownChannel("Audio 9")) { try d.createTrack(.audio, after: "Audio 9", name: "New") }
        #expect(Self.reason { try d.createTrack(.audio, after: "Audio 1", name: "New") }?.contains("not supported offline") == true)
        #expect(Self.reason { try d.createTrack(.audio, after: "Output 1-2", name: "New") }?.contains("last row") == true)
        #expect(throws: Failure.self) { try d.createTrack(.audio, after: "Audio 1", name: "") }
        var noInst = try LogicProjectData(bytes: Self.projectBytes(instInUse: false))
        #expect(noInst.trackPattern(.softwareInstrument) == nil && noInst.trackPattern(.audio)?.objectID == 48)
        #expect(Self.reason { try noInst.createTrack(.softwareInstrument, after: "Audio 1", name: "Keys") }?.contains("never synthesized") == true)

        #expect(throws: Failure.unknownChannel("Audio 9")) { try d.duplicateTrack("Audio 9") }
        #expect(Self.reason { try d.duplicateTrack("Audio 1") }?.contains("not supported offline") == true)

        #expect(throws: Failure.unknownChannel("Audio 9")) { try d.createTrackStack(name: "S", members: ["Audio 1", "Audio 9"]) }
        #expect(Self.reason { try d.createTrackStack(name: "S", members: []) } != nil)
        #expect(Self.reason { try d.createTrackStack(name: "S", members: ["Audio 1", "Inst 1"]) }?.contains("more than one") == true)
        #expect(Self.reason { try d.createTrackStack(name: "S", members: ["Output 1-2"]) }?.contains("last row") == true)
        #expect(Self.reason { try d.createTrackStack(name: "S", members: ["Audio 1"], summing: true) }?.contains("summing") == true)
        #expect(Self.reason { try d.createTrackStack(name: "S", members: ["Inst 1", "Audio 2"]) }?.contains("not supported offline") == true)
        #expect(d == original)
    }

    // MARK: - Logic-saved fixture, with logicxkit as the oracle (dev only)

    /// Same environment as `Issue1906OfflineTracksEditTests.oracle`. A reorder mints nothing, so the
    /// comparison is the whole file byte for byte: no offset is masked.
    @Test("on a Logic 13 save, a reorder matches logicxkit's move_track byte for byte",
          .enabled(if: Edit.fixture != nil && Edit.oracleSource != nil))
    func oracle() throws {
        let bundle = URL(fileURLWithPath: try #require(Edit.fixture))
        let original = try OfflineProjectEditor.load(bundle)
        let rows = original.arrangeRows(try original.arrangeRun())
        let stacks = Set(LogicProjectData.trackStacks(rows).map(\.objectID))
        // The first two top-level track rows that are no stack header, with a channel label each.
        let plain = rows.dropLast().filter { $0.depth == 0 && $0.label != nil && !stacks.contains($0.objectID) }
        try #require(plain.count >= 2)
        let first = plain[0], second = plain[1]
        var ours = original
        try ours.moveTrack(try #require(second.label), before: try #require(first.label))

        let dir = try Issue1906OfflineEditorTests.tempDir()
        let input = dir.appendingPathComponent("in"), output = dir.appendingPathComponent("out")
        try Data(original.bytes).write(to: input)
        let script = """
        import sys
        from logicxkit.logic.services.arrange.reorder import move_track
        d = open(sys.argv[1], 'rb').read()
        d = move_track(d, int(sys.argv[3]), before=int(sys.argv[4]))
        open(sys.argv[2], 'wb').write(d)
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: try #require(Edit.oracleSource))
        p.arguments = ["-I", "-c", script, input.path, output.path, "\(second.objectID)", "\(first.objectID)"]
        try p.run()
        p.waitUntilExit()
        try #require(p.terminationStatus == 0)
        #expect([UInt8](try Data(contentsOf: output)) == ours.bytes)
    }
}
