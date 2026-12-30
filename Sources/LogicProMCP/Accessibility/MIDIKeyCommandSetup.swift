import Foundation

/// Consent-gated orchestration for the first verified MIDI Key Command binding.
///
/// The runtime owns all UI interaction and must return only after its Key Commands
/// surface has been cleaned up. This type decides when an observed label is enough
/// to check, when Learn is permitted, and when functional background execution may
/// promote one operation to process-local readiness.
enum MIDIKeyCommandSetup {
    enum Mode: String, Equatable, Sendable {
        case check
        case apply
    }

    enum Inspection: String, Equatable, Sendable {
        case missing
        case matchingLabelUnverifiedSource = "matching_label_unverified_source"
        case conflicting
        case provisional
        case unknownCommand = "unknown_command"
        case unreadable
        case ambiguous
        /// Only another surface's assignments are listed; ours is absent, so apply learns beside them.
        case otherSurfaceAssignment = "other_surface_assignment"
    }

    enum CheckResult: Equatable, Sendable {
        case inspected([Inspection])
        case failed(stage: String, cleanupConfirmed: Bool)
    }

    enum LearnResult: Equatable, Sendable {
        case learnedAndObserved(MIDIKeyCommandLearnSession.Proof)
        case conflict(cleanupConfirmed: Bool, writeAttempted: Bool)
        case failed(stage: String, cleanupConfirmed: Bool, writeAttempted: Bool)
    }

    enum BackgroundVerification: Equatable, Sendable {
        case verifiedAndRestored
        case noObservedEffect
        case focusChangedDuringExecution
        case effectObservedRestoreFailed
        case transportFailure(writeAttempted: Bool, cleanupConfirmed: Bool)
    }

    struct Reading: Equatable, Sendable {
        let operation: String
        let inspection: Inspection
    }

    enum Outcome: Equatable, Sendable {
        case consentRequired
        case checked([Reading])
        case verified
        case failed(stage: String, cleanupConfirmed: Bool, writeAttempted: Bool)
    }

    struct Runtime: Sendable {
        let inspect: @Sendable ([MIDIKeyCommandBindingCatalog.Entry]) async -> CheckResult
        let learn: @Sendable (MIDIKeyCommandBindingCatalog.Entry) async -> LearnResult
        let verifyBackgroundExecution: @Sendable (
            MIDIKeyCommandBindingCatalog.Entry
        ) async -> BackgroundVerification
        /// Atomically validates the caller's ownership and records readiness.
        /// Returns false when ownership or the destination channel changed.
        let recordVerifiedIfOwned: @Sendable (String) async -> Bool
        let permitsMutation: @Sendable () -> Bool

        init(
            inspect: @escaping @Sendable ([MIDIKeyCommandBindingCatalog.Entry]) async -> CheckResult,
            learn: @escaping @Sendable (MIDIKeyCommandBindingCatalog.Entry) async -> LearnResult,
            verifyBackgroundExecution: @escaping @Sendable (
                MIDIKeyCommandBindingCatalog.Entry
            ) async -> BackgroundVerification,
            recordVerifiedIfOwned: @escaping @Sendable (String) async -> Bool,
            permitsMutation: @escaping @Sendable () -> Bool
        ) {
            self.inspect = inspect
            self.learn = learn
            self.verifyBackgroundExecution = verifyBackgroundExecution
            self.recordVerifiedIfOwned = recordVerifiedIfOwned
            self.permitsMutation = permitsMutation
        }
    }

    static func catalogMatches(_ mapping: [String: UInt8], checkingSplit: Bool = false) -> Bool {
        let splitMapped = mapping[MIDIKeyCommandBindingCatalog.split.operation] != nil
        return MIDIKeyCommandBindingCatalog.disagreements(
            with: mapping, includingSplit: checkingSplit || splitMapped
        ).isEmpty
    }

