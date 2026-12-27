import Foundation
import Testing
@testable import LogicProMCP

private actor MIDISetupProbe {
    var inspections = 0
    var learns = 0
    var verifications = 0
    var recorded: [String] = []

    func inspected() { inspections += 1 }
    func learned() { learns += 1 }
    func verified() { verifications += 1 }
    func record(_ operation: String) { recorded.append(operation) }
}

private func midiSetupRuntime(
    probe: MIDISetupProbe,
    inspection: MIDIKeyCommandSetup.Inspection,
    learn: MIDIKeyCommandSetup.LearnResult? = nil,
    verification: MIDIKeyCommandSetup.BackgroundVerification = .verifiedAndRestored,
    recordAccepted: Bool = true,
    permitsMutation: @escaping @Sendable () -> Bool = { true }
) -> MIDIKeyCommandSetup.Runtime {
    MIDIKeyCommandSetup.Runtime(
        inspect: { entries in
            await probe.inspected()
            return .inspected(entries.map { _ in inspection })
        },
        learn: { entry in
            await probe.learned()
            if let learn { return learn }
            return await MIDILearnFixture().run(entry)
        },
        verifyBackgroundExecution: { _ in
            await probe.verified()
            return verification
        },
        recordVerifiedIfOwned: { operation in
            guard recordAccepted else { return false }
            await probe.record(operation)
            return true
        },
        permitsMutation: permitsMutation
    )
}

@Test func midiSetupRefusesBeforeInspectionWithoutConsent() async {
    let probe = MIDISetupProbe()
    let runtime = midiSetupRuntime(probe: probe, inspection: .missing)

    let outcome = await MIDIKeyCommandSetup.run(consent: false, mode: .apply, runtime: runtime)

    #expect(outcome == .consentRequired)
    #expect(await probe.inspections == 0)
    #expect(await probe.learns == 0)
    #expect(await probe.verifications == 0)
    #expect(await probe.recorded.isEmpty)
}

@Test(arguments: [MIDIKeyCommandSetup.Mode.check, .apply])
func midiSetupRejectsRegionMappingBeforeInspection(mode: MIDIKeyCommandSetup.Mode) async throws {
    for (operation, cc) in [("fixture.command", UInt8(81)), ("region.toggle_loop", 119)] {
        var mapping = MIDIKeyCommandsChannel.mappingTable
        try #require(!mapping.values.contains(cc))
        mapping[operation] = cc
        let probe = MIDISetupProbe()
        let outcome = await MIDIKeyCommandSetup.run(
            consent: true, mode: mode,
            runtime: midiSetupRuntime(probe: probe, inspection: .missing),
            mapping: mapping
        )

        #expect(outcome == .failed(stage: "catalog_mapping", cleanupConfirmed: true, writeAttempted: false))
        #expect(await probe.inspections == 0)
        #expect(await probe.learns == 0)
        #expect(await probe.verifications == 0)
        #expect(await probe.recorded.isEmpty)
    }
}

@Test func midiSetupCheckNeverLearnsVerifiesOrMarksReady() async {
    let probe = MIDISetupProbe()
    let runtime = midiSetupRuntime(probe: probe, inspection: .matchingLabelUnverifiedSource)

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .check, runtime: runtime)

    #expect(outcome == .checked(MIDIKeyCommandBindingCatalog.checkEntries.map {
        .init(operation: $0.operation, inspection: .matchingLabelUnverifiedSource)
    }))
    #expect(await probe.inspections == 1)
    #expect(await probe.learns == 0)
    #expect(await probe.verifications == 0)
    #expect(await probe.recorded.isEmpty)
}

@Test func midiSetupCheckPreservesDriverFailureAndCleanupState() async {
    let runtime = MIDIKeyCommandSetup.Runtime(
        inspect: { _ in
            .failed(stage: "key_commands_window_unreadable", cleanupConfirmed: false)
        },
        learn: { _ in .failed(stage: "unexpected_learn", cleanupConfirmed: false, writeAttempted: true) },
        verifyBackgroundExecution: { _ in .noObservedEffect },
        recordVerifiedIfOwned: { _ in false },
        permitsMutation: { true }
    )

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .check, runtime: runtime)

    #expect(outcome == .failed(
        stage: "key_commands_window_unreadable",
        cleanupConfirmed: false,
        writeAttempted: false
    ))
}

