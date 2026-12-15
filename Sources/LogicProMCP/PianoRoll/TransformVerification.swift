enum TransformVerdict: Equatable, Sendable {
    case stateA
    case stateBUnverified(reason: String)
    case mismatch(unexpected: [MIDINoteEvent])
}

func verifyTransform(
    plan: RegionTransformPlan,
    observedAfter: MIDIRegionNoteSnapshot,
    expected: IndependentExpectedProof
) -> TransformVerdict {
    guard observedAfter.complete else {
        return .stateBUnverified(
            reason: observedAfter.partialReason ?? "Post-write MIDI snapshot is incomplete"
        )
    }
    guard observedAfter.regionReference == plan.regionRef else {
        return .stateBUnverified(reason: "Post-write region does not match the transform plan")
    }
    guard let expectedEpoch = plan.expectedPostWriteEpoch,
          observedAfter.projectEpoch == expectedEpoch else {
        return .stateBUnverified(reason: "Post-write project epoch transition is not verified")
    }
    guard let independent = expected.independentPayload else {
        return .stateBUnverified(reason: "expected must carry a sealed independent provenance proof")
    }
    guard independent.rootID != observedAfter.conversionPipelineID else {
        return .stateBUnverified(reason: "expected root shares the observed conversion pipeline")
    }
    guard independent.region == observedAfter.regionReference else {
        return .stateBUnverified(reason: "expected proof is not bound to the observed region")
    }
    guard independent.contentBinding == midiRegionNoteDigest(independent.notes, ppq: independent.ppq) else {
        return .stateBUnverified(reason: "expected proof content binding is invalid")
    }
    guard observedAfter.ppq > 0, independent.ppq > 0 else {
        return .stateBUnverified(reason: "PPQ must be positive")
    }

    let actual = canonicalize(observedAfter.notes, ppq: observedAfter.ppq)
    guard let normalized = normalizePPQ(
        independent.notes,
        from: independent.ppq,
        to: observedAfter.ppq
    ) else {
        return .stateBUnverified(reason: "PPQ normalization overflow")
    }
    let wanted = canonicalize(normalized, ppq: observedAfter.ppq)
    guard actual != wanted else {
        return .stateBUnverified(
            reason: "R1 grants no positive match; independent positive verification is R2 live-ingestion"
        )
    }

    var unmatched = wanted
    var unexpected: [MIDINoteEvent] = []
    for note in actual {
        if let index = unmatched.firstIndex(of: note) {
            unmatched.remove(at: index)
        } else {
            unexpected.append(note)
        }
    }
    return .mismatch(unexpected: unexpected)
}

/// Read-only candidate for one scalar edit. Agreement with a prediction
/// proves neither write ownership nor restoration. Never replay automatically.
func planVelocityCompensation(
    plan: RegionTransformPlan,
    observedAfter: MIDIRegionNoteSnapshot
) -> RegionTransformPlan? {
    let before = plan.beforeSnapshot
    guard case .setVelocity = plan.transform,
          plan.predictedChanges.count == 1, let change = plan.predictedChanges.first,
          plan.selectedOccurrenceIndices == [change.occurrenceIndex],
          before.provenance == .eventListAX,
          before.conversionPipelineID == MIDIRegionNoteSnapshot.eventListConversionID,
          validateApply(plan: plan, currentSnapshot: before).isEmpty,
          observedAfter.projectEpoch == plan.expectedPostWriteEpoch,
          observedAfter.provenance == before.provenance,
          observedAfter.conversionPipelineID == before.conversionPipelineID,
          observedAfter.ppq == before.ppq,
          observedAfter.notes == plan.predictedAfter else { return nil }

    // Require the same ordering and a unique post-edit occurrence. A row
    // that became identical to another note cannot be selected by index.
    guard let inverse = planTransform(
        region: plan.regionRef,
        selection: .occurrences([change.occurrenceIndex]),
        transform: .setVelocity(Int(change.before.velocity)),
        beforeSnapshot: observedAfter
    ), inverse.predictedAfter == before.notes,
       validateApply(plan: inverse, currentSnapshot: observedAfter).isEmpty else { return nil }
    return inverse
}
