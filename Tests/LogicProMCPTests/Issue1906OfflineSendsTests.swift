import Foundation
import Testing
@testable import LogicProMCP

/// #1906 phase 3: adding and removing a send, and a send's mode and bypass, on the synthetic
/// Logic 13 stream of `Issue1906OfflineTracksEditTests` (Audio 1 sends to Bus 1, Bus 1 feeds
/// Aux 1, Bus 2 feeds no aux, 8 device inputs).
@Suite("Issue1906 offline send add, remove, mode and bypass")
struct Issue1906OfflineSendsTests {
    typealias Edit = Issue1906OfflineTracksEditTests
    typealias Base = Issue1906OfflineEditorTests

    /// The same project with Audio 1's channel record sized as Logic writes a version-7 one
    /// (201 + 4 x flag words, 3 words at +26), slot 0's flag set, so key flags are synced.
    static func flaggedProjectBytes() -> [UInt8] {
        var audio = Edit.channel("Audio 1", own: 1, dest: 551, input: 700, size: 201 + 4 * 3)
        audio[26] = 3
        LogicProjectData.put32(&audio, 132, 1)
        var body = Edit.record("nCuA", ver: 1, Edit.countRecord(inputs: 8))
        body += Edit.record("OCuA", owner: 1, ver: 7, audio)
        body += Edit.record("UCuA", owner: 1, key: 0, ver: 5, Edit.send(bus: 1, base: 7, dest: 583))
        body += Edit.record("OCuA", owner: 583, ver: 7, Edit.channel("Bus 1", own: 583, size: 201))
        body += Edit.record("OCuA", owner: 584, ver: 7, Edit.channel("Bus 2", own: 584, size: 201))
        body += Edit.record("OCuA", owner: 288, ver: 7, Edit.channel("Aux 1", own: 288, dest: 551, input: 583, size: 201))
        body += Edit.record("OCuA", owner: 551, ver: 7, Edit.channel("Output 1-2", own: 551, size: 201))
        var head = [UInt8](repeating: 0, count: 24)
        head.replaceSubrange(0..<4, with: LogicProjectData.signature)
        head[4] = UInt8(2514 & 0xFF); head[5] = UInt8(2514 >> 8)
        LogicProjectData.put32(&head, 0x10, body.count)
        return head + body
    }

    static func flags(_ d: LogicProjectData, owner: Int) -> [Int] {
        let r = d.records.first { $0.tag == "OCuA" && $0.owner == owner }!
        let n = LogicProjectData.u16(d.bytes, r.payload + 26)
        return (0..<n).map { LogicProjectData.u32(d.bytes, r.payload + 132 + 4 * $0) }
    }

