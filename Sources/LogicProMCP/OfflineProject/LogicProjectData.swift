import Foundation

/// The record stream of a closed project's `ProjectData` (#1906 phase 3).
///
/// Layout, read from Logic's own saves (format facts cross-checked against logicxkit's
/// EVIDENCE.md, implementation our own): a 24-byte file header whose u32 at 0x10 is the file size
/// less 24, then records to the end of the file. A record is a 36-byte header (tag at +0, owner at
/// +14, key at +18, payload size at +28) and its payload. Every edit here rewrites bytes in place
/// inside blocks Logic itself saved; nothing is synthesized and no record changes length.
struct LogicProjectData: Equatable {
    static let signature: [UInt8] = [0x23, 0x47, 0xC0, 0xAB]
    static let bodyStart = 24
    static let recordHeader = 36
    /// File formats whose edits were re-saved by Logic as written. 2514 is what Logic 13 writes;
    /// a project in another format must be opened and saved in Logic first.
    static let supportedFileFormats: Set<Int> = [2514]

    struct Record: Equatable {
        let tag: String
        let owner: Int
        let key: Int
        let start: Int
        let end: Int
        var payload: Int { start + LogicProjectData.recordHeader }
        var payloadSize: Int { end - payload }
    }

    enum Failure: Error, Equatable, CustomStringConvertible {
        case notAProject(String)
        case unsupportedFormat(Int)
        case unknownChannel(String)
        case unknownRegion(String)
        case ambiguousRegion(String, Int)
        case outOfRange(String)
        case unsupportedTempoMap(String)
        /// A field whose bytes no Logic-written save has confirmed; refused, never guessed.
        case unconfirmed(String, String)

        var description: String {
            switch self {
            case .notAProject(let why): return "not a Logic project file: \(why)"
            case .unsupportedFormat(let f):
                return "file format \(f) is not one whose offline edits Logic re-saved as written; open and save the project in the current Logic first"
            case .unknownChannel(let label): return "no in-use mixer channel labelled \(label)"
            case .unknownRegion(let name): return "no MIDI region named \(name)"
            case .ambiguousRegion(let name, let n): return "\(n) MIDI regions are named \(name); rename one first"
            case .outOfRange(let why): return why
            case .unsupportedTempoMap(let why): return why
            case .unconfirmed(let field, let why): return "\(field) is not supported offline: \(why)"
            }
        }
    }

    /// In-place byte edits only (same length); a length change goes through `replacingPayload`.
    internal(set) var bytes: [UInt8]
    private(set) var records: [Record]

    init(bytes: [UInt8]) throws {
        guard bytes.count >= Self.bodyStart, Array(bytes[0..<4]) == Self.signature else {
            throw Failure.notAProject("no signature")
        }
        let total = Self.u32(bytes, 0x10)
        guard total == bytes.count - Self.bodyStart else {
            throw Failure.notAProject("header counts \(total) bytes, file holds \(bytes.count - Self.bodyStart)")
        }
        var out: [Record] = []
        var pos = Self.bodyStart
        while pos + Self.recordHeader <= bytes.count {
            let end = pos + Self.recordHeader + Self.u32(bytes, pos + 28)
            guard end <= bytes.count else { break }
            out.append(Record(
                tag: String(decoding: bytes[pos..<pos + 4], as: UTF8.self),
                owner: Self.u16(bytes, pos + 14), key: Self.u16(bytes, pos + 18), start: pos, end: end))
            pos = end
        }
        guard pos == bytes.count else {
            throw Failure.notAProject("record walk stopped at \(pos) of \(bytes.count) bytes")
        }
        self.bytes = bytes
        self.records = out
    }

    var fileFormat: Int { Self.u16(bytes, 4) }

    func requireSupportedFormat() throws {
        guard Self.supportedFileFormats.contains(fileFormat) else { throw Failure.unsupportedFormat(fileFormat) }
    }

    // MARK: - Mixer channels (`OCuA`)