@Test func midiSetupConsentRefusalIsTerminalAndWriteFreeBeforeDispatch() throws {
    let refusal = try #require(SystemDispatcher.setupMIDIKeyCommandsConsentRequiredResult([
        "consent": .string("false"),
    ]))
    let body = try #require(sharedJSONObject(sharedToolText(refusal)))

    #expect(body["state"] as? String == "C")
    #expect(body["error"] as? String == "consent_required")
    #expect(body["stage"] as? String == "consent")
    let writeAttempted = try #require(body["write_attempted"] as? Bool)
    let configurationWriteAttempted = try #require(body["configuration_write_attempted"] as? Bool)
    let terminal = try #require(body["terminal"] as? Bool)
    #expect(!writeAttempted)
    #expect(!configurationWriteAttempted)
    #expect(terminal)
    #expect(body["terminal_scope"] as? String == "mcp_request_only")
    #expect(body["trace_id"] == nil)
    #expect(SystemDispatcher.setupMIDIKeyCommandsConsentRequiredResult([
        "consent": .string("true"),
    ]) == nil)
}

@Test func midiSetupPublicContractRequiresConsentAndExplicitMode() throws {
    let contract = try #require(
        OperationRegistry.parameterContracts[.systemSetupMIDIKeyCommands]
    )
    let consent = try #require(contract.params["consent"])
    let mode = try #require(contract.params["mode"])

    #expect(Set(contract.params.keys) == ["consent", "mode"])
    #expect(consent.kind == .string)
    #expect(consent.allowed == ["true"])
    #expect(mode.kind == .string)
    #expect(mode.allowed == ["check", "apply"])
    #expect(contract.required == [["consent"], ["mode"]])
}

@Test func midiSetupServerRefusesConsentBeforeStrictParameterValidation() async throws {
    let server = LogicProServer(pollerRuntime: .fastTest)
    let handlers = await server.makeHandlers()
    let result = await handlers.callTool(.init(
        name: "logic_system",
        arguments: [
            "command": .string("setup_midi_key_commands"),
            "params": .object([
                "consent": .string("false"),
                "unexpected": .string("must not reach strict validation"),
            ]),
        ]
    ))
    let body = try #require(sharedJSONObject(sharedToolText(result)))

    #expect(body["error"] as? String == "consent_required")
    #expect(body["stage"] as? String == "consent")
    #expect(body["trace_id"] == nil)
    let writeAttempted = try #require(body["write_attempted"] as? Bool)
    #expect(!writeAttempted)
}

@Test func midiSetupDispatcherRefusesDuplicateOperationsWithoutPublishingPartialResults() async throws {
    let result = await SystemDispatcher.handle(
        command: "setup_midi_key_commands",
        params: ["consent": .string("true"), "mode": .string("check")],
        router: ChannelRouter(),
        cache: StateCache(),
        midiKeyCommandSetup: { _, _ in
            .checked([
                .init(operation: "edit.undo", inspection: .matchingLabelUnverifiedSource),
                .init(operation: "edit.undo", inspection: .conflicting),
            ])
        }
    )
    let body = try #require(sharedJSONObject(sharedToolText(result)))
    #expect(body["state"] as? String == "C")
    #expect(body["stage"] as? String == "duplicate_operation")
    #expect(body["inspections"] == nil)
    #expect(body["bound_operations"] == nil)
    let attempted = try #require(body["write_attempted"] as? Bool)
    #expect(!attempted)
}

