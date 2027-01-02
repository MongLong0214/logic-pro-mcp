@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

@Suite("#304 measured Tempo List AX surface")
struct TempoMapAXTests {
    @Test("three AXCells publish position, numeric tempo, and SMPTE from their AXGroups")
    func tableWithThreeCellsParsesWholeGroupDescriptions() throws {
        let fixture = TempoListFixture(tempo: 120)

        let snapshot = try TempoMapAX.read(
            in: fixture.window,
            localeIdentifier: "ko-KR",
            runtime: fixture.runtime()
        )
        let event = try #require(snapshot.events.first)

        #expect(snapshot.reportedEventCount == 1)
        #expect(event.position == "1 1 1 1 ")
        #expect(event.tempo == 120)
        #expect(event.smpte == "01:00:00:00.00")
    }

    @Test("a decimal comma reads as the same tempo", arguments: [("120,0000", 120.0), ("97,5000", 97.5), ("97.5000", 97.5)])
    func decimalCommaIsRead(shown: String, expected: Double) throws {
        let fixture = TempoListFixture(tempo: expected)
        fixture.showTempo(as: shown)

        let snapshot = try TempoMapAX.read(in: fixture.window, localeIdentifier: "ko-KR", runtime: fixture.runtime())

        #expect(snapshot.events.map(\.tempo) == [expected])
    }

    @Test("set_tempo finds the digits when the segment labels hold a nonbreaking space", arguments: [" ", "\u{00A0}"])
    func segmentLabelsMayHoldANonbreakingSpace(space: String) throws {
        let b = FakeAXRuntimeBuilder()
        let group = b.element(95_000)
        let digits = (0..<7).map { index in
            let digit = b.element(95_001 + index)
            b.setRole(digit, kAXSliderRole as String)
            b.setAttribute(digit, kAXDescriptionAttribute as String, "Segment\(space)\(index)")
            return digit
        }
        b.setChildren(group, digits)

        let found = try #require(TempoMapAX.tempoSegments(group, runtime: b.makeAXRuntime()))

        #expect(found.count == 7)
        b.setAttribute(digits[2], kAXDescriptionAttribute as String, "Segment\(space)9")
        #expect(TempoMapAX.tempoSegments(group, runtime: b.makeAXRuntime()) == nil)
    }

