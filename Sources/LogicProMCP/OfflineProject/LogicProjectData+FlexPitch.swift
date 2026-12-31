import Foundation

/// Flex Pitch notes of an audio region in a closed project (#305).
///
/// Logic keeps them behind the region's entry in the song container, one 80-byte block each
/// (measured on 13.0 with one change per save: pitch, fine pitch, correction, gain, vibrato,
/// formant and both drifts; each value compared with the one Logic showed). A block's first line
/// has 0xAA at +7 and 0x40 at +5; bit 7 of +6 marks a selected note. From the block's start:
/// source frame +0, start in ticks from the region +12, length in frames +16, gain in 0.1 dB +20
/// (i16), then floats: correction +28 and shift +32 in semitones, the analysed pitch +40, vibrato
/// +48 (0 is 100 %), drift in +64, formant +72, drift out +76.
extension LogicProjectData {
    enum FlexLayout {
        static let block = 80, entryLines = 4, blockLines = 5, mark: UInt8 = 0xAA, note: UInt8 = 0x40
        /// Beside `note`: the note nearly touches the next one (Logic clears it when the two are merged).
        static let near: UInt8 = 0x20
        static let frame = 0, tick = 12, length = 16, gain = 20, correction = 28, shift = 32, detected = 40
        static let vibrato = 48, driftIn = 64, formant = 72, driftOut = 76
        /// The entry's counter that names its audio region record.
        static let regionKey = 44
        /// The source frame of the mark that keeps the sound before a note's attack as it is: 20 ms at 44.1 kHz, or half the gap.
        static func hold(_ note: Int, after end: Int) -> Int? { note - end < 4 ? nil : note - min(882, (note - end) / 2) }
        static let edited = [frame, tick, length, gain, correction, shift, detected, vibrato, driftIn, formant, driftOut]
    }

    struct FlexNote: Equatable {
        /// 1-based, in the order of the notes in the region.
        let number: Int
        /// The block's offset in the project's bytes.
        let at: Int
        let tick: Int
        let frame: Int
        let frames: Int
        let detected: Double
        let shift: Double
        let correction: Double
        let gain: Double
        let vibrato: Double
        let driftIn: Double
        let driftOut: Double
        let formant: Double
        var pitch: Double { detected + shift + correction }
    }

    static func float(_ b: [UInt8], _ at: Int) -> Double { Double(Float(bitPattern: UInt32(u32(b, at)))) }

    func flexNotes(entryHead: Int, regionStart: Int) -> [FlexNote] {
        typealias F = FlexLayout
        var out: [FlexNote] = [], at = entryHead + 16 * (1 + F.entryLines)
        while at + F.block <= bytes.count, bytes[at + 7] == F.mark {
            let pitch = Self.float(bytes, at + F.detected), length = Self.u32(bytes, at + F.length)
            if bytes[at + 5] & F.note != 0, pitch > 0, pitch < 128, length > 0 {
                out.append(FlexNote(
                    number: out.count + 1, at: at, tick: regionStart + Int(Int32(bitPattern: UInt32(Self.u32(bytes, at + F.tick)))),
                    frame: Self.u32(bytes, at + F.frame), frames: length, detected: pitch, shift: Self.float(bytes, at + F.shift),
                    correction: Self.float(bytes, at + F.correction),
                    gain: Double(Int16(bitPattern: UInt16(Self.u16(bytes, at + F.gain)))) / 10, vibrato: Self.float(bytes, at + F.vibrato),
                    driftIn: Self.float(bytes, at + F.driftIn), driftOut: Self.float(bytes, at + F.driftOut), formant: Self.float(bytes, at + F.formant)))
            }
            at += F.block
        }
        return out
    }

    /// The notes as `offline_read` lists them, in the units Logic shows.
    func flexSnapshot(_ r: RegionEntry) -> [[String: Any]] {
        func round(_ x: Double, _ unit: Double = 1000) -> Double { (x * unit).rounded() / unit }
        let notes = flexNotes(entryHead: r.entryHead, regionStart: r.start)
        guard !notes.isEmpty else { return [] }
        let issue = flexAnalysisIssue(r, notes: notes)
        let region = issue == nil ? savedFlexRegion(r) : nil
        return notes.map { n in
            var row: [String: Any] = ["note": n.number, "tick": n.tick, "length_frames": n.frames, "detected_pitch": round(n.detected), "pitch": round(n.pitch),
             "gain_db": n.gain, "vibrato_percent": round(100 + 100 * n.vibrato, 10), "drift_in": round(n.driftIn),
             "drift_out": round(n.driftOut), "formant": round(100 * n.formant, 10)]
            row["source_frame"] = n.frame
            row["saved_analysis_complete"] = issue == nil
            if let issue {
                row["partial_reason"] = issue
                row = row.filter { ($0.value as? Double)?.isFinite != false }
            } else if let region {
                row["region_ref"] = region.rawValue
                row["saved_note_ref"] = savedFlexReference(region, note: n)
            }
            return row
        }
    }