@Test func midiSetupDispatcherKeepsMatchingLabelSourceUnverified() async throws {
    let result = await SystemDispatcher.handle(
        command: "setup_midi_key_commands",
        params: ["consent": .string("true"), "mode": .string("check")],
        router: ChannelRouter(),
        cache: StateCache(),
        midiKeyCommandSetup: { consent, mode in
            #expect(consent)
            #expect(mode == .check)
            return .checked([
                .init(operation: "transport.toggle_metronome", inspection: .matchingLabelUnverifiedSource),
                .init(operation: "edit.bounce_in_place", inspection: .conflicting),
                .init(operation: "edit.undo", inspection: .missing),
            ])
        }
    )
    let body = try #require(sharedJSONObject(sharedToolText(result)))

    #expect(body["state"] as? String == "B")
    #expect(body["reason"] as? String == "readback_unavailable")
    #expect(body["operation"] as? String == "system.setup_midi_key_commands")
    #expect(body["mode"] as? String == "check")
    let verified = try #require(body["verified"] as? Bool)
    let writeAttempted = try #require(body["write_attempted"] as? Bool)
    let configurationWriteAttempted = try #require(body["configuration_write_attempted"] as? Bool)
    let cleanupConfirmed = try #require(body["cleanup_confirmed"] as? Bool)
    #expect(!verified)
    #expect(!writeAttempted)
    #expect(!configurationWriteAttempted)
    #expect(cleanupConfirmed)
    #expect(body["bound_operations"] as? [String] == [])
    #expect(body["catalog_count"] as? Int == 3)
    #expect(body["inspection_only_operations"] as? [String] == ["edit.bounce_in_place", "edit.undo"])
    #expect(body["conflicting_operations"] as? [String] == ["edit.bounce_in_place"])
    #expect(body["missing_operations"] as? [String] == ["edit.undo"])
    #expect((body["inspections"] as? [String: String])?["edit.undo"] == "missing")
    #expect(body["source_unverified_operations"] as? [String] == ["transport.toggle_metronome"])
}

@Test func midiSetupDispatcherPreservesFailureStageAndCleanupState() async throws {
    let result = await SystemDispatcher.handle(
        command: "setup_midi_key_commands",
        params: ["consent": .string("true"), "mode": .string("check")],
        router: ChannelRouter(),
        cache: StateCache(),
        midiKeyCommandSetup: { _, _ in
            .failed(
                stage: "close_key_commands",
                cleanupConfirmed: false,
                writeAttempted: false
            )
        }
    )
    let body = try #require(sharedJSONObject(sharedToolText(result)))

    #expect(body["state"] as? String == "C")
    #expect(body["error"] as? String == "readback_unavailable")
    #expect(body["stage"] as? String == "close_key_commands")
    let cleanupConfirmed = try #require(body["cleanup_confirmed"] as? Bool)
    let writeAttempted = try #require(body["write_attempted"] as? Bool)
    let safeToRetry = try #require(body["safe_to_retry"] as? Bool)
    let humanInterventionRequired = try #require(body["human_intervention_required"] as? Bool)
    #expect(!cleanupConfirmed)
    #expect(!writeAttempted)
    #expect(!safeToRetry)
    #expect(humanInterventionRequired)
}

@Test func midiSetupApplyLearnsMissingBindingThenRequiresBackgroundVerificationAndRestore() async {
    let probe = MIDISetupProbe()
    let runtime = midiSetupRuntime(probe: probe, inspection: .missing)

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .apply, runtime: runtime)

    #expect(outcome == .verified)
    #expect(await probe.inspections == 1)
    #expect(await probe.learns == 1)
    #expect(await probe.verifications == 1)
    #expect(await probe.recorded == ["transport.toggle_metronome"])
}

@Test func midiSetupMatchingLabelStillNeedsOwnedPortFunctionalVerification() async {
    let probe = MIDISetupProbe()
    let runtime = midiSetupRuntime(
        probe: probe,
        inspection: .matchingLabelUnverifiedSource,
        verification: .noObservedEffect
    )

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .apply, runtime: runtime)

    #expect(outcome == .failed(
        stage: "background_verify",
        cleanupConfirmed: true,
        writeAttempted: true
    ))
    #expect(await probe.learns == 0)
    #expect(await probe.verifications == 1)
    #expect(await probe.recorded.isEmpty)
}

@Test func midiSetupNeverMarksReadyWhenFocusChangedDuringExecutionInterval() async {
    let probe = MIDISetupProbe()
    let runtime = midiSetupRuntime(
        probe: probe,
        inspection: .matchingLabelUnverifiedSource,
        verification: .focusChangedDuringExecution
    )

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .apply, runtime: runtime)

    #expect(outcome == .failed(
        stage: "background_focus",
        cleanupConfirmed: false,
        writeAttempted: true
    ))
    #expect(await probe.recorded.isEmpty)
}

@Test func midiSetupNeverMarksReadyWhenRestorationIsUnconfirmed() async {
    let probe = MIDISetupProbe()
    let runtime = midiSetupRuntime(
        probe: probe,
        inspection: .missing,
        verification: .effectObservedRestoreFailed
    )

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .apply, runtime: runtime)

    #expect(outcome == .failed(
        stage: "background_restore",
        cleanupConfirmed: false,
        writeAttempted: true
    ))
    #expect(await probe.recorded.isEmpty)
}

