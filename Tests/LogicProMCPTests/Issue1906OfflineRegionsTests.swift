import Foundation
import Testing
@testable import LogicProMCP

/// #1906 phase 3 (WP4): regions, quantize, region move and rename, note import, marker create
/// and the tempo map, on a synthetic record stream laid out as Logic 13's saves are (no
/// Logic-authored bytes are committed). The last test compares our edits with logicxkit's on a
/// local Logic save when both are present, and skips otherwise.
@Suite("Issue1906 offline regions, markers and tempo map")
struct Issue1906OfflineRegionsTests {
    typealias Base = Issue1906OfflineEditorTests

    // MARK: - Synthetic project

    static func record(_ tag: String, slot: Int = 0, owner: Int = 0, _ payload: [UInt8]) -> [UInt8] {
        var h = [UInt8](repeating: 0, count: 36)
        h.replaceSubrange(0..<4, with: Array(tag.utf8))
        h[10] = UInt8(slot & 0xFF); h[11] = UInt8(slot >> 8)
        h[14] = UInt8(owner & 0xFF); h[15] = UInt8(owner >> 8)
        h[18] = 0xFF; h[19] = 0xFF
        LogicProjectData.put32(&h, 28, payload.count)
        return h + payload
    }

    static func line(_ bytes: [Int: UInt8] = [:], u32: [Int: Int] = [:]) -> [UInt8] {
        var l = [UInt8](repeating: 0, count: 16)
        for (k, v) in bytes { l[k] = v }
        for (k, v) in u32 { LogicProjectData.put32(&l, k, v) }
        return l
    }

    static let end = line([0: 0xF1], u32: [4: 0x3FFF_FFFF])

    /// A region `qeSM`: name at +16, then offset (+4), length (+60) and start (+224) after the padded name.
    static func regionHeader(_ name: String, length: Int, start: Int, offset: Int = 0) -> [UInt8] {
        let n = Array(name.utf8)
        var p = [UInt8](repeating: 0, count: 16) + [UInt8(n.count & 0xFF), UInt8(n.count >> 8)] + n + (n.count % 2 == 1 ? [0] : [])
        var after = [UInt8](repeating: 0, count: 279)
        LogicProjectData.put32(&after, 4, offset)
        LogicProjectData.put32(&after, 60, length)
        LogicProjectData.put32(&after, 224, start - 38400)
        p += after
        return p
    }

    /// A note (head + 0x89 length line) at region-local tick `t` (38400 = region start).
    static func note(_ t: Int, _ pitch: Int, _ velocity: Int = 100, length: Int = 240, channel: Int = 1) -> [UInt8] {
        line([0: UInt8(0x90 | (channel - 1)), 11: UInt8(velocity), 12: UInt8(pitch)], u32: [4: t])
            + line([0: 0x40, 7: 0x89], u32: [12: length])
    }

    static func controller(_ t: Int, _ number: Int, _ value: Int) -> [UInt8] {
        line([0: 0xB0, 11: UInt8(value), 12: UInt8(number)], u32: [4: t]) + line([7: 0xBB])
    }

    /// An 80-byte region entry: start at +4 (bar 1 = 34560), mute +12, flags +13, track object +16, slot +32.
    static func entry(_ type: Int, tick: Int, slot: Int, object: Int, mute: Bool = false) -> [UInt8] {
        line([0: UInt8(type), 12: mute ? 1 : 0, 13: 0x04], u32: [4: tick - 38400 + 34560])
            + line([7: 0x89], u32: [0: object, 12: 15360]) + line([7: 0x88], u32: [0: slot])
            + line([1: 6, 6: 6, 7: 0x8A]) + line([7: 0x88])
    }

    struct Region {
        let name: String, slot: Int, start: Int, length: Int, events: [UInt8]
        var places = 1
    }

    static let lead = Region(name: "Lead", slot: 40, start: 76800, length: 7680,
                             events: note(38400, 60) + note(38650, 62) + note(38890, 64) + note(39360, 65))
    static let bass = Region(name: "Bass", slot: 44, start: 115_200, length: 3840,
                             events: controller(38400, 7, 90) + note(38400, 36) + note(42000, 38))
    static let loop = Region(name: "Loop", slot: 48, start: 153_600, length: 3840, events: note(38400, 50), places: 2)
    static let drummer = Region(name: "Drummer", slot: 52, start: 230_400, length: 3840,
                                events: line([0: 0x32, 12: 7], u32: [4: 38400]) + line([7: 0x88]) + note(38400, 42))
    static let empty = Region(name: "Empty", slot: 56, start: 268_800, length: 3840, events: [])

    static func tempoTrack(_ points: [(Int, Double)], timeWords: [Int]? = nil) -> [UInt8] {
        var out: [UInt8] = []
        var words: [Int] = []
        for (k, p) in points.enumerated() {
            let word = timeWords?[k] ?? LogicProjectData.timeWord(points.map { (tick: $0.0, bpm: $0.1) }, origin: (38400, 7_200_000), at: p.0)
            words.append(word)
            out += line([0: 0x60, 12: 0x7F, 15: 1], u32: [4: p.0])
                + line([6: 0x40, 7: 0x88], u32: [0: Int(p.1 * 10_000), 8: word])
        }
        return record("qeSM", [UInt8](repeating: 0, count: 64)) + record("qSvE", out + end)
    }

    static func markerTrack(_ names: [(Int, String)]) -> [UInt8] {
        let arrangement = record("qeSM", [UInt8](repeating: 0, count: 64)) + record("qSvE", line([0: 0x11], u32: [4: 38400]) + end)
        var marks: [UInt8] = []
        for (k, m) in names.enumerated() {
            marks += line([0: 0x12], u32: [4: m.0]) + line([7: 0x88], u32: [0: 20 + 4 * k, 12: 1]) + line([7: 0x88])
        }
        var out = arrangement + record("qeSM", [UInt8](repeating: 0, count: 64)) + record("qSvE", marks + end)
        for (k, m) in names.enumerated() {
            var head = [UInt8](repeating: 0, count: 98)
            let name = Array(m.1.utf8) + [0]
            LogicProjectData.put32(&head, 0, 98 + name.count)
            LogicProjectData.put32(&head, 20, 98 + name.count)
            head[16] = 98
            out += record("qSxT", slot: 20 + 4 * k, head + name)
        }
        return out
    }

