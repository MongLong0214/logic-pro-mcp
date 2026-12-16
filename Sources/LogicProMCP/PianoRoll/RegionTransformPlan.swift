enum MIDINoteSelection: Equatable, Sendable {
    case all
    case occurrences([Int])
}

enum MIDIOverlapPolicy: Equatable, Sendable {
    case allow
    case rejectNewSamePitchAndChannel
}

struct MIDINoteTransformChange: Equatable, Sendable {
    let occurrenceIndex: Int
    let before: MIDINoteEvent
    let after: MIDINoteEvent
}

enum RegionTransformPlanWarning: Equatable, Sendable {
    case emptySelection
    case noChangesPredicted
    case velocityClamped(occurrenceIndices: [Int])
    case startClamped(occurrenceIndices: [Int])
    case transposeClamped(occurrenceIndices: [Int])
    case quantizeClamped(appliedStrength: Double, appliedSwing: Double)
    case setVelocityClamped(requested: Int, applied: UInt8)
    case samePitchAndChannelOverlaps(count: Int)
}

struct RegionTransformPlan: Sendable {
    let regionRef: MIDIRegionReference
    var boundProjectEpoch: UInt64 { beforeSnapshot.projectEpoch }
    var expectedPostWriteEpoch: UInt64? {
        let (next, overflow) = boundProjectEpoch.addingReportingOverflow(1)
        return overflow ? nil : next
    }

    // These indices are local to beforeSnapshot and are not persistent Event List row identity.
    let selectedOccurrenceIndices: [Int]
    var selectedCount: Int { selectedOccurrenceIndices.count }
    let overlapPolicy: MIDIOverlapPolicy
    let transform: MIDITransform
    let beforeSnapshot: MIDIRegionNoteSnapshot
    var beforeFingerprint: String {
        midiSnapshotCompletenessBinding(
            regionReference: beforeSnapshot.regionReference,
            projectEpoch: beforeSnapshot.projectEpoch,
            provenance: beforeSnapshot.provenance,
            conversionPipelineID: beforeSnapshot.conversionPipelineID,
            notes: beforeSnapshot.notes,
            ppq: beforeSnapshot.ppq
        )
    }
    let predictedAfter: [MIDINoteEvent]
    let predictedChanges: [MIDINoteTransformChange]
    let warnings: [RegionTransformPlanWarning]
}

