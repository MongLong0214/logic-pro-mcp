@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

extension Issue965HeldSelectionAssociationTests {
    @Test func registeredSendBypassAcceptsOnlyItsCheckedRouteControlRenewal() async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, bypassMode: "renewed_control_read")
    }

    @Test func registeredSendBypassRejectsPeerDriftDuringCheckedRouteControlRenewal() async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, bypassMode: "renewed_control_peer_level")
    }

    @Test func registeredSendLevelUsesItsOwnedSemanticEditor() async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: "roundtrip")
    }

    @Test func registeredSendLevelKeepsSlowDiscoveryOutsideItsNativeClickPair() async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: "slow_pair")
    }

    @Test func registeredSendLevelKeepsWholeTransportWalkOutsideItsNativeClickPair() async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: "slow_transport_pair")
    }

    @Test func registeredSendLevelOwnsOnlyItsExactFirstClickFocusTransition() async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: "first_click_source_focus")
    }

    // Logic Pro 13.0 lands the first knob click's focus on the strip the Mixer already has selected, not the
    // clicked strip (measured live). Only that held selected child, still the sole selected child, is admitted.
    @Test func registeredSendLevelOwnsTheFirstClickFocusLandingOnTheHeldSelectedChild() async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: "first_click_selected_child_focus")
    }

    @Test func registeredSendLevelRefusesAFirstClickFocusOnAStripThatStoppedBeingSelected() async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: "first_click_selected_child_moved")
    }

    @Test func registeredSendLevelObservesItsDelayedFirstClickSourceFocus() async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: "first_click_deferred_source_focus")
    }

    @Test(arguments: ["first_click_foreign_focus", "first_click_document", "first_click_control", "first_click_play",
        "first_click_knob_window", "first_click_window_type", "first_click_window_unreadable", "first_click_population"])
    func registeredSendLevelFirstClickCannotAdoptForeignOrChangedCustody(_ fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: fault)
    }

    @Test(arguments: ["preflight", "failure", "cancel"])
    func registeredSendLevelSagaOwnsItsActualCompensation(_ outcome: String) async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: "roundtrip", levelSaga: outcome)
    }

    @Test(arguments: ["no_observer", "lost_observer", "late_inverse_level", "late_inverse_document",
        "late_inverse_mode", "late_inverse_bypass", "late_inverse_peer", "late_inverse_control",
        "wrong_hash", "wrong_project", "wrong_target", "wrong_slot"])
    func registeredSendLevelSagaRefusesUnownedOrChangedEffects(_ fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: "roundtrip", levelSaga: fault)
    }

    @Test func registeredSendLevelCannotAdoptAPreexistingNumericWindow() async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: "preexisting_editor")
    }

    @Test func registeredSendLevelFinalHitCannotAuthorizeAnotherDocument() async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: "late_hit_document")
    }

    @Test(arguments: ["boolean_raw", "wrong_expected", "unsupported_level", "wrong_target", "wrong_project", "extra_param",
                      "scalar_level", "expired_deadline", "lost_gate", "wrong_hit", "editor_foreign", "editor_window",
                      "editor_value", "late_play", "late_record", "late_document", "changed_raw", "replaced_control"])
    func registeredSendLevelRefusesUnownedOrUnqualifiedEditor(fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: fault)
    }

    @Test(arguments: ["noop", "minus95"])
    func registeredSendLevelKeepsQualifiedNormalizationAndNoop(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: mode)
    }

    @Test(arguments: ["setter_ack_only", "commit_ack_only", "source_lost_after", "route_changed_after", "no_editor", "incomplete_up"])
    func registeredSendLevelDoesNotInventReadbackOrInverse(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: mode)
    }

    @Test(arguments: ["deferred", "deferred_minus95"])
    func registeredSendLevelWaitsForOnlyItsExactDeferredEditor(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: mode)
    }

    @Test(arguments: ["deferred_foreign", "deferred_window", "deferred_source", "deferred_cancel", "deferred_never"])
    func registeredSendLevelDeferredCommitKeepsOwnershipAndBounds(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: mode)
    }

    @Test(arguments: ["return_window", "return_window_minus95", "return_window_before_fields",
        "return_window_before_fields_retired_peer"])
    func registeredSendLevelAcceptsOnlyItsObservedWindowReturn(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: mode)
    }

    @Test(arguments: ["return_window_foreign_focus", "return_window_foreign_window", "return_window_source", "return_window_gate",
        "return_window_before_fields_foreign_focus", "return_window_before_fields_foreign_window",
        "return_window_before_fields_source", "return_window_before_fields_new_window",
        "return_window_before_fields_duplicate_source"])
    func registeredSendLevelWindowReturnCannotReviveLostCustody(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, levelMode: mode)
    }

    @Test(arguments: [true, false])
    func registeredSendBypassObservesDelayedOwnedBitLanding(desired: Bool) async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true,
            bypassMode: desired ? "delayed_on" : "delayed_off")
    }

    @Test(arguments: ["late_play", "late_record", "late_bit", "final_record_document"])
    func registeredSendBypassRefusesLateTransportAndBitChanges(fault: String) async throws {
        if fault == "late_bit" {
            let healthy = BypassCensusBoundary()
            try await assertOccupiedSingleSendRenewal(emptyModeMenu: true,
                bypassMode: "measure_late_bit", bypassBoundary: healthy)
            let count = try #require(healthy.censuses > 0 ? healthy.censuses : nil)
            for index in 1...count {
                let boundary = BypassCensusBoundary(injectAt: index)
                try await assertOccupiedSingleSendRenewal(emptyModeMenu: true,
                    bypassMode: fault, bypassBoundary: boundary)
            }
            return
        }
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, bypassMode: fault)
    }

    @Test(arguments: ["malformed_binary", "wrong_expected", "wrong_target", "wrong_project", "extra_param",
                      "missing_target", "scalar_boolean", "negative_ordinal", "refs_disabled", "unsupported_press",
                      "changed_route", "changed_mode", "changed_raw", "replaced_control", "foreign_document",
                      "expired_deadline", "lost_gate", "malformed_after", "lost_source_after", "press_failed"])
    func registeredSendBypassPreservesTypedAndProtectedRefusals(fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, bypassMode: fault)
    }

    @Test func registeredPhysicalOutputSendSagaCompletesAndReplaysWithoutAnotherWrite() async throws {
        try await assertOccupiedSingleSendRenewal(restoring: true,
            emptyModeMenu: true, sagaMode: "completed")
    }

    @Test func physicalSendSagaKeepsTheSharedPairValidationAndExactNativeScope() throws {
        func plan(_ destination: Value) -> SagaPlan {
            .init(steps: [.init(operationID: .mixerSetSendOutputVerified,
                targetRef: .init(rawValue: "mix_physical_send"), params: ["ordinal": .int(1),
                    "destination": destination, "expected_current": .object(["kind": .string("stereo_output")]),
                    "replace_existing": .bool(true)],
                expectedInverse: .init(operationID: .mixerSetSendOutputVerified, valueParameter: "destination"))],
                idempotencyKey: "physical-send-pair-contract")
        }
        func physical(_ ports: [Value]) -> Value {
            .object(["kind": .string("physical"), "ports": .array(ports)])
        }
        let accepted = plan(physical([.int(3), .int(4)]))
        #expect(SendRemovalSagaAdapter.accepts(accepted))
        #expect(SendRemovalSagaAdapter.journalValue(try #require(accepted.steps.first)) == .string("physical:3-4"))
        for ports: [Value] in [[.int(4), .int(3)], [.int(3), .int(3)], [.int(0), .int(4)], [.int(3)],
                               [.int(3), .int(4), .int(5)], [.bool(true), .int(4)], [.double(3.5), .int(4)],
                               [.string("3"), .int(4)]] {
            #expect(!SendRemovalSagaAdapter.accepts(plan(physical(ports))))
        }
        #expect(!SendRemovalSagaAdapter.accepts(plan(.object(["kind": .string("physical"),
            "ports": .array([.int(3), .int(4)]), "number": .int(1)]))))
        #expect(!SendRemovalSagaAdapter.accepts(plan(.object(["kind": .string("physical"),
            "ports": .array([.int(3), .int(4)]), "native_proof": .object([:])]))))
        var forgedCanonical = accepted
        forgedCanonical.canonicalPlanID = "unowned_plan"; forgedCanonical.canonicalDigest = "unowned_digest"
        #expect(!SendRemovalSagaAdapter.accepts(forgedCanonical))
    }

    @Test(arguments: ["failure", "cancel", "unverified"])
    func registeredPhysicalOutputSendSagaCompensatesOnlyItsActualNativeChange(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(restoring: true,
            emptyModeMenu: true, sagaMode: mode)
    }

    @Test(arguments: ["external_destination", "external_level", "external_mode", "replaced_control",
                      "unknown_after", "foreign_after", "no_observer", "lost_observer", "late_inverse_mode"])
    func registeredPhysicalOutputSendSagaCannotInvertUnobservedOrNewerState(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(restoring: true,
            emptyModeMenu: true, sagaMode: mode)
    }

    @Test(arguments: ["wrong_project", "wrong_target", "missing_confirmation", "wrong_confirmation", "invalid_later",
                      "multiple", "raw_level", "raw_bypass", "nondefault_mode", "expired_pair", "extra_param"])
    func registeredPhysicalOutputSendSagaRefusesInvalidRequestsBeforeAnyLeaf(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(restoring: true,
            emptyModeMenu: true, sagaMode: mode)
    }

    @Test(arguments: ["preflight", "wrong_project", "foreign_document", "refs_disabled"])
    func registeredPhysicalOutputSendSagaPreflightUsesActualRetainedCustody(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(restoring: true,
            emptyModeMenu: true, sagaMode: mode)
    }

    @Test(arguments: ["completed", "cancel", "failure", "unverified", "preflight",
                      "wrong_target", "wrong_project", "missing_confirmation", "wrong_confirmation", "extra_param",
                      "invalid_later", "multiple", "raw_level", "raw_bypass", "nondefault_mode", "expired_pair",
                      "external_destination", "external_level", "external_mode", "replaced_control",
                      "unknown_after", "foreign_after", "no_observer", "lost_observer", "late_inverse_mode"])
    func registeredFreshPhysicalSendReturnOwnsOnlyItsNewChange(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(restoring: true,
            emptyModeMenu: true, sagaMode: mode, freshPhysicalReturn: true)
    }

    @Test(arguments: ["completed", "failure", "cancel", "unverified", "wrong_project", "wrong_target",
                      "missing_confirmation", "wrong_confirmation", "invalid_later", "multiple",
                      "raw_level", "raw_bypass", "nondefault_mode", "expired_pair",
                      "external_destination", "external_level", "external_mode", "replaced_control",
                      "unknown_after", "foreign_after", "no_observer", "lost_observer", "late_inverse_mode",
                      "late_inverse_missing_bus_receiver", "late_inverse_bus_receiver"])
    func registeredFreshBusStereoReturnOwnsOnlyItsNewChange(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true,
            emptyModeMenu: true, sagaMode: mode, freshPhysicalReturn: true, freshBusStereoReturn: true)
    }

    @Test func freshBusStereoReturnDoesNotEnableCanonicalRepair() async throws {
        try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
            canonicalSend: "unsupported_pair", canonicalPhysical: true,
            freshPhysicalReturn: true, freshBusStereoReturn: true)
    }

    @Test func freshBusStereoReturnRequiresTypedBusAndCannotForgeCanonicalAuthority() throws {
        #expect(!ApprovedSessionRepair.supportsCapturedSendDirection(before: .bus(1), after: .stereoOutput))
        #expect(ApprovedSessionRepair.supportsCapturedSendDirection(before: .physical(3, 4), after: .stereoOutput))
        #expect(ApprovedSessionRepair.supportsCapturedSendDirection(before: .bus(1), after: .bus(2)))
        #expect(!AccessibilityChannel.supportsOccupiedSendChange(before: .bus(1), after: .physical(3, 4)))
        func plan(_ number: Value) -> SagaPlan {
            .init(steps: [.init(operationID: .mixerSetSendOutputVerified,
                targetRef: .init(rawValue: "mix_fresh_bus_return"), params: ["ordinal": .int(1),
                    "destination": .object(["kind": .string("stereo_output")]),
                    "expected_current": .object(["kind": .string("bus"), "number": number]),
                    "replace_existing": .bool(true)],
                expectedInverse: .init(operationID: .mixerSetSendOutputVerified, valueParameter: "destination"))],
                idempotencyKey: "fresh-bus-return")
        }
        for number: Value in [.int(1), .int(256)] {
            let good = plan(number)
            #expect(SendRemovalSagaAdapter.accepts(good))
            #expect(SendRemovalSagaAdapter.journalValue(try #require(good.steps.first)) == .string("stereo_output"))
            var forged = good
            forged.canonicalPlanID = "unowned"; forged.canonicalDigest = "unowned"
            #expect(!SendRemovalSagaAdapter.accepts(forged))
        }
        for number: Value in [.int(0), .int(257), .double(1), .bool(true), .string("1"), .null] {
            #expect(!SendRemovalSagaAdapter.accepts(plan(number)))
        }
    }

    @Test func freshPhysicalSendReturnKeepsItsTypedBeforeAndFiniteDirections() throws {
        func plan(_ before: Value) -> SagaPlan {
            .init(steps: [.init(operationID: .mixerSetSendOutputVerified,
                targetRef: .init(rawValue: "mix_fresh_physical_return"), params: ["ordinal": .int(1),
                    "destination": .object(["kind": .string("stereo_output")]),
                    "expected_current": before, "replace_existing": .bool(true)],
                expectedInverse: .init(operationID: .mixerSetSendOutputVerified, valueParameter: "destination"))],
                idempotencyKey: "fresh-physical-return")
        }
        let good = plan(.object(["kind": .string("physical"), "ports": .array([.int(3), .int(4)])]))
        #expect(SendRemovalSagaAdapter.accepts(good))
        #expect(SendRemovalSagaAdapter.journalValue(try #require(good.steps.first)) == .string("stereo_output"))
        for bad: Value in [
            .object(["kind": .string("physical"), "ports": .array([.int(4), .int(3)])]),
            .object(["kind": .string("physical"), "ports": .array([.bool(true), .int(4)])]),
            .object(["kind": .string("physical"), "ports": .array([.int(3), .int(4)]), "native_proof": .object([:])]),
            .object(["kind": .string("stereo_output")]),
            .object(["kind": .string("no_send")]),
            .string("physical:3-4"),
        ] { #expect(!SendRemovalSagaAdapter.accepts(plan(bad))) }
        var unowned = good
        unowned.canonicalPlanID = "unowned"; unowned.canonicalDigest = "unowned"
        #expect(!SendRemovalSagaAdapter.accepts(unowned))
    }

    @Test(arguments: ["failure", "cancel", "unverified"])
    func registeredExistingBusSendSagaCompensatesOnlyItsActualNativeChange(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true,
            emptyModeMenu: true, sagaMode: mode)
    }

    @Test(arguments: ["external_destination", "external_level", "external_mode", "replaced_control",
                      "unknown_after", "foreign_after", "no_observer", "lost_observer"])
    func registeredExistingBusSendSagaCannotInvertUnobservedOrNewerState(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true,
            emptyModeMenu: true, sagaMode: mode)
    }

    @Test func registeredExistingBusSendInverseRefusesModeChangedAtFinalOfferedLeaf() async throws {
        try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true,
            emptyModeMenu: true, sagaMode: "late_inverse_mode")
    }

    @Test(arguments: ["wrong_project", "wrong_target", "missing_confirmation", "wrong_confirmation", "invalid_later",
                      "multiple", "raw_level", "raw_bypass", "nondefault_mode", "expired_pair"])
    func registeredExistingBusSendSagaRefusesInvalidRequestsBeforeAnyLeaf(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true,
            emptyModeMenu: true, sagaMode: mode)
    }

    @Test(arguments: [OutputAssignment.bus(1), .physical(3, 4), .stereoOutput])
    func occupiedSendNoopRemainsObservedWithoutExpiredPair(destination: OutputAssignment) async throws {
        try await assertOccupiedSingleSendRenewal("expired_noop", existingBus: destination == .bus(1),
            noOpDestination: destination)
    }

    @Test func registeredSingleSendRemovalProvesOwnedRetirementAndSoleEmptyAfter() async throws {
        try await assertOccupiedSingleSendRenewal(removing: true)
    }

    @Test func survivingSingleSendRemovalRetainsOriginalSourceAndHeaderProof() async throws {
        try await assertOccupiedSingleSendRenewal(removing: true, survivingSource: true)
    }

    @Test(arguments: ["healthy_sibling_replaced", "healthy_occupied", "healthy_unreadable", "healthy_header_retired"])
    func survivingSingleSendRemovalRefusesChangedFootprintOrOwnership(fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(fault, removing: true, survivingSource: true)
    }

    @Test func typedRemovedSendInverseRestoresOnlyItsRetainedSoleEmptyBinding() async throws {
        try await assertOccupiedSingleSendRenewal(removing: true, restoring: true)
    }

    @Test func typedRemovedSendInverseReadsDisabledEmptyMenuModesBeforeRestoring() async throws {
        try await assertOccupiedSingleSendRenewal(removing: true, restoring: true,
            survivingSource: true, emptyModeMenu: true)
    }

    @Test(arguments: [false, true])
    func registeredSendRemovalPublishesOnlyItsRequestLocalNativeProof(surviving: Bool) async throws {
        try await assertOccupiedSingleSendRenewal(removing: true, survivingSource: surviving, observeRemoval: true)
    }

    @Test(arguments: ["cancel", "failure", "unverified"])
    func registeredSendRemovalSagaCompensatesOnlyItsActualNativeEffect(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(removing: true, restoring: true, emptyModeMenu: true, sagaMode: mode)
    }

    @Test(arguments: ["forward", "cancel", "replacement", "late_replacement", "wrong_digest", "wrong_project", "physical_slot", "mixed", "missing_witness", "decoded"])
    func canonicalSendRemovalUsesItsRetainedNativeControl(mode: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(removing: true, restoring: true,
                emptyModeMenu: true, canonicalSend: mode)
        }
    }

    @Test(arguments: ["forward", "cancel", "replacement", "late_replacement", "wrong_digest", "wrong_project", "physical_slot", "mixed", "missing_witness", "decoded"])
    func canonicalPhysicalSendUsesTheSameRetainedControlAndOwnedInverse(mode: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(removing: false, restoring: true,
                emptyModeMenu: true, canonicalSend: mode, canonicalPhysical: true)
        }
    }

    @Test("One retained approval composes an actual track rename and its occupied Send destination change",
          arguments: ["forward", "cancel", "replacement", "late_replacement", "wrong_digest", "wrong_project",
                      "mixed", "physical_slot", "missing_witness", "decoded", "expired"], [false, true])
    func canonicalNameAndPhysicalSendUseTheSameRetainedApproval(mode: String, returning: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(restoring: true, emptyModeMenu: true,
                canonicalSend: mode, canonicalPhysical: true, canonicalName: true,
                freshPhysicalReturn: returning)
        }
    }

    @Test("An admitted name/Send operation keeps its checked native pair when inspection retention expires before dispatch",
          arguments: ["forward", "cancel"], [false, true])
    func canonicalNameSendKeepsItsPairAcrossInspectionExpiry(mode: String, stable: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(restoring: true, emptyModeMenu: true,
                canonicalSend: mode, canonicalPhysical: true, canonicalName: true,
                stableDestinationControls: stable, expireInspectionBeforeSendDispatch: true)
        }
    }

    @Test("Cancellation restores the owned name through its renewed source's ordinary Rename editor", arguments: [false, true])
    func canonicalNameSendCancellationOwnsItsMenuEditor(returning: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(restoring: true, emptyModeMenu: true,
                canonicalSend: "cancel", canonicalPhysical: true, canonicalName: true,
                stableDestinationControls: true, coupledMixerName: true, inverseNameMenu: true,
                freshPhysicalReturn: returning)
        }
    }

    @Test("A named Bus Send retains its original Mixer focus when the first Rename commit lands on the rail",
          arguments: [false, true])
    func canonicalNamedBusSendRestoresItsFirstNameFocus(bulk: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "cancel", canonicalBus: true,
                canonicalBusChange: true, canonicalName: true, stableDestinationControls: true,
                stableDestinationBulkReads: bulk, coupledMixerName: true, inverseNameMenu: true,
                forwardNameMovesFocus: true)
        }
    }

    @Test("A named Bus Send preserves its held passive rail focus through both owned names",
          arguments: [false, true])
    func canonicalNamedBusSendPreservesItsInitialRailFocus(bulk: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "cancel", canonicalBus: true,
                canonicalBusChange: true, canonicalName: true, stableDestinationControls: true,
                stableDestinationBulkReads: bulk, coupledMixerName: true, inverseNameMenu: true,
                forwardNameMovesFocus: true, initialNameRailFocus: true)
        }
    }

    @Test("Named Bus Send compensation refreshes only its observed stale Mixer name through the original header",
          arguments: [false, true])
    func canonicalNamedBusSendRefreshesItsRestoredNameCaption(bulk: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            let caption = RestoredNameCaptionScenario()
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "cancel", canonicalBus: true,
                canonicalBusChange: true, canonicalName: true, stableDestinationControls: true,
                stableDestinationBulkReads: bulk, coupledMixerName: true, inverseNameMenu: true,
                forwardNameMovesFocus: true, restoredNameCaption: caption)
        }
    }

    @Test("Restored name presentation cannot hide lost original custody or an unchanged stale caption",
          arguments: ["persistent", "project", "peer", "source"])
    func canonicalNamedBusSendRefusesLostCaptionRestorationCustody(fault: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            let caption = RestoredNameCaptionScenario(fault: fault)
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "cancel", canonicalBus: true,
                canonicalBusChange: true, canonicalName: true, stableDestinationControls: true,
                stableDestinationBulkReads: true, coupledMixerName: true, inverseNameMenu: true,
                forwardNameMovesFocus: true, restoredNameCaption: caption)
        }
    }

    @Test("An owned cancellation menu still refuses changed editor, project and physical membership",
          arguments: ["foreign_rail", "missing_header", "foreign_focus", "project", "peer", "late_membership"])
    func canonicalNameSendCancellationRefusesLostEditorCustody(fault: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(restoring: true, emptyModeMenu: true,
                canonicalSend: "cancel", canonicalPhysical: true, canonicalName: true,
                stableDestinationControls: true, coupledMixerName: true, inverseNameMenu: true,
                inverseNameFault: fault)
        }
    }

    @Test("An owned name may reach the Mixer only when its Send redraws", arguments: [false, true], [false, true])
    func canonicalNameSendAcceptsDelayedCoupledName(stable: Bool, returning: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(restoring: true, emptyModeMenu: true,
                canonicalSend: "forward", canonicalPhysical: true, canonicalName: true,
                stableDestinationControls: stable, delayedMixerName: "Selected Canonical",
                freshPhysicalReturn: returning)
        }
    }

    @Test("A Send redraw cannot adopt an unrelated Mixer name", arguments: [false, true])
    func canonicalNameSendRefusesForeignDelayedMixerName(stable: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(restoring: true, emptyModeMenu: true,
                canonicalSend: "forward", canonicalPhysical: true, canonicalName: true,
                stableDestinationControls: stable, delayedMixerName: "External")
        }
    }

    @Test("A name edited after dispatch cannot authorize the later Send leaf", arguments: [false, true])
    func canonicalNameSendRefusesALateExternalName(returning: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(restoring: true, emptyModeMenu: true,
                canonicalSend: "late_name", canonicalPhysical: true, canonicalName: true,
                freshPhysicalReturn: returning)
        }
    }

    @Test("A composed Send that preserves its original controls still publishes owned effect custody",
          arguments: ["forward", "cancel"], [false, true])
    func canonicalNameSendRetainsSurvivingNativeControls(mode: String, returning: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(restoring: true, emptyModeMenu: true,
                canonicalSend: mode, canonicalPhysical: true, canonicalName: true,
                stableDestinationControls: true, freshPhysicalReturn: returning)
        }
    }

    @Test("Composed stable Send custody survives the native bulk-read path",
          arguments: ["forward", "cancel"], [false, true])
    func canonicalNameSendRetainsSurvivingNativeControlsWithBulkReads(mode: String, returning: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(restoring: true, emptyModeMenu: true,
                canonicalSend: mode, canonicalPhysical: true, canonicalName: true,
                stableDestinationControls: true, stableDestinationBulkReads: true,
                freshPhysicalReturn: returning)
        }
    }

    @Test("A coupled Mixer name remains owned through a stable Send change",
          arguments: ["forward", "cancel"], [false, true])
    func canonicalNameSendRetainsCoupledMixerName(mode: String, returning: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(restoring: true, emptyModeMenu: true,
                canonicalSend: mode, canonicalPhysical: true, canonicalName: true,
                stableDestinationControls: true, stableDestinationBulkReads: true,
                coupledMixerName: true, freshPhysicalReturn: returning)
        }
    }

    @Test(arguments: ["forward", "cancel", "replacement", "late_replacement", "wrong_digest", "wrong_project", "physical_slot", "mixed", "missing_witness", "decoded", "unsupported_pair", "physical_removal"])
    func canonicalPhysicalSendReturnRetainsItsTypedBeforeAndOriginalControl(mode: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(restoring: true, emptyModeMenu: true,
                canonicalSend: mode, canonicalPhysical: true, freshPhysicalReturn: true)
        }
    }

    @Test(arguments: [false, true])
    func alreadyMatchingCanonicalSendVerifiesItsGoalWithoutASetter(physical: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(restoring: true, emptyModeMenu: true,
                canonicalSend: "matching", canonicalPhysical: true,
                freshPhysicalReturn: physical, canonicalMatching: true)
        }
    }

    @Test(arguments: ["replacement", "late_replacement", "wrong_project", "destination", "level", "bypass", "mode", "unread_mark", "source_retired", "wrong_digest", "unconfirmed", "cleanup_focus"], [false, true])
    func matchingCanonicalSendRefusesStaleOrUnapprovedGoalsWithoutASetter(fault: String, physical: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(restoring: true, emptyModeMenu: true,
                canonicalSend: "matching", canonicalPhysical: true,
                freshPhysicalReturn: physical, canonicalMatching: true, matchingFault: fault)
        }
    }

    @Test("Registered inspection preserves raw checked nonrouting titles without calling them a typed send mode")
    func registeredInspectionPreservesItsCheckedSendNonroutingWitness() async throws {
        try await assertOccupiedSingleSendRenewal(inspectSendWitness: "observed")
    }

    @Test func registeredInspectionCarriesItsCompleteNativeSendMode() async throws {
        try await assertOccupiedSingleSendRenewal(inspectSendWitness: "typed_mode")
    }

    @Test(arguments: ["missing", "duplicate", "unreadable", "conflict", "disagree", "changed_control",
                      "early_mode", "early_pan", "late_mode", "late_pan",
                      "projection_cached", "projection_decoded", "projection_foreign", "projection_duplicate",
                      "projection_unqualified", "projection_unstable", "projection_duplicate_ordinal"])
    func registeredInspectionCannotInventTypedSendMode(fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(inspectSendWitness: "typed_mode_" + fault)
    }

    @Test(arguments: ["unsupported_mark", "unread_mark", "malformed_title", "changed_control"])
    func registeredInspectionCannotPublishUnknownSendNonroutingWitness(fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(inspectSendWitness: fault)
    }

    @Test(arguments: ["decoded", "cached", "duplicate", "foreign", "unstable", "unqualified"])
    func sendNonroutingProjectionClearsUnboundOrForgedWitness(fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(inspectSendWitness: "projection_" + fault)
    }

    @Test(arguments: ["preflight", "wrong_project", "foreign_document", "refs_disabled"])
    func removalSagaPreflightRequiresItsActualProject(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(removing: true, restoring: true, emptyModeMenu: true, sagaMode: mode)
    }

    @Test(arguments: ["external_empty", "foreign_after", "no_observer"])
    func removalSagaNeverInvertsNewerOrUnownedEmptyState(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(removing: true, restoring: true, emptyModeMenu: true, sagaMode: mode)
    }

    @Test(arguments: ["missing_confirmation", "wrong_confirmation", "extra_param", "invalid_later", "multiple", "raw_level", "raw_bypass", "nondefault_mode"])
    func removalSagaRejectsUnapprovedOrInvalidWholeRequestsBeforeAnyLeaf(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(removing: true, restoring: true, emptyModeMenu: true, sagaMode: mode)
    }

    @Test(arguments: ["multiple_occupied", "foreign_project", "unreadable"])
    func unverifiedSendRemovalNeverPublishesNativeInverseAuthority(fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(fault, removing: true, observeRemoval: true)
    }

    @Test func restoredSendSourceSupportsAnIndependentChangedDestinationRead() async throws {
        try await assertOccupiedSingleSendRenewal(removing: true, restoring: true, readRestored: "changed_destination")
    }

    @Test(arguments: ["wrong_original", "foreign_project", "retired_source", "replaced_control"])
    func restoredSendReaderRefusesWrongOrLostNativeCustody(fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(removing: true, restoring: true, readRestored: fault)
    }

    @Test(arguments: ["empty_mode_mark_unreadable", "empty_mode_still_enabled", "empty_mode_enabled_unreadable", "after_mode"])
    func typedRemovedSendInverseRefusesUnknownOrEnabledEmptyModes(fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(removing: true, restoring: true, inverseFault: fault,
            survivingSource: true, emptyModeMenu: true)
    }

    @Test(arguments: ["empty_replaced", "empty_shifted", "another_occupied", "foreign_project", "after_level", "after_bypass", "after_mode",
                      "conflicting_echo", "unreadable_echo_mark"])
    func typedRemovedSendInverseRefusesNewerOrUnknownState(fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(removing: true, restoring: true, inverseFault: fault)
    }

    @Test(arguments: ["late_role_nil", "late_role_number", "late_title_nil", "late_title_number", "late_child_role"])
    func removalFinalSelectorCannotSkipUnknownCandidates(fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(fault, removing: true)
    }

    @Test(arguments: ["multiple_occupied", "footprint", "foreign_project", "foreign_focus", "unreadable", "missing_pair", "retired_header", "header_retires_in_final_reads", "second_send_in_final_reads", "foreground_moves_in_final_reads"])
    func removedSingleSendCannotAdoptAmbiguityOrLostOwnership(fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(fault, removing: true)
    }

    @Test(arguments: ["multiple_occupied", "footprint", "level", "bypass", "mode", "foreign_project",
                      "foreign_focus", "unreadable", "missing_pair", "deciding_control", "deciding_level"])
    func retiredSingleSendCannotAdoptAmbiguityOrNewerState(fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(fault)
    }

    @Test func registeredSendModeHasItsVerifiedHandler() throws {
        _ = try #require(OperationHandlerRegistry.handler(tool: "logic_mixer", command: "set_send_mode_verified"))
    }

    @Test(arguments: ["english", "korean", "compact_pan", "compact_post_pan", "compact_post_fader", "compact_pre_fader"])
    func sendModeCensusRequiresMeasuredWholeTitles(fault: String) throws {
        let f = try Fixture(), b = f.builder
        let root = b.element(1_965_2900)
        b.setRole(root, kAXMenuRole as String)
        var titles = fault == "english"
            ? ["Independent Pan", "Post Pan", "Post Fader", "Pre Fader"]
            : ["독립 패닝", "포스트 패닝", "포스트 페이더", "프리 페이더"]
        let compactFaults = ["compact_pan", "compact_post_pan", "compact_post_fader", "compact_pre_fader"]
        if let index = compactFaults.firstIndex(of: fault) {
            titles[index] = ["독립패닝", "포스트패닝", "포스트페이더", "프리페이더"][index]
        }
        let items = titles.enumerated().map { index, title in
            let item = b.element(1_965_2901 + index)
            b.setRole(item, kAXMenuItemRole as String)
            b.setAttribute(item, kAXTitleAttribute as String, title)
            b.setAttribute(item, kAXEnabledAttribute as String, true)
            b.setAttribute(item, "AXMenuItemMarkChar", index == 2 ? "✓" : "")
            b.setChildren(item, [])
            return item
        }
        b.setChildren(root, items)
        let ax = b.makeAXRuntime()
        let observed = AccessibilityChannel.currentSendMode(in: root, runtime: ax)
        let choice = AccessibilityChannel.sendModeMenuChoice(.preFader, in: root, runtime: ax)
        if fault.hasPrefix("compact_") {
            #expect(observed == nil)
            guard case .menuUnread = choice else {
                Issue.record("An unsupported compact title must not grant a mode choice")
                return
            }
        } else {
            let current = try #require(observed)
            #expect(current.mode == .postFader)
            #expect(!current.independentPan)
            #expect(current.otherChecks.isEmpty)
            guard case .item(let item, let path) = choice else {
                Issue.record("Measured whole titles must retain their mode choice")
                return
            }
            #expect(CFEqual(item, items[3]))
            #expect(path == [titles[3]])
        }
    }

    @Test func registeredSendModePreservesItsOccupiedSendRoundtrip() async throws {
        try await assertOccupiedSingleSendRenewal(modeCommand: "roundtrip")
    }

    @Test func registeredSendPostPanPreservesItsOccupiedSendRoundtrip() async throws {
        try await assertOccupiedSingleSendRenewal(modeCommand: "post_pan_roundtrip")
    }

    @Test(arguments: ["preflight", "failure", "cancel"])
    func registeredPostPanSagaOwnsItsActualCompensation(_ outcome: String) async throws {
        try await assertOccupiedSingleSendRenewal(modeCommand: "post_pan_roundtrip", modeSaga: outcome)
    }

    @Test(arguments: ["canonical_plan", "canonical_digest", "multiple_steps", "wrong_before", "noop",
        "unknown_mode", "boolean_mode", "extra_param", "missing_target", "negative_slot", "wrong_inverse", "blank_project"])
    func postPanSagaRetainsItsExactSingletonAdmission(_ fault: String) {
        var params: [String: Value] = ["ordinal": .int(1), "mode": .string("post_pan"),
            "expected_current": .string("post_fader")]
        switch fault {
        case "wrong_before": params["expected_current"] = .string("pre_fader")
        case "noop": params["mode"] = .string("post_fader")
        case "unknown_mode": params["mode"] = .string("post_pan_extra")
        case "boolean_mode": params["mode"] = .bool(true)
        case "extra_param": params["allow_create"] = .bool(true)
        case "negative_slot": params["ordinal"] = .int(-1)
        case "blank_project": params["project_ref"] = .string(" ")
        default: break
        }
        let step = SagaStep(operationID: .mixerSetSendModeVerified,
            targetRef: fault == "missing_target" ? nil : .init(rawValue: "mix_source"), params: params,
            expectedInverse: .init(operationID: .mixerSetSendModeVerified,
                valueParameter: fault == "wrong_inverse" ? "level_db" : "mode"))
        var plan = SagaPlan(steps: fault == "multiple_steps" ? [step, step] : [step], idempotencyKey: "mode-admission")
        if fault == "canonical_plan" { plan.canonicalPlanID = "plan_foreign" }
        if fault == "canonical_digest" { plan.canonicalDigest = String(repeating: "a", count: 64) }
        #expect(!SendModeSagaAdapter.accepts(plan))
    }

    @Test(arguments: ["roundtrip", "post_pan_roundtrip"])
    func checkedModeRenewsRetiredControlsOnTheExactSurvivingStrip(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(survivingSource: true, modeCommand: mode)
    }

    @Test(arguments: ["mode_control_peer", "mode_control_header", "mode_control_raw", "mode_control_duplicate"])
    func survivingModeControlRenewalCannotAdoptChangedCustody(fault: String) async throws {
        let boundary = ModePeerBoundary()
        try await assertOccupiedSingleSendRenewal(fault, survivingSource: true,
            modeCommand: "post_pan_roundtrip", modePeerBoundary: boundary)
        #expect(boundary.state == "B", "\(boundary.receipt)")
        #expect(boundary.leafCount == 1, "Unknown after-state must not cause another mode leaf")
    }

    @Test(arguments: ["roundtrip", "post_pan_roundtrip"], ["failure", "cancel"])
    func existingModeSagaKeepsOwnedCompensationAfterControlRetirement(mode: String, outcome: String) async throws {
        try await assertOccupiedSingleSendRenewal(survivingSource: true, modeCommand: mode, modeSaga: outcome)
    }

    @Test(arguments: ["preflight", "failure", "cancel"])
    func registeredSendModeSagaOwnsItsActualCompensation(_ outcome: String) async throws {
        try await assertOccupiedSingleSendRenewal(modeCommand: "roundtrip", modeSaga: outcome)
    }

    @Test(arguments: ["roundtrip", "post_pan_roundtrip"], ["no_observer", "lost_observer", "late_inverse_mode", "late_inverse_level",
        "late_inverse_document", "wrong_hash", "wrong_project", "wrong_target", "wrong_slot"])
    func registeredSendModeSagaRefusesUnownedOrChangedEffects(mode: String, fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(modeCommand: mode, modeSaga: fault)
    }

    final class ModeEffectBoundary: @unchecked Sendable {
        var observed: [AccessibilityChannel.ChangedSendModeObservation] = []
        var permittedAtCapture: [Bool] = []
        var fault: String?
        var faultReached = false
        var permittedAfterFault: [Bool] = []
    }

    @Test(arguments: ["roundtrip", "post_pan_roundtrip"])
    func registeredSendModePublishesOnlyItsOwnNativeEffect(mode: String) async throws {
        let boundary = ModeEffectBoundary()
        try await assertOccupiedSingleSendRenewal(modeCommand: mode, modeEffectBoundary: boundary)
        #expect(boundary.observed.count == 2, "Both real registered leaves must publish their own native mode proof")
        guard boundary.observed.count == 2 else { return }
        #expect(boundary.permittedAtCapture == [true, true])
        let forward = boundary.observed[0], inverse = boundary.observed[1]
        let desired: AccessibilityChannel.SendMode = mode == "post_pan_roundtrip" ? .postPan : .preFader
        #expect(forward.before.mode == .postFader && forward.after.mode == desired)
        #expect(inverse.before.mode == desired && inverse.after.mode == .postFader)
        #expect(forward.checkedDestination == .stereoOutput && inverse.checkedDestination == .stereoOutput)
        if forward.before.independentPan { #expect(forward.after.independentPan) }
        else { #expect(!forward.after.independentPan) }
        #expect(forward.original.track.matches(forward.current.track))
    }

    @Test(arguments: ["roundtrip", "post_pan_roundtrip"], ["foreign_document", "changed_control", "changed_peer", "boolean_raw"])
    func nativeSendModeEffectRejectsChangedCustody(mode: String, fault: String) async throws {
        let boundary = ModeEffectBoundary()
        boundary.fault = fault
        let leaf = ModePeerBoundary()
        try await assertOccupiedSingleSendRenewal(modeCommand: mode,
            modePeerBoundary: leaf, modeEffectBoundary: boundary)
        #expect(leaf.leafCount == 1, "Invalidate only an effect from the actual mode leaf")
        #expect(boundary.observed.count == 1 && boundary.permittedAtCapture == [true])
        #expect(boundary.faultReached, "Reach the actual native mode effect before changing its protected facts")
        #expect(boundary.permittedAfterFault == [false])
    }

    final class BypassCensusBoundary: @unchecked Sendable {
        var censuses = 0, lastValueReads = -1
        var insideNativeWriter = false
        let injectAt: Int?
        init(injectAt: Int? = nil) { self.injectAt = injectAt }
    }

    final class ModePeerBoundary: @unchecked Sendable {
        var peerReads = 0, beforeLeafPeerReads = 0, mutations = 0, leafCount = 0
        var injectAt = -1
        var state = "", receipt = ""
        let independentPan: Bool
        init(independentPan: Bool = false) { self.independentPan = independentPan }
    }

    @Test(arguments: [false, true])
    func registeredSendModeFinalPeerReadCannotHideModeOrPan(independentPan: Bool) async throws {
        let healthy = ModePeerBoundary()
        try await assertOccupiedSingleSendRenewal(modeCommand: "roundtrip", modePeerBoundary: healthy)
        #expect(healthy.state == "A" && healthy.leafCount == 1 && healthy.beforeLeafPeerReads > 0)
        let fault = ModePeerBoundary(independentPan: independentPan)
        fault.injectAt = healthy.beforeLeafPeerReads
        try await assertOccupiedSingleSendRenewal(modeCommand: "roundtrip", modePeerBoundary: fault)
        #expect(fault.mutations == 1, "Reach the final peer read after the deciding mode check")
        #expect(fault.state == "C", "\(fault.receipt)")
        #expect(fault.leafCount == 0, "An intervening checked mode or Independent Pan edit must prevent the leaf")
    }

    @Test(arguments: ["noop", "independent_pan"])
    func registeredSendModeUsesOnlyItsCheckedMode(mode: String) async throws {
        try await assertOccupiedSingleSendRenewal(modeCommand: mode)
    }

    @Test(arguments: ["missing", "duplicate", "unread_mark", "no_checked_mode", "two_checked_modes",
                      "wrong_target", "wrong_project", "unsupported_mode", "boolean_mode", "extra_param",
                      "expired_pair", "late_document", "late_level", "late_bypass", "late_play", "late_mode", "late_peer", "boolean_raw"])
    func registeredSendModeRefusesUnownedOrUnknownBefore(fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(modeCommand: fault)
    }

    @Test(arguments: ["after_route", "after_level", "after_bypass", "after_independent_pan", "after_source", "after_ack_only", "after_peer", "after_boolean_raw"])
    func registeredSendModeCannotInventItsAfterOrInverse(fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(modeCommand: fault)
    }

    @Test(arguments: ["observed", "leaf_popup_no_value", "occupied_peer"])
    func registeredFreshEmptySendCreatesOnlyItsExactControl(scope: String) async throws {
        try await assertOccupiedSingleSendRenewal(freshEmpty: scope)
    }

    @Test(arguments: ["missing_peer_level", "missing_peer_bypass", "three_empty", "occupied", "wrong_target", "wrong_project", "expired_pair",
                      "unread_mark", "conflicting_route", "late_empty", "late_disabled", "late_popup_role", "late_leaf_role", "late_leaf_title", "leaf_document", "leaf_window", "leaf_focused_window", "leaf_focus_unreadable", "final_cancel", "final_gate_loss", "late_document", "late_play", "before_peer"])
    func registeredFreshEmptySendRefusesLostOrAmbiguousBefore(fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(freshEmpty: fault)
    }

    @Test(arguments: ["padded_source", "peer_padding", "peer_occupied", "peer_padding_three", "peer_padding_lost", "after_source", "after_mode"])
    func registeredFreshEmptySendVerifiesOnlyItsQualifiedAfter(fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(freshEmpty: fault)
    }

    @Test func registeredFreshEmptySendFinalPeerReadCannotMaskTargetChange() async throws {
        let witness = try Fixture()
        try await assertOccupiedSingleSendRenewal(freshEmpty: "calibrate_late_target", recordFreshFinalPeerRead: {
            witness.routingIndependentSendReads = $0
        })
        #expect(witness.routingIndependentSendReads > 0)
        try await assertOccupiedSingleSendRenewal(freshEmpty: "late_target",
            freshAfterTargetReads: witness.routingIndependentSendReads)
    }

    @Test func registeredFreshEmptySendRejectsBooleanRawAfterLeaf() async throws {
        try await assertOccupiedSingleSendRenewal(freshEmpty: "boolean_after")
    }

    @Test func registeredFreshEmptySendSagaPreflightReadsItsActualEmptySource() async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, freshEmpty: "observed", creationSaga: "preflight")
    }

    @Test(arguments: ["failure", "cancel", "peer_padding"])
    func registeredFreshEmptySendSagaRemovesOnlyItsActualCreatedControl(_ outcome: String) async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true,
            freshEmpty: outcome == "peer_padding" ? "peer_padding" : "observed",
            creationSaga: outcome == "peer_padding" ? "failure" : outcome)
    }

    @Test(arguments: ["no_observer", "lost_observer", "late_inverse_level", "late_inverse_raw_boolean",
        "late_inverse_bypass", "late_inverse_mode", "late_inverse_leaf_mode", "late_inverse_peer",
        "late_inverse_control", "late_inverse_document", "late_inverse_route", "wrong_hash",
        "wrong_project", "wrong_target", "wrong_slot", "unknown_creation_mode"])
    func registeredFreshEmptySendSagaRefusesUnownedOrChangedCreation(_ fault: String) async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, freshEmpty: "observed", creationSaga: fault)
    }

    @Test(arguments: [false, true])
    func registeredFreshEmptySendFinalPeerReadCannotHideModeOrPan(independentPan: Bool) async throws {
        let healthy = ModePeerBoundary()
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, freshEmpty: "observed",
            modePeerBoundary: healthy, creationSaga: "failure")
        #expect(healthy.beforeLeafPeerReads > 0)
        let fault = ModePeerBoundary(independentPan: independentPan)
        fault.injectAt = healthy.beforeLeafPeerReads
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, freshEmpty: "observed",
            modePeerBoundary: fault, creationSaga: "late_inverse_peer_mode")
        #expect(fault.mutations == 1, "Reach the actual final peer read before No Send")
    }

    func assertFreshCreationSaga(_ creationSaga: String, fixture f: Fixture,
        cache: StateCache, registry: TargetRegistry, router: ChannelRouter, gate: LogicMutationGate,
        reference: TargetReference, params: [String: Value]) async throws {
        let b = f.builder
        let journal = SagaJournal(maxRecords: 1), key = "owned-fresh-send-creation"
        let creationDependencies = HandlerDependencies(router: router, cache: cache, targetRegistry: registry,
            poller: StatePoller(axChannel: f.channel(), cache: cache,
                runtime: .init(hasVisibleWindow: { true }, projectFileReader: .unavailable, keyboardFocus: { .notTextEditing })),
            dialogPresent: { false }, supportBundleExporter: nil, sagaJournal: journal,
            mutationGate: gate, liveTrackNames: { [:] }, verifiedGate: VerifiedOpGate())
        var stepParams = params
        stepParams.removeValue(forKey: "target_ref")
        if creationSaga == "wrong_project" { stepParams["project_ref"] = .string("prj_foreign") }
        if creationSaga == "wrong_slot" { stepParams["ordinal"] = .int(1) }
        var wire: [String: Value] = ["idempotency_key": .string(key),
            "steps": .array([.object([
                "operation_id": .string(OperationID.mixerSetSendOutputVerified.rawValue),
                "target_ref": .string(creationSaga == "wrong_target"
                    ? "mix_00000000-0000-0000-0000-000000000000" : reference.rawValue), "params": .object(stepParams),
                "expected_inverse": .object([
                    "operation_id": .string(OperationID.mixerSetSendOutputVerified.rawValue),
                    "value_parameter": .string("destination")])])])]
        let preflight = try #require(OperationHandlerRegistry.handler(tool: "logic_system", command: "saga_preflight"))
        let preview = await FeatureFlags.withAdr004MutationSagaForTests(true) { await preflight(creationDependencies, wire) }
        let previewBody = try #require(sharedJSONObject(sharedToolText(preview)))
        let ready = try #require(previewBody["ok"] as? Bool, "\(sharedToolText(preview))")
        if ["wrong_project", "wrong_target", "wrong_slot"].contains(creationSaga) {
            #expect(!ready && f.routingDestinationPresses == 0)
            return
        }
        #expect(ready, "The actual registered preflight must observe the held sole-empty source: \(sharedToolText(preview))")
        #expect(f.routingDestinationPresses == 0 && f.routingRemovedSend == nil)
        if creationSaga == "preflight" { return }
        await router.register(SendRemovalSagaResultBoundary(base: f.channel(), journal: journal,
            mode: creationSaga, idempotencyKey: key,
            afterForward: {
                switch creationSaga {
                case "late_inverse_level": b.setAttribute(b.element(1_965_2644), kAXValueAttribute as String, 1)
                case "late_inverse_raw_boolean": b.setAttribute(b.element(1_965_2644), kAXValueAttribute as String, false)
                case "late_inverse_bypass": b.setAttribute(b.element(1_965_2642), kAXValueAttribute as String, 1)
                case "late_inverse_mode":
                    b.setAttribute(b.element(1_965_2603), "AXMenuItemMarkChar", "")
                    b.setAttribute(b.element(1_965_2771), "AXMenuItemMarkChar", "✓")
                case "late_inverse_peer": b.setChildren(f.strips[0], b.makeAXRuntime().children(f.strips[0]) + [b.element(1_965_2660)])
                case "late_inverse_control":
                    let group = b.element(1_965_2899)
                    b.setRole(group, kAXGroupRole as String)
                    b.setChildren(group, b.makeAXRuntime().children(b.element(1_965_2641)))
                    b.setChildren(b.element(1_965_2600), b.makeAXRuntime().children(b.element(1_965_2600)).map {
                        CFEqual($0, b.element(1_965_2641)) ? group : $0
                    })
                case "late_inverse_document": b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                case "late_inverse_route":
                    b.setAttribute(b.element(1_965_2602), kAXTitleAttribute as String, "Bus 1 → Existing")
                    b.setAttribute(b.element(1_965_2606), "AXMenuItemMarkChar", "")
                default: return
                }
                f.routingLateScopeInjected = true
            },
            observedResult: { f.creationForwardReceipt = $0.message }))
        wire["confirmed_plan_hash"] = .string(SagaJournal.planHash(try SagaWire.plan(from: wire)))
        if creationSaga == "wrong_hash" { wire["confirmed_plan_hash"] = .string(String(repeating: "0", count: 64)) }
        let execute = try #require(OperationHandlerRegistry.handler(tool: "logic_system", command: "saga_execute"))
        let applied = await FeatureFlags.withAdr004MutationSagaForTests(true) { await execute(creationDependencies, wire) }
        let appliedBody = try #require(sharedJSONObject(sharedToolText(applied)))
        if creationSaga == "wrong_hash" {
            #expect(appliedBody["state"] as? String == "C" && f.routingDestinationPresses == 0)
            let wrote = try #require(appliedBody["write_attempted"] as? Bool); #expect(!wrote)
            return
        }
        if ["no_observer", "lost_observer", "unknown_creation_mode"].contains(creationSaga) || creationSaga.hasPrefix("late_inverse_") {
            let terminal = try #require(appliedBody["saga_state"] as? String)
            #expect(appliedBody["state"] as? String == "B" && terminal != "completed" && terminal != "fullyCompensated",
                "\(sharedToolText(applied))")
            let expectedWrites = creationSaga == "no_observer" ? 0 : 1
            #expect(f.routingDestinationPresses == expectedWrites && !gate.isHeldByEntitledHolder())
            if creationSaga.hasPrefix("late_inverse_") || creationSaga == "unknown_creation_mode" {
                #expect(f.routingLateScopeInjected)
            }
            let replay = await FeatureFlags.withAdr004MutationSagaForTests(true) { await execute(creationDependencies, wire) }
            let replayBody = try #require(sharedJSONObject(sharedToolText(replay)))
            let duplicate = try #require(replayBody["duplicate"] as? Bool); #expect(duplicate)
            #expect(replayBody["state"] as? String == "B" && f.routingDestinationPresses == expectedWrites)
            return
        }
        #expect(f.creationForwardReceipt.flatMap(sharedJSONObject)?["state"] as? String == "A",
            "Reach the real native creation before testing its missing compensation: \(f.creationForwardReceipt ?? "missing")")
        #expect(appliedBody["saga_state"] as? String == "fullyCompensated",
            "Forward: \(f.creationForwardReceipt ?? "missing"); Saga: \(sharedToolText(applied))")
        #expect(f.routingDestinationPresses == 2, "Exactly one creation and its own No Send inverse")
        #expect(AXLogicProElements.sendSlotObservations(in: b.element(1_965_2700), runtime: f.logic().ax)
            == [.init(ordinal: 0, state: .observedEmpty)])
        let replay = await FeatureFlags.withAdr004MutationSagaForTests(true) { await execute(creationDependencies, wire) }
        let replayBody = try #require(sharedJSONObject(sharedToolText(replay)))
        if creationSaga == "cancel" {
            #expect(replayBody["error"] as? String == HonestContract.FailureError.unsupportedState.rawValue)
        } else {
            let duplicate = try #require(replayBody["duplicate"] as? Bool); #expect(duplicate)
        }
        #expect(f.routingDestinationPresses == 2 && !gate.isHeldByEntitledHolder())
        return
    }

    func assertSurvivingModeControlReadback(_ f: Fixture, originalList: AXUIElement,
        body: [String: Any], selectionsBefore: Int) {
        #expect(f.selections.count > selectionsBefore, "Same-strip renewal still needs an actual original-header observation and inverse")
        #expect(body["source_renewal"] as? String != nil)
        let role: String? = AXHelpers.getAttribute(f.strips[1], kAXRoleAttribute as String, runtime: f.logic().ax)
        #expect(role == kAXLayoutItemRole as String)
        let oldList: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(originalList,
            kAXRoleAttribute as String, runtime: f.logic().ax)
        if case .failure(let error) = oldList { #expect(error.raw == AXError.invalidUIElement.rawValue) }
        else { Issue.record("The old Send control, not the original strip, must actually retire") }
    }

    @Test("An already-correct Bus Send is freshly verified without a routing write")
    func canonicalMatchingBusSendUsesCheckedReadback() async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "matching", canonicalBus: true,
                canonicalMatching: true)
        }
    }

    @Test("Matching Bus Send verification retains approval and exact native custody",
          arguments: ["wrong_digest", "unconfirmed", "wrong_project", "replacement", "late_replacement",
                      "destination", "level", "bypass", "mode", "unread_mark", "source_retired", "cleanup_focus"])
    func canonicalMatchingBusSendRefusesChangedEvidence(_ fault: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "matching", canonicalBus: true,
                canonicalMatching: true, matchingFault: fault)
        }
    }

    @Test(arguments: ["forward", "cancel"], [false, true])
    func canonicalExistingBusSendUsesItsQualifiedReceiversAndOwnedInverse(mode: String, named: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: mode, canonicalBus: true,
                canonicalBusChange: true, canonicalName: named)
        }
    }

    @Test("One captured source composes its existing direct Output and occupied Send without widening authority",
          arguments: ["completed", "preflight_drift", "cancel_after_output", "post_output_send_drift",
            "output_replacement_cancel_after_both", "main_output_drift_after_send",
            "send_prewrite_refusal_after_renewal"])
    func canonicalDirectOutputAndOccupiedSendShareOneBoundedSaga(_ outcome: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "forward", canonicalBus: true,
                canonicalBusChange: true,
                canonicalBusReceiverFault: outcome == "send_prewrite_refusal_after_renewal"
                    ? "physical_source_read_renewal" : nil,
                combinedOutputSend: outcome,
                decidingSendFault: outcome == "send_prewrite_refusal_after_renewal"
                    ? "late_leaf_refusal" : nil)
        }
    }

    @Test func canonicalDirectOutputAndSendRemovalRechecksOutputAtTheRemovalReceipt() async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(removing: true, restoring: true,
                emptyModeMenu: true, canonicalSend: "forward", canonicalBusChange: true,
                combinedOutputSend: "main_output_drift_after_send_removal")
        }
    }

    @Test("An occupied Send forward uses its actual checked peer headers for source verification")
    func occupiedSendForwardUsesItsCheckedPeerHeaders() async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "forward", canonicalBus: true, canonicalBusChange: true,
                canonicalBusReceiverFault: "physical_source_read_renewal", measureForwardAssociations: true)
        }
    }

    @Test(arguments: ["forward", "cancel"])
    func canonicalBusStereoDepartureUsesCapturedInputsAndOwnEffect(mode: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: mode, canonicalBus: true,
                canonicalBusChange: true, canonicalBusStereoReturn: true,
                canonicalBusReceiverFault: "physical_source")
        }
    }

    @Test func canonicalBusStereoDepartureDoesNotRequireAnUnrelatedBusReceiver() async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "cancel", canonicalBus: true,
                canonicalBusChange: true, canonicalBusStereoReturn: true, canonicalBusReceiverFault: "missing_after")
        }
    }

    @Test func canonicalBusStereoDepartureRetainsItsEffectThroughInputReadRenewal() async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "cancel", canonicalBus: true,
                canonicalBusChange: true, canonicalBusStereoReturn: true,
                canonicalBusReceiverFault: "physical_source_inverse_read_renewal")
        }
    }

    @Test(arguments: ["missing_before", "checked_before_at_capture", "checked_before_after_preview",
                      "checked_before_after_forward", "checked_source_after_preview", "checked_source_after_forward"])
    func canonicalBusStereoDepartureRefusesMissingOrChangedInputProof(fault: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "cancel", canonicalBus: true,
                canonicalBusChange: true, canonicalBusStereoReturn: true, canonicalBusReceiverFault: fault)
        }
    }

    @Test(arguments: ["physical_source_inverse_read_renewal_peer_volume", "physical_source_inverse_read_renewal_mode",
                      "physical_source_inverse_read_renewal_project"])
    func canonicalBusStereoDepartureCannotRenewChangedProtectedState(fault: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "cancel", canonicalBus: true,
                canonicalBusChange: true, canonicalBusStereoReturn: true, canonicalBusReceiverFault: fault)
        }
    }

    @Test(arguments: ["missing_before", "missing_after"], [false, true])
    func canonicalExistingBusSendRequiresBothReturnAndForwardReceivers(fault: String, named: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "missing_receiver", canonicalBus: true,
                canonicalBusChange: true, canonicalBusReceiverFault: fault, canonicalName: named)
        }
    }

    @Test(arguments: ["checked_before_at_capture", "checked_after_at_capture",
                      "checked_before_after_preview", "checked_after_after_preview",
                      "checked_before_after_forward", "checked_source_after_preview",
                      "checked_source_after_forward"], [false, true])
    func canonicalExistingBusSendChecksReceiverMenusRatherThanCaptions(fault: String, named: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: fault.hasSuffix("after_forward") ? "cancel" : "forward",
                canonicalBus: true, canonicalBusChange: true, canonicalBusReceiverFault: fault, canonicalName: named)
        }
    }

    @Test("An external source name cannot authorize a later existing-Bus Send leaf", arguments: [false, true])
    func canonicalNamedExistingBusSendRefusesALateExternalName(expired: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "late_name", canonicalBus: true,
                canonicalBusChange: true, canonicalName: true, expireInspectionBeforeSendRead: expired)
        }
    }

    @Test("An owned name keeps the original Send source after historical inspection expiry", arguments: ["forward", "cancel"])
    func canonicalNamedExistingBusSendKeepsItsPairBeforeFirstReadAfterInspectionExpires(mode: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: mode, canonicalBus: true,
                canonicalBusChange: true, canonicalName: true, expireInspectionBeforeSendRead: true)
        }
    }

    @Test("An owned Mixer name may propagate while checking existing Bus inputs", arguments: ["forward", "cancel"])
    func canonicalNamedExistingBusSendAcceptsNamePropagationDuringInputRead(mode: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: mode, canonicalBus: true,
                canonicalBusChange: true, canonicalName: true, mixerNameAfterInputRead: "Selected Canonical")
        }
    }

    @Test("An input read cannot adopt an unrelated Mixer name")
    func canonicalNamedExistingBusSendRefusesForeignNameDuringInputRead() async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "forward", canonicalBus: true,
                canonicalBusChange: true, canonicalName: true, mixerNameAfterInputRead: "External")
        }
    }

    @Test(arguments: ["forward", "cancel"])
    func canonicalExistingBusSendRetainsItsCheckedPhysicalSourceInput(mode: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: mode, canonicalBus: true, canonicalBusChange: true,
                canonicalBusReceiverFault: "physical_source")
        }
    }

    @Test("Canonical Send input prerequisites keep the admitted Mixer census while their own popup is open",
          arguments: ["forward", "cancel"], [false, true])
    func canonicalExistingBusSendReadsInputsThroughItsHeldMixer(mode: String, anotherWindow: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: mode, canonicalBus: true, canonicalBusChange: true,
                canonicalBusReceiverFault: "physical_source_scoped_input", stableDestinationBulkReads: true,
                scopedInputAdditionalWindow: anotherWindow)
        }
    }

    @Test("Selected routing capture reads its popups through its actual held Mixer", arguments: ["selection", "whole_project"])
    func routingCaptureKeepsItsHeldInputReadScope(scope: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "forward", canonicalBus: true, canonicalBusChange: true,
                canonicalBusReceiverFault: "physical_source_scoped_input", stableDestinationBulkReads: true,
                captureInputReadScope: scope)
        }
    }

    @Test("An input read borrowing a held Mixer still uses the existing native-popup custody path",
          arguments: ["unscoped", "unscoped_ordinary", "owned", "foreign_scope", "guarded_ordinary", "guarded_ordinary_document",
                      "guarded_ordinary_window", "guarded_ordinary_source", "guarded_ordinary_gate",
                      "guarded_native", "guarded_native_document",
                      "guarded_native_window", "guarded_native_source", "guarded_native_root",
                      "guarded_native_editor", "guarded_native_gate"])
    func heldInputReadPreservesNativePopupWithoutFocusedWindow(scope: String) async throws {
        let f = try Fixture(), b = f.builder
        f.useBulkReads = scope == "guarded_ordinary" || scope == "unscoped_ordinary"
        let ordinary = scope.hasPrefix("guarded_ordinary") || scope == "unscoped_ordinary"
        let input = b.element(1_971_980), root = b.element(1_971_981), echo = b.element(1_971_982)
        let parent = b.element(1_971_983), submenu = b.element(1_971_984), leaf = b.element(1_971_985)
        let wrapper = b.element(1_971_986), frame = CGRect(x: 20, y: 100, width: 230, height: 175)
        let outer = b.element(1_971_987)
        b.setRole(f.mixer, kAXLayoutAreaRole as String); b.setAttribute(f.mixer, kAXDescriptionAttribute as String, "Mixer")
        b.setRole(outer, kAXGroupRole as String); b.setAttribute(outer, kAXDescriptionAttribute as String, "Mixer")
        let windowChildren = b.makeAXRuntime().children(f.window)
        b.setChildren(outer, [f.mixer])
        b.setChildren(f.window, windowChildren.map { CFEqual($0, f.mixer) ? outer : $0 })
        b.setButton(input, description: "Bus 1", help: "Input slot. Choose the channel strip input source.",
            x: 0, y: 0, width: 1, height: 1)
        b.setChildren(input, [])
        b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]) + [input])
        for (node, role, title) in [(root, kAXMenuRole, ""), (echo, kAXMenuItemRole, "Bus 1"),
                                   (parent, kAXMenuItemRole, "Bus"), (submenu, kAXMenuRole, ""),
                                   (leaf, kAXMenuItemRole, "Bus 1")] {
            b.setRole(node, role as String); b.setAttribute(node, kAXTitleAttribute as String, title)
            b.setChildren(node, [])
        }
        for node in [echo, leaf] { b.setAttribute(node, "AXMenuItemMarkChar", "✓") }
        b.setChildren(submenu, [leaf]); b.setChildren(parent, [submenu]); b.setChildren(root, [echo, parent])
        b.setActionNames(input, [kAXPressAction as String]); b.setActionNames(root, [kAXCancelAction as String])
        b.setRole(wrapper, kAXPopUpButtonRole as String)
        b.setAttribute(wrapper, kAXParentAttribute as String, f.mixer)
        b.setAttribute(wrapper, kAXWindowAttribute as String, f.window)
        b.setFrame(root, x: frame.minX, y: frame.minY, width: frame.width, height: frame.height)
        f.routingFocusHit = { _, _ in .success(f.routingNativePopupFrame == nil ? nil : echo) }
        f.routingReadResult = { element, attribute in
            if !ordinary, f.routingNativePopupFrame != nil, CFEqual(element, f.app), attribute == kAXFocusedWindowAttribute as String {
                if scope == "guarded_native_window" { return .success(b.element(1_971_988)) }
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            return nil
        }
        f.routingAction = { element, action in
            if CFEqual(element, input), action == kAXPressAction as String {
                b.setChildren(wrapper, [root]); f.routingNativePopupFrame = frame; f.inputMenuPresses += 1
                if ordinary { b.setChildren(f.mixer, b.makeAXRuntime().children(f.mixer) + [root]) }
                switch scope {
                case "guarded_native_document", "guarded_ordinary_document":
                    b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                case "guarded_ordinary_window": b.setAttribute(f.app, kAXFocusedWindowAttribute as String, b.element(1_971_988))
                case "guarded_native_source", "guarded_ordinary_source":
                    b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]).filter { !CFEqual($0, input) })
                case "guarded_native_root": b.setChildren(wrapper, [])
                case "guarded_native_editor":
                    let editor = b.element(1_971_989)
                    b.setRole(editor, kAXTextFieldRole as String); b.setAttribute(editor, kAXValueAttribute as String, "Editing")
                    b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, editor)
                default: break
                }
                return true
            }
            if CFEqual(element, root), action == kAXCancelAction as String {
                if ordinary { b.setChildren(f.mixer, b.makeAXRuntime().children(f.mixer).filter { !CFEqual($0, root) }) }
                b.setChildren(wrapper, []); f.routingNativePopupFrame = nil
                return true
            }
            Issue.record("Only the acquired input popup and its Cancel may run"); return false
        }
        let gate = LogicMutationGate(), claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: {
            gate.stillOwns(claim) && (!scope.hasSuffix("_gate") || f.routingNativePopupFrame == nil)
        })
        try await OperationTraceContext.$current.withValue(context) {
            let runtime = f.logic()
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: runtime, expectedProject: nil, requiresProjectReference: false))
            var borrowed = scope.hasPrefix("unscoped") || scope.hasPrefix("guarded_native") ? nil : held
            if scope == "foreign_scope" {
                b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                borrowed = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                    logic: runtime, expectedProject: nil, requiresProjectReference: false))
                b.setAttribute(f.window, kAXDocumentAttribute as String, held.document)
            }
            let owner = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer,
                strip: f.strips[1], document: held.document)
            let readScope = borrowed
            let focus = AccessibilityChannel.OwnedTrackStackObservationNavigation.ReadFocusScope()
            let readGuard = AXHelpers.HelpReadGuard(allowHelpReads: true, stop: {
                guard scope.hasPrefix("guarded_native") || ordinary else { return false }
                let permitted = focus.permits() || held.permitsRead()
                if !permitted, f.routingForeignHelpFirstStack.isEmpty { f.routingForeignHelpFirstStack = Thread.callStackSymbols }
                return !permitted
            })
            let discoveriesBeforeRead = f.coupledGuardPopulationScans
            let read = await AXHelpers.HelpReadGuard.$current.withValue(readGuard) {
                await AXMixerStripBinding.$current.withValue(owner) {
                    await AccessibilityChannel.getInputBusObservation(runtime: runtime, timing: .immediate,
                        observingPopupFocus: { f.routingPopupReadFocusRetained = $0 != nil; focus.retainRoutingPopupFocus($0) },
                        readingOriginalScope: readScope)
                }
            }
            if scope == "guarded_ordinary" {
                #expect(f.coupledGuardPopulationScans == discoveriesBeforeRead,
                    "Use the actual original held census at entry as well as inside its ordinary Input popup")
            } else if scope == "unscoped_ordinary" {
                #expect(f.coupledGuardPopulationScans > discoveriesBeforeRead,
                    "Unscoped/native readers retain their existing global discovery")
            }
            #expect(!f.routingPopupReadFocusRetained, "Every reader exit clears its temporary native focus proof")
            if scope.hasPrefix("guarded_native_") || scope.hasPrefix("guarded_ordinary_") {
                #expect(read.assignment == nil, "A changed source, project, root, focus or gate cannot qualify input")
                return
            }
            if scope == "foreign_scope" {
                #expect(read.assignment == nil)
                #expect(f.inputMenuPresses == 0, "Reject foreign metadata before acquiring a popup")
                #expect(held.permitsRead(), "The foreign scope cannot retire the original observation")
                return
            }
            #expect(read.assignment == .bus(1), "Actual native input read: \(read.result.message)")
            #expect(f.inputMenuPresses == 1)
            #expect(f.routingNativePopupFrame == nil, "The acquired native popup must actually close")
            if scope == "guarded_native" || scope == "guarded_ordinary" {
                #expect(held.permitsRead(), "A qualified native popup cannot retire the original capture: \(f.routingForeignHelpFirstStack.joined(separator: "\n"))")
            }
        }
    }

    @Test(arguments: ["forward", "cancel"], [false, true])
    func canonicalExistingBusSendSurvivesItsOwnedInputReadRenewal(mode: String, named: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: mode, canonicalBus: true, canonicalBusChange: true,
                canonicalBusReceiverFault: "physical_source_read_renewal", canonicalName: named)
        }
    }

    @Test(arguments: ["forward", "cancel"], [false, true])
    func canonicalNamedBusSendChecksItsFootprintAfterInputRenewal(mode: String, bulk: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: mode, canonicalBus: true, canonicalBusChange: true,
                canonicalBusReceiverFault: "physical_source_read_renewal", canonicalName: true,
                stableDestinationBulkReads: bulk, measureNamedBusPreInput: true)
        }
    }

    @Test("Named Bus Send corroborates an unrequested peer becoming readable after its actual Input renewal",
          arguments: ["forward", "cancel"])
    func canonicalNamedBusSendCorroboratesNewlyReadablePeer(mode: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: mode, canonicalBus: true, canonicalBusChange: true,
                canonicalBusReceiverFault: "physical_source_read_renewal", canonicalName: true,
                peerDisplayHydration: true)
        }
    }

    @Test("Named Bus Send refuses a peer or custody change in its corroborating native sample",
          arguments: ["input", "slot", "owner", "project"])
    func canonicalNamedBusSendRejectsChangedCorroboratingPeer(fault: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "forward", canonicalBus: true, canonicalBusChange: true,
                canonicalBusReceiverFault: "physical_source_read_renewal", canonicalName: true,
                peerDisplayHydration: true, peerDisplaySecondSampleFault: fault)
        }
    }

    @Test(arguments: [false, true])
    func canonicalNamedBusSendCorroboratesModeAfterInputRenewal(bulk: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "forward", canonicalBus: true, canonicalBusChange: true,
                canonicalBusReceiverFault: "physical_source_read_renewal", canonicalName: true,
                stableDestinationBulkReads: bulk, decidingSendFault: "mode", measureNamedBusPreInput: true)
        }
    }

    @Test("Canonical Send corroborates its approved before-state in the deciding popup without a duplicate read lifecycle",
          arguments: ["healthy", "level", "bypass", "mode", "project",
                      "late_action_mode", "late_choice_mode", "late_bus_mode"])
    func canonicalSendDecidingPopupRetainsItsApprovedBeforeState(fault: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "forward", canonicalBus: true,
                canonicalBusChange: true, stableDestinationBulkReads: fault.hasPrefix("late_"),
                decidingSendFault: fault)
        }
    }

    @Test("An owned changed Send retains only its effect through inverse input-read renewal",
          arguments: ["healthy", "peer_volume", "level", "mode", "destination", "project"])
    func canonicalExistingBusSendRetainsItsEffectThroughInverseInputReadRenewal(fault: String) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "cancel", canonicalBus: true, canonicalBusChange: true,
                canonicalBusReceiverFault: "physical_source_inverse_read_renewal" + (fault == "healthy" ? "" : "_" + fault))
        }
    }

    @Test("The owned inverse corroborates its original expected Send in its deciding popup after Input renewal",
          arguments: [false, true], [false, true])
    func canonicalInverseUsesItsDecidingPopupAfterInputRenewal(named: Bool, bulk: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "cancel", canonicalBus: true, canonicalBusChange: true,
                canonicalBusReceiverFault: "physical_source_inverse_read_renewal", canonicalName: named,
                stableDestinationBulkReads: bulk, singleInverseWriterPopup: true)
        }
    }

    @Test("A restored Send source needs one changed-strip challenge and its verified return",
          arguments: [false, true], [false, true])
    func anOwnedSendInverseDoesNotCollectUnneededAssociations(named: Bool, stable: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "cancel", canonicalBus: true, canonicalBusChange: true,
                canonicalName: named, stableDestinationControls: stable, measureInverseAssociations: true)
        }
    }

    // #1618: the Aux creation reaches the press with a complete footprint, and refuses when the footprint, the
    // control or the foreground changes during the last reads.
    @Test("An Aux creation presses once its custody holds, and refuses a change in the last reads",
          arguments: [nil, "second_send_in_final_reads", "foreground_moves_in_final_reads", "clustered_peer",
                      "clustered_peer_unread_knob", "census_level_changes", "walk_foreground_lost", "walk_gate_lost",
                      "source_display_unread"] as [String?])
    func auxCreationPressesOnlyWithItsFinalCustody(fault: String?) async throws {
        try await assertOccupiedSingleSendRenewal(fault, existingBus: true, sendGeometry: true, auxCreation: true)
    }

    @Test("An occupied Send retains the actual pre-popup geometry through post-press source renewal")
    func occupiedSendRenewalRetainsPrePopupMixerGeometry() async throws {
        try await assertOccupiedSingleSendRenewal(sendGeometry: true)
    }

    @Test(arguments: [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16])
    func canonicalExistingBusSendRenewsHelpCustodyDuringInverseControlScan(roleSample: Int) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "cancel", canonicalBus: true, canonicalBusChange: true,
                canonicalBusReceiverFault: "checked_inverse_help", inverseHelpRole: roleSample)
        }
    }

    @Test("An actual changed named Send checks its exact control and protected slots in one fresh census",
          arguments: [false, true], [false, true])
    func canonicalNamedBusSendUsesOneEffectCustodyCensus(stable: Bool, bulk: Bool) async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, restoring: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "forward", canonicalBus: true, canonicalBusChange: true,
                canonicalName: true, stableDestinationControls: stable, stableDestinationBulkReads: bulk,
                measureChangedPermissionCensus: true)
        }
    }

    @Test("A different Bus Send goal does not gain write authority from matching-goal support")
    func canonicalMatchingBusSendCannotAdmitAnotherBus() async throws {
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            try await assertOccupiedSingleSendRenewal(existingBus: true, emptyModeMenu: true,
                noOpDestination: .bus(1), canonicalSend: "nonmatching_bus", canonicalBus: true,
                canonicalMatching: true)
        }
    }

    final class RestoredNameCaptionScenario: @unchecked Sendable {
        var refreshed = false
        let fault: String?

        init(fault: String? = nil) { self.fault = fault }

        func prepare(_ f: Fixture) {
            f.builder.setAttribute(f.strips[1], kAXDescriptionAttribute as String, "Duplicate")
        }

        func nameWritten(_ f: Fixture, name: String) {
            guard f.routingNameConfirms == 0 else { return }
            // The forward caption propagates; the inverse changes only the
            // actual name field until an observed header excursion occurs.
            f.builder.setAttribute(f.strips[1], kAXDescriptionAttribute as String, name)
        }

        func headerSelected(_ f: Fixture, index: Int) {
            guard f.routingNameConfirms == 2, index == 1 else { return }
            refreshed = true
            if fault == "persistent" { return }
            f.builder.setAttribute(f.strips[1], kAXDescriptionAttribute as String, "Duplicate")
            switch fault {
            case "project":
                f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
            case "peer":
                f.builder.setAttribute(f.headers[1], kAXTitleAttribute as String, "External Peer")
            case "source":
                let children = f.builder.makeAXRuntime().children(f.mixer)
                f.builder.setChildren(f.mixer, children.filter { !CFEqual($0, f.strips[1]) })
            default: break
            }
        }

        func verifyRefusal(_ f: Fixture, body: [String: Any]) -> Bool {
            guard let fault else { return false }
            #expect(refreshed, "The actual original-header presentation path must reach the fault")
            #expect(f.routingNameWrites == ["Selected Canonical", "Duplicate"])
            #expect(f.routingDestinationPresses == 2)
            let state = body["state"] as? String
            let saga = body["saga_state"] as? String
            #expect(state == "B")
            #expect(saga != "fullyCompensated")
            if fault == "peer" {
                let name = f.builder.attributeValue(f.headers[1], kAXTitleAttribute as String) as? String
                #expect(name == "External Peer", "The intervening peer edit must survive")
            }
            return true
        }

        func verify(_ f: Fixture) {
            #expect(refreshed, "The restored group caption needs an actual original-header excursion")
            let caption = f.builder.attributeValue(f.strips[1], kAXDescriptionAttribute as String) as? String
            #expect(caption == "Duplicate")
        }
    }
}