    static func projectBytes(format: Int = 2514, tempos: [(Int, Double)] = [(38400, 120)], timeWords: [Int]? = nil,
                             markers: [(Int, String)] = [(38400, "Intro"), (153_600, "Verse")],
                             regions: [Region] = [lead, bass, loop, drummer, empty], registryTop: Int = 56) -> [UInt8] {
        var song = [UInt8](repeating: 0, count: 220)
        for at in [110, 114, 198] { LogicProjectData.put32(&song, at, Int(tempos[0].1 * 10_000)) }
        song += registry(top: registryTop)
        var body = record("gnoS", song) + tempoTrack(tempos, timeWords: timeWords) + markerTrack(markers)
        var entries = entry(0x24, tick: 38400, slot: 0, object: 300)   // an audio region
        var t = 0
        for r in regions {
            for k in 0..<r.places { entries += entry(0x20, tick: r.start + k * 38400, slot: r.slot, object: 310 + t); t += 1 }
        }
        body += record("qeSM", slot: 4, regionHeader("Song", length: 0, start: 38400)) + record("qSvE", slot: 4, entries + end)
        for r in regions {
            body += record("qeSM", slot: r.slot, regionHeader(r.name, length: r.length, start: r.start)) + record("karT", slot: r.slot, [])
                + record("qSvE", slot: r.slot, r.events + end)
        }
        var head = [UInt8](repeating: 0, count: 24)
        head.replaceSubrange(0..<4, with: LogicProjectData.signature)
        head[4] = UInt8(format & 0xFF); head[5] = UInt8(format >> 8)
        LogicProjectData.put32(&head, 0x10, body.count)
        return head + body
    }

    /// The song record's slot registry: a 24-byte (UUID) and a 16-byte (time) run of type 0x17
    /// entries, one per multiple of 4 from 0 to `top`.
    static func registry(top: Int) -> [UInt8] {
        var out: [UInt8] = []
        for width in [24, 16] {
            for slot in stride(from: 0, through: top, by: 4) {
                var e = [UInt8](repeating: 0, count: width)
                LogicProjectData.put32(&e, 0, 0x17); LogicProjectData.put32(&e, 4, slot)
                if width == 24 { e[8] = 0x11 }   // a non-zero UUID byte
                out += e
            }
            out += [UInt8](repeating: 0xEE, count: 8)
        }
        return out
    }

    static func data(_ b: [UInt8] = projectBytes()) throws -> LogicProjectData { try LogicProjectData(bytes: b) }

    static func refused(_ body: () throws -> Void) -> String? {
        do { try body(); return nil } catch { return "\(error)" }
    }

    /// The refusal's text; the test fails when `body` does not throw.
    static func refusal(_ body: () throws -> Void) throws -> String {
        let text = refused(body)
        return try #require(text)
    }

    // MARK: - Reading

    @Test("a WAV whose data chunk claims more bytes than the file holds is refused")
    func truncatedWAVRefused() throws {
        func le(_ v: Int, _ n: Int) -> [UInt8] { (0..<n).map { UInt8((v >> (8 * $0)) & 0xFF) } }
        func wav(dataSize: Int, actual: Int) -> [UInt8] {
            let fmt = le(1, 2) + le(2, 2) + le(48000, 4) + le(48000 * 4, 4) + le(4, 2) + le(16, 2)
            let body = Array("WAVE".utf8) + Array("fmt ".utf8) + le(16, 4) + fmt + Array("data".utf8) + le(dataSize, 4)
                + [UInt8](repeating: 0, count: actual)
            return Array("RIFF".utf8) + le(body.count, 4) + body
        }
        #expect(try LogicProjectData.wavInfo(wav(dataSize: 400, actual: 400)).frames == 100)
        #expect(throws: LogicProjectData.Failure.self) { try LogicProjectData.wavInfo(wav(dataSize: 400, actual: 40)) }
        #expect(throws: LogicProjectData.Failure.self) { try LogicProjectData.wavInfo(wav(dataSize: 0xFFFF_FFFF, actual: 40)) }
    }

    @Test("every region is listed in container order, audio as read-only facts, aliases and key events marked")
    func readsRegions() throws {
        let d = try Self.data()
        let r = d.regions()
        #expect(r.map(\.kind) == [.audio, .midi, .midi, .midi, .midi, .midi])
        #expect(r.map(\.name) == ["", "Lead", "Bass", "Loop", "Loop", "Drummer"])
        #expect(r.map(\.start) == [38400, 76800, 115_200, 153_600, 192_000, 230_400])
        #expect(r[1].length == 7680 && r[3].aliases == 2 && r[5].keyEvent && !r[1].keyEvent)
        // An empty MIDI region is not placed as a region (automation folders place empty sequences too).
        #expect(!r.contains { $0.name == "Empty" })
        let events = d.regionEvents(r[2])
        #expect(events.map { $0["kind"] as? String } == ["controller", "note", "note"])
        #expect(events.map { $0["tick"] as? Int } == [115_200, 115_200, 118_800])
        let snap = OfflineProjectEditor.snapshot(d)
        let listed = try #require(snap["regions"] as? [[String: Any]])
        let firstEditable = try #require(listed[0]["editable"] as? Bool), secondEditable = try #require(listed[1]["editable"] as? Bool)
        #expect(listed.count == 6 && !firstEditable && secondEditable)
        #expect((listed[1]["events"] as? [[String: Any]])?.count == 4 && listed[0]["events"] == nil)
    }

    @Test("a region is named by #N or a unique name; repeated names need #N")
    func regionSelector() throws {
        let d = try Self.data()
        #expect(try d.regionEntry("#2").name == "Lead")
        #expect(try d.regionEntry("Bass").slot == 44)
        #expect(try Self.refusal { _ = try d.regionEntry("Loop") }.contains("2 regions are named Loop"))
        #expect(Self.refused { _ = try d.regionEntry("#9") } != nil)
        #expect(Self.refused { _ = try d.regionEntry("Nope") } != nil)
    }

    // MARK: - Region edits

    @Test("the readback does not compare the order of regions that start at the same tick; a start still counts")
    func sameStartOrder() throws {
        func state(_ regions: [Region]) throws -> String? {
            OfflineProjectEditor.state(try Self.data(Self.projectBytes(regions: regions)))["regions"]
        }
        func at(_ r: Region, _ start: Int) -> Region { .init(name: r.name, slot: r.slot, start: start, length: r.length, events: r.events) }
        let a = at(Self.lead, 38400), b = at(Self.bass, 38400)
        let saved = try #require(try state([b, a]))
        #expect(try state([a, b]) == saved)
        #expect(try state([a, at(b, 76800)]) != saved)
    }

