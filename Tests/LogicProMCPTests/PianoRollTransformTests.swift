import Foundation
import Testing
@testable import LogicProMCP

@Suite("ADR-015 Piano Roll Transform")
struct PianoRollTransformTests {
    @Test func transposeClampsPitch() {
        let notes = [note(pitch: 1), note(pitch: 120)]

        #expect(applyTransform(.transpose(semitones: -12), to: notes, ppq: 480) == [
            note(pitch: 0),
            note(pitch: 108),
        ])
        #expect(applyTransform(.transpose(semitones: 12), to: notes, ppq: 480) == [
            note(pitch: 13),
            note(pitch: 127),
        ])
    }

    @Test func velocityControlUsesMeasuredLogicUnits() {
        func value(_ raw: Int64, _ from: UInt8, _ to: UInt8, pitch: Bool = false) -> Int64? {
            EventListReadbackCollector.controlValue(from: NSNumber(value: raw), value: from, to: to, pitch: pitch)?.int64Value
        }
        // #302 four-velocity record_sequence and independent slider census: each reads as its own velocity.
        let measured: [UInt8: Int64] = [1: 33_554_432, 64: 2_147_483_648, 100: 3_374_579_712, 127: 4_294_901_760]
        for (byte, raw) in measured { #expect(value(raw, byte, byte) == raw) }
        // #303, 13.0.1, 2026-12-28: 91 and 92 reached from 100 keep the lower bits of 100.
        #expect(value(3_374_579_712, 100, 91) == 3_072_589_824)
        #expect(value(3_072_589_824, 91, 92) == 3_106_144_256)
        #expect(value(3_072_589_824, 91, 100) == 3_374_579_712)
        for byte in UInt8(1)...127 { #expect(value(3_374_579_712, 100, byte).map { $0 >> 25 } == Int64(byte)) }
        // A control in other units is not guessed at.
        #expect(value(100, 100, 91) == nil && value(3_072_589_824, 92, 91) == nil)
        #expect(value(60, 60, 61, pitch: true) == 61 && value(60, 61, 62, pitch: true) == nil)
    }

    @Test func setVelocityClampsToMidiRange() {
        let notes = [note(pitch: 60, velocity: 40), note(pitch: 64, velocity: 100)]

        #expect(applyTransform(.setVelocity(0), to: notes, ppq: 480).map(\.velocity) == [1, 1])
        #expect(applyTransform(.setVelocity(200), to: notes, ppq: 480).map(\.velocity) == [127, 127])
    }

    @Test func scaleVelocityUsesPivotAndClamps() {
        let notes = [
            note(pitch: 60, velocity: 1),
            note(pitch: 62, velocity: 80),
            note(pitch: 64, velocity: 127),
        ]

        #expect(
            applyTransform(
                .scaleVelocity(factor: 2, pivot: 64),
                to: notes,
                ppq: 480
            ).map(\.velocity) == [1, 96, 127]
        )
    }

    @Test func quantizeAppliesGridStrengthAndSwing() {
        let notes = [note(pitch: 60, start: 350)]

        #expect(QuantizeGrid.sixteenth.ticks(ppq: 480) == 120)
        #expect(
            applyTransform(
                .quantize(grid: .eighth, strength: 0.5, swing: 0.5),
                to: notes,
                ppq: 480
            ) == [note(pitch: 60, start: 325)]
        )
    }

    @Test func humanizeIsSeedDeterministic() {
        let notes = [
            note(pitch: 60, start: 100, velocity: 30),
            note(pitch: 62, start: 200, velocity: 70),
            note(pitch: 64, start: 300, velocity: 120),
        ]
        let transform = MIDITransform.humanize(timingTicks: 40, velocity: 20, seed: 42)

        let first = applyTransform(transform, to: notes, ppq: 480)
        let second = applyTransform(transform, to: notes, ppq: 480)
        let differentSeed = applyTransform(
            .humanize(timingTicks: 40, velocity: 20, seed: 43),
            to: notes,
            ppq: 480
        )

        #expect(first == second)
        #expect(first != differentSeed)
    }

    #if FAULT_TEST_SEAM
    @Test func incompleteBeforeSnapshotCannotProducePlan() {
        #expect(
            planTransform(
                region: region(),
                transform: .transpose(semitones: 2),
                beforeSnapshot: snapshot(complete: false)
            ) == nil
        )
    }

    @Test func planPredictionUsesTheBoundSnapshotPPQ() throws {
        let target = region()
        let plan = try #require(
            planTransform(
                region: target,
                transform: .quantize(grid: .eighth, strength: 1, swing: 0),
                beforeSnapshot: snapshot(
                    region: target,
                    notes: [note(pitch: 60, start: 350)],
                    ppq: 960
                )
            )
        )

        #expect(plan.predictedAfter == [note(pitch: 60, start: 480)])
    }

    @Test func planReusesTheExactSnapshotBindingAsItsBeforeFingerprint() throws {
        let before = snapshot(
            generation: 42,
            notes: [
                note(pitch: 60, start: 0, velocity: 40),
                note(pitch: 60, start: 0, velocity: 40),
                note(pitch: 64, start: 960, velocity: 70),
            ],
            ppq: 960
        )
        let plan = try #require(
            planTransform(
                region: before.regionReference,
                selection: .occurrences([2, 0]),
                transform: .setVelocity(90),
                beforeSnapshot: before
            )
        )

        #expect(plan.beforeFingerprint == midiSnapshotCompletenessBinding(
            regionReference: before.regionReference,
            projectEpoch: before.projectEpoch,
            provenance: before.provenance,
            conversionPipelineID: before.conversionPipelineID,
            notes: before.notes,
            ppq: before.ppq
        ))
    }

    @Test func nonpositiveSnapshotPPQCannotProducePlan() {
        #expect(
            planTransform(
                region: region(),
                transform: .transpose(semitones: 2),
                beforeSnapshot: snapshot(notes: [note(pitch: 60)], ppq: 0)
            ) == nil
        )
    }

    @Test func outOfRangeSnapshotNoteCannotProducePlan() {
        let invalidNotes = [
            note(pitch: 128),
            note(pitch: 60, velocity: 0),
            note(pitch: 60, channel: 0),
            note(pitch: 60, channel: 17),
            note(pitch: 60, start: -1),
            note(pitch: 60, duration: 0),
            note(pitch: 60, duration: -1),
            note(pitch: 60, start: Int64.max, duration: 1),
        ]

        for invalidNote in invalidNotes {
            #expect(
                planTransform(
                    region: region(),
                    transform: .transpose(semitones: 0),
                    beforeSnapshot: snapshot(notes: [invalidNote])
                ) == nil
            )
        }
    }

    @Test func predictedNoteEndOverflowCannotProducePlan() {
        let lastValidTick = Int64.max
        #expect(
            planTransform(
                region: region(),
                transform: .quantize(grid: .quarter, strength: 1, swing: 0),
                beforeSnapshot: snapshot(notes: [
                    note(
                        pitch: 60,
                        start: 300,
                        duration: lastValidTick - 300
                    ),
                ])
            ) == nil
        )
    }

    @Test func exactMidiRangeBoundariesCanProducePlan() throws {
        let boundary = note(
            pitch: 127,
            start: 0,
            duration: Int64.max,
            velocity: 1,
            channel: 16
        )
        let plan = try #require(
            planTransform(
                region: region(),
                transform: .transpose(semitones: 0),
                beforeSnapshot: snapshot(notes: [boundary])
            )
        )

        #expect(plan.predictedAfter == [boundary])
    }

    @Test func planTransformsOnlyTheSelectedDuplicateOccurrence() throws {
        let duplicate = note(pitch: 60, velocity: 40)
        let untouched = note(pitch: 67, velocity: 70)
        let plan = try #require(
            planTransform(
                region: region(),
                selection: .occurrences([1]),
                transform: .setVelocity(90),
                beforeSnapshot: snapshot(notes: [duplicate, duplicate, untouched])
            )
        )

        #expect(plan.selectedOccurrenceIndices == [1])
        #expect(plan.predictedAfter == [
            duplicate,
            note(pitch: 60, velocity: 90),
            untouched,
        ])
    }

    @Test func duplicateOrOutOfBoundsOccurrenceSelectionCannotProducePlan() {
        let notes = [note(pitch: 60), note(pitch: 64)]
        for invalidSelection in [
            MIDINoteSelection.occurrences([0, 0]),
            .occurrences([-1]),
            .occurrences([2]),
        ] {
            #expect(
                planTransform(
                    region: region(),
                    selection: invalidSelection,
                    transform: .transpose(semitones: 1),
                    beforeSnapshot: snapshot(notes: notes)
                ) == nil
            )
        }
    }

    @Test func selectedOccurrenceOrderDoesNotChangeSeededPrediction() throws {
        let notes = [
            note(pitch: 60, start: 100, velocity: 30),
            note(pitch: 62, start: 200, velocity: 70),
            note(pitch: 64, start: 300, velocity: 120),
        ]
        let transform = MIDITransform.humanize(timingTicks: 40, velocity: 20, seed: 42)
        let reverseOrder = try #require(
            planTransform(
                region: region(),
                selection: .occurrences([2, 0]),
                transform: transform,
                beforeSnapshot: snapshot(notes: notes)
            )
        )
        let canonicalOrder = try #require(
            planTransform(
                region: region(),
                selection: .occurrences([0, 2]),
                transform: transform,
                beforeSnapshot: snapshot(notes: notes)
            )
        )

        #expect(reverseOrder.selectedOccurrenceIndices == [0, 2])
        #expect(reverseOrder.predictedAfter == canonicalOrder.predictedAfter)
        #expect(reverseOrder.predictedAfter[1] == notes[1])
    }

    @Test func planProjectsSelectedCountAndExactOccurrenceChanges() throws {
        let notes = [
            note(pitch: 60, start: 0, velocity: 40),
            note(pitch: 60, start: 0, velocity: 40),
            note(pitch: 64, start: 240, velocity: 70),
        ]
        let plan = try #require(
            planTransform(
                region: region(),
                selection: .occurrences([2, 0]),
                transform: .setVelocity(90),
                beforeSnapshot: snapshot(notes: notes)
            )
        )

        #expect(plan.selectedCount == 2)
        #expect(plan.predictedChanges == [
            MIDINoteTransformChange(
                occurrenceIndex: 0,
                before: notes[0],
                after: note(pitch: 60, start: 0, velocity: 90)
            ),
            MIDINoteTransformChange(
                occurrenceIndex: 2,
                before: notes[2],
                after: note(pitch: 64, start: 240, velocity: 90)
            ),
        ])
        #expect(plan.predictedAfter[1] == notes[1])
    }

    @Test func selectedNoOpCountsAsSelectedButNotAsAChange() throws {
        let notes = [
            note(pitch: 60, velocity: 64),
            note(pitch: 62, velocity: 30),
        ]
        let plan = try #require(
            planTransform(
                region: region(),
                selection: .occurrences([0, 1]),
                transform: .setVelocity(64),
                beforeSnapshot: snapshot(notes: notes)
            )
        )

        #expect(plan.selectedCount == 2)
        #expect(plan.predictedChanges == [
            MIDINoteTransformChange(
                occurrenceIndex: 1,
                before: notes[1],
                after: note(pitch: 62, velocity: 64)
            ),
        ])
    }

    @Test func allSelectionReportsAnEmptyChangeProjectionForANoOp() throws {
        let notes = [note(pitch: 60), note(pitch: 62)]
        let plan = try #require(
            planTransform(
                region: region(),
                transform: .transpose(semitones: 0),
                beforeSnapshot: snapshot(notes: notes)
            )
        )

        #expect(plan.selectedCount == 2)
        #expect(plan.predictedChanges.isEmpty)
    }

    @Test func planWarningsDistinguishEmptySelectionFromASelectedNoOp() throws {
        let notes = [note(pitch: 60)]
        let empty = try #require(
            planTransform(
                region: region(),
                selection: .occurrences([]),
                transform: .transpose(semitones: 1),
                beforeSnapshot: snapshot(notes: notes)
            )
        )
        let selectedNoOp = try #require(
            planTransform(
                region: region(),
                transform: .transpose(semitones: 0),
                beforeSnapshot: snapshot(notes: notes)
            )
        )

        #expect(empty.warnings == [.emptySelection])
        #expect(selectedNoOp.warnings == [.noChangesPredicted])
    }

    @Test func planWarningsReportEveryResultingSamePitchChannelOverlapPair() throws {
        let existingOverlap = [
            note(pitch: 60, start: 0, duration: 120),
            note(pitch: 60, start: 60, duration: 120),
        ]
        let preserved = try #require(
            planTransform(
                region: region(),
                transform: .setVelocity(90),
                beforeSnapshot: snapshot(notes: existingOverlap)
            )
        )
        let removed = try #require(
            planTransform(
                region: region(),
                selection: .occurrences([1]),
                transform: .transpose(semitones: 1),
                beforeSnapshot: snapshot(notes: existingOverlap)
            )
        )
        let allowedNew = try #require(
            planTransform(
                region: region(),
                selection: .occurrences([1]),
                overlapPolicy: .allow,
                transform: .transpose(semitones: -1),
                beforeSnapshot: snapshot(notes: [
                    note(pitch: 60, start: 0, duration: 120),
                    note(pitch: 61, start: 60, duration: 120),
                ])
            )
        )

        #expect(preserved.warnings == [.samePitchAndChannelOverlaps(count: 1)])
        #expect(removed.warnings.isEmpty)
        #expect(allowedNew.warnings == [.samePitchAndChannelOverlaps(count: 1)])
    }

    @Test func ordinaryChangedPlanHasNoWarnings() throws {
        let plan = try #require(
            planTransform(
                region: region(),
                transform: .setVelocity(90),
                beforeSnapshot: snapshot(notes: [note(pitch: 60, velocity: 40)])
            )
        )

        #expect(plan.warnings.isEmpty)
    }

    @Test func planWarningsReportSetVelocityClamp() throws {
        let scenarios: [(requested: Int, applied: UInt8)] = [
            (requested: 0, applied: 1),
            (requested: 200, applied: 127),
        ]

        for scenario in scenarios {
            let plan = try #require(
                planTransform(
                    region: region(),
                    transform: .setVelocity(scenario.requested),
                    beforeSnapshot: snapshot(notes: [note(pitch: 60, velocity: 40)])
                )
            )

            #expect(plan.predictedAfter.map(\.velocity) == [scenario.applied])
            #expect(plan.warnings == [
                .setVelocityClamped(
                    requested: scenario.requested,
                    applied: scenario.applied
                ),
            ])
        }
    }

    @Test func defaultPolicyRejectsANewSamePitchChannelOverlap() {
        let notes = [
            note(pitch: 60, start: 0, duration: 120),
            note(pitch: 60, start: 180, duration: 60),
        ]

        #expect(
            planTransform(
                region: region(),
                selection: .occurrences([1]),
                transform: .quantize(grid: .quarter, strength: 1, swing: 0),
                beforeSnapshot: snapshot(notes: notes)
            ) == nil
        )
    }

    @Test func defaultPolicyPreservesAnExistingOverlap() throws {
        let notes = [
            note(pitch: 60, start: 0, duration: 120, velocity: 40),
            note(pitch: 60, start: 60, duration: 120, velocity: 70),
        ]
        let plan = try #require(
            planTransform(
                region: region(),
                selection: .occurrences([0]),
                transform: .setVelocity(90),
                beforeSnapshot: snapshot(notes: notes)
            )
        )

        #expect(plan.overlapPolicy == .rejectNewSamePitchAndChannel)
        #expect(plan.predictedAfter == [
            note(pitch: 60, start: 0, duration: 120, velocity: 90),
            notes[1],
        ])
    }

    @Test func explicitAllowPolicyPermitsANewOverlap() throws {
        let notes = [
            note(pitch: 60, start: 0, duration: 120),
            note(pitch: 60, start: 180, duration: 60),
        ]
        let plan = try #require(
            planTransform(
                region: region(),
                selection: .occurrences([1]),
                overlapPolicy: .allow,
                transform: .quantize(grid: .quarter, strength: 1, swing: 0),
                beforeSnapshot: snapshot(notes: notes)
            )
        )

        #expect(plan.overlapPolicy == .allow)
        #expect(plan.predictedAfter == [
            notes[0],
            note(pitch: 60, start: 0, duration: 60),
        ])
    }

    @Test func overlapPolicyKeepsChannelsIndependent() throws {
        let notes = [
            note(pitch: 60, start: 0, duration: 120, channel: 1),
            note(pitch: 60, start: 180, duration: 60, channel: 2),
        ]
        let plan = try #require(
            planTransform(
                region: region(),
                selection: .occurrences([1]),
                transform: .quantize(grid: .quarter, strength: 1, swing: 0),
                beforeSnapshot: snapshot(notes: notes)
            )
        )

        #expect(plan.predictedAfter[1] == note(
            pitch: 60,
            start: 0,
            duration: 60,
            channel: 2
        ))
    }

    @Test func overlapPolicyTreatsTouchingEndpointsAsNonoverlapping() throws {
        let notes = [
            note(pitch: 60, start: 0, duration: 120),
            note(pitch: 60, start: 150, duration: 60),
        ]
        let plan = try #require(
            planTransform(
                region: region(),
                selection: .occurrences([1]),
                transform: .quantize(grid: .sixteenth, strength: 1, swing: 0),
                beforeSnapshot: snapshot(notes: notes)
            )
        )

        #expect(plan.predictedAfter == [
            notes[0],
            note(pitch: 60, start: 120, duration: 60),
        ])
    }

    @Test func planBindsProjectEpochAndRejectsStaleApply() throws {
        let target = region()
        let plan = try #require(
            planTransform(
                region: target,
                transform: .transpose(semitones: 2),
                beforeSnapshot: snapshot(region: target, generation: 7, notes: [note(pitch: 60)])
            )
        )

        #expect(plan.boundProjectEpoch == 7)
        #expect(plan.predictedAfter == [note(pitch: 62)])
        #expect(
            validateApply(plan: plan, currentSnapshot: snapshot(region: target, generation: 8)) == [
                .staleProjectEpoch(bound: 7, current: 8),
            ]
        )
        #expect(validateApply(plan: plan, currentSnapshot: plan.beforeSnapshot).isEmpty)
    }

    @Test func applyValidationRejectsRegionMismatch() throws {
        let target = region(index: 0)
        let plan = try #require(
            planTransform(
                region: target,
                transform: .setVelocity(90),
                beforeSnapshot: snapshot(region: target)
            )
        )

        #expect(
            validateApply(
                plan: plan,
                currentSnapshot: snapshot(region: region(index: 1), generation: plan.boundProjectEpoch)
            ) == [.regionMismatch]
        )
    }

    @Test func velocityPlanRejectsSameEpochDriftBeforeUsingAnOccurrence() throws {
        let first = note(pitch: 60)
        let second = note(pitch: 61)
        let notes = [first, first, second]
        let plan = try #require(planTransform(
            region: region(), selection: .occurrences([1]), transform: .setVelocity(80),
            beforeSnapshot: snapshot(notes: notes)
        ))
        #expect(validateApply(plan: plan, currentSnapshot: snapshot(notes: notes)).isEmpty)
        #expect(validateApply(plan: plan, currentSnapshot: snapshot(complete: false)) == [.snapshotIncomplete])
        for changed in [
            snapshot(notes: [first, second, first]),
            snapshot(notes: [first, second]),
            snapshot(notes: notes + [first]),
            snapshot(notes: [first, note(pitch: 60, velocity: 99), second]),
            snapshot(notes: [first, first, note(pitch: 61, duration: 121)]),
            snapshot(notes: notes, ppq: 960),
            .makeCompleteForTesting(regionReference: region(), projectEpoch: 1, ppq: 480,
                                    notes: notes, provenance: .controlledSMFExport),
        ] {
            #expect(validateApply(plan: plan, currentSnapshot: changed) == [.snapshotChanged])
        }
    }

    @Test func exactCompleteNextGenerationMultisetIsR1Unverified() throws {
        let target = region()
        let duplicate = note(pitch: 60, start: 120)
        let other = note(pitch: 64, start: 0)
        let plan = try #require(
            planTransform(
                region: target,
                transform: .transpose(semitones: 0),
                beforeSnapshot: snapshot(
                    region: target,
                    generation: 10,
                    notes: [duplicate, duplicate, other]
                )
            )
        )
        let observed = snapshot(
            region: target,
            generation: 11,
            notes: [other, duplicate, duplicate]
        )

        guard case .stateBUnverified(let reason) = verifyTransform(
            plan: plan,
            observedAfter: observed,
            expected: independentExpected(region: target, notes: [other, duplicate, duplicate])
        ) else {
            Issue.record("An R1 exact match must not be granted State A")
            return
        }
        #expect(reason == "R1 grants no positive match; independent positive verification is R2 live-ingestion")
    }

    @Test func incompleteObservedSnapshotIsNeverStateA() throws {
        let plan = try #require(makePlan())
        let observed = snapshot(
            region: plan.regionRef,
            generation: plan.boundProjectEpoch + 1,
            complete: false,
            notes: plan.predictedAfter
        )

        let verdict = verifyTransform(
            plan: plan,
            observedAfter: observed,
            expected: independentExpected(region: observed.regionReference, notes: [note(pitch: 67)])
        )
        #expect(verdict == .stateBUnverified(reason: "timingUnproven"))
    }

    @Test func unexpectedGenerationIsNeverStateA() throws {
        let plan = try #require(makePlan())
        let observed = snapshot(
            region: plan.regionRef,
            generation: plan.boundProjectEpoch,
            notes: plan.predictedAfter
        )

        let verdict = verifyTransform(
            plan: plan,
            observedAfter: observed,
            expected: independentExpected(region: observed.regionReference, notes: [note(pitch: 67)])
        )
        #expect(verdict == .stateBUnverified(reason: "Post-write project epoch transition is not verified"))
    }

    @Test func observedRegionMismatchIsNeverStateA() throws {
        let plan = try #require(makePlan())
        let observed = snapshot(
            region: region(index: 1),
            generation: plan.boundProjectEpoch + 1,
            notes: plan.predictedAfter
        )

        let verdict = verifyTransform(
            plan: plan,
            observedAfter: observed,
            expected: independentExpected(region: observed.regionReference, notes: [note(pitch: 67)])
        )
        #expect(verdict == .stateBUnverified(reason: "Post-write region does not match the transform plan"))
    }

    @Test func multisetMismatchReportsUnexpectedEvents() throws {
        let expected = note(pitch: 60)
        let unexpected = note(pitch: 67)
        let plan = try #require(
            planTransform(
                region: region(),
                transform: .transpose(semitones: 0),
                beforeSnapshot: snapshot(notes: [expected, expected])
            )
        )
        let observed = snapshot(
            generation: plan.boundProjectEpoch + 1,
            notes: [expected, unexpected]
        )

        #expect(
            verifyTransform(
                plan: plan,
                observedAfter: observed,
                expected: independentExpected(region: plan.regionRef, notes: [expected, expected])
            ) == .mismatch(
                unexpected: [unexpected], missing: [expected]
            )
        )
    }

    @Test func samePathRederivationIsRejected() throws {
        let plan = try #require(makePlan())
        let observed = snapshot(
            region: plan.regionRef,
            generation: plan.boundProjectEpoch + 1,
            notes: plan.predictedAfter
        )

        guard case .stateBUnverified(let reason) = verifyTransform(
            plan: plan,
            observedAfter: observed,
            expected: independentExpected(
                rootID: observed.conversionPipelineID,
                region: plan.regionRef,
                notes: plan.predictedAfter
            )
        ) else {
            Issue.record("An expected derived from the observed conversion pipeline must be rejected")
            return
        }
        #expect(reason.contains("expected root shares the observed conversion pipeline"))
    }

    @Test func invalidSourcesCannotJustifyTransformDifferences() throws {
        let plan = try #require(makePlan())
        let observed = snapshot(region: plan.regionRef, generation: plan.boundProjectEpoch + 1, notes: [])
        for id in ["", observed.conversionPipelineID + " "] {
            let expected = independentExpected(rootID: id, region: plan.regionRef, notes: plan.predictedAfter)
            guard case .stateBUnverified(let reason) = verifyTransform(
                plan: plan, observedAfter: observed, expected: expected
            ) else { Issue.record("Invalid source identifier produced a transform mismatch"); continue }
            #expect(reason.contains("expected root identifier"))
        }
        let unknown = MIDIRegionNoteSnapshot.makeCompleteForTesting(
            regionReference: plan.regionRef, projectEpoch: plan.boundProjectEpoch + 1,
            ppq: 480, notes: [], provenance: .none
        )
        guard case .stateBUnverified(let reason) = verifyTransform(
            plan: plan, observedAfter: unknown,
            expected: independentExpected(region: plan.regionRef, notes: plan.predictedAfter)
        ) else { Issue.record("Missing observation provenance produced a transform mismatch"); return }
        #expect(reason.contains("Event List"))
    }

    @Test func invalidChannelCannotJustifyATransformMismatch() throws {
        let plan = try #require(makePlan())
        let bad = note(pitch: 60, channel: 17)
        for invalidObserved in [true, false] {
            let observed = snapshot(
                region: plan.regionRef, generation: plan.boundProjectEpoch + 1,
                notes: invalidObserved ? [bad] : []
            )
            let expected = independentExpected(region: plan.regionRef, notes: invalidObserved ? [] : [bad])
            guard case .stateBUnverified(let reason) = verifyTransform(
                plan: plan, observedAfter: observed, expected: expected
            ) else { Issue.record("Invalid channel must refuse comparison"); continue }
            #expect(reason.contains("MIDI fields"))
        }
    }

    @Test func invalidTimingOnEitherSideCannotJustifyATransformMismatch() throws {
        let plan = try #require(makePlan())
        let bad = note(pitch: 60, start: -1)
        for invalidObserved in [true, false] {
            let observed = snapshot(
                region: plan.regionRef, generation: plan.boundProjectEpoch + 1,
                notes: invalidObserved ? [bad] : []
            )
            let expected = independentExpected(region: plan.regionRef, notes: invalidObserved ? [] : [bad])
            guard case .stateBUnverified(let reason) = verifyTransform(
                plan: plan, observedAfter: observed, expected: expected
            ) else { Issue.record("Invalid timing must refuse comparison"); continue }
            #expect(reason.contains("invalid note timing"))
        }
    }

    @Test func fractionalExpectedPositionCannotRoundIntoAnObservedMatch() throws {
        let plan = try #require(makePlan())
        let observed = snapshot(
            region: plan.regionRef, generation: plan.boundProjectEpoch + 1,
            notes: [note(pitch: 60, start: 1, duration: 120)]
        )
        let expected = independentExpected(
            region: plan.regionRef, notes: [note(pitch: 60, start: 1, duration: 240)], ppq: 960
        )
        guard case .stateBUnverified(let reason) = verifyTransform(
            plan: plan, observedAfter: observed, expected: expected
        ) else { Issue.record("A half-tick offset must refuse comparison"); return }
        #expect(reason.contains("fractional tick"))
    }

    @Test func ppqSkewedBareSortedMatchIsRejected() throws {
        let plan = try #require(makePlan())
        let unscaled = note(pitch: 60, start: 120, duration: 120)
        let observed = snapshot(
            region: plan.regionRef,
            generation: plan.boundProjectEpoch + 1,
            notes: [unscaled]
        )

        // The two raw events are equal, so the former bare sorted comparison would
        // match. Their tick values differ after a 960→480 PPQ normalization.
        guard case .mismatch(let unexpected, let missing) = verifyTransform(
            plan: plan,
            observedAfter: observed,
            expected: independentExpected(region: plan.regionRef, notes: [unscaled], ppq: 960)
        ) else {
            Issue.record("A PPQ-skewed raw match must be a mismatch, never State A or the R1 refusal")
            return
        }
        #expect(unexpected == [unscaled])
        #expect(missing == [note(pitch: 60, start: 60, duration: 60)])
    }

    @Test func unprovenExpectedIsRejected() throws {
        let plan = try #require(makePlan())
        let observed = snapshot(
            region: plan.regionRef,
            generation: plan.boundProjectEpoch + 1,
            notes: plan.predictedAfter
        )

        guard case .stateBUnverified(let reason) = verifyTransform(
            plan: plan,
            observedAfter: observed,
            expected: .unproven
        ) else {
            Issue.record("An unproven expected sequence must be rejected")
            return
        }
        #expect(reason.contains("expected must carry a sealed independent provenance proof"))
    }

    @Test func corruptedExpectedContentBindingIsRejected() throws {
        let plan = try #require(makePlan())
        let observed = snapshot(
            region: plan.regionRef,
            generation: plan.boundProjectEpoch + 1,
            notes: plan.predictedAfter
        )
        let corrupted = IndependentExpectedSeam.makeCorruptedTestFixture(
            root: .authoredIntent,
            rootID: "authored.intent.v1",
            region: plan.regionRef,
            notes: plan.predictedAfter,
            ppq: 480,
            digest: "forged-binding"
        )

        guard case .stateBUnverified(let reason) = verifyTransform(
            plan: plan,
            observedAfter: observed,
            expected: corrupted
        ) else {
            Issue.record("A corrupted expected content binding must be rejected")
            return
        }
        #expect(reason.contains("expected proof content binding is invalid"))
    }

    @Test func transformMismatchDistinguishesMissingNotesAndMultiplicity() throws {
        let plan = try #require(makePlan())
        let observed = snapshot(region: plan.regionRef, generation: plan.boundProjectEpoch + 1, notes: [])
        let first = note(pitch: 60)
        let second = note(pitch: 62)
        func compare(_ notes: [MIDINoteEvent]) -> TransformVerdict {
            verifyTransform(
                plan: plan, observedAfter: observed,
                expected: independentExpected(region: plan.regionRef, notes: notes)
            )
        }
        #expect(compare([first]) != compare([second]))
        #expect(compare([first]) != compare([first, first]))
        #expect(compare([first, first]) == .mismatch(unexpected: [], missing: [first, first]))
    }

    @Test func extraSimultaneousOccurrenceIsAnUnexpectedTransformNote() throws {
        let plan = try #require(makePlan())
        let event = note(pitch: 60, start: 120)
        let observed = snapshot(
            region: plan.regionRef, generation: plan.boundProjectEpoch + 1, notes: [event, event]
        )
        let verdict = verifyTransform(
            plan: plan, observedAfter: observed,
            expected: independentExpected(region: plan.regionRef, notes: [event])
        )
        #expect(verdict == .mismatch(unexpected: [event], missing: []))
    }

    @Test func overlappingTailEditIsUnexpectedAfterTransform() throws {
        let plan = try #require(makePlan())
        let original = note(pitch: 60, start: 0, duration: 240)
        let edited = note(pitch: 60, start: 0, duration: 180)
        let later = note(pitch: 60, start: 120, duration: 120)
        let observed = snapshot(
            region: plan.regionRef, generation: plan.boundProjectEpoch + 1, notes: [edited, later]
        )
        let verdict = verifyTransform(
            plan: plan, observedAfter: observed,
            expected: independentExpected(region: plan.regionRef, notes: [original, later])
        )
        #expect(verdict == .mismatch(unexpected: [edited], missing: [original]))
    }

    @Test func independentlySourcedCanonicalizedMatchReachesR1Refusal() throws {
        let plan = try #require(makePlan())
        let observedNotes = [
            note(pitch: 60, start: 0, duration: 240),
            note(pitch: 60, start: 120, duration: 120),
        ]
        let observed = snapshot(
            region: plan.regionRef,
            generation: plan.boundProjectEpoch + 1,
            notes: observedNotes
        )

        guard case .stateBUnverified(let reason) = verifyTransform(
            plan: plan,
            observedAfter: observed,
            expected: independentExpected(region: plan.regionRef, notes: observedNotes.reversed())
        ) else {
            Issue.record("A valid independent canonicalized match must reach the R1 refusal")
            return
        }
        #expect(reason == "R1 grants no positive match; independent positive verification is R2 live-ingestion")
    }

    @Test func stateAIsUnreachableForFullyValidIndependentExpected() throws {
        let plan = try #require(makePlan())
        let notes = [note(pitch: 60), note(pitch: 64, start: 120)]
        let observed = snapshot(
            region: plan.regionRef,
            generation: plan.boundProjectEpoch + 1,
            notes: notes
        )
        let verdict = verifyTransform(
            plan: plan,
            observedAfter: observed,
            expected: independentExpected(region: plan.regionRef, notes: notes.reversed())
        )

        #expect(verdict != .stateA)
    }

    @Test func compensationRestoresExactBeforeSnapshot() throws {
        let before = [note(pitch: 60, start: 20), note(pitch: 60, start: 20)]
        let plan = try #require(
            planTransform(
                region: region(),
                transform: .humanize(timingTicks: 10, velocity: 4, seed: 9),
                beforeSnapshot: snapshot(notes: before)
            )
        )

        #expect(compensationNotes(plan: plan) == before)
    }
    #endif

    @Test func adr015FeatureFlagDefaultsToFalse() {
        let key = "LOGIC_MCP_ADR015_PIANO_ROLL"
        let previous = ProcessInfo.processInfo.environment[key]
        unsetenv(key)
        defer {
            if let previous {
                setenv(key, previous, 1)
            } else {
                unsetenv(key)
            }
        }

        #expect(!FeatureFlags.adr015PianoRoll)
    }

    #if FAULT_TEST_SEAM
    private func makePlan() -> RegionTransformPlan? {
        planTransform(
            region: region(),
            transform: .transpose(semitones: 2),
            beforeSnapshot: snapshot(notes: [note(pitch: 60)])
        )
    }

    private func region(index: Int = 0) -> MIDIRegionReference {
        MIDIRegionReference(
            targetRef: TargetReference(rawValue: "trk_test"),
            regionIndex: index
        )
    }

    private func snapshot(
        region: MIDIRegionReference? = nil,
        generation: UInt64 = 1,
        complete: Bool = true,
        notes: [MIDINoteEvent] = [],
        ppq: Int = 480
    ) -> MIDIRegionNoteSnapshot {
        let ref = region ?? self.region()
        return complete
            ? .makeCompleteForTesting(regionReference: ref, projectEpoch: generation, ppq: ppq, notes: notes)
            : .makeIncompleteForTesting(regionReference: ref, projectEpoch: generation, ppq: ppq)
    }

    private func independentExpected(
        root: IndependentExpectedRoot = .authoredIntent,
        rootID: String = "authored.intent.v1",
        region: MIDIRegionReference,
        notes: [MIDINoteEvent],
        ppq: Int = 480
    ) -> IndependentExpectedProof {
        IndependentExpectedSeam.makeTestFixture(
            root: root,
            rootID: rootID,
            region: region,
            notes: notes,
            ppq: ppq
        )
    }
    #endif

    private func note(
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

#if FAULT_TEST_SEAM
extension PianoRollTransformTests {
    @Test func committedEditChecksEntirePopulationAndExactOperation() throws {
        let a = note(pitch: 60, velocity: 80)
        let b = note(pitch: 60, velocity: 91)
        let c = note(pitch: 62, velocity: 70)
        let before = snapshot(notes: [a, a, c])
        let edit = try #require(NoteEdit(snapshot: before, index: 1, request: .velocity(91)))
        let other = try #require(NoteEdit(snapshot: before, index: 0, request: .velocity(91)))
        let proof = CommittedNoteEdit.testing(edit)
        let after = snapshot(notes: [c, b, a])
        #expect(verifyTransform(plan: edit.plan, observedAfter: after, expected: proof) == .stateA)
        #expect(verifyTransform(plan: other.plan, observedAfter: after, expected: proof) != .stateA)
        for wrong in [snapshot(notes: [a, b]), snapshot(notes: [b, b, c]),
                      snapshot(notes: [a, b, note(pitch: 62, velocity: 71)]),
                      snapshot(region: region(index: 1), notes: after.notes),
                      snapshot(generation: 2, notes: after.notes), snapshot(complete: false)] {
            #expect(verifyTransform(plan: edit.plan, observedAfter: wrong, expected: proof) != .stateA)
        }
    }

    @Test func selectiveVelocityInversePreservesOtherEditsAndRefusesCollisions() throws {
        let a = note(pitch: 60, velocity: 80)
        let b = note(pitch: 60, velocity: 91)
        let c = note(pitch: 62, velocity: 70)
        let user = note(pitch: 62, velocity: 71)
        let before = snapshot(notes: [a,a,c])
        let edit = try #require(NoteEdit(snapshot: before, index: 1, request: .velocity(91)))
        #expect(edit.occurrence == 2)
        #expect(edit.expected == [a,b,c])
        let inverse = try #require(edit.inverse(on: snapshot(notes: [b,user,a])))
        #expect(inverse.expected == [a,user,a])
        #expect(edit.inverse(on: snapshot(notes: [b,b,a])) == nil)
        #expect(edit.inverse(on: snapshot(generation: 2, notes: [b,user,a])) == nil)
        #expect(edit.inverse(on: before) == nil)
        #expect(NoteEdit(snapshot: snapshot(notes: [a,b]), index: 0, request: .velocity(91)) == nil)
        #expect(NoteEdit(snapshot: before, index: 1, request: .velocity(0)) == nil)
        #expect(NoteEdit(snapshot: before, index: 1, request: .velocity(80)) == nil)
        #expect(NoteEdit(snapshot: before, index: 1, request: .velocity(128)) == nil)
        #expect(NoteEdit(snapshot: before, index: 3, request: .velocity(91)) == nil)
    }

    @Test func scalarEditsHaveIndependentRangeAndRoundingChecks() throws {
        let before = snapshot(notes: [note(pitch: 60, velocity: 81)])
        #expect(NoteEdit(snapshot: before, index: 0, request: .scale(percent: 150, pivot: 64))?.expected
                == [note(pitch: 60, velocity: 90)])
        #expect(NoteEdit(snapshot: before, index: 0, request: .transpose(12))?.expected
                == [note(pitch: 72, velocity: 81)])
        #expect(NoteEdit(snapshot: before, index: 0, request: .transpose(70)) == nil)
        #expect(NoteEdit(snapshot: before, index: 0, request: .scale(percent: 300, pivot: 0)) == nil)
    }
}
#endif