func planTransform(
    region: MIDIRegionReference,
    selection: MIDINoteSelection = .all,
    overlapPolicy: MIDIOverlapPolicy = .rejectNewSamePitchAndChannel,
    transform: MIDITransform,
    beforeSnapshot: MIDIRegionNoteSnapshot
) -> RegionTransformPlan? {
    guard beforeSnapshot.complete,
          beforeSnapshot.regionReference == region,
          beforeSnapshot.ppq > 0,
          beforeSnapshot.notes.allSatisfy(isValidPlanNote) else { return nil }
    guard let selectedOccurrenceIndices = resolveSelection(
        selection,
        noteCount: beforeSnapshot.notes.count
    ) else { return nil }
    let selectedNotes = selectedOccurrenceIndices.map { beforeSnapshot.notes[$0] }
    // The sampler indexes the selection. Warnings identify the original snapshot occurrences.
    var clippedVelocities: [Int] = []
    var clippedStarts: [Int] = []
    guard let transformedNotes = checkedTransform(
        transform,
        to: selectedNotes,
        ppq: beforeSnapshot.ppq,
        onVelocityClamp: { clippedVelocities.append(selectedOccurrenceIndices[$0]) },
        onStartClamp: { clippedStarts.append(selectedOccurrenceIndices[$0]) }
    ) else { return nil }
    var predictedAfter = beforeSnapshot.notes
    for (index, note) in zip(selectedOccurrenceIndices, transformedNotes) {
        predictedAfter[index] = note
    }
    guard predictedAfter.allSatisfy(isValidPlanNote),
          let overlapCount = overlapPolicy.permittedOverlapCount(
              before: beforeSnapshot.notes, after: predictedAfter
          ) else { return nil }
    let predictedChanges = selectedOccurrenceIndices.compactMap { index in
        let before = beforeSnapshot.notes[index]
        let after = predictedAfter[index]
        return before == after ? nil : MIDINoteTransformChange(
            occurrenceIndex: index,
            before: before,
            after: after
        )
    }
    var warnings: [RegionTransformPlanWarning] = []
    if selectedOccurrenceIndices.isEmpty {
        warnings.append(.emptySelection)
    } else if predictedChanges.isEmpty {
        warnings.append(.noChangesPredicted)
    }
    if case .transpose(let semitones) = transform {
        // Compare actual movement, including selected notes already at the limit.
        // Adding the requested shift to the original pitch could overflow.
        let clipped = selectedOccurrenceIndices.filter { index in
            Int(predictedAfter[index].pitch) - Int(beforeSnapshot.notes[index].pitch) != semitones
        }
        if !clipped.isEmpty { warnings.append(.transposeClamped(occurrenceIndices: clipped)) }
    }
    if case .quantize(_, let strength, let swing) = transform, !selectedOccurrenceIndices.isEmpty {
        let applied = MIDITransform.boundedQuantization(strength: strength, swing: swing)
        if applied.strength != strength || applied.swing != swing {
            warnings.append(.quantizeClamped(appliedStrength: applied.strength, appliedSwing: applied.swing))
        }
    }
    if case .setVelocity(let requested) = transform,
       !(1...127).contains(requested),
       let applied = transformedNotes.first?.velocity {
        warnings.append(.setVelocityClamped(requested: requested, applied: applied))
    }
    if !clippedVelocities.isEmpty {
        warnings.append(.velocityClamped(occurrenceIndices: clippedVelocities))
    }
    if !clippedStarts.isEmpty {
        warnings.append(.startClamped(occurrenceIndices: clippedStarts))
    }
    if overlapCount > 0 {
        warnings.append(
            .samePitchAndChannelOverlaps(count: overlapCount)
        )
    }
    return RegionTransformPlan(
        regionRef: region,
        selectedOccurrenceIndices: selectedOccurrenceIndices,
        overlapPolicy: overlapPolicy,
        transform: transform,
        beforeSnapshot: beforeSnapshot,
        predictedAfter: predictedAfter,
        predictedChanges: predictedChanges,
        warnings: warnings
    )
}

private func resolveSelection(
    _ selection: MIDINoteSelection,
    noteCount: Int
) -> [Int]? {
    switch selection {
    case .all:
        return Array(0..<noteCount)
    case .occurrences(let indices):
        guard Set(indices).count == indices.count,
              indices.allSatisfy({ (0..<noteCount).contains($0) }) else { return nil }
        return indices.sorted()
    }
}

private func isValidPlanNote(_ note: MIDINoteEvent) -> Bool {
    guard note.pitch <= 127,
          (1...127).contains(note.velocity),
          (1...16).contains(note.channel),
          note.startTicks >= 0,
          note.durationTicks > 0 else { return false }
    let (_, endOverflow) = note.startTicks.addingReportingOverflow(note.durationTicks)
    return !endOverflow
}

// Plan notes have nonnegative starts and checked ends. Touching endpoints
// are disjoint, and velocity does not distinguish overlapping voices.
private func overlaps(_ a: MIDINoteEvent, _ b: MIDINoteEvent) -> Bool {
    a.pitch == b.pitch && a.channel == b.channel
        && a.startTicks < b.startTicks + b.durationTicks
        && b.startTicks < a.startTicks + a.durationTicks
}

private extension MIDIOverlapPolicy {
    // Count by occurrence pair without retaining a set of every overlap.
    func permittedOverlapCount(before: [MIDINoteEvent], after: [MIDINoteEvent]) -> Int? {
        var count = 0
        for i in after.indices {
            for j in after.indices.dropFirst(i + 1) where overlaps(after[i], after[j]) {
                if self == .rejectNewSamePitchAndChannel && !overlaps(before[i], before[j]) {
                    return nil
                }
                count += 1
            }
        }
        return count
    }
}