    @Test("a tempo with two separators is still refused", arguments: ["1.120,0000", "1,120.0000", "120,,0", "120,0,0"])
    func groupedTempoIsRefused(shown: String) {
        let fixture = TempoListFixture(tempo: 120)
        fixture.showTempo(as: shown)

        #expect(throws: TempoMapAX.ReadRefusal.invalidTempo(row: 0, description: shown)) {
            _ = try TempoMapAX.read(in: fixture.window, localeIdentifier: "ko-KR", runtime: fixture.runtime())
        }
    }

    @Test("the item-count witness rejects a shorter Tempo List row collection")
    func eventCountDisagreementRefusesIncompleteRead() {
        let fixture = TempoListFixture(tempo: 120, reportedCountText: "2개의 이벤트")

        #expect(throws: TempoMapAX.ReadRefusal.incompleteRead(
            reportedEventCount: 2,
            observedRowCount: 1
        )) {
            _ = try TempoMapAX.read(
                in: fixture.window,
                localeIdentifier: "ko-KR",
                runtime: fixture.runtime()
            )
        }
    }

    @Test("a segmented tempo uses a freshly resolved units slider for each direction")
    func segmentedTempoRoundTrip() {
        let fixture = TempoListFixture(tempo: 120, reportedCountText: "2개의 이벤트", peerTempo: 115)
        for (start, target) in [(120.0, 119.0), (119.0, 120.0)] {
            let outcome = TempoMapAX.setExistingTempo(
                at: 0, to: target, in: fixture.window, localeIdentifier: "ko-KR", clock: fixture.clock(), runtime: fixture.runtime()
            )
            #expect(outcome == .converged(initial: start, observed: target, writes: 1))
        }
        #expect(Set(fixture.writeElementIDs).count == 2)
        #expect(fixture.groupWrites == 0)
        #expect(fixture.unitActions == [kAXDecrementAction as String, kAXIncrementAction as String])
        #expect(fixture.currentTempo == 120)
    }

    @Test("missing, duplicated and reordered slider descriptions refuse before any control action")
    func malformedSegmentsDoNotFallBackToGroupWrites() throws {
        for segments in [[], Array(0...5), [0, 1, 2, 2, 4, 5, 6], [0, 1, 3, 2, 4, 5, 6]] {
            let fixture = TempoListFixture(tempo: 120, segments: segments)
            let outcome = TempoMapAX.setExistingTempo(
                at: 0, to: 119, in: fixture.window, localeIdentifier: "ko-KR", clock: fixture.clock(), runtime: fixture.runtime()
            )
            let refused = try #require(refusal(from: outcome))
            #expect(refused.failure == .tempoControlUnavailable)
            #expect(refused.forward.attempts == 0)
            #expect(fixture.writeElementIDs.isEmpty)
            #expect(fixture.unitActions.isEmpty)
            #expect(fixture.groupWrites == 0)
            #expect(fixture.currentTempo == 120)
        }
    }

    @Test("a fractional starting tempo refuses before any action in either direction")
    func fractionalStartRefuses() throws {
        for start in [119.125, 127.99, 128.01] {
            for target in [start.rounded(.up), start.rounded(.down)] {
                let fixture = TempoListFixture(tempo: start)
                let result = try #require(refusal(from: TempoMapAX.setExistingTempo(
                    at: 0, to: target, in: fixture.window, localeIdentifier: "ko-KR", clock: fixture.clock(), runtime: fixture.runtime()
                )))
                #expect(result.failure == .unsupportedStartingTempo(start))
                #expect(result.forward == .none)
                #expect(fixture.currentTempo == start)
                #expect(fixture.groupWrites == 0)
                #expect(fixture.unitActions.isEmpty)
            }
        }
    }

    @Test("a disappearing slider group cannot authorize a second step or an inverse")
    func controlsLostAfterFirstAction() throws {
        let fixture = TempoListFixture(tempo: 118)
        fixture.dropControlsAfterStep = true
        let result = try #require(refusal(from: TempoMapAX.setExistingTempo(
            at: 0, to: 120, in: fixture.window, localeIdentifier: "ko-KR", clock: fixture.clock(), runtime: fixture.runtime()
        )))
        #expect(result.failure == .tempoControlUnavailable)
        #expect(result.forward == .init(attempts: 1, acceptedWrites: 1, finalObserved: 119))
        #expect(result.rollback == .failed(failure: .tempoControlUnavailable, writes: 0, finalObserved: 119))
        #expect(fixture.groupWrites == 0)
        #expect(fixture.unitActions.count == 1)
    }

    @Test("a landed action with a missing reply has an observed effect but no authority to retry")
    func lostActionAcknowledgement() throws {
        let fixture = TempoListFixture(tempo: 120)
        fixture.loseAcknowledgement = true
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 119, in: fixture.window, localeIdentifier: "ko-KR", clock: fixture.clock(), runtime: fixture.runtime()
        )
        let status = AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
        #expect(outcome == .unresolved(
            failure: .actionUnconfirmed(.status(status)),
            forward: .init(attempts: 1, acceptedWrites: 0, finalObserved: 119)
        ))
        #expect(fixture.unitActions == [kAXDecrementAction as String])
        #expect(fixture.currentTempo == 119)
    }

    @Test("a timeout after an unmeasured jump cannot authorize undoing a different edit")
    func unstablePeerAfterJumpDoesNotAuthorizeRollback() throws {
        let fixture = TempoListFixture(
            tempo: 118, reportedCountText: "2개의 이벤트", peerTempo: 115,
            targetDriftPhase: .firstSettleAfterFirstAcceptedWrite
        )
        fixture.peerTimecodeDrift = true
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 120, in: fixture.window, localeIdentifier: "ko-KR",
            convergenceDeadlineOverride: 0.18, clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(outcome == .unresolved(
            failure: .unmeasuredStep(previous: 118, observed: 120, target: 120),
            forward: .init(attempts: 1, acceptedWrites: 1, finalObserved: 120)
        ))
        #expect(fixture.currentTempo == 120)
        #expect(fixture.unitActions == [kAXIncrementAction as String])
    }

    @Test("an unconfirmed one-BPM external change never authorizes an inverse")
    func unstablePeerAfterStuckStepDoesNotAuthorizeRollback() throws {
        let fixture = TempoListFixture(
            tempo: 118, reportedCountText: "2개의 이벤트", steps: [.stuck], peerTempo: 115,
            targetDriftPhase: .firstSettleAfterFirstAcceptedWrite
        )
        fixture.peerTimecodeDrift = true
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 120, in: fixture.window, localeIdentifier: "ko-KR",
            convergenceDeadlineOverride: 0.18, clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(outcome == .unresolved(
            failure: .deadlineExceeded(observed: 119, target: 120),
            forward: .init(attempts: 1, acceptedWrites: 1, finalObserved: 119)
        ))
        #expect(fixture.currentTempo == 119)
        #expect(fixture.unitActions == [kAXIncrementAction as String])
    }

    @Test("a rejected second slider action permits restoring just the confirmed first step")
    func invalidSecondSliderRestoresOnlyTheFirstStep() throws {
        let fixture = TempoListFixture(tempo: 118, steps: [.toward, .invalidSlider, .toward])
        let result = try #require(refusal(from: TempoMapAX.setExistingTempo(
            at: 0, to: 120, in: fixture.window, localeIdentifier: "ko-KR", clock: fixture.clock(), runtime: fixture.runtime()
        )))
        #expect(result.failure == .axWriteFailed)
        #expect(result.forward == .init(attempts: 2, acceptedWrites: 1, finalObserved: 119))
        #expect(result.rollback == .restored(writes: 1, finalObserved: 118))
        #expect(Set(fixture.writeElementIDs).count == 3)
        #expect(fixture.unitActions == [kAXIncrementAction as String, kAXIncrementAction as String,
                                        kAXDecrementAction as String])
        #expect(fixture.currentTempo == 118)
    }

    @Test("an ambiguous second action does not authorize another write")
    func lostSecondReplyCannotAuthorizeAnInverse() throws {
        let fixture = TempoListFixture(tempo: 118, steps: [.toward, .lostReply])
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 120, in: fixture.window, localeIdentifier: "ko-KR", clock: fixture.clock(), runtime: fixture.runtime()
        )
        let status = AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
        #expect(outcome == .unresolved(
            failure: .actionUnconfirmed(.status(status)),
            forward: .init(attempts: 2, acceptedWrites: 1, finalObserved: 120)
        ))
        #expect(fixture.unitActions == [kAXIncrementAction as String, kAXIncrementAction as String])
        #expect(fixture.currentTempo == 120)
    }

    @Test("six stale row reads do not prove the accepted action had no effect")
    func sixStaleReadsBeforeTheNewTempo() {
        let fixture = TempoListFixture(tempo: 118, postWriteRenderDelayAXRowsReads: 6, segments: Array(0...6))
        let result = TempoMapAX.setExistingTempo(
            at: 0, to: 119, in: fixture.window, localeIdentifier: "ko-KR", clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(result == .converged(initial: 118, observed: 119, writes: 1))
        #expect(fixture.currentTempo == 119)
        #expect(fixture.unitActions == [kAXIncrementAction as String])
    }

    @Test("an action whose effect stays outside the settle bound is unresolved")
    func staleUntilDeadlineDoesNotCertifyNoEffect() throws {
        let fixture = TempoListFixture(tempo: 118, postWriteRenderDelayAXRowsReads: 1000)
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 119, in: fixture.window, localeIdentifier: "ko-KR",
            convergenceDeadlineOverride: 0.18, clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(outcome == .unresolved(
            failure: .deadlineExceeded(observed: 118, target: 119),
            forward: .init(attempts: 1, acceptedWrites: 1, finalObserved: 118)
        ))
        #expect(fixture.currentTempo == 119)
        #expect(fixture.unitActions == [kAXIncrementAction as String])
    }

    @Test("a change first seen after unchanged reads never authorizes an inverse")
    func lateExternalChangeDoesNotAuthorizeRollback() async throws {
        // 119 completes the walk at cancellation; 120 still needs a second write.
        for target in [119.0, 120.0] {
            let fixture = TempoListFixture(
                tempo: 118, steps: [.stuck, .toward],
                targetDriftPhase: .beforeSecondFreshWrite, cancelAfterAcceptedWriteCount: 1
            )
            let outcome = await Task {
                TempoMapAX.setExistingTempo(
                    at: 0, to: target, in: fixture.window, localeIdentifier: "ko-KR", clock: fixture.clock(), runtime: fixture.runtime()
                )
            }.value
            #expect(outcome == .unresolved(
                failure: .unattributedChange(previous: 118, observed: 119, target: target),
                forward: .init(attempts: 1, acceptedWrites: 1, finalObserved: 119)
            ))
            #expect(fixture.unitActions == [kAXIncrementAction as String])
            #expect(fixture.currentTempo == 119)
        }
    }

    @Test("a change first seen after unchanged reads during rollback authorizes no further inverse")
    func lateExternalChangeDuringRollbackStopsTheInverse() throws {
        let fixture = TempoListFixture(
            tempo: 122, steps: [.toward, .toward, .invalidSlider, .stuck],
            targetDriftPhase: .rollbackSettleAfterThirdAcceptedWrite
        )
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 118, in: fixture.window, localeIdentifier: "ko-KR", clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(outcome == .refused(
            failure: .axWriteFailed,
            forward: .init(attempts: 3, acceptedWrites: 2, finalObserved: 120),
            rollback: .failed(
                failure: .unattributedChange(previous: 120, observed: 121, target: 122),
                writes: 1,
                finalObserved: 121
            )
        ))
        let decrement = kAXDecrementAction as String
        #expect(fixture.unitActions == [decrement, decrement, decrement, kAXIncrementAction as String])
        #expect(fixture.currentTempo == 121)
    }

    @Test("one-BPM writes converge and report the actual number of writes")
    func writeConvergesInDistanceDerivedSteps() {
        let fixture = TempoListFixture(tempo: 118, steps: [.toward, .toward])

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 120,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )

        #expect(outcome == .converged(initial: 118, observed: 120, writes: 2))
        #expect(fixture.currentTempo == 120)
        #expect(fixture.writeElementIDs.count == 2)
    }

    @Test("a write with no visible change is unresolved at the settle deadline, never a proven no-move")
    func writeThatDoesNotMoveRefuses() throws {
        let fixture = TempoListFixture(tempo: 118, steps: [.stuck])

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 120,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )

        #expect(outcome == .unresolved(
            failure: .deadlineExceeded(observed: 118, target: 120),
            forward: .init(attempts: 1, acceptedWrites: 1, finalObserved: 118)
        ))
        #expect(fixture.unitActions == [kAXIncrementAction as String])
    }

    @Test("a one-BPM move away from the target refuses without restoration")
    func writeThatMovesAwayRefuses() throws {
        let fixture = TempoListFixture(tempo: 118, steps: [.away])

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 120,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .movedAway(previous: 118, observed: 117, target: 120))
        #expect(refusedOutcome.failure.description.contains("moved away"))
        #expect(refusedOutcome.forward == .init(attempts: 1, acceptedWrites: 1, finalObserved: 117))
        #expect(refusedOutcome.rollback == .failed(
            failure: .movedAway(previous: 118, observed: 117, target: 120),
            writes: 0,
            finalObserved: 117
        ))
        #expect(fixture.writeElementIDs.count == 1)
        #expect(fixture.currentTempo == 117)
    }

    @Test("already-at-target is a distinguished zero-write success")
    func alreadyAtTargetDoesNotWrite() {
        let fixture = TempoListFixture(tempo: 120)

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 120,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )

        #expect(outcome == .alreadyAtTarget(observed: 120))
        #expect(fixture.writeElementIDs.isEmpty)
    }

    @Test("duplicate positions refuse before an index can authorize a write")
    func duplicatePositionsCannotAuthorizeIndexWrite() throws {
        let fixture = TempoListFixture(
            tempo: 118,
            reportedCountText: "2개의 이벤트",
            steps: [.toward, .toward],
            duplicatePositionTempo: 130
        )

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 120,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .ambiguousPosition(
            position: "1 1 1 1 ",
            matches: 2
        ))
        #expect(refusedOutcome.forward == .none)
        #expect(refusedOutcome.rollback == .notNeeded(writes: 0, finalObserved: nil))
        #expect(fixture.currentTempo == 118)
        #expect(fixture.writeElementIDs.isEmpty)
    }

    @Test("a duplicate introduced after the initial snapshot refuses the fresh pre-write inventory")
    func duplicateBeforeFreshWriteCannotAuthorizeIndexWrite() throws {
        let fixture = TempoListFixture(
            tempo: 118,
            steps: [.toward, .toward],
            duplicatePositionTempo: 130,
            duplicateInjectionPhase: .beforeFirstFreshWrite
        )

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 120,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .ambiguousPosition(
            position: "1 1 1 1 ",
            matches: 2
        ))
        #expect(refusedOutcome.forward == .init(
            attempts: 0,
            acceptedWrites: 0,
            finalObserved: 118
        ))
        #expect(refusedOutcome.rollback == .notNeeded(writes: 0, finalObserved: 118))
        #expect(fixture.currentTempo == 118)
        #expect(fixture.writeElementIDs.isEmpty)
    }

    @Test("a duplicate introduced after an accepted write refuses during settle")
    func duplicateDuringSettleCannotBeReportedAsConverged() throws {
        let fixture = TempoListFixture(
            tempo: 118,
            steps: [.toward],
            duplicatePositionTempo: 130,
            duplicateInjectionPhase: .firstSettle
        )

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 119,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )

        #expect(outcome == .unresolved(
            failure: .ambiguousPosition(position: "1 1 1 1 ", matches: 2),
            forward: .init(attempts: 1, acceptedWrites: 1, finalObserved: 119)
        ))
        #expect(fixture.currentTempo == 119)
        #expect(fixture.unitActions == [kAXIncrementAction as String])
    }

    @Test("a transient duplicate at rollback entry refuses before a restore write")
    func duplicateAtRollbackEntryPreservesPrimaryFailure() throws {
        let fixture = TempoListFixture(
            tempo: 118,
            steps: [.toward, .invalidSlider, .toward],
            duplicatePositionTempo: 130,
            duplicateInjectionPhase: .rollbackEntryAfterRejectedSecondStep
        )

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 121,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .axWriteFailed)
        #expect(refusedOutcome.forward == .init(
            attempts: 2,
            acceptedWrites: 1,
            finalObserved: 119
        ))
        #expect(refusedOutcome.rollback == .failed(
            failure: .ambiguousPosition(position: "1 1 1 1 ", matches: 2),
            writes: 0,
            finalObserved: 119
        ))
        #expect(fixture.currentTempo == 119)
        #expect(fixture.writeElementIDs.count == 2)
    }

    @Test("an unrelated tempo change before the first fresh write refuses without mutation")
    func unrelatedTempoDriftBeforeFreshWriteRefusesWithoutMutation() throws {
        let fixture = TempoListFixture(
            tempo: 118,
            reportedCountText: "2개의 이벤트",
            steps: [.toward, .toward],
            peerTempo: 130,
            peerDriftPhase: .beforeFirstFreshWrite
        )

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 120,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))
        let expected = [TempoMapAX.UnrelatedEventWitness(
            index: 1,
            position: "2 1 1 1 ",
            tempo: 130
        )]
        let observed = [TempoMapAX.UnrelatedEventWitness(
            index: 1,
            position: "2 1 1 1 ",
            tempo: 137
        )]

        #expect(refusedOutcome.failure == .unrelatedEventsChanged(
            expected: expected,
            observed: observed
        ))
        #expect(refusedOutcome.forward == .init(
            attempts: 0,
            acceptedWrites: 0,
            finalObserved: 118
        ))
        #expect(refusedOutcome.rollback == .notNeeded(writes: 0, finalObserved: 118))
        #expect(fixture.currentTempo == 118)
        #expect(fixture.writeElementIDs.isEmpty)
    }

    @Test("unrelated tempo drift during settle refuses and authorizes no restore write")
    func unrelatedTempoDriftDuringSettleRefusesAdditionalWrites() throws {
        let fixture = TempoListFixture(
            tempo: 118,
            reportedCountText: "2개의 이벤트",
            steps: [.toward],
            peerTempo: 130,
            peerDriftPhase: .firstSettle
        )

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 119,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let expected = [TempoMapAX.UnrelatedEventWitness(
            index: 1,
            position: "2 1 1 1 ",
            tempo: 130
        )]
        let observed = [TempoMapAX.UnrelatedEventWitness(
            index: 1,
            position: "2 1 1 1 ",
            tempo: 137
        )]

        #expect(outcome == .unresolved(
            failure: .unrelatedEventsChanged(expected: expected, observed: observed),
            forward: .init(attempts: 1, acceptedWrites: 1, finalObserved: 119)
        ))
        #expect(fixture.currentTempo == 119)
        #expect(fixture.writeElementIDs.count == 1)
    }

    @Test("unrelated tempo drift at rollback entry preserves the primary failure")
    func unrelatedTempoDriftAtRollbackEntryPreservesPrimaryFailure() throws {
        let fixture = TempoListFixture(
            tempo: 118,
            reportedCountText: "2개의 이벤트",
            steps: [.toward, .invalidSlider, .toward],
            peerTempo: 130,
            peerDriftPhase: .rollbackEntryAfterRejectedSecondStep
        )

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 121,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))
        let expected = [TempoMapAX.UnrelatedEventWitness(
            index: 1,
            position: "2 1 1 1 ",
            tempo: 130
        )]
        let observed = [TempoMapAX.UnrelatedEventWitness(
            index: 1,
            position: "2 1 1 1 ",
            tempo: 137
        )]

        #expect(refusedOutcome.failure == .axWriteFailed)
        #expect(refusedOutcome.forward == .init(
            attempts: 2,
            acceptedWrites: 1,
            finalObserved: 119
        ))
        #expect(refusedOutcome.rollback == .failed(
            failure: .unrelatedEventsChanged(expected: expected, observed: observed),
            writes: 0,
            finalObserved: 119
        ))
        #expect(fixture.currentTempo == 119)
        #expect(fixture.writeElementIDs.count == 2)
    }

    @Test("selected tempo drift before the first fresh write refuses without mutation")
    func selectedTempoDriftBeforeFreshWriteRefusesWithoutMutation() throws {
        let fixture = TempoListFixture(
            tempo: 118,
            steps: [.toward],
            targetDriftPhase: .beforeFirstFreshWrite
        )

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 120,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .selectedEventChanged(
            expectedTempo: 118,
            observedTempo: 119
        ))
        #expect(refusedOutcome.forward == .init(
            attempts: 0,
            acceptedWrites: 0,
            finalObserved: 119
        ))
        #expect(refusedOutcome.rollback == .notNeeded(writes: 0, finalObserved: 119))
        #expect(fixture.currentTempo == 119)
        #expect(fixture.writeElementIDs.isEmpty)
    }

    @Test("selected tempo drift before a later fresh write authorizes no restore write")
    func selectedTempoDriftBeforeLaterWriteRefusesAdditionalWrites() throws {
        let fixture = TempoListFixture(
            tempo: 118,
            steps: [.toward, .toward],
            targetDriftPhase: .beforeSecondFreshWrite
        )

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 121,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .selectedEventChanged(
            expectedTempo: 119,
            observedTempo: 120
        ))
        #expect(refusedOutcome.forward == .init(
            attempts: 1,
            acceptedWrites: 1,
            finalObserved: 120
        ))
        #expect(refusedOutcome.rollback == .failed(
            failure: .selectedEventChanged(expectedTempo: 119, observedTempo: 120),
            writes: 0,
            finalObserved: 120
        ))
        #expect(fixture.currentTempo == 120)
        #expect(fixture.writeElementIDs.count == 1)
    }

    @Test("an unmeasured selected-tempo jump that lands on target still refuses")
    func selectedTempoJumpDuringSettleRefusesWithoutRestore() throws {
        let fixture = TempoListFixture(
            tempo: 118,
            steps: [.toward],
            targetDriftPhase: .firstSettleAfterFirstAcceptedWrite
        )

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 120,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .unmeasuredStep(
            previous: 118,
            observed: 120,
            target: 120
        ))
        #expect(refusedOutcome.forward == .init(
            attempts: 1,
            acceptedWrites: 1,
            finalObserved: 120
        ))
        #expect(refusedOutcome.rollback == .failed(
            failure: .unmeasuredStep(previous: 118, observed: 120, target: 120),
            writes: 0,
            finalObserved: 120
        ))
        #expect(fixture.currentTempo == 120)
        #expect(fixture.writeElementIDs.count == 1)
    }

    @Test("selected tempo drift at rollback entry preserves the primary failure")
    func selectedTempoDriftAtRollbackEntryPreservesPrimaryFailure() throws {
        let fixture = TempoListFixture(
            tempo: 118,
            steps: [.toward, .invalidSlider, .toward],
            targetDriftPhase: .rollbackEntryAfterRejectedSecondStep
        )

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 121,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .axWriteFailed)
        #expect(refusedOutcome.forward == .init(
            attempts: 2,
            acceptedWrites: 1,
            finalObserved: 119
        ))
        #expect(refusedOutcome.rollback == .failed(
            failure: .selectedEventChanged(expectedTempo: 119, observedTempo: 120),
            writes: 0,
            finalObserved: 120
        ))
        #expect(fixture.currentTempo == 120)
        #expect(fixture.writeElementIDs.count == 2)
    }

    @Test("an already-cancelled tempo request refuses before any AX write")
    func alreadyCancelledRequestRefusesBeforeWrite() async throws {
        let fixture = TempoListFixture(tempo: 118, steps: [.toward, .toward])

        let outcome = await Task { () -> TempoMapAX.WriteOutcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return TempoMapAX.setExistingTempo(
                at: 0,
                to: 120,
                in: fixture.window,
                localeIdentifier: "ko-KR",
                clock: fixture.clock(), runtime: fixture.runtime()
            )
        }.value
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .cancelled)
        #expect(refusedOutcome.forward == .none)
        #expect(refusedOutcome.rollback == .notNeeded(writes: 0, finalObserved: nil))
        #expect(fixture.currentTempo == 118)
        #expect(fixture.writeElementIDs.isEmpty)
    }

    @Test("cancellation after one owned step blocks the next forward write and restores")
    func cancellationBeforeSecondForwardWriteRestoresOwnedStep() async throws {
        let fixture = TempoListFixture(
            tempo: 118,
            steps: [.toward, .toward],
            cancelAfterAcceptedWriteCount: 1
        )

        let outcome = await Task {
            TempoMapAX.setExistingTempo(
                at: 0,
                to: 120,
                in: fixture.window,
                localeIdentifier: "ko-KR",
                clock: fixture.clock(), runtime: fixture.runtime()
            )
        }.value
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .cancelled)
        #expect(refusedOutcome.forward == .init(
            attempts: 1,
            acceptedWrites: 1,
            finalObserved: 119
        ))
        #expect(refusedOutcome.rollback == .restored(writes: 1, finalObserved: 118))
        #expect(fixture.currentTempo == 118)
        #expect(fixture.writeElementIDs.count == 2)
    }

    @Test("cancellation at the target prevents forward success and restores")
    func cancellationBeforeForwardSuccessRestoresOwnedStep() async throws {
        let fixture = TempoListFixture(
            tempo: 118,
            steps: [.toward, .toward],
            cancelAfterAcceptedWriteCount: 1
        )

        let outcome = await Task {
            TempoMapAX.setExistingTempo(
                at: 0,
                to: 119,
                in: fixture.window,
                localeIdentifier: "ko-KR",
                clock: fixture.clock(), runtime: fixture.runtime()
            )
        }.value
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .cancelled)
        #expect(refusedOutcome.forward == .init(
            attempts: 1,
            acceptedWrites: 1,
            finalObserved: 119
        ))
        #expect(refusedOutcome.rollback == .restored(writes: 1, finalObserved: 118))
        #expect(fixture.currentTempo == 118)
        #expect(fixture.writeElementIDs.count == 2)
    }

    @Test("post-write readback re-finds a re-rendered group instead of reading stale nil")
    func staleElementReadIsNotTreatedAsChange() throws {
        let fixture = TempoListFixture(tempo: 118, steps: [.toward, .toward])

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 120,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let firstWriteGroup = try #require(fixture.writeElementIDs.first)
        let lastWriteGroup = try #require(fixture.writeElementIDs.last)

        #expect(outcome == .converged(initial: 118, observed: 120, writes: 2))
        #expect(firstWriteGroup != lastWriteGroup)
        #expect(fixture.staleDescriptionReads == 0)
    }

    // Fixtures from Logic 13.0.1 Localizable.strings (Logic and MAToolKit), not live readings.
    struct Language: Sendable {
        let locale: String
        let menu: [String]
        let columns: [String]
        let count: String
        let value: String
        let segment: String
    }

    @Test(arguments: [
        Language(locale: "en-US", menu: ["Edit", "Tempo", "Show Tempo List"],
                 columns: ["Position", "Tempo", "SMPTE Position"], count: "Number of Items",
                 value: "1 Event", segment: "Segment %ld"),
        Language(locale: "ko-KR", menu: ["편집", "템포", "템포 목록 보기"],
                 columns: ["위치", "템포", "SMPTE 위치"], count: "항목 수",
                 value: "1개의 이벤트", segment: "Segment %ld"),
        Language(locale: "ja-JP", menu: ["編集", "テンポ", "テンポリストを表示"],
                 columns: ["ポジション", "テンポ", "SMPTE位置"], count: "項目数",
                 value: "1個のイベント", segment: "セグメント%ld"),
        Language(locale: "de-DE", menu: ["Bearbeiten", "Tempo", "Tempoliste einblenden"],
                 columns: ["Position", "Tempo", "SMPTE-Position"], count: "Anzahl der Objekte",
                 value: "1 Event", segment: "Segment %ld"),
        Language(locale: "es-ES", menu: ["Edición", "Tempo", "Mostrar lista de tempo"],
                 columns: ["Posición", "Tempo", "Posición SMPTE"], count: "Número de ítems",
                 value: "1 evento", segment: "Segmento %ld"),
        Language(locale: "fr-FR", menu: ["Édition", "Tempo", "Afficher la liste du tempo"],
                 columns: ["Position", "Tempo", "Position SMPTE"], count: "Nombre d’éléments",
                 value: "1 évènement", segment: "Segment %ld"),
        Language(locale: "it-IT", menu: ["Modifica", "Ritmo", "Mostra “Elenco ritmo”"],
                 columns: ["Posizione", "Ritmo", "Posizione SMPTE"], count: "Numero di elementi",
                 value: "1 evento", segment: "Segmento %ld"),
        Language(locale: "pt-BR", menu: ["Editar", "Andamento", "Mostrar Lista de Andamentos"],
                 columns: ["Posição", "Andamento", "Posição no SMPTE"], count: "Número de Itens",
                 value: "1 evento", segment: "Segmento %ld"),
        Language(locale: "zh-CN", menu: ["编辑", "速度", "显示速度列表"],
                 columns: ["位置", "速度", "SMPTE 位置"], count: "项目数",
                 value: "1 个事件", segment: "片段 %ld"),
        Language(locale: "zh-TW", menu: ["編輯", "拍速", "顯示拍速列表"],
                 columns: ["位置", "拍速", "SMPTE 位置"], count: "項目數量",
                 value: "1 個事件", segment: "段落 %ld"),
    ])
    func localizedMapEditAndInverse(language: Language) throws {
        for (label, title) in zip(AXLocalePolicy.showTempoListMenuPath, language.menu) {
            #expect(label.matches(title))
        }
        let fixture = TempoListFixture(tempo: 120, reportedCountText: language.value, digitMode: true,
                                       columns: language.columns, countLabel: language.count, segmentFormat: language.segment)
        fixture.showTempo(as: "120,0000")
        let map = try TempoMapAX.readOpenTempoList(runtime: fixture.runtime(), localeIdentifier: language.locale)
        #expect(map.reportedEventCount == 1)
        let row = try #require(map.events.first)
        #expect(row.position == "1 1 1 1 ")
        #expect(row.smpte == "01:00:00:00.00")
        #expect(row.tempo == 120)
        let edit = TempoMapAX.Edit(path: "/tmp/Tempo.logicx", generation: "test", position: row.position,
                                   events: map.events, bpm: 120.1, confirmed: true)
        func apply(_ request: TempoMapAX.Edit) throws -> ChannelResult {
            try TempoMapAX.apply(request, in: fixture.window, runtime: fixture.runtime(),
                                 localeIdentifier: language.locale, clock: fixture.clock(), clean: { true })
        }
        let result = try apply(edit)
        #expect(result.isSuccess)
        #expect(fixture.currentTempo == 120.1)
        struct Receipt: Decodable { let inverse: TempoMapAX.Edit }
        let receipt = try JSONDecoder().decode(Receipt.self, from: Data(result.message.utf8))
        let restored = try apply(receipt.inverse)
        #expect(restored.isSuccess)
        #expect(fixture.currentTempo == 120)
    }

    @Test(arguments: ["unknown", "ja", "zh", "nl-NL"])
    func unmeasuredLocaleRefuses(locale: String) {
        let fixture = TempoListFixture(tempo: 120)
        #expect(throws: TempoMapAX.ReadRefusal.unmeasuredLocale(locale)) {
            _ = try TempoMapAX.read(in: fixture.window, localeIdentifier: locale, runtime: fixture.runtime())
        }
    }

    @Test("a digit label from another language cannot authorize a write")
    func mismatchedSegmentRefuses() throws {
        let fixture = TempoListFixture(tempo: 120)
        let outcome = TempoMapAX.setExistingTempo(at: 0, to: 121, in: fixture.window,
                                                  localeIdentifier: "ja-JP", clock: fixture.clock(), runtime: fixture.runtime())
        let refused = try #require(refusal(from: outcome))
        #expect(refused.failure == .tempoControlUnavailable)
        #expect(refused.forward.attempts == 0)
        #expect(fixture.unitActions.isEmpty)
    }

    @Test("a partial forward walk restores through the same fresh convergence loop")
    func failedWriteRollsBackByConverging() throws {
        let fixture = TempoListFixture(tempo: 118, steps: [.toward, .invalidSlider, .toward])

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 121,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .axWriteFailed)
        #expect(refusedOutcome.rollback == .restored(writes: 1, finalObserved: 118))
        #expect(fixture.currentTempo == 118)
        #expect(fixture.writeElementIDs.count == 3)
    }

    @Test("a competing unreadable table refuses instead of disappearing from write authority")
    func unreadableCompetingTableRefuses() {
        let fixture = TempoListFixture(tempo: 120, unreadableCompetingTable: true)
        let expected = TempoMapAX.ReadRefusal.axReadFailed(
            site: "Tempo List table census",
            status: AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
        )

        #expect(throws: expected) {
            _ = try TempoMapAX.read(
                in: fixture.window,
                localeIdentifier: "ko-KR",
                runtime: fixture.runtime()
            )
        }
    }

    @Test("an unreadable competing window refuses instead of looking uniquely authorized")
    func unreadableCompetingWindowRefuses() {
        let fixture = TempoListFixture(tempo: 120, unreadableCompetingWindow: true)
        let expected = TempoMapAX.ReadRefusal.axReadFailed(
            site: "Tempo List window table census",
            status: AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
        )

        #expect(throws: expected) {
            _ = try TempoMapAX.readOpenTempoList(
                runtime: fixture.runtime(),
                localeIdentifier: "ko-KR"
            )
        }
    }

    @Test("a non-absence AXRows status is named instead of becoming an empty row list")
    func unreadableRowsRefuseWithStatus() {
        let fixture = TempoListFixture(
            tempo: 120,
            axRowsReadFailures: [AXError.cannotComplete.rawValue]
        )
        let expected = TempoMapAX.ReadRefusal.axReadFailed(
            site: "Tempo List AXRows",
            status: AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
        )

        #expect(throws: expected) {
            _ = try TempoMapAX.read(
                in: fixture.window,
                localeIdentifier: "ko-KR",
                runtime: fixture.runtime()
            )
        }
    }

    @Test func aReplacedRowIsTakenAgain() throws {
        let fixture = TempoListFixture(tempo: 120, readFailureSite: .rowChildren)
        fixture.replaceOnSecondPass = true
        let snapshot = try TempoMapAX.read(in: fixture.window, localeIdentifier: "ko-KR", runtime: fixture.runtime())
        #expect(snapshot.events.first?.tempo == 120)
        #expect(fixture.rowSamples == 3)
    }

    // #2074: set_tempo gave up on the open list when a second program had its rows replaced.
    @Test func rowsReplacedUnderTheReadingDoNotEndSetTempo() throws {
        let fixture = TempoListFixture(tempo: 110, readFailureSite: .rowChildren, digitMode: true)
        fixture.replaceOnSecondPass = true
        fixture.replacedSamples = [1, 2, 3, 5]
        let list = try TempoMapAX.openOnlyEvent(runtime: fixture.runtime())
        #expect(fixture.rowSamples == 4)
        #expect(list.tempo() == 110)
        #expect(fixture.rowSamples == 6)
    }

    @Test func rowsReplacedBeforeAWriteAreReadAgainAndNothingIsSentTwice() throws {
        let fixture = TempoListFixture(tempo: 110, readFailureSite: .rowChildren, digitMode: true)
        fixture.replaceOnSecondPass = true
        fixture.replacedSamples = [3, 4, 6]
        let events = try TempoMapAX.read(in: fixture.window, localeIdentifier: "ko-KR", runtime: fixture.runtime()).events
        let edit = TempoMapAX.Edit(path: "/tmp/Tempo.logicx", generation: "test", position: events[0].position,
                                   events: events, bpm: 111, confirmed: true)
        let result = try TempoMapAX.apply(edit, in: fixture.window, runtime: fixture.runtime(),
                                          localeIdentifier: "ko-KR", clock: fixture.clock(), clean: { true })
        #expect(result.isSuccess)
        #expect(fixture.currentTempo == 111)
        #expect(fixture.unitActions.count == 1)
    }

    @Test("cell and count status failures stay visible to Tempo List write authority")
    func unreadableCellAndCountSitesRefuseWithStatus() {
        let checks: [(TempoListFixture.ReadFailureSite, String)] = [
            (.rowChildren, "row 0 AXCells"),
            (.tempoCellRole, "row 0 AXCells role"),
            (.tempoCellChildren, "row 0 cell 1 AXGroup"),
            (.tempoDescription, "row 0 cell 1 AXDescription"),
            (.itemCountValue, "Tempo List item-count AXValue"),
        ]

        for (failureSite, expectedSite) in checks {
            let fixture = TempoListFixture(tempo: 120, readFailureSite: failureSite)
            let expected = TempoMapAX.ReadRefusal.axReadFailed(
                site: expectedSite,
                status: AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
            )

            #expect(throws: expected) {
                _ = try TempoMapAX.read(
                    in: fixture.window,
                    localeIdentifier: "ko-KR",
                    runtime: fixture.runtime()
                )
            }
        }
    }

    @Test("an unreadable competing count witness refuses even when one label matches")
    func unreadableCompetingCountWitnessRefuses() {
        let fixture = TempoListFixture(tempo: 120, unreadableCompetingCountWitness: true)
        let expected = TempoMapAX.ReadRefusal.axReadFailed(
            site: "Tempo List item-count census AXDescription",
            status: AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)
        )

        #expect(throws: expected) {
            _ = try TempoMapAX.read(
                in: fixture.window,
                localeIdentifier: "ko-KR",
                runtime: fixture.runtime()
            )
        }
    }

    @Test("equal event counts cannot hide a changed BPM between passes")
    func equalCountContentDriftRefuses() {
        let fixture = TempoListFixture(tempo: 118, targetDriftPhase: .betweenInitialPasses)
        #expect(throws: TempoMapAX.ReadRefusal.eventContentChanged) {
            _ = try TempoMapAX.read(in: fixture.window, localeIdentifier: "ko-KR", runtime: fixture.runtime())
        }
        #expect(fixture.currentTempo == 119)
    }

    @Test("a changing initial list cannot supply a baseline for a write or rollback")
    func equalCountContentDriftPreventsWrite() throws {
        let fixture = TempoListFixture(tempo: 118, steps: [.toward], targetDriftPhase: .betweenInitialPasses)
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 120, in: fixture.window, localeIdentifier: "ko-KR", clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refused = try #require(refusal(from: outcome))
        #expect(refused.failure == .readFailed(.eventContentChanged))
        #expect(refused.forward.attempts == 0)
        #expect(refused.forward.acceptedWrites == 0)
        #expect(refused.forward.finalObserved == nil)
        #expect(refused.rollback == .notNeeded(writes: 0, finalObserved: nil))
        #expect(fixture.currentTempo == 119)
        #expect(fixture.writeElementIDs.isEmpty)
    }

    @Test("two agreeing but changing row/count witnesses refuse as unstable")
    func changingWitnessPairRefuses() {
        let fixture = TempoListFixture(
            tempo: 120,
            witnessPairs: [
                .init(rowVisible: false, reportedCountText: "0개의 이벤트"),
                .init(rowVisible: true, reportedCountText: "1개의 이벤트"),
            ]
        )
        let expected = TempoMapAX.ReadRefusal.inventoryUnstable(
            firstReportedEventCount: 0,
            firstObservedRowCount: 0,
            secondReportedEventCount: 1,
            secondObservedRowCount: 1
        )

        #expect(throws: expected) {
            _ = try TempoMapAX.read(
                in: fixture.window,
                localeIdentifier: "ko-KR",
                runtime: fixture.runtime()
            )
        }
    }

    @Test("integer Tempo List targets admit both documented domain endpoints")
    func documentedTempoEndpointsAreAccepted() {
        let lower = TempoListFixture(tempo: 6)
        let lowerOutcome = TempoMapAX.setExistingTempo(
            at: 0, to: 5, in: lower.window, localeIdentifier: "ko-KR", clock: lower.clock(), runtime: lower.runtime()
        )
        let upper = TempoListFixture(tempo: 989)
        let upperOutcome = TempoMapAX.setExistingTempo(
            at: 0, to: 990, in: upper.window, localeIdentifier: "ko-KR", clock: upper.clock(), runtime: upper.runtime()
        )

        #expect(lowerOutcome == .converged(initial: 6, observed: 5, writes: 1))
        #expect(upperOutcome == .converged(initial: 989, observed: 990, writes: 1))
    }

    @Test("out-of-range, fractional, and extreme targets refuse before any AX write")
    func unsupportedTargetsRefuse() throws {
        for target in [4.0, 991.0, 120.5, Double(Int.max)] {
            let fixture = TempoListFixture(tempo: 120)
            let outcome = TempoMapAX.setExistingTempo(
                at: 0,
                to: target,
                in: fixture.window,
                localeIdentifier: "ko-KR",
                clock: fixture.clock(), runtime: fixture.runtime()
            )
            let refusedOutcome = try #require(refusal(from: outcome))

            #expect(refusedOutcome.failure == .invalidTarget(target))
            #expect(refusedOutcome.rollback == .notNeeded(writes: 0, finalObserved: nil))
            #expect(fixture.writeElementIDs.isEmpty)
        }
    }

    /// The two bounds race unless the test says which one it is measuring. Written against the
    /// production 3 s deadline this passed here and failed on a slower CI runner, where the
    /// deadline arrived first and the refusal named the other bound. The deadline is pushed far
    /// out so the budget is the only thing that can stop this walk.
    @Test("the practical write cap stops a long valid walk and reports the rollback receipt")
    func practicalWriteCapBoundsLongWalk() throws {
        let fixture = TempoListFixture(tempo: 5)
        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 990,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            convergenceDeadlineOverride: 600,
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .attemptBudgetExhausted(observed: 69, target: 990, budget: 64))
        #expect(refusedOutcome.forward == .init(attempts: 64, acceptedWrites: 64, finalObserved: 69))
        #expect(refusedOutcome.rollback == .restored(writes: 64, finalObserved: 5))
        #expect(fixture.currentTempo == 5)
    }

    /// The other bound, pinned the same way: a deadline already in the past stops the walk before
    /// the budget can, and the refusal names the deadline rather than the cap.
    @Test("the wall-clock deadline stops the walk when it arrives before the budget")
    func wallClockDeadlineBoundsLongWalk() throws {
        let fixture = TempoListFixture(tempo: 5)
        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 990,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            convergenceDeadlineOverride: -1,
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))
        var namedTheDeadline = false
        if case .deadlineExceeded = refusedOutcome.failure { namedTheDeadline = true }
        #expect(namedTheDeadline)
        #expect(refusedOutcome.forward == .init(attempts: 0, acceptedWrites: 0, finalObserved: 5))
        #expect(fixture.currentTempo == 5)
    }

    @Test("a rejected AX write remains an attempted but unaccepted forward write")
    func rejectedAXWritePreservesForwardReceipt() throws {
        let fixture = TempoListFixture(tempo: 118, rejectWrites: true)

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 119,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .axWriteFailed)
        #expect(refusedOutcome.forward == .init(attempts: 1, acceptedWrites: 0, finalObserved: 118))
        #expect(refusedOutcome.rollback == .notNeeded(writes: 0, finalObserved: 118))
        #expect(fixture.currentTempo == 118)
        #expect(fixture.writeElementIDs.count == 1)
    }

    /// The short override must also bound the rollback. The fixture delays only its decreasing
    /// write, so an unthreaded rollback would use the production deadline and restore instead.
    @Test("the deadline override also bounds a rollback")
    func rollbackDeadlineUsesOverride() throws {
        let fixture = TempoListFixture(
            tempo: 118,
            steps: [.toward, .invalidSlider],
            decreasingWriteDelay: 0.75
        )
        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 121,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            convergenceDeadlineOverride: 0.5,
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .axWriteFailed)
        let rollbackReachedDeadline: Bool
        if case let .failed(failure: .deadlineExceeded(observed, target), writes: writes, finalObserved: finalObserved) = refusedOutcome.rollback {
            rollbackReachedDeadline = observed == 119 && target == 118 && writes == 1 && finalObserved == 119
        } else {
            rollbackReachedDeadline = false
        }
        #expect(rollbackReachedDeadline)
        #expect(fixture.currentTempo == 118)
    }

    @Test("a delayed Logic render settles before the write is judged")
    func delayedRenderSettlesBeforeJudgment() {
        let fixture = TempoListFixture(tempo: 118, postWriteRenderDelayAXRowsReads: 3)

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 119,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )

        #expect(outcome == .converged(initial: 118, observed: 119, writes: 1))
        #expect(fixture.currentTempo == 119)
    }

    @Test("the convergence deadline override also owns each per-write settle bound")
    func convergenceDeadlineOverrideExtendsPerWriteSettle() {
        let fixture = TempoListFixture(
            tempo: 118,
            postWriteAXRowsReadDelayAt: 2,
            postWriteAXRowsReadDelay: 0.55
        )

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 119,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            convergenceDeadlineOverride: 10,
            clock: fixture.clock(), runtime: fixture.runtime()
        )

        #expect(outcome == .converged(initial: 118, observed: 119, writes: 1))
        #expect(fixture.currentTempo == 119)
    }

    @Test("an invalid element during post-write rebuild is re-read before judging")
    func rebuildingInvalidElementIsReread() {
        let fixture = TempoListFixture(
            tempo: 118,
            postWriteAXRowsReadFailures: [AXError.invalidUIElement.rawValue]
        )

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 119,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )

        #expect(outcome == .converged(initial: 118, observed: 119, writes: 1))
        #expect(fixture.currentTempo == 119)
    }

    @Test("an endlessly rebuilding row reaches the settle deadline instead of reading forever")
    func rebuildingRowDeadlineIsBounded() throws {
        let fixture = TempoListFixture(
            tempo: 118,
            postWriteAXRowsReadFailures: Array(repeating: AXError.invalidUIElement.rawValue, count: 100)
        )

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 119,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )

        #expect(outcome == .unresolved(
            failure: .deadlineExceeded(observed: 118, target: 119),
            forward: .init(attempts: 1, acceptedWrites: 1, finalObserved: 118)
        ))
        #expect(fixture.writeElementIDs.count == 1)
    }

    @Test("a settle deadline retains the last uncorroborated forward observation")
    func settleDeadlinePreservesLastObservedTempo() throws {
        let fixture = TempoListFixture(
            tempo: 118,
            postWriteAXRowsReadDelayAt: 2,
            postWriteAXRowsReadDelay: 0.55
        )

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 119,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )

        #expect(outcome == .unresolved(
            failure: .deadlineExceeded(observed: 119, target: 119),
            forward: .init(attempts: 1, acceptedWrites: 1, finalObserved: 119)
        ))
        #expect(fixture.currentTempo == 119)
        #expect(fixture.unitActions == [kAXIncrementAction as String])
    }

    @Test("a transient rebuild clears corroboration without erasing the last observation")
    func transientRebuildPreservesLastObservedTempo() throws {
        let fixture = TempoListFixture(
            tempo: 118,
            postWriteAXRowsReadFailureAt: 3,
            postWriteAXRowsReadFailureDelay: 0.55
        )

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 119,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )

        #expect(outcome == .unresolved(
            failure: .deadlineExceeded(observed: 119, target: 119),
            forward: .init(attempts: 1, acceptedWrites: 1, finalObserved: 119)
        ))
        #expect(fixture.currentTempo == 119)
        #expect(fixture.unitActions == [kAXIncrementAction as String])
    }

    @Test("an unmeasured step that crosses the target refuses without restoration")
    func crossingTargetRefuses() throws {
        let fixture = TempoListFixture(tempo: 118, steps: [.crossing])

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 120,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .unmeasuredStep(previous: 118, observed: 121, target: 120))
        #expect(refusedOutcome.forward == .init(attempts: 1, acceptedWrites: 1, finalObserved: 121))
        #expect(refusedOutcome.rollback == .failed(
            failure: .unmeasuredStep(previous: 118, observed: 121, target: 120),
            writes: 0,
            finalObserved: 121
        ))
        #expect(fixture.writeElementIDs.count == 1)
        #expect(fixture.currentTempo == 121)
    }

    @Test("a large step away from the target refuses without restoration")
    func largeMovedAwayStepRefusesWithoutRestore() throws {
        let fixture = TempoListFixture(tempo: 118, steps: [.largeAway])

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 120,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .unmeasuredStep(previous: 118, observed: 116, target: 120))
        #expect(refusedOutcome.forward == .init(attempts: 1, acceptedWrites: 1, finalObserved: 116))
        #expect(refusedOutcome.rollback == .failed(
            failure: .unmeasuredStep(previous: 118, observed: 116, target: 120),
            writes: 0,
            finalObserved: 116
        ))
        #expect(fixture.writeElementIDs.count == 1)
        #expect(fixture.currentTempo == 116)
    }

    @Test("a rollback that drifts carries its write count and final observed tempo")
    func failedRollbackReportsPartialRestoreReceipt() throws {
        let fixture = TempoListFixture(tempo: 118, steps: [.toward, .invalidSlider, .away])

        let outcome = TempoMapAX.setExistingTempo(
            at: 0,
            to: 121,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .axWriteFailed)
        #expect(refusedOutcome.rollback == .failed(
            failure: .movedAway(previous: 119, observed: 120, target: 118),
            writes: 1,
            finalObserved: 120
        ))
        #expect(fixture.currentTempo == 120)
    }

    private func refusal(
        from outcome: TempoMapAX.WriteOutcome
    ) -> (
        failure: TempoMapAX.WriteFailure,
        forward: TempoMapAX.ForwardWriteReceipt,
        rollback: TempoMapAX.RollbackOutcome
    )? {
        guard case let .refused(failure, forward, rollback) = outcome else { return nil }
        return (failure, forward, rollback)
    }
}

