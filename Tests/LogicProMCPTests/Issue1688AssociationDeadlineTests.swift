@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #1688 live L1Org60a: 60 tracks read in T = 26.3 s left 51.4 s of the fixed 90 s request
/// against a 2T = 52.6 s recheck reserve, so the association never started. The association
/// now extends its own deadline once to the work it has measured, up to a cap.
/// Serialized: the diagnostic test swaps the process-wide log sink.
@Suite("Issue1688 association deadline and refusal diagnostics", .serialized)
struct Issue1688AssociationDeadlineTests {
    /// The live pre-read overhead: 90 - 51.4 - 26.3 s.
    private static let preReadSeconds = 12.3
    private static let requestSeconds = 90.0

    private struct Outcome {
        let pairs: Int
        let selections: Int
        let effects: SessionPopulationObservation.UIEffects
        let deadlineAfter: ContinuousClock.Instant?
        let readEnd: ContinuousClock.Instant
    }

    /// Runs the whole-held association as it runs right after a population read of `t`
    /// seconds, inside a request that began `preRead + t` seconds ago. `capped` false is the
    /// old fixed deadline; true is the server's context with its absolute cap.
    private func associate(tracks: Int, t: Double, capped: Bool,
                           deadlineFromReadEnd: Double? = nil) async throws -> Outcome {
        let f = try Issue965HeldSelectionAssociationTests.Fixture(trackCount: tracks)
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let readEnd = ContinuousClock.now
        let requestStart = readEnd.advanced(by: .seconds(-(Self.preReadSeconds + t)))
        let deadline = deadlineFromReadEnd.map { readEnd.advanced(by: .seconds($0)) }
            ?? requestStart.advanced(by: .seconds(Self.requestSeconds))
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) },
            deadline: deadline,
            deadlineCap: capped
                ? requestStart.advanced(by: .seconds(LogicProServer.freshInspectionDeadlineCapSeconds)) : nil)
        return try await OperationTraceContext.$current.withValue(context) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, populationReadDuration: .milliseconds(Int(t * 1000)),
                collectionNow: { readEnd })
            return Outcome(pairs: pairs.count, selections: f.selections.count, effects: association.effects,
                           deadlineAfter: context.deadline, readEnd: readEnd)
        }
    }

    @Test func anExpiredDeadlineCannotBeRevivedBeforeItsTimerFires() {
        let expired = ContinuousClock.now.advanced(by: .seconds(-1))
        let context = OperationTraceContext(deadline: expired, deadlineCap: expired.advanced(by: .seconds(90)))
        #expect(context.extendDeadlineOnce(to: expired.advanced(by: .seconds(30))) == .refused)
        #expect(context.deadline == expired)
        #expect(context.extendDeadlineOnce(to: expired) == .refused)
    }

    @Test(arguments: ["gate", "cancelled", "expired"])
    func refusalDoesNotReadAfterAcquisitionEnds(loss: String) throws {
        let f = try Issue965HeldSelectionAssociationTests.Fixture(fourTracks: true)
        defer { try? FileManager.default.removeItem(at: f.bundle) }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        let owned = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try OperationTraceContext.$current.withValue(owned) {
            defer { if gate.stillOwns(claim) { gate.release(claim) } }
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let lock = NSLock()
            nonisolated(unsafe) var reads = [String]()
            f.routingRead = { _, key in lock.withLock { reads.append(key) } }
            #expect(held.permitsRead())
            #expect(lock.withLock { !reads.isEmpty })
            lock.withLock { reads.removeAll() }
            if loss == "gate" { gate.release(claim) }
            let ended = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) },
                deadline: loss == "expired" ? .now : nil, cancellationRequested: { loss == "cancelled" })
            OperationTraceContext.$current.withValue(ended) {
                #expect(!held.permitsRead())
            }
            let afterLoss = lock.withLock { reads }
            #expect(afterLoss.isEmpty)
        }
    }

    @Test func diagnosticSamplingStopsWhenTheFirstHeaderReadLosesTheGate() async throws {
        let f = try Issue965HeldSelectionAssociationTests.Fixture(fourTracks: true)
        defer { try? FileManager.default.removeItem(at: f.bundle) }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { if gate.stillOwns(claim) { gate.release(claim) } }
        let now = ContinuousClock.now
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) },
                                            deadline: now.advanced(by: .seconds(30)))
        try await OperationTraceContext.$current.withValue(context) {
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let lock = NSLock()
            nonisolated(unsafe) var samples = [String]()
            let pairs = await held.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, populationReadDuration: .seconds(20), collectionNow: {
                    // The reserve exceeds the fixed deadline. Only diagnostics remain.
                    f.routingRead = { _, key in
                        lock.withLock { samples.append(key) }
                        if gate.stillOwns(claim) { gate.release(claim) }
                    }
                    return now
                })
            #expect(pairs.isEmpty)
            let attributes = lock.withLock { samples }
            #expect(attributes == [kAXSelectedAttribute as String])
            #expect(f.selections.isEmpty)
        }
    }

    @Test func serverRearmsTheFreshInspectionTimer() async {
        let result = await LogicProServer.runWithDeadline(tool: "logic_project", command: "inspect_session",
            deadlineOverride: 0.25, mutationGate: LogicMutationGate()) {
            guard let context = OperationTraceContext.current, let original = context.deadline,
                  case .extended = context.extendDeadlineOnce(to: original.advanced(by: .seconds(5))) else {
                return toolTextResult("extension refused")
            }
            try? await Task.sleep(until: original.advanced(by: .milliseconds(150)), clock: .continuous)
            return toolTextResult("inspection completed")
        }
        #expect(sharedToolText(result) == "inspection completed")
    }

    /// 60 tracks at the measured T, and 100 tracks at T scaled by track count.
    @Test(arguments: [(60, 26.3), (100, 26.3 * 100 / 60)])
    func theAssociationFitsAMeasuredDeadlineTheFixedOneRefused(tracks: Int, t: Double) async throws {
        let fixed = try await associate(tracks: tracks, t: t, capped: false)
        #expect(fixed.pairs == 0, "the fixed 90 s deadline leaves less than 2T: no navigation")
        #expect(fixed.selections == 0)
        #expect(fixed.effects.reason == nil && !fixed.effects.navigationPerformed)

        let measured = try await associate(tracks: tracks, t: t, capped: true)
        #expect(measured.pairs == tracks, "every held track is associated")
        #expect(measured.effects.restoration == "restored")
        #expect(measured.effects.reason == nil)
        // read start + T x 3 + allowance, where now = read start + T.
        let expected = measured.readEnd.advanced(by: .milliseconds(Int(t * 1000)) * 2
            + AccessibilityChannel.HeldSelectionAssociation.associationAllowance)
        #expect(measured.deadlineAfter == expected)
    }

    /// A population too slow for the cap refuses cleanly: the deadline is not moved, no
    /// selection or focus write happens and the initial population stays publishable.
    @Test func aMeasuredDemandPastTheCapRefusesBeforeAnyWrite() async throws {
        let outcome = try await associate(tracks: 100, t: 100, capped: true, deadlineFromReadEnd: 30)
        #expect(outcome.pairs == 0)
        #expect(outcome.selections == 0)
        #expect(!outcome.effects.navigationPerformed && outcome.effects.attempted.isEmpty)
        #expect(outcome.effects.reason == nil)
        #expect(outcome.deadlineAfter == outcome.readEnd.advanced(by: .seconds(30)), "the deadline is unchanged")
    }

    @Test func theTraceContextExtendsOnceOnlyLaterAndNeverPastItsCap() {
        let start = ContinuousClock.now
        let context = OperationTraceContext(deadline: start.advanced(by: .seconds(90)),
                                            deadlineCap: start.advanced(by: .seconds(300)))
        #expect(context.extendDeadlineOnce(to: start.advanced(by: .seconds(60))) == .unchanged)
        #expect(context.extendDeadlineOnce(to: start.advanced(by: .seconds(301))) == .refused)
        #expect(context.extendDeadlineOnce(to: start.advanced(by: .seconds(150))) == .extended)
        #expect(context.extendDeadlineOnce(to: start.advanced(by: .seconds(200))) == .refused)
        #expect(context.deadline == start.advanced(by: .seconds(150)))
        let fixed = OperationTraceContext(deadline: start.advanced(by: .seconds(90)))
        #expect(fixed.extendDeadlineOnce(to: start.advanced(by: .seconds(100))) == .refused)
        #expect(fixed.deadline == start.advanced(by: .seconds(90)))
    }

    /// Lane 1 cannot see why a live inverse failed. A failed inverse now leaves one server-log
    /// line with the reason, the step, the selected-header counts and the focus role, and no
    /// Logic UI text or track name.
    @Test func aFailedInverseLogsItsReasonStepCountsAndFocusRole() async throws {
        let f = try Issue965HeldSelectionAssociationTests.Fixture(withViewport: true, fourTracks: true)
        // Every selection moves the Tracks scrollbar and the inverse scroll write has no effect.
        f.fault = "scroll_no_effect"
        let lock = NSLock()
        nonisolated(unsafe) var lines: [String] = []
        let previousOutput = Log.output, previousLevel = Log.minLevel
        Log.setLevel(.info)
        Log.output = { line in lock.withLock { lines.append(line) }; previousOutput(line) }
        defer { Log.output = previousOutput; Log.setLevel(previousLevel) }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                                                  allHeldHeaders: true)
            #expect(pairs.isEmpty)
            #expect(association.effects.reason == "association_restoration_unverified")
        }
        let captured = lock.withLock { lines }.filter {
            $0.contains("association_refusal reason=association_restoration_unverified")
        }
        let line = try #require(captured.first, "the failed inverse is logged")
        #expect(line.contains("step=viewport_restore"), "\(line)")
        #expect(line.contains("selection_before=1") && line.contains("selection_after=1"), "\(line)")
        #expect(line.contains("focus_role=AXLayoutItem"), "\(line)")
        let names = f.headers.compactMap {
            f.builder.attributeValue($0, kAXTitleAttribute as String) as? String
        }.filter { !$0.isEmpty }
        #expect(!names.isEmpty && names.allSatisfy { !line.contains($0) }, "no track name in \(line)")
    }
}