    @Test("add then reparse: new send at key 1 right after key 0, class 68, flags 1,1,0, fresh instance UUID, level/mode/bypass")
    func addReparse() throws {
        // A second aux-fed bus so Audio 1 can take a second send.
        var bytes = Self.flaggedProjectBytes()
        bytes += Edit.record("OCuA", owner: 289, ver: 7, Edit.channel("Aux 2", own: 289, dest: 551, input: 584))
        LogicProjectData.put32(&bytes, 0x10, bytes.count - 24)
        let original = try LogicProjectData(bytes: bytes)
        var d = original
        let slot = try d.addSend("Audio 1", bus: 2, decibels: -6, mode: "pre fader", bypassed: true)
        #expect(slot == 2)

        let re = try LogicProjectData(bytes: d.bytes)
        #expect(re.bytes.count == original.bytes.count + 36 + 76)
        let sends = re.sends(owner: 1)
        #expect(sends.map(\.slot) == [0, 1])
        let new = try re.send("Audio 1", slot: 2)
        let old = try re.send("Audio 1", slot: 1)
        let i = try #require(re.records.firstIndex(of: new.record))
        #expect(re.records[i - 1] == old.record)
        #expect(new.record.key == 1 && new.record.owner == 1 && new.record.payloadSize == 76)
        let p = new.record.payload
        #expect(LogicProjectData.u32(re.bytes, p) == 68)
        #expect(LogicProjectData.u32(re.bytes, p + 4) == 1 << 16)
        #expect(new.bus == 2 && LogicProjectData.u16(re.bytes, p + 20) == 2 + 7)
        #expect(Array(re.bytes[(p + 60)..<(p + 76)]) == Edit.uuid(584))
        let instance = Array(re.bytes[(p + 44)..<(p + 60)])
        #expect(instance != Array(re.bytes[(old.record.payload + 44)..<(old.record.payload + 60)]))
        #expect(instance[6] >> 4 == 1 && instance[8] & 0xC0 == 0x80)          // version 1, RFC variant
        #expect(new.levelWord == (try LogicProjectData.sendLevelWord(decibels: -6)))
        #expect(re.bytes[p + 17] == UInt8(new.levelWord >> 24))
        #expect(re.sendMode(new) == "pre fader" && re.sendBypassed(new))
        #expect(Self.flags(re, owner: 1) == [1, 1, 0])
        // The old send and everything before the insert are as they were.
        #expect(Array(re.bytes[old.record.start..<old.record.end])
                == Array(original.bytes[original.records[2].start..<original.records[2].end]))
    }

    @Test("add with defaults takes the send Logic adds: -inf, post pan, not bypassed, no independent pan")
    func addDefaults() throws {
        var d = try LogicProjectData(bytes: Edit.projectBytes())
        let slot = try d.addSend("Inst 1", bus: 1)
        let re = try LogicProjectData(bytes: d.bytes)
        let s = try re.send("Inst 1", slot: slot)
        #expect(slot == 1 && s.bus == 1 && s.levelWord == 0 && re.bytes[s.record.payload + 17] == 0)
        #expect(re.sendMode(s) == "post pan" && !re.sendBypassed(s))
        #expect(re.bytes[s.record.payload + 22] & 4 == 0)
        // Inst 1 had no satellites: it goes right after its channel record.
        let i = try #require(re.records.firstIndex(of: s.record))
        #expect(re.records[i - 1].tag == "OCuA" && re.records[i - 1].owner == 295)
        #expect(LogicProjectData.u32(re.bytes, s.record.payload) == 68)
    }

    @Test("remove: the record leaves, its flag clears, other records unchanged")
    func remove() throws {
        let original = try LogicProjectData(bytes: Self.flaggedProjectBytes())
        var d = original
        try d.removeSend("Audio 1", slot: 1)
        let re = try LogicProjectData(bytes: d.bytes)
        #expect(re.sends(owner: 1).isEmpty)
        #expect(re.records.count == original.records.count - 1)
        #expect(Self.flags(re, owner: 1) == [0, 0, 0])
        let kept = original.records.filter { !($0.tag == "UCuA" && $0.owner == 1) }
        for (a, b) in zip(kept, re.records) where a.tag != "OCuA" || a.owner != 1 {
            #expect(Array(original.bytes[a.start..<a.end]) == Array(re.bytes[b.start..<b.end]))
        }
        #expect(throws: LogicProjectData.Failure.self) { try d.removeSend("Audio 1", slot: 1) }   // empty now
    }

    @Test("mode and bypass rewrite only their bytes")
    func modeAndBypass() throws {
        let original = try LogicProjectData(bytes: Edit.projectBytes())
        var d = original
        let p = try d.send("Audio 1", slot: 1).record.payload
        for mode in ["post fader", "pre fader", "post pan"] {
            try d.setSendMode("Audio 1", slot: 1, mode: mode)
            let re = try LogicProjectData(bytes: d.bytes)
            #expect(re.sendMode(try re.send("Audio 1", slot: 1)) == mode)
        }
        #expect(d.bytes[p + 16] == 1 && d.bytes[p + 18] == 0)
        try d.setSendBypass("Audio 1", slot: 1, bypassed: true)
        #expect(d.bytes[p + 19] == 1)
        var diff = zip(original.bytes, d.bytes).enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset)
        #expect(diff == [p + 16, p + 19] || diff == [p + 19])
        try d.setSendBypass("Audio 1", slot: 1, bypassed: false)
        diff = zip(original.bytes, d.bytes).enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset)
        #expect(diff.allSatisfy { $0 == p + 16 })
        #expect(throws: LogicProjectData.Failure.self) { try d.setSendMode("Audio 1", slot: 1, mode: "sideways") }
        #expect(throws: LogicProjectData.Failure.self) { try d.setSendBypass("Audio 1", slot: 2, bypassed: true) }
    }

    @Test("refusals: a fourth send, a missing bus, a bus without an aux, an unknown channel, an empty slot")
    func refusals() throws {
        var bytes = Edit.projectBytes()
        // Two more aux-fed buses so Audio 1 can fill all three slots.
        for (owner, bus, aux) in [(585, "Bus 3", "Aux 3"), (586, "Bus 4", "Aux 4")] {
            bytes += Edit.record("OCuA", owner: owner, ver: 7, Edit.channel(bus, own: owner))
            bytes += Edit.record("OCuA", owner: owner + 100, ver: 7, Edit.channel(aux, own: owner + 100, dest: 551, input: owner))
        }
        LogicProjectData.put32(&bytes, 0x10, bytes.count - 24)
        let original = try LogicProjectData(bytes: bytes)
        var d = original
        #expect(try d.addSend("Audio 1", bus: 3) == 2)
        #expect(try d.addSend("Audio 1", bus: 4) == 3)
        let full = d.bytes
        #expect(throws: LogicProjectData.Failure.self) { try d.addSend("Audio 1", bus: 1) }        // fourth
        #expect(d.bytes == full)

        var e = original
        #expect(throws: LogicProjectData.Failure.self) { try e.addSend("Inst 1", bus: 9) }         // no Bus 9
        #expect(throws: LogicProjectData.Failure.self) { try e.addSend("Inst 1", bus: 2) }         // Bus 2 feeds no aux
        #expect(throws: LogicProjectData.Failure.self) { try e.addSend("Audio 1", bus: 1) }        // already sends there
        #expect(throws: LogicProjectData.Failure.self) { try e.addSend("Nope 9", bus: 1) }         // unknown channel
        #expect(throws: LogicProjectData.Failure.self) { try e.addSend("Inst 1", bus: 0) }
        #expect(throws: LogicProjectData.Failure.self) { try e.addSend("Inst 1", bus: 1, mode: "sideways") }
        #expect(throws: LogicProjectData.Failure.self) { try e.addSend("Inst 1", bus: 1, decibels: 7) }
        #expect(throws: LogicProjectData.Failure.self) { try e.removeSend("Audio 1", slot: 2) }    // empty slot
        #expect(throws: LogicProjectData.Failure.self) { try e.removeSend("Audio 1", slot: 4) }
        #expect(throws: LogicProjectData.Failure.self) { try e.removeSend("Nope 9", slot: 1) }
        #expect(e.bytes == original.bytes)
    }

    @Test("on a Logic 13 save, add and remove match logicxkit byte for byte (the fresh instance UUID masked)",
          .enabled(if: Edit.fixture != nil && Edit.oracleSource != nil))
    func oracle() throws {
        try Issue1906OfflineTracksEditTests.eachFixture {
            let original = try OfflineProjectEditor.load(URL(fileURLWithPath: try #require(Edit.fixture)))
            let routed = original.routedChannels()
            let bus = try #require(routed.first { b in
                b.label.hasPrefix("Bus ") && b.own.contains { $0 != 0 }
                    && routed.contains { $0.label.hasPrefix("Aux ") && $0.inUse && $0.input == b.own }
            })
            let busNumber = try #require(Int(bus.label.dropFirst(4)))
            // A channel with no sends to add to, and one with sends to remove them all.
            let bare = try #require(original.channels().first {
                ($0.label.hasPrefix("Audio ") || $0.label.hasPrefix("Inst ")) && original.sends(owner: $0.owner).isEmpty
            })
            let sending = try #require(original.channels().first { !original.sends(owner: $0.owner).isEmpty })

            var added = original
            let slot = try added.addSend(bare.label, bus: busNumber, decibels: -6, mode: "pre fader", bypassed: true)
            var removed = original
            for s in original.sends(owner: sending.owner).map(\.slot).sorted(by: >) {
                try removed.removeSend(sending.label, slot: s + 1)
            }

            let (dir, scratch) = try Base.tempDir()
            defer { scratch.remove() }
            let input = dir.appendingPathComponent("in")
            let addOut = dir.appendingPathComponent("add"), removeOut = dir.appendingPathComponent("remove")
            try Data(original.bytes).write(to: input)
            let script = """
            import sys
            from logicxkit.logic.services.mixer.sends_write import add_send, remove_sends
            d = open(sys.argv[1], 'rb').read()
            a, _ = add_send(d, owner=int(sys.argv[4]), bus=int(sys.argv[5]), level_db=-6, mode='pre fader', bypass=True)
            open(sys.argv[2], 'wb').write(a)
            open(sys.argv[3], 'wb').write(remove_sends(d, owner=int(sys.argv[6])))
            """
            let p = Process()
            p.executableURL = URL(fileURLWithPath: try #require(Edit.oracleSource))
            p.arguments = ["-I", "-c", script, input.path, addOut.path, removeOut.path,
                           "\(bare.owner)", "\(busNumber)", "\(sending.owner)"]
            try p.run()
            p.waitUntilExit()
            try #require(p.terminationStatus == 0)

            var theirs = [UInt8](try Data(contentsOf: addOut))
            let new = try added.send(bare.label, slot: slot)
            let mask = (new.record.payload + 44)..<(new.record.payload + 60)
            try #require(theirs.count == added.bytes.count)
            theirs.replaceSubrange(mask, with: added.bytes[mask])
            #expect(theirs == added.bytes)
            #expect([UInt8](try Data(contentsOf: removeOut)) == removed.bytes)
        }
    }
}