/// A Tempo List AX fixture whose Tempo cell group is discarded after each write, exactly as Logic
/// re-renders it. A cached group both reads no AXDescription and refuses its next AXValue write;
/// a correct convergence loop must find the row/group anew from the window for every iteration.
private final class TempoListFixture: @unchecked Sendable {
    enum Step {
        case toward
        case stuck
        case invalidSlider
        case lostReply
        case away
        case largeAway
        case crossing
    }

    enum ReadFailureSite {
        case rowChildren
        case tempoCellRole
        case tempoCellChildren
        case tempoDescription
        case itemCountValue
    }

    enum DuplicateInjectionPhase {
        case initial
        case beforeFirstFreshWrite
        case firstSettle
        case rollbackEntryAfterRejectedSecondStep
    }

    enum PeerDriftPhase {
        case beforeFirstFreshWrite
        case firstSettle
        case rollbackEntryAfterRejectedSecondStep
    }

    enum TargetDriftPhase {
        case betweenInitialPasses
        case beforeFirstFreshWrite
        case beforeSecondFreshWrite
        case firstSettleAfterFirstAcceptedWrite
        case rollbackEntryAfterRejectedSecondStep
        case rollbackSettleAfterThirdAcceptedWrite
    }

    struct WitnessPair {
        let rowVisible: Bool
        let reportedCountText: String
    }