    mutating func changeFlexNotes(_ which: String, _ select: TimelineEdit.NoteSelection, number: Int?, _ changes: [TimelineEdit.FlexChange]) throws {
        typealias F = FlexLayout
        let r = try regionEntry(which)
        guard r.kind == .audio else { throw Failure.outOfRange("region \(which) is not an audio region; Flex Pitch belongs to audio") }
        let all = flexNotes(entryHead: r.entryHead, regionStart: r.start)
        guard !all.isEmpty else {
            throw Failure.outOfRange("region \(which) has no analysed Flex Pitch notes; turn on Flex Pitch for its track in Logic, wait for the analysis and save")
        }
        if let issue = flexAnalysisIssue(r, notes: all) {
            throw Failure.outOfRange("cannot identify a Flex Pitch note: \(issue)")
        }
        let span = try select.span?.ticks(in: self)
        let chosen = all.filter { n in
            (number.map { $0 == n.number } ?? true) && (span.map { n.tick >= $0.from && n.tick < $0.to } ?? true)
                && select.pitches.contains(Int(n.pitch.rounded()))
        }
        guard !chosen.isEmpty else { throw Failure.outOfRange("no Flex Pitch note of region \(which) matches the selection; it has \(all.count)") }
        var b = bytes
        func put(_ x: Double, _ at: Int) { Self.put32(&b, at, Int(Float(x).bitPattern)) }
        for n in chosen {
            for c in changes {
                switch c {
                case .pitch(let p): put(p - n.detected, n.at + F.shift); put(0, n.at + F.correction)
                case .pitchBy(let s): put(n.shift + s, n.at + F.shift)
                case .correction(let percent):
                    let sung = n.detected + n.shift
                    put(percent / 100 * (sung.rounded() - sung), n.at + F.correction)
                case .gain(let db):
                    let raw = UInt16(bitPattern: Int16((db * 10).rounded()))
                    b[n.at + F.gain] = UInt8(raw & 0xFF); b[n.at + F.gain + 1] = UInt8(raw >> 8)
                case .vibrato(let percent): put(percent / 100 - 1, n.at + F.vibrato)
                case .driftIn(let v): put(v, n.at + F.driftIn)
                case .driftOut(let v): put(v, n.at + F.driftOut)
                case .formant(let v): put(v / 100, n.at + F.formant)
                case .reset:
                    for at in [F.correction, F.shift, F.vibrato, F.driftIn, F.driftOut, F.formant] { put(0, n.at + at) }
                    b[n.at + F.gain] = 0; b[n.at + F.gain + 1] = 0
                }
            }
        }
        let next = try LogicProjectData(bytes: b)
        for n in next.flexNotes(entryHead: r.entryHead, regionStart: r.start) where !(0...127).contains(n.pitch) {
            throw Failure.outOfRange("Flex Pitch note \(n.number) would get pitch \(n.pitch); a pitch is 0 to 127")
        }
        guard next.bytes != bytes else { throw Failure.outOfRange("the chosen Flex Pitch notes already have these values; nothing to change") }
        try checkFlexReadback(next, region: r, before: all, chosen: chosen, changes: changes)
        try Task.checkCancellation()
        self = next
    }

    func flexKey(_ r: RegionEntry) -> String { "flex:\(Self.u32(bytes, r.entryHead + FlexLayout.regionKey))" }

    /// What each audio region's notes sound like, for the comparison after Logic's save.
    func flexState() -> [String: String] {
        var out: [String: String] = [:]
        for r in regions() where r.kind == .audio {
            let notes = flexNotes(entryHead: r.entryHead, regionStart: r.start)
            guard !notes.isEmpty else { continue }
            let text = notes.map { n in FlexLayout.edited.map { String(Self.u32(bytes, n.at + $0) & ($0 == FlexLayout.gain ? 0xFFFF : 0xFFFF_FFFF), radix: 16) }.joined(separator: ":") }.joined(separator: ",")
            // The readback must also preserve sub-tick timing
            // and a complete marker sequence across both Logic saves.
            let positions = flexTimingState(r)
            let issue = flexAnalysisIssue(r, notes: notes) ?? "complete"
            let state = "\(issue):\(positions):\(text)"
            out[flexKey(r)] = out[flexKey(r)].map { $0 + ";" + state } ?? state
        }
        return out
    }
}
