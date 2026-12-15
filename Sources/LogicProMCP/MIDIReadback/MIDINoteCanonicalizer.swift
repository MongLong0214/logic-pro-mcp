private struct MIDIOverlapKey: Hashable {
    let pitch: UInt8
    let channel: UInt8
}

/// Compare complete note spans. Trimming at the next onset can erase
/// a duration edit when both versions overlap a later note.
func comparisonNotes(_ notes: [MIDINoteEvent], ppq: Int) -> [MIDINoteEvent] {
    guard ppq > 0 else { return [] }

    return notes
        .filter { $0.velocity > 0 && $0.durationTicks > 0 }
        .sorted(by: precedesInComparison)
}

private func precedesInComparison(_ lhs: MIDINoteEvent, _ rhs: MIDINoteEvent) -> Bool {
    if lhs.startTicks != rhs.startTicks { return lhs.startTicks < rhs.startTicks }
    if lhs.pitch != rhs.pitch { return lhs.pitch < rhs.pitch }
    if lhs.channel != rhs.channel { return lhs.channel < rhs.channel }
    if lhs.velocity != rhs.velocity { return lhs.velocity < rhs.velocity }
    return lhs.durationTicks < rhs.durationTicks
}

/// Merge two outputs of comparisonNotes on the same tick grid. Consume
/// just one occurrence from each side on equality, even for identical spans.
func comparisonDelta(
    expected: [MIDINoteEvent], actual: [MIDINoteEvent]
) -> (added: [MIDINoteEvent], removed: [MIDINoteEvent]) {
    var added: [MIDINoteEvent] = []
    var removed: [MIDINoteEvent] = []
    var left = expected[...]
    var right = actual[...]
    while let old = left.first, let new = right.first {
        if old == new {
            left.removeFirst()
            right.removeFirst()
        } else if precedesInComparison(old, new) {
            removed.append(left.removeFirst())
        } else {
            added.append(right.removeFirst())
        }
    }
    removed.append(contentsOf: left)
    added.append(contentsOf: right)
    return (added, removed)
}

func canonicalize(_ notes: [MIDINoteEvent], ppq: Int) -> [MIDINoteEvent] {
    var canonical = comparisonNotes(notes, ppq: ppq)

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

/// Event List channels are one-based. A zero velocity is a note-off,
/// but its pitch and channel must still identify a valid MIDI note.
func hasValidMIDIFields(_ note: MIDINoteEvent) -> Bool {
    note.pitch <= 127 && note.velocity <= 127 && (1...16).contains(note.channel)
}

/// Validate on the source grid before scaling or overlap trimming can hide
/// an invalid end. Velocity-zero events represent note-offs, not spans.
func hasValidComparisonTiming(_ note: MIDINoteEvent) -> Bool {
    if note.velocity == 0 { return true }
    return note.startTicks >= 0 && note.durationTicks > 0
        && !note.startTicks.addingReportingOverflow(note.durationTicks).overflow
}

func midiPPQGreatestCommonDivisor(_ first: Int, _ second: Int) -> Int {
    var a = first
    var b = second
    while b != 0 { (a, b) = (b, a % b) }
    return a
}

/// Exact comparison requires integral start and duration ticks on the
/// destination grid. Rounding can hide a moved note or erase a short one.
func normalizePPQ(
    _ notes: [MIDINoteEvent],
    from sourcePPQ: Int,
    to destinationPPQ: Int
) -> [MIDINoteEvent]? {
    guard sourcePPQ > 0, destinationPPQ > 0 else { return nil }

    // Reduce once so a representable result cannot overflow an intermediate product.
    let common = midiPPQGreatestCommonDivisor(sourcePPQ, destinationPPQ)
    let divisor = Int64(sourcePPQ / common)
    let multiplier = Int64(destinationPPQ / common)
    func scale(_ ticks: Int64) -> Int64? {
        guard ticks.isMultiple(of: divisor) else { return nil }
        let (value, overflow) = (ticks / divisor).multipliedReportingOverflow(by: multiplier)
        return overflow ? nil : value
    }

    var scaled: [MIDINoteEvent] = []
    scaled.reserveCapacity(notes.count)
    for note in notes {
        guard hasValidMIDIFields(note) else { return nil }
        if note.velocity == 0 { continue }
        guard hasValidComparisonTiming(note),
              let start = scale(note.startTicks), let duration = scale(note.durationTicks),
              !start.addingReportingOverflow(duration).overflow else { return nil }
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