    /// Puts Logic's own spelling of the tempo in the row, such as a decimal comma.
    func showTempo(as text: String) {
        guard let activeTempoGroup else { return }
        builder.setAttribute(activeTempoGroup, kAXDescriptionAttribute as String, text)
    }

    let builder = FakeAXRuntimeBuilder()
    let app: AXUIElement
    let window: AXUIElement
    private let table: AXUIElement
    private let countText: AXUIElement
    private let unreadableCompetingTable: AXUIElement?
    private let unreadableCompetingWindowTable: AXUIElement?
    private let unreadableCompetingCountWitness: AXUIElement?
    private var steps: [Step]
    private var stepIndex = 0
    fileprivate var generation = 0
    var loseAcknowledgement = false
    var dropControlsAfterStep = false
    var peerTimecodeDrift = false
    private var peerTimecode: AXUIElement?
    private(set) var groupWrites = 0
    private let segments: [Int]
    private var unitsSlider: AXUIElement?
    private var digits: [AXUIElement] = []
    private let segmentFormat: String
    private let digitMode: Bool
    private(set) var unitActions: [String] = []
    private var activeTempoGroup: AXUIElement?
    private var activeTempoCell: AXUIElement?
    private var activeRow: AXUIElement?
    private var staleTempoGroupIDs: Set<Int> = []
    private var axRowsReadFailures: [Int32]
    var replaceOnSecondPass = false
    var rowsAreGone = false
    /// Which readings of the row's cells find the row replaced.
    var replacedSamples: Set<Int> = [2]
    var rowSamples = 0
    private let readFailureSite: ReadFailureSite?
    private var postWriteAXRowsReadFailures: [Int32]
    private let witnessPairs: [WitnessPair]
    private var witnessPairIndex = 0
    private let postWriteRenderDelayAXRowsReads: Int
    private let decreasingWriteDelay: TimeInterval
    private let rejectWrites: Bool
    private let postWriteAXRowsReadDelayAt: Int?
    private let postWriteAXRowsReadDelay: TimeInterval
    private var postWriteAXRowsReads = 0
    private let postWriteAXRowsReadFailureAt: Int?
    private let postWriteAXRowsReadFailureDelay: TimeInterval
    private let duplicatePositionTempo: Double?
    private let duplicateInjectionPhase: DuplicateInjectionPhase
    private let reportedCountText: String
    private var duplicateVisible: Bool
    private var duplicateWasInjected = false
    private var duplicateInventoryPassesRemaining: Int?
    private var inventoryPassesObserved = 0
    private var inventoryPassesSinceLastAcceptedWrite = 0
    private var acceptedWriteCount = 0
    private var peerTempo: Double?
    private let peerDriftPhase: PeerDriftPhase?
    private var peerDriftInjected = false
    private let targetDriftPhase: TargetDriftPhase?
    private let cancelAfterAcceptedWriteCount: Int?
    private var targetDriftInjected = false
    private var postWriteAXRowsResultReads = 0
    private var pendingRenderAXRowsReads = 0
    /// Virtual time for `clock()`: each AXRows read costs `virtualReadCost`, and the post-write
    /// read numbered `virtualSlowRead.at` costs `virtualSlowRead.cost` instead.
    private var virtualNow = Date(timeIntervalSinceReferenceDate: 0)
    var virtualReadCost: TimeInterval = 0.01
    var virtualSlowRead: (at: Int, cost: TimeInterval)?
    private var renderPending = false
    private(set) var currentTempo: Double
    private(set) var writeElementIDs: [Int] = []
    private(set) var staleDescriptionReads = 0