extension Issue1906OfflineSendsTests {
    @Test("an existing return does not need a free-Aux inventory")
    func alreadyFedBus() throws {
        var project = try LogicProjectData(bytes: Self.flaggedProjectBytes())
        let bus = try #require(project.records.first(where: { project.isMixerRecord($0) && $0.owner == 583 }))
        let aux = try #require(project.records.first(where: { project.isMixerRecord($0) && $0.owner == 288 }))
        let id: [UInt8] = [238, 0, 0, 0, 0, 0, 128, 0, 128, 5, 0, 0, 0, 0, 0, 0]
        project.bytes.replaceSubrange((bus.end - 48)..<(bus.end - 32), with: id)
        project.bytes.replaceSubrange((aux.end - 16)..<aux.end, with: id)
        let original = project.bytes
        try project.prepareReturn(for: "Bus 1")
        #expect(project.bytes == original)
    }

    @Test("an incomplete bus placeholder never licenses an Aux or changes the source")
    func ambiguousReturn() throws {
        var project = try LogicProjectData(bytes: Self.flaggedProjectBytes())
        let bus = try #require(project.records.first(where: { project.isMixerRecord($0) && $0.owner == 584 }))
        let placeholder: [UInt8] = [238, 0, 0, 0, 0, 0, 128, 0, 128, 5, 0, 0, 0, 0, 0, 0]
        project.bytes.replaceSubrange((bus.end - 48)..<(bus.end - 32), with: placeholder)
        let original = project.bytes
        let ops: [OfflineProjectEditor.Operation] = [
            .sendBus(channel: "Audio 1", slot: 1, bus: 2),
            .sendAdd(channel: "Audio 1", bus: 2, decibels: nil, mode: nil, bypassed: nil),
            .output(channel: "Audio 1", destination: "Bus 2"),
        ]
        for op in ops {
            #expect(throws: LogicProjectData.Failure.self) { try op.apply(to: &project) }
            #expect(project.bytes == original)
        }
    }

