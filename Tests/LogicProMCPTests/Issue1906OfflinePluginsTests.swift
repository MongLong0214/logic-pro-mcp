import Foundation
import Testing
@testable import LogicProMCP

/// #1906: plug-in insert, replace, remove and the instrument, ported from logicxkit, on a synthetic
/// stream laid out as Logic 13 saves are: class-7 channel records carrying slot base 3 and three
/// shown slots at +28/+30 and sixteen key-flag words, slots cloned from the bundled Logic-written
/// donors, a `.cst` reference at key 10 and the Smart Controls archive at key 12.
@Suite("Issue1906 offline plug-in edits")
struct Issue1906OfflinePluginsTests {
    typealias Edit = Issue1906OfflineTracksEditTests
    typealias P = OfflinePlugins

    static func hex(_ s: String) -> [UInt8] {
        let c = Array(s.utf8)
        func v(_ x: UInt8) -> UInt8 { x <= 57 ? x - 48 : x - 87 }
        return stride(from: 0, to: c.count, by: 2).map { v(c[$0]) << 4 | v(c[$0 + 1]) }
    }

    static func donor(_ name: String) -> P.Donor { P.bundledDonors.first { $0.name == name }! }

    static func slot(_ name: String, owner: Int, key: Int, width: Int?) throws -> [UInt8] {
        let d = donor(name)
        return try P.stamp(d.raw, owner: owner, key: key, fmt: width, idOffsets: d.idOffsets,
                           typeID: d.typeID, bypass: false, first: 3)
    }

    static func channelPayload(_ label: String, own: Int, width: Int) -> [UInt8] {
        var p = Edit.channel(label, own: own, size: 201 + 4 * 16)
        p[26] = 16              // flag words: the record is 201 + 4 x 16 bytes
        p[28] = 3; p[30] = 3    // slot base, slots shown
        p[123] = UInt8(width)
        return p
    }

    static func reference(owner: Int) -> [UInt8] {
        Edit.record("UCuA", owner: owner, key: 10, ver: 5,
                    [UInt8](repeating: 0, count: 40) + Array("Strip.cst".utf8) + [UInt8](repeating: 0, count: 23))
    }

    static func file(_ body: [UInt8]) -> [UInt8] {
        var head = [UInt8](repeating: 0, count: 24)
        head.replaceSubrange(0..<4, with: LogicProjectData.signature)
        head[4] = UInt8(2514 & 0xFF); head[5] = UInt8(2514 >> 8)
        LogicProjectData.put32(&head, 0x10, body.count)
        return head + body
    }

    /// Audio 1 (owner 1, mono): Channel EQ, Compressor; its Smart Controls map slot index 1 and 0.
    /// Inst 1 (owner 295, stereo): Klopfgeist, Channel EQ. Audio 2 (owner 2): no slots.
    static func projectBytes(automation: Int? = nil) throws -> [UInt8] {
        var body = Edit.record("nCuA", ver: 1, Edit.countRecord(inputs: 8))
        body += Edit.record("OCuA", owner: 1, ver: 7, channelPayload("Audio 1", own: 1, width: 1))
        body += try slot("Channel EQ", owner: 1, key: 3, width: 1)
        body += try slot("Compressor", owner: 1, key: 4, width: 1)
        body += reference(owner: 1)
        body += hex(SmartControls.archive)
        body += Edit.record("OCuA", owner: 2, ver: 7, channelPayload("Audio 2", own: 2, width: 1))
        body += Edit.record("OCuA", owner: 295, ver: 7, channelPayload("Inst 1", own: 295, width: 2))
        body += try slot("Klopfgeist", owner: 295, key: 3, width: nil)
        body += try slot("Channel EQ", owner: 295, key: 4, width: 2)
        body += reference(owner: 295)
        if let insert = automation {
            // Audio 1's track object (id 40) and its automation folder: a volume point at tick 50,
            // a point on `insert` at tick 100 with its data line, the end marker
            body += Edit.record("ivnE", ver: 12, Edit.object("Audio 1", id: 40, colour: 16, bound: 1))
            var qesm = [UInt8](repeating: 0, count: 320)
            qesm[16] = 11
            qesm.replaceSubrange(18..<30, with: Array("*Automation\0".utf8))
            LogicProjectData.put32(&qesm, 234, 40)
            body += Edit.record("qeSM", ver: 1, qesm)
            var lines = [UInt8](repeating: 0, count: 64)
            lines[0] = 0x50; lines[4] = 50
            lines[16] = UInt8(0x50 + insert); lines[20] = 100
            lines[32 + 7] = 0x88; lines[32 + 8] = 0x40
            lines[48] = 0xF1
            body += Edit.record("qSvE", ver: 1, lines)
        }
        return file(body)
    }

    static func names(_ d: LogicProjectData, _ channel: String) throws -> [String] {
        try d.insertSlots(channel).map(\.name)
    }