    init(
        tempo: Double,
        reportedCountText: String = "1개의 이벤트",
        steps: [Step] = [],
        unreadableCompetingTable: Bool = false,
        unreadableCompetingWindow: Bool = false,
        unreadableCompetingCountWitness: Bool = false,
        axRowsReadFailures: [Int32] = [],
        readFailureSite: ReadFailureSite? = nil,
        postWriteAXRowsReadFailures: [Int32] = [],
        witnessPairs: [WitnessPair] = [],
        postWriteRenderDelayAXRowsReads: Int = 0,
        decreasingWriteDelay: TimeInterval = 0,
        rejectWrites: Bool = false,
        postWriteAXRowsReadDelayAt: Int? = nil,
        postWriteAXRowsReadDelay: TimeInterval = 0,
        postWriteAXRowsReadFailureAt: Int? = nil,
        postWriteAXRowsReadFailureDelay: TimeInterval = 0,
        duplicatePositionTempo: Double? = nil,
        duplicateInjectionPhase: DuplicateInjectionPhase = .initial,
        peerTempo: Double? = nil,
        peerDriftPhase: PeerDriftPhase? = nil,
        targetDriftPhase: TargetDriftPhase? = nil,
        cancelAfterAcceptedWriteCount: Int? = nil,
        segments: [Int] = Array(0...6),
        digitMode: Bool = false,
        columns: [String] = ["위치", "템포", "SMPTE 위치"],
        countLabel: String = "항목 수",
        segmentFormat: String = "Segment %ld"
    ) {
        self.segmentFormat = segmentFormat
        self.digitMode = digitMode
        self.segments = segments
        self.currentTempo = tempo
        self.steps = steps
        self.axRowsReadFailures = axRowsReadFailures
        self.readFailureSite = readFailureSite
        self.postWriteAXRowsReadFailures = postWriteAXRowsReadFailures
        self.witnessPairs = witnessPairs
        self.postWriteRenderDelayAXRowsReads = postWriteRenderDelayAXRowsReads
        self.decreasingWriteDelay = decreasingWriteDelay
        self.rejectWrites = rejectWrites
        self.postWriteAXRowsReadDelayAt = postWriteAXRowsReadDelayAt
        self.postWriteAXRowsReadDelay = postWriteAXRowsReadDelay
        self.postWriteAXRowsReadFailureAt = postWriteAXRowsReadFailureAt
        self.postWriteAXRowsReadFailureDelay = postWriteAXRowsReadFailureDelay
        self.duplicatePositionTempo = duplicatePositionTempo
        self.duplicateInjectionPhase = duplicateInjectionPhase
        self.reportedCountText = reportedCountText
        self.duplicateVisible = duplicatePositionTempo != nil && duplicateInjectionPhase == .initial
        self.duplicateInventoryPassesRemaining = duplicateInjectionPhase == .initial ? nil : 0
        self.peerTempo = peerTempo
        self.peerDriftPhase = peerDriftPhase
        self.targetDriftPhase = targetDriftPhase
        self.cancelAfterAcceptedWriteCount = cancelAfterAcceptedWriteCount
        app = builder.element(90_000)
        window = builder.element(90_001)
        table = builder.element(90_002)
        countText = builder.element(90_003)
        self.unreadableCompetingTable = unreadableCompetingTable ? builder.element(90_004) : nil
        let competingWindow = unreadableCompetingWindow ? builder.element(90_005) : nil
        self.unreadableCompetingWindowTable = unreadableCompetingWindow ? builder.element(90_006) : nil
        self.unreadableCompetingCountWitness = unreadableCompetingCountWitness ? builder.element(90_007) : nil

        var windows = [window]
        if let competingWindow { windows.append(competingWindow) }
        builder.setAttribute(app, kAXWindowsAttribute as String, windows)
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setRole(window, kAXWindowRole as String)
        if let competingWindow {
            builder.setRole(competingWindow, kAXWindowRole as String)
            if let unreadableCompetingWindowTable {
                builder.setChildren(competingWindow, [unreadableCompetingWindowTable])
            }
        }
        builder.setRole(table, kAXTableRole as String)
        builder.setTempoTestHeader(table, base: 90_010, titles: columns)
        builder.setRole(countText, kAXStaticTextRole as String)
        if let competingCountWitness = self.unreadableCompetingCountWitness {
            builder.setRole(competingCountWitness, kAXStaticTextRole as String)
        }
        builder.setAttribute(countText, kAXDescriptionAttribute as String, countLabel)
        builder.setAttribute(countText, kAXValueAttribute as String, reportedCountText)
        var windowChildren = [table, countText]
        if let competingTable = self.unreadableCompetingTable { windowChildren.append(competingTable) }
        if let competingCountWitness = self.unreadableCompetingCountWitness {
            windowChildren.append(competingCountWitness)
        }
        builder.setChildren(window, windowChildren)
        renderCurrentRow()
    }

    /// Time counted in AX reads and poll sleeps, independent of the host's speed.
    func clock() -> TempoMapAX.Clock {
        TempoMapAX.Clock(
            now: { [self] in virtualNow },
            sleep: { [self] micros in virtualNow += TimeInterval(micros) / 1_000_000 }
        )
    }