extension PianoRollTransformTests {
    @Test func unissuedEditReferencesCannotTouchLogic() async throws {
        let cache = StateCache()
        await cache.updateProject(ProjectInfo(name: "Song", filePath: "/Users/x/Song.logicx"))
        let preview = await MIDIDispatcher.handle(command: "transform_region",
            params: ["action": .string("preview"), "region_ref": .string("unknown"), "velocity": .int(91)],
            router: ChannelRouter(), cache: cache)
        let body = try #require(sharedJSONObject(sharedToolText(preview)))
        #expect(body["phase"] as? String == "stale_region_ref")
        let previewAttempted = try #require(body["write_attempted"] as? Bool)
        #expect(!previewAttempted)
        for action in ["apply", "compensate"] {
            let result = await MIDIDispatcher.handle(command: "transform_region",
                params: ["action": .string(action), "plan_ref": .string("unknown"), "save_project": .bool(true)],
                router: ChannelRouter(), cache: cache)
            let rejected = try #require(sharedJSONObject(sharedToolText(result)))
            #expect(rejected["phase"] as? String == "stale_plan")
            let attempted = try #require(rejected["write_attempted"] as? Bool)
            #expect(!attempted)
        }
    }
}

#if FAULT_TEST_SEAM
extension PianoRollTransformTests {
    @Test func movedVelocityIsNotAnOwnedInverse() throws {
        let source = note(pitch: 60, velocity: 80)
        let peer = note(pitch: 60, velocity: 70)
        let edit = try #require(NoteEdit(snapshot: snapshot(notes: [source, peer]), index: 0, request: .velocity(91)))
        let swapped = snapshot(notes: [note(pitch: 60, velocity: 75), note(pitch: 60, velocity: 91)])
        #expect(edit.inverse(on: swapped) == nil)
        #expect(!LiveNoteTransform.ownsChange(submitted: false, witnessed: true, sameRow: true))
        #expect(!LiveNoteTransform.ownsChange(submitted: true, witnessed: false, sameRow: true))
        #expect(!LiveNoteTransform.ownsChange(submitted: true, witnessed: true, sameRow: false))
    }