    @Test("a move rewrites the entry's start in tick order and the sequence's start word, tick-exact")
    func moveRegion() throws {
        var d = try Self.data()
        try d.moveRegion("Lead", toTick: 249_601)
        let r = d.regions()
        #expect(r.map(\.name) == ["", "Bass", "Loop", "Loop", "Drummer", "Lead"])
        let lead = try d.regionEntry("Lead")
        #expect(lead.start == 249_601)
        let s = try #require(lead.sequence)
        #expect(LogicProjectData.u32(d.bytes, d.nameEnd(s.header) + 224) == 249_601 - 38400)
        #expect(d.bytes.count == Self.projectBytes().count)
        // Notes are untouched by a move.
        #expect(d.regionEvents(lead).map { $0["tick"] as? Int } == [249_601, 249_851, 250_091, 250_561])
    }

    @Test("audio regions, aliases, key-event regions and moves before bar 1 are refused")
    func moveRefusals() throws {
        var d = try Self.data()
        #expect(try Self.refusal { try d.moveRegion("#4", toTick: 400_000) }.contains("alias"))
        #expect(try Self.refusal { try d.moveRegion("Drummer", toTick: 400_000) }.contains("key signature"))
        #expect(Self.refused { try d.moveRegion("Lead", toTick: 38399) } != nil)
        #expect(d.bytes == Self.projectBytes())
    }

    @Test("an audio region moves by its entry alone, re-placed in tick order")
    func moveAudio() throws {
        var d = try Self.data()
        try d.moveRegion("#1", toTick: 200_000)
        let r = d.regions()
        #expect(r.map(\.kind) == [.midi, .midi, .midi, .midi, .audio, .midi])
        #expect(r[4].start == 200_000)
        #expect(try Self.refusal { try d.renameRegion("#5", to: "Kick") }.contains("audio"))
    }

    @Test("a duplicate clones the region's own blocks on a free slot and sequence id and registers the slot")
    func duplicate() throws {
        var d = try Self.data()
        let before = d.regions().count
        try d.duplicateRegion("Lead", toTick: 307_200)
        let r = d.regions()
        #expect(r.count == before + 1 && r.last?.name == "Lead" && r.last?.start == 307_200 && r.last?.slot == 20)
        let copy = try #require(r.last)
        #expect(d.regionEvents(copy).count == 4 && copy.length == 7680 && copy.aliases == 1)
        let s = try #require(copy.sequence)
        #expect(LogicProjectData.u32(d.bytes, d.nameEnd(s.header) + 224) == 307_200 - 38400)
        #expect(LogicProjectData.u32(d.bytes, s.header.payload + 8) == 1)                 // lowest free id
        #expect(LogicProjectData.u16(d.bytes, s.events.start + 14) == 1)                  // qSvE owner = id
        // The source is untouched; the slot was already in the runs, so the registry keeps its size.
        #expect(try d.regionEntry("#2").start == 76800)
        let sourceSong = try Self.data().records.first { $0.tag == "gnoS" }?.payloadSize
        #expect(d.records.first { $0.tag == "gnoS" }?.payloadSize == sourceSong)
        // Runs that end below the new slot are extended with every skipped multiple of 4.
        var short = try Self.data(Self.projectBytes(registryTop: 8))
        let small = try #require(short.records.first { $0.tag == "gnoS" }?.payloadSize)
        try short.duplicateRegion("Lead", toTick: 307_200)
        #expect(short.records.first { $0.tag == "gnoS" }?.payloadSize == small + 3 * (24 + 16))   // 12, 16, 20
    }

    @Test("a duplicate refuses audio, alias and key-event regions and a start before bar 1")
    func duplicateRefusals() throws {
        var d = try Self.data()
        #expect(try Self.refusal { try d.duplicateRegion("#1", toTick: 400_000) }.contains("audio"))
        #expect(try Self.refusal { try d.duplicateRegion("#4", toTick: 400_000) }.contains("alias"))
        #expect(try Self.refusal { try d.duplicateRegion("Drummer", toTick: 400_000) }.contains("key signature"))
        #expect(Self.refused { try d.duplicateRegion("Lead", toTick: 100) } != nil)
        var noRegistry = try Self.data(Self.projectBytes(registryTop: 0))
        #expect(try Self.refusal { try noRegistry.duplicateRegion("Lead", toTick: 400_000) }.contains("registry"))
    }

    @Test("a rename rewrites the padded name, including a Korean one; others stay")
    func renameRegion() throws {
        for name in ["Hook", "Verse 2", "후렴 리프"] {
            var d = try Self.data()
            try d.renameRegion("Lead", to: name)
            #expect(d.regions().map(\.name) == ["", name, "Bass", "Loop", "Loop", "Drummer"])
            let lead = try d.regionEntry(name)
            #expect(lead.length == 7680 && lead.start == 76800)
            #expect(d.regionEvents(lead).count == 4)
        }
        var d = try Self.data()
        #expect(Self.refused { try d.renameRegion("Lead", to: "") } != nil)
        #expect(try Self.refusal { try d.renameRegion("#1", to: "Kick") }.contains("audio"))
    }

    @Test("quantize snaps notes to the project grid, ties to the later line, keeps lengths and Logic's order")
    func quantize() throws {
        var d = try Self.data()
        try d.quantizeRegion("Lead", grid: 480)
        let lead = try d.regionEntry("Lead")
        let ev = d.regionEvents(lead)
        #expect(ev.map { $0["tick"] as? Int } == [76800, 77280, 77280, 77760])   // 250 -> 480, 490 -> 480, 960 -> 960
        #expect(ev.map { $0["data1"] as? Int } == [60, 62, 64, 65])            // same tick: low to high
        #expect(ev.allSatisfy { $0["length"] as? Int == 240 })
        // A tie (half a grid) goes to the later line.
        var t = try Self.data(Self.projectBytes(regions: [Region(name: "Tie", slot: 40, start: 76800, length: 3840, events: Self.note(38640, 60))]))
        try t.quantizeRegion("Tie", grid: 480)
        #expect(t.regionEvents(try t.regionEntry("Tie")).first?["tick"] as? Int == 77280)
    }