    func runtime() -> AXLogicProElements.Runtime {
        builder.makeLogicRuntime(
            appElement: app,
            attributeValueHandler: { [self] element, attribute in
                if peerTimecodeDrift, let peerTimecode, CFEqual(element, peerTimecode),
                   attribute == kAXDescriptionAttribute as String,
                   postWriteAXRowsReads == 4 {
                    // The second pair disagrees and exhausts the forward deadline.
                    // A later rollback read would be stable at the external value.
                    virtualNow += 0.24
                    return .some("01:00:02:01.00" as NSString)
                }
                if attribute == "AXRows", CFEqual(element, table) {
                    if !writeElementIDs.isEmpty {
                        postWriteAXRowsReads += 1
                        if let slow = virtualSlowRead, slow.at == postWriteAXRowsReads {
                            virtualNow += slow.cost
                        } else {
                            virtualNow += virtualReadCost
                        }
                    } else {
                        virtualNow += virtualReadCost
                    }
                    if !writeElementIDs.isEmpty {
                        if postWriteAXRowsReads == postWriteAXRowsReadDelayAt,
                           postWriteAXRowsReadDelay > 0 {
                            virtualNow += postWriteAXRowsReadDelay
                        }
                    }
                    advancePendingRenderIfNeeded()
                    if duplicatePositionTempo != nil || peerTempo != nil || targetDriftPhase != nil {
                        inventoryPassesObserved += 1
                        inventoryPassesSinceLastAcceptedWrite += 1
                        if let remaining = duplicateInventoryPassesRemaining, remaining > 0 {
                            duplicateInventoryPassesRemaining = remaining - 1
                        }
                    }
                    if !witnessPairs.isEmpty {
                        let pair = witnessPairs[min(witnessPairIndex, witnessPairs.count - 1)]
                        witnessPairIndex += 1
                        let rows = pair.rowVisible ? activeRow.map { [$0] } ?? [] : []
                        return .some(rows as NSArray)
                    }
                }
                if attribute == (kAXValueAttribute as String), CFEqual(element, countText), !witnessPairs.isEmpty {
                    let pair = witnessPairs[min(witnessPairIndex, witnessPairs.count - 1)]
                    return .some(pair.reportedCountText as NSString)
                }
                if attribute == (kAXValueAttribute as String),
                   CFEqual(element, countText),
                   duplicatePositionTempo != nil || peerTempo != nil || targetDriftPhase != nil {
                    // A pass begins with the count, so this is where something changes between two passes.
                    prepareDuplicateForInventoryIfNeeded()
                    prepareTargetDriftForInventoryIfNeeded()
                    preparePeerDriftForInventoryIfNeeded()
                    let observedCount = duplicateVisible ? "2개의 이벤트" : reportedCountText
                    return .some(observedCount as NSString)
                }
                guard attribute == (kAXDescriptionAttribute as String),
                      staleTempoGroupIDs.contains(builder.elementID(element)) else {
                    return nil
                }
                staleDescriptionReads += 1
                // Handled nil: this is what a stale AXUIElement looks like after Logic re-renders.
                return .some(nil)
            },
            attributeValueResultHandler: { [self] element, attribute in
                guard attribute == "AXRows", CFEqual(element, table) else {
                    if let readFailureSite,
                       shouldFail(attribute: attribute, on: element, at: readFailureSite) {
                        return .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue))
                    }
                    if attribute == (kAXRoleAttribute as String),
                       let unreadableCompetingTable,
                       CFEqual(element, unreadableCompetingTable) {
                        return .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue))
                    }
                    if attribute == (kAXRoleAttribute as String),
                       let unreadableCompetingWindowTable,
                       CFEqual(element, unreadableCompetingWindowTable) {
                        return .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue))
                    }
                    if attribute == (kAXDescriptionAttribute as String),
                       let unreadableCompetingCountWitness,
                       CFEqual(element, unreadableCompetingCountWitness) {
                        return .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue))
                    }
                    return nil
                }
                if !writeElementIDs.isEmpty {
                    postWriteAXRowsResultReads += 1
                    if postWriteAXRowsResultReads == postWriteAXRowsReadFailureAt {
                        if postWriteAXRowsReadFailureDelay > 0 {
                            virtualNow += postWriteAXRowsReadFailureDelay
                        }
                        return .failure(
                            AXHelpers.AXStatusError(raw: AXError.invalidUIElement.rawValue)
                        )
                    }
                }
                if !axRowsReadFailures.isEmpty {
                    return .failure(AXHelpers.AXStatusError(raw: axRowsReadFailures.removeFirst()))
                }
                if renderPending, !postWriteAXRowsReadFailures.isEmpty {
                    return .failure(AXHelpers.AXStatusError(raw: postWriteAXRowsReadFailures.removeFirst()))
                }
                return nil
            },
            childrenResultHandler: { [self] element in
                guard let readFailureSite else { return nil }
                // The table census must see the table but need not descend into its row. That
                // lets the test target the later, row-authorizing children/role read rather than
                // having the recursive table census encounter the same synthetic fault first.
                if CFEqual(element, table) { return .success([]) }
                if shouldFailChildren(of: element, at: readFailureSite) {
                    if replaceOnSecondPass {
                        rowSamples += 1
                        guard replacedSamples.contains(rowSamples) else { return nil }
                        return .failure(.init(raw: AXError.invalidUIElement.rawValue))
                    }
                    return .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue))
                }
                return nil
            },
            setAttributeHandler: { [self] _, _, _ in
                groupWrites += 1
                return false
            },
            performActionHandler: nil,
            performActionResultHandler: { [self] element, action in
                unitActions.append(action)
                let magnitude: Double
                if digitMode, let offset = digits.firstIndex(where: { CFEqual($0, element) }) {
                    let distance = digits.count - 1 - offset
                    magnitude = [0.001, 0.01, 0.1, 1.0, 10.0, 10.0, 10.0][distance]
                } else {
                    guard let unitsSlider, CFEqual(element, unitsSlider) else {
                        return .failure(.init(raw: AXError.invalidUIElement.rawValue))
                    }
                    magnitude = 1
                }
                guard action == kAXIncrementAction as String || action == kAXDecrementAction as String
                else { return .failure(.init(raw: AXError.invalidUIElement.rawValue)) }
                writeElementIDs.append(builder.elementID(element))
                if rejectWrites { return .failure(.init(raw: AXError.actionUnsupported.rawValue)) }
                let decreasingWrite = action == kAXDecrementAction as String
                let step = stepIndex < steps.count ? steps[stepIndex] : .toward
                stepIndex += 1
                switch step {
                case .invalidSlider:
                    renderCurrentRow()
                    return .failure(.init(raw: AXError.invalidUIElement.rawValue))
                case .toward, .lostReply:
                    currentTempo += decreasingWrite ? -magnitude : magnitude
                    if digitMode { currentTempo = (currentTempo * 10_000).rounded() / 10_000 }
                case .stuck:
                    break
                case .away:
                    currentTempo += !decreasingWrite ? -1 : 1
                case .largeAway:
                    currentTempo += !decreasingWrite ? -2 : 2
                case .crossing:
                    currentTempo += decreasingWrite ? -3 : 3
                }
                acceptedWriteCount += 1
                if acceptedWriteCount == cancelAfterAcceptedWriteCount {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                inventoryPassesSinceLastAcceptedWrite = 0
                scheduleCurrentRowRender()
                if decreasingWrite, decreasingWriteDelay > 0 {
                    virtualNow += decreasingWriteDelay
                }
                if loseAcknowledgement || step == .lostReply { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
                return .success(())
            }
        )
    }

    fileprivate func renderCurrentRow() {
        if let activeTempoGroup {
            staleTempoGroupIDs.insert(builder.elementID(activeTempoGroup))
        }
        let base = 91_000 + generation * 10
        generation += 1
        let row = builder.element(base)
        let positionCell = builder.element(base + 1)
        let tempoCell = builder.element(base + 2)
        let smpteCell = builder.element(base + 3)
        let positionGroup = builder.element(base + 4)
        let tempoGroup = builder.element(base + 5)
        let smpteGroup = builder.element(base + 6)

        builder.setRole(row, kAXRowRole as String)
        for cell in [positionCell, tempoCell, smpteCell] {
            builder.setRole(cell, kAXCellRole as String)
        }
        for group in [positionGroup, tempoGroup, smpteGroup] {
            builder.setRole(group, kAXGroupRole as String)
        }
        builder.setAttribute(positionGroup, kAXDescriptionAttribute as String, "1 1 1 1 ")
        builder.setAttribute(tempoGroup, kAXDescriptionAttribute as String, String(format: "%.4f", currentTempo))
        builder.setAttribute(smpteGroup, kAXDescriptionAttribute as String, "01:00:00:00.00")
        builder.setChildren(positionCell, [positionGroup])
        let layout = digitMode ? Array(0..<(String(Int(currentTempo)).count + 4)) : segments
        let available = dropControlsAfterStep && acceptedWriteCount > 0 ? [] : layout
        let controls = available.enumerated().map { offset, segment in
            let slider = builder.element(901_000 + generation * 10 + offset)
            builder.setRole(slider, kAXSliderRole as String)
            builder.setAttribute(slider, kAXDescriptionAttribute as String, segmentFormat.replacingOccurrences(of: "%ld", with: String(segment)))
            return slider
        }
        digits = controls
        unitsSlider = controls.indices.contains(3) ? controls[3] : nil
        builder.setChildren(tempoGroup, controls)
        builder.setChildren(tempoCell, [tempoGroup])
        builder.setChildren(smpteCell, [smpteGroup])
        builder.setChildren(row, [positionCell, tempoCell, smpteCell])
        var rows = [row]
        if duplicateVisible, let duplicatePositionTempo {
            let duplicateBase = base + 100_000
            let duplicateRow = builder.element(duplicateBase)
            let duplicatePositionCell = builder.element(duplicateBase + 1)
            let duplicateTempoCell = builder.element(duplicateBase + 2)
            let duplicateSMPTECell = builder.element(duplicateBase + 3)
            let duplicatePositionGroup = builder.element(duplicateBase + 4)
            let duplicateTempoGroup = builder.element(duplicateBase + 5)
            let duplicateSMPTEGroup = builder.element(duplicateBase + 6)

            builder.setRole(duplicateRow, kAXRowRole as String)
            for cell in [duplicatePositionCell, duplicateTempoCell, duplicateSMPTECell] {
                builder.setRole(cell, kAXCellRole as String)
            }
            for group in [duplicatePositionGroup, duplicateTempoGroup, duplicateSMPTEGroup] {
                builder.setRole(group, kAXGroupRole as String)
            }
            builder.setAttribute(
                duplicatePositionGroup,
                kAXDescriptionAttribute as String,
                "1 1 1 1 "
            )
            builder.setAttribute(
                duplicateTempoGroup,
                kAXDescriptionAttribute as String,
                String(format: "%.4f", duplicatePositionTempo)
            )
            builder.setAttribute(
                duplicateSMPTEGroup,
                kAXDescriptionAttribute as String,
                "01:00:00:00.00"
            )
            builder.setChildren(duplicatePositionCell, [duplicatePositionGroup])
            builder.setChildren(duplicateTempoCell, [duplicateTempoGroup])
            builder.setChildren(duplicateSMPTECell, [duplicateSMPTEGroup])
            builder.setChildren(
                duplicateRow,
                [duplicatePositionCell, duplicateTempoCell, duplicateSMPTECell]
            )
            rows.append(duplicateRow)
        }
        if let peerTempo {
            let peerBase = base + 200_000
            let peerRow = builder.element(peerBase)
            let peerPositionCell = builder.element(peerBase + 1)
            let peerTempoCell = builder.element(peerBase + 2)
            let peerSMPTECell = builder.element(peerBase + 3)
            let peerPositionGroup = builder.element(peerBase + 4)
            let peerTempoGroup = builder.element(peerBase + 5)
            let peerSMPTEGroup = builder.element(peerBase + 6)

            builder.setRole(peerRow, kAXRowRole as String)
            for cell in [peerPositionCell, peerTempoCell, peerSMPTECell] {
                builder.setRole(cell, kAXCellRole as String)
            }
            for group in [peerPositionGroup, peerTempoGroup, peerSMPTEGroup] {
                builder.setRole(group, kAXGroupRole as String)
            }
            builder.setAttribute(
                peerPositionGroup,
                kAXDescriptionAttribute as String,
                "2 1 1 1 "
            )
            builder.setAttribute(
                peerTempoGroup,
                kAXDescriptionAttribute as String,
                String(format: "%.4f", peerTempo)
            )
            peerTimecode = peerSMPTEGroup
            builder.setAttribute(
                peerSMPTEGroup,
                kAXDescriptionAttribute as String,
                "01:00:02:00.00"
            )
            builder.setChildren(peerPositionCell, [peerPositionGroup])
            builder.setChildren(peerTempoCell, [peerTempoGroup])
            builder.setChildren(peerSMPTECell, [peerSMPTEGroup])
            builder.setChildren(
                peerRow,
                [peerPositionCell, peerTempoCell, peerSMPTECell]
            )
            rows.append(peerRow)
        }
        builder.setChildren(table, rows)
        builder.setAttribute(table, "AXRows", rows)
        activeRow = row
        activeTempoCell = tempoCell
        activeTempoGroup = tempoGroup
    }

    private func prepareDuplicateForInventoryIfNeeded() {
        if duplicateVisible, duplicateInventoryPassesRemaining == 0 {
            duplicateVisible = false
            renderCurrentRow()
        }
        guard duplicatePositionTempo != nil, !duplicateWasInjected, !duplicateVisible else {
            return
        }

        let shouldInject: Bool
        switch duplicateInjectionPhase {
        case .initial:
            shouldInject = false
        case .beforeFirstFreshWrite:
            shouldInject = acceptedWriteCount == 0 && inventoryPassesObserved >= 2
        case .firstSettle:
            shouldInject = acceptedWriteCount == 1
                && inventoryPassesSinceLastAcceptedWrite == 0
        case .rollbackEntryAfterRejectedSecondStep:
            shouldInject = writeElementIDs.count == 2 && acceptedWriteCount == 1
        }
        guard shouldInject else { return }

        duplicateWasInjected = true
        duplicateVisible = true
        duplicateInventoryPassesRemaining = 2
        renderCurrentRow()
    }

    private func preparePeerDriftForInventoryIfNeeded() {
        guard !peerDriftInjected, let peerDriftPhase, let peerTempo else { return }

        let shouldDrift: Bool
        switch peerDriftPhase {
        case .beforeFirstFreshWrite:
            shouldDrift = acceptedWriteCount == 0 && inventoryPassesObserved >= 2
        case .firstSettle:
            shouldDrift = acceptedWriteCount == 1
                && inventoryPassesSinceLastAcceptedWrite == 0
        case .rollbackEntryAfterRejectedSecondStep:
            shouldDrift = writeElementIDs.count == 2 && acceptedWriteCount == 1
        }
        guard shouldDrift else { return }

        peerDriftInjected = true
        self.peerTempo = peerTempo + 7
        renderCurrentRow()
    }

    private func prepareTargetDriftForInventoryIfNeeded() {
        guard !targetDriftInjected, let targetDriftPhase else { return }

        let shouldDrift: Bool
        switch targetDriftPhase {
        case .betweenInitialPasses:
            shouldDrift = acceptedWriteCount == 0 && inventoryPassesObserved == 1
        case .beforeFirstFreshWrite:
            shouldDrift = acceptedWriteCount == 0 && inventoryPassesObserved >= 2
        case .beforeSecondFreshWrite:
            shouldDrift = acceptedWriteCount == 1
                && inventoryPassesSinceLastAcceptedWrite >= 4
        case .firstSettleAfterFirstAcceptedWrite:
            shouldDrift = acceptedWriteCount == 1
                && inventoryPassesSinceLastAcceptedWrite == 0
        case .rollbackEntryAfterRejectedSecondStep:
            shouldDrift = writeElementIDs.count == 2 && acceptedWriteCount == 1
        case .rollbackSettleAfterThirdAcceptedWrite:
            shouldDrift = acceptedWriteCount == 3
                && inventoryPassesSinceLastAcceptedWrite >= 4
        }
        guard shouldDrift else { return }

        targetDriftInjected = true
        currentTempo += 1
        renderCurrentRow()
    }

    private func shouldFail(
        attribute: String,
        on element: AXUIElement,
        at site: ReadFailureSite
    ) -> Bool {
        switch site {
        case .rowChildren:
            return false
        case .tempoCellRole:
            return attribute == (kAXRoleAttribute as String) && activeTempoCell.map { CFEqual(element, $0) } == true
        case .tempoCellChildren:
            return false
        case .tempoDescription:
            return attribute == (kAXDescriptionAttribute as String) && activeTempoGroup.map { CFEqual(element, $0) } == true
        case .itemCountValue:
            return attribute == (kAXValueAttribute as String) && CFEqual(element, countText)
        }
    }

    private func shouldFailChildren(of element: AXUIElement, at site: ReadFailureSite) -> Bool {
        switch site {
        case .rowChildren:
            activeRow.map { CFEqual(element, $0) } == true
        case .tempoCellChildren:
            activeTempoCell.map { CFEqual(element, $0) } == true
        case .tempoCellRole, .tempoDescription, .itemCountValue:
            false
        }
    }

    private func scheduleCurrentRowRender() {
        pendingRenderAXRowsReads = postWriteRenderDelayAXRowsReads
        renderPending = true
    }

    private func advancePendingRenderIfNeeded() {
        guard renderPending else { return }
        guard pendingRenderAXRowsReads == 0 else {
            pendingRenderAXRowsReads -= 1
            return
        }
        renderPending = false
        renderCurrentRow()
    }
}