    @Test("a restored last send cannot match an empty send list")
    func verifyLastRemoval() throws {
        let original = try LogicProjectData(bytes: Self.flaggedProjectBytes())
        var edited = original
        try edited.removeSend("Audio 1", slot: 1)
        let key = "sends:Audio 1#0"
        let expected = OfflineProjectEditor.resaveExpectation(after: OfflineProjectEditor.state(edited),
            requested: [:], touched: [key])
        #expect(expected[key] == "")
        #expect(OfflineProjectEditor.observe([key], in: original)[key] != expected[key])
    }

    private func twoSends(insert: Bool) throws -> LogicProjectData {
        var bytes = Self.flaggedProjectBytes()
        bytes += Edit.record("OCuA", owner: 289, ver: 7, Edit.channel("Aux 2", own: 289, input: 584, size: 201))
        bytes += Edit.record("OCuA", owner: 585, ver: 7, Edit.channel("Bus 3", own: 585, size: 201))
        bytes += Edit.record("OCuA", owner: 290, ver: 7, Edit.channel("Aux 3", own: 290, input: 585, size: 201))
        if insert { bytes += Edit.record("UCuA", owner: 1, key: 2, ver: 5, [UInt8](repeating: 7, count: 432)) }
        LogicProjectData.put32(&bytes, 0x10, bytes.count - 24)
        var d = try LogicProjectData(bytes: bytes)
        for r in d.records where d.isMixerRecord(r) {
            d.bytes[r.payload + 28] = 2
        }
        let count = try #require(d.records.first(where: { d.isChannelCountRecord($0) }))
        d.bytes[count.payload + 60] = 2
        try d.addSend("Audio 1", bus: 2)
        return d
    }

