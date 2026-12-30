// Ported from logicxkit (https://github.com/phierceweb/logicxkit, Apache-2.0), modified.
// Region entries and edits: services/regions/regions.py, region_entry.py, region_edit.py;
// MIDI lines: services/midi/midi.py, midi_write.py, midi_edit.py; markers:
// services/song/markers_write.py; tempo map: services/song/tempo_write.py (logicxkit 0.20.0, 6713ad3).
import Foundation

/// #1906 phase 3: regions, quantize, region moves and renames, note import into a region, marker
/// create and the tempo map, on a closed project's record stream.
///
/// Layout (logicxkit, confirmed on Logic 13.0 saves, format 2514): the song container is a
/// sequence whose events are 80-byte region entries (a head line and four continuation lines,
/// plus any flex-marker blocks that follow an audio entry): type 0x20 places a MIDI region,
/// 0x24 an audio one; +4 the start (bar 1 at 34560), +12 bit 0 mute, +13 bit 1 loop, +16 the
/// track object, +32 the region sequence's slot. A MIDI region's `qeSM` holds its name at +16
/// (u16 length, UTF-8, padded to even); after the padded name, +4 the sequence offset, +60 the
/// length in ticks and +224 the start in ticks from bar 1.
extension LogicProjectData {
    enum Regions {
        static let midiEntry = 0x20, audioEntry = 0x24
        static let entryBarOne = 34_560, barOne = 38_400, ppq = 960
        static let tickAt = 4, muteAt = 12, flagsAt = 13, objectAt = 16, slotAt = 32
        static let muteBit: UInt8 = 0x01, loopBit: UInt8 = 0x02
        static let nameAt = 16, offsetAfterName = 4, lengthAfterName = 60, startAfterName = 224
        static let keyType = 0x32
        static let noteOff = 0x80, note = 0x90, controller = 0xB0, program = 0xC0, bend = 0xE0
        static let lengthLine: UInt8 = 0x89, dataLine: UInt8 = 0x88
        /// At one tick Logic files program change, controller, notes low to high, then pitch bend.
        static let order: [Int: Int] = [program: 0, controller: 1, note: 2, bend: 3]
        static let maxTick = 0x3FFF_FFFF
    }

    enum RegionKind: String { case midi, audio, unsupported }

    struct RegionEntry: Equatable {
        let index: Int              // 1-based, song container order
        let kind: RegionKind
        let name: String
        let start: Int              // absolute tick, bar 1 = 38400
        let length: Int?            // ticks; a MIDI region's
        let slot: Int
        let trackObject: Int
        let muted: Bool
        let looped: Bool
        let aliases: Int            // entries playing the same sequence
        let offset: Int             // ticks into its sequence the region plays from
        let keyEvent: Bool          // a key signature event in the sequence (Logic 13 Drummer regions)
        let entryHead: Int          // absolute offset of the entry's head line
        let sequence: Sequence?     // a MIDI region's qeSM + qSvE
    }

    /// One event's raw lines: the head and its continuation lines, as Logic wrote them.
    typealias EventLines = (head: [UInt8], lines: [[UInt8]])

    // MARK: - Reading

    func sequence(slot: Int) -> Sequence? {
        sequences().first { Self.u16(bytes, $0.header.start + Markers.slotAt) == slot }
    }

    /// A sequence of MIDI events only (one key signature event beside them allowed): its events
    /// and whether the key event is there; nil when it holds anything else.
    func midiContent(_ s: Sequence) -> (events: [Event], keyEvent: Bool)? {
        let every = events(of: s.events)
        let evs = every.filter { $0.type != Regions.keyType }
        guard every.count - evs.count <= 1, evs.allSatisfy({ Self.isMIDI($0.type) }) else { return nil }
        return (evs, every.count > evs.count)
    }

    func nameEnd(_ header: Record) -> Int {
        let n = Self.u16(bytes, header.payload + Regions.nameAt)
        return header.payload + Regions.nameAt + 2 + n + (n & 1)
    }

    private func isEntry(_ e: Event) -> Bool {
        (e.type == Regions.midiEntry || e.type == Regions.audioEntry) && e.lines.count >= 4
            && e.lines[0] == e.head + 16 && e.lines[3] == e.head + 64
    }

    /// Deletion must account for placements even when the region reader cannot decode their contents.
    func requireEmptyTrack(_ id: Int, song: Record, objects: [Int]) throws {
        let failure = Failure.outOfRange("track_delete needs an empty track and resolved song placements")
        let slots = Dictionary(grouping: sequences(), by: { Self.u16(bytes, $0.header.start + Markers.slotAt) })
        var cursor = song.payload
        for e in events(of: song) {
            guard e.head == cursor, isEntry(e) else { throw failure }
            let object = Self.u16(bytes, e.head + Regions.objectAt)
            let row = Self.u16(bytes, e.head + SongEntries.rowAt)
            guard objects.indices.contains(row - 1), objects[row - 1] == object,
                  object != id, objects.filter({ $0 == object }).count == 1 else { throw failure }
            if e.type == Regions.midiEntry {
                let slot = Self.u32(bytes, e.head + Regions.slotAt)
                guard slots[slot]?.count == 1 else { throw failure }
            }
            cursor += 16 * (1 + e.lines.count)
        }
        guard cursor + 16 == song.end, Self.u16(bytes, cursor) == 0xF1 else { throw failure }
    }

    private func placesRegion(_ e: Event) -> Bool {
        guard isEntry(e) else { return false }
        if e.type == Regions.audioEntry { return true }
        guard let s = sequence(slot: Self.u32(bytes, e.head + Regions.slotAt)), let m = midiContent(s) else { return false }
        return !m.events.isEmpty
    }

    /// The sequence whose events place the project's regions: the one with the most entries
    /// that place an audio region or a non-empty MIDI one (automation folders place empty ones).
    func songContainer() -> Sequence? {
        var best: (Sequence, Int)?
        for s in sequences() {
            let n = events(of: s.events).filter(placesRegion).count
            if n > 0, n > (best?.1 ?? 0) { best = (s, n) }
        }
        return best?.0
    }

    /// Every region the song container places, in its order. Audio regions are read-only facts.
    func regions() -> [RegionEntry] {
        guard let song = songContainer() else { return [] }
        let entries = events(of: song.events).filter(placesRegion)
        var slotUse: [Int: Int] = [:]
        for e in entries where e.type == Regions.midiEntry { slotUse[Self.u32(bytes, e.head + Regions.slotAt), default: 0] += 1 }
        return entries.enumerated().map { k, e in
            let slot = Self.u32(bytes, e.head + Regions.slotAt)
            let start = Self.u32(bytes, e.head + Regions.tickAt) - Regions.entryBarOne + Regions.barOne
            let muted = bytes[e.head + Regions.muteAt] & Regions.muteBit != 0
            let looped = bytes[e.head + Regions.flagsAt] & Regions.loopBit != 0
            let object = Self.u16(bytes, e.head + Regions.objectAt)
            if e.type == Regions.audioEntry {
                return RegionEntry(index: k + 1, kind: .audio, name: audioRegionName(entryHead: e.head), start: start, length: nil, slot: slot, trackObject: object,
                                   muted: muted, looped: looped, aliases: 1, offset: 0, keyEvent: false, entryHead: e.head, sequence: nil)
            }
            let s = sequence(slot: slot)
            let content = s.flatMap(midiContent)
            guard let s, let content, nameEnd(s.header) + Regions.startAfterName + 4 <= s.header.end else {
                return RegionEntry(index: k + 1, kind: .unsupported, name: s.flatMap { sequenceName($0.header) } ?? "", start: start,
                                   length: nil, slot: slot, trackObject: object, muted: muted, looped: looped,
                                   aliases: slotUse[slot] ?? 1, offset: 0, keyEvent: false, entryHead: e.head, sequence: s)
            }
            let end = nameEnd(s.header)
            return RegionEntry(index: k + 1, kind: .midi, name: sequenceName(s.header) ?? "", start: start,
                               length: Self.u32(bytes, end + Regions.lengthAfterName), slot: slot, trackObject: object,
                               muted: muted, looped: looped, aliases: slotUse[slot] ?? 1,
                               offset: Self.u32(bytes, end + Regions.offsetAfterName), keyEvent: content.keyEvent,
                               entryHead: e.head, sequence: s)
        }
    }