    static func run(
        consent: Bool,
        mode: Mode,
        runtime: Runtime,
        checkingSplit: Bool = false,
        mapping: [String: UInt8] = MIDIKeyCommandsChannel.mappingTable
    ) async -> Outcome {
        guard consent else { return .consentRequired }
        guard runtime.permitsMutation() else {
            return .failed(
                stage: "ownership_lost",
                cleanupConfirmed: true,
                writeAttempted: false
            )
        }
        guard let entry = MIDIKeyCommandBindingCatalog.entries.first else {
            return .failed(stage: "catalog_empty", cleanupConfirmed: true, writeAttempted: false)
        }

        var writeAttempted = false
        var learnedBindingPersisted = false
        let catalog = MIDIKeyCommandBindingCatalog.checkEntries + (checkingSplit ? [MIDIKeyCommandBindingCatalog.split] : [])
        let targets = mode == .check ? catalog : [entry]
        guard catalogMatches(mapping, checkingSplit: checkingSplit) else {
            return .failed(stage: "catalog_mapping", cleanupConfirmed: true, writeAttempted: false)
        }
        let checkResult = await runtime.inspect(targets)
        let inspection: Inspection
        switch checkResult {
        case .inspected(let values):
            guard values.count == targets.count, let first = values.first else {
                return .failed(stage: "incomplete_catalog", cleanupConfirmed: true, writeAttempted: false)
            }
            if mode == .check {
                return .checked(zip(targets, values).map { Reading(operation: $0.operation, inspection: $1) })
            }
            inspection = first
        case .failed(let stage, let cleanupConfirmed):
            return .failed(
                stage: stage,
                cleanupConfirmed: cleanupConfirmed,
                writeAttempted: false
            )
        }

        switch inspection {
        case .missing, .otherSurfaceAssignment:
            guard runtime.permitsMutation() else {
                return .failed(
                    stage: "ownership_lost",
                    cleanupConfirmed: true,
                    writeAttempted: writeAttempted
                )
            }
            switch await runtime.learn(entry) {
            case .learnedAndObserved(let proof):
                guard proof.entry == entry else {
                    return .failed(stage: "learn_wrong_entry", cleanupConfirmed: false, writeAttempted: true)
                }
                writeAttempted = true
                learnedBindingPersisted = true
                break
            case .conflict(let cleanupConfirmed, let learnWriteAttempted):
                return .failed(
                    stage: "binding_conflict",
                    cleanupConfirmed: cleanupConfirmed,
                    writeAttempted: learnWriteAttempted
                )
            case .failed(let stage, let cleanupConfirmed, let learnWriteAttempted):
                return .failed(
                    stage: stage,
                    cleanupConfirmed: cleanupConfirmed,
                    writeAttempted: learnWriteAttempted
                )
            }

        case .matchingLabelUnverifiedSource:
            break

        case .conflicting:
            return .failed(stage: "binding_conflict", cleanupConfirmed: true, writeAttempted: false)
        case .provisional:
            return .failed(stage: "binding_provisional", cleanupConfirmed: true, writeAttempted: false)
        case .unknownCommand:
            return .failed(stage: "command_unavailable", cleanupConfirmed: true, writeAttempted: false)
        case .unreadable:
            return .failed(stage: "binding_unreadable", cleanupConfirmed: true, writeAttempted: false)
        case .ambiguous:
            return .failed(stage: "command_ambiguous", cleanupConfirmed: true, writeAttempted: false)
        }

        guard runtime.permitsMutation() else {
            return .failed(
                stage: "ownership_lost",
                cleanupConfirmed: !learnedBindingPersisted,
                writeAttempted: writeAttempted
            )
        }
        switch await runtime.verifyBackgroundExecution(entry) {
        case .verifiedAndRestored:
            writeAttempted = true
            guard runtime.permitsMutation() else {
                return .failed(
                    stage: "ownership_lost",
                    cleanupConfirmed: !learnedBindingPersisted,
                    writeAttempted: writeAttempted
                )
            }
            guard await runtime.recordVerifiedIfOwned(entry.operation) else {
                return .failed(
                    stage: "readiness_rejected",
                    cleanupConfirmed: !learnedBindingPersisted,
                    writeAttempted: writeAttempted
                )
            }
            return .verified
        case .noObservedEffect:
            return .failed(
                stage: "background_verify",
                cleanupConfirmed: !learnedBindingPersisted,
                writeAttempted: true
            )
        case .focusChangedDuringExecution:
            return .failed(stage: "background_focus", cleanupConfirmed: false, writeAttempted: true)
        case .effectObservedRestoreFailed:
            return .failed(stage: "background_restore", cleanupConfirmed: false, writeAttempted: true)
        case .transportFailure(let verificationWriteAttempted, let verificationCleanupConfirmed):
            return .failed(
                stage: "background_transport",
                cleanupConfirmed: verificationCleanupConfirmed && !learnedBindingPersisted,
                writeAttempted: writeAttempted || verificationWriteAttempted
            )
        }
    }
}