    @Test("Third send refuses a broken flag count even without inserts")
    func sendOnlyRebase() throws {
        var d = try twoSends(insert: false)
        let audio = try #require(d.records.first(where: { d.isMixerRecord($0) && $0.owner == 1 }))
        d.bytes[audio.payload + 26] = 1
        let prior = d.bytes
        #expect(throws: LogicProjectData.Failure.self) { try d.addSend("Audio 1", bus: 3) }
        #expect(d.bytes == prior)
    }

    @Test("third send moves the insert and count record together, a conflicting count refuses atomically")
    func thirdSend() throws {
        var d = try twoSends(insert: true)
        let count = try #require(d.records.first(where: { d.isChannelCountRecord($0) }))
        var bad = d
        bad.bytes[count.payload + 60] = 3
        let prior = bad.bytes
        #expect(throws: LogicProjectData.Failure.self) { try bad.addSend("Audio 1", bus: 3) }
        #expect(bad.bytes == prior)
        #expect(try d.addSend("Audio 1", bus: 3) == 3)
        #expect(d.bytes[count.payload + 60] == 4)
        let key = "send_layout"
        let layout = OfflineProjectEditor.observe([key], in: d)[key]
        let audio = try #require(d.records.first(where: { d.isMixerRecord($0) && $0.owner == 1 }))
        for at in [count.payload + 60, audio.payload + 28, audio.payload + 132] {
            var reverted = d
            reverted.bytes[at] ^= 1
            #expect(OfflineProjectEditor.observe([key], in: reverted)[key] != layout)
        }
        #expect(d.records.filter { $0.tag == "UCuA" }.map(\.key) == [0, 1, 2, 4])
        #expect(OfflineProjectEditor.sendPropertyKeys(d) == ["1": [0, 1, 2, 4]])
        #expect(Self.flags(d, owner: 1) == [1, 1, 1, 0, 1])
        #expect(d.records.filter { d.isMixerRecord($0) }.allSatisfy { d.bytes[$0.payload + 28] == 4 })
    }