    @Test func exactPercentageRoundsHalfUp() throws {
        let edit = try #require(NoteEdit(snapshot: snapshot(notes: [note(pitch: 60, velocity: 50)]),
                                        index: 0, request: .scale(percent: 57, pivot: 0)))
        #expect(edit.change.after.velocity == 29)
    }
}
#endif

/// Logic moves a number of the Event List by one step per write (13.0.1): 100 stood at 99 after a write of 91.
@Suite("#303: a note edit reaches its value step by step")
struct EventListStepwiseWriteTests {
    @Test(arguments: [(100, 91, 91, 9), (91, 100, 100, 9), (100, 99, 99, 1), (127, 1, 1, 126)])
    func repeatedWritesArrive(from: Int, to wanted: Int, ends: Int, writes expected: Int) {
        var value = Int64(from), writes = 0
        let taken = EventListReadbackCollector.stepToward(Int64(wanted), read: { value }, write: {
            writes += 1
            value += (Int64(wanted) - value).signum()
            return true
        }, pause: {})
        #expect(taken && value == Int64(ends) && writes == expected)
    }

    @Test("a value that lands at once needs one write; one that stands still or goes away is not chased")
    func stopsWhenNothingComesNearer() {
        var value: Int64 = 100, writes = 0
        func run(_ step: @escaping () -> Void) -> Bool {
            (value, writes) = (100, 0)
            return EventListReadbackCollector.stepToward(91, read: { value }, write: { writes += 1; step(); return true }, pause: {})
        }
        #expect(run { value = 91 } && writes == 1)
        #expect(run {} && writes == 1 && value == 100)
        #expect(run { value += 1 } && writes == 1)
        #expect(!EventListReadbackCollector.stepToward(91, read: { 100 }, write: { false }, pause: {}))
    }