    static func mappingSlots(_ d: LogicProjectData, owner: Int) throws -> [Int] {
        let r = try #require(P.records(d.bytes).first { $0.owner == owner && P.archiveIndex($0.raw) == 1 })
        let p = r.payload
        let plist = try BinaryPlist(Array(p[20..<(20 + P.u32(p, 16))]))
        let objects = try #require(plist.value(plist.top, "$objects"))
        guard case .array(let items) = plist.nodes[objects] else { return [] }
        return items.compactMap { o -> Int? in
            guard case .dict = plist.nodes[o], plist.value(o, "parameterIndex_1") != nil, let s = plist.value(o, "slot") else { return nil }
            var n = s
            if case .uid(let u) = plist.nodes[s] { n = items[Int(u)] }
            if case .int(let i) = plist.nodes[n] { return Int(i) }
            return nil
        }
    }

    // MARK: - The donor table

    @Test("every bundled donor decodes to one whole Logic-written plug-in slot record")
    func donorTable() throws {
        #expect(OfflineDonors.records.count == 72 && OfflineDonors.info.count == 72)
        #expect(P.bundledDonors.count == 72)
        for d in P.bundledDonors {
            #expect(Array(d.raw[0..<4]) == Array("UCuA".utf8), "\(d.key)")
            #expect(P.u32(d.raw, 28) == d.raw.count - 36, "\(d.key)")
            let head = try #require(P.slotHeader(Array(d.raw[36...])), "\(d.key)")
            #expect(!head.midi && head.maker == "EMAG", "\(d.key)")
            #expect(d.version == 5 && !d.name.isEmpty, "\(d.key)")
            #expect(d.typeID == OfflineDonors.info[d.key]?.typeID, "\(d.key)")
        }
        #expect(P.bundledDonors.filter { P.isInstrumentPlugin(Array($0.raw[36...])) }.map(\.name) == ["Klopfgeist"])
        #expect(LogicProjectData.bundledPluginNames.contains("Space Designer"))
    }

    // MARK: - Smart Controls: the archive rewrite matches logicxkit's (CPython plistlib) bytes

    @Test("the Smart Controls archive is rewritten to the bytes logicxkit writes")
    func smartControls() throws {
        let raw = Self.hex(SmartControls.archive)
        let body = Array(raw[(36 + 20)..<(raw.count - 16)])
        #expect(try BinaryPlist(body).serialized() == body)
        #expect(try P.shiftMappingSlots(raw, from: 1, by: 1) == Self.hex(SmartControls.shifted))
        #expect(try P.dropMappingSlot(raw, index: 0) == Self.hex(SmartControls.dropped))
        #expect(try P.shiftMappingSlots(P.dropMappingSlot(raw, index: 0), from: 1, by: -1) == Self.hex(SmartControls.droppedShifted))
        #expect(try P.shiftMappingSlots(raw, from: 5, by: 1) == raw)       // nothing at or past 5: unchanged
        #expect(try P.dropMappingSlot(raw, index: 7) == raw)
    }

    /// Logic's Smart Controls archives hold negative reals (a knob's -96 dB floor, a pan of -0.25);
    /// their sign bit was read as an Int overflow and the whole archive refused. plistlib's bytes
    /// for {"gain": -96.0, "n": -3, "pan": -0.25} read and write back unchanged.
    @Test("a property list with negative reals reads and writes back as plistlib wrote it")
    func negativeReals() throws {
        let body = Self.hex("62706c6973743030d3010203040506546761696e516e5370616e23c05800000000000013fffffffffffffffd23bfd0000000000000080f14161a232c0000000000000101000000000000000700000000000000000000000000000035")
        let plist = try BinaryPlist(body)
        let gain = try #require(plist.value(plist.top, "gain"))
        #expect(plist.nodes[gain] == .real(-96))
        #expect(try plist.serialized() == body)
    }

    // MARK: - Parse, edit, reparse

    @Test("read: a channel's insert slots with their plug-in names")
    func read() throws {
        let d = try LogicProjectData(bytes: Self.projectBytes())
        let slots = try d.insertSlots("Audio 1")
        #expect(slots.map(\.position) == [1, 2] && slots.map(\.name) == ["Channel EQ", "Compressor"])
        let v139_0 = try #require(try d.insertSlots("Inst 1").first?.instrument)
        #expect(v139_0)
        #expect(try d.insertSlots("Audio 2").isEmpty)
    }