extension TempoMapAXTests {
    /// Logic's measured unit slider steps were visible in the first read pair (docs/observations/
    /// 2026-12-12-tempo-list-control-readback.json); no late render after corroborated unchanged
    /// reads was ever measured. Such a render reads exactly like a stuck action followed by an
    /// external one-BPM edit, so an intermediate step that appears late must stop the walk.
    @Test(
        "a render that arrives before the old value is corroborated twice keeps the walk going",
        arguments: [1, 2, 3], [(118.0, 121.0), (60.0, 58.0)]
    )
    func earlyRenderConverges(delay: Int, walk: (start: Double, target: Double)) {
        let fixture = TempoListFixture(tempo: walk.start, postWriteRenderDelayAXRowsReads: delay)
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: walk.target, in: fixture.window, localeIdentifier: "ko-KR", clock: fixture.clock(), runtime: fixture.runtime()
        )
        let writes = Int(abs(walk.target - walk.start))
        #expect(outcome == .converged(initial: walk.start, observed: walk.target, writes: writes))
        #expect(fixture.unitActions.count == writes)
    }

    @Test(
        "a late intermediate render reads like a stuck write plus an external edit, so the walk stops without an inverse",
        arguments: [4, 5, 6, 7, 8], [(118.0, 121.0), (60.0, 58.0)]
    )
    func lateIntermediateRenderStopsWithoutInverse(delay: Int, walk: (start: Double, target: Double)) {
        let fixture = TempoListFixture(tempo: walk.start, postWriteRenderDelayAXRowsReads: delay)
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: walk.target, in: fixture.window, localeIdentifier: "ko-KR", clock: fixture.clock(), runtime: fixture.runtime()
        )
        let step: Double = walk.target > walk.start ? 1 : -1
        #expect(outcome == .unresolved(
            failure: .unattributedChange(previous: walk.start, observed: walk.start + step, target: walk.target),
            forward: .init(attempts: 1, acceptedWrites: 1, finalObserved: walk.start + step)
        ))
        #expect(fixture.unitActions.count == 1)
        #expect(fixture.currentTempo == walk.start + step)
    }

    @Test("a late render that completes the walk converges", arguments: 1...8, [(118.0, 119.0), (60.0, 59.0)])
    func lateFinalRenderConverges(delay: Int, walk: (start: Double, target: Double)) {
        let fixture = TempoListFixture(tempo: walk.start, postWriteRenderDelayAXRowsReads: delay)
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: walk.target, in: fixture.window, localeIdentifier: "ko-KR", clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(outcome == .converged(initial: walk.start, observed: walk.target, writes: 1))
        #expect(fixture.unitActions.count == 1)
    }

    @Test("a late external one-BPM change is never taken as the write and never inverted",
          arguments: [(60.0, 61.0), (60.0, 62.0), (200.0, 199.0)])
    func lateExternalChangeIsNotOurs(walk: (start: Double, target: Double)) {
        let fixture = TempoListFixture(
            tempo: walk.start, steps: [.stuck, .toward, .toward], targetDriftPhase: .beforeSecondFreshWrite
        )
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: walk.target, in: fixture.window, localeIdentifier: "ko-KR", clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(fixture.unitActions.count == 1)
        #expect(fixture.currentTempo == walk.start + 1)
        if case .converged = outcome { #expect(walk.target == walk.start + 1) }
        if case .refused = outcome { Issue.record("no inverse may follow an external change: \(outcome)") }
    }

    @Test("an external edit landing with a late render stops the walk without an inverse",
          arguments: [4, 6, 8], [(118.0, 121.0), (60.0, 63.0)])
    func externalEditWithLateRenderStops(delay: Int, walk: (start: Double, target: Double)) {
        let fixture = TempoListFixture(
            tempo: walk.start, postWriteRenderDelayAXRowsReads: delay, targetDriftPhase: .beforeSecondFreshWrite
        )
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: walk.target, in: fixture.window, localeIdentifier: "ko-KR", clock: fixture.clock(), runtime: fixture.runtime()
        )
        guard case .unresolved = outcome else {
            Issue.record("expected unresolved, got \(outcome)")
            return
        }
        #expect(fixture.unitActions.count == 1)
        #expect(fixture.currentTempo == walk.start + 2)
    }

    @Test("a corroborating read that starts before the deadline converges even if it ends after it")
    func corroborationStartedBeforeDeadlineConverges() {
        let fixture = TempoListFixture(tempo: 118)
        // Post-write read 4 is the second pass of the corroborating read; it outlasts the bound.
        fixture.virtualSlowRead = (at: 4, cost: 1.0)
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 119, in: fixture.window, localeIdentifier: "ko-KR",
            convergenceDeadlineOverride: 0.5, clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(outcome == .converged(initial: 118, observed: 119, writes: 1))
        #expect(fixture.unitActions.count == 1)
    }

    @Test("a render that never arrives within the counted deadline is unresolved, not reported as reached")
    func countedDeadlineExpires() {
        let fixture = TempoListFixture(tempo: 60, postWriteRenderDelayAXRowsReads: 1000)
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 59, in: fixture.window, localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let failure = TempoMapAX.WriteFailure.deadlineExceeded(observed: 60, target: 59)
        #expect(outcome == .unresolved(
            failure: failure,
            forward: .init(attempts: 1, acceptedWrites: 1, finalObserved: 60)
        ))
        #expect(failure.description.contains("before 59.0 was confirmed"))
        #expect(fixture.unitActions.count == 1)
    }
}

extension TempoMapAXTests {
    private func request(_ fixture: TempoListFixture) throws -> TempoMapAX.Edit {
        let rows = try TempoMapAX.read(in: fixture.window, localeIdentifier: "ko-KR", runtime: fixture.runtime()).events
        return .init(path: "/tmp/Tempo.logicx", generation: "test", position: rows[0].position, events: rows, bpm: 119, confirmed: true)
    }

    @Test(arguments: [1, 2])
    func eventReceiptIsItsOwnBoundInverse(count: Int) throws {
        let fixture = TempoListFixture(tempo: 120, reportedCountText: "\(count)개의 이벤트",
            postWriteRenderDelayAXRowsReads: 2, peerTempo: count == 2 ? 115 : nil)
        let edit = try request(fixture)
        func apply(_ request: TempoMapAX.Edit) throws -> ChannelResult {
            try TempoMapAX.apply(request, in: fixture.window, runtime: fixture.runtime(),
                localeIdentifier: "ko-KR", clock: fixture.clock(), clean: { true })
        }
        let result = try apply(edit)
        #expect(result.isSuccess)
        #expect(fixture.currentTempo == 119)
        #expect(throws: TempoMapAX.ReadRefusal.eventContentChanged) { _ = try apply(edit) }
        struct Receipt: Decodable { let inverse: TempoMapAX.Edit }
        let receipt = try JSONDecoder().decode(Receipt.self, from: Data(result.message.utf8))
        let restored = try apply(receipt.inverse)
        #expect(restored.isSuccess)
        #expect(try request(fixture).events == edit.events)
        #expect(fixture.unitActions.count == 2)
    }

    @Test(arguments: [2, 3])
    func lostCustodyDistinguishesBeforeAndAfterAction(check: Int) throws {
        let fixture = TempoListFixture(tempo: 120)
        var calls = 0
        let result = try TempoMapAX.apply(request(fixture), in: fixture.window, runtime: fixture.runtime(),
            localeIdentifier: "ko-KR", clock: fixture.clock(), clean: { calls += 1; return calls < check })
        #expect(!result.isSuccess)
        let body = try #require(JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
        let bodyWriteAttempted = try #require(body["write_attempted"] as? Bool)
        #expect((check == 3) ? bodyWriteAttempted : !bodyWriteAttempted)
        let bodySafeToRetry = try #require(body["safe_to_retry"] as? Bool)
        #expect(!bodySafeToRetry)
        #expect(fixture.unitActions.count == check - 2)
    }

    @Test(arguments: [true, false])
    func cancellationRequiresCustodyForCompensation(held: Bool) async throws {
        let fixture = TempoListFixture(tempo: 120, cancelAfterAcceptedWriteCount: 1)
        let edit = try request(fixture)
        let result = try await Task {
            try TempoMapAX.apply(edit, in: fixture.window, runtime: fixture.runtime(),
                localeIdentifier: "ko-KR", clock: fixture.clock(), clean: { held || fixture.unitActions.isEmpty })
        }.value
        let body = try #require(JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
        #expect(!result.isSuccess)
        let bodyWriteAttempted = try #require(body["write_attempted"] as? Bool)
        #expect(bodyWriteAttempted)
        #expect(body["rollback"] as? String == (held ? "restored" : "failed"))
        #expect(fixture.currentTempo == (held ? 120 : 119))
    }

    @Test(arguments: ["rejection", "overshoot", "lost-reply", "timeout", "peer"])
    func attemptedEventFailureNeverAuthorizesRetry(mode: String) throws {
        let step: TempoListFixture.Step
        switch mode {
        case "rejection": step = .invalidSlider
        case "overshoot": step = .crossing
        case "lost-reply": step = .lostReply
        case "timeout": step = .stuck
        default: step = .toward
        }
        let fixture = TempoListFixture(tempo: 120, reportedCountText: "2개의 이벤트", steps: [step],
            peerTempo: 115, peerDriftPhase: mode == "peer" ? .firstSettle : nil)
        let result = try TempoMapAX.apply(request(fixture), in: fixture.window, runtime: fixture.runtime(),
            localeIdentifier: "ko-KR", clock: fixture.clock(), clean: { true })
        let body = try #require(JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
        #expect(!result.isSuccess)
        let bodyWriteAttempted = try #require(body["write_attempted"] as? Bool)
        #expect(bodyWriteAttempted)
        let bodySafeToRetry = try #require(body["safe_to_retry"] as? Bool)
        #expect(!bodySafeToRetry)
        #expect(body["rollback"] as? String != "restored")
        #expect(body["inverse"] == nil)
        #expect(fixture.unitActions.count == 1)
    }

    @Test func duplicatePeersRefuse() throws {
        let fixture = TempoListFixture(tempo: 120, reportedCountText: "2개의 이벤트", peerTempo: 115)
        let edit = try request(fixture)

        #expect(TempoMapAX.Edit(path: edit.path, generation: edit.generation, position: edit.position, events: edit.events + [edit.events[1]],
                                bpm: 119, confirmed: true).index == nil)
    }

    @Test(arguments: [(97.0, 117.1), (120.0, 141.123), (5.0, 25.0), (970.0, 990.0), (99.999, 100.0), (120.0004, 97.1234)])
    func digitWalkAndInverse(pair: (Double, Double)) throws {
        let fixture = TempoListFixture(tempo: pair.0, reportedCountText: "2개의 이벤트", peerTempo: 115, digitMode: true)
        let base = try request(fixture)
        let edit = TempoMapAX.Edit(path: base.path, generation: base.generation, position: base.position, events: base.events,
                                   bpm: pair.1, confirmed: true)
        func apply(_ edit: TempoMapAX.Edit) throws -> ChannelResult {
            try TempoMapAX.apply(edit, in: fixture.window, runtime: fixture.runtime(),
                localeIdentifier: "ko-KR", clock: fixture.clock(), clean: { true })
        }
        let result = try apply(edit)
        #expect(result.isSuccess)
        #expect(fixture.currentTempo == pair.1)
        if pair.1 == 117.1 { #expect(fixture.unitActions.count == 3) }
        struct Receipt: Decodable { let inverse: TempoMapAX.Edit }
        let receipt = try JSONDecoder().decode(Receipt.self, from: Data(result.message.utf8))
        let restored = try apply(receipt.inverse)
        #expect(restored.isSuccess)
        #expect(try request(fixture).events == base.events)
    }

    @Test(arguments: ["third_rejected", "custody", "final"])
    func allConfirmedDigitsAreCompensated(mode: String) throws {
        let fixture = TempoListFixture(tempo: 120, steps: mode == "third_rejected" ? [.toward, .toward, .invalidSlider] : [],
                                       digitMode: true)
        let base = try request(fixture)
        let edit = TempoMapAX.Edit(path: base.path, generation: base.generation, position: base.position, events: base.events, bpm: 140.1, confirmed: true)
        var checks = 0
        let result = try TempoMapAX.apply(edit, in: fixture.window, runtime: fixture.runtime(),
            localeIdentifier: "ko-KR", clock: fixture.clock(), clean: {
                checks += 1
                return checks != (mode == "custody" ? 4 : mode == "final" ? 5 : -1)
            })
        let body = try #require(JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
        #expect(!result.isSuccess)
        #expect(body["rollback"] as? String == "restored")
        #expect(fixture.unitActions.count >= 4)
        #expect(fixture.currentTempo == 120)
    }

    @Test(arguments: [4.0, 120.0001, 120.0, 991.0])
    func reportsReachableValuesWithoutWriting(target: Double) throws {
        let fixture = TempoListFixture(tempo: 120)
        let base = try request(fixture)
        let edit = TempoMapAX.Edit(path: base.path, generation: base.generation, position: base.position, events: base.events, bpm: target, confirmed: true)
        let result = try TempoMapAX.apply(edit, in: fixture.window, runtime: fixture.runtime(),
            localeIdentifier: "ko-KR", clock: fixture.clock(), clean: { true })
        let body = try #require(JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
        #expect((target == 120) ? result.isSuccess : !result.isSuccess)
        if target != 120 {
            let expected: [Double] = target < 5 ? [5] : target > 990 ? [990] : [120, 120.001]
            #expect(body["reachable_neighbors"] as? [Double] == expected)
        }
        #expect(fixture.unitActions.isEmpty)
    }
}