@Test func midiSetupLostGateAfterInspectionPerformsNoLearnOrVerification() async {
    let probe = MIDISetupProbe()
    final class Permit: @unchecked Sendable {
        private let lock = NSLock()
        private var reads = 0
        func next() -> Bool {
            lock.lock(); defer { lock.unlock() }
            reads += 1
            return reads == 1
        }
    }
    let permit = Permit()
    let runtime = midiSetupRuntime(
        probe: probe,
        inspection: .missing,
        permitsMutation: { permit.next() }
    )

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .apply, runtime: runtime)

    #expect(outcome == .failed(
        stage: "ownership_lost",
        cleanupConfirmed: true,
        writeAttempted: false
    ))
    #expect(await probe.inspections == 1)
    #expect(await probe.learns == 0)
    #expect(await probe.verifications == 0)
    #expect(await probe.recorded.isEmpty)
}

@Test func midiSetupTransportFailureAfterPossibleDeliveryRetainsUncertainWriteReceipt() async {
    let probe = MIDISetupProbe()
    let runtime = midiSetupRuntime(
        probe: probe,
        inspection: .matchingLabelUnverifiedSource,
        verification: .transportFailure(writeAttempted: true, cleanupConfirmed: false)
    )

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .apply, runtime: runtime)

    #expect(outcome == .failed(
        stage: "background_transport",
        cleanupConfirmed: false,
        writeAttempted: true
    ))
    #expect(await probe.recorded.isEmpty)
}

@Test func midiSetupRejectedReadinessPromotionDoesNotClaimVerification() async {
    let probe = MIDISetupProbe()
    let runtime = midiSetupRuntime(
        probe: probe,
        inspection: .matchingLabelUnverifiedSource,
        recordAccepted: false
    )

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .apply, runtime: runtime)

    #expect(outcome == .failed(
        stage: "readiness_rejected",
        cleanupConfirmed: true,
        writeAttempted: true
    ))
    #expect(await probe.verifications == 1)
    #expect(await probe.recorded.isEmpty)
}

@Test func midiSetupLearnConflictPreservesNoWriteReceipt() async {
    let probe = MIDISetupProbe()
    let runtime = midiSetupRuntime(
        probe: probe,
        inspection: .missing,
        learn: .conflict(cleanupConfirmed: true, writeAttempted: false)
    )

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .apply, runtime: runtime)

    #expect(outcome == .failed(
        stage: "binding_conflict",
        cleanupConfirmed: true,
        writeAttempted: false
    ))
    #expect(await probe.verifications == 0)
    #expect(await probe.recorded.isEmpty)
}

@Test func midiSetupLearnFailurePreservesUncertainWriteReceipt() async {
    let probe = MIDISetupProbe()
    let runtime = midiSetupRuntime(
        probe: probe,
        inspection: .missing,
        learn: .failed(
            stage: "learn_transport",
            cleanupConfirmed: false,
            writeAttempted: true
        )
    )

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .apply, runtime: runtime)

    #expect(outcome == .failed(
        stage: "learn_transport",
        cleanupConfirmed: false,
        writeAttempted: true
    ))
    #expect(await probe.verifications == 0)
    #expect(await probe.recorded.isEmpty)
}

@Test func midiSetupLearnedBindingRemainsUncleanWhenBackgroundEffectIsAbsent() async {
    let probe = MIDISetupProbe()
    let runtime = midiSetupRuntime(
        probe: probe,
        inspection: .missing,
        verification: .noObservedEffect
    )

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .apply, runtime: runtime)

    #expect(outcome == .failed(
        stage: "background_verify",
        cleanupConfirmed: false,
        writeAttempted: true
    ))
    #expect(await probe.learns == 1)
    #expect(await probe.recorded.isEmpty)
}

@Test func midiSetupLearnWriteSurvivesPreDeliveryVerificationFailure() async {
    let probe = MIDISetupProbe()
    let runtime = midiSetupRuntime(
        probe: probe,
        inspection: .missing,
        verification: .transportFailure(writeAttempted: false, cleanupConfirmed: true)
    )

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .apply, runtime: runtime)

    #expect(outcome == .failed(
        stage: "background_transport",
        cleanupConfirmed: false,
        writeAttempted: true
    ))
    #expect(await probe.learns == 1)
    #expect(await probe.recorded.isEmpty)
}