    @Test("Rebase accepts Logic 13 peer property creation and padding, but no missing flags or second-save loss",
          arguments: ["Gain", "Klopfgeist"])
    func rebasePeerSave(_ plugin: String) async throws {
        typealias Editor = OfflineProjectEditor
        var project = try twoSends(insert: true)
        try project.addSend("Audio 1", bus: 3)
        let donor = Issue1906OfflinePluginsTests.donor(plugin)
        let slot = try OfflinePlugins.stamp(donor.raw, owner: 42, key: 4, fmt: nil, idOffsets: donor.idOffsets,
                                            typeID: donor.typeID, bypass: false, first: 4)
        func copy(_ count: Int, keys: [Int], flags: [Int]) -> [UInt8] {
            var row = Edit.channel(plugin == "Gain" ? "Audio 2" : "Inst 3", own: 42, size: 201 + count * 4)
            row[26] = UInt8(count)
            row[28] = 4
            for key in flags { row[132 + key * 4] = 1 }
            var bytes = project.bytes + Edit.record("OCuA", owner: 42, ver: 7, row) + slot
            for key in keys { bytes += Edit.record("UCuA", owner: 42, key: key, ver: 5, [UInt8](repeating: 0, count: 300)) }
            LogicProjectData.put32(&bytes, 16, bytes.count - 24)
            return bytes
        }
        let before = plugin == "Gain" ? copy(14, keys: [12, 13], flags: [4, 12, 13]) : copy(5, keys: [], flags: [4])
        let saved = copy(15, keys: [12, 13], flags: [4, 12, 13])
        let expected = Editor.observe(["send_layout"], in: try LogicProjectData(bytes: before))
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let target = try Base.makeProject(in: dir, bytes: before)
        let targetID = try Editor.itemID(target, directory: true)
        let logic = Base.FakeLogic()
        var verified: LogicProjectData?
        func save(_ bytes: [UInt8]) async -> String? {
            logic.resave = { _ in bytes }
            let result = await Editor.roundTrip(target: target, targetID: targetID, ops: [], expected: expected,
                                                session: logic.session(), verified: &verified)
            return result.failure
        }
        let missingKey = await save(copy(15, keys: [12], flags: [4, 12, 13]))
        let missingFlag = await save(copy(15, keys: [12, 13], flags: [4, 12]))
        #expect(missingKey != nil)
        #expect(missingFlag != nil)
        let first = await save(saved)
        #expect(first == nil)
        let lost = await save(copy(15, keys: [12], flags: [4, 12, 13]))
        #expect(lost != nil)
        let second = await save(saved)
        #expect(second == nil)
        let reverted = await save(before)
        #expect(reverted != nil)
    }

    @Test("the last send removed from a base-3 mixer lowers property keys and trims the channel flags")
    func lowerBase() throws {
        var bytes = Self.flaggedProjectBytes()
        bytes += Edit.record("UCuA", owner: 1, key: 1, ver: 5, Edit.send(bus: 2, base: 7, dest: 584, slot: 1))
        bytes += Edit.record("UCuA", owner: 1, key: 9, ver: 5, [UInt8](repeating: 7, count: 303))
        LogicProjectData.put32(&bytes, 0x10, bytes.count - 24)
        var d = try LogicProjectData(bytes: bytes)
        for r in d.records where d.isMixerRecord(r) { d.bytes[r.payload + 28] = 3 }
        let count = try #require(d.records.first(where: { d.isChannelCountRecord($0) }))
        d.bytes[count.payload + 60] = 3
        try d.removeSend("Audio 1", slot: 2)
        #expect(d.records.last?.key == 8)
        #expect(d.bytes[count.payload + 60] == 2)
        #expect(Self.flags(d, owner: 1) == [1, 0, 0, 0, 0, 0, 0, 0, 1])
    }

