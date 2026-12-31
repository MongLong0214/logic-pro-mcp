import Foundation

extension LogicProjectData {
    // Include the intermediate and final anchors, which have no note row.
    // Ignore the selection bit that Logic may rewrite while saving.
    func flexTimingState(_ region: RegionEntry) -> String {
        typealias F = FlexLayout
        var at = region.entryHead + 16 * (1 + F.entryLines)
        var positions = [String]()
        while at + F.block <= bytes.count, bytes[at + 7] == F.mark {
            let kind = bytes[at + 6] & 0x7F
            let tick = Self.u32(bytes, at + F.tick)
            let fraction = Self.u16(bytes, at + F.tick - 2)
            positions.append("\(kind):\(Self.u32(bytes, at)):\(tick):\(fraction)")
            at += F.block
        }
        return positions.joined(separator: ",")
    }

    /// A complete saved sequence requires the region end, not just a readable
    /// prefix. A moved end has kind 00. See changeFlexTiming for the layout.
    func flexAnalysisIssue(_ region: RegionEntry, notes: [FlexNote]) -> String? {
        typealias F = FlexLayout
        guard Self.supportedFileFormats.contains(fileFormat) else { return "unsupported_file_format" }
        let first = region.entryHead + 16 * (1 + F.entryLines)
        guard first + 8 <= bytes.count, bytes[first + 7] == F.mark else { return "no_saved_analysis" }
        guard !notes.isEmpty else { return "no_readable_saved_notes" }
        let recordsForEntry = records.filter {
            $0.tag == Audio.regionTag && Self.u16(bytes, $0.start + Markers.slotAt) == Self.u32(bytes, region.entryHead + Audio.entryOrdinalAt)
                && $0.owner == Self.u16(bytes, region.entryHead + Audio.entryPieceAt)
        }
        guard recordsForEntry.count <= 1 else { return "ambiguous_audio_region" }
        guard let audio = recordsForEntry.first else { return "missing_audio_region" }
        guard audio.payloadSize >= Audio.regionFramesAt + 4 else { return "truncated_audio_region" }
        let length = Self.u32(bytes, audio.payload + Audio.regionFramesAt)
        guard let limit = records.first(where: {
            $0.tag == "qSvE" && $0.payload <= region.entryHead && region.entryHead < $0.end
        })?.end else { return "missing_song" }
        var at = region.entryHead + 16 * (1 + F.entryLines)
        var previousFrame = -1, previousPosition = Int.min, previousEnd = 0, seen = 0
        var lastWasNote = false
        while at + 8 <= limit, bytes[at + 7] == F.mark {
            guard !Task.isCancelled else { return "cancelled" }
            guard at + F.block <= limit,
                  (1..<F.blockLines).allSatisfy({ bytes[at + 16 * $0 + 7] == 0x88 }) else { return "truncated_flex_block" }
            let frame = Self.u32(bytes, at)
            let position = (Int(Int32(bitPattern: UInt32(Self.u32(bytes, at + F.tick)))) << 16)
                + Self.u16(bytes, at + F.tick - 2)
            guard frame > previousFrame, frame >= previousEnd, position > previousPosition else { return "overlapping_flex_markers" }
            let kind = bytes[at + 6] & 0x7F
            if bytes[at + 5] & F.note != 0 {
                guard kind == 0, seen < notes.count, notes[seen].at == at else { return "unreadable_flex_note" }
                let note = notes[seen]
                guard (0...127).contains(note.pitch),
                      [note.shift, note.correction, note.vibrato, note.driftIn, note.driftOut, note.formant].allSatisfy(\.isFinite)
                else { return "invalid_flex_scalar" }
                previousEnd = frame + note.frames
                seen += 1
                lastWasNote = true
            } else if at + F.block + 8 <= limit, bytes[at + F.block + 7] == F.mark,
                      kind == 4 || kind == 0, Self.u32(bytes, at + F.length) == 0,
                      lastWasNote && frame == previousEnd || kind == 0 && bytes[at + F.block + 5] & F.note != 0
                        && frame == F.hold(Self.u32(bytes, at + F.block), after: previousEnd) {
                lastWasNote = false
            } else {
                let next = at + F.block
                guard kind == 3 || kind == 0, seen == notes.count,
                      Self.u32(bytes, at + F.length) == 0,
                      next + 8 <= limit, bytes[next + 7] != F.mark else { return "unsupported_flex_marker" }
                if length != frame { return "flex_end_outside_region" }
                return nil
            }
            previousFrame = frame
            previousPosition = position
            at += F.block
        }
        return "missing_flex_end"
    }
}
