import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// Drives one saga step to a chosen write-path state with a chosen live
/// readback, so classification can be asserted in isolation. The first read is
/// the before-state; every later read is the post-write readback.
private actor StubReadbackExecutor: SagaStepExecutor {
    private let before: Value
    private let readback: Value?
    private let result: StepResult
    private var reads = 0

    init(before: Value, readback: Value?, result: StepResult) {
        self.before = before
        self.readback = readback
        self.result = result
    }

    func run(_ step: SagaStep) async -> StepResult { result }

    func readState(_ step: SagaStep) async -> ObservedState? {
        reads += 1
        let value: Value? = reads == 1 ? before : readback
        guard let value else { return nil }
        return ObservedState(read: SagaReadEvidence(
            readSource: .axTrackHeaderFader,
            provenance: .liveIndependent,
            trackIndex: 0,
            field: "value",
            observed: value,
            sampledAt: "2026-07-17T00:00:00.000Z"
        ))
    }
}

@Suite("Saga value comparator", .serialized)
struct SagaValueComparatorTests {
    private func bind(_ registry: TargetRegistry, index: Int, name: String) async -> TargetReference {
        let descriptor = TargetDescriptor(trackIndex: index, trackName: name)
        return await registry.bind(
            kind: .track,
            descriptor: descriptor,
            fingerprint: descriptor.fingerprint
        )
    }

    private func step(
        _ operationID: OperationID,
        target: TargetReference,
        value: Value
    ) -> SagaStep {
        let valueParameter: String = switch operationID {
        case .tracksRename: "name"
        case .tracksMute, .tracksSolo, .tracksArm: "enabled"
        case .mixerSetVolume: "level_db"
        default: "value"
        }
        return SagaStep(
            operationID: operationID,
            targetRef: target,
            params: [valueParameter: value],
            expectedInverse: SagaExpectedInverse(
                operationID: operationID,
                valueParameter: valueParameter
            )
        )
    }

    /// Runs a single-step plan and returns its verification disposition.
    private func disposition(
        _ operationID: OperationID,
        desired: Value,
        before: Value,
        readback: Value?,
        state: StepResultState,
        key: String
    ) async -> VerificationDisposition? {
        let registry = TargetRegistry()
        let target = await bind(registry, index: 0, name: "Bass")
        let executor = StubReadbackExecutor(
            before: before,
            readback: readback,
            result: StepResult(
                state: state,
                writeBoundaryCrossed: true,
                detail: "stub \(state.rawValue)"
            )
        )
        let outcome = await MutationSaga(
            targetRegistry: registry,
            enabled: true,
            routeAvailable: { _ in true }
        ).execute(
            SagaPlan(
                steps: [step(operationID, target: target, value: desired)],
                idempotencyKey: key
            ),
            executor: executor
        )
        return outcome.journal.first?.verificationEvidence?.disposition
    }

    // MARK: - Unit: the comparator itself