@Test func midiSetupTransportCleanupIsIndependentOfDeliveryReceipt() async {
    let probe = MIDISetupProbe()
    let runtime = midiSetupRuntime(
        probe: probe,
        inspection: .matchingLabelUnverifiedSource,
        verification: .transportFailure(writeAttempted: false, cleanupConfirmed: false)
    )

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .apply, runtime: runtime)

    #expect(outcome == .failed(
        stage: "background_transport",
        cleanupConfirmed: false,
        writeAttempted: false
    ))
    #expect(await probe.recorded.isEmpty)
}

@Test func midiSetupLearnedBindingRemainsUncleanWhenOwnershipExpiresBeforeVerification() async {
    let probe = MIDISetupProbe()
    final class Permit: @unchecked Sendable {
        private let lock = NSLock()
        private var reads = 0
        func next() -> Bool {
            lock.lock(); defer { lock.unlock() }
            reads += 1
            return reads < 3
        }
    }
    let permit = Permit()
    let runtime = midiSetupRuntime(
        probe: probe,
        inspection: .missing,
        permitsMutation: { permit.next() }
    )

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .apply, runtime: runtime)

    #expect(outcome == .failed(
        stage: "ownership_lost",
        cleanupConfirmed: false,
        writeAttempted: true
    ))
    #expect(await probe.learns == 1)
    #expect(await probe.verifications == 0)
    #expect(await probe.recorded.isEmpty)
}

@Test func midiSetupLearnedBindingRemainsUncleanWhenOwnershipExpiresAfterVerification() async {
    let probe = MIDISetupProbe()
    final class Permit: @unchecked Sendable {
        private let lock = NSLock()
        private var reads = 0
        func next() -> Bool {
            lock.lock(); defer { lock.unlock() }
            reads += 1
            return reads < 4
        }
    }
    let permit = Permit()
    let runtime = midiSetupRuntime(
        probe: probe,
        inspection: .missing,
        permitsMutation: { permit.next() }
    )

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .apply, runtime: runtime)

    #expect(outcome == .failed(
        stage: "ownership_lost",
        cleanupConfirmed: false,
        writeAttempted: true
    ))
    #expect(await probe.verifications == 1)
    #expect(await probe.recorded.isEmpty)
}

@Test func midiSetupLearnedBindingRemainsUncleanWhenReadinessPromotionIsRejected() async {
    let probe = MIDISetupProbe()
    let runtime = midiSetupRuntime(
        probe: probe,
        inspection: .missing,
        recordAccepted: false
    )

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .apply, runtime: runtime)

    #expect(outcome == .failed(
        stage: "readiness_rejected",
        cleanupConfirmed: false,
        writeAttempted: true
    ))
    #expect(await probe.recorded.isEmpty)
}

@Test func midiSetupPreexistingBindingRetainsConfirmedTransportCleanup() async {
    let probe = MIDISetupProbe()
    let runtime = midiSetupRuntime(
        probe: probe,
        inspection: .matchingLabelUnverifiedSource,
        verification: .transportFailure(writeAttempted: false, cleanupConfirmed: true)
    )

    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .apply, runtime: runtime)

    #expect(outcome == .failed(
        stage: "background_transport",
        cleanupConfirmed: true,
        writeAttempted: false
    ))
    #expect(await probe.recorded.isEmpty)
}

@Test func midiSetupLearnNewAssignmentLabelIsExactAndDistinct() {
    let labels = AXLocalePolicy.learnNewAssignmentControl

    for title in [
        "Learn New Assignment", "새로운 할당 학습", "新規割り当てを登録",
        "Neue Zuweisung lernen", "Aprender nueva asignación",
        "Apprendre une nouvelle assignation", "Impara nuova assegnazione",
        "Aprender Nova Atribuição", "学习新的分配", "學習新指定"
    ] {
        #expect(labels.matches(title, mode: .exact))
    }

    #expect(!labels.matches("1", mode: .exact))
    #expect(!labels.matches("Learn by Key Label", mode: .exact))
    #expect(!labels.matches("키 레이블로 학습", mode: .exact))
}

