// Region note diff over TWO completeness-gated snapshots. This is NOT verification:
// it does not claim the readback is independent of any external source and it does
// not report a match. It computes an added/removed delta between two snapshots that
// have each been independently proven complete by `assessReadback`, and fails closed
// otherwise. A zero delta means "the two complete snapshots are equal", never
// "verified against Logic" or a State-A proof. There is no production caller and no
// public API in this rollout; independent verification is the owned remainder of a
// later rollout (see #293 / #446).

/// Added/removed note delta between two snapshots, or nil when it cannot be trusted.
func diffRegions(
    before: MIDIRegionNoteSnapshot,
    after: MIDIRegionNoteSnapshot
) -> (added: [MIDINoteEvent], removed: [MIDINoteEvent], ppq: Int)? {
    // Both sides must be complete (a decoded/incomplete payload keeps its notes but
    // must not drive added/removed claims) and must normalize without overflow —
    // else there is no trustworthy diff.
    guard before.complete, after.complete, before.ppq > 0, after.ppq > 0 else { return nil }
    func normalized(at ppq: Int) -> ([MIDINoteEvent], [MIDINoteEvent])? {
        guard let a = normalizePPQ(before.notes, from: before.ppq, to: ppq),
              let b = normalizePPQ(after.notes, from: after.ppq, to: ppq) else { return nil }
        return (a, b)
    }

    // Retain the finer source grid when exact. Otherwise use the smallest
    // grid divisible by both PPQs, so a sub-tick edit cannot round away.
    var comparisonPPQ = max(before.ppq, after.ppq)
    var pair = normalized(at: comparisonPPQ)
    if pair == nil {
        let common = midiPPQGreatestCommonDivisor(before.ppq, after.ppq)
        let (grid, overflow) = (before.ppq / common).multipliedReportingOverflow(by: after.ppq)
        guard !overflow, grid != comparisonPPQ else { return nil }
        comparisonPPQ = grid
        pair = normalized(at: grid)
    }
    guard let (previousNotes, currentNotes) = pair else { return nil }
    let previous = comparisonNotes(previousNotes, ppq: comparisonPPQ)
    let current = comparisonNotes(currentNotes, ppq: comparisonPPQ)

    // ponytail: O(n²) preserves duplicate-note multiset semantics; index if qualified
    // providers make very large region diffs a measured hot path.
    var unmatchedPrevious = previous
    var added: [MIDINoteEvent] = []
    for note in current {
        if let index = unmatchedPrevious.firstIndex(of: note) {
            unmatchedPrevious.remove(at: index)
        } else {
            added.append(note)
        }
    }
    return (added: added, removed: unmatchedPrevious, ppq: comparisonPPQ)
}