    /// A level is Logic's own text and a verified write stands on exactly the
    /// level asked for, so a neighbouring level is a different level.
    @Test("volume compares the level text exactly")
    func volumeIsExact() {
        #expect(SagaValueComparator.equals(
            observed: .string("-6.0"), expected: .string("-6.0"), op: .mixerSetVolume
        ))
        for neighbour in ["-6.1", "-5.9"] {
            #expect(!SagaValueComparator.equals(
                observed: .string(neighbour), expected: .string("-6.0"), op: .mixerSetVolume
            ))
        }
        #expect(SagaValueComparator.tolerance(for: .mixerSetVolume).comparator == .exact)
        #expect(SagaValueComparator.tolerance(for: .mixerSetVolume).epsilon == nil)
    }

    @Test("volume -∞ equals itself and nothing else")
    func silenceEqualsOnlyItself() {
        #expect(SagaValueComparator.equals(
            observed: .string("-∞"), expected: .string("-∞"), op: .mixerSetVolume
        ))
        let others: [Value] = [
            .string("-95.0"), .string("0.0"), .string("∞"), .string(""), .double(-.infinity),
        ]
        for other in others {
            #expect(!SagaValueComparator.equals(
                observed: other, expected: .string("-∞"), op: .mixerSetVolume
            ))
            #expect(!SagaValueComparator.equals(
                observed: .string("-∞"), expected: other, op: .mixerSetVolume
            ))
        }
    }

    /// A pan request lands on the nearest of Logic's 128 steps, so the readback
    /// may differ from the request by less than 0.01; the step after that may not.
    ///
    /// A value EXACTLY one epsilon away is deliberately not asserted in either
    /// direction: in binary floating point that outcome is an artifact of
    /// decimal-literal representation rather than a decided contract.
    @Test("pan tolerates the nearest step within 0.01 on its -1...1 range")
    func panToleratesTheNearestStep() {
        for near in [0.492, 0.508] {
            #expect(SagaValueComparator.equals(
                observed: .double(near), expected: .double(0.5), op: .mixerSetPan
            ))
        }
        // Clear of the boundary in both directions: a real mismatch.
        // 0.46 was a match under the former epsilon of 0.05.
        for far in [0.46, 0.476, 0.524] {
            #expect(!SagaValueComparator.equals(
                observed: .double(far), expected: .double(0.5), op: .mixerSetPan
            ))
        }
    }

    /// A name is discrete: a trailing space is a different track name to the
    /// operator, and no epsilon may absorb it.
    @Test("rename compares exactly — a trailing space is not a match")
    func renameIsExact() {
        #expect(SagaValueComparator.equals(
            observed: .string("A"), expected: .string("A"), op: .tracksRename
        ))
        #expect(!SagaValueComparator.equals(
            observed: .string("A "), expected: .string("A"), op: .tracksRename
        ))
        #expect(SagaValueComparator.tolerance(for: .tracksRename).comparator == .exact)
        #expect(SagaValueComparator.tolerance(for: .tracksRename).epsilon == nil)
    }

    @Test("toggles compare exactly")
    func togglesAreExact() {
        for op in [OperationID.tracksMute, .tracksSolo, .tracksArm] {
            #expect(SagaValueComparator.tolerance(for: op).comparator == .exact)
            #expect(SagaValueComparator.equals(
                observed: .bool(true), expected: .bool(true), op: op
            ))
            #expect(!SagaValueComparator.equals(
                observed: .bool(false), expected: .bool(true), op: op
            ))
        }
    }

    /// Epsilon is absolute on a normalized range — a relative epsilon would
    /// collapse to zero at pan center, where a step is as wide as elsewhere.
    @Test("epsilon is absolute, not relative")
    func epsilonIsAbsolute() {
        #expect(SagaValueComparator.equals(
            observed: .double(0.008), expected: .double(0.0), op: .mixerSetPan
        ))
        #expect(SagaValueComparator.tolerance(for: .mixerSetPan).comparator == .absoluteEpsilon)
        #expect(SagaValueComparator.tolerance(for: .mixerSetPan).epsilon == 0.01)
    }

    /// A quantized field arriving as a non-numeric is a contract violation, not
    /// a near-miss — it must not be tolerated into a match.
    @Test("epsilon comparison fails closed on non-numeric or unknown operations")
    func epsilonFailsClosedOnNonNumeric() {
        #expect(!SagaValueComparator.equals(
            observed: .string("0.7"), expected: .double(0.7), op: .mixerSetPan
        ))
        #expect(!SagaValueComparator.equals(
            observed: .bool(true), expected: .double(1.0), op: .mixerSetPan
        ))
        // A level is text: the same figure as a number is not that level.
        #expect(!SagaValueComparator.equals(
            observed: .double(-6.0), expected: .string("-6.0"), op: .mixerSetVolume
        ))
        // An operation with no declared tolerance falls back to exact.
        #expect(SagaValueComparator.tolerance(for: .transportPlay).comparator == .exact)
    }

    @Test("comparison evidence records comparator, epsilon, and delta")
    func comparisonEvidenceIsComplete() throws {
        let evidence = SagaValueComparator.evidence(
            observed: .double(0.492), desired: .double(0.5), op: .mixerSetPan
        )
        #expect(evidence.comparator == .absoluteEpsilon)
        #expect(evidence.comparator.rawValue == "abs_eps")
        #expect(evidence.epsilon == 0.01)
        #expect(evidence.desired == .double(0.5))
        #expect(evidence.observed == .double(0.492))
        #expect(evidence.equal)
        let delta = try #require(evidence.delta)
        #expect(abs(delta - 0.008) < 1e-9)

        // Exact comparators carry no epsilon, and string fields carry no delta.
        let level = SagaValueComparator.evidence(
            observed: .string("-6.1"), desired: .string("-6.0"), op: .mixerSetVolume
        )
        #expect(level.comparator == .exact)
        #expect(level.comparator.rawValue == "exact")
        #expect(level.epsilon == nil)
        #expect(level.delta == nil)
        #expect(!level.equal)

        let name = SagaValueComparator.evidence(
            observed: .string("A "), desired: .string("A"), op: .tracksRename
        )
        #expect(name.comparator == .exact)
        #expect(name.epsilon == nil)
        #expect(name.delta == nil)
        #expect(!name.equal)
    }

    // MARK: - Engine: classification through the comparator

    /// A State-B pan write whose live readback is the step nearest to the request
    /// is APPLIED. Exact `==` would not recognize a write that had landed.
    @Test("pan 0.5 readback 0.492 applies; 0.40 is beyond epsilon and did not apply")
    func panEpsilonDiscriminates() async {
        #expect(await disposition(
            .mixerSetPan,
            desired: .double(0.5),
            before: .double(0.40),
            readback: .double(0.492),
            state: .stateB,
            key: "pan-within-eps"
        ) == .applied)

        // Beyond epsilon AND equal to the before-state → the write did not land.
        #expect(await disposition(
            .mixerSetPan,
            desired: .double(0.5),
            before: .double(0.40),
            readback: .double(0.40),
            state: .stateB,
            key: "pan-beyond-eps"
        ) == .notApplied)
    }

    /// The level asked for is the only one that counts as landed. A neighbouring
    /// level is neither the request nor the before-state, so it is `unknown`.
    @Test("volume -6.0 readback -6.0 applies; the neighbouring -6.1 is unknown")
    func volumeReadbackMustBeTheLevelAskedFor() async {
        #expect(await disposition(
            .mixerSetVolume,
            desired: .string("-6.0"),
            before: .string("-12.0"),
            readback: .string("-6.0"),
            state: .stateB,
            key: "volume-exact-applied"
        ) == .applied)

        #expect(await disposition(
            .mixerSetVolume,
            desired: .string("-6.0"),
            before: .string("-12.0"),
            readback: .string("-6.1"),
            state: .stateB,
            key: "volume-neighbour-unknown"
        ) == .unknown)
    }

    /// LPMCP-PRD-004: State A means the dispatcher ALREADY verified the write
    /// against the live surface. A later corroborating read that disagrees is
    /// drift we cannot explain — `unknown`. Demoting it to `notApplied` would
    /// roll back a verified write (the compensate-storm this closes).
    @Test("State A pan with a drifting corroborating read is unknown, never notApplied")
    func stateAPanDriftIsUnknown() async {
        let drifted = await disposition(
            .mixerSetPan,
            desired: .double(0.5),
            before: .double(0.25),
            readback: .double(0.40),
            state: .stateA,
            key: "state-a-pan-drift"
        )
        #expect(drifted == .unknown)
        #expect(drifted != .applied)
        #expect(drifted != .notApplied)

        // Drift all the way back to the before-state is STILL unknown under
        // State-A trust.
        let backToBefore = await disposition(
            .mixerSetPan,
            desired: .double(0.5),
            before: .double(0.25),
            readback: .double(0.25),
            state: .stateA,
            key: "state-a-pan-drift-to-before"
        )
        #expect(backToBefore == .unknown)
        #expect(backToBefore != .applied)
        #expect(backToBefore != .notApplied)
    }

    /// For a level the smallest drift counts: one neighbouring level is enough.
    @Test("State A volume whose corroborating read shows another level is unknown")
    func stateAVolumeDriftIsUnknown() async {
        let drifted = await disposition(
            .mixerSetVolume,
            desired: .string("-6.0"),
            before: .string("-12.0"),
            readback: .string("-6.1"),
            state: .stateA,
            key: "state-a-volume-drift"
        )
        #expect(drifted == .unknown)
        #expect(drifted != .applied)
        #expect(drifted != .notApplied)

        // Drift all the way back to the before-state is STILL unknown under
        // State-A trust.
        let backToBefore = await disposition(
            .mixerSetVolume,
            desired: .string("-6.0"),
            before: .string("-12.0"),
            readback: .string("-12.0"),
            state: .stateA,
            key: "state-a-volume-drift-to-before"
        )
        #expect(backToBefore == .unknown)
        #expect(backToBefore != .applied)
        #expect(backToBefore != .notApplied)
    }

    /// State-A trust does not depend on a corroborating read being available:
    /// the dispatcher's own live verification is sufficient.
    @Test("State A without a corroborating read stays applied")
    func stateAWithoutCorroborationStaysApplied() async {
        #expect(await disposition(
            .mixerSetVolume,
            desired: .string("-6.0"),
            before: .string("-12.0"),
            readback: nil,
            state: .stateA,
            key: "state-a-no-corroboration-volume"
        ) == .applied)
        #expect(await disposition(
            .mixerSetPan,
            desired: .double(0.5),
            before: .double(0.25),
            readback: nil,
            state: .stateA,
            key: "state-a-no-corroboration-pan"
        ) == .applied)
    }

    /// State A + a corroborating read within epsilon is the ordinary pan path.
    @Test("State A with a quantized corroborating read stays applied")
    func stateAWithQuantizedCorroborationStaysApplied() async {
        #expect(await disposition(
            .mixerSetPan,
            desired: .double(0.5),
            before: .double(0.25),
            readback: .double(0.492),
            state: .stateA,
            key: "state-a-quantized"
        ) == .applied)
    }

    @Test("State A volume whose corroborating read shows the same level stays applied")
    func stateAWithSameLevelStaysApplied() async {
        #expect(await disposition(
            .mixerSetVolume,
            desired: .string("-6.0"),
            before: .string("-12.0"),
            readback: .string("-6.0"),
            state: .stateA,
            key: "state-a-same-level"
        ) == .applied)
    }

    /// A State-B rename whose readback differs only by a trailing space did NOT
    /// apply — no epsilon exists to absorb it.
    @Test("rename readback with a trailing space does not classify applied")
    func renameTrailingSpaceIsNotApplied() async {
        let result = await disposition(
            .tracksRename,
            desired: .string("A"),
            before: .string("Bass"),
            readback: .string("A "),
            state: .stateB,
            key: "rename-trailing-space"
        )
        #expect(result != .applied)
        #expect(result == .unknown)
    }

    // MARK: - Engine: the ambiguous epsilon zone

    /// The epsilon that fixed the false-rollback opened a mirrored hole: when
    /// `|desired - before| <= epsilon`, a readback matches BOTH. Here the write
    /// FAILED (State B) and the surface never moved off -1.0 — but -1.0 is
    /// within the pan epsilon (0.01) of the desired -0.992. Checking desired
    /// first called that `applied`: a false success on a failed write, with no
    /// compensation. Exact `==` never had this failure.
    @Test("pan write that failed inside the epsilon zone is unknown, never applied")
    func ambiguousPanZoneIsUnknownNotApplied() async {
        let result = await disposition(
            .mixerSetPan,
            desired: .double(-0.992),
            before: .double(-1.0),
            readback: .double(-1.0),
            state: .stateB,
            key: "pan-ambiguous-zone"
        )
        #expect(result == .unknown)
        #expect(result != .applied)
    }

    /// The ambiguous zone must reconcile as UNCERTAIN, not as a success. Pre-fix
    /// the step was booked `applied`, compensation "restored" a surface that had
    /// never moved, and the plan reported `fullyCompensated` — a clean-rollback
    /// claim built on a write nobody observed land.
    @Test("ambiguous-zone plan reconciles as rollbackUncertain, not a clean rollback")
    func ambiguousZonePlanIsRollbackUncertain() async throws {
        let registry = TargetRegistry()
        let target = await bind(registry, index: 0, name: "Bass")
        let executor = StubReadbackExecutor(
            before: .double(-1.0),
            readback: .double(-1.0),
            result: StepResult(state: .stateB, writeBoundaryCrossed: true, detail: "stub B")
        )
        let outcome = await MutationSaga(
            targetRegistry: registry,
            enabled: true,
            routeAvailable: { _ in true }
        ).execute(
            SagaPlan(
                steps: [step(.mixerSetPan, target: target, value: .double(-0.992))],
                idempotencyKey: "pan-ambiguous-zone-outcome"
            ),
            executor: executor
        )
        #expect(outcome.state == .rollbackUncertain)
        #expect(outcome.state != .fullyCompensated)
        #expect(!outcome.complete)
        #expect(outcome.stateHistory.contains(.reconciling))
        let record = try #require(outcome.journal.first)
        #expect(record.verificationEvidence?.disposition == .unknown)
        #expect(record.compensationEvidence?.disposition == .uncertain)
    }

    /// A level has no ambiguous zone: even one neighbouring level apart, a
    /// readback of the before-state says plainly that the write did not land.
    @Test("volume write that failed one level away is notApplied, never applied")
    func failedNeighbouringVolumeWriteIsNotApplied() async {
        let result = await disposition(
            .mixerSetVolume,
            desired: .string("-6.1"),
            before: .string("-6.0"),
            readback: .string("-6.0"),
            state: .stateB,
            key: "volume-failed-neighbour"
        )
        #expect(result == .notApplied)
        #expect(result != .applied)
    }

    /// Control: outside the ambiguous zone a failed write still reads as the
    /// before-state and is unambiguously `notApplied` — not every failed write
    /// is `unknown`. -0.96 from -1.0 lay inside the former epsilon of 0.05.
    @Test("failed write outside the epsilon zone still classifies notApplied")
    func unambiguousFailedWriteStaysNotApplied() async {
        #expect(await disposition(
            .mixerSetPan,
            desired: .double(0.8),
            before: .double(0.2),
            readback: .double(0.2),
            state: .stateB,
            key: "pan-unambiguous-not-applied"
        ) == .notApplied)
        #expect(await disposition(
            .mixerSetPan,
            desired: .double(-0.96),
            before: .double(-1.0),
            readback: .double(-1.0),
            state: .stateB,
            key: "pan-near-unambiguous-not-applied"
        ) == .notApplied)
        #expect(await disposition(
            .mixerSetVolume,
            desired: .string("-6.0"),
            before: .string("-12.0"),
            readback: .string("-12.0"),
            state: .stateB,
            key: "volume-unambiguous-not-applied"
        ) == .notApplied)
    }

    /// Control: a write the surface DID take, far from the before-state, has no
    /// ambiguity to resolve and stays `applied`.
    @Test("landed write outside the epsilon zone still classifies applied")
    func unambiguousLandedWriteStaysApplied() async {
        #expect(await disposition(
            .mixerSetPan,
            desired: .double(0.8),
            before: .double(0.2),
            readback: .double(0.8),
            state: .stateB,
            key: "pan-unambiguous-applied"
        ) == .applied)
    }

    /// Runs a State-B single-step plan and returns the comparison it recorded.
    private func recordedComparison(
        _ operationID: OperationID,
        desired: Value,
        before: Value,
        readback: Value,
        key: String
    ) async -> SagaComparisonEvidence? {
        let registry = TargetRegistry()
        let target = await bind(registry, index: 0, name: "Bass")
        let executor = StubReadbackExecutor(
            before: before,
            readback: readback,
            result: StepResult(state: .stateB, writeBoundaryCrossed: true, detail: "stub B")
        )
        let outcome = await MutationSaga(
            targetRegistry: registry,
            enabled: true,
            routeAvailable: { _ in true }
        ).execute(
            SagaPlan(
                steps: [step(operationID, target: target, value: desired)],
                idempotencyKey: key
            ),
            executor: executor
        )
        return outcome.journal.first?.verificationEvidence?.comparison
    }

    @Test("verification evidence carries the comparator that decided it")
    func verificationEvidenceCarriesComparator() async throws {
        let pan = try #require(await recordedComparison(
            .mixerSetPan,
            desired: .double(0.5),
            before: .double(0.25),
            readback: .double(0.492),
            key: "verification-comparator-evidence-pan"
        ))
        #expect(pan.comparator == .absoluteEpsilon)
        #expect(pan.epsilon == 0.01)
        #expect(pan.desired == .double(0.5))
        #expect(pan.observed == .double(0.492))
        let delta = try #require(pan.delta)
        #expect(abs(delta - 0.008) < 1e-9)
        #expect(pan.equal)

        let volume = try #require(await recordedComparison(
            .mixerSetVolume,
            desired: .string("-6.0"),
            before: .string("-12.0"),
            readback: .string("-6.0"),
            key: "verification-comparator-evidence-volume"
        ))
        #expect(volume.comparator == .exact)
        #expect(volume.epsilon == nil)
        #expect(volume.delta == nil)
        #expect(volume.desired == .string("-6.0"))
        #expect(volume.observed == .string("-6.0"))
        #expect(volume.equal)
    }
}
