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

    @Test(arguments: [false, true])
    func matchingTempoEventsRequireContinuousCustody(replaceTable: Bool) {
        let fixture = TempoListFixture(tempo: 120)
        fixture.replaceTableOnFirstCount = replaceTable

        #expect(throws: TempoMapAX.ReadRefusal.tempoListWindowCustodyLost) {
            _ = try TempoMapAX.readOpenTempoList(
                runtime: fixture.runtime(), localeIdentifier: "ko-KR",
                permittingWindow: { _ in replaceTable || fixture.countReads != 1 }
            )
        }
        #expect(fixture.countReads == 1)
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

    @Test(arguments: ["1,000 events", "1 000 events", "1 of 20", "1개 선택 / 20개", "1.5 events", "1 / ２"])
    func ambiguousCountsCannotCertifyOneRowOrAuthorizeTempoActions(display: String) throws {
        let fixture = TempoListFixture(tempo: 120, reportedCountText: display)
        #expect(throws: TempoMapAX.ReadRefusal.invalidItemCount(display)) {
            _ = try TempoMapAX.read(in: fixture.window, localeIdentifier: "ko-KR", runtime: fixture.runtime())
        }
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 119, in: fixture.window, localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(fixture.unitActions.isEmpty)
        let result = try #require(refusal(from: outcome))
        #expect(result.failure == .readFailed(.invalidItemCount(display)))
        #expect(result.forward == .none)
    }

    @Test func ambiguousCountAfterDispatchCannotVerifyOrAuthorizeAnInverse() {
        let display = "1 / 12"
        let fixture = TempoListFixture(tempo: 120)
        fixture.countAfterDispatch = display
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 118, in: fixture.window, localeIdentifier: "en-US",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(fixture.unitActions == [kAXDecrementAction as String])
        guard case let .unresolved(failure, receipt) = outcome else {
            Issue.record("Losing the count after a step must leave its effect unresolved")
            return
        }
        #expect(failure == .readFailed(.invalidItemCount(display)))
        #expect(receipt.acceptedWrites == 1)
    }

    @Test(arguments: ["1.2e2", "0x1.ep6", "+120", "120.", "120.000000000000001"])
    func malformedTempoCannotAuthorizeAnAction(display: String) throws {
        let fixture = TempoListFixture(tempo: 120)
        fixture.tempoDisplay = (0, display)
        let invalid = TempoMapAX.ReadRefusal.invalidTempo(row: 0, description: display)
        #expect(throws: invalid) {
            _ = try TempoMapAX.read(in: fixture.window, localeIdentifier: "ko-KR", runtime: fixture.runtime())
        }
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 119, in: fixture.window, localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(fixture.unitActions.isEmpty)
        let result = try #require(refusal(from: outcome))
        #expect(result.failure == .readFailed(invalid))
        #expect(result.forward == .none)
    }

    @Test func roundedTempoCannotConfirmAnAcceptedAction() {
        let fixture = TempoListFixture(tempo: 120)
        let display = "119.000000000000001"
        fixture.tempoDisplay = (1, display)
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 119, in: fixture.window, localeIdentifier: "en-US",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(fixture.unitActions == [kAXDecrementAction as String])
        guard case let .unresolved(failure, receipt) = outcome else {
            Issue.record("Unreliable tempo after dispatch must leave the write unresolved")
            return
        }
        #expect(failure == .readFailed(.invalidTempo(row: 0, description: display)))
        #expect(receipt.acceptedWrites == 1)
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

    @Test(arguments: [117, 120])
    func contradictoryStepCannotAuthorizeAnotherAction(first: Int) {
        let fixture = TempoListFixture(tempo: 118)
        fixture.tempoDisplay = (1, String(first))
        fixture.tempoDisplayReads = 2 // One complete two-pass inventory, then the actual 119.
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 120, in: fixture.window, localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(outcome == .unresolved(
            failure: .selectedEventChanged(expectedTempo: Double(first), observedTempo: 119),
            forward: .init(attempts: 1, acceptedWrites: 1, finalObserved: 119)
        ))
        #expect(fixture.unitActions == [kAXIncrementAction as String])
        #expect(fixture.currentTempo == 119)
    }

    @Test func contradictoryInverseCannotAuthorizeAnotherRestoreStep() throws {
        let fixture = TempoListFixture(tempo: 118, steps: [.toward, .toward, .invalidSlider, .toward])
        fixture.tempoDisplay = (4, "118")
        fixture.tempoDisplayReads = 2
        let result = try #require(refusal(from: TempoMapAX.setExistingTempo(
            at: 0, to: 121, in: fixture.window, localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )))
        #expect(result.failure == .axWriteFailed)
        #expect(result.rollback == .failed(
            failure: .selectedEventChanged(expectedTempo: 118, observedTempo: 119),
            writes: 1, finalObserved: 119
        ))
        #expect(fixture.unitActions.count == 4)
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

    @Test(arguments: [0, 4, Int.max])
    func rollbackMustRecoverTheOriginalPeerTimecode(shiftedReads: Int) throws {
        let fixture = TempoListFixture(
            tempo: 118, reportedCountText: "2개의 이벤트",
            steps: [.toward, .invalidSlider, .toward], peerTempo: 130
        )
        fixture.shiftedPeerReadsAfterInverse = shiftedReads
        let result = try #require(refusal(from: TempoMapAX.setExistingTempo(
            at: 0, to: 120, in: fixture.window, localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )))
        #expect(result.failure == .axWriteFailed)
        #expect(result.forward == .init(attempts: 2, acceptedWrites: 1, finalObserved: 119))
        #expect(fixture.unitActions == [kAXIncrementAction as String, kAXIncrementAction as String,
                                        kAXDecrementAction as String])
        if shiftedReads == Int.max {
            #expect(result.rollback == .failed(failure: .restorationMapChanged, writes: 1, finalObserved: 118))
        } else {
            #expect(result.rollback == .restored(writes: 1, finalObserved: 118))
        }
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

    @Test func timecodeChangeBeforeFirstTempoActionRefuses() throws {
        let fixture = TempoListFixture(tempo: 118, reportedCountText: "2개의 이벤트", peerTempo: 115)
        let base = fixture.clock()
        let clock = TempoMapAX.Clock(now: {
            fixture.shiftPeerTimecode()
            return base.now()
        }, sleep: base.sleep)
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 119, in: fixture.window, localeIdentifier: "ko-KR",
            clock: clock, runtime: fixture.runtime()
        )
        #expect(fixture.unitActions.isEmpty)
        #expect(outcome == .refused(
            failure: .readFailed(.eventContentChanged),
            forward: .init(attempts: 0, acceptedWrites: 0, finalObserved: 118),
            rollback: .notNeeded(writes: 0, finalObserved: 118)
        ))
    }

    @Test func timecodeChangeBeforeRollbackPreventsInverse() throws {
        let fixture = TempoListFixture(
            tempo: 118, reportedCountText: "2개의 이벤트", steps: [.toward, .invalidSlider, .toward], peerTempo: 115
        )
        let base = fixture.clock()
        let clock = TempoMapAX.Clock(now: {
            if fixture.unitActions.count == 2 { fixture.shiftPeerTimecode() }
            return base.now()
        }, sleep: base.sleep)
        let result = try #require(refusal(from: TempoMapAX.setExistingTempo(
            at: 0, to: 120, in: fixture.window, localeIdentifier: "ko-KR",
            clock: clock, runtime: fixture.runtime()
        )))
        #expect(result.failure == .axWriteFailed)
        #expect(result.forward == .init(attempts: 2, acceptedWrites: 1, finalObserved: 119))
        #expect(result.rollback == .failed(
            failure: .readFailed(.eventContentChanged), writes: 0, finalObserved: 119
        ))
        #expect(fixture.unitActions.count == 2)
        #expect(fixture.currentTempo == 119)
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

    @Test(arguments: [true, false])
    func reusedTempoHandlesCannotAuthorizeReadOrWrite(repeatRow: Bool) throws {
        let fixture = TempoListFixture(tempo: 118, reportedCountText: "2개의 이벤트", peerTempo: 118)
        fixture.aliasPeer(repeatRow: repeatRow)
        #expect(throws: TempoMapAX.ReadRefusal.reusedEventElement(row: 1)) {
            try TempoMapAX.read(in: fixture.window, localeIdentifier: "ko-KR", runtime: fixture.runtime())
        }
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 119, in: fixture.window, localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(fixture.unitActions.isEmpty)
        #expect(fixture.currentTempo == 118)
        let result = try #require(refusal(from: outcome))
        #expect(result.failure == .readFailed(.reusedEventElement(row: 1)))
        #expect(result.forward == .none)
    }

    @Test(arguments: [0, 1, 2])
    func aliasedTimecodeCannotAuthorizeReadOrWrite(column: Int) throws {
        let fixture = TempoListFixture(tempo: 118, reportedCountText: "2개의 이벤트", peerTempo: 130)
        fixture.aliasPeerTimecode(toColumn: column)
        #expect(throws: TempoMapAX.ReadRefusal.reusedEventElement(row: 1)) {
            try TempoMapAX.read(in: fixture.window, localeIdentifier: "ko-KR", runtime: fixture.runtime())
        }
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 119, in: fixture.window, localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(fixture.unitActions.isEmpty)
        let result = try #require(refusal(from: outcome))
        #expect(result.failure == .readFailed(.reusedEventElement(row: 1)))
        #expect(result.forward == .none)
    }

    @Test(arguments: ["", "  ", "untitled"])
    func requiresSavedDocumentBeforeTempoAction(document: String) throws {
        let fixture = TempoListFixture(tempo: 118)
        fixture.builder.setAttribute(fixture.window, kAXDocumentAttribute as String, document)
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 119, in: fixture.window, localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(fixture.unitActions.isEmpty)
        let result = try #require(refusal(from: outcome))
        #expect(result.failure == .readFailed(.tempoListWindowCustodyLost))
        #expect(result.forward == .none)
    }

    @Test(arguments: [0, 2], ["segments", "group", "value", "position", "cell", "row", "role", "label", "count", "badCount"])
    func segmentReadCannotAuthorizeAStaleControl(afterActions: Int, fault: String) throws {
        let changeValue = fault == "value"
        let fixture = TempoListFixture(tempo: 118, steps: [.toward, .invalidSlider])
        fixture.driftOnSegmentRead = (afterActions, fault)
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 120, in: fixture.window, localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(fixture.unitActions.count == afterActions)
        let result = try #require(refusal(from: outcome))
        let original = afterActions == 0 ? 118.0 : 119.0
        let failure: TempoMapAX.WriteFailure = switch fault {
        case "value": .selectedEventChanged(expectedTempo: original, observedTempo: 123)
        case "count": .readFailed(.incompleteRead(reportedEventCount: 2, observedRowCount: 1))
        case "badCount": .readFailed(.invalidItemCount("1 of 2"))
        case "position": .positionChanged(expected: "1 1 1 1 ", observed: "2 1 1 1 ")
        default: .tempoControlUnavailable
        }
        if afterActions == 0 {
            #expect(result.failure == failure)
            #expect(result.forward.attempts == 0)
        } else {
            #expect(result.failure == .axWriteFailed)
            #expect(result.rollback == .failed(failure: failure, writes: 0, finalObserved: changeValue ? 123 : 119))
        }
    }

    @Test(arguments: [0, 2], ["peerPosition", "peerTempo"])
    func peerDriftDuringSegmentReadStopsTheAction(afterActions: Int, fault: String) throws {
        let fixture = TempoListFixture(
            tempo: 118, reportedCountText: "2개의 이벤트",
            steps: [.toward, .invalidSlider], peerTempo: 130
        )
        fixture.driftOnSegmentRead = (afterActions, fault)
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 120, in: fixture.window, localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(fixture.unitActions.count == afterActions)
        let result = try #require(refusal(from: outcome))
        let drift = TempoMapAX.WriteFailure.unrelatedEventsChanged(
            expected: [.init(index: 1, position: "2 1 1 1 ", tempo: 130)],
            observed: [.init(index: 1, position: fault == "peerPosition" ? "1 1 1 1 " : "2 1 1 1 ",
                             tempo: fault == "peerTempo" ? 137 : 130)]
        )
        if afterActions == 0 {
            #expect(result.failure == drift)
            #expect(result.forward.attempts == 0)
        } else {
            #expect(result.failure == .axWriteFailed)
            #expect(result.rollback == .failed(failure: drift, writes: 0, finalObserved: 119))
        }
    }

    @Test(arguments: [0, 1, 2], [false, true])
    func sameWindowWithAnotherDocumentOrTableRevokesTempoActions(afterActions: Int, replaceTable: Bool) throws {
        let fixture = TempoListFixture(tempo: 118, steps: [.toward, .invalidSlider])
        fixture.switchAfterActions = afterActions
        fixture.replaceTable = replaceTable
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 120, in: fixture.window, localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let lost = TempoMapAX.WriteFailure.readFailed(.tempoListWindowCustodyLost)
        #expect(fixture.unitActions.count == afterActions)
        #expect(fixture.currentTempo == (afterActions == 0 ? 118 : 119))
        if afterActions == 1 {
            guard case let .unresolved(failure, receipt) = outcome else {
                Issue.record("An acknowledged step lost its document or table before readback")
                return
            }
            #expect(failure == lost)
            #expect(receipt.acceptedWrites == 1)
        } else {
            let result = try #require(refusal(from: outcome))
            if afterActions == 0 {
                #expect(result.failure == lost)
            } else {
                #expect(result.failure == .axWriteFailed)
                #expect(result.rollback == .failed(failure: lost, writes: 0, finalObserved: 119))
            }
        }
    }

    @Test(arguments: [0, 1])
    func sharedUnitsSliderRevokesControlEvenWithDistinctTempoGroups(afterSteps: Int) throws {
        let fixture = TempoListFixture(tempo: 118, reportedCountText: "2개의 이벤트", peerTempo: 119)
        fixture.shareUnitsAfterSteps = afterSteps
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 120, in: fixture.window, localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(fixture.unitActions.count == afterSteps)
        #expect(fixture.currentTempo == 118 + Double(afterSteps))
        let result = try #require(refusal(from: outcome))
        #expect(result.failure == .readFailed(.reusedEventElement(row: 1)))
        #expect(result.forward.acceptedWrites == afterSteps)
        if afterSteps == 1 {
            #expect(result.rollback == .failed(failure: result.failure, writes: 0, finalObserved: 119))
        }
    }

    @Test func transientSharedTempoGroupRevokesFurtherActions() throws {
        let fixture = TempoListFixture(tempo: 118, reportedCountText: "2개의 이벤트", peerTempo: 119)
        fixture.shareGroupBeforeSecondWrite = true
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 120, in: fixture.window, localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(fixture.unitActions == [kAXIncrementAction as String])
        #expect(fixture.currentTempo == 119)
        let result = try #require(refusal(from: outcome))
        #expect(result.failure == .readFailed(.reusedEventElement(row: 1)))
        #expect(result.forward.acceptedWrites == 1)
        #expect(result.rollback == .failed(failure: result.failure, writes: 0, finalObserved: 119))
    }

    @Test(arguments: ["unknown", "1 1 1", "1 1 1 1 2", "1 1 1 1.0", "1 1 1 +1", "1 1 1 9223372036854775808"])
    func unrecognizedPositionIsReadableButCannotAuthorizeAnEdit(position: String) throws {
        let fixture = TempoListFixture(tempo: 118, position: position)
        let raw = try TempoMapAX.read(
            in: fixture.window, localeIdentifier: "en-US", runtime: fixture.runtime()
        )
        #expect(raw.events.first?.position == position)
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 119, in: fixture.window, localeIdentifier: "en-US",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(fixture.unitActions.isEmpty)
        let result = try #require(refusal(from: outcome))
        #expect(result.failure == .readFailed(.invalidPosition(row: 0)))
        #expect(result.forward == .none)
    }

    @Test func malformedPeerCannotEstablishUniquePosition() throws {
        let fixture = TempoListFixture(
            tempo: 118, reportedCountText: "2 Events",
            duplicatePosition: "1 1 1 ?", duplicatePositionTempo: 130
        )
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 119, in: fixture.window, localeIdentifier: "en-US",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(fixture.unitActions.isEmpty)
        let result = try #require(refusal(from: outcome))
        #expect(result.failure == .readFailed(.invalidPosition(row: 1)))
        #expect(result.forward == .none)
    }

    @Test func malformedPeerAfterDispatchLeavesTheAttemptUnresolved() {
        let fixture = TempoListFixture(
            tempo: 118, steps: [.toward], duplicatePosition: "1 1 1 ?",
            duplicatePositionTempo: 130, duplicateInjectionPhase: .firstSettle
        )
        let outcome = TempoMapAX.setExistingTempo(
            at: 0, to: 120, in: fixture.window, localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        #expect(fixture.unitActions == [kAXIncrementAction as String])
        guard case let .unresolved(failure, receipt) = outcome else {
            Issue.record("An unreadable peer cannot confirm the accepted step")
            return
        }
        #expect(failure == .readFailed(.invalidPosition(row: 1)))
        #expect(receipt.acceptedWrites == 1)
    }

    @Test func duplicatePeerPositionsInvalidateTheWholeWriteInventory() throws {
        for phase: TempoListFixture.DuplicateInjectionPhase in [.initial, .beforeFirstFreshWrite, .firstSettle] {
            let fixture = TempoListFixture(
                tempo: 118, reportedCountText: "2개의 이벤트", steps: [.toward],
                duplicatePosition: "02 1 1 001", duplicatePositionTempo: 130,
                duplicateInjectionPhase: phase, peerTempo: 125
            )
            let outcome = TempoMapAX.setExistingTempo(
                at: 0, to: 119, in: fixture.window, localeIdentifier: "ko-KR",
                clock: fixture.clock(), runtime: fixture.runtime()
            )
            let ambiguity = TempoMapAX.WriteFailure.ambiguousPosition(position: "02 1 1 001", matches: 2)
            if phase == .firstSettle {
                #expect(outcome == .unresolved(
                    failure: ambiguity, forward: .init(attempts: 1, acceptedWrites: 1, finalObserved: 119)
                ))
                #expect(fixture.unitActions == [kAXIncrementAction as String])
            } else {
                #expect(fixture.unitActions.isEmpty)
                let result = try #require(refusal(from: outcome))
                #expect(result.failure == ambiguity)
                #expect(result.forward == .init(
                    attempts: 0, acceptedWrites: 0, finalObserved: phase == .initial ? nil : 118
                ))
            }
        }
    }

    @Test("position padding cannot distinguish two events for a write", arguments: [
        " 1  1\t1 1", "01 1 1 001", "1 01 001 1 "
    ])
    func paddedDuplicateRefusesBeforeAction(position: String) throws {
        let fixture = TempoListFixture(
            tempo: 118, reportedCountText: "2개의 이벤트",
            duplicatePosition: position, duplicatePositionTempo: 130
        )
        let result = try #require(refusal(from: TempoMapAX.setExistingTempo(
            at: 0, to: 119, in: fixture.window, localeIdentifier: "ko-KR",
            clock: fixture.clock(), runtime: fixture.runtime()
        )))
        #expect(result.failure == .ambiguousPosition(position: "1 1 1 1 ", matches: 2))
        #expect(result.forward == .none)
        #expect(fixture.unitActions.isEmpty)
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

    /// Every case of the enum is accepted by the guard that names it.
    ///
    /// This is the case that binds the two together. The guard compared against `enUS.rawValue`
    /// and `koKR.rawValue` spelled out by hand, so adding a case to `MeasuredLocale` would have
    /// changed what the type says and not what the product does. Driving each case through the
    /// real entry point is what makes that a failure rather than a silent no-op: a new case with
    /// no matching arm in the guard turns this red.
    ///
    /// Only `unmeasuredLocale` is the subject. Any OTHER refusal is this fixture's business, not
    /// this case's, so it is allowed through.
    @Test("every MeasuredLocale case is accepted by the guard that names it")
    func everyMeasuredCaseIsAccepted() {
        #expect(!MeasuredLocale.allCases.isEmpty, "an empty enum would make this assert nothing")
        for locale in MeasuredLocale.allCases {
            let fixture = TempoListFixture(tempo: 120)
            do {
                _ = try TempoMapAX.read(
                    in: fixture.window,
                    localeIdentifier: locale.rawValue,
                    runtime: fixture.runtime()
                )
            } catch TempoMapAX.ReadRefusal.unmeasuredLocale(let refused) {
                #expect(Bool(false),
                        "\(refused) is a MeasuredLocale case and the guard refused it anyway")
            } catch {
                // a different refusal, which this case is not about
            }
        }
    }

    @Test("a locale outside the measured English/Korean pair refuses by its identifier")
    func unmeasuredLocaleRefuses() {
        let fixture = TempoListFixture(tempo: 120)

        #expect(throws: TempoMapAX.ReadRefusal.unmeasuredLocale("ja-JP")) {
            _ = try TempoMapAX.read(
                in: fixture.window,
                localeIdentifier: "ja-JP",
                runtime: fixture.runtime()
            )
        }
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
        let upper = TempoListFixture(tempo: 998)
        let upperOutcome = TempoMapAX.setExistingTempo(
            at: 0, to: 999, in: upper.window, localeIdentifier: "ko-KR", clock: upper.clock(), runtime: upper.runtime()
        )

        #expect(lowerOutcome == .converged(initial: 6, observed: 5, writes: 1))
        #expect(upperOutcome == .converged(initial: 998, observed: 999, writes: 1))
    }

    @Test("out-of-range, fractional, and extreme targets refuse before any AX write")
    func unsupportedTargetsRefuse() throws {
        for target in [4.0, 1_000.0, 120.5, Double(Int.max)] {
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
            to: 999,
            in: fixture.window,
            localeIdentifier: "ko-KR",
            convergenceDeadlineOverride: 600,
            clock: fixture.clock(), runtime: fixture.runtime()
        )
        let refusedOutcome = try #require(refusal(from: outcome))

        #expect(refusedOutcome.failure == .attemptBudgetExhausted(observed: 69, target: 999, budget: 64))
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
            to: 999,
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

    let builder = FakeAXRuntimeBuilder()
    let app: AXUIElement
    let window: AXUIElement
    private var table: AXUIElement
    private let countText: AXUIElement
    private let unreadableCompetingTable: AXUIElement?
    private let unreadableCompetingWindowTable: AXUIElement?
    private let unreadableCompetingCountWitness: AXUIElement?
    private var steps: [Step]
    private var stepIndex = 0
    private var generation = 0
    var loseAcknowledgement = false
    var dropControlsAfterStep = false
    var shiftedPeerReadsAfterInverse: Int?
    var peerTimecodeDrift = false
    func shiftPeerTimecode() {
        if let peerTimecode {
            builder.setAttribute(peerTimecode, kAXDescriptionAttribute as String, "01:00:03:00.00")
        }
    }

    private var peerTimecode: AXUIElement?
    private(set) var groupWrites = 0
    private let segments: [Int]
    private var unitsSlider: AXUIElement?
    private(set) var unitActions: [String] = []
    private var activeTempoGroup: AXUIElement?
    private var peerTempoCell: AXUIElement?
    var shareGroupBeforeSecondWrite = false
    var tempoDisplay: (afterActions: Int, text: String)?
    var tempoDisplayReads = Int.max
    var countAfterDispatch: String?
    var driftOnSegmentRead: (afterActions: Int, fault: String)?
    var switchAfterActions: Int?
    var replaceTableOnFirstCount = false
    private(set) var countReads = 0
    var replaceTable = false

    private func switchContext() {
        switchAfterActions = nil
        if replaceTable {
            let rows = builder.attributeValue(table, "AXRows") as? [AXUIElement] ?? []
            table = builder.element(99_998)
            builder.setRole(table, kAXTableRole as String)
            builder.setChildren(table, rows)
            builder.setAttribute(table, "AXRows", rows)
            builder.setChildren(window, [table, countText])
        } else {
            builder.setAttribute(window, kAXDocumentAttribute as String, "file:///Second.logicx")
        }
    }

    var shareUnitsAfterSteps: Int?
    private var activeTempoCell: AXUIElement?
    private var activeRow: AXUIElement?
    private var staleTempoGroupIDs: Set<Int> = []
    private var axRowsReadFailures: [Int32]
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
    private let position: String
    private let duplicatePosition: String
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
        position: String = "1 1 1 1 ",
        duplicatePosition: String = "1 1 1 1 ",
        duplicatePositionTempo: Double? = nil,
        duplicateInjectionPhase: DuplicateInjectionPhase = .initial,
        peerTempo: Double? = nil,
        peerDriftPhase: PeerDriftPhase? = nil,
        targetDriftPhase: TargetDriftPhase? = nil,
        cancelAfterAcceptedWriteCount: Int? = nil,
        segments: [Int] = Array(0...6)
    ) {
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
        self.position = position
        self.duplicatePosition = duplicatePosition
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
        builder.setAttribute(window, kAXDocumentAttribute as String, "file:///First.logicx")
        if let competingWindow {
            builder.setRole(competingWindow, kAXWindowRole as String)
            if let unreadableCompetingWindowTable {
                builder.setChildren(competingWindow, [unreadableCompetingWindowTable])
            }
        }
        builder.setRole(table, kAXTableRole as String)
        builder.setRole(countText, kAXStaticTextRole as String)
        if let competingCountWitness = self.unreadableCompetingCountWitness {
            builder.setRole(competingCountWitness, kAXStaticTextRole as String)
        }
        builder.setAttribute(countText, kAXDescriptionAttribute as String, "항목 수")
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
                if attribute == (kAXValueAttribute as String), CFEqual(element, countText) {
                    countReads += 1
                    if replaceTableOnFirstCount && countReads == 1 {
                        replaceTable = true
                        switchContext()
                    }
                }
                if let tempoDisplay, tempoDisplayReads > 0, unitActions.count == tempoDisplay.afterActions,
                   let activeTempoGroup, CFEqual(element, activeTempoGroup),
                   attribute == kAXDescriptionAttribute as String {
                    tempoDisplayReads -= 1
                    return .some(tempoDisplay.text as NSString)
                }
                if let drift = driftOnSegmentRead, unitActions.count == drift.afterActions,
                   let unitsSlider, CFEqual(element, unitsSlider), attribute == kAXDescriptionAttribute as String,
                   let activeTempoGroup {
                    driftOnSegmentRead = nil
                    // The first sample is still valid, but the same handle is
                    // repurposed before the remaining sliders have been read.
                    if drift.fault == "role" || drift.fault == "label" {
                        if drift.fault == "role" {
                            builder.setRole(unitsSlider, kAXButtonRole as String)
                        } else {
                            builder.setAttribute(unitsSlider, kAXDescriptionAttribute as String, "Segment 4")
                        }
                        return .some("Segment 3" as NSString)
                    }
                    if drift.fault == "peerPosition" || drift.fault == "peerTempo" {
                        let ax = builder.makeAXRuntime()
                        let peer = ax.children(table)[1]
                        let position = drift.fault == "peerPosition"
                        let group = ax.children(ax.children(peer)[position ? 0 : 1])[0]
                        builder.setAttribute(group, kAXDescriptionAttribute as String, position ? "1 1 1 1 " : "137.0000")
                    } else if drift.fault == "position", let activeRow {
                        let ax = builder.makeAXRuntime()
                        let position = ax.children(ax.children(activeRow)[0])[0]
                        builder.setAttribute(position, kAXDescriptionAttribute as String, "2 1 1 1 ")
                    } else if drift.fault == "count" || drift.fault == "badCount" {
                        // The count changes before the new rows arrive.
                        let value = drift.fault == "count" ? "2개의 이벤트" : "1 of 2"
                        builder.setAttribute(countText, kAXValueAttribute as String, value)
                    } else if drift.fault == "row" {
                        // The old row and all its descendants still answer queries.
                        builder.setAttribute(table, "AXRows", [builder.element(99001)])
                    } else if drift.fault == "cell", let activeRow {
                        // The old cell still answers queries after the row drops it.
                        builder.setChildren(activeRow, [])
                    } else if drift.fault == "group", let activeTempoCell {
                        builder.setChildren(activeTempoCell, [])
                    } else if drift.fault == "value" {
                        builder.setAttribute(activeTempoGroup, kAXDescriptionAttribute as String, "123.0000")
                    } else {
                        builder.setChildren(activeTempoGroup, [])
                    }
                }
                if switchAfterActions == 0, let unitsSlider, CFEqual(element, unitsSlider),
                   attribute == kAXDescriptionAttribute as String {
                    switchContext()
                }
                if let remaining = shiftedPeerReadsAfterInverse, let peerTimecode, CFEqual(element, peerTimecode),
                   attribute == kAXDescriptionAttribute as String, acceptedWriteCount > 0,
                   acceptedWriteCount == 1 || remaining > 0 {
                    if acceptedWriteCount > 1 { shiftedPeerReadsAfterInverse = remaining - 1 }
                    return .some("01:00:01:29.00" as NSString)
                }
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
                    prepareDuplicateForInventoryIfNeeded()
                    prepareTargetDriftForInventoryIfNeeded()
                    preparePeerDriftForInventoryIfNeeded()
                    // Both events now display 119. Alias only the next pre-write
                    // pass, so a later rollback inventory would look normal again.
                    if shareUnitsAfterSteps == acceptedWriteCount,
                       let peerTempoCell, let unitsSlider,
                       let peer = builder.makeAXRuntime().children(peerTempoCell).first {
                        builder.setChildren(peer, [unitsSlider])
                    }
                    if shareGroupBeforeSecondWrite, acceptedWriteCount == 1 {
                        if postWriteAXRowsReads == 5 { aliasPeer(repeatRow: false) }
                        if postWriteAXRowsReads == 6 { renderCurrentRow() }
                    }
                    if !witnessPairs.isEmpty {
                        let pair = witnessPairs[min(witnessPairIndex, witnessPairs.count - 1)]
                        let rows = pair.rowVisible ? activeRow.map { [$0] } ?? [] : []
                        return .some(rows as NSArray)
                    }
                }
                if attribute == (kAXValueAttribute as String), CFEqual(element, countText),
                   acceptedWriteCount > 0, let countAfterDispatch {
                    return .some(countAfterDispatch as NSString)
                }
                if attribute == (kAXValueAttribute as String), CFEqual(element, countText), !witnessPairs.isEmpty {
                    let pair = witnessPairs[min(witnessPairIndex, witnessPairs.count - 1)]
                    witnessPairIndex += 1
                    return .some(pair.reportedCountText as NSString)
                }
                if attribute == (kAXValueAttribute as String),
                   CFEqual(element, countText),
                   duplicatePositionTempo != nil || peerTempo != nil || targetDriftPhase != nil {
                    let duplicateCount = peerTempo == nil ? "2개의 이벤트" : "3개의 이벤트"
                    let observedCount = duplicateVisible ? duplicateCount : reportedCountText
                    inventoryPassesObserved += 1
                    inventoryPassesSinceLastAcceptedWrite += 1
                    if let remaining = duplicateInventoryPassesRemaining, remaining > 0 {
                        duplicateInventoryPassesRemaining = remaining - 1
                    }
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
                if unitActions.count == switchAfterActions {
                    switchContext()
                }
                guard let unitsSlider, CFEqual(element, unitsSlider),
                      action == kAXIncrementAction as String || action == kAXDecrementAction as String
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
                    currentTempo += !decreasingWrite ? 1 : -1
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

    func aliasPeer(repeatRow: Bool) {
        guard let activeRow, let activeTempoGroup, let peerTempoCell else {
            Issue.record("Expected a two-event fixture")
            return
        }
        if repeatRow {
            builder.setAttribute(table, "AXRows", [activeRow, activeRow])
        } else {
            // Keep both positions distinct while sharing the editable BPM group.
            builder.setChildren(peerTempoCell, [activeTempoGroup])
        }
    }

    private var sharedTimecodeColumn: Int?

    func aliasPeerTimecode(toColumn column: Int) {
        sharedTimecodeColumn = column
        renderCurrentRow()
    }

    private func renderCurrentRow() {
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
        builder.setAttribute(positionGroup, kAXDescriptionAttribute as String, position)
        builder.setAttribute(tempoGroup, kAXDescriptionAttribute as String, String(format: "%.4f", currentTempo))
        builder.setAttribute(smpteGroup, kAXDescriptionAttribute as String, "01:00:00:00.00")
        builder.setChildren(positionCell, [positionGroup])
        let available = dropControlsAfterStep && acceptedWriteCount > 0 ? [] : segments
        let controls = available.enumerated().map { offset, segment in
            let slider = builder.element(901_000 + generation * 10 + offset)
            builder.setRole(slider, kAXSliderRole as String)
            builder.setAttribute(slider, kAXDescriptionAttribute as String, "Segment \(segment)")
            return slider
        }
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
                duplicatePosition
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
            self.peerTempoCell = peerTempoCell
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
            let timecode = sharedTimecodeColumn.map { [positionGroup, tempoGroup, smpteGroup][$0] }
            builder.setChildren(peerSMPTECell, [timecode ?? peerSMPTEGroup])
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