    @Test("insert: the slots from there move down a key with their Smart Controls; the range grows a key")
    func insert() throws {
        var d = try LogicProjectData(bytes: Self.projectBytes())
        try d.insertPlugin(channel: "Audio 1", at: 1, plugin: "Chorus")
        let again = try LogicProjectData(bytes: d.bytes)
        #expect(try Self.names(again, "Audio 1") == ["Chorus", "Channel EQ", "Compressor"])
        #expect(try Self.mappingSlots(again, owner: 1).sorted() == [1, 2])
        let recs = P.records(again.bytes)
        // the reference and the archive moved up a key on every channel, the mixer shows four slots
        #expect(recs.filter { $0.owner == 1 && $0.tagged(P.ucua) && $0.key >= 10 }.map(\.key) == [11, 13])
        #expect(recs.contains { $0.owner == 295 && $0.key == 11 && P.contains($0.raw, P.cst) })
        #expect(P.shownSlots(recs) == 4)
        // key flags follow the records: 3, 4, 5, 11, 13 on Audio 1
        let ch = try #require(recs.first { $0.owner == 1 && $0.tagged(P.ocua) })
        #expect((0..<16).filter { ch.p32(132 + 4 * $0) == 1 } == [3, 4, 5, 11, 13])
        // the new slot: owner, key, index, the channel's width, a mono record
        let chorus = try #require(recs.first { $0.owner == 1 && $0.key == 3 && $0.tagged(P.ucua) })
        #expect(chorus.p(6) == 0 && P.slotFormat(chorus.raw) == 1)
        let untouched = try LogicProjectData(bytes: Self.projectBytes())
        #expect(again.channels() == untouched.channels())

        // appended after the last; onto a channel with none
        try d.insertPlugin(channel: "Audio 1", at: nil, plugin: "limiter")
        try d.insertPlugin(channel: "Audio 2", at: nil, plugin: "Compressor", bypass: true)
        #expect(try Self.names(d, "Audio 1") == ["Chorus", "Channel EQ", "Compressor", "Limiter"])
        let comp = try #require(try d.insertSlots("Audio 2").first)
        #expect(comp.name == "Compressor" && comp.position == 1 && comp.bypassed)
    }

    @Test("insert twice at one slot: the moved instance keeps its id, the new one gets another")
    func insertTwiceKeepsIDsDistinct() throws {
        var d = try LogicProjectData(bytes: Self.projectBytes())
        try d.insertPlugin(channel: "Audio 2", at: 1, plugin: "Chorus")
        try d.insertPlugin(channel: "Audio 2", at: 1, plugin: "Chorus")
        let offs = Self.donor("Chorus").idOffsets
        #expect(!offs.isEmpty)
        let slots = P.records(d.bytes).filter { $0.owner == 2 && $0.tagged(P.ucua) && P.slotHeader($0.payload) != nil }
        #expect(slots.count == 2)
        let ids = slots.map { r in offs.map { r.p($0) } }
        #expect(ids[0] != ids[1])
    }

    @Test("remove: the slots after it move up, its Smart Controls go, the range settles back")
    func remove() throws {
        let original = try LogicProjectData(bytes: Self.projectBytes())
        var d = original
        try d.insertPlugin(channel: "Audio 1", at: 1, plugin: "Chorus")
        try d.removePlugin(channel: "Audio 1", at: 1)
        #expect(try Self.names(d, "Audio 1") == ["Channel EQ", "Compressor"])
        #expect(try Self.mappingSlots(d, owner: 1).sorted() == [0, 1])
        let recs = P.records(d.bytes)
        #expect(recs.filter { $0.owner == 1 && $0.tagged(P.ucua) && $0.key >= 10 }.map(\.key) == [10, 12])
        #expect(P.shownSlots(recs) == 3)

        var e = original
        try e.removePlugin(channel: "Audio 1", at: 1)
        #expect(try Self.names(e, "Audio 1") == ["Compressor"])
        #expect(try Self.mappingSlots(e, owner: 1) == [0])        // slot 0's mapping dropped, slot 1's moved up
        // an instrument channel's slot 1 is left empty: nothing moves up
        try e.removePlugin(channel: "Inst 1", at: 1)
        #expect(try e.insertSlots("Inst 1").map(\.position) == [2])
    }

    @Test("replace: another plug-in in the slot's place, nothing else moves")
    func replace() throws {
        var d = try LogicProjectData(bytes: Self.projectBytes())
        try d.replacePlugin(channel: "Audio 1", at: 2, plugin: "Limiter")
        #expect(try Self.names(d, "Audio 1") == ["Channel EQ", "Limiter"])
        #expect(try Self.mappingSlots(d, owner: 1) == [0])       // the Compressor's mapping went with it
        #expect(P.records(d.bytes).filter { $0.owner == 1 && $0.tagged(P.ucua) && $0.key >= 10 }.map(\.key) == [10, 12])
    }

    @Test("instrument: the instrument channel's slot 1, its effects kept")
    func instrument() throws {
        var d = try LogicProjectData(bytes: Self.projectBytes())
        try d.setInstrument(channel: "Inst 1", instrument: "Klopfgeist")
        let slots = try d.insertSlots("Inst 1")
        #expect(slots.map(\.name) == ["Klopfgeist", "Channel EQ"] && slots[0].instrument)
        try d.removePlugin(channel: "Inst 1", at: 1)
        try d.setInstrument(channel: "Inst 1", instrument: "Klopfgeist")
        #expect(try d.insertSlots("Inst 1").map(\.position) == [1, 2])
    }