    /// Payload offsets in a mixer channel record. The fader is an 8.24 fixed-point position at
    /// +116 (its integer part repeated at +85 and as the word's own high byte +119), pan a byte
    /// at +89 with 64 centre, mute bit 0 of +90, solo bit 0 of +88, the label at +60.
    enum Channel {
        static let tag = "OCuA"
        static let faderWordAt = 116, faderByteAt = 85, panAt = 89, muteAt = 90, soloAt = 88
        static let labelAt = 60, labelMax = 32, inUseAt = 24, minPayload = 200
        static let unity = 90.0, top = 127.0, topDB = 6.0, fixedOne = Double(1 << 24)
    }

    struct ChannelState: Equatable {
        let label: String
        let owner: Int
        let faderWord: Int
        let pan: Int          // -64 ... 63
        let mute: Bool
        let solo: Bool
        var faderDB: Double? { LogicProjectData.decibels(faderWord: faderWord) }
    }

    static func faderWord(decibels db: Double) throws -> Int {
        if db == -.infinity { return 0 }
        guard db.isFinite, db <= Channel.topDB else {
            throw Failure.outOfRange("a fader level is -inf or a number of dB up to \(Channel.topDB)")
        }
        return Int(min(Channel.unity * pow(10, db / 40), Channel.top) * Channel.fixedOne)
    }

    static func decibels(faderWord: Int) -> Double? {
        faderWord == 0 ? nil : 40 * log10(Double(faderWord) / Channel.fixedOne / Channel.unity)
    }

    private func isMixerChannel(_ r: Record) -> Bool {
        r.tag == Channel.tag && r.key == 0xFFFF && r.payloadSize > Channel.minPayload
    }

    /// In-use channels by label, each read from its owner's longest record (the short ones are
    /// stubs with no mixer state).
    func channels() -> [ChannelState] {
        var best: [Int: Record] = [:]
        for r in records where isMixerChannel(r) {
            if let b = best[r.owner], b.payloadSize >= r.payloadSize { continue }
            best[r.owner] = r
        }
        return best.values.sorted { $0.owner < $1.owner }.compactMap { r in
            let p = r.payload
            guard bytes[p + Channel.inUseAt] == 1, bytes[p + Channel.inUseAt + 1] == 1 else { return nil }
            let raw = bytes[(p + Channel.labelAt)..<(p + Channel.labelAt + Channel.labelMax)]
            let label = String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            return ChannelState(
                label: label, owner: r.owner, faderWord: Self.u32(bytes, p + Channel.faderWordAt),
                pan: Int(bytes[p + Channel.panAt]) - 64,
                mute: bytes[p + Channel.muteAt] & 1 == 1, solo: bytes[p + Channel.soloAt] & 1 == 1)
        }
    }

    func channel(_ label: String) throws -> ChannelState {
        let matches = channels().filter { $0.label == label }
        guard matches.count == 1, let c = matches.first else { throw Failure.unknownChannel(label) }
        return c
    }

    /// Rewrites every mixer record the channel's owner has, not just the longest: Logic keeps the
    /// state in each copy, and a stale one left behind is how a value springs back.
    private mutating func editChannel(_ label: String, _ body: (inout [UInt8], Int) -> Void) throws {
        let owner = try channel(label).owner
        for r in records where isMixerChannel(r) && r.owner == owner { body(&bytes, r.payload) }
    }

    mutating func setFader(_ label: String, decibels db: Double) throws {
        let word = try Self.faderWord(decibels: db)
        try editChannel(label) { b, p in
            Self.put32(&b, p + Channel.faderWordAt, word)
            b[p + Channel.faderByteAt] = UInt8(word >> 24)
        }
    }

    mutating func setPan(_ label: String, _ pan: Int) throws {
        guard (-64...63).contains(pan) else { throw Failure.outOfRange("a pan is -64 (left) to 63 (right)") }
        try editChannel(label) { b, p in b[p + Channel.panAt] = UInt8(pan + 64) }
    }

    mutating func setMute(_ label: String, _ on: Bool) throws {
        try editChannel(label) { b, p in b[p + Channel.muteAt] = (b[p + Channel.muteAt] & ~1) | (on ? 1 : 0) }
    }

    mutating func setSolo(_ label: String, _ on: Bool) throws {
        try editChannel(label) { b, p in b[p + Channel.soloAt] = (b[p + Channel.soloAt] & ~1) | (on ? 1 : 0) }
    }