    @Test("An empty name moves the native object to +222 but keeps the fixed track header at +234")
    func emptySequenceNames() throws {
        for (size, offset) in [(297, 222), (345, 234), (310, 234)] {
            var project = Self.flaggedProjectBytes()
            var payload = [UInt8](repeating: 0, count: size)
            LogicProjectData.put16(&payload, offset, 88)
            var seq = Edit.record("qeSM", ver: 1, payload)
            LogicProjectData.put16(&seq, 10, 24)
            project += seq + Edit.record("qSvE", ver: 1, [UInt8](repeating: 0, count: 16))
            LogicProjectData.put32(&project, 0x10, project.count - 24)
            let data = try LogicProjectData(bytes: project)
            var table = [UInt8](repeating: 0, count: 80)
            table[16] = 88
            table[32] = 24
            if size == 310 {
                // A plausible object at the reference offset must not authorize an unknown layout.
                #expect(throws: LogicProjectData.Failure.self) {
                    try data.soundEntry(table, data.sequenceTriples(), 88)
                }
            } else {
                #expect(try data.soundEntry(table, data.sequenceTriples(), 88))
            }
        }
    }

    @Test("localized automation sequences retain the object link after the padded title")
    func localizedSequence() throws {
        var project = Self.flaggedProjectBytes()
        var payload = [UInt8](repeating: 0, count: 313)
        let name = Array("*오토메이션".utf8)
        payload[16] = UInt8(name.count)
        payload.replaceSubrange(18..<(18 + name.count), with: name)
        LogicProjectData.put16(&payload, 238, 88)
        var seq = Edit.record("qeSM", ver: 1, payload)
        LogicProjectData.put16(&seq, 10, 24)
        project += seq + Edit.record("qSvE", ver: 1, [UInt8](repeating: 0, count: 16))
        LogicProjectData.put32(&project, 0x10, project.count - 24)
        let parsed = try LogicProjectData(bytes: project)
        var table = [UInt8](repeating: 0, count: 80)
        table[16] = 88
        table[32] = 24
        #expect(try parsed.soundEntry(table, parsed.sequenceTriples(), 88))
        #expect(try !parsed.soundEntry(table, parsed.sequenceTriples(), 92))
    }

    // The v0.22.0 corpus directory, with its projects left in their original bundles.
    static let corpus = ProcessInfo.processInfo.environment["LPM_LOGICXKIT_CORPUS"]

    @Test("Logic's 13.x saves keep the Aux, sends, routing and Channel EQ", .enabled(if: corpus != nil))
    func savedPairs() throws {
        let root = URL(fileURLWithPath: try #require(Self.corpus))
        func load(_ name: String) throws -> LogicProjectData {
            let file = root.appendingPathComponent(name + ".logicx/Alternatives/000/ProjectData")
            return try LogicProjectData(bytes: Array(Data(contentsOf: file)))
        }
        typealias Op = OfflineProjectEditor.Operation
        let baseline = "tracks-two-audio-13-0"
        let cases: [(String, String, [Op])] = [
            (baseline, "send", [.sendAdd(channel: "Audio 1", bus: 1, decibels: nil, mode: nil, bypassed: nil)]),
            (baseline, "route-output", [.output(channel: "Audio 1", destination: "Bus 1")]),
            (baseline, "stack-summing", [.trackStack(name: "Drums", members: ["Audio 1", "Audio 2"], summing: true)]),
            ("send-two-eq-ours-13-0", "send-third", [.sendAdd(channel: "Audio 1", bus: 3, decibels: nil, mode: nil, bypassed: nil)]),
            ("send-03-second-send-13-0", "send-remove-fresh", [.sendRemove(channel: "Audio 1", slot: 2),
                                                                 .sendRemove(channel: "Audio 1", slot: 1)]),
        ]
        for (source, pair, ops) in cases {
            let original = try load(source)
            var project = original
            for op in ops { try op.apply(to: &project) }
            let want = try OfflineProjectEditor.requested(ops, from: original)
            if pair == "send-third" {
                #expect(want.values["plugins:Inst 1#0"] != nil)
                #expect(want.values["send_layout"] != nil)
                #expect(try project.channel("Aux 3").faderWord == 90 << 24)
                #expect(want.values["return_fader:Aux 3"] == "90")
            }
            let state = OfflineProjectEditor.state(project)
            let before = OfflineProjectEditor.state(original)
            #expect(Set(state.keys).union(before.keys).allSatisfy { state[$0] == before[$0] || want.touched.contains($0) })
            let expected = OfflineProjectEditor.resaveExpectation(after: state, requested: want.values, touched: want.touched)
            for suffix in ["-ours-13-0", "-ours-resave-13-0" + (["stack-summing", "send-third"].contains(pair) ? "-1" : "")] {
                let saved = try load(pair + suffix)
                let got = OfflineProjectEditor.observe(expected.keys, in: saved)
                let differences = expected.keys.filter({ expected[$0] != got[$0] }).sorted()
                // The reference writer left both fader fields silent on the added Aux.
                let rejected = pair == "send-third" ? ["ch:Aux 3#0", "return_fader:Aux 3"] : []
                #expect(differences == rejected, "\(pair) \(suffix) \(differences)")
                #expect(project.records.map(\.tag) == saved.records.map(\.tag))
                #expect(project.records.filter { $0.tag == "UCuA" }.map(\.key) == saved.records.filter { $0.tag == "UCuA" }.map(\.key))
            }
        }
        var rerouted = try load("send-ours-13-0")
        try Op.sendBus(channel: "Audio 1", slot: 1, bus: 2).apply(to: &rerouted)
        #expect(try rerouted.send("Audio 1", slot: 1).bus == 2)
        let aux = try rerouted.routedChannel("Aux 2")
        #expect(rerouted.routing(of: aux).input == "Bus 2")
        #expect(rerouted.routing(of: aux).output == "Output 1-2")
        var noFreeAux = try load("send-two-eq-ours-13-0")
        let route = Op.output(channel: "Audio 1", destination: "Bus 3")
        let wanted = try OfflineProjectEditor.requested([route], from: noFreeAux)
        try route.apply(to: &noFreeAux)
        let unity = try LogicProjectData(bytes: noFreeAux.bytes)
        let key = "return_fader:Aux 3"
        #expect(wanted.values[key] == "90")
        #expect(OfflineProjectEditor.observe([key], in: unity)[key] == "90")
        #expect(try unity.channel("Aux 3").faderWord == 90 << 24)
        let sequence = ["01-base", "02-audio", "03-instrument", "04-in-summing"]
        for (i, name) in sequence.enumerated() {
            let saved = try load("gone-t\(name)-13-0-1")
            if i > 0 {
                let prior = try load("gone-t" + sequence[i - 1] + "-13-0-1")
                var edited = prior
                let label = ["Audio 1", "Inst 2", "Audio 2"][i - 1]
                let operation = Op.trackDelete(channel: label)
                try operation.apply(to: &edited)
                let parsed = try LogicProjectData(bytes: edited.bytes)
                let want = try OfflineProjectEditor.requested([operation], from: prior)
                let expected = OfflineProjectEditor.resaveExpectation(after: OfflineProjectEditor.state(parsed),
                    requested: want.values, touched: want.touched)
                #expect(OfflineProjectEditor.observe(expected.keys, in: saved) == expected)
                #expect(OfflineProjectEditor.observe(expected.keys, in: prior) != expected)
                #expect(parsed.trackObjects().map(\.objectID) == saved.trackObjects().map(\.objectID))
                #expect(parsed.routedChannels().filter({ $0.label == label }) == saved.routedChannels().filter({ $0.label == label }))
            }
            let ids = saved.arrangeRows(try saved.arrangeRun()).map(\.objectID)
            #expect((i == 0) ? ids.contains(88) : !ids.contains(88))
            #expect((i < 2) ? ids.contains(100) : !ids.contains(100))
            #expect((i < 3) ? ids.contains(92) : !ids.contains(92))
            #expect(ids.contains(104) && ids.contains(96))
            let objects = saved.trackObjects().map(\.objectID)
            #expect((i == 0) ? objects.contains(88) : !objects.contains(88))
            #expect(objects.contains(100))
            #expect((i < 3) ? objects.contains(92) : !objects.contains(92))
        }
    }
}
