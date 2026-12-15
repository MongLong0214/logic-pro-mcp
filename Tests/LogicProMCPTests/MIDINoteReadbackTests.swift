import Foundation
import Testing
@testable import LogicProMCP

@Suite struct MIDINoteReadbackTests {
    @Test func canonicalizationRemovesVelocityZeroTrimsOverlapAndSorts() {
        let canonical = canonicalize([
            makeNote(pitch: 67, start: 20, duration: 10, velocity: 70, channel: 2),
            makeNote(pitch: 64, start: 0, duration: 100, velocity: 90),
            makeNote(pitch: 60, start: 0, duration: 20, velocity: 110, channel: 2),
            makeNote(pitch: 60, start: 0, duration: 20, velocity: 90),
            makeNote(pitch: 64, start: 60, duration: 30, velocity: 80),
            makeNote(pitch: 70, start: 5, duration: 10, velocity: 0),
        ], ppq: 480)

        #expect(canonical == [
            makeNote(pitch: 60, start: 0, duration: 20, velocity: 90),
            makeNote(pitch: 60, start: 0, duration: 20, velocity: 110, channel: 2),
            makeNote(pitch: 64, start: 0, duration: 60, velocity: 90),
            makeNote(pitch: 67, start: 20, duration: 10, velocity: 70, channel: 2),
            makeNote(pitch: 64, start: 60, duration: 30, velocity: 80),
        ])
    }

    #if FAULT_TEST_SEAM
    @Test func regionDiffCountsIdenticalNotesAtTheSameTick() {
        let note = makeNote(pitch: 60, channel: 1)
        let pair = makeSnapshot(notes: [note, note])
        let single = makeSnapshot(notes: [note])
        #expect(diffRegions(before: pair, after: single)?.removed == [note])
        #expect(diffRegions(before: single, after: pair)?.added == [note])
    }

    @Test func simultaneousNotesTrimOnlyAtTheNextDistinctOnset() {
        let short = makeNote(pitch: 60, start: 0, duration: 10, channel: 1)
        let long = makeNote(pitch: 60, start: 0, duration: 100, channel: 1)
        let clipped = makeNote(pitch: 60, start: 0, duration: 40, channel: 1)
        let peer = makeNote(pitch: 64, start: 20, duration: 10, channel: 1)
        let next = makeNote(pitch: 60, start: 40, duration: 30, channel: 1)
        let off = makeNote(pitch: 60, start: 25, velocity: 0, channel: 1)
        let input = [long, short, long, peer, next, off]
        let expected = [short, clipped, clipped, peer, next]
        #expect(canonicalize(input, ppq: 480) == expected)
        #expect(canonicalize(input.reversed(), ppq: 480) == expected)
    }

    @Test func regionDiffReportsAddedAndRemovedNotes() {
        let removedNote = makeNote(pitch: 60)
        let unchanged = makeNote(pitch: 62, start: 120)
        let addedNote = makeNote(pitch: 64, start: 240)

        let result = diffRegions(
            before: makeSnapshot(notes: [removedNote, unchanged]),
            after: makeSnapshot(notes: [unchanged, addedNote])
        )

        #expect(result?.added == [addedNote])
        #expect(result?.removed == [removedNote])
    }

    @Test func regionDiffRejectsIncompleteSnapshot() {
        // An incomplete side must not drive a diff (decoded/incomplete payloads
        // keep their notes but are not trustworthy).
        let note = makeNote(pitch: 60)
        #expect(diffRegions(
            before: makeSnapshot(complete: false, notes: [note]),
            after: makeSnapshot(notes: [note])
        ) == nil)
    }

    @Test func regionDiffRejectsIncompleteAfterSnapshot() {
        // Symmetric to the before-side check: an incomplete AFTER snapshot also
        // fails closed.
        let note = makeNote(pitch: 60)
        #expect(diffRegions(
            before: makeSnapshot(notes: [note]),
            after: makeSnapshot(complete: false, notes: [note])
        ) == nil)
    }

    @Test func regionDiffCannotRoundDifferentPositionsOntoOneTick() {
        let a = makeSnapshot(ppq: 480, notes: [makeNote(pitch: 60, start: 1, duration: 480)])
        let b = makeSnapshot(ppq: 720, notes: [makeNote(pitch: 60, start: 2, duration: 720)])
        let forward = diffRegions(before: a, after: b)
        let reverse = diffRegions(before: b, after: a)
        #expect(forward?.ppq == 1440)
        #expect(reverse?.ppq == 1440)
        let earlier = makeNote(pitch: 60, start: 3, duration: 1440)
        let later = makeNote(pitch: 60, start: 4, duration: 1440)
        #expect(forward?.added == [later])
        #expect(forward?.removed == [earlier])
        #expect(reverse?.added == [earlier])
        #expect(reverse?.removed == [later])
    }

    @Test func commonGridPreservesExactInputsAndRefusesOverflow() {
        let a = makeSnapshot(ppq: 480, notes: [makeNote(pitch: 60, start: 2, duration: 480)])
        let b = makeSnapshot(ppq: 720, notes: [makeNote(pitch: 60, start: 3, duration: 720)])
        let exact = diffRegions(before: a, after: b)
        #expect(exact?.ppq == 720)
        #expect(exact?.added == [])
        #expect(exact?.removed == [])

        let odd = makeSnapshot(ppq: 2, notes: [makeNote(pitch: 60, start: 1, duration: 1)])
        #expect(diffRegions(before: odd, after: makeSnapshot(ppq: Int.max)) == nil)
        let large = makeSnapshot(ppq: 3, notes: [makeNote(pitch: 60, start: Int64.max / 2, duration: 1)])
        #expect(diffRegions(before: odd, after: large) == nil)
    }

    @Test func invalidSourceTimingCannotProduceARegionDelta() {
        let empty = makeSnapshot()
        for note in [
            makeNote(pitch: 60, duration: 0),
            makeNote(pitch: 60, duration: -1),
            makeNote(pitch: 60, start: -1),
        ] {
            let invalid = makeSnapshot(notes: [note])
            #expect(diffRegions(before: invalid, after: empty) == nil)
            #expect(diffRegions(before: empty, after: invalid) == nil)
        }
        // Downscaling would hide the overflow on the original grid.
        let overflow = makeNote(pitch: 60, start: Int64.max - 1, duration: 2)
        #expect(normalizePPQ([overflow], from: 960, to: 480) == nil)
        let off = makeNote(pitch: 60, duration: 0, velocity: 0)
        #expect(normalizePPQ([off], from: 960, to: 480) == [])
    }

    @Test func ppqScalingChecksTheExactResultAndNoteEnd() {
        let large = makeNote(pitch: 60, start: Int64.max - 3, duration: 2)
        let half = makeNote(pitch: 60, start: (Int64.max - 3) / 2, duration: 1)
        #expect(normalizePPQ([large], from: 960, to: 480) == [half])
        #expect(normalizePPQ([half], from: 480, to: 960) == [large])
        let overflowing = makeNote(pitch: 60, start: Int64.max / 2, duration: 1)
        #expect(normalizePPQ([overflowing], from: 1, to: 2) == nil)
    }

    @Test func exactScalingIgnoresOffGridNoteOffsAndKeepsAlignedNotes() {
        let off = makeNote(pitch: 60, start: 1, velocity: 0)
        let note = makeNote(pitch: 60, start: 2, duration: 4)
        let expected = makeNote(pitch: 60, start: 3, duration: 6)
        #expect(normalizePPQ([off, note], from: 480, to: 720) == [expected])
    }

    @Test func regionDiffNormalizesPPQAcrossSnapshots() {
        // The same musical note at ppq 480 vs ppq 960 is equal after PPQ
        // normalization — the diff normalizes across snapshots and reports no delta.
        let result = diffRegions(
            before: makeSnapshot(ppq: 480, notes: [makeNote(pitch: 60, start: 480, duration: 240)]),
            after: makeSnapshot(ppq: 960, notes: [makeNote(pitch: 60, start: 960, duration: 480)])
        )
        #expect(result?.added == [])
        #expect(result?.removed == [])
    }

    @Test func regionDiffMultisetHandlesRepeatedPitch() {
        // Same pitch at two distinct starts is two distinct notes; removing one
        // leaves exactly that one in `removed` — the diff is multiset-correct
        // (duplicate-preserving via firstIndex/remove), not set-based.
        let a = makeNote(pitch: 60, start: 0, duration: 60)
        let b = makeNote(pitch: 60, start: 120, duration: 60)
        let result = diffRegions(
            before: makeSnapshot(notes: [a, b]),
            after: makeSnapshot(notes: [b])
        )
        #expect(result?.added == [])
        #expect(result?.removed == [a])
    }

    @Test func rePairedCompleteProofIsNotComplete() {
        // A completeness proof minted for one payload cannot certify a different
        // note set: `complete` recomputes the binding from the snapshot's notes.
        let region = MIDIRegionReference(targetRef: TargetReference(rawValue: "trk_test"), regionIndex: 0)
        let genuine = MIDIRegionNoteSnapshot.makeCompleteForTesting(
            regionReference: region, projectEpoch: 1, ppq: 480, notes: [makeNote(pitch: 61)]
        )
        #expect(genuine.complete)
        let reNoted = MIDIRegionNoteSnapshot(
            regionReference: region,
            projectEpoch: 1,
            noteCompleteness: genuine.noteCompleteness,  // proof bound to pitch 61
            provenance: .eventListAX,
            ppq: 480,
            notes: [makeNote(pitch: 60)],  // NOT what the proof was bound to
            tempoMap: [],
            timeSignatures: []
        )
        #expect(!reNoted.complete)
    }

    @Test func opaqueRegionBindingsRequireTheOriginalBytes() {
        // Reordered combining marks compare equal as text and have equal byte counts.
        let first = TargetReference(rawValue: "rgn_q\u{301}\u{327}")
        let second = TargetReference(rawValue: "rgn_q\u{327}\u{301}")
        #expect(first.rawValue == second.rawValue)
        #expect(first.rawValue.utf8.count == second.rawValue.utf8.count)
        let original = MIDIRegionReference(targetRef: first, regionIndex: 0)
        let other = MIDIRegionReference(targetRef: second, regionIndex: 0)
        #expect(Set([original, other]).count == 2)

        let snapshot = MIDIRegionNoteSnapshot.makeCompleteForTesting(
            regionReference: original, projectEpoch: 1, ppq: 480, notes: [makeNote(pitch: 60)]
        )
        let transplanted = MIDIRegionNoteSnapshot(
            regionReference: other, projectEpoch: 1, noteCompleteness: snapshot.noteCompleteness,
            provenance: .eventListAX, ppq: 480, notes: snapshot.notes, tempoMap: [], timeSignatures: []
        )
        #expect(snapshot.complete)
        #expect(!transplanted.complete)
        #expect(diffRegions(before: snapshot, after: transplanted) == nil)
    }

    @Test func envelopeTransplantIsNotComplete() {
        // A completeness proof also seals the snapshot IDENTITY it certifies, so a
        // genuine proof transplanted onto a foreign envelope (different region,
        // epoch, provenance, or conversion pipeline) — even with identical
        // notes+PPQ — cannot read complete. Each field is flipped alone, so
        // dropping any one field from the binding turns that assertion red.
        let notes = [makeNote(pitch: 60)]
        let regionA = MIDIRegionReference(targetRef: TargetReference(rawValue: "trk_A"), regionIndex: 0)
        let genuine = MIDIRegionNoteSnapshot.makeCompleteForTesting(
            regionReference: regionA, projectEpoch: 1, ppq: 480, notes: notes
        )
        #expect(genuine.complete)

        func transplant(
            region: MIDIRegionReference = regionA,
            epoch: UInt64 = 1,
            provenance: MIDIReadbackProvenance = .eventListAX,
            pipeline: String = MIDIRegionNoteSnapshot.eventListConversionID
        ) -> MIDIRegionNoteSnapshot {
            MIDIRegionNoteSnapshot(
                regionReference: region,
                projectEpoch: epoch,
                noteCompleteness: genuine.noteCompleteness,
                provenance: provenance,
                ppq: 480,
                notes: notes,
                tempoMap: [],
                timeSignatures: [],
                conversionPipelineID: pipeline
            )
        }

        // Faithful transplant onto the SAME envelope stays complete (guards that
        // the helper itself is honest — otherwise the checks below pass vacuously).
        #expect(transplant().complete)
        // Each identity field, changed alone, breaks completeness.
        #expect(!transplant(region: MIDIRegionReference(
            targetRef: TargetReference(rawValue: "trk_B"), regionIndex: 0)).complete)
        #expect(!transplant(region: MIDIRegionReference(
            targetRef: TargetReference(rawValue: "trk_A"), regionIndex: 7)).complete)
        #expect(!transplant(epoch: 999).complete)
        #expect(!transplant(provenance: .controlledSMFExport).complete)
        #expect(!transplant(pipeline: "not-the-real-pipeline").complete)
    }
    #endif

    @Test func nonPositivePPQNormalizationFailsClosed() {
        // normalizePPQ (used by diffRegions) must return nil for a non-positive PPQ,
        // never fall back to unscaled notes — a comparison of unscaled ticks would
        // be untrustworthy.
        let note = makeNote(pitch: 60)
        for pair in [(0, 480), (-1, 480), (480, 0), (480, -5)] {
            if normalizePPQ([note], from: pair.0, to: pair.1) != nil {
                Issue.record("normalizePPQ must fail closed on non-positive PPQ (from=\(pair.0), to=\(pair.1))")
            }
        }
    }

    @Test func providerGateHasNoPublicProviderBeforeQualification() {
        let registry = QualifiedProviderRegistry()

        #expect(registry.publicProvider() == nil)
        #expect(registry.candidateProvenances() == [
            .eventListAX,
            .controlledSMFExport,
            .projectPackageParser,
            .playbackCapture,
        ])
        #expect(registry.qualificationStatuses().allSatisfy {
            !$0.qualified && !$0.requiredProofs.isEmpty
        })
    }

    #if FAULT_TEST_SEAM
    @Test func completeSnapshotHasNoReasonIncompleteCarriesEnumReason() {
        let complete = makeSnapshot(complete: true)
        let incomplete = makeSnapshot(complete: false)

        #expect(complete.partialReason == nil)
        #expect(complete.noteCompleteness.partialReason == nil)
        #expect(incomplete.noteCompleteness.partialReason == .timingUnproven)
    }
    #endif

    @Test func featureFlagDefaultsToFalse() {
        let key = "LOGIC_MCP_ADR010_MIDI_READBACK"
        let previous = ProcessInfo.processInfo.environment[key]
        unsetenv(key)
        defer {
            if let previous {
                setenv(key, previous, 1)
            } else {
                unsetenv(key)
            }
        }

        #expect(!FeatureFlags.adr010MidiReadback)
    }

    #if FAULT_TEST_SEAM
    private func makeSnapshot(
        complete: Bool = true,
        provenance: MIDIReadbackProvenance = .eventListAX,
        ppq: Int = 480,
        notes: [MIDINoteEvent] = []
    ) -> MIDIRegionNoteSnapshot {
        let region = MIDIRegionReference(
            targetRef: TargetReference(rawValue: "trk_test"),
            regionIndex: 0
        )
        return complete
            ? .makeCompleteForTesting(
                regionReference: region, projectEpoch: 1, ppq: ppq, notes: notes, provenance: provenance
            )
            : .makeIncompleteForTesting(
                regionReference: region, projectEpoch: 1, ppq: ppq, provenance: provenance
            )
    }
    #endif

    private func makeNote(
        pitch: UInt8,
        start: Int64 = 0,
        duration: Int64 = 120,
        velocity: UInt8 = 100,
        channel: UInt8 = 1
    ) -> MIDINoteEvent {
        MIDINoteEvent(
            pitch: pitch,
            startTicks: start,
            durationTicks: duration,
            velocity: velocity,
            channel: channel
        )
    }
}