@Test func midiSetupApplyRefusesConflictingInspectionMappingBeforeChannel() async throws {
    let probe = MIDISetupProbe()
    var mapping = MIDIKeyCommandsChannel.mappingTable
    mapping["edit.bounce_in_place"] = 98
    let result = await SystemDispatcher.handle(
        command: "setup_midi_key_commands",
        params: ["consent": .string("true"), "mode": .string("apply")],
        router: ChannelRouter(), cache: StateCache(), midiCommandMapping: mapping,
        midiKeyCommandApply: { _, _ in
            await probe.learned()
            return .conflict(cleanupConfirmed: true, writeAttempted: false)
        }
    )
    let body = try #require(sharedJSONObject(sharedToolText(result)))
    #expect(body["stage"] as? String == "catalog_mapping")
    #expect(!(try #require(body["write_attempted"] as? Bool)))
    #expect(await probe.learns == 0)
}

@Test func midiSetupApplyRequiresConsentBeforeDriver() async throws {
    let probe = MIDISetupProbe()
    let result = await SystemDispatcher.handle(
        command: "setup_midi_key_commands", params: ["mode": .string("apply")],
        router: ChannelRouter(), cache: StateCache(),
        midiKeyCommandApply: { _, _ in
            await probe.learned()
            return .conflict(cleanupConfirmed: true, writeAttempted: false)
        }
    )
    let body = try #require(sharedJSONObject(sharedToolText(result)))
    #expect(body["error"] as? String == "consent_required")
    #expect(await probe.learns == 0)
}

@Test(arguments: [true, false])
func midiSetupApplyDoesNotPublishRoutingAuthority(conflict: Bool) async throws {
    let result = await SystemDispatcher.handle(
        command: "setup_midi_key_commands",
        params: ["consent": .string("true"), "mode": .string("apply")],
        router: ChannelRouter(), cache: StateCache(),
        midiKeyCommandApply: { _, entry in
            await MIDILearnFixture(conflict ? .occupied : .none).run(entry)
        }
    )
    let body = try #require(sharedJSONObject(sharedToolText(result)))
    #expect(body["state"] as? String == (conflict ? "C" : "B"))
    #expect(body["mode"] as? String == "apply")
    #expect(body["bound_operations"] as? [String] == [])
    let attempted = try #require(body["configuration_write_attempted"] as? Bool)
    if conflict {
        #expect(!attempted)
    } else {
        #expect(attempted)
    }
    let field = conflict ? "conflicting_operations" : "source_unverified_operations"
    #expect(body[field] as? [String] == ["transport.toggle_metronome"])
}

@Test func midiSetupRejectsPartialCatalogReadback() async {
    let runtime = MIDIKeyCommandSetup.Runtime(
        inspect: { _ in .inspected([.missing]) },
        learn: { _ in .conflict(cleanupConfirmed: true, writeAttempted: false) },
        verifyBackgroundExecution: { _ in .verifiedAndRestored },
        recordVerifiedIfOwned: { _ in true },
        permitsMutation: { true }
    )
    let outcome = await MIDIKeyCommandSetup.run(consent: true, mode: .check, runtime: runtime)
    #expect(outcome == .failed(stage: "incomplete_catalog", cleanupConfirmed: true, writeAttempted: false))
}

// #1906: after the learn, our CC must flip the control-bar metronome and a second send restore it.
@Test(arguments: [
    (SystemDispatcher.MetronomeFunctionalCheck.flippedAndRestored(before: false), "A"),
    (.notFlipped(before: false), "C"),
    (.interruptedAfterRestore(before: false), "C"),
    (.restoreFailed(before: true), "C"),
    (.unavailable("keycmd_unavailable"), "B"),
])
func midiSetupApplyFunctionalReadback(check: SystemDispatcher.MetronomeFunctionalCheck, state: String) async throws {
    let result = await SystemDispatcher.handle(
        command: "setup_midi_key_commands",
        params: ["consent": .string("true"), "mode": .string("apply")],
        router: ChannelRouter(), cache: StateCache(),
        midiKeyCommandApply: { _, entry in await MIDILearnFixture(.none).run(entry) },
        midiKeyCommandVerify: { _ in check }
    )
    let body = try #require(sharedJSONObject(sharedToolText(result)))
    #expect(body["state"] as? String == state)
    switch check {
    case .flippedAndRestored:
        let flag11 = try #require(body["verified"] as? Bool)
        #expect(flag11)
        #expect(body["bound_operations"] as? [String] == ["transport.toggle_metronome"])
        let flag12 = try #require(body["metronome_restored"] as? Bool)
        #expect(flag12)
    case .interruptedAfterRestore:
        let restored = try #require(body["metronome_restored"] as? Bool)
        let cleaned = try #require(body["cleanup_confirmed"] as? Bool)
        #expect(restored)
        #expect(cleaned)
        #expect(body["bound_operations"] as? [String] == [])
    case .uncertain:
        Issue.record("unexpected verification outcome")
    case .notFlipped:
        #expect(body["error"] as? String == "readback_mismatch")
        let flag13 = try #require(body["binding_learned"] as? Bool)
        #expect(flag13)
        #expect(body["bound_operations"] as? [String] == [])
        #expect(body["source_unverified_operations"] as? [String] == ["transport.toggle_metronome"])
        let flag14 = try #require(body["metronome_restored"] as? Bool)
        #expect(flag14)
    case .restoreFailed:
        let flag15 = try #require(body["metronome_restored"] as? Bool)
        #expect(!flag15)
        let flag16 = try #require(body["human_intervention_required"] as? Bool)
        #expect(flag16)
        let flag17 = try #require(body["binding_learned"] as? Bool)
        #expect(flag17)
    case .unavailable:
        #expect(body["error"] == nil)
        #expect(body["source_unverified_operations"] as? [String] == ["transport.toggle_metronome"])
    }
}

