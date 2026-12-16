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

    @Test func scalingNearUnityPreservesSmallChangesAtLargePivots() {
        let notes = [note(pitch: 60, velocity: 73)]
        for pivot in [Int.min, Int.max] {
            #expect(checkedTransform(.scaleVelocity(factor: 1, pivot: pivot), to: notes, ppq: 480) == notes)
        }
        // The first representable step above one is 2^-52. With a pivot
        // of 2^56 the displacement rounds to -16, preserving the odd velocity.
        let scaled = checkedTransform(.scaleVelocity(factor: Double(1).nextUp, pivot: 1 << 56),
                                      to: notes, ppq: 480)
        #expect(scaled?.first?.velocity == 57)
    }

    @Test func scalingWithMidiPivotKeepsHalfStepRounding() {
        let notes = [note(pitch: 60, velocity: 1)]
        let scaled = checkedTransform(.scaleVelocity(factor: 0.54, pivot: 126), to: notes, ppq: 480)
        #expect(scaled?.first?.velocity == 59)
    }

    @Test func scaleVelocitySaturatesBeforeIntegerConversion() {
        let notes = [60, 64, 68].map { note(pitch: 60, velocity: UInt8($0)) }
        for factor in [1e20, Double.greatestFiniteMagnitude] {
            let scaled = applyTransform(.scaleVelocity(factor: factor, pivot: 64), to: notes, ppq: 480)
            #expect(scaled.map(\.velocity) == [1, 64, 127])
        }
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

    @Test func quantizePreservesLargeTickPositionsAndRoundsHalfTicksAwayFromZero() {
        // An odd grid multiple beyond the exact integer range of Double.
        let target = (Int64(1) << 56) - 1
        let notes = [target - 3, target, target + 3].map { note(pitch: 60, start: $0) }
        func starts(_ strength: Double) -> [Int64] {
            applyTransform(
                .quantize(grid: .quarter, strength: strength, swing: 0),
                to: notes, ppq: 15
            ).map(\.startTicks)
        }
        #expect(starts(0) == notes.map(\.startTicks))
        #expect(starts(0.5) == [target - 1, target, target + 2])
        #expect(starts(1) == [target, target, target])
    }

    @Test func quantizeKeepsHalfTicksOnLargeOddIntervals() {
        let interval = (Int64(1) << 54) + 1
        let half = interval / 2
        func start(_ tick: Int64, grid: Int64, strength: Double, swing: Double) -> Int64? {
            checkedTransform(
                .quantize(grid: .quarter, strength: strength, swing: swing),
                to: [note(pitch: 60, start: tick)], ppq: Int(grid)
            )?.first?.startTicks
        }
        #expect(start(interval, grid: interval, strength: 1, swing: 0) == interval)
        // Three eighths of the odd interval rounds down, three quarters up.
        let swingOffset = interval / 8 * 3
        let movement = interval / 4 * 3 + 1
        #expect(start(interval, grid: interval, strength: 1, swing: 0.75) == interval + swingOffset)
        #expect(start(interval, grid: interval, strength: 1, swing: -0.75) == interval - swingOffset)
        #expect(start(interval, grid: interval * 2, strength: 0.75, swing: 0) == interval + movement)
        #expect(start(interval, grid: interval * 2 + 1, strength: 0.75, swing: 0) == interval - movement)
        // Just above and below a half tick with a denominator wider than 64 bits.
        let tiny = 0x1p-55
        #expect(start(interval, grid: interval * 2, strength: tiny, swing: 0) == interval + 1)
        #expect(start(interval - 2, grid: interval * 2, strength: tiny, swing: 0) == interval - 2)
        #expect(start(interval, grid: interval * 2, strength: .leastNonzeroMagnitude, swing: 0) == interval)
        #expect(start(interval, grid: interval, strength: 1, swing: 1) == interval + half + 1)
        #expect(start(interval, grid: interval, strength: 1, swing: -1) == interval - half - 1)
        #expect(start(interval, grid: interval * 2, strength: 0.5, swing: 0) == interval + half + 1)
        #expect(start(interval, grid: interval * 2 + 1, strength: 0.5, swing: 0) == half + 1)
    }

    @Test func quantizeRoundsTheExactProductOnce() {
        func start(_ tick: Int64, grid: Int64, strength: Double = 1, swing: Double = 0) -> Int64? {
            checkedTransform(
                .quantize(grid: .quarter, strength: strength, swing: swing),
                to: [note(pitch: 60, start: tick)], ppq: Int(grid)
            )?.first?.startTicks
        }

        // At this magnitude a Double product rounds a half tick to an even integer
        // before the final position can decide which way the tie should go.
        let up = (Int64(1) << 53) - 2
        let down = up - 4
        #expect(start(up, grid: up * 2, strength: 0.75) == up + up * 3 / 4 + 1)
        #expect(start(down, grid: down * 2 + 1, strength: 0.75) == down - down * 3 / 4)
        #expect(start(up * 2, grid: up * 2, swing: 0.75) == up * 2 + up * 3 / 4 + 1)
        #expect(start(up * 2, grid: up * 2, swing: -0.75) == up * 2 - up * 3 / 4 - 1)

        // Even an integral offset can lose multiple ticks in the product.
        let wide = (Int64(1) << 59) + 128
        #expect(start(wide, grid: wide * 2, strength: 0.875) == wide + wide / 8 * 7)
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

    @Test func planRejectsNonfiniteParametersInsteadOfPredictingFallbacks() {
        let before = snapshot(notes: [note(pitch: 60, start: 350)])
        for value in [Double.nan, .infinity, -.infinity] {
            let requests: [MIDITransform] = [
                .scaleVelocity(factor: value, pivot: 64),
                .quantize(grid: .quarter, strength: value, swing: 0),
                .quantize(grid: .quarter, strength: 1, swing: value),
            ]
            for request in requests {
                let plan = planTransform(region: before.regionReference, transform: request, beforeSnapshot: before)
                #expect(plan == nil)
            }
        }
    }

    @Test func fractionalSubdivisionsCannotShiftAnExactQuarterBoundary() throws {
        for (grid, divisor) in [(QuantizeGrid.eighth, 2), (.sixteenth, 4), (.thirtySecond, 8)] {
            let request = MIDITransform.quantize(grid: grid, strength: 1, swing: 0)
            for ppq in [1, 480 + divisor / 2] {
                let notes = [note(pitch: 60, start: Int64(ppq))]
                let before = snapshot(notes: notes, ppq: ppq)
                let plan = planTransform(region: before.regionReference, transform: request, beforeSnapshot: before)
                #expect(plan == nil)
                #expect(applyTransform(request, to: notes, ppq: ppq) == notes)
            }
            let exact = snapshot(notes: [note(pitch: 60, start: 479)], ppq: 480)
            let plan = try #require(planTransform(
                region: exact.regionReference, transform: request, beforeSnapshot: exact
            ))
            #expect(plan.predictedAfter[0].startTicks == 480)
        }
    }

    @Test func quantizationCannotSilentlySkipAnOverflowingSelectedTarget() throws {
        let before = snapshot(notes: [
            note(pitch: 60, start: 350, duration: 1),
            note(pitch: 62, start: Int64.max - 1, duration: 1),
        ], ppq: 512)
        // Only the second occurrence rounds up past the largest signed tick.
        let request = MIDITransform.quantize(grid: .quarter, strength: 1, swing: 0)
        let all = planTransform(region: before.regionReference, transform: request, beforeSnapshot: before)
        #expect(all == nil)
        let first = try #require(planTransform(
            region: before.regionReference, selection: .occurrences([0]), transform: request, beforeSnapshot: before
        ))
        #expect(first.predictedAfter[0].startTicks == 512)
        #expect(first.predictedAfter[1] == before.notes[1])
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

    @Test func humanizePlanRequiresRepresentableSymmetricRanges() throws {
        let before = snapshot(notes: [note(pitch: 60, start: 100, velocity: 64)])
        func plan(_ timing: Int, _ velocity: Int) -> RegionTransformPlan? {
            planTransform(
                region: before.regionReference,
                transform: .humanize(timingTicks: timing, velocity: velocity, seed: 42),
                beforeSnapshot: before
            )
        }

        let limit = Int.max / 2
        for invalid in [Int.min, -1, limit + 1, Int.max] {
            #expect(plan(invalid, 0) == nil)
            #expect(plan(0, invalid) == nil)
        }
        let unchanged = try #require(plan(0, 0))
        #expect(unchanged.predictedAfter == before.notes)
        let boundary = try #require(plan(limit, limit))
        #expect(boundary.selectedCount == 1)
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

    @Test func scalingWarnsOnlyForClippedSelectedVelocities() throws {
        let notes = [1, 32, 33, 64, 96, 127].enumerated().map { index, velocity in
            note(pitch: UInt8(60 + index), velocity: UInt8(velocity))
        }
        let plan = try #require(planTransform(
            region: region(), selection: .occurrences([5, 4, 2, 1]),
            transform: .scaleVelocity(factor: 2, pivot: 65), beforeSnapshot: snapshot(notes: notes)
        ))
        #expect(plan.predictedAfter.map(\.velocity) == [1, 1, 1, 64, 127, 127])
        #expect(plan.warnings == [.velocityClamped(occurrenceIndices: [1, 5])])
    }

    @Test func humanizeWarnsBySourceOccurrenceForBothLimits() throws {
        let notes = [
            note(pitch: 60, velocity: 127), note(pitch: 61, velocity: 126),
            note(pitch: 62, velocity: 9), note(pitch: 63, velocity: 1)
        ]
        let plan = try #require(planTransform(
            region: region(), selection: .occurrences([3, 1, 2]),
            transform: .humanize(timingTicks: 10, velocity: 10, seed: 0), beforeSnapshot: snapshot(notes: notes)
        ))
        #expect(plan.predictedAfter.map(\.startTicks) == [0, 0, 6, 5])
        #expect(plan.predictedAfter.map(\.velocity) == [127, 127, 1, 1])
        #expect(plan.warnings == [
            .velocityClamped(occurrenceIndices: [1, 3]),
            .startClamped(occurrenceIndices: [1])
        ])
    }

    @Test func planWarningsIdentifyClampedTranspositions() throws {
        for (shift, edge, near, exact) in [(2, 127, 126, 125), (-2, 0, 1, 2)] {
            let notes = [edge, exact, near, edge].enumerated().map { index, pitch in
                note(pitch: UInt8(pitch), start: Int64(index * 240))
            }
            let plan = try #require(planTransform(
                region: region(), selection: .occurrences([2, 1, 0]),
                transform: .transpose(semitones: shift), beforeSnapshot: snapshot(notes: notes)
            ))
            #expect(plan.predictedChanges.map(\.occurrenceIndex) == [1, 2])
            #expect(plan.warnings == [.transposeClamped(occurrenceIndices: [0, 2])])
        }
    }

    @Test func planWarningsIdentifyClampedQuantization() throws {
        let before = snapshot(notes: [note(pitch: 60, start: 350)])
        func plan(_ strength: Double, _ swing: Double) throws -> RegionTransformPlan {
            try #require(planTransform(
                region: region(), transform: .quantize(grid: .eighth, strength: strength, swing: swing),
                beforeSnapshot: before
            ))
        }
        let upper = try plan(2, 3)
        let lower = try plan(-1, -2)
        let boundary = try plan(1, 1)
        #expect(upper.predictedAfter == boundary.predictedAfter)
        #expect(lower.predictedAfter == before.notes)
        #expect(boundary.warnings.isEmpty)
        #expect(upper.warnings == [.quantizeClamped(appliedStrength: 1, appliedSwing: 1)])
        #expect(lower.warnings == [.noChangesPredicted, .quantizeClamped(appliedStrength: 0, appliedSwing: -1)])
        #expect(try plan(1, -1).warnings.isEmpty)
        let strengthOnly = try plan(2, 0.25)
        let swingOnly = try plan(0.5, -2)
        #expect(strengthOnly.warnings == [.quantizeClamped(appliedStrength: 1, appliedSwing: 0.25)])
        #expect(swingOnly.warnings == [.quantizeClamped(appliedStrength: 0.5, appliedSwing: -1)])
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

    @Test func applyRequiresARepresentablePostWriteEpoch() throws {
        func velocityPlan(_ epoch: UInt64) throws -> RegionTransformPlan {
            try #require(planTransform(
                region: region(), transform: .setVelocity(90),
                beforeSnapshot: snapshot(generation: epoch, notes: [note(pitch: 60)])
            ))
        }

        let last = try velocityPlan(.max - 1)
        #expect(validateApply(plan: last, currentSnapshot: last.beforeSnapshot).isEmpty)
        let exhausted = try velocityPlan(.max)
        #expect(last.expectedPostWriteEpoch == UInt64.max)
        #expect(validateApply(plan: exhausted, currentSnapshot: exhausted.beforeSnapshot) == [.projectEpochExhausted])
        let wrapped = snapshot(generation: 0, notes: exhausted.predictedAfter)
        #expect(verifyTransform(plan: exhausted, observedAfter: wrapped, expected: .unproven)
            == .stateBUnverified(reason: "Post-write project epoch transition is not verified"))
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

    @Test func applyLimitCountsChangesInsteadOfSelectedNotes() throws {
        for count in [255, 256, 257] {
            let notes = (0..<257).map { index in
                note(pitch: 60, start: Int64(index * 240), velocity: index < count ? 48 : 80)
            }
            let current = snapshot(notes: notes)
            let plan = try #require(planTransform(
                region: region(), transform: .setVelocity(80), beforeSnapshot: current
            ))
            #expect(plan.predictedChanges.count == count)
            let rejections = validateApply(plan: plan, currentSnapshot: current)
            if count > 256 {
                #expect(rejections == [.tooManyChanges(count: 257, limit: 256)])
            } else {
                #expect(rejections.isEmpty)
            }
        }
    }

    @Test func matchingNonEventListSnapshotsCannotAuthorizeAnEdit() throws {
        for source: MIDIReadbackProvenance in [.controlledSMFExport, .projectPackageParser, .playbackCapture, .none] {
            let current = MIDIRegionNoteSnapshot.makeCompleteForTesting(
                regionReference: region(), projectEpoch: 1, ppq: 480,
                notes: [note(pitch: 60, velocity: 48)], provenance: source
            )
            let plan = try #require(planTransform(
                region: region(), transform: .setVelocity(80), beforeSnapshot: current
            ))
            #expect(plan.predictedChanges.count == 1)
            #expect(validateApply(plan: plan, currentSnapshot: current) == [.eventListReadbackRequired])
        }
    }

    @Test func eventListSourceWithDifferentConversionCannotDriveApply() throws {
        let notes = [note(pitch: 60, velocity: 48)]
        let pipeline = "alternate"
        let binding = midiSnapshotCompletenessBinding(
            regionReference: region(), projectEpoch: 1, provenance: .eventListAX,
            conversionPipelineID: pipeline, notes: notes, ppq: 480
        )
        let current = MIDIRegionNoteSnapshot(
            regionReference: region(), projectEpoch: 1,
            noteCompleteness: .complete(.makeForTesting(contentBinding: binding)),
            provenance: .eventListAX, ppq: 480, notes: notes,
            tempoMap: [], timeSignatures: [], conversionPipelineID: pipeline
        )
        let plan = try #require(planTransform(
            region: region(), transform: .setVelocity(80), beforeSnapshot: current
        ))
        #expect(validateApply(plan: plan, currentSnapshot: current) == [.eventListReadbackRequired])
    }

    @Test func emptyAndUnchangedVelocityPlansRemainDryRuns() throws {
        let current = snapshot(notes: [note(pitch: 60, velocity: 127)])
        for (selection, velocity): (MIDINoteSelection, Int) in [
            (.occurrences([]), 80), (.all, 127), (.all, 200)
        ] {
            let plan = try #require(planTransform(
                region: region(), selection: selection, transform: .setVelocity(velocity),
                beforeSnapshot: current
            ))
            #expect(plan.predictedChanges.isEmpty)
            #expect(validateApply(plan: plan, currentSnapshot: current) == [.noChanges])
        }
    }

    @Test func applyRequiresUniqueChangedNotesEvenWhenTheSnapshotIsUnchanged() throws {
        let repeated = note(pitch: 60)
        let distinct = note(pitch: 60, velocity: 99)
        let current = snapshot(notes: [repeated, distinct, repeated])
        func rejections(_ selection: [Int]) throws -> [PlanApplyRejection] {
            let plan = try #require(planTransform(
                region: region(), selection: .occurrences(selection), transform: .setVelocity(80),
                beforeSnapshot: current
            ))
            return validateApply(plan: plan, currentSnapshot: current)
        }

        #expect(try rejections([1]).isEmpty)
        #expect(try rejections([2]) == [.ambiguousNote(occurrenceIndex: 2)])
        #expect(try rejections([1, 2]) == [.ambiguousNote(occurrenceIndex: 2)])
    }

    @Test func applyRefusesVelocityEditsThatEraseOccurrenceIdentity() throws {
        let target = note(pitch: 60, velocity: 48)
        let destination = note(pitch: 60, velocity: 80)
        func plan(_ notes: [MIDINoteEvent], _ indices: [Int]) throws -> RegionTransformPlan {
            try #require(planTransform(
                region: region(), selection: .occurrences(indices), transform: .setVelocity(80),
                beforeSnapshot: snapshot(notes: notes)
            ))
        }

        // A dry run can describe two identical rows, but a fresh read after
        // applying the change could not identify which one to restore.
        for index in [0, 1] {
            let notes = index == 0 ? [target, destination] : [destination, target]
            let edit = try plan(notes, [index])
            #expect(edit.predictedAfter == [destination, destination])
            #expect(validateApply(plan: edit, currentSnapshot: edit.beforeSnapshot) == [
                .ambiguousNote(occurrenceIndex: index)
            ])
        }

        let both = try plan([target, note(pitch: 60, velocity: 64)], [0, 1])
        #expect(validateApply(plan: both, currentSnapshot: both.beforeSnapshot) == [
            .ambiguousNote(occurrenceIndex: 0)
        ])
        let distinct = try plan([
            target, note(pitch: 60, duration: 121, velocity: 80),
            note(pitch: 60, velocity: 80, channel: 2)
        ], [0])
        #expect(validateApply(plan: distinct, currentSnapshot: distinct.beforeSnapshot).isEmpty)
    }

    @Test func denseUnisonPlanCountsEveryExistingOverlap() throws {
        let notes = Array(repeating: note(pitch: 60), count: 1_000)
        let plan = try #require(planTransform(
            region: region(), transform: .setVelocity(80), beforeSnapshot: snapshot(notes: notes)
        ))
        #expect(plan.warnings == [.samePitchAndChannelOverlaps(count: 499_500)])
    }

    @Test func orderedEditsMustRespectOverlapPolicyBetweenSteps() throws {
        let transpose = MIDITransform.transpose(semitones: 1)
        let quantize = MIDITransform.quantize(grid: .eighth, strength: 1, swing: 0)
        let cases: [(MIDITransform, MIDINoteEvent, MIDINoteEvent)] = [
            (transpose, note(pitch: 60), note(pitch: 61, start: 1)),
            (quantize, note(pitch: 60, start: 230, duration: 130), note(pitch: 60, start: 365)),
        ]
        for (transform, first, second) in cases {
            func rejections(_ notes: [MIDINoteEvent], policy: MIDIOverlapPolicy) throws -> [PlanApplyRejection] {
                let plan = try #require(planTransform(
                    region: region(), overlapPolicy: policy, transform: transform,
                    beforeSnapshot: snapshot(notes: notes)
                ))
                #expect(plan.predictedChanges.count == 2)
                #expect(plan.warnings.isEmpty)
                return validateApply(plan: plan, currentSnapshot: plan.beforeSnapshot)
            }
            // Only the mixed state after the first edit overlaps.
            #expect(try rejections([first, second], policy: .rejectNewSamePitchAndChannel) == [
                .intermediateOverlap(occurrenceIndex: 0, pendingIndex: 1)
            ])
            #expect(try rejections([second, first], policy: .rejectNewSamePitchAndChannel).isEmpty)
            #expect(try rejections([first, second], policy: .allow).isEmpty)
        }
    }

    @Test func velocityScaleMustPreserveOccurrenceIdentityBetweenSteps() throws {
        let soft = note(pitch: 60, velocity: 30)
        let medium = note(pitch: 60, velocity: 60)
        let loud = note(pitch: 60, velocity: 120)
        func scale(_ notes: [MIDINoteEvent]) throws -> RegionTransformPlan {
            try #require(planTransform(
                region: region(), transform: .scaleVelocity(factor: 2, pivot: 0),
                beforeSnapshot: snapshot(notes: notes)
            ))
        }

        // The first step produces two indistinguishable medium notes.
        // A reread can no longer tell which occurrence still needs editing.
        let blocked = try scale([soft, medium])
        #expect(blocked.predictedAfter == [medium, loud])
        #expect(validateApply(plan: blocked, currentSnapshot: blocked.beforeSnapshot) == [
            .ambiguousNote(occurrenceIndex: 0)
        ])
        let clear = try scale([medium, soft])
        #expect(clear.predictedAfter == [loud, medium])
        #expect(validateApply(plan: clear, currentSnapshot: clear.beforeSnapshot).isEmpty)
    }

    @Test func velocityPlanRejectsSameEpochDriftBeforeUsingAnOccurrence() throws {
        let first = note(pitch: 60)
        let second = note(pitch: 61)
        let notes = [first, first, second]
        let plan = try #require(planTransform(
            region: region(), selection: .occurrences([2]), transform: .setVelocity(80),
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
                unexpected: [unexpected]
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
        guard case .mismatch(let unexpected) = verifyTransform(
            plan: plan,
            observedAfter: observed,
            expected: independentExpected(region: plan.regionRef, notes: [unscaled], ppq: 960)
        ) else {
            Issue.record("A PPQ-skewed raw match must be a mismatch, never State A or the R1 refusal")
            return
        }
        #expect(unexpected == [unscaled])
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

    @Test func velocityRecoveryTargetsOnlyOneNoteAndRequiresTheExactAfterImage() throws {
        let target = note(pitch: 60, velocity: 48)
        let other = note(pitch: 61)
        let plan = try #require(planTransform(
            region: region(), selection: .occurrences([1]), transform: .setVelocity(80),
            beforeSnapshot: snapshot(notes: [other, target])
        ))
        let edited = note(pitch: 60, velocity: 80)
        let after = [other, edited]
        let current = snapshot(generation: 2, notes: after)
        let inverse = try #require(planVelocityCompensation(plan: plan, observedAfter: current))
        #expect(inverse.boundProjectEpoch == 2)
        #expect(inverse.selectedOccurrenceIndices == [1])
        #expect(inverse.predictedChanges.map(\.after) == [target])
        #expect(inverse.predictedAfter == [other, target])
        #expect(validateApply(plan: inverse, currentSnapshot: current).isEmpty)

        for unsafe in [
            snapshot(generation: 1, notes: after),
            snapshot(generation: 3, notes: after),
            snapshot(generation: 2, complete: false),
            snapshot(region: region(index: 1), generation: 2, notes: after),
            snapshot(generation: 2, notes: after, ppq: 960),
            snapshot(generation: 2, notes: [other, target]),
            snapshot(generation: 2, notes: [edited, other]),
            snapshot(generation: 2, notes: [note(pitch: 62), edited]),
            snapshot(generation: 2, notes: after + [edited]),
            .makeCompleteForTesting(regionReference: region(), projectEpoch: 2, ppq: 480,
                                    notes: after, provenance: .controlledSMFExport),
        ] {
            #expect(planVelocityCompensation(plan: plan, observedAfter: unsafe) == nil)
        }
    }

    @Test func velocityRecoveryRefusesCollisionsNoOpsAndOtherTransforms() throws {
        let original = note(pitch: 60, velocity: 48)
        let collision = note(pitch: 60, velocity: 80)
        func refuses(_ notes: [MIDINoteEvent], _ transform: MIDITransform,
                     selection: MIDINoteSelection = .occurrences([0])) throws -> Bool {
            let plan = try #require(planTransform(
                region: region(), selection: selection, transform: transform,
                beforeSnapshot: snapshot(notes: notes)
            ))
            let current = snapshot(generation: 2, notes: plan.predictedAfter)
            return planVelocityCompensation(plan: plan, observedAfter: current) == nil
        }
        #expect(try refuses([original, collision], .setVelocity(80)))
        #expect(try refuses([original, original], .setVelocity(80)))
        #expect(try refuses([original], .setVelocity(48)))
        #expect(try refuses([original], .transpose(semitones: 1)))
        #expect(try refuses([original, note(pitch: 61)], .setVelocity(80), selection: .all))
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