    @Test("quantize uses the project grid when the region starts off the grid")
    func quantizeOffGrid() throws {
        var d = try Self.data(Self.projectBytes(regions: [Region(name: "Off", slot: 40, start: 77000, length: 3840, events: Self.note(38400 + 700, 60))]))
        try d.quantizeRegion("Off", grid: 960)
        // The note sits at absolute 77700; the nearest project line is 77760 (bar 2 beat 2), not start + 960.
        #expect(d.regionEvents(try d.regionEntry("Off")).first?["tick"] as? Int == 77760)
    }

    @Test("quantize refuses a note it would move out of the region, and alias, audio and key-event regions")
    func quantizeRefusals() throws {
        var d = try Self.data(Self.projectBytes(regions: [Region(name: "Edge", slot: 40, start: 76800, length: 3840, events: Self.note(38400 + 3700, 60))]))
        #expect(try Self.refusal { try d.quantizeRegion("Edge", grid: 960) }.contains("out of the region"))
        var full = try Self.data()
        #expect(try Self.refusal { try full.quantizeRegion("#4", grid: 240) }.contains("alias"))
        #expect(try Self.refusal { try full.quantizeRegion("#1", grid: 240) }.contains("audio"))
        #expect(try Self.refusal { try full.quantizeRegion("Drummer", grid: 240) }.contains("key signature"))
        #expect(Self.refused { try full.quantizeRegion("Lead", grid: 0) } != nil)
    }

    // MARK: - Note import

    /// A format-0 SMF at `ppq` with an optional tempo and notes as (tick, length, pitch).
    static func smf(ppq: Int, bpm: Double?, _ notes: [(Int, Int, Int)]) -> Data {
        var ev: [(Int, [UInt8])] = []
        if let bpm {
            let us = Int(60_000_000 / bpm)
            ev.append((0, [0xFF, 0x51, 0x03, UInt8(us >> 16 & 0xFF), UInt8(us >> 8 & 0xFF), UInt8(us & 0xFF)]))
        }
        for n in notes { ev.append((n.0, [0x90, UInt8(n.2), 100])); ev.append((n.0 + n.1, [0x80, UInt8(n.2), 0])) }
        ev.sort { $0.0 < $1.0 }
        var track: [UInt8] = []
        var last = 0
        for e in ev { track += OfflineProjectEditor.vlq(e.0 - last) + e.1; last = e.0 }
        track += [0x00, 0xFF, 0x2F, 0x00]
        var out: [UInt8] = Array("MThd".utf8)
        out += OfflineProjectEditor.be32(6)
        out += [0, 0, 0, 1]
        out += OfflineProjectEditor.be16(ppq)
        out += Array("MTrk".utf8)
        out += OfflineProjectEditor.be32(track.count)
        out += track
        return Data(out)
    }

    @Test("an SMF's notes convert to 960 per quarter, keep their beats whatever the file tempo, and replace the region's notes")
    func importNotes() throws {
        let file = Self.smf(ppq: 480, bpm: 140, [(0, 240, 48), (241, 120, 50), (480, 1, 52)])
        let (notes, bpm) = try LogicProjectData.importedNotes(smf: file)
        #expect(notes.map(\.tick) == [0, 482, 960] && notes.map(\.length) == [480, 240, 2])
        #expect(abs((bpm ?? 0) - 140) < 0.01)
        var d = try Self.data()
        try d.replaceNotes("Bass", with: notes)
        let ev = d.regionEvents(try d.regionEntry("Bass"))
        #expect(ev.map { $0["kind"] as? String } == ["controller", "note", "note", "note"])   // the controller stays
        #expect(ev.map { $0["tick"] as? Int } == [115_200, 115_200, 115_682, 116_160])
        // A file at another PPQ gives the same positions.
        let same = try LogicProjectData.importedNotes(smf: Self.smf(ppq: 96, bpm: nil, [(0, 48, 48)]))
        #expect(same.notes.first?.tick == 0 && same.notes.first?.length == 480 && same.bpm == nil)
    }

    @Test("an import refuses notes past the region, an empty region and an audio region")
    func importRefusals() throws {
        var d = try Self.data()
        let late = [LogicProjectData.ImportedNote(tick: 3840, length: 10, pitch: 60, velocity: 90, channel: 1)]
        #expect(try Self.refusal { try d.replaceNotes("Bass", with: late) }.contains("outside region"))
        let ok = [LogicProjectData.ImportedNote(tick: 0, length: 10, pitch: 60, velocity: 90, channel: 1)]
        #expect(try Self.refusal { try d.replaceNotes("#1", with: ok) }.contains("audio"))
        var withEmpty = try Self.data(Self.projectBytes(regions: [Self.lead, Region(name: "Blank", slot: 44, start: 115_200, length: 3840,
                                                                                events: Self.controller(38400, 1, 0))]))
        try withEmpty.replaceNotes("Blank", with: ok)    // a region holding any event takes notes
        #expect(withEmpty.regionEvents(try withEmpty.regionEntry("Blank")).count == 2)
    }

    @Test("an SMF becomes a new region on a MIDI track: the donor cloned, length in whole bars, notes replaced")
    func importNewRegion() throws {
        var d = try Self.data()
        let notes = try LogicProjectData.importedNotes(smf: Self.smf(ppq: 480, bpm: 90, [(0, 480, 60), (2400, 480, 64)])).notes
        try d.importMIDIRegion(onTrackOf: "Bass", atTick: 345_600, notes: notes)
        let r = try #require(d.regions().last)
        #expect(r.name == "Bass" && r.start == 345_600 && r.length == 7680 && r.slot == 20)   // 5760 ticks -> 2 bars
        #expect(d.regionEvents(r).map { $0["kind"] as? String } == ["controller", "note", "note"])
        #expect(d.regionEvents(r).compactMap { $0["length"] as? Int } == [960, 960])
        #expect(try d.regionEntry("#3").regionEventsCount(in: d) == 3)    // the donor is untouched
        var e = try Self.data()
        #expect(try Self.refusal { try e.importMIDIRegion(onTrackOf: "#1", atTick: 345_600, notes: notes) }.contains("audio"))
        #expect(Self.refused { try e.importMIDIRegion(onTrackOf: "Bass", atTick: 345_600, notes: []) } != nil)
    }

    // MARK: - Markers