    /// A region by `#N` (its place in `regions()`) or by a name exactly one region carries.
    func regionEntry(_ which: String) throws -> RegionEntry {
        let all = regions()
        if which.hasPrefix("#"), let n = Int(which.dropFirst()) {
            guard n >= 1, n <= all.count else { throw Failure.outOfRange("there is no region \(which); the project has \(all.count)") }
            return all[n - 1]
        }
        let m = all.filter { $0.name == which }
        guard !m.isEmpty else { throw Failure.unknownRegion(which) }
        guard m.count == 1, let one = m.first else {
            throw Failure.outOfRange("\(m.count) regions are named \(which); name one as #N (its place in the region list)")
        }
        return one
    }

    /// A MIDI region an edit may change alone: not audio, not an alias, no key event.
    func editableRegion(_ which: String, _ what: String, needsNoOffset: Bool = false) throws -> RegionEntry {
        let r = try regionEntry(which)
        switch r.kind {
        case .audio: throw Failure.outOfRange("region \(which) is an audio region; \(what) of audio regions is not supported offline (read only)")
        case .unsupported: throw Failure.outOfRange("region \(which)'s sequence holds events other than MIDI notes, controllers, program changes and bends; \(what) is not supported")
        case .midi: break
        }
        guard r.aliases == 1 else {
            throw Failure.outOfRange("region \(which) shares its sequence with \(r.aliases - 1) alias(es); \(what) one would change them all")
        }
        guard !r.keyEvent else {
            throw Failure.outOfRange("region \(which) holds a key signature event, as Logic 13's Drummer regions do; \(what) is not supported")
        }
        guard !needsNoOffset || r.offset == 0 else {
            throw Failure.outOfRange("region \(which) plays its sequence from tick \(r.offset) (a split's second piece); \(what) is not supported")
        }
        return r
    }

    /// Every event of a region in absolute ticks (bar 1 = 38400).
    func regionEvents(_ r: RegionEntry) -> [[String: Any]] {
        guard let s = r.sequence, let content = midiContent(s) else { return [] }
        let kinds = [0x90: "note", 0xB0: "controller", 0xC0: "program", 0xE0: "bend", 0xA0: "poly_pressure", 0xD0: "pressure"]
        return content.events.map { e in
            var o: [String: Any] = ["kind": kinds[e.type & 0xF0] ?? String(format: "0x%02x", e.type & 0xF0),
                                    "tick": r.start - r.offset + e.tick - Regions.barOne, "channel": (e.type & 0x0F) + 1,
                                    "data1": Int(bytes[e.head + 12]), "data2": Int(bytes[e.head + 11])]
            if e.type & 0xF0 == Regions.note {
                o["length"] = e.lines.first(where: { bytes[$0 + 7] == Regions.lengthLine }).map { Self.u32(bytes, $0 + 12) } ?? 0
            }
            return o
        }
    }

    // MARK: - Event-list rewrites

    /// A record's events as raw lines and the bytes after them (the end marker and any tail);
    /// refused when a continuation line belongs to no event.
    func split(_ record: Record) throws -> (events: [EventLines], tail: [UInt8]) {
        let evs = events(of: record)
        var out: [EventLines] = []
        var off = record.payload
        for e in evs {
            guard e.head == off else { throw Failure.outOfRange("a \(record.tag) record holds a line that belongs to no event; not edited") }
            out.append((Array(bytes[e.head..<(e.head + 16)]), e.lines.map { Array(bytes[$0..<($0 + 16)]) }))
            off = e.head + 16 * (1 + e.lines.count)
        }
        return (out, Array(bytes[off..<record.end]))
    }

    static func joined(_ evs: [EventLines], _ tail: [UInt8]) -> [UInt8] {
        evs.flatMap { $0.head + $0.lines.flatMap { $0 } } + tail
    }

    static func tick(_ head: [UInt8]) -> Int { u32(head, 4) }

    static func withTick(_ head: [UInt8], _ t: Int) -> [UInt8] {
        var h = head
        put32(&h, 4, t)
        return h
    }

    /// Events in the order Logic files them: by tick, then program, controller, notes low to
    /// high, bend. A kind whose same-tick order is unmeasured beside another kind is refused.
    static func loggedOrder(_ evs: [EventLines]) throws -> [EventLines] {
        var kinds: [Int: Set<Int>] = [:]
        for e in evs { kinds[tick(e.head), default: []].insert(Int(e.head[0]) & 0xF0) }
        for (t, found) in kinds where found.count > 1 && !found.isSubset(of: Set(Regions.order.keys)) {
            throw Failure.outOfRange("no measured order for a 0x\(String(found.subtracting(Regions.order.keys).min() ?? 0, radix: 16)) event beside other kinds at tick \(t)")
        }
        return evs.enumerated().sorted { a, b in
            func key(_ e: EventLines) -> (Int, Int, Int) {
                let k = Int(e.head[0]) & 0xF0
                return (tick(e.head), Regions.order[k] ?? 4, k == Regions.note ? Int(e.head[12]) : 0)
            }
            let ka = key(a.element), kb = key(b.element)
            return ka != kb ? ka < kb : a.offset < b.offset
        }.map(\.element)
    }

    // MARK: - Region edits

    /// Moves a MIDI region to absolute `tick`: its entry's start, re-placed in tick order among
    /// the container's entries, and its sequence's start word.
    mutating func moveRegion(_ which: String, toTick tick: Int) throws {
        // An audio region moves by its entry alone (logicxkit `move_region`); a MIDI one also by its sequence's start.
        let found = try regionEntry(which)
        let r = found.kind == .audio ? found : try editableRegion(which, "moving")
        guard tick >= Regions.barOne, tick - Regions.barOne + Regions.entryBarOne < Regions.maxTick else {
            throw Failure.outOfRange("a region starts at or after bar 1 (tick 38400) and before tick \(Regions.maxTick)")
        }
        guard let song = songContainer() else { throw Failure.outOfRange("region \(which) was not found in the song container") }
        let (evs, tail) = try split(song.events)
        var offsets: [Int] = []
        var off = song.events.payload
        for e in evs { offsets.append(off); off += 16 * (1 + e.lines.count) }
        guard let k = offsets.firstIndex(of: r.entryHead) else { throw Failure.outOfRange("region \(which)'s entry was not found") }
        var moved = evs[k]
        moved.head = Self.withTick(moved.head, tick - Regions.barOne + Regions.entryBarOne)
        var rest = evs
        rest.remove(at: k)
        let at = rest.firstIndex { Self.tick($0.head) > Self.tick(moved.head) } ?? rest.count
        rest.insert(moved, at: at)
        var start = [UInt8](repeating: 0, count: 4)
        Self.put32(&start, 0, tick - Regions.barOne)
        var next = try replacingPayload(of: song.events, with: Self.joined(rest, tail))
        if r.kind == .midi, let s = r.sequence {
            next.overwrite(at: nameEnd(s.header) + Regions.startAfterName, with: start)   // the container kept its length
        }
        self = next
    }