extension TempoMapAXTests {
    @Test(arguments: ["external", "delayed"])
    func lateFinalChangeCannotAuthorizeAnInverse(mode: String) throws {
        let fixture = TempoListFixture(tempo: 120, steps: mode == "external" ? [.stuck] : [.toward],
            postWriteRenderDelayAXRowsReads: mode == "external" ? 0 : 4,
            targetDriftPhase: mode == "external" ? .beforeSecondFreshWrite : nil)
        let base = try request(fixture)
        let edit = TempoMapAX.Edit(path: base.path, generation: base.generation, position: base.position,
                                   events: base.events, bpm: 121, confirmed: true)
        var calls = 0
        let result = try TempoMapAX.apply(edit, in: fixture.window, runtime: fixture.runtime(),
            localeIdentifier: "ko-KR", clock: fixture.clock(), clean: { calls += 1; return calls != 3 })
        let body = try #require(sharedJSONObject(result.message))
        #expect(!result.isSuccess)
        #expect(body["inverse"] == nil)
        #expect(body["rollback"] as? String == "unresolved")
        #expect(fixture.currentTempo == 121)
        #expect(fixture.unitActions.count == 1)
    }

    @Test func matchingDuplicateInventoryRefusesAtWriter() throws {
        let fixture = TempoListFixture(tempo: 120, reportedCountText: "2개의 이벤트", duplicatePositionTempo: 115)
        let edit = try request(fixture)
        #expect(edit.events.count == 2)
        #expect(edit.events[0].position == edit.events[1].position)
        #expect(throws: TempoMapAX.ReadRefusal.eventContentChanged) {
            _ = try TempoMapAX.apply(edit, in: fixture.window, runtime: fixture.runtime(),
                localeIdentifier: "ko-KR", clock: fixture.clock(), clean: { true })
        }
        #expect(fixture.unitActions.isEmpty)
    }

    @Test(arguments: ["deadline", "distance", "admission"])
    func noDispatchOnBudgetRefusal(mode: String) throws {
        let fixture = TempoListFixture(tempo: 120)
        let base = try request(fixture)
        let edit = TempoMapAX.Edit(path: base.path, generation: base.generation, position: base.position,
                                   events: base.events, bpm: mode == "distance" ? 990 : 119, confirmed: true)
        let context = OperationTraceContext(admitPhysicalEffect: { mode != "admission" })
        let result = try OperationTraceContext.$current.withValue(context) {
            var checks = 0
            return try TempoMapAX.apply(edit, in: fixture.window, runtime: fixture.runtime(),
                localeIdentifier: "ko-KR", clock: fixture.clock(), clean: {
                    checks += 1
                    if checks == 2 {
                        if mode == "deadline" { fixture.clock().sleep(3_000_001) }
                    }
                    return true
                })
        }
        let body = try #require(sharedJSONObject(result.message))
        #expect(!result.isSuccess)
        let bodyWriteAttempted = try #require(body["write_attempted"] as? Bool)
        #expect(!bodyWriteAttempted)
        #expect(fixture.unitActions.isEmpty)
    }

    /// The row is another element and shows the same event: it is written once, on its new slider (#2074).
    @Test func aRowReplacedUnderThePermissionIsWrittenOnItsNewSlider() throws {
        let fixture = TempoListFixture(tempo: 120)
        let base = try request(fixture)
        var checks = 0
        let result = try TempoMapAX.apply(base, in: fixture.window, runtime: fixture.runtime(),
            localeIdentifier: "ko-KR", clock: fixture.clock(), clean: {
                checks += 1
                if checks == 2 { fixture.renderCurrentRow() }
                return true
            })
        #expect(result.isSuccess, "\(result.message)")
        #expect(fixture.unitActions.count == 1)
        #expect(fixture.currentTempo == 119)
    }

    @Test func independentMapMustMatchTheReceipt() throws {
        let oracle = try #require(SemanticOracleTable.byOperationID[.projectSetTempoEvent])
        let fixture = try #require(SemanticOracleFixtures.byOperationID[.projectSetTempoEvent])
        let acceptedEmptyReadback = try #require(oracle.evaluate(responseData: fixture.responseData, readbackData: Data("{}".utf8)))
        #expect(!acceptedEmptyReadback)
        let drift = fixture.readback.replacingOccurrences(of: "\"tempo\":120", with: "\"tempo\":117")
        let acceptedDrift = try #require(oracle.evaluate(responseData: fixture.responseData, readbackData: Data(drift.utf8)))
        #expect(!acceptedDrift)
    }
}

extension TempoMapAXTests {
    @Test func fullRangeRoundTripUsesBoundedWalks() throws {
        let fixture = TempoListFixture(tempo: 5, reportedCountText: "2개의 이벤트", peerTempo: 115, digitMode: true)
        let original = try request(fixture)
        struct Receipt: Decodable { let inverse: TempoMapAX.Edit }
        var inverses: [TempoMapAX.Edit] = []
        func apply(_ edit: TempoMapAX.Edit) throws -> TempoMapAX.Edit {
            let result = try TempoMapAX.apply(edit, in: fixture.window, runtime: fixture.runtime(),
                localeIdentifier: "ko-KR", clock: fixture.clock(), clean: { true })
            #expect(result.isSuccess)
            #expect(fixture.currentTempo == edit.bpm)
            return try JSONDecoder().decode(Receipt.self, from: Data(result.message.utf8)).inverse
        }
        let overBudget = TempoMapAX.Edit(path: original.path, generation: original.generation,
            position: original.position, events: original.events, bpm: 990, confirmed: true)
        let refused = try TempoMapAX.apply(overBudget, in: fixture.window, runtime: fixture.runtime(),
            localeIdentifier: "ko-KR", clock: fixture.clock(), clean: { true })
        #expect(!refused.isSuccess)
        #expect(fixture.unitActions.isEmpty)
        for goal in [105.0, 205, 305, 405, 505, 605, 705, 805, 905, 990] {
            let base = try request(fixture)
            let edit = TempoMapAX.Edit(path: base.path, generation: base.generation, position: base.position,
                                       events: base.events, bpm: goal, confirmed: true)
            inverses.append(try apply(edit))
        }
        #expect(fixture.currentTempo == 990)
        for inverse in inverses.reversed() { _ = try apply(inverse) }
        #expect(try request(fixture).events == original.events)
    }
}

/// How Logic can treat the row elements of the open list (#2074).
enum RowLife: CaseIterable {
    /// Any read of something outside the rows makes them invalid.
    case diesAtAnyOtherRead
    /// Every AXRows gives new rows, the ones before are invalid.
    case diesAtTheNextRows
    /// The rows are there and never give their cells.
    case neverGivesCells
}

private extension TempoListFixture {
    /// `runtime()`, with rows that live as `life` says. `cells`: whether the table answers by column and row.
    func runtime(_ life: RowLife, cells: Bool = true) -> AXLogicProElements.Runtime {
        let base = runtime()
        let ax = base.ax
        let invalid = AXHelpers.AXStatusError(raw: AXError.invalidUIElement.rawValue)
        @Sendable func number(_ element: AXUIElement) -> Int {
            var pid: pid_t = 0
            return AXUIElementGetPid(element, &pid) == .success ? Int(pid) - 1000 : -1
        }
        /// Which rendering of the rows an element belongs to; nil outside the rows.
        @Sendable func rendering(_ element: AXUIElement) -> Int? {
            let id = number(element)
            for start in [91_000, 191_000, 291_000] where (start..<start + 9_000).contains(id) { return (id - start) / 10 }
            return id >= 901_000 ? (id - 901_000) / 10 - 1 : nil
        }
        @Sendable func read<T>(_ element: AXUIElement, _ name: String, _ body: () -> Result<T, AXHelpers.AXStatusError>)
            -> Result<T, AXHelpers.AXStatusError> {
            if let own = rendering(element) {
                if own != generation - 1 || rowsAreGone { return .failure(invalid) }
                if life == .neverGivesCells, name == kAXChildrenAttribute as String, number(element) % 10 == 0, number(element) < 900_000 { return .failure(invalid) }
                return body()
            }
            if name == "AXRows" {
                if life != .neverGivesCells { renderCurrentRow() }
                rowsAreGone = false
            } else if life == .diesAtAnyOtherRead {
                rowsAreGone = true
            }
            return body()
        }
        return AXLogicProElements.Runtime(
            logicProPID: base.logicProPID,
            ax: AXHelpers.Runtime(
                axApp: ax.axApp,
                attributeValue: { element, name in
                    (try? read(element, name) { .success(ax.attributeValue(element, name)) }.get()) ?? nil
                },
                setAttributeValue: ax.setAttributeValue,
                children: { element in
                    (try? read(element, kAXChildrenAttribute as String) { AXHelpers.childrenResult(element, runtime: ax) }.get()) ?? []
                },
                performAction: ax.performAction,
                childCount: ax.childCount,
                childrenResult: { element in
                    read(element, kAXChildrenAttribute as String) { AXHelpers.childrenResult(element, runtime: ax) }
                },
                attributeValueResult: { element, name in
                    read(element, name) { ax.attributeValueResult!(element, name) }
                },
                performActionResult: { [self] element, action in
                    if let own = rendering(element), own != generation - 1 || rowsAreGone { return .failure(invalid) }
                    return ax.performActionResult!(element, action)
                },
                tableCell: { [self] _, column, row in
                    guard cells, life == .neverGivesCells else { return .success(nil) }
                    return .success(builder.element(91_000 + (generation - 1) * 10 + (row == 0 ? 0 : 200_000) + 1 + column))
                }
            ),
            executeAppleScript: base.executeAppleScript
        )
    }
}

@Suite struct TempoListRowLifeTests {
    @Test(arguments: RowLife.allCases)
    func theListIsRead(life: RowLife) throws {
        let fixture = TempoListFixture(tempo: 110, reportedCountText: "2개의 이벤트", peerTempo: 115, digitMode: true)
        let read = try TempoMapAX.read(in: fixture.window, localeIdentifier: "ko-KR", runtime: fixture.runtime(life))
        #expect(read.events.map(\.tempo) == [110, 115])
    }

    @Test(arguments: RowLife.allCases)
    func setTempoFindsTheEventAndItsDigits(life: RowLife) throws {
        let fixture = TempoListFixture(tempo: 110, digitMode: true)
        let runtime = fixture.runtime(life)
        let list = try TempoMapAX.openOnlyEvent(runtime: runtime)
        #expect(list.tempo() == 110)
        let tenth = try #require(list.decimal(1))
        #expect(tenth.tempo == 110)
        guard case .success = AXHelpers.performActionResult(tenth.element, kAXIncrementAction as String, runtime: runtime.ax) else {
            Issue.record("the digit was gone when it was moved")
            return
        }
        #expect(list.tempo() == 110.1)
    }

    @Test(arguments: RowLife.allCases)
    func anEventIsWrittenAndWrittenBack(life: RowLife) throws {
        let fixture = TempoListFixture(tempo: 110, reportedCountText: "2개의 이벤트", peerTempo: 115, digitMode: true)
        let runtime = fixture.runtime(life)
        for (bpm, steps) in [(111.1, 2), (110.0, 4)] {
            let events = try TempoMapAX.read(in: fixture.window, localeIdentifier: "ko-KR", runtime: runtime).events
            let edit = TempoMapAX.Edit(path: "/tmp/Tempo.logicx", generation: "test", position: events[0].position,
                                       events: events, bpm: bpm, confirmed: true)
            let result = try TempoMapAX.apply(edit, in: fixture.window, runtime: runtime, localeIdentifier: "ko-KR",
                                              clock: fixture.clock(), clean: { true })
            #expect(result.isSuccess, "\(result.message)")
            #expect(fixture.currentTempo == bpm)
            #expect(fixture.unitActions.count == steps)
        }
    }

    /// Any failed reading of the open list is repeated on that list, not only one that lost its rows.
    @Test func anOpenListStillBeingBuiltIsReadAgain() throws {
        let fixture = TempoListFixture(tempo: 110, axRowsReadFailures: [AXError.cannotComplete.rawValue, AXError.failure.rawValue],
                                       digitMode: true)
        #expect(try TempoMapAX.openOnlyEvent(runtime: fixture.runtime()).tempo() == 110)
    }

    @Test func aListWithoutAnyWayToItsCellsIsRefusedByName() throws {
        let fixture = TempoListFixture(tempo: 110, digitMode: true)
        let runtime = fixture.runtime(.neverGivesCells, cells: false)
        #expect {
            _ = try TempoMapAX.openOnlyEvent(runtime: runtime)
        } throws: { "\($0)".hasPrefix("Logic replaced the rows of the Tempo List each time they were read") }
        #expect {
            _ = try TempoMapAX.read(in: fixture.window, localeIdentifier: "ko-KR", runtime: runtime)
        } throws: { "\($0)".hasPrefix("Logic replaced the rows of the Tempo List each time they were read") }
        #expect(fixture.unitActions.isEmpty)
    }
}
