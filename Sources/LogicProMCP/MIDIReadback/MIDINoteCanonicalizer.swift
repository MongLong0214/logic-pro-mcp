private struct MIDIOverlapKey: Hashable {
    let pitch: UInt8
    let channel: UInt8
}

func canonicalize(_ notes: [MIDINoteEvent], ppq: Int) -> [MIDINoteEvent] {
    guard ppq > 0 else { return [] }

    var canonical = notes
        .filter { $0.velocity > 0 && $0.durationTicks > 0 }
        .sorted { lhs, rhs in
            if lhs.startTicks != rhs.startTicks { return lhs.startTicks < rhs.startTicks }
            if lhs.pitch != rhs.pitch { return lhs.pitch < rhs.pitch }
            if lhs.channel != rhs.channel { return lhs.channel < rhs.channel }
            if lhs.velocity != rhs.velocity { return lhs.velocity < rhs.velocity }
            return lhs.durationTicks < rhs.durationTicks
        }

    // Simultaneous occurrences share the next distinct onset. They do not
    // cut each other off, even when their entire payloads are identical.
    var onsets: [MIDIOverlapKey: (current: Int64, next: Int64?)] = [:]
    for index in canonical.indices.reversed() {
        let note = canonical[index]
        let key = MIDIOverlapKey(pitch: note.pitch, channel: note.channel)
        let later = onsets[key]
        let next = later?.current == note.startTicks ? later?.next : later?.current
        onsets[key] = (note.startTicks, next)
        guard let next else { continue }
        let (gap, overflow) = next.subtractingReportingOverflow(note.startTicks)
        // A gap wider than Int64 cannot be shorter than a valid duration.
        guard !overflow, gap < note.durationTicks else { continue }
        canonical[index] = MIDINoteEvent(
            pitch: note.pitch,
            startTicks: note.startTicks,
            durationTicks: gap,
            velocity: note.velocity,
            channel: note.channel
        )
    }
    return canonical
}

/// Returns nil if any note cannot be scaled without Int64 overflow — a caller
/// must treat nil as unverifiable (fail-closed), never fall back to unscaled
/// values (which would compare wrong ticks).
func normalizePPQ(
    _ notes: [MIDINoteEvent],
    from sourcePPQ: Int,
    to destinationPPQ: Int
) -> [MIDINoteEvent]? {
    // Fail closed on a non-positive PPQ (nil), never fall back to unscaled notes:
    // an invalid PPQ cannot yield a trustworthy comparison. Equal positive PPQs
    // need no scaling, so the notes pass through unchanged.
    guard sourcePPQ > 0, destinationPPQ > 0 else { return nil }
    guard sourcePPQ != destinationPPQ else { return notes }
    var scaled: [MIDINoteEvent] = []
    scaled.reserveCapacity(notes.count)
    for note in notes {
        guard let start = scale(note.startTicks, from: sourcePPQ, to: destinationPPQ),
              let duration = scale(note.durationTicks, from: sourcePPQ, to: destinationPPQ) else {
            return nil
        }
        scaled.append(MIDINoteEvent(
            pitch: note.pitch,
            startTicks: start,
            durationTicks: duration,
            velocity: note.velocity,
            channel: note.channel
        ))
    }
    return scaled
}

private func scale(_ value: Int64, from sourcePPQ: Int, to destinationPPQ: Int) -> Int64? {
    let divisor = Int64(sourcePPQ)
    let (product, overflow) = value.multipliedReportingOverflow(by: Int64(destinationPPQ))
    guard !overflow else { return nil }

    let quotient = product / divisor
    let remainder = product % divisor
    let roundingThreshold = divisor / 2 + divisor % 2
    guard abs(remainder) >= roundingThreshold else { return quotient }
    return quotient + (product >= 0 ? 1 : -1)
}
