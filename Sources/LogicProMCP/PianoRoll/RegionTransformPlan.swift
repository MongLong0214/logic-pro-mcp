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
    case setVelocityClamped(requested: Int, applied: UInt8)
    case samePitchAndChannelOverlaps(count: Int)
}

struct RegionTransformPlan: Sendable {
    let regionRef: MIDIRegionReference
    var boundProjectEpoch: UInt64 { beforeSnapshot.projectEpoch }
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
    let transformedNotes = applyTransform(
        transform,
        to: selectedNotes,
        ppq: beforeSnapshot.ppq
    )
    var predictedAfter = beforeSnapshot.notes
    for (index, note) in zip(selectedOccurrenceIndices, transformedNotes) {
        predictedAfter[index] = note
    }
    guard predictedAfter.allSatisfy(isValidPlanNote),
          overlapPolicy.permits(before: beforeSnapshot.notes, after: predictedAfter) else { return nil }
    let predictedChanges = selectedOccurrenceIndices.compactMap { index in
        let before = beforeSnapshot.notes[index]
        let after = predictedAfter[index]
        return before == after ? nil : MIDINoteTransformChange(
            occurrenceIndex: index,
            before: before,
            after: after
        )
    }
    guard let predictedOverlapPairs = samePitchAndChannelOverlapPairs(
        in: predictedAfter
    ) else { return nil }
    var warnings: [RegionTransformPlanWarning] = []
    if selectedOccurrenceIndices.isEmpty {
        warnings.append(.emptySelection)
    } else if predictedChanges.isEmpty {
        warnings.append(.noChangesPredicted)
    }
    if case .setVelocity(let requested) = transform,
       !(1...127).contains(requested),
       let applied = transformedNotes.first?.velocity {
        warnings.append(.setVelocityClamped(requested: requested, applied: applied))
    }
    if !predictedOverlapPairs.isEmpty {
        warnings.append(
            .samePitchAndChannelOverlaps(count: predictedOverlapPairs.count)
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

private extension MIDIOverlapPolicy {
    func permits(before: [MIDINoteEvent], after: [MIDINoteEvent]) -> Bool {
        switch self {
        case .allow:
            return true
        case .rejectNewSamePitchAndChannel:
            guard let beforePairs = samePitchAndChannelOverlapPairs(in: before),
                  let afterPairs = samePitchAndChannelOverlapPairs(in: after) else { return false }
            return afterPairs.isSubset(of: beforePairs)
        }
    }
}

private struct MIDINoteOverlapPair: Hashable {
    let lowerIndex: Int
    let upperIndex: Int
}

private func samePitchAndChannelOverlapPairs(
    in notes: [MIDINoteEvent]
) -> Set<MIDINoteOverlapPair>? {
    var pairs: Set<MIDINoteOverlapPair> = []
    for lowerIndex in notes.indices {
        let lower = notes[lowerIndex]
        let (lowerEnd, lowerOverflow) = lower.startTicks.addingReportingOverflow(
            lower.durationTicks
        )
        guard !lowerOverflow else { return nil }

        for upperIndex in notes.indices where upperIndex > lowerIndex {
            let upper = notes[upperIndex]
            guard lower.pitch == upper.pitch,
                  lower.channel == upper.channel else { continue }
            let (upperEnd, upperOverflow) = upper.startTicks.addingReportingOverflow(
                upper.durationTicks
            )
            guard !upperOverflow else { return nil }
            if lower.startTicks < upperEnd, upper.startTicks < lowerEnd {
                pairs.insert(MIDINoteOverlapPair(
                    lowerIndex: lowerIndex,
                    upperIndex: upperIndex
                ))
            }
        }
    }
    return pairs
}

enum PlanApplyRejection: Equatable, Sendable {
    case staleProjectEpoch(bound: UInt64, current: UInt64)
    case snapshotIncomplete
    case regionMismatch
    case snapshotChanged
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
    guard case .complete(let proof) = currentSnapshot.noteCompleteness,
          proof.contentBinding.utf8.elementsEqual(plan.beforeFingerprint.utf8)
    else { return [.snapshotChanged] }
    return []
}

/// Independent arithmetic for one authored scalar change. Never infer the
/// requested value from the writer or from a subsequent observation.
struct NoteEdit: Sendable {
    enum Request: Sendable {
        case velocity(Int)
        case scale(percent: Int, pivot: Int)
        case transpose(Int)
    }
    let plan: RegionTransformPlan
    let expected: [MIDINoteEvent]
    let occurrence: Int
    var change: MIDINoteTransformChange { plan.predictedChanges[0] }
    var pitchEdit: Bool { change.before.pitch != change.after.pitch }

    init?(snapshot: MIDIRegionNoteSnapshot, index: Int, request: Request, restoring: Bool = false) {
        guard snapshot.notes.indices.contains(index) else { return nil }
        let old = snapshot.notes[index]
        var pitch = Int(old.pitch), velocity = Int(old.velocity)
        let transform: MIDITransform
        switch request {
        case .velocity(let value):
            velocity = value
            transform = .setVelocity(value)
        case .scale(let percent, let pivot):
            guard (0...127).contains(pivot), (0...12700).contains(percent) else { return nil }
            velocity = (pivot * 100 + (velocity - pivot) * percent + 50) / 100
            transform = .scaleVelocityPercent(percent: percent, pivot: pivot)
        case .transpose(let delta):
            guard (-127...127).contains(delta) else { return nil }
            pitch += delta
            transform = .transpose(semitones: delta)
        }
        guard (0...127).contains(pitch), (1...127).contains(velocity) else { return nil }
        let new = MIDINoteEvent(pitch: UInt8(pitch), startTicks: old.startTicks,
            durationTicks: old.durationTicks, velocity: UInt8(velocity), channel: old.channel)
        var population = snapshot.notes
        guard old != new, restoring || !population.contains(new) else { return nil }
        population[index] = new
        guard let plan = planTransform(region: snapshot.regionReference, selection: .occurrences([index]),
                  overlapPolicy: .allow, transform: transform, beforeSnapshot: snapshot),
              plan.predictedChanges.count == 1, plan.predictedAfter == population else { return nil }
        self.plan = plan
        expected = population
        occurrence = 1 + snapshot.notes.prefix(index).filter { $0 == old }.count
    }

    func inverse(on fresh: MIDIRegionNoteSnapshot) -> NoteEdit? {
        // A replacement with the same post-image must not inherit the
        // edit. Compare all peers indistinguishable except for the edited field.
        func peers(_ notes: [MIDINoteEvent]) -> [UInt8] {
            notes.compactMap { note -> UInt8? in
                let old = change.before
                guard note.startTicks == old.startTicks, note.durationTicks == old.durationTicks,
                      note.channel == old.channel else { return nil }
                if pitchEdit { return note.velocity == old.velocity ? note.pitch : nil }
                return note.pitch == old.pitch ? note.velocity : nil
            }.sorted()
        }
        guard peers(fresh.notes) == peers(expected), fresh.regionReference == plan.regionRef, fresh.projectEpoch == plan.boundProjectEpoch,
              fresh.ppq == plan.beforeSnapshot.ppq,
              let index = fresh.notes.firstIndex(of: change.after),
              index == fresh.notes.lastIndex(of: change.after),
              fresh.notes.filter({ $0 == change.before }).count == expected.filter({ $0 == change.before }).count
        else { return nil }
        return NoteEdit(snapshot: fresh, index: index, request: pitchEdit
            ? .transpose(Int(change.before.pitch) - Int(change.after.pitch))
            : .velocity(Int(change.before.velocity)), restoring: true)
    }
}