enum PlanApplyRejection: Equatable, Sendable {
    case staleProjectEpoch(bound: UInt64, current: UInt64)
    case projectEpochExhausted
    case snapshotIncomplete
    case regionMismatch
    case snapshotChanged
    case eventListReadbackRequired
    case noChanges
    case tooManyChanges(count: Int, limit: Int)
    case ambiguousNote(occurrenceIndex: Int)
    case intermediateOverlap(occurrenceIndex: Int, pendingIndex: Int)
}

/// Occurrences refer to the ordered before image. Even within one project epoch a
/// different order can move the requested occurrence to another note. Passing this
/// check does not establish an editable AX row or authorize a write.
func validateApply(
    plan: RegionTransformPlan,
    currentSnapshot: MIDIRegionNoteSnapshot
) -> [PlanApplyRejection] {
    var rejections: [PlanApplyRejection] = []
    if currentSnapshot.projectEpoch != plan.boundProjectEpoch {
        rejections.append(.staleProjectEpoch(
            bound: plan.boundProjectEpoch, current: currentSnapshot.projectEpoch
        ))
    }
    if !plan.beforeSnapshot.complete || !currentSnapshot.complete {
        rejections.append(.snapshotIncomplete)
    }
    if currentSnapshot.regionReference != plan.regionRef || plan.beforeSnapshot.regionReference != plan.regionRef {
        rejections.append(.regionMismatch)
    }
    guard rejections.isEmpty else { return rejections }
    guard plan.expectedPostWriteEpoch != nil else { return [.projectEpochExhausted] }
    guard case .complete(let proof) = currentSnapshot.noteCompleteness,
          proof.contentBinding.utf8.elementsEqual(plan.beforeFingerprint.utf8)
    else { return [.snapshotChanged] }
    // A matching file or playback snapshot can support a dry run, but
    // cannot establish the Event List occurrence to edit.
    guard currentSnapshot.provenance == .eventListAX,
          currentSnapshot.conversionPipelineID == MIDIRegionNoteSnapshot.eventListConversionID
    else { return [.eventListReadbackRequired] }
    guard !plan.predictedChanges.isEmpty else { return [.noChanges] }

    // Dry runs can describe larger regions. Only actual edits consume the budget.
    let limit = 256
    guard plan.predictedChanges.count <= limit else {
        return [.tooManyChanges(count: plan.predictedChanges.count, limit: limit)]
    }

    func unique(_ note: MIDINoteEvent, at index: Int, in notes: [MIDINoteEvent]) -> Bool {
        notes.firstIndex(of: note) == index && notes.lastIndex(of: note) == index
    }

    // Resolve all existing targets before checking the proposed result.
    // Occurrence indices alone can distinguish duplicates only in a dry run.
    for change in plan.predictedChanges {
        guard unique(change.before, at: change.occurrenceIndex, in: currentSnapshot.notes) else {
            return [.ambiguousNote(occurrenceIndex: change.occurrenceIndex)]
        }
    }
    // A changed note that becomes identical to a peer cannot be located
    // unambiguously for readback or compensation.
    // Check the ordered prefixes too. Earlier edits and unchanged peers
    // already have their final values, but later edits still have their originals.
    for (step, change) in plan.predictedChanges.enumerated() {
        let pending = plan.predictedChanges.dropFirst(step + 1)
        guard unique(change.after, at: change.occurrenceIndex, in: plan.predictedAfter),
              !pending.contains(where: { $0.before == change.after }) else {
            return [.ambiguousNote(occurrenceIndex: change.occurrenceIndex)]
        }
        if plan.overlapPolicy == .rejectNewSamePitchAndChannel,
           let peer = pending.first(where: {
               overlaps(change.after, $0.before) && !overlaps(change.before, $0.before)
           }) {
            return [.intermediateOverlap(
                occurrenceIndex: change.occurrenceIndex, pendingIndex: peer.occurrenceIndex
            )]
        }
    }
    return []
}