    @Test("a cancelled edit writes no further step")
    func cancelledEditStops() {
        var value: Int64 = 100, writes = 0
        _ = EventListReadbackCollector.stepToward(91, read: { value }, write: { writes += 1; value -= 1; return true },
                                                  pause: {}, stopped: { writes == 3 })
        #expect(writes == 3 && value == 97)
    }
}

@Suite("#303: which row an undo may take")
struct EventListRowIdentityTests {
    @Test("a list drawn anew is judged by its notes; a single replaced row is refused")
    func rebuiltListOrReplacedRow() {
        let ax = FakeAXRuntimeBuilder()
        let old = (1...3).map { ax.element($0) }, new = (11...13).map { ax.element($0) }
        typealias Cell = EventListReadbackCollector.EditCell
        #expect(Cell.sameRow(old[1], among: old, as: old[1], among: old))
        // Another note was put in before it: the same row, further down.
        #expect(Cell.sameRow(old[1], among: old, as: old[1], among: [old[0], new[0], old[1], old[2]]))
        #expect(Cell.sameRow(old[1], among: old, as: new[1], among: new))
        #expect(!Cell.sameRow(old[1], among: old, as: new[1], among: [old[0], new[1], old[2]]))
        #expect(!Cell.sameRow(old[1], among: old, as: old[0], among: old))
    }
}