    @Test("a donor from another Logic-saved project")
    func projectDonor() throws {
        let source = try LogicProjectData(bytes: Self.projectBytes())
        var d = try LogicProjectData(bytes: Self.projectBytes())
        try d.insertPlugin(channel: "Audio 2", at: 1, plugin: "Compressor", from: .project(source, channel: "Audio 1", slot: 2))
        #expect(try Self.names(d, "Audio 2") == ["Compressor"])
        #expect(throws: LogicProjectData.Failure.self) {
            try d.insertPlugin(channel: "Audio 2", at: 1, plugin: "Limiter", from: .project(source, channel: "Audio 1", slot: 2))
        }
    }

    // MARK: - Refusals

    @Test("refusals: unknown plug-in, MIDI effect, slot out of range, empty slot, instrument off an instrument channel")
    func refusals() throws {
        let original = try LogicProjectData(bytes: Self.projectBytes())
        func refused(_ body: (inout LogicProjectData) throws -> Void) {
            var d = original
            do {
                try body(&d)
                Issue.record("not refused")
            } catch is LogicProjectData.Failure {
            } catch {
                Issue.record("refused with \(error), not a Failure")
            }
            #expect(d == original)
        }
        refused { try $0.insertPlugin(channel: "Audio 1", at: 1, plugin: "No Such Plug-in") }
        refused { try $0.insertPlugin(channel: "Audio 1", at: 0, plugin: "Chorus") }
        refused { try $0.insertPlugin(channel: "Audio 1", at: 16, plugin: "Chorus") }
        refused { try $0.insertPlugin(channel: "Audio 1", at: 1, plugin: "Klopfgeist") }
        refused { try $0.insertPlugin(channel: "Inst 1", at: 1, plugin: "Chorus") }
        refused { try $0.removePlugin(channel: "Audio 1", at: 5) }
        refused { try $0.removePlugin(channel: "Audio 2", at: 1) }
        refused { try $0.replacePlugin(channel: "Audio 1", at: 3, plugin: "Chorus") }
        refused { try $0.setInstrument(channel: "Audio 1", instrument: "Klopfgeist") }
        refused { try $0.setInstrument(channel: "Inst 1", instrument: "Chorus") }
        refused { try $0.insertPlugin(channel: "Nope 9", at: 1, plugin: "Chorus") }

        // a MIDI effect (kind 2) in the donor project
        var body = Edit.record("OCuA", owner: 295, ver: 7, Self.channelPayload("Inst 1", own: 295, width: 2))
        var midi = Self.donor("Chorus").raw
        P.put16(&midi, 14, 295); P.put16(&midi, 18, 9)
        midi[36 + 4] = 2
        let name = Array("Arpeggiator\0".utf8)
        midi.replaceSubrange((36 + 120)..<(36 + 132), with: name)
        body += midi
        let source = try LogicProjectData(bytes: Self.file(body))
        refused { try $0.insertPlugin(channel: "Inst 1", at: 2, plugin: "Arpeggiator", from: .project(source, channel: "Inst 1", slot: 2)) }
    }

    // MARK: - Automation lanes follow the slots (insert_lanes.py)

    static func points(_ d: LogicProjectData) throws -> [[UInt8]] {
        let recs = P.records(d.bytes)
        let end = try #require(P.sequenceEnds(recs, object: 40).first { $0.1 }?.0)
        return P.laneEvents(recs[end].payload).map(\.raw)
    }

    @Test("Unnamed 345-byte sequences keep their insert lanes on the object at +234")
    func unnamedSequenceLanes() throws {
        let source = try LogicProjectData(bytes: Self.projectBytes(automation: 2))
        let seq = try #require(source.records.first { $0.tag == "qeSM" })
        var payload = [UInt8](repeating: 0, count: 345)
        LogicProjectData.put32(&payload, 222, 44)
        LogicProjectData.put32(&payload, 234, 40)
        var data = try source.replacingPayload(of: seq, with: payload)
        #expect(P.sequenceEnds(P.records(data.bytes), object: 44).isEmpty)
        func parameterType(_ project: LogicProjectData) throws -> UInt8 {
            let events = try #require(project.records.first { $0.tag == "qSvE" })
            return project.bytes[events.payload + 16]
        }
        try data.insertPlugin(channel: "Audio 1", at: 1, plugin: "Chorus")
        #expect(try parameterType(data) == 0x53)
        try data.removePlugin(channel: "Audio 1", at: 1)
        #expect(try parameterType(data) == 0x52)
    }

    @Test("An unkeyed UCuA contributes no mixer flag or extra storage")
    func unkeyedFlags() throws {
        let channel = Edit.record("OCuA", owner: 1, ver: 7, Self.channelPayload("Audio 1", own: 1, width: 1))
        let sentinel = Edit.record("UCuA", owner: 1, key: 0xFFFF, ver: 5, [0, 0])
        let input = Self.file(channel + Self.reference(owner: 1) + sentinel)
        let output = try P.syncKeyFlags(input)
        let mixer = try #require(P.records(output).first)
        #expect(output.count == input.count)
        #expect(mixer.p16(26) == 16)
        #expect(mixer.p32(132 + 4 * 10) == 1)
        #expect(output.suffix(sentinel.count).elementsEqual(sentinel))
        #expect(try P.keyFlagCount([0xFFFE, 0xFFFF]) == 0xFFFF)
        #expect(throws: LogicProjectData.Failure.self) { try P.keyFlagCount([0x10000]) }
    }

    @Test("automation: a channel's lanes move with its slots and go with a removed plug-in")
    func lanesFollowSlots() throws {
        let automated = try LogicProjectData(bytes: Self.projectBytes(automation: 2))
        #expect(try automated.automatedInserts("Audio 1") == [2])
        #expect(try automated.automatedInserts("Audio 2") == [])

        var a = automated                                   // insert at 1: Compressor and its lane to 3
        try a.insertPlugin(channel: "Audio 1", at: 1, plugin: "Chorus")
        let reread = try LogicProjectData(bytes: a.bytes)
        #expect(try Self.names(reread, "Audio 1") == ["Chorus", "Channel EQ", "Compressor"])
        #expect(try reread.automatedInserts("Audio 1") == [3])
        let moved = try Self.points(reread), before = try Self.points(automated)
        #expect(moved.count == 2 && moved[1][0] == 0x53 && Array(moved[1][1...]) == Array(before[1][1...]))
        #expect(moved[0] == before[0])                      // the volume point is left alone

        var b = automated                                   // remove slot 1: the lane moves up to 1
        try b.removePlugin(channel: "Audio 1", at: 1)
        #expect(try LogicProjectData(bytes: b.bytes).automatedInserts("Audio 1") == [1])
        try b.insertPlugin(channel: "Audio 1", at: 1, plugin: "Channel EQ")   // and back down to 2
        #expect(try b.automatedInserts("Audio 1") == [2])

        var c = automated                                   // remove the automated plug-in: its points go
        try c.removePlugin(channel: "Audio 1", at: 2)
        #expect(try c.automatedInserts("Audio 1") == [])
        #expect(try Self.points(c).count == 1)

        var r = automated                                   // replace drops the old plug-in's lane
        try r.replacePlugin(channel: "Audio 1", at: 2, plugin: "Limiter")
        #expect(try r.automatedInserts("Audio 1") == [])

        var n = automated                                   // after the last: nothing moves
        try n.insertPlugin(channel: "Audio 1", at: nil, plugin: "Chorus")
        #expect(try n.automatedInserts("Audio 1") == [2])
        #expect(try Self.points(n) == before)
    }

    // MARK: - Channel strip donors and third-party identity (donors.py, plugins.py)

    /// A `.cst` as Logic's Save Channel Strip Setting writes one (`stripsave.py`): the channel
    /// record with owner 0, its slots, the 14-byte owner-1 terminator; records from offset 0.
    static func strip(_ slots: [[UInt8]]) -> [UInt8] {
        var body = Edit.record("OCuA", owner: 0, ver: 7, channelPayload("Audio 1", own: 9, width: 1))
        for s in slots { body += s }
        return body + hex("4f43754107000e0000002400000001000000ffffffff0200000002000e0000000000000020000000ffff0000000035120000")
    }

    @Test("a channel strip donor: the plug-in of that name from a .cst, as logicxkit harvests it")
    func channelStripDonor() throws {
        var chorus = Self.donor("Chorus").raw
        P.put16(&chorus, 14, 0); P.put16(&chorus, 18, 2)
        var stateless = Self.donor("Limiter").raw          // a header and no state: not a donor
        stateless = Array(stateless[..<(36 + 192)]); P.put32(&stateless, 28, 192)
        let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
        defer { scratch.remove() }
        let path = dir.appendingPathComponent("Strip.cst").path
        try Data(Self.strip([chorus, stateless])).write(to: URL(fileURLWithPath: path))

        let d = try LogicProjectData(bytes: Self.projectBytes())
        var a = d
        try a.insertPlugin(channel: "Audio 2", at: 1, plugin: "Chorus", from: .channelStrip(path: path))
        let reread = try LogicProjectData(bytes: a.bytes)
        #expect(try Self.names(reread, "Audio 2") == ["Chorus"])
        let written = try #require(P.records(reread.bytes).first { $0.owner == 2 && $0.tagged(P.ucua) && $0.key == 3 })
        #expect(written.raw.count == chorus.count)

        var b = d
        #expect(throws: LogicProjectData.Failure.self) {       // the strip's Limiter carries no state
            try b.insertPlugin(channel: "Audio 2", at: 1, plugin: "Limiter", from: .channelStrip(path: path))
        }
        #expect(throws: LogicProjectData.Failure.self) {
            try b.insertPlugin(channel: "Audio 2", at: 1, plugin: "Chorus", from: .channelStrip(path: dir.appendingPathComponent("none.cst").path))
        }
        #expect(try OfflineProjectEditor.parse(["source": "/a.logicx", "destination": "/b.logicx", "edits": [
            ["field": "instrument", "channel": "Inst 1", "value": "Klopfgeist", "donor_cst": "/s.cst"]]]).operations
            == [.instrument(channel: "Inst 1", name: "Klopfgeist", donor: .channelStrip("/s.cst"))])
        #expect(throws: (any Error).self) {
            try OfflineProjectEditor.parse(["source": "/a.logicx", "destination": "/b.logicx", "edits": [
                ["field": "instrument", "channel": "Inst 1", "value": "Klopfgeist", "donor_cst": "/s.cst", "donor_project": "/d.logicx"]]])
        }
    }

    static let factoryStrip = "/Applications/Logic Pro.app/Contents/Resources/Default Patches/Init.patch/#Root.cst"

    /// Logic's factory strips hold v1-v4 slot records; a Logic 13 project writes v5, and a record is
    /// not legalised across class versions, so the factory Ultrabeat is refused, not converted.
    @Test("a factory channel strip of another class version is refused",
          .enabled(if: FileManager.default.fileExists(atPath: factoryStrip)))
    func factoryStripRefused() throws {
        var d = try LogicProjectData(bytes: Self.projectBytes())
        #expect(throws: LogicProjectData.Failure.self) {
            try d.setInstrument(channel: "Inst 1", instrument: "Ultrabeat", from: .channelStrip(path: Self.factoryStrip))
        }
    }

    @Test("a third-party slot is known by the AU component its embedded preset names")
    func auIdentity() throws {
        var p = [UInt8](repeating: 0, count: 200)
        p[4] = 1                                           // a plug-in slot
        p.replaceSubrange(120..<126, with: Array("Pro-MB".utf8))
        p.replaceSubrange(132..<136, with: Array("lFbF".utf8))      // maker FbFl, stored reversed
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>manufacturer</key><integer>1180845676</integer>\
        <key>subtype</key><integer>1179667810</integer><key>type</key><integer>1635083896</integer>\
        <key>name</key><string>Untitled</string></dict></plist>
        """
        p += Array(plist.utf8) + [UInt8](repeating: 0, count: 24)
        let want = P.AUComponent(type: "aufx", subtype: "FPMb", manufacturer: "FbFl")
        #expect(P.auComponent(p) == want)
        #expect(P.pluginIdentity(p) == .au(type: "aufx", subtype: "FPMb", manufacturer: "FbFl"))
        #expect(!P.headerOnly(p))
        #expect(!P.isInstrumentPlugin(p))
        #expect(P.fourcc(1) == "0x00000001")
        #expect(P.fourcc(0x6175_6D75) == "aumu")
        #expect(P.auComponent(Array(Self.donor("Chorus").raw[36...])) == nil)     // Logic's own: never an AU
        #expect(P.auComponent([UInt8](repeating: 0, count: 300)) == nil)
    }

    // MARK: - Logic-saved fixture, with logicxkit as the oracle (dev only)

    /// `LPM_LOGIC13_FIXTURE`: a Logic 13 `.logicx` with an `Audio N` channel of two or more plug-ins
    /// (the T1 save; T3 also exercises automation lanes). `LPM_LOGICXKIT_PYTHON`: a Python with logicxkit
    /// 6713ad3 installed. Nothing is masked: no fresh UUID is minted by these writes (a slot's
    /// instance id is SHA-256 of "owner:key" at the donor's measured offsets, in both), so the two
    /// files must be equal byte for byte.
    static var fixture: String? { Issue1906OfflineTracksEditTests.fixture }
    static let oracleSource = ProcessInfo.processInfo.environment["LPM_LOGICXKIT_PYTHON"]

    @Test("on a Logic 13 save, insert, replace and remove match logicxkit byte for byte",
          .enabled(if: fixture != nil && oracleSource != nil))
    func oracle() throws {
        try Issue1906OfflineTracksEditTests.eachFixture {
            let original = try OfflineProjectEditor.load(URL(fileURLWithPath: try #require(Self.fixture)))
            // a save with no audio channel of two plug-ins has nothing to compare; a channel that cannot be read fails
            guard let label = try original.channels().first(where: {
                try $0.label.hasPrefix("Audio ") && original.insertSlots($0.label).count >= 2
            })?.label else { return }
            let owner = try original.channel(label).owner
            var ours = original
            try ours.insertPlugin(channel: label, at: 2, plugin: "Chorus")
            try ours.replacePlugin(channel: label, at: 1, plugin: "Limiter")
            try ours.removePlugin(channel: label, at: 3)
            _ = try LogicProjectData(bytes: ours.bytes)

            let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
            defer { scratch.remove() }
            let input = dir.appendingPathComponent("in"), output = dir.appendingPathComponent("out")
            try Data(original.bytes).write(to: input)
            let script = """
            import sys
            from logicxkit.logic.services.mixer.add_plugin import add_plugin
            from logicxkit.logic.services.mixer.remove_plugin import remove_plugin
            from logicxkit.logic.services.mixer.mixer import channel_formats
            from logicxkit.logic.services.mixer.transplant import slot_class_version
            from logicxkit.logic.services.mixer.plugin_library import load_library
            from logicxkit.logic._add_plugin_cmd import _pick, _offsets
            from logicxkit.logic._plugin_settings import replace_slot
            from logicxkit.utils.data import data_dirs
            lib = data_dirs('donors'); donors = load_library(lib)
            d = open(sys.argv[1], 'rb').read(); o = int(sys.argv[3])
            def pick(name):
                return _pick(donors, name, channel_formats(d).get(o), slot_class_version(d))
            p = pick('Chorus'); d, _ = add_plugin(d, o, p.raw, at=2, id_offsets=_offsets(d, p, lib), type_id=p.type_id)
            p = pick('Limiter'); d, _ = replace_slot(d, o, 1, p, id_offsets=_offsets(d, p, lib))
            d, _ = remove_plugin(d, o, 3)
            open(sys.argv[2], 'wb').write(d)
            """
            let p = Process()
            p.executableURL = URL(fileURLWithPath: try #require(Self.oracleSource))
            p.arguments = ["-I", "-c", script, input.path, output.path, "\(owner)"]
            try p.run()
            p.waitUntilExit()
            try #require(p.terminationStatus == 0)
            #expect([UInt8](try Data(contentsOf: output)) == ours.bytes)
        }
    }

    /// The same oracle on a channel with plug-in automation (the T3 save: Inst 125's insert 5): an
    /// insert at 2 moves the lane down, a removal at 3 moves it back, removing its plug-in drops it.
    /// A fixture with no automated channel has nothing to check here.
    @Test("on a Logic 13 save, automation lanes follow the slots as logicxkit moves them",
          .enabled(if: fixture != nil && oracleSource != nil))
    func oracleLanes() throws {
        try Issue1906OfflineTracksEditTests.eachFixture {
            let original = try OfflineProjectEditor.load(URL(fileURLWithPath: try #require(Self.fixture)))
            guard let hit = original.channels().lazy.compactMap({ c -> (String, Int)? in
                guard let slots = try? original.insertSlots(c.label), slots.count >= 3, slots.count < 15,
                      let lane = (try? original.automatedInserts(c.label))?.last, lane >= 3 else { return nil }
                return (c.label, lane)
            }).first else { return }
            let (label, lane) = hit
            let owner = try original.channel(label).owner
            var ours = original
            try ours.insertPlugin(channel: label, at: 2, plugin: "Chorus")
            #expect(try ours.automatedInserts(label).last == lane + 1)
            try ours.removePlugin(channel: label, at: 3)
            #expect(try ours.automatedInserts(label).last == lane)
            try ours.removePlugin(channel: label, at: lane)
            #expect(try !ours.automatedInserts(label).contains(lane))
            _ = try LogicProjectData(bytes: ours.bytes)

            let (dir, scratch) = try Issue1906OfflineEditorTests.tempDir()
            defer { scratch.remove() }
            let input = dir.appendingPathComponent("in"), output = dir.appendingPathComponent("out")
            try Data(original.bytes).write(to: input)
            let script = """
            import sys
            from logicxkit.logic.services.mixer.add_plugin import add_plugin
            from logicxkit.logic.services.mixer.remove_plugin import remove_plugin
            from logicxkit.logic.services.mixer.mixer import channel_formats
            from logicxkit.logic.services.mixer.transplant import slot_class_version
            from logicxkit.logic.services.mixer.plugin_library import load_library
            from logicxkit.logic._add_plugin_cmd import _pick, _offsets
            from logicxkit.utils.data import data_dirs
            lib = data_dirs('donors'); donors = load_library(lib)
            d = open(sys.argv[1], 'rb').read(); o = int(sys.argv[3]); lane = int(sys.argv[4])
            p = _pick(donors, 'Chorus', channel_formats(d).get(o), slot_class_version(d))
            d, _ = add_plugin(d, o, p.raw, at=2, id_offsets=_offsets(d, p, lib), type_id=p.type_id)
            d, _ = remove_plugin(d, o, 3)
            d, _ = remove_plugin(d, o, lane)
            open(sys.argv[2], 'wb').write(d)
            """
            let p = Process()
            p.executableURL = URL(fileURLWithPath: try #require(Self.oracleSource))
            p.arguments = ["-I", "-c", script, input.path, output.path, "\(owner)", "\(lane)"]
            try p.run()
            p.waitUntilExit()
            try #require(p.terminationStatus == 0)
            #expect([UInt8](try Data(contentsOf: output)) == ours.bytes)
        }
    }
}

/// A Smart Controls archive record (owner 1, key 12) wrapping an NSKeyedArchiver-shaped plist with
/// two `MAPlugInParameterMapping`s (slot index 1 through a UID, slot index 0 inline, the second
/// shared by two knobs), and what logicxkit's `smart_controls.shift_mapping_slots(from_index=1,
/// by=1)`, `drop_mapping_slot(0)` and drop-then-shift(-1) return for it: generated with CPython
/// plistlib and logicxkit 6713ad3.
enum SmartControls {
    static let archive = "5543754105000000000000000000010000000c0000000000000000007e02000000000000000000000700010000000000000000005a02000062706c6973743030d40102030405063f425924617263686976657258246f626a656374735424746f70582476657273696f6e5f100f4e534b657965644172636869766572ac07081314151a28292d31373b55246e756c6cd3090a0b0c0d105624636c617373574e532e6b6579735a4e532e6f626a65637473800aa20e0f80028003a2111280048007556b6e6f623165006b006e00f600620032d2090b1617800ba2181980058008d7091b1c1d1e1f202122232425262754626c6f62566f6666736574526f6e5f1010706172616d65746572496e6465785f31557363616c6554736c6f74800942010213fffffffffffffffd091003233fe000000000000080061001d2090b2a2b800ba12c8008d3091e202e2f30800910051000d2323334355824636c61737365735a24636c6173736e616d65a235365f10184d41506c7567496e506172616d657465724d617070696e67584e534f626a656374d232333839a3393a365f10134e534d757461626c6544696374696f6e6172795c4e5344696374696f6e617279d232333c3da33d3e365e4e534d757461626c654172726179574e534172726179d1404154726f6f74800112000186a000080011001b002400290032004400510057005e0065006d0078007a007d007f0081008400860088008e0099009e00a000a300a500a700b600bb00c200c500d800de00e300e500e800f100f200f400fd00ff010101060108010a010c0113011501170119011e01270132013501500159015e016201780185018a018e019d01a501a801ad01af00000000000002010000000000000043000000000000000000000000000001b4eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
    static let shifted = "5543754105000000000000000000010000000c0000000000000000008302000000000000000000000700010000000000000000005f02000062706c6973743030d401020304050640435924617263686976657258246f626a656374735424746f70582476657273696f6e5f100f4e534b657965644172636869766572ad07081314151a28292d31373b3f55246e756c6cd3090a0b0c0d105624636c617373574e532e6b6579735a4e532e6f626a65637473800aa20e0f80028003a2111280048007556b6e6f623165006b006e00f600620032d2090b1617800ba2181980058008d7091b1c1d1e1f202122232425262754626c6f62566f6666736574526f6e5f1010706172616d65746572496e6465785f31557363616c6554736c6f74800942010213fffffffffffffffd091003233fe0000000000000800c1001d2090b2a2b800ba12c8008d3091e202e2f30800910051000d2323334355824636c61737365735a24636c6173736e616d65a235365f10184d41506c7567496e506172616d657465724d617070696e67584e534f626a656374d232333839a3393a365f10134e534d757461626c6544696374696f6e6172795c4e5344696374696f6e617279d232333c3da33d3e365e4e534d757461626c654172726179574e5341727261791002d1414254726f6f74800112000186a000080011001b002400290032004400520058005f0066006e0079007b007e00800082008500870089008f009a009f00a100a400a600a800b700bc00c300c600d900df00e400e600e900f200f300f500fe0100010201070109010b010d011401160118011a011f0128013301360151015a015f016301790186018b018f019e01a601a801ab01b001b200000000000002010000000000000044000000000000000000000000000001b7eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
    static let dropped = "5543754105000000000000000000010000000c0000000000000000005f02000000000000000000000700010000000000000000003b02000062706c6973743030d4010203040506393c5924617263686976657258246f626a656374735424746f70582476657273696f6e5f100f4e534b657965644172636869766572ac0708131415192728072b313555246e756c6cd3090a0b0c0d105624636c617373574e532e6b6579735a4e532e6f626a65637473800aa20e0f80028003a2111280048007556b6e6f623165006b006e00f600620032d2090b1617800ba1188005d7091a1b1c1d1e1f2021222324252654626c6f62566f6666736574526f6e5f1010706172616d65746572496e6465785f31557363616c6554736c6f74800942010213fffffffffffffffd091003233fe000000000000080061001d2090b292a800ba0d22c2d2e2f5824636c61737365735a24636c6173736e616d65a22f305f10184d41506c7567496e506172616d657465724d617070696e67584e534f626a656374d22c2d3233a33334305f10134e534d757461626c6544696374696f6e6172795c4e5344696374696f6e617279d22c2d3637a33738305e4e534d757461626c654172726179574e534172726179d13a3b54726f6f74800112000186a000080011001b002400290032004400510057005e0065006d0078007a007d007f0081008400860088008e0099009e00a000a200a400b300b800bf00c200d500db00e000e200e500ee00ef00f100fa00fc00fe010301050106010b0114011f0122013d0146014b014f016501720177017b018a01920195019a019c0000000000000201000000000000003d000000000000000000000000000001a1eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
    static let droppedShifted = "5543754105000000000000000000010000000c0000000000000000006402000000000000000000000700010000000000000000004002000062706c6973743030d40102030405063a3d5924617263686976657258246f626a656374735424746f70582476657273696f6e5f100f4e534b657965644172636869766572ad0708131415192728072b31353955246e756c6cd3090a0b0c0d105624636c617373574e532e6b6579735a4e532e6f626a65637473800aa20e0f80028003a2111280048007556b6e6f623165006b006e00f600620032d2090b1617800ba1188005d7091a1b1c1d1e1f2021222324252654626c6f62566f6666736574526f6e5f1010706172616d65746572496e6465785f31557363616c6554736c6f74800942010213fffffffffffffffd091003233fe0000000000000800c1001d2090b292a800ba0d22c2d2e2f5824636c61737365735a24636c6173736e616d65a22f305f10184d41506c7567496e506172616d657465724d617070696e67584e534f626a656374d22c2d3233a33334305f10134e534d757461626c6544696374696f6e6172795c4e5344696374696f6e617279d22c2d3637a33738305e4e534d757461626c654172726179574e5341727261791000d13b3c54726f6f74800112000186a000080011001b002400290032004400520058005f0066006e0079007b007e00800082008500870089008f009a009f00a100a300a500b400b900c000c300d600dc00e100e300e600ef00f000f200fb00fd00ff010401060107010c011501200123013e0147014c0150016601730178017c018b019301950198019d019f0000000000000201000000000000003e000000000000000000000000000001a4eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
}