    // MARK: - Sequences, events, tempo, MIDI

    /// A sequence is a `qeSM` record followed by its events' `qSvE` record. Events are 16-byte
    /// lines: a line whose byte 7 has bit 7 clear starts an event (type u16 at +0, tick u32 at
    /// +4), one with it set continues the event before it; type 0xF1 ends the sequence.
    struct Event: Equatable {
        let type: Int
        let tick: Int
        let head: Int          // absolute offset of the head line
        let lines: [Int]       // absolute offsets of its continuation lines
    }

    struct Sequence: Equatable {
        let header: Record     // qeSM
        let events: Record     // qSvE
    }

    func sequences() -> [Sequence] {
        var out: [Sequence] = []
        var open: Record?
        for r in records {
            if r.tag == "qeSM" { open = r } else if r.tag == "qSvE", let h = open {
                out.append(Sequence(header: h, events: r))
                open = nil
            }
        }
        return out
    }

    func events(of record: Record) -> [Event] {
        var out: [Event] = []
        var off = record.payload
        while off + 16 <= record.end {
            if bytes[off + 7] & 0x80 != 0 {
                if let last = out.popLast() {
                    out.append(Event(type: last.type, tick: last.tick, head: last.head, lines: last.lines + [off]))
                }
            } else {
                let type = Self.u16(bytes, off)
                if type == 0xF1 { break }
                out.append(Event(type: type, tick: Self.u32(bytes, off + 4), head: off, lines: []))
            }
            off += 16
        }
        return out
    }

    // Tempo: the tempo track's events are type 0x60 with bpm x 10000 at the data line's +0; the
    // `gnoS` song record repeats the bar-1 tempo at +110, +114 and +198.
    enum Tempo {
        static let eventType = 0x60, scale = 10_000.0, songTag = "gnoS"
        static let songWords = [110, 114, 198]
        static let minimum = 5.0, maximum = 990.0
    }

    struct TempoMap: Equatable {
        let bpm: Double
        let eventCount: Int
    }

    func tempoTrack() -> (Record, [Event])? {
        for s in sequences() {
            let p = s.events.payload
            guard s.events.payloadSize >= 32, Self.u32(bytes, p) == Tempo.eventType else { continue }
            let bpm = Double(Self.u32(bytes, p + 16)) / Tempo.scale
            guard (Tempo.minimum...Tempo.maximum).contains(bpm) else { continue }
            return (s.events, events(of: s.events).filter { $0.type == Tempo.eventType && !$0.lines.isEmpty })
        }
        return nil
    }

    func tempo() -> TempoMap? {
        guard let (_, evs) = tempoTrack(), let first = evs.min(by: { $0.tick < $1.tick }) else { return nil }
        return TempoMap(bpm: Double(Self.u32(bytes, first.lines[0])) / Tempo.scale, eventCount: evs.count)
    }

    /// Sets a constant tempo. A map with tempo changes is refused: moving its later points means
    /// recomputing their time words, which this editor does not do.
    mutating func setTempo(_ bpm: Double) throws {
        guard bpm.isFinite, (Tempo.minimum...Tempo.maximum).contains(bpm) else {
            throw Failure.outOfRange("a tempo is \(Tempo.minimum) to \(Tempo.maximum) bpm")
        }
        guard let (_, evs) = tempoTrack(), evs.count == 1, let line = evs.first?.lines.first else {
            throw Failure.unsupportedTempoMap("only a project with one constant tempo can be set offline")
        }
        let old = Self.u32(bytes, line)
        let word = Int((bpm * Tempo.scale).rounded())
        Self.put32(&bytes, line, word)
        if let song = records.first(where: { $0.tag == Tempo.songTag }) {
            for at in Tempo.songWords where song.payload + at + 4 <= song.end && Self.u32(bytes, song.payload + at) == old {
                Self.put32(&bytes, song.payload + at, word)
            }
        }
    }

    // MIDI: a region's `qeSM` holds its name at +16 (u16 byte length, UTF-8); its events are
    // MIDI status types. A note head line holds velocity at +11 and pitch at +12; the 0x89 line
    // that follows holds its length at +12.
    struct Note: Equatable {
        let tick: Int
        let pitch: Int
        let velocity: Int
        let channel: Int
        let length: Int
        let at: Int
    }

