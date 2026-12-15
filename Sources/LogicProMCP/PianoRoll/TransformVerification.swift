enum TransformVerdict: Equatable, Sendable {
    case stateA
    case stateBUnverified(reason: String)
    /// Both lists use the observed PPQ and retain duplicate occurrences.
    case mismatch(unexpected: [MIDINoteEvent], missing: [MIDINoteEvent])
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
    let (expectedEpoch, overflow) = plan.boundProjectEpoch.addingReportingOverflow(1)
    guard !overflow, observedAfter.projectEpoch == expectedEpoch else {
        return .stateBUnverified(reason: "Post-write project epoch transition is not verified")
    }
    guard let independent = expected.independentPayload else {
        return .stateBUnverified(reason: "expected must carry a sealed independent provenance proof")
    }
    if let reason = observedAfter.comparisonSourceRefusal(expectedRootID: independent.rootID) {
        return .stateBUnverified(reason: reason)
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

    guard observedAfter.notes.allSatisfy(hasValidMIDIFields),
          independent.notes.allSatisfy(hasValidMIDIFields) else {
        return .stateBUnverified(reason: "invalid MIDI fields")
    }
    guard observedAfter.notes.allSatisfy(hasValidComparisonTiming),
          independent.notes.allSatisfy(hasValidComparisonTiming) else {
        return .stateBUnverified(reason: "invalid note timing")
    }
    let actual = comparisonNotes(observedAfter.notes, ppq: observedAfter.ppq)
    guard let normalized = normalizePPQ(
        independent.notes,
        from: independent.ppq,
        to: observedAfter.ppq
    ) else {
        return .stateBUnverified(reason: "PPQ normalization overflow or fractional tick")
    }
    let wanted = comparisonNotes(normalized, ppq: observedAfter.ppq)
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
    return .mismatch(unexpected: unexpected, missing: unmatched)
}

func compensationNotes(plan: RegionTransformPlan) -> [MIDINoteEvent] {
    plan.beforeSnapshot.notes
}