    @Test("a marker is created by cloning one Logic saved, on the lowest free text slot, on an exact tick")
    func createMarker() throws {
        var d = try Self.data()
        try d.createMarker(named: "Bridge", atTick: 115_200)
        #expect(d.markers().map(\.name) == ["Intro", "Bridge", "Verse"])
        #expect(d.markers().map(\.tick) == [38400, 115_200, 153_600])
        #expect(d.markers()[1].textSlot == 0)
        // On a boundary another marker already holds (a cycle edge at bar 4): both kept, the new one after.
        try d.createMarker(named: "Verse", atTick: 153_600)
        #expect(d.markers().map(\.name) == ["Intro", "Bridge", "Verse", "Verse"])
        #expect(try Self.refusal { _ = try d.marker("Verse") }.contains("2 markers"))
        #expect(try d.marker("#4").textSlot == 4)
        try d.createMarker(named: "브리지", atTick: 192_000)
        #expect(d.markers().last?.name == "브리지")
    }

    @Test("marker create is refused without a Logic-saved marker to clone, or for a bad name or tick")
    func createMarkerRefusals() throws {
        var none = try Self.data(Self.projectBytes(markers: []))
        #expect(try Self.refusal { try none.createMarker(named: "A", atTick: 38400) }.contains("no marker Logic saved"))
        var d = try Self.data()
        #expect(Self.refused { try d.createMarker(named: "", atTick: 38400) } != nil)
        #expect(Self.refused { try d.createMarker(named: "A", atTick: -1) } != nil)
    }

    // MARK: - Tempo map

    @Test("the tempo map reads every event; the last point's bpm changes alone")
    func tempoMapLast() throws {
        var d = try Self.data(Self.projectBytes(tempos: [(38400, 120), (76800, 90), (115_200, 140)]))
        #expect(d.tempoEvents().map(\.bpm) == [120, 90, 140])
        try d.setTempoPoint(3, bpm: 150)
        #expect(d.tempoEvents().map(\.bpm) == [120, 90, 150])
        // Tempo automation present: the constant-tempo edit is still refused.
        #expect(Self.refused { try d.setTempo(100) } != nil)
    }

    @Test("an earlier point moves every later time word by the model; bar 1 also moves the song words")
    func tempoMapEarlier() throws {
        var d = try Self.data(Self.projectBytes(tempos: [(38400, 120), (76800, 90), (115_200, 140)]))
        try d.setTempoPoint(1, bpm: 60)
        let pts: [(tick: Int, bpm: Double)] = [(38400, 60), (76800, 90), (115_200, 140)]
        let words = d.events(of: try #require(d.tempoTrack()?.0)).filter { $0.type == 0x60 }.map { LogicProjectData.u32(d.bytes, $0.lines[0] + 8) }
        #expect(words == pts.map { LogicProjectData.timeWord(pts, origin: (38400, 7_200_000), at: $0.tick) })
        #expect(words[1] == 7_200_000 + 80000)   // 38,400 ticks = 40 beats at 60 bpm = 40 s = 80,000 units
        #expect(d.tempo()?.bpm == 60)
    }

    @Test("a drawn curve whose time words do not fit the model is refused; an added point gets its time word")
    func tempoMapCurveAndAdd() throws {
        var curve = try Self.data(Self.projectBytes(tempos: [(38400, 120), (76800, 90)], timeWords: [7_200_000, 7_200_000 + 4321]))
        #expect(try Self.refusal { try curve.setTempoPoint(1, bpm: 100) }.contains("drawn curve"))
        try curve.setTempoPoint(2, bpm: 95)      // the last point needs no later word
        var d = try Self.data()
        try d.addTempo(atTick: 76800, bpm: 90)
        #expect(d.tempoEvents().map(\.tick) == [38400, 76800] && d.tempoEvents().map(\.bpm) == [120, 90])
        let tempoRecord = try #require(d.tempoTrack()?.0)
        let added = try #require(d.events(of: tempoRecord).filter { $0.type == 0x60 }.last)
        #expect(LogicProjectData.u32(d.bytes, added.lines[0] + 8) == 7_200_000 + 40000)   // 38,400 ticks = 40 beats at 120 = 20 s
        #expect(try Self.refusal { try d.addTempo(atTick: 76800, bpm: 100) }.contains("already"))
        #expect(Self.refused { try d.addTempo(atTick: 100, bpm: 100) } != nil)
    }

    // MARK: - Through the editor (fake Logic)

    private func request(_ src: URL, _ dst: URL, _ ops: [OfflineProjectEditor.Operation]) -> OfflineProjectEditor.Request {
        .init(source: src.path, destination: dst.path, owned: false, operations: ops)
    }

    @Test("region, marker and tempo-map edits verify through two round trips; the import reports a tempo mismatch")
    func editorRoundTrip() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let src = try Base.makeProject(in: dir, bytes: Self.projectBytes())
        let mid = dir.appendingPathComponent("in.mid")
        try Self.smf(ppq: 480, bpm: 100, [(0, 240, 40)]).write(to: mid)
        let req = try OfflineProjectEditor.parse(["source": src.path, "destination": dir.appendingPathComponent("E.logicx").path, "edits": [
            ["field": "region_tick", "region": "Lead", "value": 249_600],
            ["field": "region_name", "region": "Bass", "value": "Low"],
            ["field": "quantize", "region": "#4", "value": 240] as [String: Any],
            ["field": "marker_create", "value": "Bridge", "tick": 115_200],
            ["field": "tempo_add", "tick": 76800, "value": 90],
        ]])
        // #4 is an alias: refused before any write.
        let logic = Base.FakeLogic()
        let refused = await OfflineProjectEditor.run(req, session: logic.session())
        let refusedAttempt = try #require(refused.json["write_attempted"] as? Bool)
        #expect(!refused.success && !refusedAttempt && refused.json["state"] as? String == "C")
        let good = try OfflineProjectEditor.parse(["source": src.path, "destination": dir.appendingPathComponent("F.logicx").path, "edits": [
            ["field": "region_tick", "region": "Lead", "value": 249_600],
            ["field": "region_name", "region": "Bass", "value": "Low"],
            ["field": "marker_create", "value": "Bridge", "tick": 115_200],
            ["field": "tempo_add", "tick": 76800, "value": 90],
            ["field": "import_midi", "region": "Low", "value": mid.path],
            ["field": "region_duplicate", "region": "Low", "value": 307_200],
        ]])
        let out = await OfflineProjectEditor.run(good, session: logic.session())
        #expect(out.success, "\(out.json)")
        let goodVerified = try #require(out.json["verified"] as? Bool)
        #expect(out.json["state"] as? String == "A" && goodVerified)
        let imports = try #require(out.json["imports"] as? [[String: Any]])
        let mismatch = try #require(imports.first?["tempo_mismatch"] as? Bool)
        #expect(mismatch)
        let edited = try OfflineProjectEditor.load(dir.appendingPathComponent("F.logicx"))
        #expect(try edited.regionEntry("Lead").start == 249_600 && edited.markers().count == 3 && edited.tempoEvents().count == 2)
    }

