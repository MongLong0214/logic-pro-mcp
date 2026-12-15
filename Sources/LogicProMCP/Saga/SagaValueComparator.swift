import Foundation
import MCP

/// How a saga decides that an observed value matches an expected one.
///
/// LPMCP-PRD-004: saga classification used to be EXACT `==` on doubles that
/// Logic only exposes to AX in quantized detents (the mixer fader moves in
/// ~10-raw-unit steps). A verified write of `0.7` reads back as `0.699…`, and
/// exact equality then called it `notApplied` — a false rollback of a write
/// that actually landed. Comparison is therefore per-operation: exact where the
/// domain is discrete (strings, bools), absolute-epsilon where the surface
/// quantizes (volume, pan).
enum SagaComparator: String, Codable, Equatable, Sendable {
    case exact
    case absoluteEpsilon = "abs_eps"
}

/// The comparison contract for one operation.
///
/// The epsilon is ABSOLUTE, never relative: both quantized fields are already
/// normalized (volume 0...1, pan -1...1), so a relative epsilon would shrink to
/// nothing near zero — exactly where a pan detent still spans 0.05 — and a
/// centred pan could never verify.
struct SagaTolerance: Codable, Equatable, Sendable {
    let comparator: SagaComparator
    let epsilon: Double?

    static let exact = SagaTolerance(comparator: .exact, epsilon: nil)

    static func absoluteEpsilon(_ epsilon: Double) -> SagaTolerance {
        SagaTolerance(comparator: .absoluteEpsilon, epsilon: epsilon)
    }
}

/// Serialized proof of HOW a saga decision was reached, so an operator reading
/// the journal can tell an epsilon-tolerated match from an exact one.
struct SagaComparisonEvidence: Codable, Equatable, Sendable {
    let comparator: SagaComparator
    let epsilon: Double?
    let desired: Value?
    let observed: Value?
    let delta: Double?
    let equal: Bool
    var unit: String? = nil
}

/// The single decision point for saga value equality.
///
/// Operation tolerance supports write classification and restore verification;
/// inverse ownership instead compares actual observed states exactly. State-A
/// dispatcher trust is handled by `MutationSaga.classifyVerifiedWrite`.
enum SagaValueComparator {
    static func evidence(observedState: ObservedState?, desired: Value?, step: SagaStep) -> SagaComparisonEvidence {
        if step.operationID == .pluginsSetEQBandVerified {
            return SelectedEQParameterSaga.comparison(observedState, desired: desired, step: step)
        }
        return evidence(observed: observedState?.value, desired: desired, step: step)
    }
    static func equals(observed: Value, expected: Value, step: SagaStep) -> Bool {
        guard step.operationID == .pluginsSetParamVerified else {
            return equals(observed: observed, expected: expected, op: step.operationID)
        }
        if step.params["param"]?.stringValue == "threshold",
           let epsilon = CompressorParameterSaga.tolerance(step).epsilon,
           let left = numeric(observed), let right = numeric(expected), left.isFinite, right.isFinite {
            return abs(left - right) <= epsilon
        }
        return ownershipEvidence(observed: observed, desired: expected).equal
    }

    static func evidence(observed: Value?, desired: Value?, step: SagaStep) -> SagaComparisonEvidence {
        guard step.operationID == .pluginsSetParamVerified else {
            return evidence(observed: observed, desired: desired, op: step.operationID)
        }
        let tolerance = CompressorParameterSaga.tolerance(step)
        let equal = observed.flatMap { observed in desired.map { equals(observed: observed, expected: $0, step: step) } } ?? false
        return SagaComparisonEvidence(comparator: tolerance.comparator, epsilon: tolerance.epsilon,
            desired: desired, observed: observed, delta: delta(observed: observed, expected: desired), equal: equal)
    }
    /// The declared tolerance for `op`. Unknown operations fall back to
    /// `exact` — fail-closed: an operation nobody declared a tolerance for
    /// must not silently inherit a permissive epsilon.
    static func tolerance(for op: OperationID) -> SagaTolerance {
        MutationSaga.tolerance(for: op) ?? .exact
    }

    static func equals(observed: Value, expected: Value, op: OperationID) -> Bool {
        let tolerance = tolerance(for: op)
        switch tolerance.comparator {
        case .exact:
            if op == .tracksRename {
                guard case .string(let name) = expected else { return false }
                return matchesName(observed, name)
            }
            return observed == expected
        case .absoluteEpsilon:
            // Fail closed on a missing epsilon or a non-numeric value: a
            // quantized field that arrives as a string/bool is a contract
            // violation, not a match.
            guard let epsilon = tolerance.epsilon,
                  let observedNumber = numeric(observed),
                  let expectedNumber = numeric(expected),
                  observedNumber.isFinite,
                  expectedNumber.isFinite else {
                return false
            }
            return abs(observedNumber - expectedNumber) <= epsilon
        }
    }

    // The rename writer and the canonical preview distinguish composed and
    // decomposed spellings. Swift String equality would conflate them.
    static func matchesName(_ value: Value?, _ name: String) -> Bool {
        guard case .string(let actual)? = value else { return false }
        return actual.utf8.elementsEqual(name.utf8)
    }

    /// Absolute difference between two numeric values, or nil when either side
    /// is absent/non-numeric (string and bool fields have no meaningful delta).
    static func delta(observed: Value?, expected: Value?) -> Double? {
        guard let observed,
              let expected,
              let observedNumber = numeric(observed),
              let expectedNumber = numeric(expected),
              observedNumber.isFinite,
              expectedNumber.isFinite else {
            return nil
        }
        return abs(observedNumber - expectedNumber)
    }

    static func evidence(
        observed: Value?,
        desired: Value?,
        op: OperationID
    ) -> SagaComparisonEvidence {
        let tolerance = tolerance(for: op)
        let equal: Bool
        if let observed, let desired {
            equal = equals(observed: observed, expected: desired, op: op)
        } else {
            equal = false
        }
        return SagaComparisonEvidence(
            comparator: tolerance.comparator,
            epsilon: tolerance.epsilon,
            desired: desired,
            observed: observed,
            delta: delta(observed: observed, expected: desired),
            equal: equal
        )
    }

    /// An actual owned after-state is not a requested value needing detent tolerance.
    static func ownershipEvidence(observed: Value?, desired: Value?) -> SagaComparisonEvidence {
        let equal: Bool
        switch (observed, desired) {
        case (.double(let observed)?, .double(let desired)?):
            equal = observed.isFinite && desired.isFinite && observed == desired
        case (.int(let observed)?, .int(let desired)?):
            equal = observed == desired
        case (.bool(let observed)?, .bool(let desired)?):
            equal = observed == desired
        case (.string(let observed)?, .string(let desired)?):
            equal = observed.utf8.elementsEqual(desired.utf8)
        default:
            equal = false
        }
        return SagaComparisonEvidence(comparator: .exact, epsilon: nil,
            desired: desired, observed: observed,
            delta: delta(observed: observed, expected: desired), equal: equal)
    }

    private static func numeric(_ value: Value) -> Double? {
        switch value {
        case .double(let double): double
        case .int(let int): Double(int)
        default: nil
        }
    }
}