@Test func midiSetupApplyRunsNoFunctionalReadbackWhenTheLearnFailed() async throws {
    let probe = MIDISetupProbe()
    let result = await SystemDispatcher.handle(
        command: "setup_midi_key_commands",
        params: ["consent": .string("true"), "mode": .string("apply")],
        router: ChannelRouter(), cache: StateCache(),
        midiKeyCommandApply: { _, entry in await MIDILearnFixture(.occupied).run(entry) },
        midiKeyCommandVerify: { _ in await probe.learned(); return .flippedAndRestored(before: false) }
    )
    let body = try #require(sharedJSONObject(sharedToolText(result)))
    #expect(body["state"] as? String == "C")
    #expect(await probe.learns == 0)
}

@Test func midiSetupProductionReadbackWithoutChannelsIsUnavailable() async {
    #expect(await SystemDispatcher.productionMetronomeCheck(ChannelRouter(), learnedOn: nil, pid: nil, settle: {})
        == .unavailable("accessibility_unavailable"))
}

actor MetronomeReadback: Channel {
    nonisolated let id = ChannelID.accessibility
    private var readings: [Bool?]
    init(_ readings: [Bool?] = [false, true, true, false]) { self.readings = readings }
    func start() async throws {}
    func stop() async {}
    func healthCheck() async -> ChannelHealth { .healthy(detail: "fixture") }
    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        guard operation == "transport.get_state", !readings.isEmpty else { return .error("unexpected read") }
        guard let bit = readings.removeFirst() else { return .error("unreadable") }
        return .success("{\"isMetronomeEnabled\":\(bit)}")
    }
}

@Test(arguments: ["cancel", "user", "unreadable", "gate"])
func metronomeRestoreRequiresFreshOwnedFlip(event: String) async {
    let router = ChannelRouter()
    let transport = MockKeyCmdTransport()
    let channel = MIDIKeyCommandsChannel(transport: transport)
    await router.register(channel)
    let fresh: Bool? = event == "unreadable" ? nil : event != "user"
    await router.register(MetronomeReadback([false, true, fresh, false]))
    _ = await router.startAll(deferMIDIGroup: false)
    let interrupted = MutableBox(false)
    let context = OperationTraceContext(mutationGateAcquired: true,
        ownsGate: { event != "gate" || !interrupted.value },
        cancellationRequested: { event == "cancel" && interrupted.value })
    let result = await OperationTraceContext.$current.withValue(context) {
        await SystemDispatcher.productionMetronomeCheck(router, learnedOn: channel, pid: nil,
            settle: { interrupted.value = true })
    }
    if event == "cancel" {
        #expect(result == .interruptedAfterRestore(before: false))
    } else {
        let stage = event == "gate" ? "functional_verify" : "functional_restore"
        #expect(result == .uncertain(stage: stage, before: false))
    }
    let pair: [[UInt8]] = [[0xBF, 98, 127], [0xBF, 98, 0]]
    #expect(await transport.sentBytes == (event == "cancel" ? pair + pair : pair))
    #expect(!(await channel.isReady(operation: "transport.toggle_metronome")))
    await router.stopAll()
}