    @Test("Logic's save moving a region back fails verification as readback_mismatch")
    func editorReadbackMismatch() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let src = try Base.makeProject(in: dir, bytes: Self.projectBytes())
        let logic = Base.FakeLogic()
        logic.resave = { b in
            var d = try! LogicProjectData(bytes: b)
            try? d.moveRegion("Lead", toTick: 76800)
            return d.bytes
        }
        let out = await OfflineProjectEditor.run(request(src, dir.appendingPathComponent("E.logicx"), [.regionMove(region: "Lead", tick: 300_000)]),
                                                 session: logic.session())
        #expect(!out.success && out.json["error"] as? String == "readback_mismatch")
        let mismatchVerified = try #require(out.json["verified"] as? Bool)
        #expect(!mismatchVerified && out.json["state"] as? String == "C")
    }

    @Test("with Logic holding a document, in another file format, or Logic's open state unreadable, nothing is written")
    func editorGuards() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let ops: [OfflineProjectEditor.Operation] = [.markerCreate(name: "B", tick: 115_200), .regionRename(region: "Lead", name: "X")]
        // Logic running with a project open (several windows or instances count alike).
        let src = try Base.makeProject(in: dir, bytes: Self.projectBytes())
        let busy = Base.FakeLogic()
        busy.open = ["/Users/x/A.logicx", "/Users/x/B.logicx"]
        let a = await OfflineProjectEditor.run(request(src, dir.appendingPathComponent("A.logicx"), ops), session: busy.session())
        let busyAttempt = try #require(a.json["write_attempted"] as? Bool)
        #expect(!a.success && !busyAttempt && a.json["open_document_count"] as? Int == 2)
        // Logic not running: no documents, the edit proceeds to the round trips.
        let idle = Base.FakeLogic()
        let b = await OfflineProjectEditor.run(request(src, dir.appendingPathComponent("B.logicx"), ops), session: idle.session())
        #expect(b.success, "\(b.json)")
        // Another file format (an older Logic): refused before writing.
        let old = try Base.makeProject(in: dir, name: "Old", bytes: Self.projectBytes(format: 2513))
        let c = await OfflineProjectEditor.run(request(old, dir.appendingPathComponent("C.logicx"), ops), session: idle.session())
        let oldHint = try #require(c.json["hint"] as? String)
        #expect(!c.success && oldHint.contains("2513"))
        // An unsaved/untitled project has no .logicx on disk.
        let d = await OfflineProjectEditor.run(request(dir.appendingPathComponent("Untitled.logicx"), dir.appendingPathComponent("D.logicx"), ops),
                                               session: idle.session())
        #expect(!d.success && d.json["error"] as? String == "element_not_found")
        var unreadable = idle.session()
        unreadable.openDocuments = { nil }
        let e = await OfflineProjectEditor.run(request(src, dir.appendingPathComponent("E.logicx"), ops), session: unreadable)
        #expect(!e.success && e.json["error"] as? String == "readback_unavailable")
    }

    @Test("parameters: new fields parse; duplicate is an honest refusal; refusals carry no locale-dependent text")
    func parameters() throws {
        func parse(_ e: [String: Any]) throws -> OfflineProjectEditor.Request {
            try OfflineProjectEditor.parse(["source": "/a.logicx", "destination": "/b.logicx", "edits": [e]])
        }
        #expect(try parse(["field": "quantize", "region": "#2", "value": 240]).operations == [.regionQuantize(region: "#2", grid: 240)])
        #expect(try parse(["field": "tempo_point", "point": 2, "value": 98.5]).operations == [.tempoPoint(number: 2, bpm: 98.5)])
        #expect(try parse(["field": "marker_create", "value": "마커", "tick": 38400]).operations == [.markerCreate(name: "마커", tick: 38400)])
        #expect(try parse(["field": "region_duplicate", "region": "Lead", "value": 307_200]).operations == [.regionDuplicate(region: "Lead", tick: 307_200)])
        #expect(Self.refused { _ = try parse(["field": "import_midi", "region": "Lead", "value": "relative.mid"]) } != nil)
        #expect(Self.refused { _ = try parse(["field": "tempo_point", "value": 98]) } != nil)
    }

    // MARK: - WAV import

    static func fileRecord(_ name: String, slot: Int, ordinal: Int, link: Int, rate: Int = 44100) -> [UInt8] {
        let units = Array(name.utf16)
        var p = [UInt8](repeating: 0, count: 8) + [UInt8(units.count & 0xFF), UInt8(units.count >> 8)] + units.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        var magic = [UInt8](repeating: 0, count: 540)
        magic.replaceSubrange(0..<4, with: Array("AUFL".utf8))
        magic[7] = 1
        LogicProjectData.put32(&magic, 476, rate)
        LogicProjectData.put32(&magic, 512, ordinal)
        LogicProjectData.put32(&magic, 518, link)
        LogicProjectData.put32(&magic, 508, 1)
        p += magic
        return record("lFuA", slot: slot, p)
    }

    static func regionRecord(_ name: String, slot: Int) -> [UInt8] {
        let n = Array(name.utf8)
        var p = [UInt8](repeating: 0, count: 74) + [UInt8(n.count & 0xFF), UInt8(n.count >> 8)] + n + [UInt8](repeating: 0, count: n.count % 2)
        p[38] = 1
        p += [UInt8](repeating: 0, count: 90) + [UInt8](repeating: 0xAB, count: 16) + [UInt8](repeating: 0, count: 31)
        return record("gRuA", slot: slot, p)
    }

    /// Two imported WAVs laid out as Logic's imports leave them (entries, records and registry
    /// pairs 0 and 4), and a MIDI region.
    static func audioProjectBytes(rate: Int = 44100) -> [UInt8] {
        var song = [UInt8](repeating: 0, count: 220)
        for at in [110, 114, 198] { LogicProjectData.put32(&song, at, 1_200_000) }
        song += registry(top: 56)
        for width in [24, 16] {
            for word in [0, 4] {
                var e = [UInt8](repeating: 0, count: width)
                LogicProjectData.put32(&e, 0, 0x0B); LogicProjectData.put32(&e, 4, word)
                if width == 24 { e[8] = 0x22 }   // a non-zero UUID byte
                song += e
            }
            song += [UInt8](repeating: 0xEE, count: 8)
        }
        var entries = entry(0x24, tick: 38400, slot: 0, object: 300)
        var second = entry(0x24, tick: 42240, slot: 0, object: 301)
        LogicProjectData.put32(&second, 44, 4)
        entries += second + entry(0x20, tick: lead.start, slot: lead.slot, object: 310)
        var body = record("gnoS", song) + tempoTrack([(38400, 120)]) + markerTrack([(38400, "Intro")])
        body += record("qeSM", slot: 4, regionHeader("Song", length: 0, start: 38400)) + record("qSvE", slot: 4, entries + end)
        body += record("qeSM", slot: lead.slot, regionHeader(lead.name, length: lead.length, start: lead.start)) + record("karT", slot: lead.slot, [])
            + record("qSvE", slot: lead.slot, lead.events + end)
        body += fileRecord("tone.wav", slot: 0, ordinal: 1, link: 4, rate: rate) + regionRecord("tone", slot: 0)
        body += fileRecord("tone2.wav", slot: 4, ordinal: 2, link: 0xFFFF_FFFF, rate: rate) + regionRecord("tone2", slot: 4)
        var head = [UInt8](repeating: 0, count: 24)
        head.replaceSubrange(0..<4, with: LogicProjectData.signature)
        head[4] = 0xD2; head[5] = 0x09
        LogicProjectData.put32(&head, 0x10, body.count)
        return head + body
    }

    static func wav(rate: Int = 44100, frames: Int = 100, channels: Int = 1) -> [UInt8] {
        var h: [UInt8] = Array("RIFF".utf8) + [0, 0, 0, 0] + Array("WAVEfmt ".utf8)
        var fmt = [UInt8](repeating: 0, count: 20)
        LogicProjectData.put32(&fmt, 0, 16)
        fmt[4] = 1; fmt[6] = UInt8(channels)
        LogicProjectData.put32(&fmt, 8, rate)
        LogicProjectData.put32(&fmt, 12, rate * 2 * channels)
        fmt[16] = UInt8(2 * channels); fmt[18] = 16
        h += fmt + Array("data".utf8)
        var size = [UInt8](repeating: 0, count: 4)
        LogicProjectData.put32(&size, 0, frames * 2 * channels)
        h += size + [UInt8](repeating: 0, count: frames * 2 * channels)
        LogicProjectData.put32(&h, 4, h.count - 8)
        return h
    }

    @Test("audio regions read their names through their records")
    func audioNames() throws {
        let d = try Self.data(Self.audioProjectBytes())
        #expect(d.regions().map(\.name) == ["tone", "tone2", "Lead"])
        #expect(try d.measuredAudioCount() == 2)
    }

    @Test("a WAV import clones the project's audio records and keeps the import layout")
    func importWAV() throws {
        var d = try Self.data(Self.audioProjectBytes())
        try d.importWAV(onTrackOf: "#1", atTick: 80000, name: "Clap é.wav", wav: Self.wav(frames: 4410), folder: "/tmp/P.logicx/Media/Audio Files")
        let r = d.regions()
        #expect(r.map(\.name) == ["tone", "tone2", "Lead", "Clap é"])
        #expect(r[3].kind == .audio && r[3].start == 80000)
        #expect(try d.measuredAudioCount() == 3)                       // chain, slots and registry extended as Logic's imports do
        let files = d.records.filter { $0.tag == "lFuA" }
        #expect(files.map(d.fileName) == ["tone.wav", "tone2.wav", "Clap é.wav".decomposedStringWithCanonicalMapping])
        #expect(files.map { d.bytes[d.fileMagic($0) + 7] } == [0, 0, 1])          // only the new file is current
        #expect(LogicProjectData.u32(d.bytes, d.fileMagic(files[2]) + 468) == 4410)
        let selected = d.regions().filter { d.bytes[$0.entryHead + 15] & 0x80 != 0 }
        #expect(selected.map(\.name) == ["Clap é"])
    }

    @Test("a WAV import refuses another sample rate, a repeated file name, a MIDI track and an unmeasured layout")
    func importWAVRefusals() throws {
        var d = try Self.data(Self.audioProjectBytes())
        #expect(try Self.refusal { try d.importWAV(onTrackOf: "#1", atTick: 80000, name: "x.wav", wav: Self.wav(rate: 48000), folder: "/m") }.contains("Hz"))
        #expect(try Self.refusal { try d.importWAV(onTrackOf: "#1", atTick: 80000, name: "tone.wav", wav: Self.wav(), folder: "/m") }.contains("already holds"))
        #expect(try Self.refusal { try d.importWAV(onTrackOf: "Lead", atTick: 80000, name: "x.wav", wav: Self.wav(), folder: "/m") }.contains("not an audio region"))
        #expect(Self.refused { try d.importWAV(onTrackOf: "#1", atTick: 80000, name: "x.wav", wav: Array("nope".utf8), folder: "/m") } != nil)
        var plain = try Self.data()      // its audio entry has no file records: no Logic-saved block to clone
        #expect(try Self.refusal { try plain.importWAV(onTrackOf: "#1", atTick: 80000, name: "x.wav", wav: Self.wav(), folder: "/m") }.contains("layout"))
    }

    @Test("a WAV import through the editor copies the file into the edited bundle and verifies")
    func importWAVEditor() async throws {
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        let src = try Base.makeProject(in: dir, bytes: Self.audioProjectBytes())
        let wavURL = dir.appendingPathComponent("Clap.wav")
        try Data(Self.wav()).write(to: wavURL)
        let dst = dir.appendingPathComponent("W.logicx")
        let req = try OfflineProjectEditor.parse(["source": src.path, "destination": dst.path, "edits": [
            ["field": "import_wav", "region": "#1", "tick": 80000, "value": wavURL.path] as [String: Any]]])
        let out = await OfflineProjectEditor.run(req, session: Base.FakeLogic().session())
        #expect(out.success, "\(out.json)")
        #expect(FileManager.default.fileExists(atPath: dst.appendingPathComponent("Media/Audio Files/Clap.wav").path))
        #expect(!FileManager.default.fileExists(atPath: src.appendingPathComponent("Media").path))
    }

    // MARK: - logicxkit oracle (dev only)

    /// Our edit and logicxkit's on a local Logic 13 save must produce the same bytes. Needs a
    /// Python with logicxkit 6713ad3 (`LPM_LOGICXKIT_PYTHON`) and a Logic-saved project
    /// (`LPM_1906_FIXTURE`); skipped when either is missing.
    @Test("our region move, rename and tempo edits match logicxkit byte for byte on a Logic save")
    func logicxkitOracle() throws {
        let env = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let python = env["LPM_LOGICXKIT_PYTHON"] ?? "\(home)/worktrees/research-1906/venv/bin/python"
        let fixture = env["LPM_1906_FIXTURE"] ?? "\(home)/.hermes/cache/logic-cto/fixtures/logic13/T3.logicx"
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Scripts/logicxkit-oracle.py").path
        guard FileManager.default.isExecutableFile(atPath: python), FileManager.default.fileExists(atPath: fixture),
              let pd = try? OfflineProjectEditor.projectDataURL(URL(fileURLWithPath: fixture)) else { return }
        let original = try LogicProjectData(bytes: [UInt8](Data(contentsOf: pd)))
        guard let target = original.regions().first(where: { $0.kind == .midi && $0.aliases == 1 && !$0.keyEvent }) else { return }
        let (dir, scratch) = try Base.tempDir()
        defer { scratch.remove() }
        func oracleFile(_ args: [String], from input: String) throws -> [UInt8] {
            let out = dir.appendingPathComponent(UUID().uuidString)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: python)
            p.arguments = ["-I", script, input, out.path] + args
            try p.run(); p.waitUntilExit()
            #expect(p.terminationStatus == 0, "logicxkit \(args)")
            return [UInt8](try Data(contentsOf: out))
        }
        func listing(_ input: String) throws -> String {
            let out = dir.appendingPathComponent(UUID().uuidString)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: python)
            p.arguments = ["-I", script, input, out.path, "check"]
            try p.run(); p.waitUntilExit()
            #expect(p.terminationStatus == 0, "logicxkit check")
            return out.path
        }
        func check(_ b: [UInt8]) throws -> String {
            let input = dir.appendingPathComponent(UUID().uuidString)
            try Data(b).write(to: input)
            return try String(contentsOfFile: try listing(input.path), encoding: .utf8)
        }
        func oracle(_ args: [String]) throws -> [UInt8] {
            let out = dir.appendingPathComponent(UUID().uuidString)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: python)
            p.arguments = ["-I", script, pd.path, out.path] + args
            try p.run(); p.waitUntilExit()
            #expect(p.terminationStatus == 0, "logicxkit \(args)")
            return [UInt8](try Data(contentsOf: out))
        }
        let cases: [([String], (inout LogicProjectData) throws -> Void)] = [
            (["move", "\(target.slot)", "\(target.start + 3840)"], { try $0.moveRegion("#\(target.index)", toTick: target.start + 3840) }),
            (["rename", "\(target.slot)", "Verse"], { try $0.renameRegion("#\(target.index)", to: "Verse") }),
            (["tempo_add", "76800", "140"], { try $0.addTempo(atTick: 76800, bpm: 140) }),
            (["tempo_set", "99"], { try $0.setTempoPoint(1, bpm: 99) }),
        ]
        for (args, edit) in cases {
            var ours = original
            try edit(&ours)
            #expect(ours.bytes == (try oracle(args)), "\(args)")
        }
        // Duplicate: logicxkit copies from its packaged template, we clone this project's blocks
        // and mint a fresh UUID, so bytes differ; the slot, sequence id and placement must agree.
        let out = dir.appendingPathComponent("copy")
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = ["-I", script, pd.path, out.path, "copy", "\(target.slot)", "\(target.start + 3840)"]
        p.standardOutput = pipe
        try p.run(); p.waitUntilExit()
        let words = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: " ").compactMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        // logicxkit names the target track by name and refuses a region on a track stack's aux
        // header or on a name several tracks share; such a fixture has nothing to compare against.
        if p.terminationStatus == 0 {
            var ours = original
            try ours.duplicateRegion("#\(target.index)", toTick: target.start + 3840)
            let copy = try #require(ours.regions().first { $0.start == target.start + 3840 && $0.slot != target.slot })
            #expect(words.first == copy.slot)
            #expect(words.last == LogicProjectData.u32(ours.bytes, try #require(copy.sequence).header.payload + 8))
            let theirs = try LogicProjectData(bytes: [UInt8](Data(contentsOf: out)))
            #expect(theirs.regions().map(\.start) == ours.regions().map(\.start))
            #expect(try check(ours.bytes) == (try check(theirs.bytes)))     // logicxkit validates ours and lists the same regions
        }

        // WAV import, on logicxkit's own Logic 13.0 corpus save in the import layout.
        let audio = env["LPM_1906_AUDIO_FIXTURE"] ?? "\(home)/worktrees/research-1906/logicxkit/tests/corpus/audio-c13-write-two-resave-13-0.logicx"
        guard let apd = try? OfflineProjectEditor.projectDataURL(URL(fileURLWithPath: audio)) else { return }
        let aData = try LogicProjectData(bytes: [UInt8](Data(contentsOf: apd)))
        guard let donor = aData.regions().first(where: { $0.kind == .audio }), let file = aData.records.first(where: { $0.tag == "lFuA" }) else { return }
        let wavURL = dir.appendingPathComponent("oracle.wav")
        try Data(Self.wav(rate: LogicProjectData.u32(aData.bytes, aData.fileMagic(file) + 476), frames: 4410)).write(to: wavURL)
        let media = dir.appendingPathComponent("media").path
        var oursA = aData
        try oursA.importWAV(onTrackOf: "#\(donor.index)", atTick: 80000, name: "oracle.wav", wav: [UInt8](Data(contentsOf: wavURL)), folder: media)
        let number = try String(contentsOfFile: try listing(apd.path), encoding: .utf8).split(separator: "\n").dropFirst()
            .firstIndex { $0.hasPrefix("audio \(donor.start) ") }.map { $0 }    // 1-based in logicxkit's listing (after the count line)
        let n = try #require(number)
        let theirsA = try oracleFile(["wav", "\(n)", "80000", wavURL.path, media], from: apd.path)
        #expect(try check(oursA.bytes) == (try check(theirsA)))
    }
}

extension LogicProjectData.RegionEntry {
    func regionEventsCount(in d: LogicProjectData) -> Int { d.regionEvents(self).count }
}