    struct MIDIRegion: Equatable {
        let name: String
        let notes: [Note]
        /// The region sequence's slot (its `qeSM` header +10), which placements point at.
        var slot: Int = 0
    }

    func sequenceName(_ header: Record) -> String? {
        let n = Self.u16(bytes, header.payload + 16)
        guard header.payload + 18 + n <= header.end else { return nil }
        return String(decoding: bytes[(header.payload + 18)..<(header.payload + 18 + n)], as: UTF8.self)
    }

    /// A MIDI event's type: its status, and in the second byte 0x20 on the controllers of an
    /// imported file (Logic 13; the value is then the whole word at +8, its top 7 bits the 0 to 127).
    static func isMIDI(_ type: Int) -> Bool {
        (0x80...0xEF).contains(type & 0xFF) && (type >> 8 == 0 || type >> 8 == 0x20)
    }

    /// The word at +8 of a note line: the velocity as Logic keeps it, 16 bits scaled up from 0-127
    /// as MIDI 2.0 does. Every note in fourteen Logic 13 projects has it so.
    static func velocityWord(_ velocity: Int) -> Int {
        let low = velocity & 63
        return (velocity << 9 | (velocity > 64 ? low << 3 | low >> 3 : 0)) << 15
    }

    func midiRegions() -> [MIDIRegion] {
        sequences().compactMap { s in
            let evs = events(of: s.events)
            guard !evs.isEmpty, evs.allSatisfy({ Self.isMIDI($0.type) }),
                  evs.contains(where: { $0.type & 0xF0 == 0x90 }) else { return nil }
            guard let name = sequenceName(s.header) else { return nil }
            let notes = evs.filter { $0.type & 0xF0 == 0x90 }.map { e in
                Note(tick: e.tick, pitch: Int(bytes[e.head + 12]), velocity: Int(bytes[e.head + 11]),
                     channel: (e.type & 0x0F) + 1,
                     length: e.lines.first(where: { bytes[$0 + 7] == 0x89 }).map { Self.u32(bytes, $0 + 12) } ?? 0,
                     at: e.head)
            }
            return MIDIRegion(name: name, notes: notes, slot: Self.u16(bytes, s.header.start + Markers.slotAt))
        }
    }

    func region(_ name: String) throws -> MIDIRegion {
        let matches = midiRegions().filter { $0.name == name }
        guard !matches.isEmpty else { throw Failure.unknownRegion(name) }
        guard matches.count == 1, let r = matches.first else { throw Failure.ambiguousRegion(name, matches.count) }
        return r
    }

    mutating func transposeNotes(region name: String, semitones: Int) throws {
        let r = try region(name)
        guard r.notes.allSatisfy({ (0...127).contains($0.pitch + semitones) }) else {
            throw Failure.outOfRange("transposing \(name) by \(semitones) moves a note outside 0-127")
        }
        for n in r.notes { bytes[n.at + 12] = UInt8(n.pitch + semitones) }
    }

    mutating func setNoteVelocity(region name: String, velocity: Int) throws {
        guard (1...127).contains(velocity) else { throw Failure.outOfRange("a velocity is 1 to 127") }
        // A note that has the velocity already keeps the finer value it may hold.
        for n in try region(name).notes where n.velocity != velocity { Self.put32(&bytes, n.at + 8, Self.velocityWord(velocity)) }
    }

    /// A region placed in a container sequence: an 80-byte 0x20 event (head line and four
    /// continuation lines) holding the track object at +16, the length at +28 (0x3FFFFFFF when
    /// open-ended, as Live Loops cells are) and the region sequence's slot at +32. Measured on
    /// Logic 13 saves of the bundled Beat Starter and Drum Machine Designer templates; the entry
    /// tick is reported as written, not converted to a bar.
    struct Placement: Equatable {
        let container: String
        let entryTick: Int
        let length: Int?
        let trackObject: Int
    }

    enum Placements {
        static let eventType = 0x20, objectAt = 16, lengthAt = 28, slotAt = 32, openEnded = 0x3FFF_FFFF
    }

