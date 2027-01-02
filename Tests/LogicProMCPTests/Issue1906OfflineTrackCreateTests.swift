import Foundation
import Testing
@testable import LogicProMCP

/// #1906 phase 3: the arrange track list (reorder), track add, duplicate and folder stack,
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
        #expect(stacks.count == 1)
        #expect(stacks.first?.objectID == 52)
        #expect(stacks.first?.members == [2, 3])
        let v97_3 = try #require(stacks.first?.summing)
        #expect(!v97_3)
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
        let v152_0 = try #require(Self.reason { try d.moveTrack("Audio 1", before: "Inst 1") }?.contains("different parents"))
        #expect(v152_0)
        #expect(Self.reason { try d.moveTrack("Output 1-2", before: "Audio 1") } != nil)
        #expect(Self.reason { try d.moveTrack("Audio 1", after: "Output 1-2") } != nil)
        #expect(Self.reason { try d.moveTrack("Audio 1", before: "Audio 1") } != nil)
        #expect(d == original)
    }

    @Test("on a stream without sequences or registry runs, create, duplicate and stack check their inputs and refuse; nothing written")
    func refusedWriters() throws {
        let original = try LogicProjectData(bytes: Self.projectBytes())
        var d = original
        #expect(throws: Failure.unknownChannel("Audio 9")) { try d.createTrack(.audio, after: "Audio 9", name: "New") }
        #expect(Self.reason { try d.createTrack(.audio, after: "Audio 1", name: "New") } != nil)
        let v165_0 = try #require(Self.reason { try d.createTrack(.audio, after: "Output 1-2", name: "New") }?.contains("last row"))
        #expect(v165_0)
        #expect(throws: Failure.self) { try d.createTrack(.audio, after: "Audio 1", name: "") }
        var noInst = try LogicProjectData(bytes: Self.projectBytes(instInUse: false))
        #expect(noInst.trackPattern(.softwareInstrument) == nil && noInst.trackPattern(.audio)?.objectID == 48)
        let v169_0 = try #require(Self.reason { try noInst.createTrack(.softwareInstrument, after: "Audio 1", name: "Keys") }?.contains("never synthesized"))
        #expect(v169_0)

        #expect(throws: Failure.unknownChannel("Audio 9")) { try d.duplicateTrack("Audio 9") }
        #expect(Self.reason { try d.duplicateTrack("Audio 1") } != nil)

        #expect(throws: Failure.unknownChannel("Audio 9")) { try d.createTrackStack(name: "S", members: ["Audio 1", "Audio 9"]) }
        #expect(Self.reason { try d.createTrackStack(name: "S", members: []) } != nil)
        let v176_0 = try #require(Self.reason { try d.createTrackStack(name: "S", members: ["Audio 1", "Inst 1"]) }?.contains("more than one"))
        #expect(v176_0)
        let v177_0 = try #require(Self.reason { try d.createTrackStack(name: "S", members: ["Output 1-2"]) }?.contains("last row"))
        #expect(v177_0)
        #expect(Self.reason { try d.createTrackStack(name: "S", members: ["Audio 1"], summing: true) } != nil)
        #expect(Self.reason { try d.createTrackStack(name: "S", members: ["Inst 1", "Audio 2"]) } != nil)
        #expect(d == original)
    }

    private static let recipe = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".hermes/cache/logic-cto/impl-logic13/R11/fixture/QualFixtureR11.logicx/Alternatives/000/ProjectData")

    @Test("q1688chain: delete two ordered audio tracks beyond the available inputs",
          .enabled(if: FileManager.default.fileExists(atPath: Issue1906OfflineTrackCreateTests.recipe.path)))
    func deleteOrderedAudio() throws {
        var d = try LogicProjectData(bytes: Array(Data(contentsOf: Self.recipe)))
        // The probe deletes the fixture's only region in Logic. Drop just its placement here.
        let song = try #require(d.songContainer()).events
        try #require(d.regions().count == 1 && d.events(of: song).count == 1)
        d = try d.replacingPayload(of: song, with: Array(d.bytes[(song.end - 16)..<song.end]))
        try d.deleteTrack("Inst 1")
        try d.deleteTrack("Inst 2")
        let groups = ["Pad", "Kick", "Lead Vox", "Bass", "Gitarre", "피아노", "Violin", "Riser", "Snare", "Take"]
        for (i, group) in groups.enumerated() {
            for n in stride(from: i + 1, through: 28, by: groups.count) {
                let suffix = n <= 12 ? String(format: "_%02d.wav", n) : " \(n)"
                try d.createTrack(.audio, after: "Audio 1", name: group + suffix)
            }
        }
        let labels = (1...30).map { "Audio \($0)" }
        for (i, label) in labels.enumerated() {
            let vocal = i.isMultiple(of: 2)
            try d.renameTrack(label, to: (vocal ? "Lead_Vox" : "Snare") + String(format: "_%02d.wav", i + 1))
            try d.setTrackColour(label, i < 3 ? 81 : (vocal ? 73 : 77))
        }
        let plan = try OfflineOrganize.plan(d, options: .init(order: labels, steps: [.order]))
        for op in plan.operations { try op.apply(to: &d) }
        d = try LogicProjectData(bytes: d.bytes)
        let rows = d.arrangeRows(try d.arrangeRun())
        // The last row is the output's.
        try #require(rows.dropLast().compactMap(\.label) == labels)
        let target = try d.routedChannel("Audio 26")
        let counts = try #require(d.records.first(where: d.isChannelCountRecord))
        var missing = d
        LogicProjectData.put16(&missing.bytes, counts.payload + LogicProjectData.Route.deviceInputsAt, 26)
        let unchanged = missing.bytes
        let refusal = Self.reason { try missing.deleteTrack("Audio 26") }
        #expect(refusal == "track_delete Audio 26: 0 Input 26 strips")
        #expect(missing.bytes == unchanged)

        let neighbor = try d.routedChannel("Audio 25")
        let other = try #require(d.records.first { d.isMixerRecord($0) && $0.owner == neighbor.owner })
        var linked = d
        linked.bytes.replaceSubrange((other.end - 32)..<(other.end - 16), with: target.own)
        let original = linked.bytes
        let reason = Self.reason { try linked.deleteTrack("Audio 26") }
        #expect(reason == "track_delete Audio 26: referenced by Audio 25")
        #expect(linked.bytes == original)

        for label in ["Audio 26", "Audio 25"] {
            try d.deleteTrack(label)
            d = try LogicProjectData(bytes: d.bytes)
            let released = try #require(d.routedChannels().first { $0.label == label })
            #expect(!released.inUse && released.own.allSatisfy { $0 == 0 })
            #expect(d.routing(of: released).input == "none")
            let strip = try #require(d.records.first { d.isMixerRecord($0) && $0.owner == released.owner })
            #expect(LogicProjectData.u16(d.bytes, strip.payload + 94) == 0xffff)
        }
        #expect(try d.arrangeRows(d.arrangeRun()).map(\.objectID) == rows.filter {
            $0.label != "Audio 26" && $0.label != "Audio 25"
        }.map(\.objectID))
        try d.createTrackStack(name: "Old Folder", members: ["Audio 27", "Audio 28"])
        try d.createTrackStack(name: "Return", members: ["Audio 29", "Audio 30"], summing: true)
        try d.renameTrack("Audio 7", to: "Take 907")
    }

    @Test func externalMIDIDeviceAndChannelSurviveReparse() throws {
        var examples = [Self.addProjectBytes(midi: true)]
        let home = FileManager.default.homeDirectoryForCurrentUser
        let donor = home.appendingPathComponent(".hermes/cache/logic-cto/astra/donors-1906/unedited.logicx/Alternatives/000/ProjectData")
        for file in [donor, Self.recipe] {
            if FileManager.default.fileExists(atPath: file.path) { examples.append(Array(try Data(contentsOf: file))) }
        }
        for bytes in examples {
            var data = try LogicProjectData(bytes: bytes)
            let op = OfflineProjectEditor.Operation.trackCreate(kind: "external_midi", after: "Audio 1", name: "Keys!")
            try op.apply(to: &data)
            let saved = try LogicProjectData(bytes: data.bytes)
            let run = try saved.arrangeRun()
            #expect(saved.rowObject(saved.records[run[1]]) == 104)
            let flat = try saved.flatRun(run)
            #expect(flat.prefix(16).map { saved.rowObject(saved.records[$0]) } == Array(stride(from: 104, through: 164, by: 4)))
            let request = try OfflineProjectEditor.requested([op], from: LogicProjectData(bytes: bytes))
            let expected = OfflineProjectEditor.resaveExpectation(after: OfflineProjectEditor.state(saved),
                                                                  requested: request.values, touched: request.touched)
            #expect(expected["external_midi:104"] == "Logic Pro Virtual Out|1|Keys!")
            let extra = try #require(saved.sequenceTriples().first { $0.slot == 36 })
            let q = saved.records[extra.start]
            let shift = try saved.sequenceShift(q)
            #expect(LogicProjectData.s16(saved.bytes, q.payload + 242 + shift) == -5)
            #expect(throws: Failure.self) { try op.apply(to: &data) }
            #expect(data == saved)
            let device = try #require(saved.records.first { $0.tag == "ivnE" && LogicProjectData.u32(saved.bytes, $0.payload) == 496 })
            var damaged = saved.bytes
            damaged[device.payload + 160] = 0
            let changed = try LogicProjectData(bytes: damaged)
            #expect(OfflineProjectEditor.state(changed)["external_midi:104"] == nil)
        }
    }

    @Test func drummerRequiresOpenLogic() throws {
        var data = try LogicProjectData(bytes: Self.addProjectBytes())
        let op = OfflineProjectEditor.Operation.trackCreate(kind: "drummer", after: "Audio 1", name: "Kit")
        let reason = try #require(Self.reason { try op.apply(to: &data) })
        #expect(reason.contains("tracks.create_drummer"))
    }

    // MARK: - Add and stack on a full synthetic stream

    static func rec(_ tag: String, owner: Int = 0, key: Int = 0xFFFF, ver: Int, slot: Int = 0, _ payload: [UInt8]) -> [UInt8] {
        var r = Edit.record(tag, owner: owner, key: key, ver: ver, payload)
        r[10] = UInt8(slot & 0xFF); r[11] = UInt8(slot >> 8)
        return r
    }

    /// The tracks' sequence slots and their places in the mixer-order list.
    static let slots: [(object: Int, slot: Int, place: Int)] = [(40, 20, 1), (44, 24, 2), (48, 28, 3), (52, 32, 4)]

    /// `projectBytes`' layout (Output on 553: uuid(551) would repeat Inst 1's uuid(295); channels in owner order, as Logic keeps them) plus what an add reads: a free used `Audio 3` strip, a free `Sub 2`,
    /// a sequence triple per track, the index table and the `gnoS` object and slot runs.
    static func addProjectBytes(freeAudio: Bool = true, freeSub: Bool = true, firstEndLength: Int = 16, midi: Bool = false) -> [UInt8] {
        var gnos = [UInt8](repeating: 0, count: 920)
        LogicProjectData.put32(&gnos, 94, 40)
        gnos[210] = 1; LogicProjectData.put32(&gnos, 214, 1)
        gnos[910] = 1; LogicProjectData.put32(&gnos, 914, 1)
        let ids = [40, 44, 48, 52, 80] + (midi ? Array(stride(from: 100, through: 232, by: 4)) : [])
        let lastSlot = midi ? 40 : 32
        func word(_ v: Int) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) } }
        for id in ids { gnos += word(0x14) + word(id) + (id == 100 ? [UInt8](repeating: 0, count: 16) : Edit.uuid(id)) }
        for s in stride(from: 0, through: lastSlot, by: 4) { gnos += word(0x17) + word(s) + Edit.uuid(500 + s) }
        for id in ids { gnos += word(0x14) + word(id) + Array(Edit.uuid(id)[0..<8]) }
        for s in stride(from: 0, through: lastSlot, by: 4) { gnos += word(0x17) + word(s) + Array(Edit.uuid(500 + s)[0..<8]) }
        var body = rec("gnoS", owner: 0, ver: 3, gnos)
        body += rec("nCuA", ver: 1, Edit.countRecord(inputs: 8))
        body += rec("OCuA", owner: 1, ver: 7, Edit.channel("Audio 1", own: 1, dest: 553, input: 700))
        body += rec("OCuA", owner: 2, ver: 7, Edit.channel("Audio 2", own: 2, dest: 553, input: 700))
        if freeAudio {
            var stub = Edit.channel("Audio 3", own: 3)
            stub[24] = 0; stub[25] = 0
            body += rec("OCuA", owner: 3, ver: 7, stub)
        }
        body += rec("OCuA", owner: 295, ver: 7, Edit.channel("Inst 1", own: 295, dest: 553))
        body += rec("OCuA", owner: 553, ver: 7, Edit.channel("Output 1-2", own: 553))
        body += rec("OCuA", owner: 700, ver: 7, Edit.channel("Input 1", own: 700))
        body += rec("OCuA", owner: 840, ver: 7, Edit.channel("Sub 1", own: 840, dest: 553))
        if freeSub {
            var sub = Edit.channel("Sub 2", own: 841)
            sub[24] = 0; sub[25] = 0; sub[85] = 70; sub[90] = 1
            body += rec("OCuA", owner: 841, ver: 7, sub)
        }
        var audio1 = trackObject("Audio 1", id: 40, bound: 1, kind: 9)
        audio1[80] = 1
        for (o, id) in [(audio1, 40), (trackObject("Inst 1", id: 44, bound: 295, kind: 9), 44),
                        (trackObject("Audio 2", id: 48, bound: 2, kind: 9), 48), (trackObject("Drums", id: 52, bound: 840, kind: 0), 52),
                        (trackObject("Output", id: 80, bound: 553, kind: 0), 80)] {
            var o = o
            LogicProjectData.put32(&o, 82, 1000 + id)
            o[86] = 0x42
            body += rec("ivnE", ver: 12, slot: id, o)
        }
        if midi {
            for i in 0..<32 {
                var object = ExternalMIDIDonor.inactive
                LogicProjectData.put32(&object, 10, 104 + 4 * i)
                LogicProjectData.put32(&object, 52, 104 + 4 * i)
                object[214] = UInt8(i % 16)
                body += object
            }
            body += rec("ivnE", ver: 12, slot: 232, trackObject("Aux", id: 232, bound: 999, kind: 0))
        }
        var song = [UInt8](repeating: 0, count: 300)
        LogicProjectData.put32(&song, 300 + 36 - 269 - 36, 5 * 60)
        body += rec("qeSM", ver: 1, slot: midi ? 4 : 0, song)
        body += rec("karT", ver: 1, [])
        let arrange: [(Int, Int, UInt8)] = [(40, 0, 0x07), (52, 0, 0x07), (44, 1, 0x85), (48, 1, 0x07), (80, 0, 0x07)]
        for (k, a) in arrange.enumerated() {
            var p = row(object: a.0, depth: a.1, type: a.2, uuid: 100 + k)
            if k == 0 { p[40] |= 0x20; p[43] = 0x40 }
            body += rec("karT", key: k, ver: 1, p)
        }
        body += rec("karT", ver: 1, [])
        var events = [UInt8](repeating: 0, count: 80 + 16)
        if midi { events[0] = 0x20; events[32] = 36 }
        events[16] = 48; events[20] = 4
        body += rec("qSvE", ver: 1, events)
        for (k, t) in slots.enumerated() {
            var q = [UInt8](repeating: 0, count: 345)
            LogicProjectData.put32(&q, 8, k + 1)
            q[39] = 9
            LogicProjectData.put16(&q, 234, t.object)
            LogicProjectData.put16(&q, 242, -t.place)
            body += rec("qeSM", ver: 1, slot: t.slot, q)
            body += rec("karT", ver: 1, slot: t.slot, [])
            body += rec("qSvE", owner: k + 1, ver: 1, slot: t.slot, [UInt8](repeating: 0x0F, count: k == 0 ? firstEndLength : 16))
        }
        var table: [UInt8] = []
        for t in slots {
            var e = [UInt8](repeating: 0, count: 80)
            LogicProjectData.put32(&e, 16, t.object)
            e[20] = UInt8(t.place)
            LogicProjectData.put16(&e, 32, t.slot)
            table += e
        }
        if !midi { body += rec("qSvE", ver: 1, table + [UInt8](repeating: 0, count: 16)) }
        body += rec("karT", ver: 1, [])
        if midi {
            var root = [UInt8](repeating: 0, count: 325)
            LogicProjectData.put32(&root, 56, 360)
            body += rec("qeSM", ver: 5, slot: 8, root)
        }
        for (k, id) in [40, 44, 48, 52, 80, 84].enumerated() {
            body += rec("karT", key: k, ver: 1, row(object: id, depth: 0, type: 0x07, uuid: 200 + k))
        }
        body += rec("karT", ver: 1, [])
        if midi {
            body += rec("qSvE", ver: 1, slot: 8, table + [UInt8](repeating: 0, count: 16))
            var extra = [UInt8](repeating: 0, count: 345)
            LogicProjectData.put32(&extra, 8, 8)
            LogicProjectData.put16(&extra, 234, 48)
            LogicProjectData.put16(&extra, 242, -4)
            body += rec("qeSM", ver: 5, slot: 36, extra)
            body += rec("karT", ver: 6, slot: 36, [])
            body += rec("qSvE", owner: 8, ver: 1, slot: 36, [UInt8](repeating: 0, count: 16))
            var at = 0
            while at < body.count {
                let tag = String(decoding: body[at..<(at + 4)], as: UTF8.self)
                if ["qeSM", "karT", "qSvE"].contains(tag) { body[at + 6] = 23 }
                at += 36 + LogicProjectData.u32(body, at + 28)
            }
        }
        var head = [UInt8](repeating: 0, count: 24)
        head.replaceSubrange(0..<4, with: LogicProjectData.signature)
        head[4] = UInt8(2514 & 0xFF); head[5] = UInt8(2514 >> 8)
        LogicProjectData.put32(&head, 0x10, body.count)
        return head + body
    }

    @Test("An insertion before occupied places 254 and 255 cannot alias their indices")
    func overflowingSuffix() throws {
        var d = try LogicProjectData(bytes: Self.addProjectBytes())
        let table = d.records[try d.indexTable()]
        for i in 2...3 {
            d.bytes[table.payload + 80 * i + 20] = UInt8(252 + i)
            let triple = try #require(d.sequenceTriples().first(where: { $0.slot == Self.slots[i].slot }))
            LogicProjectData.put16(&d.bytes, d.records[triple.start].payload + 242, -(252 + i))
        }
        #expect(throws: LogicProjectData.Failure.self) { _ = try d.planSequence(like: 40, objectID: 100) }
    }

    @Test("A refused mixer sync identifies the conflicting object and slot")
    func conflictingMixerSlotDiagnostic() throws {
        var d = try LogicProjectData(bytes: Self.addProjectBytes())
        let table = d.records[try d.indexTable()]
        d.bytes[table.payload + 80 + 32] = 20
        let why = Self.reason { try d.syncIndexPlaces() }
        #expect(why == "object 44 shares sequence slot 20 with object 40")
    }

    @Test("A sequence slot belongs to the index table's record group")
    func sequenceSlotGroup() throws {
        var d = try LogicProjectData(bytes: Self.addProjectBytes())
        let table = d.records[try d.indexTable()]
        d.bytes[table.start + 6] = 0x17
        for triple in d.sequenceTriples() {
            for i in triple.start...triple.end { d.bytes[d.records[i].start + 6] = 0x17 }
        }
        let first = try #require(d.sequenceTriples().first { $0.slot == 20 })
        let header = d.records[first.start]
        var foreign = Array(d.bytes[header.start..<d.records[first.end].end])
        foreign[6] = 0x0e
        foreign[d.records[first.end].start - header.start + 6] = 0x0e
        var bytes = d.bytes
        bytes.insert(contentsOf: foreign, at: header.start)
        LogicProjectData.put32(&bytes, 16, bytes.count - 24)
        var loaded = try LogicProjectData(bytes: bytes)
        try loaded.syncIndexPlaces()
        #expect(loaded.bytes == bytes)
        bytes[header.start + 6] = 0x17
        bytes[d.records[first.end].start + 6] = 0x17
        var duplicate = try LogicProjectData(bytes: bytes)
        #expect(throws: Failure.self) { try duplicate.syncIndexPlaces() }
    }

    @Test("A table entry cannot share a sequence with another object")
    func ambiguousSequence() throws {
        var d = try LogicProjectData(bytes: Self.addProjectBytes())
        let table = d.records[try d.indexTable()]
        d.bytes[table.payload + 80 + 32] = 20
        #expect(throws: LogicProjectData.Failure.self) { try d.syncIndexPlaces() }
    }

    @Test("Delete refuses empty or unsupported MIDI placements and unresolved song entries")
    func rawPlacements() throws {
        var d = try LogicProjectData(bytes: Self.addProjectBytes())
        let run = try d.arrangeRun()
        for i in run { d.bytes[d.records[i].payload + 14] = 0 }
        let triples = d.sequenceTriples()
        let song = d.records[try #require(triples.first).end]
        let region = d.records[try #require(triples.first(where: { $0.slot == 20 })).end]
        let inst = d.records[try #require(triples.first(where: { $0.slot == 24 })).start]
        // Measured 309-byte English automation header for the top-level instrument.
        d.bytes[inst.payload + 16] = 11
        d.bytes.replaceSubrange((inst.payload + 18)..<(inst.payload + 29), with: "*Automation".utf8)
        LogicProjectData.put32(&d.bytes, inst.start + 28, 309)
        d.bytes.removeSubrange((inst.payload + 309)..<inst.end)
        LogicProjectData.put32(&d.bytes, 16, d.bytes.count - 24)
        d = try LogicProjectData(bytes: d.bytes)
        d.bytes[song.payload] = 0x20
        for line in 1...4 { d.bytes[song.payload + 16 * line + 7] = 0x88 }
        d.bytes[song.payload + 32] = 20
        d.bytes[song.payload + 80] = 0xf1
        d.bytes.replaceSubrange(region.payload..<region.end, with: [0xf1] + [UInt8](repeating: 0, count: 15))
        var control = d
        try control.deleteTrack("Inst 1") // the placement belongs to Audio 2
        var conflict = d
        conflict.bytes[song.payload + 20] = 3 // Audio 2's object, Inst 1's row
        let unchanged = conflict.bytes
        #expect(throws: Failure.self) { try conflict.deleteTrack("Inst 1") }
        #expect(conflict.bytes == unchanged)
        d.bytes[song.payload + 16] = 44
        d.bytes[song.payload + 20] = 3
        for event: UInt8 in [0xf1, 0x60] {
            d.bytes[region.payload] = event
            #expect(d.regions().isEmpty)
            let before = d.bytes
            #expect(throws: Failure.self) { try d.deleteTrack("Inst 1") }
            #expect(d.bytes == before)
        }
        d.bytes[song.payload + 16] = 48
        d.bytes[song.payload + 32] = 99
        #expect(throws: Failure.self) { try d.deleteTrack("Inst 1") }
        d.bytes[song.payload] = 0x28
        #expect(throws: Failure.self) { try d.deleteTrack("Inst 1") }
    }

    @Test("malformed: a place of 255 refuses instead of trapping")
    func planSequenceAtPlace255() throws {
        var d = try LogicProjectData(bytes: Self.addProjectBytes())
        let t = d.records[try d.indexTable()]
        d.bytes[t.payload + 20] = 255
        let why = Self.reason { _ = try d.planSequence(like: 40, objectID: 100) }
        let reason = try #require(why)
        #expect(reason.contains("255"))
    }

    @Test("malformed: a sequence end shorter than one event refuses instead of trapping")
    func planSequenceShortEnd() throws {
        let d = try LogicProjectData(bytes: Self.addProjectBytes(firstEndLength: 8))
        let why = Self.reason { _ = try d.planSequence(like: 40, objectID: 100) }
        let reason = try #require(why)
        #expect(reason.contains("shorter than one event"))
    }

    @Test("malformed: a registry entry at the payload's end refuses instead of trapping")
    func stampEntryPastEnd() throws {
        var g = (0..<4).map { UInt8((0x14 >> (8 * $0)) & 0xFF) } + [40, 0, 0, 0]
        let why = Self.reason { try LogicProjectData.stampEntry(&g, 0x14, 40, [UInt8](repeating: 1, count: 16), 24) }
        let reason = try #require(why)
        #expect(reason.contains("past the registry"))
    }

    static func indexEntries(_ d: LogicProjectData) throws -> [Int: (index: Int, slot: Int)] {
        let t = d.records[try d.indexTable()]
        var out: [Int: (index: Int, slot: Int)] = [:]
        for e in LogicProjectData.tableEntries(Array(d.bytes[t.payload..<t.end])) { out[e.id] = (e.index, e.slot) }
        return out
    }

    static func registryIDs(_ d: LogicProjectData, kind: Int, stride: Int) throws -> [Int] {
        let g = try #require(d.records.first { $0.tag == "gnoS" })
        let p = Array(d.bytes[g.payload..<g.end])
        return LogicProjectData.registryRun(p, kind, stride).map { LogicProjectData.u32(p, $0 + 4) }
    }

    @Test("R11 automation names shift the object, kind, index and fresh word", arguments: ["*오토메이션", "*Automation"])
    func localizedSequenceClone(_ name: String) throws {
        var d = try LogicProjectData(bytes: Self.addProjectBytes())
        let text = Array(name.utf8)
        let shift = text.count + (text.count & 1) - 12
        for t in d.sequenceTriples() where t.slot >= 20 {
            let p = d.records[t.start].payload
            let object = LogicProjectData.u16(d.bytes, p + 234)
            let index = LogicProjectData.s16(d.bytes, p + 242)
            LogicProjectData.put16(&d.bytes, p + 16, text.count)
            d.bytes.replaceSubrange((p + 18)..<(p + 18 + text.count), with: text)
            d.bytes[p + 39] = 0
            d.bytes[p + 39 + shift] = 9
            LogicProjectData.put16(&d.bytes, p + 234, 0)
            LogicProjectData.put16(&d.bytes, p + 242, 0)
            LogicProjectData.put16(&d.bytes, p + 234 + shift, object)
            LogicProjectData.put16(&d.bytes, p + 242 + shift, index)
        }
        try d.createTrack(.audio, after: "Audio 1", name: "Vox")
        let entries = try Self.indexEntries(d)
        #expect(entries[88]?.index == 4)
        #expect(entries[52]?.index == 5)
        for (object, entry) in entries {
            let triple = try #require(d.sequenceTriples().first(where: { $0.slot == entry.slot }))
            let p = d.records[triple.start].payload
            #expect(LogicProjectData.u16(d.bytes, p + 234 + shift) == object)
            #expect(LogicProjectData.s16(d.bytes, p + 242 + shift) == -entry.index)
            if object == 88 {
                #expect(LogicProjectData.u32(d.bytes, p + 300 + shift) == 382)
                #expect(try d.goneTripleKind(object) == 9)
            }
        }
    }

    @Test("A truncated automation name cannot authorize cloning at the old fixed offsets")
    func malformedSequenceName() throws {
        var d = try LogicProjectData(bytes: Self.addProjectBytes())
        for t in d.sequenceTriples() where t.slot >= 20 {
            let p = d.records[t.start].payload
            LogicProjectData.put16(&d.bytes, p + 16, 65535)
        }
        let why = Self.reason { try d.createTrack(.audio, after: "Audio 1", name: "Vox") }
        let mentionsIndexEntry = try #require(why?.contains("index-table entry"))
        #expect(mentionsIndexEntry)
    }

    @Test("create audio: parse, add, reparse; object, rows, stub bound, sequence, registry, selection")
    func createAudio() throws {
        var d = try LogicProjectData(bytes: Self.addProjectBytes())
        try d.createTrack(.audio, after: "Audio 1", name: "Vox")
        d = try LogicProjectData(bytes: d.bytes)
        #expect(try Self.order(d) == [40, 88, 52, 44, 48, 80])
        let vox = try d.trackObject(forChannel: "Audio 3")
        #expect(vox.objectID == 88 && vox.name == "Vox" && vox.colour == 16)
        let p = vox.record.payload
        #expect(d.bytes[p + 45] == 1 && d.bytes[p + 80] == 1 && LogicProjectData.u32(d.bytes, p + 38) == 0)
        #expect(LogicProjectData.u16(d.bytes, p + 148) == 0x1223 && LogicProjectData.u32(d.bytes, p + 82) == 1048 + 0x42)
        #expect(LogicProjectData.u16(d.bytes, vox.record.start + 10) == 88)
        // the bound channel index after the name ("Vox" padded to 4)
        #expect(LogicProjectData.u16(d.bytes, p + 158 + 2 + 4) == 4)
        let chan = try d.routedChannel("Audio 3")
        #expect(chan.inUse && chan.own == vox.uuid && chan.input == Edit.uuid(700) && chan.destination == Edit.uuid(553))
        let routing = d.routing(of: chan)
        #expect(routing.output == "Output 1-2" && routing.input == "Input 1")
        let stub = try #require(d.records.first { d.isMixerRecord($0) && $0.owner == 3 })
        #expect(LogicProjectData.u16(d.bytes, stub.payload + 92) == 0 && LogicProjectData.u16(d.bytes, stub.payload + 94) == 0)
        #expect(d.bytes[stub.payload + 78] == 211 && d.bytes[stub.payload + 123] == 1)
        // the arrange row: selected, the others not; keys renumbered
        let run = try d.arrangeRun()
        let rows = run.map { d.records[$0] }
        #expect(rows.map(\.key) == Array(0..<6))
        #expect(d.bytes[rows[1].payload + 51] == 0x07 && d.bytes[rows[1].payload + 40] == 0x80 | 0x20 && d.bytes[rows[1].payload + 43] == 0x40)
        #expect(d.bytes[rows[0].payload + 40] & 0x20 == 0)
        // the mixer-order row after Audio 2's, flagged
        let flat = try d.flatRun(run)
        #expect(flat.map { d.rowObject(d.records[$0]) } == [40, 44, 48, 88, 52, 80, 84])
        #expect(d.bytes[d.records[flat[3]].payload + 2] & 0x14 == 0x14)
        // sequence: the lowest free slot (36), placed by mixer order; every later place moved
        let entries = try Self.indexEntries(d)
        #expect(entries[88]?.slot == 36 && entries[88]?.index == 4 && entries[52]?.index == 5 && entries[48]?.index == 3)
        let triple = try #require(d.sequenceTriples().first { $0.slot == 36 })
        #expect(LogicProjectData.u16(d.bytes, d.records[triple.start].payload + 234) == 88)
        #expect(LogicProjectData.s16(d.bytes, d.records[triple.start].payload + 242) == -4)
        #expect(LogicProjectData.u32(d.bytes, d.records[triple.start].payload + 300) == 382)
        #expect(triple.marker != nil && d.records[triple.end].payloadSize == 16)
        // registry: the object after the highest id, the slot appended
        #expect(try Self.registryIDs(d, kind: 0x14, stride: 24) == [40, 44, 48, 52, 80, 88])
        #expect(try Self.registryIDs(d, kind: 0x14, stride: 16) == [40, 44, 48, 52, 80, 88])
        #expect(try Self.registryIDs(d, kind: 0x17, stride: 24) == Array(stride(from: 0, through: 36, by: 4)))
        let g = try #require(d.records.first { $0.tag == "gnoS" })
        #expect(LogicProjectData.u32(d.bytes, g.payload + 94) == 88 && LogicProjectData.u16(d.bytes, g.payload + 210) == 2)
        // song row count and the region's row (Audio 2 moved from row 4 to 5)
        let song = try #require(d.sequenceTriples().first { $0.start < run[0] && run[0] < $0.end })
        #expect(LogicProjectData.u32(d.bytes, d.records[song.start].end - 269) == 6 * 60)
        #expect(LogicProjectData.u16(d.bytes, d.records[song.end].payload + 20) == 5)
    }

    @Test("create instrument: a channel inserted after the pattern's, later owners and Inst strips shifted, default slot records, count bumped")
    func createInstrument() throws {
        var d = try LogicProjectData(bytes: Self.addProjectBytes())
        try d.createTrack(.softwareInstrument, after: "Audio 1", name: "Keys")
        d = try LogicProjectData(bytes: d.bytes)
        #expect(try Self.order(d) == [40, 88, 52, 44, 48, 80])
        let keys = try d.trackObject(forChannel: "Inst 2")
        #expect(keys.objectID == 88 && keys.name == "Keys" && keys.colour == 16)
        let chans = d.routedChannels()
        #expect(chans.map(\.owner) == [1, 2, 3, 295, 296, 554, 701, 841, 842])
        #expect(chans.first { $0.owner == 296 }?.label == "Inst 2" && chans.first { $0.owner == 554 }?.label == "Output 1-2")
        let inst2 = try d.routedChannel("Inst 2")
        #expect(inst2.inUse && inst2.own == keys.uuid && d.routing(of: inst2).output == "Output 1-2")
        // the default instrument slot at slot base 4 + 0, its archive at property base 10 + 3
        #expect(d.records.filter { $0.tag == "UCuA" }.map { [$0.owner, $0.key] } == [[296, 4], [296, 13]])
        let count = try #require(d.records.first { $0.tag == "nCuA" })
        #expect(LogicProjectData.u16(d.bytes, count.payload + 26) == 5 && LogicProjectData.u16(d.bytes, count.payload + 34) == 1)
        let flat = try d.flatRun(try d.arrangeRun())
        #expect(flat.map { d.rowObject(d.records[$0]) } == [40, 44, 88, 48, 52, 80, 84])
        let entries = try Self.indexEntries(d)
        #expect(entries[88]?.index == 3 && entries[88]?.slot == 36 && entries[48]?.index == 4)
        let row = d.records[try d.arrangeRun()[1]]
        #expect(d.bytes[row.payload + 51] == 0x85 && LogicProjectData.u32(d.bytes, row.payload) == 0x10001)
    }

    @Test("duplicate: an audio track after the source, its object cloned from the source's, named '<name> copy'; refusals")
    func duplicateAudio() throws {
        var d = try LogicProjectData(bytes: Self.addProjectBytes())
        try d.duplicateTrack("Audio 1")
        d = try LogicProjectData(bytes: d.bytes)
        let copy = try d.trackObject(forChannel: "Audio 3")
        #expect(copy.name == "Audio 1 copy" && copy.objectID == 88)
        #expect(try Self.order(d) == [40, 88, 52, 44, 48, 80])
        // a track inside a stack: the add into a stack is not ported
        var fresh = try LogicProjectData(bytes: Self.addProjectBytes())
        let v379_0 = try #require(Self.reason { try fresh.duplicateTrack("Audio 2") }?.contains("inside a stack"))
        #expect(v379_0)
        let v380_0 = try #require(Self.reason { try d.duplicateTrack("Inst 1") }?.contains("not supported offline"))
        #expect(v380_0)
    }

    @Test("stack: a folder over a top-level track, patterned on the existing folder, bound to the free Sub 2")
    func createFolderStack() throws {
        var d = try LogicProjectData(bytes: Self.addProjectBytes())
        try d.createTrackStack(name: "Pair", members: ["Audio 1"])
        d = try LogicProjectData(bytes: d.bytes)
        let run = try d.arrangeRun()
        #expect(run.map { d.rowObject(d.records[$0]) } == [88, 40, 52, 44, 48, 80])
        #expect(run.map { Int(d.bytes[d.records[$0].payload + 14]) } == [0, 1, 0, 1, 1, 0])
        let header = try d.trackObject(forChannel: "Sub 2")
        #expect(header.objectID == 88 && header.name == "Pair" && header.colour == 20)
        let p = header.record.payload
        #expect(d.bytes[p + 154] == 0 && d.bytes[p + 158 + 2 + 4 + 3] == 2)
        let sub = try #require(d.records.first { d.isMixerRecord($0) && $0.owner == 841 })
        #expect(d.bytes[sub.payload + 24] == 1 && d.bytes[sub.payload + 85] == 90 && d.bytes[sub.payload + 90] & 1 == 0)
        let audio1 = try #require(d.records.first { d.isMixerRecord($0) && $0.owner == 1 })
        #expect(d.bytes[audio1.payload + 110] == 2)
        let stacks = LogicProjectData.trackStacks(d.arrangeRows(run))
        #expect(stacks.map(\.objectID) == [88, 52] && stacks[0].members == [1])
        // the header row is selected with the Sub row's +0 flag; mixer row after Sub 1's
        #expect(LogicProjectData.u32(d.bytes, d.records[run[0]].payload) & 0x10000 != 0)
        let flat = try d.flatRun(run)
        #expect(flat.map { d.rowObject(d.records[$0]) } == [40, 44, 48, 52, 88, 80, 84])
        #expect(try Self.indexEntries(d)[88]?.slot == 36)
    }

    @Test("add and stack refusals: inside a stack, cross-parent, last row; nothing written")
    func addRefusals() throws {
        // no used Audio strip free: Logic's fresh channel goes in after the last Audio strip
        var noStub = try LogicProjectData(bytes: Self.addProjectBytes(freeAudio: false))
        let audioBefore = noStub.routedChannels().filter { $0.label.hasPrefix("Audio ") }.count
        try noStub.createTrack(.audio, after: "Audio 1", name: "X")
        let added = try #require(noStub.arrangeRows(try noStub.arrangeRun()).first { $0.name == "X" })
        #expect(added.label == "Audio \(audioBefore + 1)")
        #expect(noStub.routedChannels().filter { $0.label.hasPrefix("Audio ") }.count == audioBefore + 1)
        var noSub = try LogicProjectData(bytes: Self.addProjectBytes(freeSub: false))
        // no free Sub: one goes in after the highest, its count and binding with it
        try noSub.createTrackStack(name: "S", members: ["Audio 1"])
        #expect(try noSub.trackObject(forChannel: "Sub 2").name == "S")
        #expect(try noSub.routedChannel("Sub 2").owner == 841)
        var d = try LogicProjectData(bytes: Self.addProjectBytes())
        let c = d
        let v420_0 = try #require(Self.reason { try d.createTrack(.audio, after: "Audio 2", name: "X") }?.contains("inside a stack"))
        #expect(v420_0)
        let v421_0 = try #require(Self.reason { try d.createTrackStack(name: "S", members: ["Audio 1", "Audio 2"]) }?.contains("more than one"))
        #expect(v421_0)
        let v422_0 = try #require(Self.reason { try d.createTrackStack(name: "S", members: ["Output 1-2"]) }?.contains("last row"))
        #expect(v422_0)
        #expect(throws: Failure.unknownChannel("Audio 9")) { try d.createTrackStack(name: "S", members: ["Audio 9"]) }
        #expect(d == c)
    }

    // MARK: - Logic-saved fixture, with logicxkit as the oracle (dev only)

    /// Same environment as `Issue1906OfflineTracksEditTests.oracle`. A reorder mints nothing, so the
    /// comparison is the whole file byte for byte: no offset is masked.
    @Test("on a Logic 13 save, a reorder matches logicxkit's move_track byte for byte",
          .enabled(if: Edit.fixture != nil && Edit.oracleSource != nil))
    func oracle() throws {
        try Issue1906OfflineTracksEditTests.eachFixture {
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

            let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
            defer { scratch.remove() }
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

    /// Runs `script` under the oracle Python with `args`; the written project's bytes.
    /// logicxkit finds the sequence of an index-table entry by its slot alone and takes the first. Logic numbers slots per
    /// record group, and three of the saves use slot 12 in two groups: the table's own group comes first here.
    static let sameGroup = """
    import sys, logicxkit.logic.services.stream.sequence as S
    import logicxkit.logic.services.arrange.stack_create, logicxkit.logic.services.arrange.stack_summing, logicxkit.logic.services.arrange.addtrack_pattern
    found = S.sequences
    def sequences(records):
        group = records[S.index_table(records)].raw[6:10]
        return sorted(found(records), key=lambda t: records[t.start].raw[6:10] != group)
    for module in list(sys.modules.values()):
        if getattr(module, 'sequences', None) is found: module.sequences = sequences

    """

    static func logicxkit(_ script: String, _ input: [UInt8], _ args: [String]) throws -> [UInt8] {
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let inURL = dir.appendingPathComponent("in"), outURL = dir.appendingPathComponent("out")
        try Data(input).write(to: inURL)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: try #require(Edit.oracleSource))
        p.arguments = ["-I", "-c", sameGroup + script, inURL.path, outURL.path] + args
        try p.run()
        p.waitUntilExit()
        try #require(p.terminationStatus == 0)
        return [UInt8](try Data(contentsOf: outURL))
    }

    /// Whether `ours` and `theirs` agree but for what each side mints fresh: the 16-byte windows in
    /// `ours` holding the new object's UUID (the object's last 16 bytes, the bound channel's own
    /// UUID) or a new row's UUID (`karT +24`), and the `gnoS` registry's payload (the new object's
    /// UUID and its 8-byte time stamp, the slot entries and the two list stamps, all minted), and on
    /// an instrument add the last 20 bytes of each `UCuA` the new channel owns (the fresh id
    /// `default_inst_records` writes before the slot's closing word, or at the archive's end). Every
    /// other byte must match, and the files must be the same length.
    static func sameButMinted(_ ours: LogicProjectData, _ theirs: [UInt8], newObject id: Int, newOwner: Int? = nil, minted extra: [[UInt8]] = []) -> Bool {
        guard ours.bytes.count == theirs.count else {
            let other = (try? LogicProjectData(bytes: theirs).records) ?? []
            let sizes = { (records: [LogicProjectData.Record]) in Dictionary(grouping: records) { "\($0.tag) owner \($0.owner)" }.mapValues { $0.map(\.payloadSize) } }
            let a = sizes(ours.records), b = sizes(other)
            for key in Set(a.keys).union(b.keys).sorted() where a[key] != b[key] {
                let x = a[key] ?? [], y = b[key] ?? [], at = zip(x, y).enumerated().first { $0.element.0 != $0.element.1 }?.offset ?? min(x.count, y.count)
                print("differs at \(key): ours \(x.count) records, theirs \(y.count), from \(at): \(x.dropFirst(at).prefix(4)) and \(y.dropFirst(at).prefix(4))")
            }
            return false
        }
        var minted = extra
        for o in ours.trackObjects() where o.objectID == id { minted.append(o.uuid) }
        for r in ours.records where r.tag == "karT" && r.payloadSize >= 40 && ours.rowObject(r) == id {
            minted.append(Array(ours.bytes[(r.payload + 24)..<(r.payload + 40)]))
        }
        var masked = [Bool](repeating: false, count: theirs.count)
        for u in minted {
            var at = 0
            while at + 16 <= ours.bytes.count {
                if ours.bytes[at] == u[0], Array(ours.bytes[at..<(at + 16)]) == u { for k in at..<(at + 16) { masked[k] = true } }
                at += 1
            }
        }
        for r in ours.records where r.tag == "gnoS" { for k in r.payload..<r.end { masked[k] = true } }
        for r in ours.records where r.tag == "UCuA" && r.owner == newOwner && r.payloadSize >= 20 {
            for k in (r.end - 20)..<r.end { masked[k] = true }
        }
        // logicxkit takes a sequence's object, place, kind and fresh word at fixed offsets. Logic puts the four after
        // the padded title (`sequenceObjectOffset`), so with a longer title its writes land beside them.
        typealias A = LogicProjectData.TrackAdd
        let fields = [(A.seqObjectAt, 2), (A.seqIndexAt, 2), (A.seqKindAt, 1), (A.seqFreshAt, 4)]
        for r in ours.records where r.tag == "qeSM" {
            guard let shift = try? ours.sequenceShift(r), shift != 0 else { continue }
            for (at, size) in fields {
                for base in [r.payload + at, r.payload + at + shift] { for k in base..<(base + size) where k < r.end { masked[k] = true } }
            }
        }
        let open = ours.bytes.indices.filter { ours.bytes[$0] != theirs[$0] && !masked[$0] }
        // Name the places: the whole files in a failure message say nothing.
        for at in open.prefix(24) {
            guard let r = ours.records.last(where: { $0.start <= at }) else { continue }
            print("differs at \(r.tag) owner \(r.owner) size \(r.payloadSize) payload+\(at - r.payload): ours \(ours.bytes[at]) theirs \(theirs[at])")
        }
        return open.isEmpty
    }

    static let metaArgument = """
    import plistlib, os
    meta = os.path.join(sys.argv[3], 'Alternatives', sorted(n for n in os.listdir(os.path.join(sys.argv[3], 'Alternatives')) if not n.startswith('.'))[0], 'MetaData.plist')
    count = plistlib.load(open(meta, 'rb'))['NumberOfTracks']
    """

    @Test("on a Logic 13 save, audio and instrument adds and a duplicate match logicxkit's add_track but for minted UUIDs",
          .enabled(if: Edit.fixture != nil && Edit.oracleSource != nil))
    func oracleAdd() throws {
        try Issue1906OfflineTracksEditTests.eachFixture {
            let bundle = URL(fileURLWithPath: try #require(Edit.fixture))
            let original = try OfflineProjectEditor.load(bundle)
            let rows = original.arrangeRows(try original.arrangeRun())
            let stacks = Set(LogicProjectData.trackStacks(rows).map(\.objectID))
            let anchor = try #require(rows.dropLast().first { $0.depth == 0 && $0.label != nil && !stacks.contains($0.objectID) })
            var ours = original
            try ours.createTrack(.audio, after: try #require(anchor.label), name: "Vox")
            let newID = try #require(ours.arrangeRows(try ours.arrangeRun()).first { $0.name == "Vox" }).objectID
            let script = """
            import sys
            \(Self.metaArgument)
            from logicxkit.logic.services.arrange.addtrack import add_track
            from logicxkit.logic.services.arrange.environment import object_record
            from logicxkit.logic.services.stream.stream import project_records
            d = open(sys.argv[1], 'rb').read()
            pattern = object_record(project_records(d), int(sys.argv[6])) if sys.argv[6] != '0' else None
            d, _ = add_track(d, name=sys.argv[5], after=int(sys.argv[4]), kind=sys.argv[7], track_count=count, pattern_object=pattern)
            open(sys.argv[2], 'wb').write(d)
            """
            let theirs = try Self.logicxkit(script, original.bytes, [bundle.path, "\(anchor.objectID)", "Vox", "0", "audio"])
            #expect(Self.sameButMinted(ours, theirs, newObject: newID))

            // the duplicate of an audio track at the top level, if the save has one
            if let source = rows.dropLast().first(where: { $0.depth == 0 && ($0.label ?? "").hasPrefix("Audio ") && !stacks.contains($0.objectID) }),
               let label = source.label {
                var dup = original
                try dup.duplicateTrack(label, name: "Copy")
                let dupID = try #require(dup.arrangeRows(try dup.arrangeRun()).first { $0.name == "Copy" }).objectID
                let theirDup = try Self.logicxkit(script, original.bytes, [bundle.path, "\(source.objectID)", "Copy", "\(source.objectID)", "audio"])
                #expect(Self.sameButMinted(dup, theirDup, newObject: dupID))
            }

            // an instrument track, if the save has one to clone
            if original.trackPattern(.softwareInstrument) != nil {
                var inst = original
                try inst.createTrack(.softwareInstrument, after: try #require(anchor.label), name: "Keys")
                let keys = try #require(inst.arrangeRows(try inst.arrangeRun()).first { $0.name == "Keys" })
                let owner = try inst.routedChannel(try #require(keys.label)).owner
                let theirInst = try Self.logicxkit(script, original.bytes, [bundle.path, "\(anchor.objectID)", "Keys", "0", "instrument"])
                #expect(Self.sameButMinted(inst, theirInst, newObject: keys.objectID, newOwner: owner))
            }
        }
    }

    @Test("on a Logic 13 save, a summing stack matches logicxkit's create_summing_stack but for minted UUIDs, on a new aux and on the bus's own",
          .enabled(if: Edit.fixture != nil && Edit.oracleSource != nil), arguments: [false, true])
    func oracleSumming(ownAux: Bool) throws {
        var compared = 0
        try Issue1906OfflineTracksEditTests.eachFixture {
            let bundle = URL(fileURLWithPath: try #require(Edit.fixture))
            var original = try OfflineProjectEditor.load(bundle)
            let rows = original.arrangeRows(try original.arrangeRun())
            let stacks = Set(LogicProjectData.trackStacks(rows).map(\.objectID))
            let members = Array(rows.dropLast().filter { r in
                r.depth == 0 && !stacks.contains(r.objectID) && (r.label?.hasPrefix("Audio ") == true || r.label?.hasPrefix("Inst ") == true)
            }.prefix(2))
            try #require(members.count == 2)
            let labels = members.compactMap(\.label)
            if ownAux {
                // both on the bus of an aux nothing else feeds
                let chans = original.routedChannels(), rowOf = Dictionary(rows.map { ($0.label ?? "", $0) }, uniquingKeysWith: { a, _ in a })
                let fed = chans.filter { a in
                    a.inUse && a.label.hasPrefix("Aux ") && original.routing(of: a).input.hasPrefix("Bus ") && (rowOf[a.label]?.depth ?? 0) == 0
                        && !stacks.contains(rowOf[a.label]?.objectID ?? -1) && !chans.contains { $0.inUse && $0.destination == a.input }
                        && chans.filter { $0.inUse && $0.label.hasPrefix("Aux ") && $0.input == a.input }.count == 1
                }
                guard let aux = fed.first else { return }
                // Ours gives the Aux the stack's name; logicxkit leaves the name it had.
                try original.renameTrack(aux.label, to: "Sum")
                // A bus that Sends also feed keeps its Aux, and our stack gets a new one; logicxkit takes it. Without them:
                let bus = original.routing(of: aux).input
                let gone = Set(original.sendsByOwner().values.joined().filter { "Bus \($0.bus)" == bus }.map(\.record.start))
                var bytes = Array(original.bytes[0..<LogicProjectData.bodyStart])
                for r in original.records where !gone.contains(r.start) { bytes += original.bytes[r.start..<r.end] }
                LogicProjectData.put32(&bytes, 16, bytes.count - LogicProjectData.bodyStart)
                original = try LogicProjectData(bytes: OfflinePlugins.syncKeyFlags(bytes))
                for l in labels { try original.setOutput(l, to: original.routing(of: aux).input) }
            }
            var ours = original
            try ours.createTrackStack(name: "Sum", members: labels, summing: true)
            let head = try #require(ours.arrangeRows(try ours.arrangeRun()).first { r in
                r.depth == 0 && r.label?.hasPrefix("Aux ") == true && LogicProjectData.trackStacks(ours.arrangeRows((try? ours.arrangeRun()) ?? [])).contains { $0.objectID == r.objectID && $0.members.count == 2 && !stacks.contains($0.objectID) }
            })
            let fedFrom = ours.routing(of: try ours.routedChannel(try #require(head.label))).input
            let bus = try #require(ours.routedChannels().first { $0.label == fedFrom })
            let script = """
            import sys
            \(Self.metaArgument)
            from logicxkit.logic.services.arrange.stack_summing import create_summing_stack
            d = open(sys.argv[1], 'rb').read()
            d, report = create_summing_stack(d, name='Sum', members=[int(m) for m in sys.argv[4:]], track_count=count)
            assert report['reused'] == \(ownAux ? "True" : "False")
            open(sys.argv[2], 'wb').write(d)
            """
            let theirs = try Self.logicxkit(script, original.bytes, [bundle.path] + members.map { "\($0.objectID)" })
            #expect(Self.sameButMinted(ours, theirs, newObject: head.objectID, minted: [bus.own]), "\(bundle.lastPathComponent)")
            compared += 1
        }
        print("SUMMING own aux \(ownAux): \(compared) saves compared")
        #expect(compared > 0)
    }

    @Test("on a Logic 13 save, with a free Sub strip or an inserted one, a folder stack matches logicxkit's create_stack but for minted UUIDs",
          .enabled(if: Edit.fixture != nil && Edit.oracleSource != nil))
    func oracleStack() throws {
        try Issue1906OfflineTracksEditTests.eachFixture {
            let bundle = URL(fileURLWithPath: try #require(Edit.fixture))
            let original = try OfflineProjectEditor.load(bundle)
            let rows = original.arrangeRows(try original.arrangeRun())
            let stacks = Set(LogicProjectData.trackStacks(rows).map(\.objectID))
            let member = try #require(rows.dropLast().first { $0.depth == 0 && $0.label != nil && !stacks.contains($0.objectID) })
            var ours = original
            try ours.createTrackStack(name: "Folder", members: [try #require(member.label)])
            let newID = try #require(ours.arrangeRows(try ours.arrangeRun()).first { $0.name == "Folder" }).objectID
            let script = """
            import sys
            \(Self.metaArgument)
            from logicxkit.logic.services.arrange.stack_create import create_stack
            d = open(sys.argv[1], 'rb').read()
            d, _ = create_stack(d, name='Folder', members=[int(sys.argv[4])], track_count=count)
            open(sys.argv[2], 'wb').write(d)
            """
            let theirs = try Self.logicxkit(script, original.bytes, [bundle.path, "\(member.objectID)"])
            #expect(Self.sameButMinted(ours, theirs, newObject: newID))
        }
    }
}