// Exercise the public apply path with only the Learn window and hardware replaced.
@Test(arguments: [0, 2, 3, 4, 5])
func midiSetupRecordsOnlyAfterBothCompletePressesAndRestoration(failure: Int) async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let history = MIDIKeyCommandBindingHistory(url: url) {
        .init(bundleID: "fixture", logicVersion: "13", presetSHA256: "preset")
    }
    let router = ChannelRouter()
    let transport = MockKeyCmdTransport()
    await transport.setFailOnSendAttempts([failure])
    let channel = MIDIKeyCommandsChannel(transport: transport, history: history, logicPID: { 123 })
    await router.register(channel)
    await router.register(MetronomeReadback())
    _ = await router.startAll(deferMIDIGroup: false)
    let operation = "transport.toggle_metronome"
    let result = await OperationTraceContext.$current.withValue(OperationTraceContext(mutationGateAcquired: true)) {
        await SystemDispatcher.handle(
            command: "setup_midi_key_commands", params: ["consent": .string("true"), "mode": .string("apply")],
            router: router, cache: StateCache(),
            midiKeyCommandApply: { _, entry in await MIDILearnFixture(.none).run(entry, channel: channel) }
        )
    }
    let body = try #require(sharedJSONObject(sharedToolText(result)))
    #expect(body["state"] as? String == (failure == 0 ? "A" : "C"))
    let ready = await channel.isReady(operation: operation)
    if failure == 0 { #expect(ready) } else { #expect(!ready) }
    #expect(!(await channel.isReady(operation: "edit.bounce_in_place")))
    let expected: Set<String> = failure == 0 ? [operation] : []
    #expect(history.operations == expected)
    if failure == 0 {
        let routed = await router.route(operation: operation)
        #expect(routed.isSuccess)
        let press: [[UInt8]] = [[0xBF, 98, 127], [0xBF, 98, 0]]
        let expectedBytes = [press[0]] + press + press + press
        #expect(await transport.sentBytes == expectedBytes)
        _ = await SystemDispatcher.handle(
            command: "setup_midi_key_commands", params: ["consent": .string("true"), "mode": .string("check")],
            router: router, cache: StateCache(),
            midiKeyCommandSetup: { _, _ in .checked([.init(operation: operation, inspection: .missing)]) }
        )
        #expect(!(await channel.isReady(operation: operation)))
        #expect(await transport.sentBytes == expectedBytes)
    } else {
        let safeToRetry = try #require(body["safe_to_retry"] as? Bool)
        #expect(!safeToRetry)
        #expect(await transport.sendAttempts == failure)
    }
}

@Test func midiSetupDoesNotVerifyOnAReplacementPort() async throws {
    let router = ChannelRouter()
    let original = MockKeyCmdTransport()
    let replacement = MockKeyCmdTransport()
    let first = MIDIKeyCommandsChannel(transport: original)
    let second = MIDIKeyCommandsChannel(transport: replacement)
    await router.register(first)
    await router.register(MetronomeReadback())
    _ = await router.startAll(deferMIDIGroup: false)
    try await second.start()
    let result = await OperationTraceContext.$current.withValue(OperationTraceContext(mutationGateAcquired: true)) {
        await SystemDispatcher.handle(
            command: "setup_midi_key_commands", params: ["consent": .string("true"), "mode": .string("apply")],
            router: router, cache: StateCache(),
            midiKeyCommandApply: { router, entry in
                let learned = await MIDILearnFixture().run(entry, channel: first)
                await router.register(second)
                return learned
            }
        )
    }
    let body = try #require(sharedJSONObject(sharedToolText(result)))
    #expect(body["state"] as? String == "B")
    #expect(await original.sentBytes == [[0xBF, 98, 127]])
    #expect(await replacement.sentBytes.isEmpty)
    #expect(!(await second.isReady(operation: "transport.toggle_metronome")))
}

@Test func midiSetupReadinessExpiresWhenLogicRestarts() async throws {
    let pid = MutableBox<pid_t>(123)
    let channel = MIDIKeyCommandsChannel(transport: MockKeyCmdTransport(), logicPID: { pid.value })
    try await channel.start()
    let operation = "transport.toggle_metronome"
    #expect(await channel.recordVerifiedBinding(operation: operation, pid: 123))
    #expect(await channel.isReady(operation: operation))
    pid.value = 456
    #expect(!(await channel.isReady(operation: operation)))
    #expect(!(await channel.recordVerifiedBinding(operation: operation, pid: 123)))
    pid.value = 123
    #expect(!(await channel.isReady(operation: operation)))
}