    func placements(ofSlot slot: Int) -> [Placement] {
        var out: [Placement] = []
        for s in sequences() {
            for e in events(of: s.events) where e.type == Placements.eventType && e.lines.count >= 2
                && e.lines[0] == e.head + 16 && e.lines[1] == e.head + 32
                && Self.u32(bytes, e.head + Placements.slotAt) == slot {
                let len = Self.u32(bytes, e.head + Placements.lengthAt)
                out.append(Placement(container: sequenceName(s.header) ?? "", entryTick: e.tick,
                                     length: len == Placements.openEnded ? nil : len,
                                     trackObject: Self.u16(bytes, e.head + Placements.objectAt)))
            }
        }
        return out
    }

    // MARK: - Tempo map and markers

    /// Every tempo event of the tempo track, in time order (bar 1 is tick 38400, 960 per quarter).
    func tempoEvents() -> [(tick: Int, bpm: Double)] {
        guard let (_, evs) = tempoTrack() else { return [] }
        return evs.map { ($0.tick, Double(Self.u32(bytes, $0.lines[0])) / Tempo.scale) }.sorted { $0.tick < $1.tick }
    }

    /// Markers: 0x12 events on the sequence right after the one whose first event is type 0x11.
    /// The event's data line +0 names the slot (record header +10) of its `qSxT` text record, whose
    /// name starts at payload +98 (plain text, or the RTF Logic's own rename writes).
    enum Markers {
        static let trackType = 0x11, markerType = 0x12, textTag = "qSxT", nameAt = 98, slotAt = 10
    }

    struct Marker: Equatable {
        let tick: Int
        let name: String
        let textSlot: Int
        let head: Int
    }

    func markerTrack() -> Record? {
        let seqs = sequences()
        for (k, s) in seqs.dropLast().enumerated() where s.events.payloadSize >= 16
            && Self.u16(bytes, s.events.payload) == Markers.trackType {
            return seqs[k + 1].events
        }
        return nil
    }

    func textRecord(slot: Int) -> Record? {
        records.first { $0.tag == Markers.textTag && Self.u16(bytes, $0.start + Markers.slotAt) == slot }
    }

    func text(of r: Record) -> String {
        let start = r.payload + Markers.nameAt
        guard start < r.end else { return "" }
        let raw = Array(bytes[start..<r.end].prefix { $0 != 0 })
        return raw.starts(with: Array("{\\rtf".utf8)) ? Self.rtfPlainText(raw) : String(decoding: raw, as: UTF8.self)
    }