    /// Renames a MIDI region: the name in its sequence's `qeSM`, UTF-8 padded to even.
    mutating func renameRegion(_ which: String, to name: String) throws {
        let r = try editableRegion(which, "renaming")
        let text = Array(name.utf8)
        guard !name.isEmpty, text.count <= 0xFFFF, !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw Failure.outOfRange("a region name is non-empty text without control characters, at most 65535 bytes")
        }
        guard let s = r.sequence else { throw Failure.unknownRegion(which) }
        let p = s.header.payload
        let payload = Array(bytes[p..<(p + Regions.nameAt)]) + [UInt8(text.count & 0xFF), UInt8(text.count >> 8)] + text
            + (text.count & 1 == 1 ? [0] : []) + Array(bytes[nameEnd(s.header)..<s.header.end])
        self = try replacingPayload(of: s.header, with: payload)
    }

    /// Quantizes a MIDI region's notes to `grid` ticks of the project grid (bar 1 at 38400),
    /// nearest line, ties to the later one; lengths are kept. A note the grid would move out of
    /// the region is refused, as is a region that plays from an offset.
    mutating func quantizeRegion(_ which: String, grid: Int) throws {
        let r = try editableRegion(which, "quantizing", needsNoOffset: true)
        guard grid >= 1, grid <= 4 * Regions.ppq * 16 else { throw Failure.outOfRange("a quantize grid is 1 to \(4 * Regions.ppq * 16) ticks") }
        guard let s = r.sequence, let length = r.length else { throw Failure.unknownRegion(which) }
        let (evs, tail) = try split(s.events)
        func floorDiv(_ a: Int, _ b: Int) -> Int { a >= 0 ? a / b : -((-a + b - 1) / b) }
        let moved = try evs.map { e -> EventLines in
            let k = Int(e.head[0]) & 0xF0
            guard k != Regions.noteOff else { throw Failure.outOfRange("a note-off line (0x80) in region \(which): unmeasured, not quantized") }
            guard k == Regions.note else { return e }
            let local = Self.tick(e.head)
            let absolute = r.start + local - Regions.barOne - Regions.barOne      // from bar 1
            let snapped = floorDiv(2 * absolute + grid, 2 * grid) * grid
            let newLocal = snapped + Regions.barOne + Regions.barOne - r.start
            guard newLocal >= Regions.barOne, newLocal < Regions.barOne + length || local >= Regions.barOne + length else {
                throw Failure.outOfRange("quantizing \(which) to \(grid) ticks moves a note at tick \(r.start + local - Regions.barOne) out of the region; not supported")
            }
            return (Self.withTick(e.head, newLocal), e.lines)
        }
        self = try replacingPayload(of: s.events, with: Self.joined(try Self.loggedOrder(moved), tail))
    }

    /// A note to write into a region: tick from the region's start, 960 per quarter.
    struct ImportedNote: Equatable {
        let tick: Int
        let length: Int
        let pitch: Int
        let velocity: Int
        let channel: Int
    }

    /// The head and length line of a new note, as Logic writes them (logicxkit `note_lines`).
    static func noteLines(tick: Int, pitch: Int, velocity: Int, length: Int, channel: Int) -> EventLines {
        var head = [UInt8](repeating: 0, count: 16)
        head[0] = UInt8(Regions.note | (channel - 1))
        put32(&head, 4, tick)
        put32(&head, 8, velocityWord(velocity))
        head[12] = UInt8(pitch); head[15] = 0x01
        var ext = [UInt8](repeating: 0, count: 16)
        ext[0] = 0x40; ext[7] = Regions.lengthLine
        put32(&ext, 12, length)
        return (head, [ext])
    }

    /// Replaces a MIDI region's notes with `notes` (its controllers, program changes and bends
    /// stay). The region must already hold an event: Logic stamps a region's first event in its
    /// `qeSM`, and that stamp is not written here.
    mutating func replaceNotes(_ which: String, with notes: [ImportedNote]) throws {
        let r = try editableRegion(which, "writing notes into", needsNoOffset: true)
        guard let s = r.sequence, let length = r.length else { throw Failure.unknownRegion(which) }
        let (evs, tail) = try split(s.events)
        guard !evs.isEmpty else {
            throw Failure.outOfRange("region \(which) holds no events; writing the first one into an empty region is not supported (record one note in Logic first)")
        }
        guard !notes.isEmpty else { throw Failure.outOfRange("the import holds no notes") }
        for n in notes {
            guard (0...127).contains(n.pitch), (1...127).contains(n.velocity), (1...16).contains(n.channel), n.length >= 1, n.length < 1 << 32 else {
                throw Failure.outOfRange("a note needs pitch 0-127, velocity 1-127, channel 1-16 and a length of at least one tick")
            }
            guard n.tick >= 0, n.tick < length else {
                throw Failure.outOfRange("a note at tick \(n.tick) from the region start lies outside region \(which) (\(length) ticks long); not written")
            }
        }
        let kept = evs.filter { Int($0.head[0]) & 0xF0 != Regions.note }
        guard !kept.contains(where: { Int($0.head[0]) & 0xF0 == Regions.noteOff }) else {
            throw Failure.outOfRange("a note-off line (0x80) in region \(which): unmeasured, not edited")
        }
        let new = notes.map { Self.noteLines(tick: Regions.barOne + $0.tick, pitch: $0.pitch, velocity: $0.velocity, length: $0.length, channel: $0.channel) }
        self = try replacingPayload(of: s.events, with: Self.joined(try Self.loggedOrder(kept + new), tail))
    }

    /// Notes of a Standard MIDI File in 960-per-quarter ticks from its start (rounded half up),
    /// with the file's first tempo when it states one. The notes keep their bars and beats; the
    /// file's tempo is not applied to the project.
    static func importedNotes(smf data: Data) throws -> (notes: [ImportedNote], bpm: Double?) {
        let doc = try SMFReader.parseDocument(data)
        let ppq = doc.ticksPerQuarter
        guard ppq > 0 else { throw Failure.outOfRange("the MIDI file has no ticks-per-quarter division") }
        func scaled(_ t: Int) -> Int { (t * Regions.ppq * 2 + ppq) / (2 * ppq) }
        let notes = doc.notes.map { n in
            ImportedNote(tick: scaled(n.startTick), length: max(1, scaled(n.endTick) - scaled(n.startTick)), pitch: Int(n.pitch),
                         velocity: Int(n.velocity), channel: n.channel)
        }
        let bpm = doc.tempoChanges.min { $0.tick < $1.tick }.map { 60_000_000.0 / Double($0.microsecondsPerQuarter) }
        return (notes, bpm)
    }

    // MARK: - Marker create

    /// Adds a marker at `tick` by cloning a marker Logic saved: its event lines (new tick, its
    /// own name slot, length "to the next marker") and its name record on the lowest free
    /// multiple-of-4 text slot, placed in slot order; then names it as `renameMarker` does.
    /// Refused when the project holds no marker to clone.
    mutating func createMarker(named name: String, atTick tick: Int) throws {
        guard tick >= 0, tick < Regions.maxTick else { throw Failure.outOfRange("a marker tick is 0 to \(Regions.maxTick - 1)") }
        guard !name.isEmpty, Self.rtfEncode(name) != nil else {
            throw Failure.outOfRange("a marker name is non-empty text without control characters")
        }
        guard let track = markerTrack() else { throw Failure.outOfRange("the project has no marker track") }
        let all = markers()
        guard let donor = all.first(where: { (try? nameRecord(of: $0, "donor")) != nil }), let donorText = try? nameRecord(of: donor, "donor") else {
            throw Failure.outOfRange("the project holds no marker Logic saved to clone; create one marker in Logic first")
        }
        let (evs, tail) = try split(track)
        guard let de = evs.first(where: { Self.u16($0.head, 0) == Markers.markerType && Self.tick($0.head) == donor.tick
            && $0.lines.first.map { Self.u32($0, 0) } == donor.textSlot }), let data = de.lines.first else {
            throw Failure.outOfRange("the donor marker's event was not found")
        }
        let texts = records.filter { $0.tag == Markers.textTag }
        let used = Set(texts.map { Self.u16(bytes, $0.start + Markers.slotAt) })
        var slot = 0
        while used.contains(slot) { slot += 4 }
        guard slot <= 0xFFFF else { throw Failure.outOfRange("no free text slot") }
        // The event: donor head with the new tick and no selection; data line naming the new slot.
        var head = Self.withTick(de.head, tick)
        head[15] = 0
        var line = data
        Self.put32(&line, 0, slot)
        Self.put32(&line, 8, 0)
        Self.put32(&line, 12, 1)
        var newEvents = evs
        newEvents.append((head, [line] + de.lines.dropFirst()))
        newEvents = newEvents.enumerated().sorted { a, b in
            Self.tick(a.element.head) != Self.tick(b.element.head) ? Self.tick(a.element.head) < Self.tick(b.element.head) : a.offset < b.offset
        }.map(\.element)
        var next = try replacingPayload(of: track, with: Self.joined(newEvents, tail))
        // The name record: a clone of the donor's on the new slot, after the last smaller slot.
        var clone = Array(bytes[donorText.start..<donorText.end])
        clone[Markers.slotAt] = UInt8(slot & 0xFF); clone[Markers.slotAt + 1] = UInt8(slot >> 8)
        var raws = next.records.map { Array(next.bytes[$0.start..<$0.end]) }
        let textIdx = next.records.indices.filter { next.records[$0].tag == Markers.textTag }
        let after = textIdx.last { Self.u16(next.bytes, next.records[$0].start + Markers.slotAt) < slot }
        raws.insert(clone, at: after.map { $0 + 1 } ?? textIdx.first ?? raws.count)
        next = try next.reassembled(raws)
        guard let k = next.markers().firstIndex(where: { $0.textSlot == slot }) else {
            throw Failure.outOfRange("the new marker did not read back")
        }
        try next.renameMarker("#\(k + 1)", to: name)
        self = next
    }

    // MARK: - Tempo map

    enum TempoMapLayout {
        static let timeAt = 8, timeUnit = 2000.0, modelSlack = 1
    }

    /// A tempo event's data line (byte 7 = 0x88).
    private func tempoData(_ e: Event) -> Int? { e.lines.first { bytes[$0 + 7] == Regions.dataLine } }

    /// The data +8 word of a point at `tick`: the origin's word plus the seconds the map puts
    /// between the origin and the tick, in 1/2000 s.
    static func timeWord(_ points: [(tick: Int, bpm: Double)], origin: (tick: Int, word: Int), at tick: Int) -> Int {
        let pts = points.sorted { $0.tick < $1.tick }
        var seconds = 0.0
        for (k, p) in pts.enumerated() {
            let end = k + 1 < pts.count ? pts[k + 1].tick : tick
            let lo = max(p.tick, origin.tick), hi = min(end, tick)
            if hi > lo { seconds += Double(hi - lo) / Double(Regions.ppq) * 60 / p.bpm }
        }
        return origin.word + Int((seconds * TempoMapLayout.timeUnit).rounded(.toNearestOrEven))
    }

    /// Sets the bpm of the `number`th tempo event (1-based, time order). Every later event's time
    /// word moves by what the change does to the constant-tempo model, when every stored word
    /// fits that model; a map it does not fit (a drawn curve) is refused. The first event also
    /// carries the song record's bar-1 words.
    mutating func setTempoPoint(_ number: Int, bpm: Double) throws {
        guard bpm.isFinite, (Tempo.minimum...Tempo.maximum).contains(bpm) else {
            throw Failure.outOfRange("a tempo is \(Tempo.minimum) to \(Tempo.maximum) bpm")
        }
        guard let (track, _) = tempoTrack() else { throw Failure.unsupportedTempoMap("the project has no tempo track") }
        let tempos = events(of: track).filter { $0.type == Tempo.eventType && tempoData($0) != nil }.sorted { $0.tick < $1.tick }
        guard number >= 1, number <= tempos.count else { throw Failure.outOfRange("there is no tempo event #\(number); the map has \(tempos.count)") }
        let target = tempos[number - 1]
        let word = Int((bpm * Tempo.scale).rounded())
        let before = tempos.map { (tick: $0.tick, bpm: Double(Self.u32(bytes, tempoData($0)!)) / Tempo.scale) }
        let after = before.enumerated().map { k, p in k == number - 1 ? (tick: p.tick, bpm: bpm) : p }
        let origin = (tick: tempos[0].tick, word: Self.u32(bytes, tempoData(tempos[0])! + TempoMapLayout.timeAt))
        let later = tempos.dropFirst(number)
        let fits = tempos.dropFirst().allSatisfy {
            abs(Self.u32(bytes, tempoData($0)! + TempoMapLayout.timeAt) - Self.timeWord(before, origin: origin, at: $0.tick)) <= TempoMapLayout.modelSlack
        }
        guard later.isEmpty || fits else {
            throw Failure.unsupportedTempoMap("the later tempo events' time words do not fit a stepped map (a drawn curve); changing an earlier point is not supported")
        }
        let old = Self.u32(bytes, tempoData(target)!)
        var w = [UInt8](repeating: 0, count: 4)
        Self.put32(&w, 0, word)
        overwrite(at: tempoData(target)!, with: w)
        for e in later {
            let at = tempoData(e)! + TempoMapLayout.timeAt
            Self.put32(&w, 0, Self.u32(bytes, at) + Self.timeWord(after, origin: origin, at: e.tick) - Self.timeWord(before, origin: origin, at: e.tick))
            overwrite(at: at, with: w)
        }
        if number == 1, let song = records.first(where: { $0.tag == Tempo.songTag }) {
            Self.put32(&w, 0, word)
            for at in Tempo.songWords where song.payload + at + 4 <= song.end && Self.u32(bytes, song.payload + at) == old {
                overwrite(at: song.payload + at, with: w)
            }
        }
    }

    /// Adds a tempo change at `tick`, patterned on the map's first event as Logic writes a change
    /// it adds itself: a bare 32-byte event, time word from the map.
    mutating func addTempo(atTick tick: Int, bpm: Double) throws {
        guard bpm.isFinite, (Tempo.minimum...Tempo.maximum).contains(bpm) else {
            throw Failure.outOfRange("a tempo is \(Tempo.minimum) to \(Tempo.maximum) bpm")
        }
        guard let (track, _) = tempoTrack() else { throw Failure.unsupportedTempoMap("the project has no tempo track") }
        let (evs, tail) = try split(track)
        let all = events(of: track)
        let tempos = all.filter { $0.type == Tempo.eventType && tempoData($0) != nil }.sorted { $0.tick < $1.tick }
        guard let first = tempos.first, let data = tempoData(first) else { throw Failure.unsupportedTempoMap("the tempo track has no event to pattern a change on") }
        guard tick > first.tick, tick < Regions.maxTick else {
            throw Failure.outOfRange("a tempo change goes after the first tempo event (tick \(first.tick)) and before tick \(Regions.maxTick)")
        }
        guard !tempos.contains(where: { $0.tick == tick }) else { throw Failure.outOfRange("the map already has a tempo event at tick \(tick)") }
        let points = tempos.map { (tick: $0.tick, bpm: Double(Self.u32(bytes, tempoData($0)!)) / Tempo.scale) }
        let origin = (tick: first.tick, word: Self.u32(bytes, data + TempoMapLayout.timeAt))
        var head = Array(bytes[first.head..<(first.head + 16)])
        Self.put32(&head, 0, Tempo.eventType)
        Self.put32(&head, 4, tick)
        for i in 8..<12 { head[i] = 0 }
        head[15] = 1
        var line = Array(bytes[data..<(data + 16)])
        Self.put32(&line, 0, Int((bpm * Tempo.scale).rounded()))
        line[6] = 0x40; line[7] = Regions.dataLine
        Self.put32(&line, TempoMapLayout.timeAt, Self.timeWord(points, origin: origin, at: tick))
        for i in 12..<16 { line[i] = 0 }
        let sorted = (evs + [(head, [line])]).enumerated().sorted { a, b in
            Self.tick(a.element.head) != Self.tick(b.element.head) ? Self.tick(a.element.head) < Self.tick(b.element.head) : a.offset < b.offset
        }.map(\.element)
        self = try replacingPayload(of: track, with: Self.joined(sorted, tail))
    }

    // MARK: - Region duplicate (logicxkit midi_edit.copy_region / region_edit.split_region)

    enum RegionRegistry {
        static let tag = "gnoS", slotType = 0x17, listIDs = [4, 8], uuidStride = 24, timeStride = 16, maxID = 4096
        static let firstSlot = 20, slotStep = 4, maxSeqID = 512, seqIDAt = 8, fadesAt = 72, selectedAt = 15
        static let editedBit: UInt8 = 0x01
    }

    private func isEntryWord(_ p: [UInt8], _ at: Int, _ kind: Int) -> Bool {
        at >= 0 && at + 8 <= p.count && Self.u32(p, at) == kind && Self.u32(p, at + 4) < RegionRegistry.maxID
    }

    /// Offsets of the longest chain (two or more) of `kind` entries exactly `stride` apart.
    func registryRun(_ p: [UInt8], kind: Int, stride: Int) -> [Int] {
        var best: [Int] = [], s = 0
        while s + stride <= p.count {
            if isEntryWord(p, s, kind) && !isEntryWord(p, s - stride, kind) {
                var chain = [s]
                while isEntryWord(p, chain[chain.count - 1] + stride, kind) { chain.append(chain[chain.count - 1] + stride) }
                if chain.count >= 2 {
                    if chain.count > best.count { best = chain }
                    s = chain[chain.count - 1] + stride
                    continue
                }
            }
            s += 4
        }
        return best
    }

    private static func slotValue(_ slot: Int, _ uuid: [UInt8], _ stride: Int) -> [UInt8] {
        var head = [UInt8](repeating: 0, count: 8)
        put32(&head, 0, RegionRegistry.slotType); put32(&head, 4, slot)
        return head + (stride == RegionRegistry.uuidStride ? uuid : timeFields(uuid))
    }

    /// The song record with a slot pair registered for a new region sequence, as Logic adds one
    /// (logicxkit `register_slot`): filled in when the runs hold the slot, else inserted in slot
    /// order or appended past the last one with every skipped multiple of 4; then the arrange and
    /// flat lists re-stamped.
    func registeringSlot(_ payload: [UInt8], slot: Int, uuid: [UInt8] = LogicProjectData.freshUUID()) throws -> [UInt8] {
        var g = payload
        for width in [RegionRegistry.uuidStride, RegionRegistry.timeStride] {
            let run = registryRun(g, kind: RegionRegistry.slotType, stride: width)
            guard let lastAt = run.last else { throw Failure.outOfRange("the song record holds no slot registry to extend; not duplicated") }
            if let at = run.first(where: { Self.u32(g, $0 + 4) == slot }) {
                let v = Self.slotValue(slot, uuid, width)
                g.replaceSubrange((at + 8)..<(at + 8 + v.count - 8), with: v[8...])
                continue
            }
            let last = Self.u32(g, lastAt + 4)
            if slot > last {
                let new = stride(from: last + 4, through: slot, by: 4).flatMap { s in Self.slotValue(s, s == slot ? uuid : Self.freshUUID(), width) }
                g.insert(contentsOf: new, at: lastAt + width)
            } else {
                let at = run.first { Self.u32(g, $0 + 4) > slot } ?? lastAt + width
                g.insert(contentsOf: Self.slotValue(slot, uuid, width), at: at)
            }
        }
        for id in RegionRegistry.listIDs {
            let run = registryRun(g, kind: RegionRegistry.slotType, stride: RegionRegistry.timeStride)
            if let at = run.first(where: { Self.u32(g, $0 + 4) == id }) {
                g.replaceSubrange((at + 8)..<(at + 16), with: Self.timeFields(Self.freshUUID()))
            }
        }
        return g
    }

    /// Duplicates a MIDI region to absolute `tick` by cloning its own Logic-written blocks: the
    /// sequence triple (`qeSM`, its zero-size `karT`, `qSvE`) on the lowest free slot from 20 with
    /// the lowest free sequence id, its start word moved; its song-container entry with the new
    /// start and slot, loop, edited mark, selection and fades cleared, placed in tick order; and
    /// the slot registered in the song record. The new triple goes after the last region-range
    /// triple following the container, where Logic's own add puts it.
    mutating func duplicateRegion(_ which: String, toTick tick: Int) throws {
        let r = try editableRegion(which, "duplicating", needsNoOffset: true)
        guard tick >= Regions.barOne, tick - Regions.barOne + Regions.entryBarOne < Regions.maxTick else {
            throw Failure.outOfRange("a region starts at or after bar 1 (tick 38400) and before tick \(Regions.maxTick)")
        }
        guard let song = songContainer(), let src = r.sequence else { throw Failure.unknownRegion(which) }
        let idx = Dictionary(uniqueKeysWithValues: records.enumerated().map { ($1.start, $0) })
        guard let qi = idx[src.header.start], let ei = idx[src.events.start], let songStart = idx[song.header.start] else {
            throw Failure.outOfRange("region \(which)'s records were not found")
        }
        let seqs = sequences()
        let usedSlots = Set(seqs.map { Self.u16(bytes, $0.header.start + Markers.slotAt) })
        var slot = RegionRegistry.firstSlot
        while usedSlots.contains(slot) { slot += RegionRegistry.slotStep }
        guard slot < 1024 else { throw Failure.outOfRange("no free sequence slot below 1024") }
        let usedIDs = Set(seqs.map { Self.u32(bytes, $0.header.payload + RegionRegistry.seqIDAt) })
        guard let seqID = (1..<RegionRegistry.maxSeqID).first(where: { !usedIDs.contains($0) }) else { throw Failure.outOfRange("no free sequence id") }
        func raw(_ i: Int) -> [UInt8] { Array(bytes[records[i].start..<records[i].end]) }
        func slotted(_ b: [UInt8]) -> [UInt8] { var b = b; b[10] = UInt8(slot & 0xFF); b[11] = UInt8(slot >> 8); return b }
        var qesm = slotted(raw(qi))
        Self.put32(&qesm, Self.recordHeader + RegionRegistry.seqIDAt, seqID)
        Self.put32(&qesm, nameEnd(src.header) - src.header.start + Regions.startAfterName, tick - Regions.barOne)
        let marker: [UInt8]? = qi + 1 < ei && records[qi + 1].tag == "karT" && records[qi + 1].payloadSize == 0 ? slotted(raw(qi + 1)) : nil
        guard let marker else { throw Failure.outOfRange("region \(which)'s sequence has no marker record to clone") }
        var qsve = slotted(raw(ei))
        qsve[14] = UInt8(seqID & 0xFF); qsve[15] = UInt8(seqID >> 8)
        // The entry, cloned from the source's.
        let (evs, tail) = try split(song.events)
        var offsets: [Int] = [], off = song.events.payload
        for e in evs { offsets.append(off); off += 16 * (1 + e.lines.count) }
        guard let k = offsets.firstIndex(of: r.entryHead) else { throw Failure.outOfRange("region \(which)'s entry was not found") }
        var entry = evs[k].head + evs[k].lines.prefix(4).flatMap { $0 }
        Self.put32(&entry, Regions.tickAt, tick - Regions.barOne + Regions.entryBarOne)
        entry[Regions.flagsAt] &= ~(Regions.loopBit | RegionRegistry.editedBit)
        Self.put32(&entry, 28, Regions.maxTick)
        entry[RegionRegistry.selectedAt] = 0
        for i in RegionRegistry.fadesAt..<(RegionRegistry.fadesAt + 8) { entry[i] = 0 }
        Self.put32(&entry, Regions.slotAt, slot)
        let newEvent: EventLines = (Array(entry[0..<16]), (1...4).map { Array(entry[(16 * $0)..<(16 * $0 + 16)]) })
        var placed = evs
        placed.insert(newEvent, at: placed.firstIndex { Self.tick($0.head) > Self.tick(newEvent.head) } ?? placed.count)
        let songIdx = idx[song.events.start]!
        // Where Logic's add puts a new region triple.
        let anchor = seqs.filter { Self.u16(bytes, $0.header.start + Markers.slotAt) < 1024 && $0.header.start > song.header.start }
            .compactMap { idx[$0.events.start] }.max() ?? ei
        guard let gi = records.firstIndex(where: { $0.tag == RegionRegistry.tag }) else { throw Failure.outOfRange("the project has no song record") }
        var raws: [[UInt8]] = []
        for i in records.indices {
            var b = raw(i)
            if i == songIdx {
                let payload = Self.joined(placed, tail)
                Self.put32(&b, 28, payload.count)
                b = Array(b[0..<Self.recordHeader]) + payload
            } else if i == gi {
                let payload = try registeringSlot(Array(b[Self.recordHeader...]), slot: slot)
                Self.put32(&b, 28, payload.count)
                b = Array(b[0..<Self.recordHeader]) + payload
            }
            raws.append(b)
            if i == anchor { raws += [qesm, marker, qsve] }
        }
        _ = songStart
        self = try reassembled(raws)
    }

    // MARK: - Audio files and WAV import (logicxkit regions/audio_regions.py, audio_write.py)

    enum Audio {
        static let fileTag = "lFuA", regionTag = "gRuA"
        static let entryPieceAt = 40, entryOrdinalAt = 44
        static let nameCountAt = 8, nameAt = 10
        static let pathAt = 138, sizeAt = 406, formatAt = 456, offsetAt = 464, framesAt = 468, rateAt = 476
        static let channelsAt = 480, bitsAt = 482, regionCountAt = 508, ordinalAt = 512, linkAt = 518
        static let fileCurrentAt = 7, fileChannelsAt = 400, folderLength = 256, lastLink = 0xFFFF_FFFF
        static let regionMuteAt = 5, regionMuteBit: UInt8 = 0x02, regionOffsetAt = 6, regionFramesAt = 22, regionNameAt = 74
        static let regionCurrentAt = 38, regionTimeAt = 42, regionUUIDFromEnd = 47, regionPieceAt = 130, pieceAfterName = 48
        static let registryKind = 0x0B, neighbours = (0x0A, 0x0C)
        static let selectedBit: UInt8 = 0x80
    }

    /// An audio file record's `LFUA` magic, absolute: past the UTF-16 name.
    func fileMagic(_ r: Record) -> Int { r.payload + Audio.nameAt + 2 * Self.u16(bytes, r.payload + Audio.nameCountAt) }

    func fileName(_ r: Record) -> String {
        String(decoding: stride(from: r.payload + Audio.nameAt, to: fileMagic(r), by: 2).map { UInt16(Self.u16(bytes, $0)) }, as: UTF16.self)
    }

    /// The region record an audio entry names: `(+44 slot, +40 piece)` = record `(slot, owner)`.
    func audioRegionRecord(entryHead: Int) -> Record? {
        let slot = Self.u32(bytes, entryHead + Audio.entryOrdinalAt), piece = Self.u16(bytes, entryHead + Audio.entryPieceAt)
        return records.first { $0.tag == Audio.regionTag && Self.u16(bytes, $0.start + Markers.slotAt) == slot && $0.owner == piece }
    }

    func audioRegionName(entryHead: Int) -> String {
        guard let r = audioRegionRecord(entryHead: entryHead), r.payload + Audio.regionNameAt + 2 <= r.end else { return "" }
        let n = Self.u16(bytes, r.payload + Audio.regionNameAt), at = r.payload + Audio.regionNameAt + 2
        guard at + n <= r.end else { return "" }
        return String(decoding: bytes[at..<(at + n)], as: UTF8.self)
    }

    /// `(offset, word)` of the kind-0x0b audio-region registry entries in one run, and where the
    /// next goes (a lone one sits between the 0x0a and 0x0c runs).
    private func audioRegistered(_ g: [UInt8], _ width: Int) -> (own: [(Int, Int)], next: Int?) {
        var own = registryRun(g, kind: Audio.registryKind, stride: width).map { ($0, Self.u32(g, $0 + 4)) }
        if own.isEmpty {
            let before = registryRun(g, kind: Audio.neighbours.0, stride: width), after = registryRun(g, kind: Audio.neighbours.1, stride: width)
            let at: Int, lone: Int
            if let a = after.first { at = a; lone = a - width } else if let b = before.last { at = b + width; lone = at } else { return ([], nil) }
            guard lone >= 0, lone + 8 <= g.count, Self.u32(g, lone) == Audio.registryKind else { return ([], at) }
            own = [(lone, Self.u32(g, lone + 4))]
        }
        return (own, own[own.count - 1].0 + width)
    }

    /// How many audio files the project holds, when laid out as Logic's own imports leave them:
    /// file records, region records, entries and registry pairs numbered 0, 4, 8... in file order.
    func measuredAudioCount() throws -> Int {
        let files = records.filter { $0.tag == Audio.fileTag }
        let n = files.count, words = (0..<n).map { 4 * $0 }
        let entryWords = Set((songContainer().map { events(of: $0.events) } ?? []).filter { $0.type == Regions.audioEntry && $0.lines.count >= 4 }
            .map { Self.u32(bytes, $0.head + Audio.entryOrdinalAt) }).sorted()
        let regionSlots = Set(records.filter { $0.tag == Audio.regionTag }.map { Self.u16(bytes, $0.start + Markers.slotAt) }).sorted()
        let chain = files.map { (Self.u32(bytes, fileMagic($0) + Audio.ordinalAt), Self.u32(bytes, fileMagic($0) + Audio.linkAt)) }
        let wantChain = (0..<n).map { ($0 + 1, $0 + 1 < n ? 4 * ($0 + 1) : Audio.lastLink) }
        let g = records.first { $0.tag == RegionRegistry.tag }.map { Array(bytes[$0.payload..<$0.end]) } ?? []
        let registered = [RegionRegistry.uuidStride, RegionRegistry.timeStride].allSatisfy { audioRegistered(g, $0).own.map(\.1) == words }
        guard n > 0, entryWords == words, files.map({ Self.u16(bytes, $0.start + Markers.slotAt) }) == words, regionSlots == words,
              chain.map(\.0) == wantChain.map(\.0), chain.map(\.1) == wantChain.map(\.1), registered else {
            throw Failure.outOfRange("the project's audio regions are not in the layout Logic's own imports were measured on (file records, region records and entries numbered 0, 4, 8, ... in file order, at least one), so there is no Logic-saved audio block to clone; import it in Logic")
        }
        return n
    }

    struct WAVInfo: Equatable {
        let size: Int, dataOffset: Int, frames: Int, rate: Int, channels: Int, bits: Int
    }

    static func wavInfo(_ raw: [UInt8]) throws -> WAVInfo {
        guard raw.count >= 12, Array(raw[0..<4]) == Array("RIFF".utf8), Array(raw[8..<12]) == Array("WAVE".utf8) else {
            throw Failure.outOfRange("not a RIFF WAVE file")
        }
        var pos = 12, fmt: (Int, Int, Int, Int, Int)?, data: (Int, Int)?
        while pos + 8 <= raw.count {
            let tag = String(decoding: raw[pos..<(pos + 4)], as: UTF8.self), size = u32(raw, pos + 4)
            if tag == "fmt ", pos + 24 <= raw.count {
                fmt = (u16(raw, pos + 8), u16(raw, pos + 10), u32(raw, pos + 12), u16(raw, pos + 20), u16(raw, pos + 22))
            } else if tag == "data" { data = (pos + 8, size); break }
            pos += 8 + size + (size & 1)
        }
        guard let fmt, let data, fmt.3 > 0 else { throw Failure.outOfRange("the WAV has no fmt or data chunk") }
        guard fmt.0 == 1 else { throw Failure.outOfRange("only PCM WAV is imported (format tag \(fmt.0))") }
        guard data.1 <= raw.count - data.0 else {
            throw Failure.outOfRange("the WAV's data chunk claims \(data.1) bytes but the file holds \(raw.count - data.0) after its header (truncated or streamed)")
        }
        return WAVInfo(size: raw.count, dataOffset: data.0, frames: data.1 / fmt.3, rate: fmt.2, channels: fmt.1, bits: fmt.4)
    }

    static func uuidTime(_ u: [UInt8]) -> UInt64 {
        timeFields(u).enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
    }

    /// Imports a WAV as a new audio region at `tick` on the track of audio region `which`, by
    /// cloning the project's own last file and region records and that region's entry (logicxkit
    /// `add_audio_region`, which uses a packaged Logic save instead): the file record gets the
    /// WAV's name (UTF-16), `folder`, size, format, frames, rate, channels and bits; the region
    /// record its name, frames and a fresh UUID; the earlier records stop being current; the
    /// entry is the only selected one; the registry gains the kind-0x0b pair. The WAV must be at
    /// the project's rate (the donor file's): Logic converts on import and this does not. The
    /// caller copies the file into `folder`.
    mutating func importWAV(onTrackOf which: String, atTick tick: Int, name fileName: String, wav: [UInt8], folder: String,
                            uuid: [UInt8] = LogicProjectData.freshUUID()) throws {
        let donorRegion = try regionEntry(which)
        guard donorRegion.kind == .audio else { throw Failure.outOfRange("region \(which) is not an audio region; a WAV goes on an audio track, named by one of its regions") }
        guard tick >= Regions.barOne, tick - Regions.barOne + Regions.entryBarOne < Regions.maxTick else {
            throw Failure.outOfRange("a region starts at or after bar 1 (tick 38400) and before tick \(Regions.maxTick)")
        }
        let info = try Self.wavInfo(wav)
        let ordinal = try measuredAudioCount()
        let files = records.filter { $0.tag == Audio.fileTag }
        guard let donorFile = files.last, let donorRec = records.last(where: { $0.tag == Audio.regionTag }), let song = songContainer() else {
            throw Failure.outOfRange("no Logic-saved audio records to clone")
        }
        let rate = Self.u32(bytes, fileMagic(donorFile) + Audio.rateAt)
        guard info.rate == rate else { throw Failure.outOfRange("the WAV is at \(info.rate) Hz; the project's audio is at \(rate) Hz and Logic would convert it") }
        let nfd = fileName.decomposedStringWithCanonicalMapping
        guard !files.contains(where: { self.fileName($0) == nfd }) else {
            throw Failure.outOfRange("the project already holds an audio file named \(nfd); rename the WAV before importing it")
        }
        let units = Array(nfd.utf16), folderBytes = Array(folder.utf8)
        guard !units.isEmpty, units.count <= 0xFFFF, folderBytes.count < Audio.folderLength else {
            throw Failure.outOfRange("the WAV name or media folder path does not fit the file record")
        }
        // File record.
        let fp = Array(bytes[donorFile.payload..<donorFile.end]), magic = fileMagic(donorFile) - donorFile.payload
        let count: [UInt8] = [UInt8(units.count & 0xFF), UInt8(units.count >> 8)]
        let utf16: [UInt8] = units.flatMap { (u: UInt16) -> [UInt8] in [UInt8(u & 0xFF), UInt8(u >> 8)] }
        var body: [UInt8] = Array(fp[0..<Audio.nameCountAt])
        body += count
        body += utf16
        body += Array(fp[magic...])
        let m = Audio.nameAt + 2 * units.count
        body.replaceSubrange((m + Audio.pathAt)..<(m + Audio.pathAt + Audio.folderLength),
                             with: folderBytes + [UInt8](repeating: 0, count: Audio.folderLength - folderBytes.count))
        body[m + Audio.fileCurrentAt] = 1
        body[m + Audio.fileChannelsAt] = UInt8(info.channels & 0xFF)
        Self.put32(&body, m + Audio.sizeAt, info.size)
        body.replaceSubrange((m + Audio.formatAt)..<(m + Audio.formatAt + 4), with: Array("EVAW".utf8))
        Self.put32(&body, m + Audio.offsetAt, info.dataOffset)
        Self.put32(&body, m + Audio.framesAt, info.frames)
        Self.put32(&body, m + Audio.rateAt, info.rate)
        body[m + Audio.channelsAt] = UInt8(info.channels & 0xFF); body[m + Audio.channelsAt + 1] = UInt8(info.channels >> 8)
        body[m + Audio.bitsAt] = UInt8(info.bits & 0xFF); body[m + Audio.bitsAt + 1] = UInt8(info.bits >> 8)
        Self.put32(&body, m + Audio.ordinalAt, ordinal + 1)
        Self.put32(&body, m + Audio.linkAt, Audio.lastLink)
        Self.put32(&body, m + Audio.regionCountAt, 1)
        var fileRec = Array(bytes[donorFile.start..<donorFile.payload])
        Self.put32(&fileRec, 28, body.count)
        fileRec[10] = UInt8((4 * ordinal) & 0xFF); fileRec[11] = UInt8((4 * ordinal) >> 8)
        fileRec += body
        // Region record.
        let rp = Array(bytes[donorRec.payload..<donorRec.end])
        let oldN = Self.u16(rp, Audio.regionNameAt), regionName = Array(((fileName as NSString).deletingPathExtension).utf8)
        var rb = Array(rp[0..<Audio.regionNameAt]) + [UInt8(regionName.count & 0xFF), UInt8(regionName.count >> 8)] + regionName
            + [UInt8](repeating: 0, count: regionName.count % 2) + Array(rp[(Audio.regionNameAt + 2 + oldN + oldN % 2)...])
        Self.put32(&rb, Audio.regionFramesAt, info.frames)
        Self.put32(&rb, Audio.regionOffsetAt, 0)
        rb[Audio.regionMuteAt] &= ~Audio.regionMuteBit
        rb[Audio.regionCurrentAt] = 1
        rb[Audio.regionPieceAt] = 0; rb[Audio.regionPieceAt + 1] = 0
        let pieceAt = Audio.regionNameAt + 2 + regionName.count + regionName.count % 2 + Audio.pieceAfterName
        if pieceAt < rb.count - Audio.regionUUIDFromEnd { rb[pieceAt] = 0 }
        let uEnd = rb.count - Audio.regionUUIDFromEnd
        let oldUUID = Array(rb[uEnd..<(uEnd + 16)])
        rb.replaceSubrange(uEnd..<(uEnd + 16), with: uuid)
        let oldTime = (0..<8).reduce(UInt64(0)) { $0 | UInt64(rb[Audio.regionTimeAt + $1]) << (8 * UInt64($1)) }
        let newTime = oldTime &+ Self.uuidTime(uuid) &- Self.uuidTime(oldUUID)
        for k in 0..<8 { rb[Audio.regionTimeAt + k] = UInt8((newTime >> (8 * UInt64(k))) & 0xFF) }
        var regionRec = Array(bytes[donorRec.start..<donorRec.payload])
        Self.put32(&regionRec, 28, rb.count)
        regionRec[10] = UInt8((4 * ordinal) & 0xFF); regionRec[11] = UInt8((4 * ordinal) >> 8)
        regionRec[14] = 0; regionRec[15] = 0
        regionRec += rb
        // Entry: the donor region's, as the only selected one.
        let parts = try split(song.events)
        var evs = parts.events
        let tail = parts.tail
        var offsets: [Int] = [], off = song.events.payload
        for e in evs { offsets.append(off); off += 16 * (1 + e.lines.count) }
        guard let k = offsets.firstIndex(of: donorRegion.entryHead) else { throw Failure.outOfRange("region \(which)'s entry was not found") }
        var entry = evs[k].head + evs[k].lines.prefix(4).flatMap { $0 }
        Self.put32(&entry, Regions.tickAt, tick - Regions.barOne + Regions.entryBarOne)
        entry[Regions.muteAt] &= ~Regions.muteBit
        entry[Regions.flagsAt] &= ~(Regions.loopBit | RegionRegistry.editedBit)
        Self.put32(&entry, 28, Regions.maxTick)
        for i in RegionRegistry.fadesAt..<(RegionRegistry.fadesAt + 8) { entry[i] = 0 }
        Self.put32(&entry, Audio.entryOrdinalAt, 4 * ordinal)
        entry[Audio.entryPieceAt] = 0; entry[Audio.entryPieceAt + 1] = 0
        entry[RegionRegistry.selectedAt] |= Audio.selectedBit
        for i in evs.indices where evs[i].head[0] == UInt8(Regions.midiEntry) || evs[i].head[0] == UInt8(Regions.audioEntry) {
            evs[i].head[RegionRegistry.selectedAt] &= ~Audio.selectedBit
        }
        let newEvent: EventLines = (Array(entry[0..<16]), (1...4).map { Array(entry[(16 * $0)..<(16 * $0 + 16)]) })
        evs.insert(newEvent, at: evs.firstIndex { Self.tick($0.head) > Self.tick(newEvent.head) } ?? evs.count)
        // RegionRegistry pair.
        guard let gi = records.firstIndex(where: { $0.tag == RegionRegistry.tag }) else { throw Failure.outOfRange("the project has no song record") }
        var g = Array(bytes[records[gi].payload..<records[gi].end])
        for (width, value) in [(RegionRegistry.uuidStride, uuid), (RegionRegistry.timeStride, Self.timeFields(uuid))] {
            guard let at = audioRegistered(g, width).next else { throw Failure.outOfRange("the song record holds no audio-region registry run to extend") }
            var head = [UInt8](repeating: 0, count: 8)
            Self.put32(&head, 0, Audio.registryKind); Self.put32(&head, 4, 4 * ordinal)
            g.insert(contentsOf: head + value, at: at)
        }
        let songIdx = records.firstIndex { $0.start == song.events.start }!
        let lastFileIdx = records.lastIndex { $0.tag == Audio.fileTag }!
        let anchor = records.lastIndex { $0.tag == Audio.fileTag || $0.tag == Audio.regionTag }!
        var raws: [[UInt8]] = []
        for (i, r) in records.enumerated() {
            var b = Array(bytes[r.start..<r.end])
            func payload(_ p: [UInt8]) { Self.put32(&b, 28, p.count); b = Array(b[0..<Self.recordHeader]) + p }
            if i == songIdx { payload(Self.joined(evs, tail)) }
            else if i == gi { payload(g) }
            else if r.tag == Audio.fileTag {
                let mm = fileMagic(r) - r.start
                b[mm + Audio.fileCurrentAt] = 0
                if i == lastFileIdx { Self.put32(&b, mm + Audio.linkAt, 4 * ordinal) }
            } else if r.tag == Audio.regionTag { b[Self.recordHeader + Audio.regionCurrentAt] = 0 }
            raws.append(b)
            if i == anchor { raws += [fileRec, regionRec] }
        }
        self = try reassembled(raws)
    }

    /// A new MIDI region at `tick` holding `notes`, on the track of MIDI region `donor`: the donor
    /// duplicated (`duplicateRegion`), its length set to the notes' span rounded up to whole bars
    /// of 4/4, its notes replaced. The donor's controllers and program changes come along.
    mutating func importMIDIRegion(onTrackOf donor: String, atTick tick: Int, notes: [ImportedNote]) throws {
        guard !notes.isEmpty else { throw Failure.outOfRange("the import holds no notes") }
        let before = Set(regions().map(\.slot))
        var next = self
        try next.duplicateRegion(donor, toTick: tick)
        guard let copy = next.regions().first(where: { !before.contains($0.slot) }), let s = copy.sequence else {
            throw Failure.outOfRange("the new region did not read back")
        }
        let bar = 4 * Regions.ppq
        let span = notes.map { $0.tick + $0.length }.max() ?? bar
        var word = [UInt8](repeating: 0, count: 4)
        Self.put32(&word, 0, max(bar, (span + bar - 1) / bar * bar))
        next.overwrite(at: next.nameEnd(s.header) + Regions.lengthAfterName, with: word)
        try next.replaceNotes("#\(copy.index)", with: notes)
        self = next
    }
}