    /// The visible text of Logic's one-paragraph RTF (`rtfText`); empty when unreadable.
    static func rtfPlainText(_ raw: [UInt8]) -> String {
        rtfText(raw)?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// The RTF's visible text: the run of text after the last group, up to the final `}`, with its
    /// byte range and decoded value. Text is plain ASCII and the escapes `\\`, `\{`, `\}`, `\'hh`
    /// (a byte of the declared ANSI code page; only 1252, RTF's default, is decoded) and `\uN`
    /// (one UTF-16 unit; `\ucN` sets how many fallback characters after it are skipped). Control
    /// words before the text are formatting and are kept out of the range. nil when a control
    /// word interrupts the text (bold, a second paragraph...) or a byte cannot be decoded, so a
    /// name is never read or rewritten from part of its text.
    /// Measured: Logic 13's Create Marker in a Korean UI writes `\uc0\u47560 \u52964  ##`.
    static func rtfText(_ raw: [UInt8]) -> (range: Range<Int>, text: String)? {
        guard raw.starts(with: Array("{\\rtf".utf8)), let close = raw.lastIndex(of: UInt8(ascii: "}")) else { return nil }
        let bs = UInt8(ascii: "\\"), open = UInt8(ascii: "{"), shut = UInt8(ascii: "}")
        func isLetter(_ c: UInt8) -> Bool { (0x61...0x7A).contains(c) || (0x41...0x5A).contains(c) }
        func isDigit(_ c: UInt8) -> Bool { (0x30...0x39).contains(c) }
        func hex(_ c: UInt8) -> Int? { Int(String(UnicodeScalar(c)), radix: 16) }
        var codePage = 1252
        if let at = String(decoding: raw, as: UTF8.self).range(of: "\\ansicpg") {
            let digits = String(decoding: raw, as: UTF8.self)[at.upperBound...].prefix(while: \.isNumber)
            codePage = Int(digits) ?? 1252
        }
        var runStart: Int?, units: [UInt16] = [], interrupted = false
        var uc = 1, fallback = 0
        func text(_ at: Int, _ u: [UInt16]) {
            if fallback > 0 { fallback -= 1; return }
            if runStart == nil { runStart = at }
            units += u
        }
        var i = 0
        while i < close {
            let c = raw[i]
            if c == bs {
                guard i + 1 < close else { return nil }
                let n = raw[i + 1]
                if n == bs || n == open || n == shut { text(i, [UInt16(n)]); i += 2; continue }
                if n == UInt8(ascii: "'") {
                    guard i + 3 < close, let h = hex(raw[i + 2]), let l = hex(raw[i + 3]) else { return nil }
                    guard codePage == 1252, let ch = String(bytes: [UInt8(h * 16 + l)], encoding: .windowsCP1252) else { return nil }
                    text(i, Array(ch.utf16)); i += 4; continue
                }
                var j = i + 1
                while j < close, isLetter(raw[j]) { j += 1 }
                let word = String(decoding: raw[(i + 1)..<j], as: UTF8.self)
                var k = j
                if k < close, raw[k] == UInt8(ascii: "-") { k += 1 }
                while k < close, isDigit(raw[k]) { k += 1 }
                let param = Int(String(decoding: raw[j..<k], as: UTF8.self))
                if k < close, raw[k] == UInt8(ascii: " ") { k += 1 }
                if word.isEmpty {
                    // A control symbol (`\~`, a newline as `\par`...): part of no name this reads.
                    if runStart != nil { interrupted = true; runStart = nil; units = [] }
                    i += 2; continue
                }
                if word == "u", let v = param {
                    text(i, [UInt16(truncatingIfNeeded: v)]); fallback = uc; i = k; continue
                }
                if word == "uc", let v = param { uc = v; i = k; continue }
                if runStart != nil { interrupted = true; runStart = nil; units = [] }
                i = k; continue
            }
            if c == open || c == shut { runStart = nil; units = []; interrupted = false; fallback = 0; i += 1; continue }
            if c == 0x0A || c == 0x0D { i += 1; continue }
            guard c >= 0x20, c < 0x80 else { return nil }
            text(i, [UInt16(c)]); i += 1
        }
        if interrupted { return nil }
        return ((runStart ?? close)..<close, String(decoding: units, as: UTF16.self))
    }

    /// `name` as RTF visible text: printable ASCII as is, `\ { }` escaped, anything else as `\uN`
    /// after one `\uc0` (no fallback characters), as Logic writes non-ASCII names.
    static func rtfEncode(_ name: String) -> [UInt8]? {
        var out = "", needsUC = false
        for s in name.unicodeScalars {
            if s.value < 0x20 || s.value == 0x7F { return nil }
            if s == "\\" || s == "{" || s == "}" { out += "\\\(s)"; continue }
            if s.isASCII { out.unicodeScalars.append(s); continue }
            needsUC = true
            for u in String(s).utf16 { out += "\\u\(u) " }
        }
        return Array(((needsUC ? "\\uc0 " : "") + out).utf8)
    }

    /// An RTF whose visible text follows a paragraph's control words (`\\pard … \\cf0 text}`).
    static func hasParagraph(_ raw: [UInt8]) -> Bool {
        raw.starts(with: Array("{\\rtf".utf8)) && String(decoding: raw, as: UTF8.self).contains("\\pard")
            && rtfText(raw).map { $0.range.lowerBound > 0 && raw[$0.range.lowerBound - 1] != UInt8(ascii: "}") } == true
    }

    /// The one name record a marker points at; refused when its slot names none or several, or
    /// when another marker shares it (editing it would rename or drop that marker too).
    func nameRecord(of m: Marker, _ which: String) throws -> Record {
        let rs = records.filter { $0.tag == Markers.textTag && Self.u16(bytes, $0.start + Markers.slotAt) == m.textSlot }
        guard rs.count == 1, let r = rs.first else {
            throw Failure.outOfRange("marker \(which) points at slot \(m.textSlot), which \(rs.count) name records hold")
        }
        guard markers().filter({ $0.textSlot == m.textSlot }).count == 1 else {
            throw Failure.outOfRange("marker \(which) shares its name record with another marker")
        }
        return r
    }

    func markers() -> [Marker] {
        guard let track = markerTrack() else { return [] }
        return events(of: track).filter { $0.type == Markers.markerType && !$0.lines.isEmpty }.map { e in
            let slot = Self.u32(bytes, e.lines[0])
            return Marker(tick: e.tick, name: textRecord(slot: slot).map(text(of:)) ?? "", textSlot: slot, head: e.head)
        }.sorted { $0.tick < $1.tick }
    }

    /// A marker by name, or by its 1-based place in time order written `#N` (names repeat, and
    /// Logic's own templates carry unnamed ones).
    func marker(_ name: String) throws -> Marker {
        let all = markers()
        if name.hasPrefix("#"), let n = Int(name.dropFirst()) {
            guard (1...max(all.count, 1)).contains(n), n <= all.count else { throw Failure.outOfRange("there is no marker \(name)") }
            return all[n - 1]
        }
        let m = all.filter { $0.name == name }
        guard !m.isEmpty else { throw Failure.outOfRange("no marker named \(name)") }
        guard m.count == 1, let one = m.first else { throw Failure.outOfRange("\(m.count) markers are named \(name)") }
        return one
    }

    /// Moves a marker by rewriting its head tick. A move that would pass another marker is refused:
    /// Logic files the events in time order, and reordering them is not something it was measured on.
    mutating func moveMarker(_ name: String, toTick tick: Int) throws {
        let m = try marker(name)
        guard (0..<(1 << 32)).contains(tick) else { throw Failure.outOfRange("a marker tick is 0 to \((1 << 32) - 1)") }
        let all = markers()
        guard let k = all.firstIndex(of: m) else { return }
        let lower = k > 0 ? all[k - 1].tick : -1, upper = k + 1 < all.count ? all[k + 1].tick : Int.max
        guard tick > lower, tick < upper else {
            throw Failure.outOfRange("moving \(name) past another marker is not supported; it must stay between its neighbours")
        }
        Self.put32(&bytes, m.head + 4, tick)
    }

    /// The same project with one record's payload replaced: its size word and the file header's
    /// total follow, nothing else moves. Used only to rewrite a record Logic itself saved.
    func replacingPayload(of record: Record, with payload: [UInt8]) throws -> LogicProjectData {
        var head = Array(bytes[record.start..<record.payload])
        Self.put32(&head, 28, payload.count)
        var out = Array(bytes[0..<record.start]) + head + payload + Array(bytes[record.end...])
        Self.put32(&out, 0x10, out.count - Self.bodyStart)
        return try LogicProjectData(bytes: out)
    }

    /// Renames a marker inside the name record Logic saved: in an RTF record only the visible text
    /// is replaced, the RTF header Logic wrote is kept; a plain record keeps its bytes after the name.
    mutating func renameMarker(_ which: String, to name: String) throws {
        let m = try marker(which)
        guard !name.isEmpty, let encoded = Self.rtfEncode(name) else {
            throw Failure.outOfRange("a marker name is non-empty text without control characters")
        }
        let r = try nameRecord(of: m, which)
        var payload = Array(bytes[r.payload..<r.end])
        let at = Markers.nameAt
        guard at < payload.count else { throw Failure.outOfRange("marker \(which)'s name record is too short") }
        let rawEnd = payload[at...].firstIndex(of: 0) ?? payload.count
        let raw = Array(payload[at..<rawEnd])
        let newRaw: [UInt8]
        if raw.starts(with: Array("{\\rtf".utf8)) {
            // An unnamed marker's RTF has no paragraph, and Logic 13 drops text put there (measured:
            // its re-save kept the empty record). Use the RTF of a name record Logic saved with a
            // paragraph instead (a donor in the same project), with only its visible text replaced.
            let all = bytes
            let donor = Self.hasParagraph(raw) ? raw : records
                .filter { $0.tag == Markers.textTag && $0.payload + Markers.nameAt < $0.end }
                .map { r in Array(all[(r.payload + Markers.nameAt)..<r.end].prefix { $0 != 0 }) }
                .first { Self.hasParagraph($0) }
            guard let donor else {
                throw Failure.outOfRange("marker \(which) is unnamed and the project holds no Logic-saved named RTF record to pattern its name on; name one marker in Logic first")
            }
            guard let range = Self.rtfText(donor)?.range else {
                throw Failure.outOfRange("marker \(which)'s name RTF holds formatting or a code page this editor does not rewrite; rename it in Logic")
            }
            // Text right after a control word with no delimiter (`\\uc0\\u…`, measured on Logic's
            // Korean default name) needs one, or "2nd" would join it as `\\uc02nd`.
            var prefix = Array(donor[..<range.lowerBound])
            if let bs = prefix.lastIndex(of: UInt8(ascii: "\\")), bs + 1 < prefix.count,
               prefix[(bs + 1)...].allSatisfy({ (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == UInt8(ascii: "-") }) {
                prefix.append(UInt8(ascii: " "))
            }
            newRaw = prefix + encoded + Array(donor[range.upperBound...])
        } else {
            newRaw = Array(name.utf8)
        }
        let oldSize = payload.count
        payload.replaceSubrange(at..<rawEnd, with: newRaw)
        // A name record repeats its own payload size at +0 and +20 (measured: Logic 13 re-saved a
        // longer name cut at the old size when only the record header's size moved).
        for word in [0, 20] where payload.count >= word + 4 && Self.u32(payload, word) == oldSize {
            Self.put32(&payload, word, payload.count)
        }
        self = try replacingPayload(of: r, with: payload)
    }

    /// Deletes a marker as Logic's own delete does: its event lines leave the marker track and its
    /// name record leaves the stream.
    mutating func deleteMarker(_ which: String) throws {
        let m = try marker(which)
        let name = try nameRecord(of: m, which)
        guard let track = markerTrack(), let e = events(of: track).first(where: { $0.head == m.head }) else {
            throw Failure.outOfRange("marker \(which) was not found on the marker track")
        }
        var payload = Array(bytes[track.payload..<track.end])
        let from = e.head - track.payload, count = 16 * (1 + e.lines.count)
        payload.removeSubrange(from..<(from + count))
        let next = try replacingPayload(of: track, with: payload)
        // The exact name record found above, where it sits after the track shrank.
        let shift = name.start > track.start ? count : 0
        let start = name.start - shift, end = name.end - shift
        guard Array(next.bytes[start..<end]) == Array(bytes[name.start..<name.end]) else {
            throw Failure.outOfRange("marker \(which)'s name record moved unexpectedly; nothing deleted")
        }
        var out = Array(next.bytes[0..<start]) + Array(next.bytes[end...])
        Self.put32(&out, 0x10, out.count - Self.bodyStart)
        self = try LogicProjectData(bytes: out)
    }

    /// The same project rebuilt from whole records (each header + payload, in stream order),
    /// with the file header's total set to match. Used to insert a clone of a record Logic saved.
    func reassembled(_ raws: [[UInt8]]) throws -> LogicProjectData {
        var out = Array(bytes[0..<Self.bodyStart])
        for r in raws { out += r }
        Self.put32(&out, 0x10, out.count - Self.bodyStart)
        return try LogicProjectData(bytes: out)
    }

    /// Writes bytes in place inside a record Logic saved; nothing changes length.
    mutating func overwrite(at: Int, with new: [UInt8]) {
        bytes.replaceSubrange(at..<(at + new.count), with: new)
    }

    // MARK: - Bytes

    static func u16(_ b: [UInt8], _ at: Int) -> Int { Int(b[at]) | Int(b[at + 1]) << 8 }
    static func u32(_ b: [UInt8], _ at: Int) -> Int {
        Int(b[at]) | Int(b[at + 1]) << 8 | Int(b[at + 2]) << 16 | Int(b[at + 3]) << 24
    }
    static func put32(_ b: inout [UInt8], _ at: Int, _ v: Int) {
        for k in 0..<4 { b[at + k] = UInt8((v >> (8 * k)) & 0xFF) }
    }
}
