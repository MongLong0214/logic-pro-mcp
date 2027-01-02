@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

extension Issue965HeldSelectionAssociationTests {
    @Test("Bus repair reads peer children once per deciding strip extraction")
    func busRepairBatchesPeerReadsAtBothPresses() async throws {
        final class Counts: @unchecked Sendable {
            var batches = [0, 0]
            var menusBeforePress = 0
            var repeated = 0
        }
        let f = try Fixture(fourTracks: true)
        defer { f.removeBundle() }
        let counts = Counts()
        f.useBulkReads = true
        f.routingChildrenRead = { [weak f] element in
            guard let f, ApprovedSessionRepair.outputLeafPermission != nil,
                  CFEqual(element, f.strips[0]), f.routingDestinationPresses < 2 else { return }
            // The scalar census visits the strip first. All later classifiers
            // within the same extraction must use that same children result.
            if f.activeBulkAttributes?.contains(kAXValueAttribute as String) == true {
                counts.batches[f.routingDestinationPresses] += 1
                if f.routingDestinationPresses == 0 { counts.menusBeforePress = f.inputMenuPresses }
            } else if AXHelpers.StripHelpSamples.current != nil {
                counts.repeated += 1
            }
        }
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_execute_arrival_physical_cancel", fixture: f)
        #expect(f.routingDestinationPresses == 2)
        // Two inspection menus, source and receiver Inputs, checked Output, writer.
        #expect(counts.menusBeforePress == 6)
        #expect(counts.batches == [1, 1])
        #expect(counts.repeated == 0)
    }

    @Test("A peer value changed in the destination popup invalidates the earlier batched sample")
    func busRepairResamplesChangedPeerBeforePress() async throws {
        final class Samples: @unchecked Sendable {
            var beforePopup = false
            var afterChange = false
        }
        let f = try Fixture()
        defer { f.removeBundle() }
        let samples = Samples()
        f.useBulkReads = true
        f.routingChildrenRead = { [weak f] element in
            guard let f, CFEqual(element, f.strips[0]), f.inputMenuPresses > 1,
                  f.activeBulkAttributes?.contains(kAXValueAttribute as String) == true else { return }
            if !f.routingLateScopeInjected { samples.beforePopup = true }
            if f.routingLateScopeInjected, ApprovedSessionRepair.outputLeafPermission != nil {
                samples.afterChange = true
            }
        }
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_execute_arrival_late_peer", fixture: f)
        #expect(samples.beforePopup)
        #expect(f.routingLateScopeInjected)
        #expect(samples.afterChange)
        #expect(f.routingDestinationPresses == 0)
    }

    @Test("A later restored document cannot authenticate already-sampled foreign or unknown Track footprint rows",
          arguments: ["foreign", "missing", "malformed"])
    func sampledTrackFootprintOwnershipCannotDisappearIntoJSON(fault: String) async throws {
        let calibration = try Fixture()
        calibration.measuringFootprintReads = true
        try await assertCanonicalPhysicalOutput(mode: "coupled_menu_overlay", fixture: calibration)
        let firstDocument = try #require(calibration.footprintReads.values.filter {
            $0.names.count == calibration.strips.count && $0.help > 0
        }.compactMap(\.firstDocument).min())
        let f = try Fixture()
        f.measuringFootprintReads = true
        f.footprintDocumentFaultAt = firstDocument
        f.footprintDocumentFault = fault
        try await assertCanonicalPhysicalOutput(mode: "coupled_menu_overlay", fixture: f,
            refusingSampledTrackOwnership: true)
    }

    @Test("An owned output may redraw a peer while its exact source survives; changed protected state remains unknown",
          arguments: ["redraw", "foreign", "scalar", "input", "send", "plugin", "header", "project"])
    func canonicalOutputRenewsAnOwnedCensusWithASurvivingSource(fault: String) async throws {
        let f = try Fixture()
        try await assertCanonicalPhysicalOutput(mode: "surviving_census_" + fault, fixture: f)
        #expect(f.routingReplacement == nil, "The original source itself must not be retired in this counterexample")
        #expect(f.routingOtherReplacement != nil)
        #expect(f.routingDestinationPresses == 1, "No setter retry or guessed inverse is authorized")
    }

    @Test func lateOwnedEditorFocusAtFinalDocumentRefusesTheFirstSetter() async throws {
        let calibration = try Fixture()
        try await assertCanonicalPhysicalOutput(mode: "coupled_editor", fixture: calibration)
        let editorOpenRead = try #require(calibration.routingDocumentReadsAtNameEditorOpen)
        let firstWriteRead = try #require(calibration.routingDocumentReadsAtFirstNameWrite)
        let firstConfirmRead = try #require(calibration.routingDocumentReadsAtFirstNameConfirm)
        let firstWriteOffset = firstWriteRead - editorOpenRead
        let firstConfirmOffset = firstConfirmRead - editorOpenRead
        #expect(firstWriteOffset > 0, "Calibrate from the actual first writer after this fixture opens its editor")
        #expect(firstConfirmOffset > firstWriteOffset)
        for (mode, offset) in [("coupled_late_editor", firstWriteOffset),
                               ("coupled_late_confirm", firstConfirmOffset)] {
            let fault = try Fixture()
            try await assertCanonicalPhysicalOutput(mode: mode, fixture: fault,
                foreignFocusAfterNameEditorOpen: offset)
            let faultEditorOpenRead = try #require(fault.routingDocumentReadsAtNameEditorOpen)
            #expect(fault.routingForeignFocusAtDocumentRead == faultEditorOpenRead + offset)
            #expect(fault.routingLateScopeInjected)
            #expect(fault.routingNameWrites == (mode == "coupled_late_editor" ? [] : ["Selected Canonical"]))
            #expect(fault.routingNameConfirms == 0 && fault.routingDestinationPresses == 0)
        }
    }

    @Test(arguments: ["coupled_menu_overlay", "coupled_menu_overlay_second_failure",
                      "coupled_menu_overlay_foreign_rail", "coupled_menu_overlay_missing_header",
                      "coupled_menu_overlay_peer_change", "coupled_menu_overlay_late_editor",
                      "coupled_menu_overlay_post_peer", "coupled_menu_overlay_post_source",
                      "coupled_menu_overlay_post_editor", "coupled_menu_overlay_post_foreign_focus",
                      "coupled_menu_overlay_restore_ack_only"])
    func capturedOutputAndNameUseTheOwnedMenuEditorOverlay(mode: String) async throws {
        let f = try Fixture()
        try await assertCanonicalPhysicalOutput(mode: mode, fixture: f)
        let failing = !["coupled_menu_overlay", "coupled_menu_overlay_second_failure"].contains(mode)
        let inverses = mode == "coupled_menu_overlay_second_failure"
        let committed = mode.contains("_post_") || mode.hasSuffix("_restore_ack_only")
        #expect(f.routingMenuNameOpens == (inverses ? 2 : 1))
        #expect(f.routingNameWrites == (failing && !committed ? [] : inverses ? ["Selected Canonical", "Duplicate"] : ["Selected Canonical"]))
        #expect(f.routingNameConfirms == (failing && !committed ? 0 : inverses ? 2 : 1))
        #expect(f.routingDestinationPresses == (failing ? 0 : inverses ? 2 : 1))
        if failing { #expect(f.routingLateScopeInjected) }
        if !failing {
            let sampled: AXUIElement? = AXHelpers.getAttribute(f.app, kAXFocusedUIElementAttribute as String, runtime: f.logic().ax)
            let focus = try #require(sampled)
            #expect(CFEqual(focus, f.strips[1]), "Reacquisition must retain the original Mixer focus duty")
            #expect(f.focusRestorationWrites.isEmpty)
            #expect(f.routingFocusClickEvents == (inverses ? [.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp] : [.leftMouseDown, .leftMouseUp]))
        } else {
            #expect(f.focusRestorationWrites.isEmpty)
            #expect(f.routingFocusClickEvents == (mode.hasSuffix("_restore_ack_only") ? [.leftMouseDown, .leftMouseUp] : []))
        }
    }

    @Test func committedMenuNameUsesOneOriginalPlateClickWhenFocusedSetterHasNoEffect() async throws {
        let f = try Fixture()
        try await assertCanonicalPhysicalOutput(mode: "coupled_menu_overlay_click", fixture: f)
        #expect(f.focusRestorationWrites.isEmpty, "This continuation must not attempt AXFocused before clicking")
        #expect(f.routingFocusClickEvents == [.leftMouseDown, .leftMouseUp])
        let sampled: AXUIElement? = AXHelpers.getAttribute(f.app, kAXFocusedUIElementAttribute as String, runtime: f.logic().ax)
        let focus = try #require(sampled)
        #expect(CFEqual(focus, f.strips[1]))
    }

    @Test func ownedCoupledNameContinuesThroughTheWholeOutputRenewalCensus() async throws {
        let f = try Fixture()
        try await assertCanonicalPhysicalOutput(mode: "coupled_menu_overlay_census", fixture: f)
        #expect(f.routingNameWrites == ["Selected Canonical"])
        #expect(f.routingDestinationPresses == 1)
        let peer = try #require(f.routingOtherReplacement)
        let source = try #require(f.routingReplacement)
        #expect(!CFEqual(peer, f.strips[0]) && !CFEqual(source, f.strips[1]))
        let census = try #require(AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: f.mixer, runtime: f.logic().ax))
        #expect(census.strips.count == 2)
        #expect(census.strips.allSatisfy { current in f.strips.allSatisfy { !CFEqual(current, $0) } })
    }

    @Test("Cancellation after the actual name writer preserves only its owned cleanup and inverse",
          arguments: ["healthy", "peer", "project", "source"])
    func coupledNameWriterCancellationFinishesOwnedFocusBeforeCompensation(fault: String) async throws {
        try await assertCanonicalPhysicalOutput(mode: "coupled_menu_overlay_name_cancel_" + fault)
    }

    @Test("A verified track alias keeps its actual unchanged Mixer name through output and inverse",
          arguments: ["forward", "second_failure", "newer_mirror", "newer_primary", "reverted_mirror"])
    func canonicalTrackAliasDoesNotInventAMirrorRename(_ fault: String) async throws {
        let f = try Fixture()
        try await assertCanonicalPhysicalOutput(mode: "coupled_menu_overlay_uncoupled_" + fault, fixture: f)
        #expect(f.routingNameChannelStates.first == "A", "Reach the actual verified name writer")
    }

    @Test("Coupled naming survives an owned peer redraw while its exact source remains current",
          arguments: ["coupled_menu_overlay_census", "coupled_menu_overlay_census_second_failure"])
    func coupledNameContinuationRetainsASurvivingOriginalSource(mode: String) async throws {
        let f = try Fixture()
        try await assertCanonicalPhysicalOutput(mode: "surviving_" + mode, fixture: f)
        #expect(f.routingReplacement == nil, "Keep the exact original source, not a replacement with the same name")
        let redrawnPeer = try #require(f.routingOtherReplacement)
        #expect(!CFEqual(redrawnPeer, f.strips[0]))
        let census = f.builder.makeAXRuntime().children(f.mixer)
        #expect(census.contains { CFEqual($0, f.strips[1]) })
        #expect(!census.contains { CFEqual($0, f.strips[0]) })
        #expect(f.routingOutputChannelStates == (mode.hasSuffix("second_failure") ? ["A", "A"] : ["A"]))
    }

    @Test("Coupled surviving-source continuation still refuses changed protected state",
          arguments: ["scalar", "input", "send", "plugin", "header", "project"])
    func coupledSurvivingSourceDoesNotAdoptChangedProtectedState(fault: String) async throws {
        try await assertCanonicalPhysicalOutput(mode: "surviving_coupled_menu_overlay_census_" + fault)
    }

    @Test func ownedWholeCensusContinuationCanCompensateBothActualLeaves() async throws {
        let f = try Fixture()
        try await assertCanonicalPhysicalOutput(mode: "coupled_menu_overlay_census_second_failure", fixture: f)
        #expect(f.routingOutputChannelStates == ["A", "A"])
        #expect(f.routingNameWrites == ["Selected Canonical", "Duplicate"])
        #expect(f.routingDestinationPresses == 2)
    }

    @Test(arguments: ["plate", "frame", "editor", "source", "peer", "hit", "late_focus", "late_frame", "ack_only", "release"])
    func committedMenuFocusClickRefusesChangedCustodyWithoutOutputOrGuessedInverse(fault: String) async throws {
        let f = try Fixture()
        f.routingFocusClickFault = fault
        try await assertCanonicalPhysicalOutput(mode: "coupled_menu_overlay_click", fixture: f)
        #expect(f.routingNameWrites == ["Selected Canonical"])
        #expect(f.routingNameConfirms == 1)
        #expect(f.routingDestinationPresses == 0)
        #expect(f.focusRestorationWrites.isEmpty)
        #expect(f.routingFocusHitReads > 0)
        #expect(f.routingFocusClickEvents == (["ack_only", "release"].contains(fault) ? [.leftMouseDown, .leftMouseUp] : []))
    }

    static func finalOutputLabel(mode: String, busDeparture: Bool, noOutput: Bool, noOutputReturn: Bool) -> String {
        if busDeparture {
            switch mode {
            case "cancel", "late_peer", "late_project", "ack_only": return "Bus 2"
            default: break
            }
        }
        if noOutput {
            if mode == "newer" { return "Output 5-6" }
            if noOutputReturn {
                return ["late_peer", "late_project"].contains(mode) ? "No Output" : "Stereo Output"
            }
            return ["cancel", "late_peer", "late_project", "ack_only"].contains(mode) ? "Stereo Output" : "No Output"
        }
        switch mode {
        case "newer": return "Output 5-6"
        case "cancel", "late_peer", "stereo", "no_op", "ack_only", "late_project", "late_peer_send", "unoffered_physical":
            return "Stereo Output"
        default: return "Output 3-4"
        }
    }

    @Test func approvedAuxAllocationIsOneConditionalOutputAndRejectsOccupiedBus() async throws {
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_arrival_aux")
    }

    func assertCanonicalPhysicalOutput(mode requestedMode: String, fixture: Fixture? = nil,
                                               foreignFocusAfterNameEditorOpen: Int? = nil,
                                               refusingSampledTrackOwnership: Bool = false,
                                               lateCheckedReceiverInputChange: Bool = false,
                                               lateCheckedOutputChange: Bool = false,
                                               lateUnreadablePeerRouting: Bool = false) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            try await FeatureFlags.withAdr004MutationSagaForTests(true) {
                try await runCanonicalPhysicalOutput(mode: requestedMode, fixture: fixture,
                    foreignFocusAfterNameEditorOpen: foreignFocusAfterNameEditorOpen,
                    refusingSampledTrackOwnership: refusingSampledTrackOwnership,
                    lateCheckedReceiverInputChange: lateCheckedReceiverInputChange,
                    lateCheckedOutputChange: lateCheckedOutputChange,
                    lateUnreadablePeerRouting: lateUnreadablePeerRouting)
            }
        }
    }

    func runCanonicalPhysicalOutput(mode requestedMode: String, fixture: Fixture?,
                                            foreignFocusAfterNameEditorOpen: Int?,
                                            refusingSampledTrackOwnership: Bool,
                                            lateCheckedReceiverInputChange: Bool,
                                            lateCheckedOutputChange: Bool,
                                            lateUnreadablePeerRouting: Bool) async throws {
        let terminalCustodyDiagnostic = requestedMode == "terminal_late_project"
        let allocation = requestedMode == "bus_departure_arrival_aux"
        let normalizedMode = allocation ? "bus_departure_arrival" : terminalCustodyDiagnostic ? "forward" : requestedMode
        let survivingSource = normalizedMode.hasPrefix("surviving_")
        let profile = survivingSource ? String(normalizedMode.dropFirst("surviving_".count)) : normalizedMode
        let busDeparture = profile.hasPrefix("bus_departure_")
            ? String(profile.dropFirst("bus_departure_".count)) : nil
        let executingBusDeparture = busDeparture?.hasPrefix("execute_") == true
        let rawBusMode = executingBusDeparture ? String(busDeparture!.dropFirst("execute_".count)) : busDeparture
        let busArrival = rawBusMode?.hasPrefix("arrival") == true
        let busScenario = busArrival ? (rawBusMode == "arrival" ? "stereo" : String(rawBusMode!.dropFirst("arrival_".count))) : rawBusMode
        let busReplacement = busScenario?.hasPrefix("replacement") == true
        let replacementScenario = busScenario == "replacement" ? "forward"
            : busReplacement ? String(busScenario!.dropFirst("replacement_".count)) : nil
        let noOutput = profile.hasPrefix("canonical_no_output")
        let noOutputReturn = profile.hasPrefix("canonical_no_output_return")
        let nativeApplicationFocus = noOutput && profile.hasSuffix("_app_focus")
        let nativeForeignApplication = profile.hasSuffix("_foreign_app_focus")
        let nativeNoWindow = profile.hasSuffix("_no_value_app_focus")
        let nativeUnreadWindow = profile.hasSuffix("_unread_window_app_focus")
        let nativeAbsentWindow = profile.hasSuffix("_absent_window_app_focus")
        let nativeForeignWindow = profile.hasSuffix("_foreign_window_app_focus")
        let nativeRefusingWindow = nativeUnreadWindow || nativeAbsentWindow || nativeForeignWindow
        let requestedOutputMode = executingBusDeparture ? (replacementScenario ?? busScenario!)
            : !noOutput ? profile : profile == "canonical_no_output" ? "forward"
            : String(profile.dropFirst("canonical_no_output_".count))
        let popupCancellation = executingBusDeparture && requestedOutputMode.hasPrefix("cancel_popup_")
        let inverseCheckmarkChange = executingBusDeparture
            && requestedOutputMode == "cancel_inverse_checkmark_change"
        let outputMode = popupCancellation
            ? String(requestedOutputMode.dropFirst("cancel_".count)) : requestedOutputMode
        let delayedReceiverCensus = outputMode.hasPrefix("popup_both_delayed_census")
        let delayedReceiverFocusFault = delayedReceiverCensus
            ? ["ack_only", "foreign_focus"].first(where: { outputMode.hasSuffix($0) }) : nil
        let delayedReceiverActionBoundaryFault = delayedReceiverCensus
            ? ["document", "focused_window", "selected_header", "deciding_document", "geometry_document"].first(where: {
                outputMode.hasSuffix("action_\($0)")
            }) : nil
        let delayedReceiverGeometryFault = delayedReceiverCensus
            ? ["missing", "missing_horizontal", "missing_vertical",
               "horizontal_control", "horizontal_value", "horizontal_frame",
               "vertical_control", "vertical_value", "vertical_frame", "layout"].first(where: {
                outputMode.hasSuffix("geometry_\($0)")
            }) : nil
        let delayedReceiverRecoveryFault = delayedReceiverCensus
            ? ["receiver_only", "transient_current_index", "selected_header"].first(where: {
                outputMode.hasSuffix("recovery_\($0)")
            }) : nil
        let prerequisiteFault = executingBusDeparture && outputMode.hasPrefix("prereq_")
        let inputPopupFocus = executingBusDeparture && outputMode.hasPrefix("popup_")
        let sourceInputPopup = executingBusDeparture
            && (outputMode.hasPrefix("popup_source") || outputMode.hasPrefix("popup_both_"))
        let physicalBusInput = busScenario == "physical_input" || (executingBusDeparture
            && (["physical_input", "physical_cancel", "changed_source_input"].contains(outputMode)
                || outputMode == "prereq_physical_editor" || sourceInputPopup))
        let changedBusInput = executingBusDeparture && ["changed_source_input", "changed_receiver_input"].contains(outputMode)
        let misleadingBeforeReceiver = busReplacement && executingBusDeparture && outputMode == "misleading_before"
        let misleadingReceiver = misleadingBeforeReceiver || (executingBusDeparture && (outputMode == "misleading_receiver"
            || (busReplacement && outputMode == "misleading_after")))
        let mode = popupCancellation || inverseCheckmarkChange ? "cancel"
            : inputPopupFocus ? "forward" : physicalBusInput || changedBusInput ? (outputMode == "physical_input" ? "forward" : "cancel")
            : outputMode.hasPrefix("return_late_") ? String(outputMode.dropFirst("return_".count)) : outputMode
        let destinationLeafLabel = noOutput ? "No Output" : "Output 3-4"
                let f = try fixture ?? Fixture(fourTracks: busReplacement), cache = StateCache(), registry = TargetRegistry()
                f.enableControlSelection()
                @Sendable func mixerRows() -> [AXUIElement] {
                    [f.routingOtherReplacement ?? f.strips[0], f.routingReplacement ?? f.strips[1]]
                        + Array(f.strips.dropFirst(2))
                }
                @Sendable func replaceCurrentMixerRows(sourceKey: Int, peerKey: Int) {
                    let priorSource = f.routingReplacement ?? f.strips[1]
                    let priorPeer = f.routingOtherReplacement ?? f.strips[0]
                    guard let selected = f.builder.attributeValue(
                        f.mixer, kAXSelectedChildrenAttribute as String) as? [AXUIElement],
                          selected.count == 1 else {
                        Issue.record("A delayed redraw needs one exact prior native selected child")
                        return
                    }
                    let source = f.builder.element(sourceKey)
                    let peer = f.builder.element(peerKey)
                    for (replacement, prior) in [(source, priorSource), (peer, priorPeer)] {
                        f.builder.setRole(replacement, kAXLayoutItemRole as String)
                        f.builder.setAttribute(replacement, kAXNumberOfCharactersAttribute as String, 0)
                        f.builder.setAttribute(replacement, kAXInsertionPointLineNumberAttribute as String, 0)
                        f.builder.setAttributeSettable(replacement, kAXFocusedAttribute as String, true)
                        f.builder.setChildren(replacement, f.builder.makeAXRuntime().children(prior))
                    }
                    if f.routingDelayedMixerOwner != nil {
                        f.builder.setFrame(source, x: 100, y: 50, width: 100, height: 300)
                        f.builder.setFrame(peer, x: 0, y: 50, width: 100, height: 300)
                    }
                    let selectedReplacement: AXUIElement
                    if CFEqual(selected[0], priorSource) { selectedReplacement = source }
                    else if CFEqual(selected[0], priorPeer) { selectedReplacement = peer }
                    else {
                        Issue.record("The delayed redraw must replace its exact prior selected source or peer")
                        return
                    }
                    f.routingReplacement = source
                    f.routingOtherReplacement = peer
                    f.builder.setChildren(f.mixer, mixerRows())
                    // Preserve Logic's native selected-child successor while its
                    // application focus deliberately remains on the retired owner.
                    f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [selectedReplacement])
                }
                @Sendable func replaceReceiverOnly(peerKey: Int) {
                    let source = f.routingReplacement ?? f.strips[1]
                    let priorPeer = f.routingOtherReplacement ?? f.strips[0]
                    guard let selected = f.builder.attributeValue(
                        f.mixer, kAXSelectedChildrenAttribute as String) as? [AXUIElement],
                          selected.count == 1 else {
                        Issue.record("A partial receiver redraw needs one exact selected child")
                        return
                    }
                    let peer = f.builder.element(peerKey)
                    f.builder.setRole(peer, kAXLayoutItemRole as String)
                    f.builder.setAttribute(peer, kAXNumberOfCharactersAttribute as String, 0)
                    f.builder.setAttribute(peer, kAXInsertionPointLineNumberAttribute as String, 0)
                    f.builder.setAttributeSettable(peer, kAXFocusedAttribute as String, true)
                    f.builder.setChildren(peer, f.builder.makeAXRuntime().children(priorPeer))
                    if f.routingDelayedMixerOwner != nil {
                        f.builder.setFrame(peer, x: 0, y: 50, width: 100, height: 300)
                    }
                    f.routingOtherReplacement = peer
                    f.builder.setChildren(f.mixer, mixerRows())
                    f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String,
                        [CFEqual(selected[0], priorPeer) ? peer : source])
                }
                if delayedReceiverCensus {
                    f.routingDelayedReceiverFocusFault = delayedReceiverFocusFault
                    f.routingDelayedReceiverActionBoundaryFault = delayedReceiverActionBoundaryFault
                    f.routingDelayedReceiverGeometryFault = delayedReceiverGeometryFault
                    f.routingDelayedReceiverRecoveryFault = delayedReceiverRecoveryFault
                    f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
                    f.routingSelection = { index in
                        let selected = index == 0 ? f.routingReplacement ?? f.strips[1]
                            : index == 1 ? f.routingOtherReplacement ?? f.strips[0]
                                : f.strips[index == 2 ? 3 : 2]
                        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [selected])
                    }
                    let previous = f.routingChildrenRead
                    f.routingChildrenRead = { element in
                        previous?(element)
                        guard f.routingDelayedReceiverRedrawArmed,
                              !f.routingDelayedReceiverRedrawInjected,
                              f.routingDelayedReceiverRecoveryFault == nil,
                              CFEqual(element, f.mixer),
                              Thread.callStackSymbols.contains(where: { $0.contains("renewSourceThroughOriginalHeader") })
                        else { return }
                        f.routingDelayedReceiverCensusReads += 1
                        guard f.routingDelayedReceiverCensusReads == 2 else { return }
                        // Native counterexample from rerun28: the receiver popup
                        // has closed and its original-header observation exists,
                        // then Logic publishes a delayed all-strip redraw before
                        // the guarded Input readback. Retire both current strip
                        // owners without changing their routing values.
                        replaceCurrentMixerRows(sourceKey: 1_973_144, peerKey: 1_973_145)
                        f.routingDelayedReceiverRedrawInjected = true
                    }
                    f.routingChildrenResult = { element in
                        guard f.routingDelayedReceiverRecoveryFault == "transient_current_index",
                              f.routingDelayedReceiverRecoveryInjected,
                              f.routingDelayedReceiverCurrentIndexFailures < 2,
                              CFEqual(element, f.mixer),
                              Thread.callStackSymbols.contains(where: { $0.contains("currentIndex") })
                        else { return nil }
                        f.routingDelayedReceiverCurrentIndexFailures += 1
                        return .failure(.init(raw: AXError.cannotComplete.rawValue))
                    }
                }
                let composed = mode.hasPrefix("coupled")
                let censusMode = mode.hasPrefix("coupled_menu_overlay_")
                    ? String(mode.dropFirst("coupled_menu_overlay_".count)) : mode
                let menuOverlay = mode.hasPrefix("coupled_menu_overlay")
                let uncoupled = mode.hasPrefix("coupled_menu_overlay_uncoupled_")
                let newerUncoupled = uncoupled && ["newer_mirror", "newer_primary", "reverted_mirror"].contains(where: { mode.hasSuffix($0) })
                let cancelsAfterName = mode.hasPrefix("coupled_menu_overlay_name_cancel_")
                let ownsEditor = ["coupled_editor", "coupled_retired_editor", "coupled_late_editor", "coupled_late_confirm"].contains(mode)
                let compensatesBoth = ["coupled_cancel", "coupled_second_failure", "coupled_retired", "coupled_retired_editor", "coupled_menu_overlay_second_failure", "coupled_menu_overlay_census_second_failure", "coupled_menu_overlay_uncoupled_second_failure"].contains(mode)
                let nameField = f.builder.element(1_971_400)
                let menuEditor = f.builder.element(1_971_402), rename = f.builder.element(1_971_406)
                if composed {
                    f.builder.setRole(nameField, kAXTextFieldRole as String)
                    f.builder.setAttribute(nameField, kAXDescriptionAttribute as String, "Duplicate")
                    f.builder.setAttribute(nameField, kAXValueAttribute as String, "0")
                    f.builder.setAttribute(nameField, kAXWindowAttribute as String, f.window)
                    f.builder.setChildren(nameField, [])
                    f.builder.setChildren(f.headers[0], [nameField])
                    if menuOverlay {
                        f.routingMenuRename = true
                        f.builder.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, true)
                        f.builder.setAttributeSettable(f.rail, kAXValueAttribute as String, false)
                        try f.configureOriginalPlateClick()
                        if mode.hasSuffix("_restore_ack_only") { f.routingFocusClickFault = "ack_only" }
                        f.builder.setAttribute(nameField, kAXValueAttribute as String, NSNumber(value: 0))
                        f.builder.setAttributeSettable(nameField, kAXValueAttribute as String, false)
                        let bar = f.builder.element(1_971_403), trackMenu = f.builder.element(1_971_404)
                        let menu = f.builder.element(1_971_405)
                        for (node, role) in [(bar, kAXMenuBarRole), (trackMenu, kAXMenuBarItemRole),
                                             (menu, kAXMenuRole), (rename, kAXMenuItemRole), (menuEditor, kAXTextFieldRole)] {
                            f.builder.setRole(node, role as String)
                        }
                        f.builder.setAttribute(trackMenu, kAXTitleAttribute as String, AXLocalePolicy.trackMenuBar.canonical)
                        f.builder.setAttribute(rename, kAXTitleAttribute as String, AXLocalePolicy.renameTrackMenuItem.canonical)
                        f.builder.setChildren(bar, [trackMenu]); f.builder.setChildren(trackMenu, [menu]); f.builder.setChildren(menu, [rename])
                        f.builder.setAttribute(f.app, kAXMenuBarAttribute as String, bar)
                        f.builder.setAttribute(menuEditor, kAXWindowAttribute as String, f.window)
                        f.builder.setAttribute(menuEditor, kAXParentAttribute as String, f.rail)
                        f.builder.setAttribute(menuEditor, kAXValueAttribute as String, "Duplicate")
                        f.builder.setAttributeSettable(menuEditor, kAXValueAttribute as String, true)
                        f.builder.setChildren(menuEditor, [])
                        f.routingNameReturn = {
                            guard let name = f.builder.attributeValue(menuEditor, kAXValueAttribute as String) as? String else { return false }
                            f.routingNameConfirms += 1
                            f.builder.setAttribute(nameField, kAXDescriptionAttribute as String, name)
                            f.builder.setAttribute(f.headers[0], kAXTitleAttribute as String, name)
                            if !uncoupled { f.builder.setAttribute(f.builder.element(1_965_711), kAXValueAttribute as String, name) }
                            // Native menu Return closes the owned editor on the
                            // original rail path, not the earlier Mixer focus.
                            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.routingReplacement ?? f.strips[1]])
                            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
                            if mode == "coupled_menu_overlay_post_peer" {
                                f.builder.setAttribute(f.builder.element(1_973_121), kAXValueAttribute as String, NSNumber(value: 0.4))
                            } else if mode == "coupled_menu_overlay_post_source" {
                                let replacement = f.builder.element(1_971_408)
                                f.builder.setRole(replacement, kAXLayoutItemRole as String)
                                f.builder.setChildren(replacement, f.builder.makeAXRuntime().children(f.strips[1]))
                                f.routingReplacement = replacement
                                f.builder.setChildren(f.mixer, [f.strips[0], replacement])
                                f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [replacement])
                            } else if mode == "coupled_menu_overlay_post_editor" || mode == "coupled_menu_overlay_post_foreign_focus" {
                                let foreign = f.builder.element(1_971_409)
                                f.builder.setRole(foreign, mode.hasSuffix("_post_editor") ? kAXTextFieldRole as String : kAXGroupRole as String)
                                f.builder.setAttribute(foreign, kAXWindowAttribute as String, f.window)
                                f.builder.setAttribute(foreign, kAXValueAttribute as String, "Selected Canonical")
                                f.builder.setAttributeSettable(foreign, kAXValueAttribute as String, true)
                                f.builder.setChildren(foreign, [])
                                f.builder.setAttribute(foreign, kAXParentAttribute as String, f.window)
                                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, foreign)
                            }
                            if mode.contains("_post_") || mode.hasSuffix("_restore_ack_only") { f.routingLateScopeInjected = true }
                            return true
                        }
                    }
                    f.routingSetter = { element, attribute, value in
                        guard CFEqual(element, menuOverlay ? menuEditor : nameField), attribute == kAXValueAttribute as String,
                              let name = value as? String else { return nil }
                        if f.routingNameWrites.isEmpty { f.routingDocumentReadsAtFirstNameWrite = f.routingDocumentReads }
                        f.routingNameWrites.append(name)
                        if menuOverlay {
                            f.builder.setAttribute(menuEditor, kAXValueAttribute as String, name)
                            return true
                        }
                        f.builder.setAttribute(nameField, kAXDescriptionAttribute as String, name)
                        f.builder.setAttribute(f.headers[0], kAXTitleAttribute as String, name)
                        if ownsEditor {
                            f.builder.setAttribute(nameField, kAXValueAttribute as String, name)
                        }
                        return true
                    }
                }
                let redrawsCensus = mode.hasPrefix("census_") || mode.hasPrefix("coupled_menu_overlay_census")
                if mode.hasPrefix("coupled_menu_overlay_census") {
                    f.routingSelection = { index in
                        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String,
                            [index == 0 ? f.routingReplacement ?? f.strips[1] : f.routingOtherReplacement ?? f.strips[0]])
                    }
                }
                @Sendable func redrawPeer(_ node: AXUIElement, key: Int) -> AXUIElement {
                    let copy = f.builder.element(key)
                    for attribute in [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute,
                                      kAXValueAttribute, kAXValueDescriptionAttribute, kAXMinValueAttribute, kAXMaxValueAttribute,
                                      kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute] as [String] {
                        if let value = f.builder.attributeValue(node, attribute) { f.builder.setAttribute(copy, attribute, value) }
                    }
                    f.builder.setChildren(copy, f.builder.makeAXRuntime().children(node).enumerated().map {
                        redrawPeer($0.element, key: key * 10 + $0.offset + 1)
                    })
                    if f.routingScalarControls.contains(where: { CFEqual($0, node) }) {
                        f.routingScalarControls.append(copy)
                    }
                    if censusMode == "census_scalar", CFEqual(node, f.builder.element(1_973_121)) {
                        f.routingLateScopeInjected = true
                        f.builder.setAttribute(copy, kAXValueAttribute as String, NSNumber(value: 0.4))
                    }
                    if censusMode == "census_input", CFEqual(node, f.builder.element(1_973_170)) {
                        f.routingLateScopeInjected = true
                        f.builder.setAttribute(copy, kAXDescriptionAttribute as String, "Input 2")
                    }
                    if censusMode == "census_send", CFEqual(node, f.builder.element(1_973_151)) {
                        f.routingLateScopeInjected = true
                        f.builder.setAttribute(copy, kAXDescriptionAttribute as String, "Bus 1")
                    }
                    if censusMode == "census_plugin", CFEqual(node, f.builder.element(19_731_601)) {
                        f.routingLateScopeInjected = true
                        f.builder.setAttribute(copy, kAXValueAttribute as String, NSNumber(value: 1))
                    }
                    return copy
                }
                let outer = f.builder.element(1_973_090)
                f.builder.setNamedContainer(f.mixer, role: kAXLayoutAreaRole as String, description: "Mixer",
                    x: 0, y: 0, width: 400, height: 400)
                f.builder.setRole(outer, kAXGroupRole as String)
                f.builder.setAttribute(outer, kAXDescriptionAttribute as String, "Mixer")
                f.builder.setChildren(outer, [f.mixer])
                f.builder.setChildren(f.window, [f.rail, outer, f.builder.element(1_965_720)])
                if delayedReceiverCensus, delayedReceiverGeometryFault != "missing" {
                    f.configureDelayedReceiverMixerGeometry()
                }
                f.routingReadResult = { element, attribute in
                    if f.routingDelayedReceiverRecoveryFault == "receiver_only",
                       f.routingDelayedReceiverRecoveryInjected,
                       f.routingDelayedReceiverInputFailures < 2,
                       CFEqual(element, f.builder.element(1_973_313)),
                       attribute == kAXDescriptionAttribute as String {
                        f.routingDelayedReceiverInputFailures += 1
                        return .failure(.init(raw: AXError.cannotComplete.rawValue))
                    }
                    if f.routingDelayedReceiverRecoveryFault == "transient_current_index",
                       f.routingDelayedReceiverRecoveryInjected,
                       CFEqual(element, f.builder.element(1_973_313)),
                       attribute == kAXDescriptionAttribute as String {
                        return .failure(.init(raw: AXError.cannotComplete.rawValue))
                    }
                    if nativeApplicationFocus, f.routingNativePopupFrame != nil,
                       ApprovedSessionRepair.outputLeafPermission != nil,
                       CFEqual(element, f.app), attribute == kAXFocusedWindowAttribute as String {
                        if nativeNoWindow || nativeRefusingWindow { f.routingLateScopeInjected = true }
                        if nativeNoWindow { return .failure(.init(raw: AXError.noValue.rawValue)) }
                        if nativeUnreadWindow { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
                        if nativeAbsentWindow { return .success(nil) }
                        if nativeForeignWindow { return .success(f.builder.element(1_973_198)) }
                    }
                    if menuOverlay, CFEqual(element, f.rail),
                       [kAXValueAttribute, kAXSelectedTextAttribute, kAXNumberOfCharactersAttribute,
                        kAXInsertionPointLineNumberAttribute].map({ $0 as String }).contains(attribute) {
                        return .failure(.init(raw: AXError.noValue.rawValue))
                    }
                    if menuOverlay, CFEqual(element, nameField), attribute == kAXValueAttribute as String {
                        return .success(NSNumber(value: 0))
                    }
                    if mode == "unread_scalar", CFEqual(element, f.builder.element(1_973_121)),
                       attribute == kAXValueAttribute as String {
                        return .failure(.init(raw: AXError.cannotComplete.rawValue))
                    }
                    if f.strips.contains(where: { CFEqual($0, element) }) || f.routingReplacement.map({ CFEqual($0, element) }) == true,
                       [kAXNumberOfCharactersAttribute as String, kAXInsertionPointLineNumberAttribute as String].contains(attribute) {
                        return .success(NSNumber(value: 0))
                    }
                    return nil
                }
                let outputs = f.strips.indices.map { f.builder.element(1_973_100 + $0) }
                let scrollView = f.builder.element(1_975_400), scrollRoot = f.builder.element(1_975_401)
                let scrollTo = f.builder.element(1_975_402), scrollSubmenu = f.builder.element(1_975_403)
                let scrollOutput = f.builder.element(1_975_404), scrollAudio = f.builder.element(1_975_405)
                let noSlotInputPeer = f.builder.element(1_975_406)
                if mode.hasPrefix("offscreen_peer") {
                    for (index, strip) in f.strips.enumerated() {
                        f.builder.setFrame(strip, x: CGFloat(index) * 100, y: 100, width: 100, height: 300)
                    }
                    for (element, role, title) in [
                        (scrollView, kAXMenuButtonRole, AXLocalePolicy.viewMenuBar.canonical),
                        (scrollRoot, kAXMenuRole, ""),
                        (scrollTo, kAXMenuItemRole, AXLocalePolicy.mixerScrollToMenuItem.canonical),
                        (scrollSubmenu, kAXMenuRole, ""),
                        (scrollOutput, kAXMenuItemRole, AXLocalePolicy.mixerScrollToOutputsMenuItem.canonical),
                        (scrollAudio, kAXMenuItemRole, AXLocalePolicy.mixerTypeFilterAudio.canonical)
                    ] {
                        f.builder.setRole(element, role as String)
                        f.builder.setAttribute(element, kAXTitleAttribute as String, title)
                        f.builder.setAttribute(element, kAXEnabledAttribute as String, true)
                        f.builder.setAttribute(element, kAXWindowAttribute as String, f.window)
                        f.builder.setActionNames(element, [kAXPressAction as String, kAXCancelAction as String])
                    }
                    f.builder.setChildren(scrollSubmenu, [scrollOutput, scrollAudio])
                    f.builder.setChildren(scrollTo, [scrollSubmenu])
                    f.builder.setChildren(scrollRoot, [scrollTo])
                    f.builder.setChildren(scrollView, [])
                    f.builder.setChildren(outer, f.builder.makeAXRuntime().children(outer) + [scrollView])
                }
                let root = f.builder.element(1_973_110), parent = f.builder.element(1_973_111)
                let submenu = f.builder.element(1_973_112), stereo = f.builder.element(1_973_113)
                let physical = f.builder.element(1_973_114)
                let echo = f.builder.element(1_973_115)
                let busParent = f.builder.element(1_973_310), busMenu = f.builder.element(1_973_311)
                let busTwo = f.builder.element(1_973_312)
                let sourceBusInput = f.builder.element(1_973_314)
                let inputParent = f.builder.element(1_973_315), inputMenu = f.builder.element(1_973_316)
                let physicalInput = f.builder.element(1_973_317)
                let inputSearch = f.builder.element(1_973_320)
                if inputPopupFocus {
                    f.builder.setRole(inputSearch, kAXTextFieldRole as String)
                    f.builder.setAttribute(inputSearch, kAXValueAttribute as String, "")
                    f.builder.setAttribute(inputSearch, kAXWindowAttribute as String, f.window)
                    f.builder.setChildren(inputSearch, [])
                }
                f.builder.setRole(echo, kAXMenuItemRole as String)
                f.builder.setAttribute(echo, "AXMenuItemMarkChar", "✓")
                f.builder.setChildren(echo, [])
                f.routingRead = { element, attribute in
                    if delayedReceiverCensus,
                       f.routingDelayedReceiverRedrawArmed,
                       !f.routingDelayedReceiverRenewalTriggered {
                        // The receiver Cancel settles before Logic publishes its
                        // new Mixer owners. Make the first following native read
                        // observe that retirement, forcing the ordinary exact
                        // original-header renewal before the second delayed redraw.
                        switch f.routingDelayedReceiverRecoveryFault {
                        case "receiver_only":
                            replaceReceiverOnly(peerKey: 1_973_143)
                            f.routingDelayedReceiverRecoveryInjected = true
                        case "selected_header":
                            replaceCurrentMixerRows(sourceKey: 1_973_142, peerKey: 1_973_143)
                            f.builder.setAttribute(f.headers[0], kAXSelectedAttribute as String, false)
                            f.builder.setAttribute(f.headers[1], kAXSelectedAttribute as String, true)
                            f.routingDelayedReceiverRecoveryInjected = true
                        case "transient_current_index":
                            f.routingDelayedReceiverRecoveryInjected = true
                        default:
                            replaceCurrentMixerRows(sourceKey: 1_973_142, peerKey: 1_973_143)
                        }
                        f.routingDelayedReceiverRenewalTriggered = true
                    }
                    if let fault = f.routingDelayedReceiverActionBoundaryFault,
                       f.routingDelayedReceiverRedrawInjected,
                       CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String,
                       Thread.callStackSymbols.contains(where: {
                           $0.contains("reacquireRetiredOriginalHeaderFocus")
                       }) {
                        f.routingDelayedReceiverFocusReads += 1
                        let shouldInject = fault == "deciding_document"
                            ? f.routingDelayedReceiverFocusReads == 2
                            : fault != "geometry_document" && f.routingDelayedReceiverFocusReads == 1
                        if shouldInject, !f.routingDelayedReceiverActionBoundaryInjected {
                            f.routingDelayedReceiverActionBoundaryInjected = true
                            switch fault {
                            case "document", "deciding_document":
                                f.builder.setAttribute(f.window, kAXDocumentAttribute as String,
                                    "file:///tmp/Foreign.logicx")
                            case "focused_window":
                                let foreign = f.builder.element(1_973_147)
                                f.builder.setRole(foreign, kAXWindowRole as String)
                                f.builder.setAttribute(f.app, kAXFocusedWindowAttribute as String, foreign)
                            case "selected_header":
                                f.builder.setAttribute(f.headers[0], kAXSelectedAttribute as String, false)
                                f.builder.setAttribute(f.headers[1], kAXSelectedAttribute as String, true)
                            default:
                                Issue.record("Unknown delayed focus-boundary fault")
                            }
                        }
                    }
                    if f.routingDelayedReceiverActionBoundaryFault == "geometry_document",
                       f.routingDelayedReceiverRedrawInjected,
                       f.routingDelayedReceiverFocusReads == 1,
                       !f.routingDelayedReceiverActionBoundaryInjected,
                       f.routingDelayedMixerHorizontal.map({ CFEqual(element, $0) }) == true,
                       attribute == kAXValueAttribute as String,
                       Thread.callStackSymbols.contains(where: {
                           $0.contains("reacquireRetiredOriginalHeaderFocus")
                       }) {
                        f.routingDelayedReceiverActionBoundaryInjected = true
                        f.builder.setAttribute(f.window, kAXDocumentAttribute as String,
                            "file:///tmp/Foreign.logicx")
                    }
                    if f.routingDelayedReceiverGeometryFault != nil,
                       f.routingDelayedReceiverGeometryFault != "missing",
                       f.routingDelayedReceiverRedrawInjected,
                       !f.routingDelayedReceiverGeometryInjected,
                       CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String,
                       Thread.callStackSymbols.contains(where: {
                           $0.contains("reacquireRetiredOriginalHeaderFocus")
                       }) {
                        f.injectDelayedReceiverMixerGeometryFault()
                    }
                    if mode == "coupled_menu_overlay_late_editor", f.routingMenuNameOpens > 0,
                       CFEqual(element, menuEditor), attribute == kAXParentAttribute as String, !f.routingLateScopeInjected {
                        let foreign = f.builder.element(1_971_401)
                        f.builder.setRole(foreign, kAXTextFieldRole as String)
                        f.builder.setAttribute(foreign, kAXValueAttribute as String, "Duplicate")
                        f.builder.setAttribute(foreign, kAXWindowAttribute as String, f.window)
                        f.builder.setAttribute(foreign, kAXParentAttribute as String, f.rail)
                        f.builder.setChildren(foreign, [])
                        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, foreign)
                        f.routingLateScopeInjected = true
                    }
                    if composed, CFEqual(element, f.window), attribute == kAXDocumentAttribute as String {
                        f.routingDocumentReads += 1
                        if f.routingDocumentReads == f.routingForeignFocusAtDocumentRead {
                            let foreign = f.builder.element(1_971_401)
                            f.builder.setRole(foreign, kAXTextFieldRole as String)
                            f.builder.setAttribute(foreign, kAXValueAttribute as String, "Duplicate")
                            f.builder.setAttribute(foreign, kAXWindowAttribute as String, f.window)
                            f.builder.setChildren(foreign, [])
                            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, foreign)
                            f.routingLateScopeInjected = true
                        }
                    }
                    if outputs.contains(where: { CFEqual($0, element) }), attribute == kAXHelpAttribute as String {
                        f.routingClassifierHelpReads += 1
                    }
                    if terminalCustodyDiagnostic,
                       CFEqual(element, f.window), attribute == kAXDocumentAttribute as String,
                       f.routingOpenedOutputIndex == 1, !f.routingLateScopeInjected,
                       Thread.callStackSymbols.contains(where: { $0.contains("sourceStillCurrent") }) {
                        f.routingLateScopeInjected = true
                        f.builder.setAttribute(f.window, kAXDocumentAttribute as String,
                            "file:///tmp/Foreign.logicx")
                    }
                    if mode == "late_peer", CFEqual(element, noOutputReturn ? stereo : busArrival ? busTwo : physical), attribute == kAXEnabledAttribute as String,
                       !busArrival || ApprovedSessionRepair.outputLeafPermission != nil,
                       f.routingOpenedOutputIndex == 1, f.inputMenuPresses > 1, !f.routingLateScopeInjected {
                        f.routingLateScopeInjected = true
                        f.builder.setAttribute(f.builder.element(1_973_121), kAXValueAttribute as String, NSNumber(value: 0.4))
                    }
                    if mode == "late_project", CFEqual(element, noOutputReturn ? stereo : busArrival ? busTwo : physical), attribute == kAXEnabledAttribute as String,
                       !busArrival || ApprovedSessionRepair.outputLeafPermission != nil,
                       f.routingOpenedOutputIndex == 1, f.inputMenuPresses > 1, !f.routingLateScopeInjected {
                        f.routingLateScopeInjected = true
                        f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                    }
                    if mode == "late_peer_send", CFEqual(element, physical), attribute == kAXEnabledAttribute as String,
                       f.routingOpenedOutputIndex == 1, f.inputMenuPresses > 1, !f.routingLateScopeInjected {
                        f.routingLateScopeInjected = true
                        f.builder.setAttribute(f.builder.element(1_973_151), kAXDescriptionAttribute as String, "Bus 1")
                    }
                }
                for index in outputs.indices {
                    f.builder.setButton(outputs[index], description: !["unassigned_physical", "unoffered_physical"].contains(mode) && (index == 0) != (mode == "stereo") ? "Output 3-4" : "Stereo Output",
                        help: "Output slot. Choose the channel strip output.", x: 0, y: 0, width: 1, height: 1)
                    f.builder.setChildren(outputs[index], [])
                    f.builder.setActionNames(outputs[index], [kAXPressAction as String])
                    let volume = f.builder.element(1_973_120 + index * 2), pan = f.builder.element(1_973_121 + index * 2)
                    for (control, description, value, minimum, maximum) in [
                        (volume, "Volume", 100.0, 0.0, 233.0), (pan, "Pan", 0.2, -1.0, 1.0)
                    ] {
                        f.builder.setRole(control, kAXSliderRole as String)
                        f.builder.setAttribute(control, kAXDescriptionAttribute as String, description)
                        f.builder.setAttribute(control, kAXValueAttribute as String, NSNumber(value: value))
                        f.builder.setAttribute(control, kAXMinValueAttribute as String, NSNumber(value: minimum))
                        f.builder.setAttribute(control, kAXMaxValueAttribute as String, NSNumber(value: maximum))
                        f.builder.setChildren(control, [])
                        f.routingScalarControls.append(control)
                    }
                    f.builder.setChildren(f.strips[index], f.builder.makeAXRuntime().children(f.strips[index]) + [outputs[index], volume, pan])
                }
                if mode == "offscreen_peer_input_no_slot" {
                    f.builder.setButton(noSlotInputPeer, description: "Input 1",
                        help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 1, height: 1)
                    f.builder.setChildren(noSlotInputPeer, [])
                    f.builder.setActionNames(noSlotInputPeer, [kAXPressAction as String])
                    f.builder.setChildren(f.strips[3], f.builder.makeAXRuntime().children(f.strips[3]) + [noSlotInputPeer])
                }
                if mode == "unread_scalar" {
                    f.builder.setAttribute(f.builder.element(1_973_121), kAXValueAttribute as String, NSNull())
                }
                if mode == "unread_range" {
                    f.builder.setAttribute(f.builder.element(1_973_120), kAXMinValueAttribute as String, NSNull())
                }
                if mode == "boolean_scalar" {
                    f.builder.setAttribute(f.builder.element(1_973_121), kAXValueAttribute as String, NSNumber(value: false))
                }
                if mode == "absent_pan" {
                    f.builder.setChildren(f.strips[0], f.builder.makeAXRuntime().children(f.strips[0]).filter {
                        !CFEqual($0, f.builder.element(1_973_121))
                    })
                }
                if mode == "occupied_peer" || mode == "late_peer_send" || censusMode == "census_send" {
                    let anchor = f.builder.element(1_973_150), group = f.builder.element(1_973_151)
                    let bypass = f.builder.element(1_973_152), list = f.builder.element(1_973_153)
                    let knob = f.builder.element(1_973_154)
                    f.builder.setButton(anchor, description: "send button", help: "Send slot. Route signal.", x: 0, y: 0, width: 1, height: 1)
                    f.builder.setChildren(anchor, [])
                    f.builder.setRole(group, kAXGroupRole as String)
                    f.builder.setAttribute(group, kAXDescriptionAttribute as String, "Stereo Output")
                    f.builder.setRole(bypass, kAXCheckBoxRole as String)
                    f.builder.setAttribute(bypass, kAXValueAttribute as String, 0)
                    f.builder.setChildren(bypass, [])
                    f.builder.setRole(list, kAXButtonRole as String)
                    f.builder.setAttribute(list, kAXDescriptionAttribute as String, "list")
                    f.builder.setChildren(list, []); f.builder.setChildren(group, [bypass, list])
                    f.builder.setRole(knob, kAXSliderRole as String)
                    f.builder.setAttribute(knob, kAXHelpAttribute as String, "Send Level knob. Set level.")
                    f.builder.setAttribute(knob, kAXValueAttribute as String, NSNumber(value: 0))
                    f.builder.setChildren(knob, []); f.routingScalarControls.append(knob)
                    f.builder.setChildren(f.strips[0], f.builder.makeAXRuntime().children(f.strips[0]) + [anchor, group, knob])
                }
                if ["known_plugin", "unread_plugin", "unread_plugin_bypass"].contains(mode) || censusMode == "census_plugin" {
                    let plugin = Issue982UnreadChildrenTests.occupiedSlot(f.builder, 1_973_160, name: "Compressor")
                    if mode == "unread_plugin" { f.builder.setAttribute(plugin, kAXDescriptionAttribute as String, NSNull()) }
                    if mode == "unread_plugin_bypass" {
                        f.builder.setAttribute(f.builder.element(19_731_601), kAXValueAttribute as String, NSNull())
                    }
                    // As Logic 13.0.1 draws a lone insert on an audio strip: its insert bar right above it and the
                    // 11-pt Audio Effect row right below it (that row is there in all 209 recorded strips that hold a plug-in or an instrument).
                    let frame = try #require(AXLogicProElements.elementFrame(plugin, runtime: f.builder.makeAXRuntime()))
                    let bar = f.builder.element(1_973_161), row = f.builder.element(1_973_162)
                    f.builder.setButton(bar, description: "insert bar", help: "", x: frame.minX, y: frame.minY - 1,
                        width: frame.width, height: 1)
                    f.builder.setButton(row, description: "audio plug-in", help: "Audio Effect slot. Insert an audio effect.",
                        x: frame.minX, y: frame.maxY - 1, width: frame.width, height: 11)
                    for node in [bar, row] { f.builder.setChildren(node, []) }
                    f.builder.setChildren(f.strips[0], f.builder.makeAXRuntime().children(f.strips[0]) + [row, bar, plugin])
                }
                if censusMode == "census_input" {
                    let input = f.builder.element(1_973_170)
                    f.builder.setButton(input, description: "Input 1", help: "Input slot. Choose the channel strip input source.",
                        x: 0, y: 0, width: 1, height: 1)
                    f.builder.setChildren(input, [])
                    f.builder.setChildren(f.strips[0], f.builder.makeAXRuntime().children(f.strips[0]) + [input])
                }
                for (element, role) in [(root, kAXMenuRole), (parent, kAXMenuItemRole),
                    (submenu, kAXMenuRole), (stereo, kAXMenuItemRole), (physical, kAXMenuItemRole)] {
                    f.builder.setRole(element, role as String)
                }
                f.builder.setAttribute(parent, kAXTitleAttribute as String, "Output")
                f.builder.setAttribute(stereo, kAXTitleAttribute as String, "Stereo Output")
                if busDeparture != nil {
                    f.builder.setAttribute(outputs[1], kAXDescriptionAttribute as String,
                        busReplacement ? "Bus 3" : busArrival && busScenario != "bus_before"
                            ? (busScenario == "physical_before" ? "Output 3-4" : "Stereo Output") : "Bus 2")
                    let receiverInput = f.builder.element(1_973_313)
                    f.builder.setButton(receiverInput, description: "Bus 2",
                        help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 1, height: 1)
                    f.builder.setChildren(receiverInput, [])
                    f.builder.setActionNames(receiverInput, [kAXPressAction as String])
                    if busScenario != "no_receiver", replacementScenario != "no_after_receiver" {
                        f.builder.setChildren(f.strips[0], f.builder.makeAXRuntime().children(f.strips[0]) + [receiverInput])
                    }
                    if busReplacement, replacementScenario != "no_before_receiver" {
                        let beforeReceiverInput = f.builder.element(1_973_319)
                        f.builder.setButton(beforeReceiverInput, description: "Bus 3",
                            help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 1, height: 1)
                        f.builder.setChildren(beforeReceiverInput, [])
                        f.builder.setActionNames(beforeReceiverInput, [kAXPressAction as String])
                        f.builder.setChildren(f.strips[2], f.builder.makeAXRuntime().children(f.strips[2]) + [beforeReceiverInput])
                    }
                    if physicalBusInput || ["own_bus_input", "misleading_input"].contains(busScenario) {
                        f.builder.setButton(sourceBusInput, description: busScenario == "own_bus_input" ? "Bus 2" : "Input 1",
                            help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 1, height: 1)
                        f.builder.setActionNames(sourceBusInput, [kAXPressAction as String])
                        f.builder.setChildren(sourceBusInput, [])
                        f.builder.setChildren(f.strips[1], f.builder.makeAXRuntime().children(f.strips[1]) + [sourceBusInput])
                    }
                    if physicalBusInput {
                        for (element, role) in [(inputParent, kAXMenuItemRole), (inputMenu, kAXMenuRole),
                                                (physicalInput, kAXMenuItemRole)] {
                            f.builder.setRole(element, role as String)
                        }
                        f.builder.setAttribute(inputParent, kAXTitleAttribute as String, "Input")
                        f.builder.setAttribute(physicalInput, kAXTitleAttribute as String, "Input 1")
                        f.builder.setAttribute(physicalInput, "AXMenuItemMarkChar", "✓")
                        f.builder.setChildren(physicalInput, [])
                        f.builder.setChildren(inputMenu, [physicalInput]); f.builder.setChildren(inputParent, [inputMenu])
                    }
                    f.builder.setRole(busParent, kAXMenuItemRole as String)
                    f.builder.setAttribute(busParent, kAXTitleAttribute as String, "Bus")
                    f.builder.setRole(busMenu, kAXMenuRole as String)
                    f.builder.setRole(busTwo, kAXMenuItemRole as String)
                    f.builder.setAttribute(busTwo, kAXTitleAttribute as String, "Bus 2")
                    f.builder.setAttribute(busTwo, kAXEnabledAttribute as String, true)
                    f.builder.setChildren(busTwo, [])
                    f.builder.setChildren(busMenu, [busTwo]); f.builder.setChildren(busParent, [busMenu])
                    let busThree = f.builder.element(1_973_318)
                    f.builder.setRole(busThree, kAXMenuItemRole as String)
                    f.builder.setAttribute(busThree, kAXTitleAttribute as String, "Bus 3")
                    f.builder.setAttribute(busThree, kAXEnabledAttribute as String, true)
                    f.builder.setChildren(busThree, [])
                    f.builder.setChildren(busMenu, [busTwo, busThree])
                }
                if noOutputReturn {
                    f.builder.setAttribute(outputs[1], kAXDescriptionAttribute as String, "No Output")
                } else if noOutput && mode == "physical_before" {
                    f.builder.setAttribute(outputs[1], kAXDescriptionAttribute as String, "Output 3-4")
                }
                f.builder.setAttribute(physical, kAXTitleAttribute as String, destinationLeafLabel)
                f.builder.setAttribute(stereo, kAXEnabledAttribute as String, true)
                f.builder.setAttribute(physical, kAXEnabledAttribute as String, true)
                f.builder.setChildren(stereo, []); f.builder.setChildren(physical, [])
                f.builder.setChildren(submenu, mode == "unoffered_physical" || noOutput ? [stereo] : [stereo, physical]); f.builder.setChildren(parent, [submenu])
                if noOutput && mode == "physical_before" {
                    let checkedPhysical = f.builder.element(1_973_118)
                    f.builder.setRole(checkedPhysical, kAXMenuItemRole as String)
                    f.builder.setAttribute(checkedPhysical, kAXTitleAttribute as String, "Output 3-4")
                    f.builder.setAttribute(checkedPhysical, "AXMenuItemMarkChar", "✓")
                    f.builder.setChildren(checkedPhysical, [])
                    f.builder.setChildren(submenu, [stereo, checkedPhysical])
                }
                let neutral = f.builder.routingMenuLeaf(1_973_990, "No Output")
                f.builder.setChildren(root, noOutput ? [echo, physical, parent] : [echo, neutral, parent]); f.builder.setActionNames(root, [kAXCancelAction as String])
                if busDeparture != nil { f.builder.setChildren(root, [echo, neutral, parent, busParent]) }
                let nativeWrapper = f.builder.element(1_973_119)
                let nativeFrame = CGRect(x: 20, y: 100, width: 230, height: 175)
                if noOutput {
                    if nativeApplicationFocus { f.builder.setRole(f.app, kAXApplicationRole as String) }
                    f.builder.setRole(nativeWrapper, kAXPopUpButtonRole as String)
                    f.builder.setAttribute(nativeWrapper, kAXParentAttribute as String, f.mixer)
                    f.builder.setAttribute(nativeWrapper, kAXWindowAttribute as String, f.window)
                    f.builder.setFrame(root, x: 20, y: 100, width: 230, height: 175)
                    f.routingFocusHit = { app, point in
                        #expect(CFEqual(app, f.app))
                        #expect(point == CGPoint(x: nativeFrame.midX, y: nativeFrame.midY))
                        return .success(f.routingNativePopupFrame == nil ? nil : physical)
                    }
                }
                f.routingAction = { element, action in
                    if mode.hasPrefix("offscreen_peer"), action == kAXPressAction as String {
                        if CFEqual(element, scrollView) {
                            f.builder.setChildren(scrollView, [scrollRoot])
                            return true
                        }
                        if CFEqual(element, scrollOutput) || CFEqual(element, scrollAudio) {
                            f.scrollToMenuPresses += 1
                            // Scroll exposes the unchanged host value; this is
                            // not a destination leaf or another audio write.
                            f.builder.setAttribute(outputs[3], kAXDescriptionAttribute as String, "Stereo Output")
                            if mode == "offscreen_peer_checked_change", CFEqual(element, scrollAudio) {
                                f.scrollToChangedOutput = true
                            }
                            let offset: CGFloat = CFEqual(element, scrollOutput) ? -100 : 0
                            for (index, strip) in f.strips.enumerated() {
                                f.builder.setFrame(strip, x: CGFloat(index) * 100 + offset, y: 100, width: 100, height: 300)
                            }
                            f.builder.setChildren(scrollView, [])
                            return true
                        }
                    }
                    if menuOverlay, CFEqual(element, rename), action == kAXPressAction as String {
                        f.routingMenuNameOpens += 1
                        f.builder.setAttribute(menuEditor, kAXValueAttribute as String,
                            f.builder.attributeValue(nameField, kAXDescriptionAttribute as String))
                        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, menuEditor)
                        if mode == "coupled_menu_overlay_foreign_rail" {
                            let foreignRail = f.builder.element(1_971_407)
                            f.builder.setRole(foreignRail, kAXGroupRole as String)
                            f.builder.setAttribute(foreignRail, kAXWindowAttribute as String, f.window)
                            f.builder.setChildren(foreignRail, [])
                            f.builder.setAttribute(menuEditor, kAXParentAttribute as String, foreignRail)
                            f.routingLateScopeInjected = true
                        } else if mode == "coupled_menu_overlay_missing_header" {
                            f.builder.setChildren(f.rail, [f.headers[0]])
                            f.routingLateScopeInjected = true
                        } else if mode == "coupled_menu_overlay_peer_change" {
                            f.builder.setAttribute(f.builder.element(1_973_121), kAXValueAttribute as String, NSNumber(value: 0.4))
                            f.routingLateScopeInjected = true
                        }
                        return true
                    }
                    if composed, CFEqual(element, nameField) {
                        if ownsEditor {
                            f.builder.setAttributeSettable(nameField, kAXValueAttribute as String, true)
                            f.builder.setAttribute(nameField, kAXValueAttribute as String,
                                f.builder.attributeValue(nameField, kAXDescriptionAttribute as String))
                            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String,
                                action == kAXConfirmAction as String ? f.routingReplacement ?? f.strips[1] : nameField)
                            if action == kAXPressAction as String,
                               f.routingDocumentReadsAtNameEditorOpen == nil {
                                let editorOpenRead = f.routingDocumentReads
                                f.routingDocumentReadsAtNameEditorOpen = editorOpenRead
                                if let offset = foreignFocusAfterNameEditorOpen {
                                    f.routingForeignFocusAtDocumentRead = editorOpenRead + offset
                                }
                            }
                        }
                        if mode == "coupled_foreign_editor", action == kAXPressAction as String {
                            let foreign = f.builder.element(1_971_401)
                            f.builder.setRole(foreign, kAXTextFieldRole as String)
                            f.builder.setAttribute(foreign, kAXValueAttribute as String, "Duplicate")
                            f.builder.setAttribute(foreign, kAXWindowAttribute as String, f.window)
                            f.builder.setChildren(foreign, [])
                            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, foreign)
                            f.routingLateScopeInjected = true
                        }
                        if mode == "coupled_name_leaf_peer", action == kAXPressAction as String, !f.routingLateScopeInjected {
                            f.routingLateScopeInjected = true
                            f.builder.setAttribute(f.builder.element(1_973_121), kAXValueAttribute as String, NSNumber(value: 0.4))
                        }
                        if action == kAXConfirmAction as String {
                            if f.routingNameConfirms == 0 { f.routingDocumentReadsAtFirstNameConfirm = f.routingDocumentReads }
                            f.routingNameConfirms += 1
                            f.builder.setAttribute(f.builder.element(1_965_711), kAXValueAttribute as String,
                                f.builder.attributeValue(nameField, kAXDescriptionAttribute as String))
                        }
                        return [kAXPressAction as String, kAXConfirmAction as String].contains(action)
                    }
                    if action == kAXPressAction as String, busDeparture != nil,
                       CFEqual(element, f.builder.element(1_973_313)) {
                        let wrongBus = (misleadingReceiver && !misleadingBeforeReceiver)
                            || (outputMode == "changed_receiver_input" && f.routingLateScopeInjected)
                        f.builder.setAttribute(echo, kAXTitleAttribute as String, "Bus 2")
                        f.builder.setAttribute(busTwo, "AXMenuItemMarkChar", wrongBus ? "" : "✓")
                        f.builder.setAttribute(f.builder.element(1_973_318), "AXMenuItemMarkChar", wrongBus ? "✓" : "")
                        f.builder.setChildren(root, [echo, busParent])
                        if outputMode == "popup_receiver" || outputMode.hasPrefix("popup_both_") {
                            f.builder.setChildren(root, [inputSearch, echo, busParent])
                            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, inputSearch)
                        }
                        f.builder.setChildren(f.mixer, mixerRows() + [root])
                        f.inputMenuPresses += 1
                        return true
                    }
                    if action == kAXPressAction as String, busReplacement,
                       CFEqual(element, f.builder.element(1_973_319)) {
                        f.builder.setAttribute(echo, kAXTitleAttribute as String, "Bus 3")
                        f.builder.setAttribute(busTwo, "AXMenuItemMarkChar", misleadingBeforeReceiver ? "✓" : "")
                        f.builder.setAttribute(f.builder.element(1_973_318), "AXMenuItemMarkChar", misleadingBeforeReceiver ? "" : "✓")
                        f.builder.setChildren(root, [echo, busParent])
                        f.builder.setChildren(f.mixer, mixerRows() + [root])
                        f.inputMenuPresses += 1
                        return true
                    }
                    if action == kAXPressAction as String,
                       physicalBusInput || ["own_bus_input", "misleading_input"].contains(busScenario), CFEqual(element, sourceBusInput) {
                        let physical = physicalBusInput && !(outputMode == "changed_source_input" && f.routingLateScopeInjected)
                        f.builder.setAttribute(echo, kAXTitleAttribute as String, physical ? "Input 1" : "Bus 2")
                        f.builder.setAttribute(stereo, "AXMenuItemMarkChar", "")
                        f.builder.setAttribute(f.builder.element(1_973_114), "AXMenuItemMarkChar", "")
                        f.builder.setAttribute(busTwo, "AXMenuItemMarkChar", physical ? "" : "✓")
                        f.builder.setAttribute(physicalInput, "AXMenuItemMarkChar", physical ? "✓" : "")
                        f.builder.setAttribute(f.builder.element(1_973_318), "AXMenuItemMarkChar", "")
                        f.builder.setChildren(root, [echo] + (physicalBusInput ? [inputParent] : [parent]) + [busParent])
                        if sourceInputPopup {
                            f.builder.setChildren(root, [inputSearch, echo, inputParent, busParent])
                            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, inputSearch)
                        }
                        f.builder.setChildren(f.mixer, mixerRows() + [root])
                        f.inputMenuPresses += 1
                        return true
                    }
                    if action == kAXPressAction as String,
                       let index = outputs.firstIndex(where: { CFEqual($0, element) }) {
                        if f.measureForwardOutputSampleTime, f.routingDestinationPresses == 1,
                           f.firstOutputMenuOpenAfterForwardWriteAt == nil {
                            Thread.sleep(forTimeInterval: 0.02)
                            f.firstOutputMenuOpenAfterForwardWriteAt = Date()
                        }
                        f.outputMenuPresses += 1
                        let label = f.builder.attributeValue(outputs[index], kAXDescriptionAttribute as String) as? String
                        f.builder.setAttribute(echo, kAXTitleAttribute as String, label)
                        if busDeparture != nil { f.builder.setChildren(root, [echo, neutral, parent, busParent]) }
                        if noOutput {
                            // A neutral menu has one checked root leaf, not both
                            // a checked title echo and a second checked No Output.
                            f.builder.setChildren(root, label == "No Output" ? [physical, parent] : [echo, physical, parent])
                        }
                        f.routingOpenedOutputIndex = index
                        if newerUncoupled, !f.routingLateScopeInjected,
                           f.routingNameWrites.count == 1, f.routingNameConfirms == 1 {
                            f.routingLateScopeInjected = true
                            if mode.hasSuffix("newer_primary") {
                                f.builder.setAttribute(nameField, kAXDescriptionAttribute as String, "External")
                                f.builder.setAttribute(f.headers[0], kAXTitleAttribute as String, "External")
                            } else {
                                f.builder.setAttribute(f.builder.element(1_965_711), kAXValueAttribute as String,
                                    mode.hasSuffix("reverted_mirror") ? "Selected Canonical" : "External")
                            }
                        }
                        let changedPhysicalOutput = busDeparture == nil && index == 1
                            && f.scrollToChangedOutput
                        f.builder.setAttribute(stereo, "AXMenuItemMarkChar",
                            changedPhysicalOutput || label == "Stereo Output" ? "✓" : "")
                        f.builder.setAttribute(physical, "AXMenuItemMarkChar",
                            !changedPhysicalOutput && label == destinationLeafLabel ? "✓" : "")
                        if busDeparture != nil {
                            let checked = index == 1 && f.scrollToChangedOutput ? "Bus 3" : label
                            f.builder.setAttribute(busTwo, "AXMenuItemMarkChar", checked == "Bus 2" ? "✓" : "")
                            f.builder.setAttribute(f.builder.element(1_973_318), "AXMenuItemMarkChar", checked == "Bus 3" ? "✓" : "")
                        }
                        if noOutput, label == "No Output" {
                            // Model the qualified host's neutral popup: it is
                            // a native window, not a Mixer AXChildren menu.
                            f.builder.setChildren(nativeWrapper, [root])
                            f.routingNativePopupFrame = nativeFrame
                            if nativeApplicationFocus, ApprovedSessionRepair.outputLeafPermission != nil {
                                f.routingNativeApplicationFocusWrites += 1
                                let foreign = f.builder.element(1_973_199)
                                f.builder.setRole(foreign, kAXApplicationRole as String)
                                let injectingForeign = nativeForeignApplication && ApprovedSessionRepair.outputLeafPermission != nil
                                if injectingForeign { f.routingLateScopeInjected = true }
                                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String,
                                    injectingForeign ? foreign : f.app)
                            }
                            f.builder.setChildren(f.mixer, mixerRows())
                        } else {
                            f.routingNativePopupFrame = nil
                            f.builder.setChildren(f.mixer, mixerRows() + [root])
                        }
                        f.inputMenuPresses += 1
                        return true
                    }
                    if CFEqual(element, root), action == kAXCancelAction as String {
                        f.routingNativePopupFrame = nil
                        if mode == "offscreen_peer_intermediate_viewport", f.scrollToViewportDriftEnabled,
                           f.routingDestinationPresses == 0,
                           f.routingOpenedOutputIndex == nil {
                            // A native input excursion can shift the viewport
                            // before a later source read needs peer recovery.
                            for (index, strip) in f.strips.enumerated() {
                                f.builder.setFrame(strip, x: CGFloat(index) * 100 - 100, y: 100, width: 100, height: 300)
                            }
                            f.scrollToViewportShifted = true
                        }
                        if mode.hasPrefix("offscreen_peer"), f.routingDestinationPresses == 1,
                           f.routingOpenedOutputIndex == nil {
                            // Native counterexample: input-popup Cancel retires
                            // the old presentation. An offscreen peer can lose
                            // its rendered slot value, or a fresh read can
                            // positively report that an earlier slot is absent,
                            // without another audio write.
                            f.routingLateScopeInjected = true
                            if mode == "offscreen_peer_output_no_slot" {
                                f.builder.setChildren(f.strips[3], f.builder.makeAXRuntime().children(f.strips[3]).filter {
                                    !CFEqual($0, outputs[3])
                                })
                            } else if mode == "offscreen_peer_input_no_slot" {
                                f.builder.setChildren(f.strips[3], f.builder.makeAXRuntime().children(f.strips[3]).filter {
                                    !CFEqual($0, noSlotInputPeer)
                                })
                            } else {
                                f.builder.setAttribute(outputs[3], kAXDescriptionAttribute as String, "Output")
                            }
                        }
                        if outputMode == "popup_source_retired" || outputMode.hasPrefix("popup_both_"),
                           f.inputMenuPresses > 2, f.routingReplacement == nil {
                            if delayedReceiverCensus {
                                replaceCurrentMixerRows(sourceKey: 1_973_140, peerKey: 1_973_141)
                            } else {
                                let replacement = f.builder.element(1_973_140)
                                f.builder.setRole(replacement, kAXLayoutItemRole as String)
                                f.builder.setAttribute(replacement, kAXNumberOfCharactersAttribute as String, 0)
                                f.builder.setAttribute(replacement, kAXInsertionPointLineNumberAttribute as String, 0)
                                f.builder.setChildren(replacement, f.builder.makeAXRuntime().children(f.strips[1]))
                                f.routingReplacement = replacement
                            }
                            if outputMode.hasPrefix("popup_both_"), !delayedReceiverCensus {
                                let peer = f.builder.element(1_973_141)
                                f.builder.setRole(peer, kAXLayoutItemRole as String)
                                f.builder.setAttribute(peer, kAXNumberOfCharactersAttribute as String, 0)
                                f.builder.setAttribute(peer, kAXInsertionPointLineNumberAttribute as String, 0)
                                f.builder.setChildren(peer, f.builder.makeAXRuntime().children(f.strips[0]))
                                f.routingOtherReplacement = peer
                            }
                        }
                        if outputMode == "popup_both_retired", f.routingOtherReplacement != nil,
                           f.builder.attributeValue(echo, kAXTitleAttribute as String) as? String == "Bus 2",
                           f.routingOpenedOutputIndex == nil, !f.routingLateScopeInjected {
                            f.routingLateScopeInjected = true
                            let source = f.builder.element(1_973_142), peer = f.builder.element(1_973_143)
                            for (replacement, prior) in [(source, f.routingReplacement!), (peer, f.routingOtherReplacement!)] {
                                f.builder.setRole(replacement, kAXLayoutItemRole as String)
                                f.builder.setAttribute(replacement, kAXNumberOfCharactersAttribute as String, 0)
                                f.builder.setAttribute(replacement, kAXInsertionPointLineNumberAttribute as String, 0)
                                f.builder.setChildren(replacement, f.builder.makeAXRuntime().children(prior))
                            }
                            f.routingReplacement = source; f.routingOtherReplacement = peer
                        }
                        if delayedReceiverCensus, f.routingDestinationPresses == 1,
                           f.routingOtherReplacement != nil,
                           f.builder.attributeValue(echo, kAXTitleAttribute as String) as? String == "Bus 2",
                           f.routingOpenedOutputIndex == nil, !f.routingDelayedReceiverRedrawInjected {
                            // Arm only after the exact receiver popup's Cancel;
                            // the next original-header Help proof observes the
                            // delayed native redraw, not the action itself.
                            f.routingDelayedReceiverRedrawArmed = true
                        }
                        if inputPopupFocus {
                            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.routingReplacement ?? f.strips[1])
                        }
                        if nativeApplicationFocus {
                            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.routingReplacement ?? f.strips[1])
                        }
                        f.routingOpenedOutputIndex = nil
                        f.builder.setChildren(f.mixer, mixerRows())
                        f.inputMenuCancels += 1; return true
                    }
                    if action == kAXPressAction as String,
                       CFEqual(element, physical) || CFEqual(element, stereo) || (executingBusDeparture && CFEqual(element, busTwo))
                        || (busReplacement && CFEqual(element, f.builder.element(1_973_318))),
                       let index = f.routingOpenedOutputIndex {
                        if f.routingDestinationPresses == 0 { f.routingMenusAtFirstWrite = f.inputMenuPresses }
                        f.routingDestinationPresses += 1
                        if mode != "ack_only" {
                            f.builder.setAttribute(outputs[index], kAXDescriptionAttribute as String,
                                CFEqual(element, physical) ? destinationLeafLabel : CFEqual(element, busTwo) ? "Bus 2"
                                    : busReplacement && CFEqual(element, f.builder.element(1_973_318)) ? "Bus 3" : "Stereo Output")
                        }
                        f.routingOpenedOutputIndex = nil
                        f.routingNativePopupFrame = nil
                        if nativeApplicationFocus {
                            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.routingReplacement ?? f.strips[1])
                        }
                        if !survivingSource,
                           mode == "retired" || mode.hasPrefix("coupled_retired") || redrawsCensus, f.routingReplacement == nil {
                            let replacement = f.builder.element(1_973_140)
                            f.builder.setRole(replacement, kAXLayoutItemRole as String)
                            f.builder.setAttribute(replacement, kAXNumberOfCharactersAttribute as String, 0)
                            f.builder.setAttribute(replacement, kAXInsertionPointLineNumberAttribute as String, 0)
                            f.builder.setChildren(replacement, f.builder.makeAXRuntime().children(f.strips[1]))
                            f.routingReplacement = replacement
                            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, replacement)
                            if redrawsCensus { f.routingOtherReplacement = redrawPeer(f.strips[0], key: 1_974_200) }
                        }
                        if survivingSource, f.routingOtherReplacement == nil {
                            f.routingOtherReplacement = redrawPeer(f.strips[0], key: 1_974_200)
                        }
                        f.builder.setChildren(f.mixer, mixerRows())
                        if menuOverlay, let replacement = f.routingReplacement {
                            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [replacement])
                        }
                        if censusMode == "census_header" {
                            f.routingLateScopeInjected = true
                            f.builder.setChildren(f.rail, [redrawPeer(f.headers[0], key: 1_974_201), f.headers[1]])
                        }
                        if censusMode == "census_project" {
                            f.routingLateScopeInjected = true
                            f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                        }
                        return true
                    }
                    f.routingDestinationPresses += 1
                    Issue.record("Capture must never press an output destination"); return false
                }
                let domains = ["tracks", "strips", "associations", "routing"]
                let inspected = try await inspect(f, cache: cache, registry: registry, domains: domains, scope: "selection")
                let id = try #require(inspected["snapshot_id"] as? String)
                let retained = try #require(await cache.retainedInspection(id: id))
                let capture = retained.capture
                f.canonicalOutputCaptureSelectionCount = f.selections.count
                if mode == "offscreen_peer_intermediate_viewport" { f.scrollToViewportDriftEnabled = true }
                let stable = try #require(capture.freshPopulation?.stable)
                #expect(stable)
                if ["known_plugin", "unread_plugin", "unread_plugin_bypass"].contains(mode) {
                    let slots = try #require(AXLogicProElements.audioPluginInsertSlots(in: f.strips[0], runtime: f.logic().ax))
                    #expect(slots.count == 1 && slots[0].occupied)
                    #expect(slots[0].readStatus == (mode == "unread_plugin" ? .occupiedUnreadable : .occupiedReadable))
                    #expect([slots[0].isBypassed] == [mode == "unread_plugin_bypass" ? nil : false])
                }
                if mode == "occupied_peer" || mode == "late_peer_send" {
                    let occupied = try #require(capture.channelStrips[0].sendSlots?.first { $0.state == .occupiedUnknownDestination })
                    #expect(occupied.levelRaw == 0 && occupied.destinationDisplay == "Stereo Output")
                    let bypassed = try #require(occupied.bypassed)
                    #expect(!bypassed)
                }
                for (index, row) in capture.channelStrips.enumerated() where mode != "unread_scalar" {
                    let volume = try #require(AXLogicProElements.findVolumeFader(in: f.strips[index], runtime: f.logic().ax, requireUnique: true))
                    #expect(row.levelDB == AXValueExtractors.levelDB(of: volume, runtime: f.logic().ax))
                    if mode == "absent_pan", index == 0 {
                        #expect(row.pan == nil)
                    } else {
                        let pan = try #require(AXLogicProElements.findPanControl(in: f.strips[index], runtime: f.logic().ax, requireUnique: true))
                        #expect(row.pan == AXValueExtractors.panValue(of: pan, runtime: f.logic().ax))
                    }
                }
                let pair = try #require(capture.freshPopulation?.selectionAssociations.first {
                    CFEqual($0.track.header, f.headers[0])
                })
                #expect(CFEqual(pair.strip.strip, f.strips[1]), "The captured pair is not an ordinal join")
                #expect(capture.freshPopulation?.checkedOutputs.filter {
                    $0.source.matches(pair.strip) && $0.assignment == (busReplacement ? .bus(3) : busArrival && busScenario != "bus_before" ? (busScenario == "physical_before" ? .physical(3, 4) : .stereoOutput) : busDeparture != nil ? .bus(2) : noOutputReturn ? .noOutput : mode == "stereo" || mode == "physical_before" ? .physical(3, 4) : .stereoOutput) && $0.sendOrdinal == nil
                }.count == 1, "Actual outputs=\(capture.channelStrips.map(\.output)), Help reads=\(f.routingClassifierHelpReads), presses=\(f.inputMenuPresses), stable=\(capture.freshPopulation?.stable)")
                let expectedAcquisitionMenus = physicalBusInput || ["own_bus_input", "misleading_input"].contains(busScenario) ? 2 : 1
                #expect(f.inputMenuPresses == expectedAcquisitionMenus && f.inputMenuCancels == expectedAcquisitionMenus && f.routingDestinationPresses == 0)
                let target = try #require(capture.issued?.byRow[0])
                guard case .issued(let project)? = capture.projectIssuance else {
                    Issue.record("Actual capture must issue the project"); return
                }
                var raw: [String: Value] = ["schema": .string(ProjectSessionAudit.intentPolicySchema),
                    "project_ref": .string(project.rawValue),
                    "targets": .array([.object(["handle": .string("source"), "track_ref": .string(target.rawValue)])]),
                    "outputs": .array([.object(["target": .string("source"),
                        "output": mode == "return_physical" ? .object(["kind": .string("physical"), "ports": .array([.int(3), .int(4)])])
                            : busDeparture == "no_output" || mode == "preview_no_output" || (noOutput && !noOutputReturn) ? .string("no_output")
                            : busDeparture == "stereo" || noOutputReturn || mode == "stereo" || mode == "no_op" ? .object(["kind": .string("stereo_output")])
                            : .object(["kind": .string("physical"), "ports": .array([.int(3), .int(4)])])])])]
                if allocation {
                    var population = try #require(capture.freshPopulation)
                    var presentation = SessionPopulationObservation.MixerPresentation(mode: "all")
                    presentation.typeFilters = presentation.typeFilters.mapValues { _ in true }
                    population.mixerPresentation = presentation
                    population.hiddenTracksShown = true
                    population.ownedMixerSelectedPopulation = capture.channelStrips.compactMap { $0.physicalBinding }
                    var request = retained.request
                    request.scope = .wholeProject
                    let all = SessionPopulationObservation.Capture(before: capture.before, after: capture.after,
                        projectEpoch: capture.projectEpoch, project: capture.project, tracks: capture.tracks,
                        tracksFetchedAt: capture.tracksFetchedAt, channelStrips: capture.channelStrips,
                        mixerFetchedAt: capture.mixerFetchedAt, fileTrackCount: capture.fileTrackCount,
                        projectFileNotBound: capture.projectFileNotBound, requestedProjectMatches: capture.requestedProjectMatches,
                        referencesEnabled: capture.referencesEnabled, targetSnapshot: capture.targetSnapshot,
                        issued: capture.issued, projectIssuance: capture.projectIssuance, beganAt: capture.beganAt,
                        endedAt: capture.endedAt, freshPopulation: population, mixerReferences: capture.mixerReferences)
                    #expect(await cache.retainSessionReport(id: all.captureID, json: "{}", capturedEpoch: all.projectEpoch,
                        capturedPath: all.project.filePath, capture: all, request: request))
                    for (bus, allowed) in [(3, true), (2, true), (3, false), (7, true)] {
                        raw["outputs"] = .array([.object(["target": .string("source"), "bus": .int(bus)])])
                        raw["receivers"] = .array([.object(["bus": .int(bus), "aux": .string("new")])])
                        guard case .accepted(let intent) = ProjectSessionAudit.parseIntentPolicy(raw) else {
                            Issue.record("New receiver policy rejected"); return
                        }
                        let partial = try ProjectSessionAudit.buildCanonicalRepairPlan(policy: intent, policyValue: .object(raw),
                            names: [], capture: capture, request: retained.request, snapshotCurrent: true,
                            options: .init(allowCreateAux: allowed))
                        let blocked = try #require(sharedJSONObject(partial.json))
                        let blockedExecutable = try #require(blocked["executable"] as? Bool)
                        #expect(!blockedExecutable)
                        let plan = try ProjectSessionAudit.buildCanonicalRepairPlan(policy: intent, policyValue: .object(raw),
                            names: [], capture: all, request: request, snapshotCurrent: true,
                            options: .init(allowCreateAux: allowed))
                        let preview = try #require(sharedJSONObject(plan.json))
                        let eligible = allowed && bus == 3
                        let previewExecutable = try #require(preview["executable"] as? Bool)
                        #expect(eligible ? previewExecutable : !previewExecutable)
                        #expect(await cache.retainRepairPlan(plan, snapshotID: all.captureID))
                        let approval = await ApprovedSessionRepair.retained(id: plan.id, digest: plan.digest,
                            key: "repair-allocation", cache: cache, registry: registry, journal: SagaJournal())
                        #expect(eligible ? (approval != nil) : !(approval != nil))
                        if eligible {
                            let steps = try #require(preview["steps"] as? [[String: Any]])
                            #expect(steps.compactMap { $0["kind"] as? String } == ["create_aux_by_output"])
                            #expect((preview["new_object_inventory"] as? [[String: Any]])?.count == 1)
                            let sourceName = try #require(capture.tracks.first?.name)
                            for goal in [sourceName, sourceName + " changed"] {
                                let combined = try ProjectSessionAudit.buildCanonicalRepairPlan(policy: intent,
                                    policyValue: .object(raw), names: [.init(target: "source", name: goal)],
                                    capture: all, request: request, snapshotCurrent: true,
                                    options: .init(allowCreateAux: true))
                                let report = try #require(sharedJSONObject(combined.json))
                                let reportExecutable = try #require(report["executable"] as? Bool)
                                #expect(reportExecutable)
                                if goal != sourceName {
                                    let combinedSteps = try #require(report["steps"] as? [[String: Any]])
                                    #expect(combinedSteps.compactMap { $0["kind"] as? String } == ["name", "create_aux_by_output"])
                                    #expect(combinedSteps.last?["dependencies"] as? [String] == ["name_source"])
                                } else {
                                    #expect(report["unchanged_tasks"] as? [String] == ["name_source"])
                                    #expect((report["steps"] as? [[String: Any]])?.count == 1)
                                }
                            }
                        }
                    }
                    return
                }
                if busArrival {
                    raw["outputs"] = .array([.object(["target": .string("source"), "bus": .int(2)])])
                }
                if busScenario == "mixed_input" || (busReplacement && replacementScenario == "mixed_input") {
                    raw["inputs"] = .array([.object(["target": .string("source"), "bus": .int(2)])])
                }
                guard case .accepted(let policy) = ProjectSessionAudit.parseIntentPolicy(raw) else {
                    Issue.record("The explicit typed physical output must parse"); return
                }
                if let busDeparture, !executingBusDeparture {
                    let names: [ProjectSessionAudit.ApprovedName] = busScenario == "mixed_name" || (busReplacement && replacementScenario == "mixed_name")
                        ? [.init(target: "source", name: "Selected Canonical")] : []
                    let plan = try ProjectSessionAudit.buildCanonicalRepairPlan(policy: policy, policyValue: .object(raw),
                        names: names, capture: capture, request: retained.request, snapshotCurrent: true)
                    let preview = try #require(sharedJSONObject(plan.json))
                    let executable = try #require(preview["executable"] as? Bool)
                    let supported = busArrival ? ["stereo", "physical_before", "physical_input", "replacement"].contains(busScenario)
                        : ["physical", "stereo", "physical_input"].contains(busDeparture)
                    if supported { #expect(executable) } else { #expect(!executable) }
                    let verifiable = ApprovedSessionRepair.canVerifyCapturedGoals(policy: policy,
                        policyValue: .object(raw), names: names, source: capture, request: retained.request)
                    if supported { #expect(verifiable) } else { #expect(!verifiable) }
                    #expect(await cache.retainRepairPlan(plan, snapshotID: id))
                    let approval = await ApprovedSessionRepair.retained(id: plan.id, digest: plan.digest,
                        key: "bus-departure-preview-" + busDeparture, cache: cache, registry: registry, journal: SagaJournal())
                    if supported {
                        let step = try #require((preview["steps"] as? [[String: Any]])?.first)
                        #expect(step["kind"] as? String == "local_output")
                        if busArrival {
                            #expect((step["before"] as? [String: Any])?["kind"] as? String
                                == (busReplacement ? "bus" : busScenario == "physical_before" ? "physical" : "stereo_output"))
                            if busReplacement { #expect((step["before"] as? [String: Any])?["number"] as? Int == 3) }
                            if busScenario == "physical_before" {
                                #expect((step["before"] as? [String: Any])?["ports"] as? [Int] == [3, 4])
                            }
                            #expect((step["after"] as? [String: Any])?["number"] as? Int == 2)
                        } else {
                            #expect((step["before"] as? [String: Any])?["number"] as? Int == 2)
                        }
                        #expect(approval != nil)
                    } else { #expect(approval == nil) }
                    #expect(f.routingDestinationPresses == 0 && f.routingNameWrites.isEmpty)
                    return
                }
                if noOutput && ["mixed_name", "physical_before", "return_physical"].contains(mode) {
                    let rejectedNames: [ProjectSessionAudit.ApprovedName] = mode == "mixed_name"
                        ? [.init(target: "source", name: "Selected Canonical")] : []
                    let blocked = try ProjectSessionAudit.buildCanonicalRepairPlan(policy: policy,
                        policyValue: .object(raw), names: rejectedNames, capture: capture,
                        request: retained.request, snapshotCurrent: true)
                    let preview = try #require(sharedJSONObject(blocked.json))
                    let executable = try #require(preview["executable"] as? Bool)
                    #expect(!executable)
                    #expect(!ApprovedSessionRepair.canVerifyCapturedGoals(policy: policy, policyValue: .object(raw),
                        names: rejectedNames, source: capture, request: retained.request))
                    #expect(await cache.retainRepairPlan(blocked, snapshotID: id))
                    #expect(await ApprovedSessionRepair.retained(id: blocked.id, digest: blocked.digest,
                        key: "blocked-no-output-" + mode, cache: cache, registry: registry, journal: SagaJournal()) == nil)
                    #expect(f.routingDestinationPresses == 0 && f.routingNameWrites.isEmpty)
                    return
                }
                if mode == "mixed_input" {
                    #expect(ApprovedSessionRepair.canVerifyCapturedGoals(policy: policy, policyValue: .object(raw),
                        names: [], source: capture, request: retained.request),
                        "Reach a genuinely supported output before adding the unavailable input task")
                    var mixed = raw
                    mixed["inputs"] = .array([.object(["target": .string("source"), "bus": .int(2)])])
                    guard case .accepted(let mixedPolicy) = ProjectSessionAudit.parseIntentPolicy(mixed) else {
                        Issue.record("The explicit mixed policy must parse"); return
                    }
                    let blocked = try ProjectSessionAudit.buildCanonicalRepairPlan(policy: mixedPolicy,
                        policyValue: .object(mixed), names: [], capture: capture,
                        request: retained.request, snapshotCurrent: true)
                    let preview = try #require(sharedJSONObject(blocked.json))
                    let executable = try #require(preview["executable"] as? Bool)
                    #expect(!executable)
                    let steps = try #require(preview["steps"] as? [[String: Any]])
                    #expect(steps.contains { $0["kind"] as? String == "input_assignment" })
                    #expect(!ApprovedSessionRepair.canVerifyCapturedGoals(policy: mixedPolicy,
                        policyValue: .object(mixed), names: [], source: capture, request: retained.request))
                    #expect(await cache.retainRepairPlan(blocked, snapshotID: id))
                    let approved = await ApprovedSessionRepair.retained(id: blocked.id, digest: blocked.digest,
                        key: "blocked-mixed-input", cache: cache, registry: registry, journal: SagaJournal())
                    #expect(approved == nil)
                    #expect(f.routingDestinationPresses == 0)
                    return
                }
                let names: [ProjectSessionAudit.ApprovedName] = composed
                    ? [.init(target: "source", name: mode == "coupled_same" ? "Duplicate" : "Selected Canonical")] : []
                let plan: ProjectSessionAudit.CanonicalRepairPlan
                if composed {
                    let dependencies = HandlerDependencies(router: ChannelRouter(), cache: cache, targetRegistry: registry,
                        poller: StatePoller(axChannel: f.channel(), cache: cache, runtime: .init(hasVisibleWindow: { false })),
                        dialogPresent: { false }, supportBundleExporter: nil, mutationGate: LogicMutationGate(),
                        liveTrackNames: { [:] }, projectFileReader: .unavailable, verifiedGate: VerifiedOpGate())
                    let handler = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "plan_session_repair"))
                    let params: [String: Value] = ["snapshot_id": .string(id), "policy": .object(raw),
                        "names": .array(names.map { .object(["target": .string($0.target), "name": .string($0.name)]) })]
                    #expect(LogicProServer.strictParamValidationResult(tool: "logic_project", command: "plan_session_repair", params: params) == nil)
                    let text = sharedToolText(await handler(dependencies, params))
                    let result = try #require(sharedJSONObject(text))
                    plan = .init(id: try #require(result["plan_id"] as? String),
                        digest: try #require(result["digest"] as? String), json: text)
                } else {
                    plan = try ProjectSessionAudit.buildCanonicalRepairPlan(policy: policy, policyValue: .object(raw),
                        names: names, capture: capture, request: retained.request, snapshotCurrent: true)
                }
                let body = try #require(sharedJSONObject(plan.json))
                let executable = try #require(body["executable"] as? Bool)
                if mode == "preview_no_output" {
                    #expect(executable, "The already-checked singleton must support an explicit No Output preview")
                    let steps = try #require(body["steps"] as? [[String: Any]])
                    #expect(steps.count == 1)
                    let step = try #require(steps.first)
                    #expect(step["kind"] as? String == "local_output")
                    #expect(step["target_ref"] as? String == target.rawValue)
                    #expect((step["before"] as? [String: Any])?["kind"] as? String == "stereo_output")
                    #expect((step["after"] as? [String: Any])?["kind"] as? String == "no_output")
                    #expect(ApprovedSessionRepair.canVerifyCapturedGoals(policy: policy, policyValue: .object(raw),
                        names: [], source: capture, request: retained.request))
                    #expect(f.routingDestinationPresses == 0, "No Output preview must not disconnect the source")
                    return
                }
                if ["unread_scalar", "unread_range", "boolean_scalar", "unread_plugin", "unread_plugin_bypass"].contains(mode) {
                    if mode == "unread_scalar" || mode == "boolean_scalar" { #expect(capture.channelStrips[0].pan == nil) }
                    #expect(!executable)
                    #expect(f.routingDestinationPresses == 0)
                    return
                }
                #expect(executable)
                if composed {
                    let combined = try #require(body["steps"] as? [[String: Any]])
                    #expect(combined.count == (mode == "coupled_same" ? 1 : 2))
                    #expect(combined.map { $0["kind"] as? String } == (mode == "coupled_same" ? ["local_output"] : ["name", "local_output"]))
                    #expect(combined.allSatisfy { $0["target_ref"] as? String == target.rawValue })
                    #expect(f.routingDestinationPresses == 0, "Preview never actuates either goal")
                }
                if ["absent_pan", "occupied_peer", "late_peer_send"].contains(mode), body["executable"] as? Bool != true { return }
                let steps = try #require(body["steps"] as? [[String: Any]])
                #expect(steps.count == (composed && mode != "coupled_same" ? 2 : 1) && steps[0]["target_ref"] as? String == target.rawValue)
                    #expect((steps.last?["before"] as? [String: Any])?["kind"] as? String == (busReplacement || (executingBusDeparture && !busArrival) ? "bus" : noOutputReturn ? "no_output" : mode == "stereo" || (busArrival && busScenario == "physical_before") ? "physical" : "stereo_output"))
                #expect((steps.last?["after"] as? [String: Any])?["kind"] as? String == (busArrival ? "bus" : noOutput && !noOutputReturn ? "no_output" : noOutputReturn || mode == "stereo" || mode == "no_op" ? "stereo_output" : "physical"))
                #expect(await cache.retainRepairPlan(plan, snapshotID: id))
                let journal = SagaJournal(), key = "captured-physical-output-" + mode
                let approval = try #require(await ApprovedSessionRepair.retained(id: plan.id, digest: plan.digest,
                    key: key, cache: cache, registry: registry, journal: journal))
                let busPreExecutionReads = f.inputMenuPresses
                if executingBusDeparture, outputMode == "external_peer" {
                    let replacement = f.builder.element(1_973_141)
                    f.builder.setRole(replacement, kAXLayoutItemRole as String)
                    f.builder.setAttribute(replacement, kAXNumberOfCharactersAttribute as String, 0)
                    f.builder.setAttribute(replacement, kAXInsertionPointLineNumberAttribute as String, 0)
                    f.builder.setChildren(replacement, f.builder.makeAXRuntime().children(f.strips[0]))
                    f.routingOtherReplacement = replacement
                    f.builder.setChildren(f.mixer, [replacement, f.strips[1]])
                }
                if prerequisiteFault {
                    let previous = f.routingRead
                    f.routingRead = { element, attribute in
                        previous?(element, attribute)
                        let button = outputMode == "prereq_receiver_document" ? outputs[0] : outputs[1]
                        if !f.routingLateScopeInjected, CFEqual(element, button), attribute == kAXRoleAttribute as String {
                            f.routingLateScopeInjected = true
                            if outputMode.hasSuffix("document") {
                                f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                            } else {
                                let editor = f.builder.element(1_973_319)
                                f.builder.setRole(editor, kAXTextFieldRole as String)
                                f.builder.setAttribute(editor, kAXValueAttribute as String, "Uncommitted")
                                f.builder.setAttribute(editor, kAXWindowAttribute as String, f.window)
                                f.builder.setChildren(editor, [])
                                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, editor)
                            }
                        }
                        if f.routingLateScopeInjected, attribute == kAXHelpAttribute as String { f.inputForeignScopeHelpReads += 1 }
                    }
                }
                #expect(approval.plan.steps.count == (composed && mode != "coupled_same" ? 2 : 1) && approval.plan.steps.last?.operationID == .mixerSetOutputVerified)
                #expect(approval.plan.steps[0].targetRef == target)
                let router = ChannelRouter()
                if cancelsAfterName {
                    await router.register(SendRemovalSagaResultBoundary(base: f.channel(), journal: journal,
                        mode: "cancel", operation: "track.rename", idempotencyKey: key,
                        afterForward: {
                            guard f.routingNameWrites.count == 1 else { return }
                            f.routingLateScopeInjected = true
                            if mode.hasSuffix("_peer") {
                                f.builder.setAttribute(f.builder.element(1_973_121), kAXValueAttribute as String, NSNumber(value: 0.4))
                            } else if mode.hasSuffix("_project") {
                                f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                            } else if mode.hasSuffix("_source") {
                                let replacement = f.builder.element(1_971_409)
                                f.builder.setRole(replacement, kAXLayoutItemRole as String)
                                f.builder.setChildren(replacement, f.builder.makeAXRuntime().children(f.strips[1]))
                                f.builder.setChildren(f.mixer, [f.strips[0], replacement])
                            }
                        }, observedResult: { response in
                            f.routingOutputChannelStates.append(sharedJSONObject(response.message)?["state"] as? String ?? "unknown")
                        }))
                } else if uncoupled {
                    await router.register(SelectedOutputSagaResultBoundary(f.channel(), shouldFail: compensatesBoth,
                        observedName: { response in
                            f.routingNameChannelStates.append(sharedJSONObject(response.message)?["state"] as? String ?? "unknown")
                        }))
                } else if mode.hasPrefix("coupled_menu_overlay_census") {
                    await router.register(SelectedOutputSagaResultBoundary(f.channel(), shouldFail: mode.hasSuffix("second_failure"), observed: { response in
                        f.routingOutputChannelStates.append(sharedJSONObject(response.message)?["state"] as? String ?? "unknown")
                    }))
                } else if mode == "coupled_second_failure" || mode == "coupled_menu_overlay_second_failure" {
                    await router.register(SelectedOutputSagaResultBoundary(f.channel()))
                } else if noOutput || executingBusDeparture || terminalCustodyDiagnostic {
                    await router.register(SelectedOutputSagaResultBoundary(f.channel(), shouldFail: false, observed: { response in
                        f.routingOutputChannelStates.append(response.message)
                    }))
                } else { await router.register(f.channel()) }
                let applyDependencies = HandlerDependencies(router: router, cache: cache, targetRegistry: registry,
                    poller: StatePoller(axChannel: f.channel(), cache: cache, runtime: .init(hasVisibleWindow: { false })),
                    dialogPresent: { false }, supportBundleExporter: nil, sagaJournal: journal,
                    mutationGate: LogicMutationGate(), liveTrackNames: { [:] }, projectFileReader: .unavailable, verifiedGate: VerifiedOpGate())
                let applyHandler = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "apply_session_repair"))
                let approvedParams: [String: Value] = ["plan_id": .string(plan.id), "digest": .string(plan.digest),
                    "confirmed": .bool(true), "idempotency_key": .string(key)]
                if composed || noOutput {
                    for (field, value) in [("confirmed", Value.bool(false)), ("digest", Value.string(String(repeating: "0", count: 64)))] {
                        var rejectedParams = approvedParams
                        rejectedParams[field] = value
                        let rejected = try #require(sharedJSONObject(sharedToolText(await applyHandler(applyDependencies, rejectedParams))))
                        #expect(rejected["state"] as? String == "C")
                        #expect(f.routingNameWrites.isEmpty && f.routingDestinationPresses == 0)
                    }
                }
                func run() async -> CallTool.Result {
                    if (noOutput && (mode == "forward" || noOutputReturn)) || mode == "coupled" || mode == "coupled_same" || menuOverlay {
                        return await applyHandler(applyDependencies, approvedParams)
                    }
                    return await SystemDispatcher.handle(command: "saga_execute", params: [:], router: router,
                        cache: cache, targetRegistry: registry, dialogPresent: { false }, sagaJournal: journal,
                        mutationGate: LogicMutationGate(), sagaRefreshAfterWrite: {
                            if composed, f.routingNameWrites.count == 1, f.routingDestinationPresses == 0, !f.routingLateScopeInjected {
                                if mode == "coupled_newer_name" {
                                    f.routingLateScopeInjected = true
                                    f.builder.setAttribute(nameField, kAXDescriptionAttribute as String, "External")
                                    f.builder.setAttribute(f.builder.element(1_965_711), kAXValueAttribute as String, "External")
                                } else if mode == "coupled_late_peer" {
                                    f.routingLateScopeInjected = true
                                    f.builder.setAttribute(f.builder.element(1_973_121), kAXValueAttribute as String, NSNumber(value: 0.4))
                                } else if mode == "coupled_project" {
                                    f.routingLateScopeInjected = true
                                    f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                                }
                            }
                            if ["coupled_cancel", "coupled_retired", "coupled_retired_editor"].contains(mode), f.routingDestinationPresses == 1 {
                                _ = await journal.cancel(idempotencyKey: key)
                            }
                            if mode == "census_foreign", let peer = f.routingOtherReplacement {
                                f.routingLateScopeInjected = true
                                f.routingOtherReplacement = redrawPeer(peer, key: 1_975_200)
                                f.builder.setChildren(f.mixer, [f.routingOtherReplacement!, f.routingReplacement ?? f.strips[1]])
                            }
                            if mode == "post_write_loss" {
                                f.routingLateScopeInjected = true
                                f.builder.setAttribute(f.builder.element(1_973_121), kAXValueAttribute as String, NSNumber(value: 0.4))
                            }
                            if mode == "newer" {
                                f.builder.setAttribute(outputs[1], kAXDescriptionAttribute as String, "Output 5-6")
                            }
                            if changedBusInput, f.routingDestinationPresses == 1 { f.routingLateScopeInjected = true }
                            if inverseCheckmarkChange, f.routingDestinationPresses == 2,
                               !f.routingLateScopeInjected {
                                // Preserve the inverse slot caption while the next
                                // independent Output popup reports a different
                                // checked destination. A scalar State A cannot
                                // publish this as verified compensation.
                                f.routingLateScopeInjected = true
                                f.scrollToChangedOutput = true
                            }
                            if ["cancel", "newer", "ack_only"].contains(mode) { _ = await journal.cancel(idempotencyKey: key) }
                        }, sagaLiveReadback: .unavailable, approvedSessionRepair: approval)
                }
                if lateCheckedReceiverInputChange || lateCheckedOutputChange || lateUnreadablePeerRouting {
                    let gate = LogicMutationGate()
                    let claim = try #require(gate.tryAcquire(operation: "logic_system.saga_execute"))
                    defer { gate.release(claim) }
                    let context = OperationTraceContext(mutationGateAcquired: true,
                        ownsGate: { gate.stillOwns(claim) },
                        deadline: ContinuousClock.now.advanced(by: .seconds(600)))
                    try await OperationTraceContext.$current.withValue(context) {
                        let step = try #require(approval.plan.steps.first)
                        let before = try #require(await approval.readState(step))
                        let forward = try #require(sharedJSONObject(sharedToolText(
                            await approval.performOutput(step, router: router))))
                        #expect(forward["state"] as? String == "A")
                        let after = try #require(await approval.readState(step))
                        #expect(after.value == step.params["destination"])

                        if lateUnreadablePeerRouting {
                            // Preserve every captured scalar, owner and route.
                            // Model the native entry state where a preceding
                            // popup left only an unrelated peer's unchanged
                            // output caption offscreen before the next recheck.
                            f.builder.setAttribute(outputs[3], kAXDescriptionAttribute as String, "Output")
                            f.routingLateScopeInjected = true
                            _ = await journal.cancel(idempotencyKey: key)
                            let inverse = SagaStep(operationID: step.operationID, targetRef: step.targetRef,
                                params: ["destination": before.value], expectedInverse: step.expectedInverse)
                            let retained = try #require(await approval.readState(inverse),
                                "Owned viewport recovery must make the retained inverse readable again")
                            #expect(retained.value == after.value) // test-integrity:live
                            let restored = try #require(sharedJSONObject(sharedToolText(
                                await approval.performOutput(inverse, router: router))))
                            #expect(restored["state"] as? String == "A")
                            let restorationAttempted = try #require(restored["write_attempted"] as? Bool)
                            #expect(restorationAttempted)
                            return
                        }

                        if lateCheckedReceiverInputChange {
                            f.routingLateScopeInjected = true
                            f.builder.setAttribute(busTwo, "AXMenuItemMarkChar", "")
                            f.builder.setAttribute(f.builder.element(1_973_318), "AXMenuItemMarkChar", "✓")
                        } else {
                            // Keep the slot caption and every Bus Input intact,
                            // but make the next Output popup report Bus 3 checked.
                            f.scrollToChangedOutput = true
                        }
                        _ = await journal.cancel(idempotencyKey: key)
                        let inverse = SagaStep(operationID: step.operationID, targetRef: step.targetRef,
                            params: ["destination": before.value], expectedInverse: step.expectedInverse)
                        #expect(await approval.readState(inverse) == nil,
                            lateCheckedReceiverInputChange
                                ? "A changed checked receiver Input must revoke inverse ownership even when its caption is unchanged"
                                : "A changed checked Output must revoke inverse ownership even when its slot caption is unchanged")
                        let restored = try #require(sharedJSONObject(sharedToolText(
                            await approval.performOutput(inverse, router: router))))
                        let restorationAttempted = try #require(restored["write_attempted"] as? Bool)
                        #expect(!restorationAttempted,
                            lateCheckedReceiverInputChange
                                ? "The Bus output inverse must not write after its checked receiver changed"
                                : "The output inverse must not write after its checked Output changed")
                    }
                    return
                }
                let result = try #require(sharedJSONObject(sharedToolText(await run())))
                if terminalCustodyDiagnostic {
                    let message = try #require(f.routingOutputChannelStates.last)
                    let direct = try #require(sharedJSONObject(message))
                    #expect(direct["state"] as? String == "C")
                    #expect(direct["error"] as? String == HonestContract.FailureError.staleTargetReference.rawValue)
                    #expect(direct["popup_menu_state"] as? String == "custody_lost")
                    #expect(direct["recovery_hint"] as? String
                        == "Original popup custody was lost, so automatic cleanup was not authorized. This result is terminal; preserve the observed project state.")
                    let attempted = try #require(direct["write_attempted"] as? Bool)
                    #expect(!attempted && f.routingDestinationPresses == 0)
                    #expect(result["saga_state"] as? String != "completed")
                    return
                }
                if delayedReceiverCensus, delayedReceiverFocusFault != nil {
                    #expect(f.routingDelayedReceiverRedrawInjected,
                        "Reach both exact all-strip redraws before refusing the handoff")
                    #expect(result["saga_state"] as? String != "completed")
                    let verified = try #require(result["verified"] as? Bool)
                    #expect(!verified)
                    #expect(f.routingDestinationPresses == 1,
                        "The refused handoff cannot add an inverse to the already verified forward write")
                    return
                }
                if delayedReceiverCensus, delayedReceiverActionBoundaryFault != nil {
                    #expect(f.routingDelayedReceiverRedrawInjected,
                        "Reach both exact all-strip redraws before refusing the handoff")
                    #expect(f.routingDelayedReceiverActionBoundaryInjected,
                        "Inject only at the handoff's final focus-boundary read")
                    #expect(result["saga_state"] as? String != "completed")
                    let verified = try #require(result["verified"] as? Bool)
                    #expect(!verified)
                    #expect(f.routingDestinationPresses == 1,
                        "Lost scope cannot add an inverse to the already verified forward write")
                    return
                }
                if let fault = delayedReceiverGeometryFault, !fault.hasPrefix("missing_") {
                    #expect(f.routingDelayedReceiverRedrawInjected,
                        "Reach both exact all-strip redraws before refusing the handoff")
                    #expect(result["saga_state"] as? String != "completed")
                    let verified = try #require(result["verified"] as? Bool)
                    #expect(!verified)
                    #expect(f.routingDestinationPresses == 1,
                        "Changed Mixer geometry cannot add an inverse after the forward write")
                    return
                }
                if delayedReceiverCensus, delayedReceiverRecoveryFault != nil {
                    #expect(f.routingDelayedReceiverRecoveryInjected,
                        "Reach the failed receiver read's recovery decision")
                    #expect(result["saga_state"] as? String != "completed")
                    let verified = try #require(result["verified"] as? Bool)
                    #expect(!verified)
                    #expect(f.routingDestinationPresses == 1,
                        "Unqualified recovery cannot add an inverse after the forward write")
                    return
                }
                if executingBusDeparture, outputMode == "external_peer" {
                    #expect(f.routingOtherReplacement != nil && pair.strip.currentIndex(runtime: f.logic()) != nil)
                    #expect(f.routingDestinationPresses == 0 && f.inputMenuPresses == busPreExecutionReads,
                        "An externally replaced peer must refuse before owned observation can establish a new census")
                    #expect(result["saga_state"] as? String != "completed")
                    return
                }
                if outputMode == "popup_source_retired" {
                    #expect(f.routingReplacement != nil && pair.strip.currentIndex(runtime: f.logic()) == nil,
                        "The actual input Cancel must retire the original native source after capture")
                }
                if outputMode == "popup_both_retired" {
                    #expect(f.routingReplacement != nil && f.routingOtherReplacement != nil)
                    #expect(f.routingLateScopeInjected, "The receiver's own Cancel must also retire the current native census")
                    #expect(capture.channelStrips[0].physicalBinding?.currentIndex(runtime: f.logic()) == nil)
                }
                if prerequisiteFault {
                    #expect(f.routingLateScopeInjected, "Reach actual initial source/receiver traversal custody loss")
                    #expect(f.inputForeignScopeHelpReads == 0, "No physical Help may reach the host after native custody is lost")
                    #expect(f.routingDestinationPresses == 0)
                    #expect(result["saga_state"] as? String != "completed")
                    return
                }
                if inverseCheckmarkChange {
                    #expect(f.routingLateScopeInjected,
                        "Reach the post-inverse checked-destination contradiction")
                    #expect(f.routingDestinationPresses == 2,
                        "The contradiction must not add a third output write")
                    #expect(result["saga_state"] as? String == "rollbackUncertain",
                        "Caption-only State A cannot verify a changed popup checkmark: \(result)")
                    let step = try #require((result["steps"] as? [[String: Any]])?.first)
                    let compensation = try #require(step["compensation"] as? [String: Any])
                    #expect(compensation["disposition"] as? String != "verified")
                    return
                }
                if changedBusInput || misleadingReceiver {
                    if changedBusInput { #expect(f.routingLateScopeInjected, "Change the actual input assignment only after the forward write") }
                    #expect(f.routingDestinationPresses == (misleadingReceiver ? 0 : 1),
                        "A contradictory checked input must not permit a Bus inverse or any initial output write")
                    #expect(result["saga_state"] as? String != "completed" && result["saga_state"] as? String != "fullyCompensated")
                    #expect(f.builder.attributeValue(outputs[1], kAXDescriptionAttribute as String) as? String
                        == (misleadingReceiver ? (busReplacement ? "Bus 3" : "Bus 2") : "Output 3-4"))
                    return
                }
                if executingBusDeparture, ["forward", "cancel", "retired"].contains(mode) {
                    let step = try #require((result["steps"] as? [[String: Any]])?.first)
                    let evidence = try #require(step["evidence"] as? [String: Any])
                    if f.measureForwardOutputSampleTime,
                       let verification = evidence["verification"] as? [String: Any],
                       let readback = verification["readback"] as? [String: Any],
                       let sampledAt = readback["sampled_at"] as? String {
                        f.forwardOutputSampledAt = ISO8601DateFormatter.cacheFormatter.date(from: sampledAt)
                    }
                    #expect((evidence["before_state"] as? [String: Any])?["observed"] as? String == (busReplacement ? "bus:3" : busArrival ? "stereo_output" : "bus:2"))
                    if mode == "cancel" {
                        let inverse = try #require(step["compensation"] as? [String: Any])
                        #expect(inverse["disposition"] as? String == "verified")
                        #expect((inverse["readback"] as? [String: Any])?["observed"] as? String == (busReplacement ? "bus:3" : busArrival ? "stereo_output" : "bus:2"))
                    }
                }
                if nativeApplicationFocus {
                    #expect(f.routingNativeApplicationFocusWrites > 0,
                        "Reach application focus at the actual approved return popup, after a valid initial capture")
                    if nativeNoWindow {
                        #expect(f.routingLateScopeInjected, "Reach the actual AXNoValue window response")
                    }
                }
                if nativeForeignApplication || nativeRefusingWindow {
                    #expect(f.routingLateScopeInjected, "Reach foreign focus or unread/absent/foreign window at the actual owned scalar popup")
                    let verified = try #require(result["verified"] as? Bool)
                    #expect(!verified && result["saga_state"] as? String != "completed")
                    #expect(f.routingDestinationPresses == 0)
                    #expect(f.builder.attributeValue(outputs[1], kAXDescriptionAttribute as String) as? String == "No Output")
                    return
                }
                if refusingSampledTrackOwnership {
                    #expect(f.footprintDocumentInjected && f.footprintDocumentRestored,
                        "Reach the initial Track-document sample and keep its contradiction until actual name extraction")
                    #expect(result["saga_state"] as? String != "completed")
                    let verified = try #require(result["verified"] as? Bool)
                    #expect(!verified)
                    #expect(f.routingDestinationPresses == 0,
                        "A restored final scope cannot authorize output from foreign/unknown sampled Track ownership")
                    #expect(f.routingNameWrites == ["Selected Canonical"])
                    return
                }
                if cancelsAfterName {
                    #expect(f.routingOutputChannelStates.first == "A", "Reach the actual verified name channel before cancellation")
                    #expect(f.routingLateScopeInjected)
                    let healthy = mode.hasSuffix("_healthy")
                    #expect(result["saga_state"] as? String == (healthy ? "fullyCompensated" : "rollbackUncertain"))
                    #expect(f.routingDestinationPresses == 0, "A pending cancellation cannot start the output writer")
                    #expect(f.routingNameWrites == (healthy ? ["Selected Canonical", "Duplicate"] : ["Selected Canonical"]))
                    if healthy {
                        #expect(f.builder.attributeValue(f.builder.element(1_965_711), kAXValueAttribute as String) as? String == "Duplicate")
                        guard case .cancelled(_, verified: true)? = await journal.record(for: key) else {
                            Issue.record("The actual journal must retain verified owned compensation"); return
                        }
                    }
                    let writes = f.routingNameWrites
                    let replay = try #require(sharedJSONObject(sharedToolText(await run())))
                    if healthy {
                        #expect(replay["state"] as? String == "C")
                    } else {
                        #expect(replay["state"] as? String == "B")
                        let duplicate = try #require(replay["duplicate"] as? Bool)
                        #expect(duplicate)
                    }
                    #expect(f.routingNameWrites == writes && f.routingDestinationPresses == 0)
                    return
                }
                if mode.hasPrefix("coupled_menu_overlay_census"), ["census", "census_second_failure"].contains(censusMode) {
                    #expect(f.routingOutputChannelStates.first == "A", "Reach the verified real channel before judging the owned-name continuation")
                }
                if mode.hasPrefix("offscreen_peer") {
                    #expect(f.routingLateScopeInjected, "Reach the actual post-write input Cancel before judging recovery")
                    #expect(f.routingDestinationPresses == 1, "An unreadable peer does not authorize a guessed inverse")
                    if mode == "offscreen_peer_intermediate_viewport" {
                        #expect(f.scrollToViewportShifted, "Reach the owned input displacement after the capture")
                        let position = try #require(AXHelpers.getPosition(f.strips[0], runtime: f.logic().ax))
                        #expect(position.x == 0, "Restoration belongs to the first viewport, not the later displacement")
                    }
                    let verified = try #require(result["verified"] as? Bool)
                    if ["offscreen_peer_output_no_slot", "offscreen_peer_input_no_slot"].contains(mode) {
                        #expect(f.scrollToMenuPresses == 0,
                            "Positive slot absence is not unreadable drift and cannot authorize Scroll To")
                        #expect(result["saga_state"] as? String != "completed")
                        #expect(!verified)
                    } else if mode == "offscreen_peer_checked_change" {
                        #expect(f.scrollToChangedOutput)
                        #expect(result["saga_state"] as? String != "completed", "Do not publish the old pre-navigation checkmark")
                        #expect(!verified)
                    } else {
                        #expect(result["saga_state"] as? String == "completed", "The retained peer needs owned re-exposure and fresh final readback")
                        #expect(verified)
                    }
                    return
                }
                if composed {
                    if ["census_scalar", "census_input", "census_send", "census_plugin", "census_header", "census_project"].contains(censusMode) {
                        #expect(f.routingLateScopeInjected, "Reach the actual post-write protected-state change")
                        #expect(result["saga_state"] as? String != "completed")
                        let verified = try #require(result["verified"] as? Bool)
                        #expect(!verified)
                        #expect(f.routingDestinationPresses == 1, "No guessed inverse may follow the changed protected footprint")
                        #expect(f.routingNameWrites == ["Selected Canonical"])
                        return
                    }
                    if f.routingFocusClickFault != nil || newerUncoupled || ["coupled_newer_name", "coupled_late_peer", "coupled_project", "coupled_name_leaf_peer", "coupled_foreign_editor", "coupled_late_editor", "coupled_late_confirm", "coupled_menu_overlay_foreign_rail", "coupled_menu_overlay_missing_header", "coupled_menu_overlay_peer_change", "coupled_menu_overlay_late_editor"].contains(mode)
                        || (menuOverlay && (mode.contains("_post_") || mode.hasSuffix("_restore_ack_only"))) {
                        if f.routingFocusClickFault == nil { #expect(f.routingLateScopeInjected) }
                        #expect(result["saga_state"] as? String != "completed")
                        let verified = try #require(result["verified"] as? Bool)
                        #expect(!verified)
                        #expect(f.routingDestinationPresses == 0)
                        #expect(f.routingNameWrites == (["coupled_name_leaf_peer", "coupled_foreign_editor", "coupled_late_editor", "coupled_menu_overlay_foreign_rail", "coupled_menu_overlay_missing_header", "coupled_menu_overlay_peer_change", "coupled_menu_overlay_late_editor"].contains(mode) ? [] : ["Selected Canonical"]))
                        if mode == "coupled_late_peer" || mode == "coupled_name_leaf_peer" {
                            #expect(f.builder.attributeValue(f.builder.element(1_973_121), kAXValueAttribute as String) as? NSNumber == NSNumber(value: 0.4))
                        }
                        if newerUncoupled {
                            #expect(f.builder.attributeValue(f.builder.element(1_965_711), kAXValueAttribute as String) as? String
                                == (mode.hasSuffix("newer_primary") ? "Duplicate" : mode.hasSuffix("reverted_mirror") ? "Selected Canonical" : "External"))
                            if mode.hasSuffix("newer_primary") {
                                #expect(f.builder.attributeValue(nameField, kAXDescriptionAttribute as String) as? String == "External")
                            }
                        }
                    } else {
                        #expect(result["saga_state"] as? String == (compensatesBoth ? "fullyCompensated" : "completed"), "\(result)")
                        #expect(f.routingDestinationPresses == (compensatesBoth ? 2 : 1))
                        #expect(f.routingNameWrites == (mode == "coupled_same" ? [] : compensatesBoth ? ["Selected Canonical", "Duplicate"] : ["Selected Canonical"]))
                        #expect(f.builder.attributeValue(f.builder.element(1_965_711), kAXValueAttribute as String) as? String == (uncoupled || compensatesBoth || mode == "coupled_same" ? "Duplicate" : "Selected Canonical"))
                        if menuOverlay {
                            let verified = try #require(result["verified"] as? Bool)
                            if compensatesBoth { #expect(!verified) } else { #expect(verified) }
                        }
                    }
                    let presses = f.routingDestinationPresses, writes = f.routingNameWrites
                    let replay = try #require(sharedJSONObject(sharedToolText(await run())))
                    if !["coupled_cancel", "coupled_retired", "coupled_retired_editor"].contains(mode) {
                        let duplicate = try #require(replay["duplicate"] as? Bool)
                        #expect(duplicate)
                    }
                    #expect(f.routingDestinationPresses == presses && f.routingNameWrites == writes)
                    return
                }
                if mode == "census_redraw" {
                    #expect(((result["steps"] as? [[String: Any]])?.first?["result"] as? [String: Any])?["state"] as? String == "A",
                        "Reach the actually verified scalar write before judging the independent aggregate proof")
                }
                if ["late_peer", "late_project", "late_peer_send"].contains(mode) {
                    #expect(f.routingLateScopeInjected, "Reach the protected peer mutation during this source's popup")
                    if mode == "late_peer" { #expect(f.builder.attributeValue(f.window, kAXDocumentAttribute as String) as? String == f.bundle.absoluteString) }
                    #expect(pair.strip.currentIndex(runtime: f.logic()) == (mode == "late_project" ? nil : 1))
                    #expect(f.routingDestinationPresses == 0, "Unchanged source and document alone cannot authorize the changed footprint")
                    #expect(result["saga_state"] as? String != "completed")
                } else if mode == "unoffered_physical" {
                    #expect(f.inputMenuPresses > 1, "The actual source menu must be read before refusing a missing destination")
                    #expect(f.routingDestinationPresses == 0)
                    #expect(result["saga_state"] as? String != "completed")
                } else if mode == "newer" || mode == "ack_only" || mode == "post_write_loss" || (redrawsCensus && mode != "census_redraw") {
                    #expect(f.routingDestinationPresses == 1, "An unverified or newer value cannot authorize compensation")
                    #expect(result["saga_state"] as? String != "completed")
                    if redrawsCensus { #expect(f.routingLateScopeInjected) }
                    if mode == "post_write_loss" {
                        #expect(f.routingLateScopeInjected)
                        let verified = try #require(result["verified"] as? Bool)
                        #expect(!verified, "A scalar State A cannot replace the lost independent whole-footprint proof")
                    }
                } else {
                    #expect(result["saga_state"] as? String == (mode == "cancel" ? "fullyCompensated" : "completed"), "\(result); output responses: \(f.routingOutputChannelStates)")
                    let verified = try #require(result["verified"] as? Bool)
                    if mode == "cancel" { #expect(!verified) } else { #expect(verified) }
                    if mode != "cancel" {
                    let evidence = try #require((result["steps"] as? [[String: Any]])?.last?["evidence"] as? [String: Any])
                        let verification = try #require(evidence["verification"] as? [String: Any])
                        let readback = try #require(verification["readback"] as? [String: Any])
                        #expect(readback["provenance"] as? String == "live_independent")
                        let equal = try #require((verification["comparison"] as? [String: Any])?["equal"] as? Bool)
                        #expect(equal)
                    }
                    #expect(f.routingDestinationPresses == (mode == "cancel" ? 2 : mode == "no_op" ? 0 : 1))
                }
                let expectedOutputLabel = busArrival
                    ? (["cancel", "late_peer", "late_project"].contains(mode) ? (busReplacement ? "Bus 3" : "Stereo Output") : "Bus 2")
                    : Self.finalOutputLabel(mode: mode, busDeparture: executingBusDeparture,
                        noOutput: noOutput, noOutputReturn: noOutputReturn)
                let actualOutputLabel = f.builder.attributeValue(outputs[1], kAXDescriptionAttribute as String) as? String
                let outputLabelMatches = actualOutputLabel == expectedOutputLabel
                #expect(outputLabelMatches,
                    "actual=\(actualOutputLabel ?? "nil"), expected=\(expectedOutputLabel), profile=\(profile), mode=\(mode), composed=\(composed), census=\(redrawsCensus), neutral=\(noOutput), bus=\(executingBusDeparture)")
                if composed {
                    #expect(f.routingNameWrites == ["Selected Canonical"])
                    #expect(f.builder.attributeValue(f.builder.element(1_965_711), kAXValueAttribute as String) as? String == "Selected Canonical")
                }
                #expect(f.builder.attributeValue(outputs[0], kAXDescriptionAttribute as String) as? String == (["stereo", "unassigned_physical", "unoffered_physical"].contains(mode) ? "Stereo Output" : "Output 3-4"))
                if mode == "retired" {
                    #expect(pair.strip.currentIndex(runtime: f.logic()) == nil)
                    #expect(f.routingReplacement != nil && !f.selections.isEmpty, "Renewal must re-observe the original header's actual pair")
                }
                if redrawsCensus {
                    #expect((f.routingReplacement == nil) == survivingSource && f.routingOtherReplacement != nil)
                    #expect(pair.strip.currentIndex(runtime: f.logic()) == (survivingSource && mode != "census_project" ? 1 : nil))
                    #expect(capture.channelStrips[0].physicalBinding?.currentIndex(runtime: f.logic()) == nil)
                    let oldPeerName = try #require(f.builder.makeAXRuntime().children(f.strips[0]).first)
                    let stillContainsOldName = try #require(f.routingOtherReplacement.map {
                        f.builder.makeAXRuntime().children($0).contains { CFEqual($0, oldPeerName) }
                    })
                    #expect(!stillContainsOldName, "The peer's old controls also retire; names/ordinals do not supply the renewed owner")
                }
                let selected = try #require(AXValueExtractors.extractSelectedState(f.headers[0], runtime: f.logic().ax))
                #expect(selected)
                let request = try #require(ApprovedSessionRepair.ApplyRequest.parse([
                    "plan_id": .string(plan.id), "digest": .string(plan.digest), "confirmed": .bool(true),
                    "idempotency_key": .string(key)]))
                let dependencies = HandlerDependencies(router: router, cache: cache, targetRegistry: registry,
                    poller: StatePoller(axChannel: f.channel(), cache: cache, runtime: .init(hasVisibleWindow: { false })),
                    dialogPresent: { false }, supportBundleExporter: nil, sagaJournal: journal,
                    mutationGate: LogicMutationGate(), liveTrackNames: { [:] }, projectFileReader: .unavailable, verifiedGate: VerifiedOpGate())
                let presses = f.routingDestinationPresses
                let replay = try #require(sharedJSONObject(sharedToolText(await ApprovedSessionRepair.apply(request: request, dependencies: dependencies))))
                let duplicate = try #require(replay["duplicate"] as? Bool)
                #expect(duplicate)
                #expect(f.routingDestinationPresses == presses)
    }

    @Test("Association-only acquisition omits unrequested routing classification without replacing observed scalars",
          arguments: ["association_only", "strips", "routing", "default"])
    func registeredAssociationAcquisitionReadsOnlyRequestedRouting(kind: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let f = try Fixture(withViewport: true)
            var routingControls: [AXUIElement] = []
            for index in f.strips.indices {
                let volume = f.builder.element(1_966_100 + index * 10), pan = f.builder.element(1_966_101 + index * 10)
                for (control, description, value, minimum) in [(volume, "Volume", 0.7, 0.0), (pan, "Pan", -0.25, -1.0)] {
                    f.builder.setRole(control, kAXSliderRole as String)
                    f.builder.setAttribute(control, kAXDescriptionAttribute as String, description)
                    f.builder.setAttribute(control, kAXValueAttribute as String, NSNumber(value: value))
                    f.builder.setAttribute(control, kAXMinValueAttribute as String, NSNumber(value: minimum))
                    f.builder.setAttribute(control, kAXMaxValueAttribute as String, NSNumber(value: 1.0))
                    f.builder.setChildren(control, [])
                }
                f.builder.setAttribute(volume, kAXValueDescriptionAttribute as String, "-2.0 dB")
                let output = f.builder.element(1_966_102 + index * 10), input = f.builder.element(1_966_103 + index * 10)
                let send = f.builder.element(1_966_104 + index * 10)
                for (control, description, help) in [
                    (output, "Stereo Output", "Output slot. Choose the channel strip output."),
                    (input, "Bus 1", "Input slot. Choose the channel strip input."),
                    (send, "send button", "Send slot. Choose the channel strip send.")
                ] {
                    f.builder.setButton(control, description: description, help: help, x: 0, y: 0, width: 1, height: 1)
                    f.builder.setChildren(control, [])
                    routingControls.append(control)
                }
                f.builder.setChildren(f.strips[index], f.builder.makeAXRuntime().children(f.strips[index]) + [volume, pan, output, input, send])
            }
            f.routingClassifierControls = routingControls
            f.routingRead = { element, attribute in
                // These exact leaf controls need no Inspector/discovery Help.
                // StripHelpSamples clears its TaskLocal while invoking the native provider.
                if attribute == kAXHelpAttribute as String,
                   f.routingClassifierControls.contains(where: { CFEqual($0, element) }) { f.routingClassifierHelpReads += 1 }
            }
            let cache = StateCache()
            let domains: [String]? = kind == "default" ? nil : kind == "association_only" ? ["associations"] : ["associations", kind]
            let body = try await inspect(f, cache: cache, domains: domains)
            let captureID = try #require(body["snapshot_id"] as? String)
            let retained = try #require(await cache.retainedInspection(id: captureID))
            let strips = retained.capture.channelStrips
            #expect(strips.count == 2 && strips.allSatisfy { $0.physicalBinding != nil && $0.name == "Duplicate" })
            #expect(strips.allSatisfy { $0.levelDB == "-2.0" && $0.pan == -0.25 })
            #expect(await cache.getChannelStrips().allSatisfy { $0.levelDB == "-2.0" && $0.pan == -0.25 })
            #expect(retained.capture.freshPopulation?.selectionAssociations.count == 2)
            #expect(f.selections == [1, 0] && (body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
            if kind == "association_only" {
                #expect(f.routingClassifierHelpReads == 0)
                #expect(strips.allSatisfy { $0.output == nil && $0.input == nil && $0.inputObservation == nil && $0.inputSlotBinding == nil && $0.sendSlots == nil })
                #expect((body["strips"] as? [String: Any])?["coverage"] as? String != "complete")
            } else {
                #expect(f.routingClassifierHelpReads > 0)
                #expect(strips.allSatisfy { $0.output == "Stereo Output" && $0.input == "Bus 1" && $0.inputObservation?.state == .observedSource && $0.sendSlots != nil })
            }
        }
    }

    @Test("Selected routing can corroborate newly readable peer displays without accepting changed known values",
          arguments: ["unchanged", "input", "output", "both", "known_input", "known_output",
                      "no_slot", "selected_input", "name", "whole_project", "later_input",
                      "later_owner", "later_slot", "later_project", "unclassified_output"])
    func selectedRoutingCorroboratesOnlyMonotonePeerObservations(profile: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let f = try Fixture(withViewport: true), b = f.builder
            let outer = b.element(1_291_928)
            b.setRole(outer, kAXGroupRole as String); b.setAttribute(outer, kAXDescriptionAttribute as String, "Mixer")
            b.setRole(f.mixer, kAXLayoutAreaRole as String); b.setAttribute(f.mixer, kAXDescriptionAttribute as String, "Mixer")
            b.setChildren(outer, [f.mixer])
            b.setChildren(f.window, [f.rail, outer, b.element(1_965_720), f.scroll])
            let output = b.element(1_291_920), peerInput = b.element(1_291_921), peerOutput = b.element(1_291_922)
            let root = b.element(1_291_923), parent = b.element(1_291_924), menu = b.element(1_291_925)
            let echo = b.element(1_291_926), leaf = b.element(1_291_927)
            b.setButton(output, description: "Stereo Output", help: "Output slot. Choose the channel strip output.",
                x: 0, y: 0, width: 60, height: 20)
            b.setChildren(output, []); b.setActionNames(output, [kAXPressAction as String])
            b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]) + [output])
            let inputOwner = profile == "selected_input" ? f.strips[1] : f.strips[0]
            b.setButton(peerInput, description: profile == "known_input" ? "Bus 1" : profile == "no_slot" ? "Settings" : "Input",
                help: profile == "known_input" ? "Input slot. Choose the channel strip input." : "",
                x: 0, y: 0, width: 60, height: 20)
            b.setChildren(peerInput, [])
            b.setChildren(inputOwner, b.makeAXRuntime().children(inputOwner) + [peerInput])
            b.setButton(peerOutput, description: profile == "known_output" ? "Bus 1"
                : profile == "unclassified_output" ? "External Destination" : "Output",
                help: "Output slot. Choose the channel strip output.", x: 0, y: 0, width: 60, height: 20)
            b.setChildren(peerOutput, [])
            b.setChildren(f.strips[0], b.makeAXRuntime().children(f.strips[0]) + [peerOutput])
            for node in [root, menu] { b.setRole(node, kAXMenuRole as String) }
            for (node, title) in [(echo, "Stereo Output"), (parent, "Output"), (leaf, "Stereo Output")] {
                b.setRole(node, kAXMenuItemRole as String); b.setAttribute(node, kAXTitleAttribute as String, title)
                b.setChildren(node, [])
            }
            for node in [echo, leaf] { b.setAttribute(node, "AXMenuItemMarkChar", "✓") }
            b.setChildren(menu, [leaf]); b.setChildren(parent, [menu]); b.setChildren(root, [echo, parent])
            b.setActionNames(root, [kAXCancelAction as String])
            f.routingAction = { element, action in
                if CFEqual(element, output), action == kAXPressAction as String {
                    b.setChildren(f.mixer, f.strips + [root]); return true
                }
                if CFEqual(element, root), action == kAXCancelAction as String {
                    f.renewedOutputCancels += 1
                    b.setChildren(f.mixer, f.strips)
                    if !["unchanged", "output", "known_output", "unclassified_output"].contains(profile) {
                        b.setAttribute(peerInput, kAXDescriptionAttribute as String, "Bus 2")
                        b.setAttribute(peerInput, kAXHelpAttribute as String, "Input slot. Choose the channel strip input.")
                    }
                    if ["output", "both", "known_output", "whole_project", "unclassified_output"].contains(profile) {
                        b.setAttribute(peerOutput, kAXDescriptionAttribute as String, "Stereo Output")
                    }
                    if profile == "name" { b.setAttribute(b.element(1_965_710), kAXValueAttribute as String, "External Name") }
                    return true
                }
                Issue.record("Only the held selected-source output popup and its own Cancel are allowed")
                return false
            }
            let metadataReads = MutableBox(0), closing = MutableBox<Int?>(nil)
            f.routingRead = { element, attribute in
                guard profile.hasPrefix("later_"), f.renewedOutputCancels == 1,
                      !f.routingLateScopeInjected, metadataReads.value == 1 else { return }
                // The change comes between the population read after Cancel and the one that corroborates it:
                // the first has read the project file and named the peer in its second pass, looked up the
                // window to close, and the next lookup of the window begins the corroborating one.
                if CFEqual(element, peerInput), attribute == kAXDescriptionAttribute as String { closing.value = 0 }
                guard CFEqual(element, f.app), attribute == kAXWindowsAttribute as String, let lookups = closing.value else { return }
                closing.value = lookups + 1
                guard lookups == 1 else { return }
                f.routingLateScopeInjected = true
                switch profile {
                case "later_input":
                    b.setAttribute(peerInput, kAXDescriptionAttribute as String, "Bus 3")
                case "later_owner":
                    let replacement = b.element(1_291_929)
                    b.setRole(replacement, kAXLayoutItemRole as String)
                    b.setAttribute(replacement, kAXNumberOfCharactersAttribute as String, 0)
                    b.setAttribute(replacement, kAXInsertionPointLineNumberAttribute as String, 0)
                    b.setChildren(replacement, b.makeAXRuntime().children(f.strips[0]))
                    f.routingOtherReplacement = replacement
                    b.setChildren(f.mixer, [replacement, f.strips[1]])
                case "later_slot":
                    let replacement = b.element(1_291_930)
                    b.setButton(replacement, description: "Bus 2", help: "Input slot. Choose the channel strip input.",
                        x: 0, y: 0, width: 60, height: 20)
                    b.setChildren(replacement, [])
                    b.setChildren(f.strips[0], b.makeAXRuntime().children(f.strips[0]).map {
                        CFEqual($0, peerInput) ? replacement : $0
                    })
                case "later_project":
                    b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                default: Issue.record("Unknown late corroboration fault")
                }
            }
            let gate = LogicMutationGate()
            let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
            defer { gate.release(claim) }
            let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
            // A population read looks at the project file once, between its two passes.
            let countingReader = LogicProjectFileReader.Runtime(currentDocumentPath: { nil }, now: Date.init,
                readPlistData: { _ in nil }, mtime: { _ in
                    if f.renewedOutputCancels == 1 { metadataReads.value += 1 }
                    return nil
                }, sleep: { _ in })
            let fresh = try await OperationTraceContext.$current.withValue(context) {
                try await f.channel().readFreshSessionPopulation(request: .init(
                    scope: profile == "whole_project" ? .wholeProject : .selection,
                    domains: [.tracks, .strips, .associations, .routing], allowUINavigation: true),
                    fileReader: countingReader, stoppingWhen: { false })
            }
            #expect(f.renewedOutputCancels == 1, "Reach actual checked routing acquisition and cleanup")
            #expect(f.routingDestinationPresses == 0)
            let positive = ["unchanged", "input", "output", "both"].contains(profile)
            let stable = fresh.stable
            if positive {
                #expect(stable)
                #expect(fresh.checkedOutputs.count == 1)
                #expect(fresh.checkedInputs.isEmpty, "Newly readable peer captions are not checked input edges")
                if profile == "input" || profile == "both" {
                    #expect(fresh.strips?.first?.inputObservation == .init(state: .observedSource, source: "Bus 2"))
                }
                if profile == "output" || profile == "both" { #expect(fresh.strips?.first?.output == "Stereo Output") }
            } else {
                #expect(!stable)
                #expect(fresh.uiEffects.reason == "routing_population_moved")
                #expect(fresh.checkedOutputs.isEmpty)
                if profile.hasPrefix("later_") {
                    #expect(f.routingLateScopeInjected)
                    // A foreign project has no readable file to look at.
                    #expect(metadataReads.value == (profile == "later_project" ? 1 : 2),
                            "The changed state was read by exactly the corroborating population")
                }
            }
        }
    }

    @Test("A complete fresh track population qualifies only its fully observed physical associations",
          arguments: ["complete", "count_gap", "missing_pair", "hidden"])
    func completeFreshPopulationQualifiesAllObservedAssociations(fault: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let f = try Fixture(withViewport: true, fourTracks: true)
            if fault == "missing_pair" { f.thirdRetainsPreviousFocus = true }
            let split = f.builder.element(1_966_000), headerSplit = f.builder.element(1_966_001)
            let legendSplit = f.builder.element(1_966_002), headerScroll = f.builder.element(1_966_003)
            let legend = f.builder.element(1_966_004), hide = f.builder.element(1_966_005)
            let workspace = f.builder.element(1_966_006), content = f.builder.element(1_966_007)
            let vertical = f.builder.element(1_966_008)
            for element in [split, headerSplit, legendSplit] {
                f.builder.setRole(element, kAXSplitGroupRole as String)
            }
            f.builder.setRole(headerScroll, kAXScrollAreaRole as String)
            f.builder.setFrame(headerScroll, x: 0, y: 0, width: 200, height: 200)
            f.builder.setRole(f.rail, kAXGroupRole as String)
            f.builder.setAttribute(f.rail, kAXDescriptionAttribute as String, "Tracks header")
            for (index, header) in f.headers.enumerated() {
                f.builder.setFrame(header, x: 0, y: CGFloat(index * 40), width: 200, height: 40)
            }
            f.builder.setRole(legend, kAXGroupRole as String)
            f.builder.setRole(hide, kAXCheckBoxRole as String)
            f.builder.setAttribute(hide, kAXDescriptionAttribute as String, "Show/Hide Hidden Tracks   H")
            f.builder.setAttribute(hide, kAXValueAttribute as String, NSNumber(value: fault == "hidden" ? 0 : 1))
            f.builder.setAttribute(hide, kAXWindowAttribute as String, f.window)
            f.builder.setChildren(hide, [])
            f.builder.setChildren(legend, [hide])
            f.builder.setRole(workspace, kAXScrollAreaRole as String)
            f.builder.setRole(content, kAXGroupRole as String)
            f.builder.setAttribute(content, kAXDescriptionAttribute as String, "Tracks contents")
            f.builder.setChildren(content, [])
            f.builder.setRole(vertical, kAXScrollBarRole as String)
            f.builder.setAttribute(vertical, kAXOrientationAttribute as String, kAXVerticalOrientationValue as String)
            f.builder.setAttribute(vertical, kAXEnabledAttribute as String, NSNumber(value: false))
            f.builder.setAttribute(vertical, kAXValueAttribute as String, NSNumber(value: 0))
            f.builder.setAttribute(vertical, kAXWindowAttribute as String, f.window)
            f.builder.setChildren(vertical, [])
            f.builder.setChildren(workspace, [content, vertical])
            f.builder.setChildren(headerScroll, [f.rail])
            f.builder.setChildren(headerSplit, [headerScroll, workspace])
            f.builder.setChildren(legendSplit, [legend])
            f.builder.setChildren(split, [legendSplit, headerSplit])
            f.builder.setChildren(f.window, [split, f.mixer, f.builder.element(1_965_720), f.scroll])
            let data = try PropertyListSerialization.data(fromPropertyList: ["NumberOfTracks": fault == "count_gap" ? 5 : 4],
                                                         format: .xml, options: 0)
            let reader = LogicProjectFileReader.Runtime(currentDocumentPath: { nil }, now: Date.init,
                readPlistData: { _ in data }, mtime: { _ in Date(timeIntervalSince1970: 0) }, sleep: { _ in })
            let body = try await inspect(f, fileReader: reader, domains: ["tracks", "associations"])
            let tracks = try #require(body["tracks"] as? [String: Any])
            let associations = try #require(body["associations"] as? [String: Any])
            let pairs = try #require(associations["rows"] as? [[String: Any]])
            if fault == "complete" {
                #expect(tracks["coverage"] as? String == "complete")
                #expect(pairs.count == 4)
                #expect(associations["coverage"] as? String == "complete")
                #expect(associations["reasons"] as? [String] == [])
                let overall = try #require(body["overall"] as? [String: Any])
                let complete = try #require(overall["complete"] as? Bool)
                #expect(complete)
            } else {
                #expect(associations["coverage"] as? String == "partial")
                #expect(associations["reasons"] as? [String] == ["association_population_not_observed"])
                if fault == "missing_pair" {
                    #expect(tracks["coverage"] as? String == "complete")
                    #expect(pairs.count < 4)
                } else {
                    #expect(tracks["coverage"] as? String == "partial")
                    #expect(pairs.count == 4)
                }
            }
            #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        }
    }

    @Test func retainedMixerPairUsesActualCaptureAndExactPhysicalReferenceOnly() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let f = try Fixture()
            let cache = StateCache()
            let registry = TargetRegistry()
            let body = try await inspect(f, cache: cache, registry: registry)
            let id = try #require(body["snapshot_id"] as? String)
            let retained = try #require(await cache.retainedInspection(id: id))
            let pair = try #require(retained.capture.freshPopulation?.selectionAssociations.first)
            let row = try #require(retained.capture.channelStrips.indices.first {
                retained.capture.channelStrips[$0].physicalBinding?.matches(pair.strip) == true
            })
            let ref = try #require(retained.capture.mixerReference(at: row))
            let source = try #require(await registry.resolve(ref)?.physicalMixerStrip)
            let found = try #require(await cache.retainedMixerAssociation(
                reference: ref, source: source, snapshot: await registry.currentSnapshot))
            #expect(found.track.matches(pair.track) && found.strip.matches(source))
            // #291, 2026-12-28: a look at the tracks alone, before or after, does not take the pair away.
            let look = try await inspect(f, cache: cache, registry: registry, domains: ["tracks"])
            let lookID = try #require(look["snapshot_id"] as? String)
            let looked = try #require(await cache.retainedInspection(id: lookID))
            #expect(looked.capture.freshPopulation?.selectionAssociations.count == 0)
            let kept = try #require(await cache.retainedMixerAssociation(reference: ref, source: source,
                snapshot: await registry.currentSnapshot))
            #expect(kept.track.matches(pair.track))
            #expect(await cache.retainedMixerAssociation(reference: .init(rawValue: "mix_unissued"),
                source: source, snapshot: await registry.currentSnapshot) == nil)
            let other = AXMixerStripBinding.Binding(window: source.window, mixer: source.mixer,
                strip: f.builder.element(1_965_999), document: source.document)
            #expect(await cache.retainedMixerAssociation(reference: ref, source: other,
                snapshot: await registry.currentSnapshot) == nil)
            await registry.bumpTopologyGeneration()
            #expect(await cache.retainedMixerAssociation(reference: ref, source: source,
                snapshot: await registry.currentSnapshot) == nil)
        }
    }

    @Test("A No Output after-read renews a surviving source's stale label only through its original header",
          arguments: ["refreshed", "mismatch", "missing_pair", "lost_inverse", "late_document", "changed_header", "late_population",
                      "popup_vertical", "popup_horizontal", "popup_ack_only", "popup_foreign_bar"])
    func noOutputAfterReadRenewsSurvivingOriginalSource(fault: String) async throws {
        let f = try Fixture(), b = f.builder
        defer { try? FileManager.default.removeItem(at: f.bundle) }
        let output = b.element(1_325_001), root = b.element(1_325_002), echo = b.element(1_325_003)
        let leaf = b.element(1_325_004), parent = b.element(1_325_005)
        let submenu = b.element(1_325_006), stereo = b.element(1_325_007)
        let nativeViewport = fault.hasPrefix("popup_")
        let vertical = fault != "popup_horizontal"
        let owner = b.element(1_325_020), controls = b.element(1_325_021), toolbar = b.element(1_325_022)
        let view = b.element(1_325_023), viewRoot = b.element(1_325_024), scrollTo = b.element(1_325_025)
        let viewSubmenu = b.element(1_325_026), viewOutput = b.element(1_325_027), viewAudio = b.element(1_325_028)
        let axis = b.element(1_325_029), thumb = b.element(1_325_030)
        if nativeViewport {
            for node in [owner, controls, toolbar] { b.setRole(node, kAXGroupRole as String) }
            b.setFrame(f.window, x: 0, y: 30, width: 1000, height: 800)
            b.setFrame(owner, x: 0, y: 300, width: 1000, height: 530)
            b.setFrame(f.mixer, x: 0, y: 300, width: 2000, height: 600)
            b.setChildren(toolbar, [view]); b.setChildren(controls, [toolbar]); b.setChildren(owner, [f.mixer, controls])
            b.setChildren(f.window, [f.rail, owner, b.element(1_965_720)])
            for (node, role, title) in [(view, kAXMenuButtonRole, AXLocalePolicy.viewMenuBar.canonical),
                (viewRoot, kAXMenuRole, ""), (scrollTo, kAXMenuItemRole, AXLocalePolicy.mixerScrollToMenuItem.canonical),
                (viewSubmenu, kAXMenuRole, ""), (viewOutput, kAXMenuItemRole, AXLocalePolicy.mixerScrollToOutputsMenuItem.canonical),
                (viewAudio, kAXMenuItemRole, AXLocalePolicy.mixerTypeFilterAudio.canonical)] {
                b.setRole(node, role as String); b.setAttribute(node, kAXTitleAttribute as String, title)
                b.setAttribute(node, kAXEnabledAttribute as String, true); b.setAttribute(node, kAXWindowAttribute as String, f.window)
                b.setActionNames(node, [kAXPressAction as String, kAXCancelAction as String])
            }
            b.setChildren(viewOutput, []); b.setChildren(viewAudio, []); b.setChildren(viewSubmenu, [viewOutput, viewAudio])
            b.setChildren(scrollTo, [viewSubmenu]); b.setChildren(viewRoot, [scrollTo]); b.setChildren(view, [])
            b.setRole(axis, kAXScrollBarRole as String)
            b.setAttribute(axis, kAXOrientationAttribute as String,
                vertical ? kAXVerticalOrientationValue as String : kAXHorizontalOrientationValue as String)
            b.setAttribute(axis, kAXWindowAttribute as String, f.window); b.setAttribute(axis, kAXParentAttribute as String, owner)
            b.setAttribute(axis, kAXValueAttribute as String, NSNumber(value: 0.25))
            b.setAttributeSettable(axis, kAXValueAttribute as String, true)
            b.setFrame(axis, x: vertical ? 983 : 0, y: vertical ? 300 : 813,
                width: vertical ? 17 : 1000, height: vertical ? 530 : 17)
            b.setRole(thumb, kAXValueIndicatorRole as String); b.setAttribute(thumb, kAXWindowAttribute as String, f.window)
            b.setFrame(thumb, x: vertical ? 984 : 75, y: vertical ? 350 : 814,
                width: vertical ? 15 : 700, height: vertical ? 400 : 15)
            b.setChildren(axis, [thumb]); b.setChildren(thumb, [])
            f.routingFocusHit = { _, _ in .success(thumb) }
            f.routingReadResult = { element, attribute in
                if CFEqual(element, axis), attribute == kAXValueAttribute as String {
                    return .success(b.attributeValue(axis, attribute) as? NSNumber)
                }
                return nil
            }
            for (index, strip) in f.strips.enumerated() { b.setFrame(strip, x: CGFloat(index) * 100, y: 350, width: 100, height: 300) }
            f.routingSetter = { element, attribute, value in
                guard CFEqual(element, axis), attribute == kAXValueAttribute as String, let number = value as? NSNumber else { return nil }
                f.scrollWrites.append(number.doubleValue)
                if fault != "popup_ack_only" {
                    b.setAttribute(axis, attribute, number)
                    for (index, strip) in f.strips.enumerated() { b.setFrame(strip, x: CGFloat(index) * 100, y: 350, width: 100, height: 300) }
                }
                return true
            }
        }
        b.setButton(output, description: "Stereo Output", help: "Output slot. Choose the channel strip output.",
                    x: 0, y: 0, width: 60, height: 20)
        b.setChildren(output, []); b.setActionNames(output, [kAXPressAction as String])
        b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]) + [output])
        for menu in [root, submenu] { b.setRole(menu, kAXMenuRole as String) }
        for (item, title) in [(echo, "Stereo Output"), (leaf, "No Output"), (parent, "Output"), (stereo, "Stereo Output")] {
            b.setRole(item, kAXMenuItemRole as String)
            b.setAttribute(item, kAXTitleAttribute as String, title)
            b.setAttribute(item, kAXEnabledAttribute as String, true); b.setChildren(item, [])
        }
        for item in [echo, stereo] { b.setAttribute(item, "AXMenuItemMarkChar", "✓") }
        b.setChildren(submenu, [stereo]); b.setChildren(parent, [submenu]); b.setChildren(root, [echo, leaf, parent])
        f.routingAction = { element, action in
            if nativeViewport {
                if CFEqual(element, view), action == kAXPressAction as String { b.setChildren(view, [viewRoot]); return true }
                if CFEqual(element, viewRoot), action == kAXCancelAction as String { b.setChildren(view, []); return true }
                if (CFEqual(element, viewOutput) || CFEqual(element, viewAudio)), action == kAXPressAction as String {
                    b.setChildren(view, [])
                    b.setAttribute(axis, kAXValueAttribute as String, NSNumber(value: CFEqual(element, viewAudio) ? 0 : 1))
                    for (index, strip) in f.strips.enumerated() {
                        b.setFrame(strip, x: CGFloat(index) * 100 - (vertical ? 0 : 150), y: vertical ? 200 : 350, width: 100, height: 300)
                    }
                    return true
                }
            }
            guard action == kAXPressAction as String else { Issue.record("No cleanup fallback is authorized"); return false }
            if CFEqual(element, output) { b.setChildren(f.mixer, f.strips + [root]); return true }
            guard CFEqual(element, leaf) else { Issue.record("Only the original output and unique destination may be pressed"); return false }
            f.routingDestinationPresses += 1
            b.setChildren(f.mixer, f.strips)
            b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[1])
            if nativeViewport {
                b.setAttribute(axis, kAXValueAttribute as String, NSNumber(value: 0.75))
                for (index, strip) in f.strips.enumerated() {
                    b.setFrame(strip, x: CGFloat(index) * 100 - (vertical ? 0 : 150), y: vertical ? 200 : 350, width: 100, height: 300)
                }
                if fault == "popup_foreign_bar" { b.setAttribute(axis, kAXParentAttribute as String, controls) }
            }
            // The host committed the change, but this exact surviving slot
            // continues to report its old label until original-header acquisition.
            if fault == "changed_header" {
                let replacement = b.element(1_325_008)
                b.setRole(replacement, kAXLayoutItemRole as String); b.setChildren(replacement, [])
                b.setChildren(f.rail, [replacement, f.headers[1]])
                f.routingLateScopeInjected = true
            }
            return true
        }
        f.routingSelection = { index in
            guard f.routingDestinationPresses == 1 else { return }
            if fault == "lost_inverse" {
                b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                f.routingLateScopeInjected = true
            } else if index == 0, fault != "mismatch" {
                b.setAttribute(output, kAXDescriptionAttribute as String, "No Output")
                if fault == "late_population" {
                    let added = b.element(1_325_009)
                    b.setRole(added, kAXLayoutItemRole as String); b.setChildren(added, [])
                    b.setChildren(f.mixer, f.strips + [added])
                    f.routingLateScopeInjected = true
                }
            }
        }
        f.routingRead = { element, attribute in
            if fault == "late_document", f.selections.count >= 4,
               CFEqual(element, output), attribute == kAXDescriptionAttribute as String {
                b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                f.routingLateScopeInjected = true
            }
        }
        let result = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "set_output_verified", mutationGate: LogicMutationGate()) {
            let runtime = f.logic()
            guard let observation = AccessibilityChannel.HeldSelectionAssociation(window: f.window, logic: runtime,
                expectedProject: nil, requiresProjectReference: false) else { Issue.record("Original acquisition must start"); return toolTextResult(.error("fixture")) }
            let pairs = await observation.observe(referenceIsCurrent: { true }, stoppingWhen: { false }, allHeldHeaders: true)
            guard let pair = pairs.first(where: { CFEqual($0.track.header, f.headers[0]) }), observation.effects.restoration == "restored"
            else { Issue.record("Original source requires its actual restored header association"); return toolTextResult(.error("fixture")) }
            if nativeViewport {
                guard let geometry = observation.observedMixerViewportGeometry(),
                      (vertical ? geometry.vertical : geometry.horizontal)?.value == 0.25 else {
                    Issue.record("Reach the actual observed original native axis before the popup"); return toolTextResult(.error("fixture"))
                }
            }
            b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, nativeViewport ? f.strips[1] : f.window)
            return await AXMixerStripBinding.$current.withValue(pair.strip) {
                await AXMixerStripBinding.$outputAssociation.withValue(fault == "missing_pair" ? nil : pair) {
                    toolTextResult(await AccessibilityChannel.setOutputVerified(params: ["index": "1", "destination": "no_output", "expected_current": "stereo_output"],
                        runtime: runtime, timing: .immediate))
                }
            }
        }
        let body = try #require(sharedJSONObject(sharedToolText(result)))
        let succeeds = ["refreshed", "popup_vertical", "popup_horizontal"].contains(fault)
        #expect(body["state"] as? String == (succeeds ? "A" : "B"), "Actual writer receipt: \(body)")
        let attempted = try #require(body["write_attempted"] as? Bool); #expect(attempted)
        #expect(f.routingDestinationPresses == 1, "After-read acquisition must never retry the setter")
        if succeeds {
            #expect(body["after"] as? [String: String] == ["kind": "no_output"])
            #expect(f.selections == [1, 0, 1, 0])
            let reread = try #require(body["reference_reread_required"] as? Bool); #expect(reread)
        }
        if nativeViewport {
            let effects = try #require(body["ui_effects"] as? [String: Any])
            #expect(effects["restoration"] as? String == (succeeds ? "restored" : "not_restored"))
            if succeeds {
                #expect((b.attributeValue(axis, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.25)
                #expect(f.strips.enumerated().allSatisfy { index, strip in
                    AXHelpers.getPosition(strip, runtime: b.makeAXRuntime()) == CGPoint(x: CGFloat(index) * 100, y: 350)
                })
                #expect(f.scrollWrites == [0.25], "Reach the actual native inverse, not an acknowledged position echo")
            }
            if fault == "popup_foreign_bar" { #expect(f.scrollWrites.isEmpty, "Lost native control custody prohibits cleanup") }
            if fault == "popup_ack_only" { #expect(f.scrollWrites == [0.25], "Reach the acknowledged but ineffective inverse") }
        }
        if ["lost_inverse", "late_document", "changed_header", "late_population"].contains(fault) { #expect(f.routingLateScopeInjected) }
    }

    @Test(arguments: ["paired", "missing_pair", "replaced_header", "foreign_project", "foreign_focus", "deciding_read", "partial_restore", "track_ref", "track_ref_missing_pair", "track_ref_replaced_strip", "rail", "rail_editor", "rail_missing_relationship", "rail_unselected_header"])
    func outputReadbackRenewsRetiredSourceOnlyThroughOriginalCapturedHeader(condition: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let f = try Fixture()
            if condition.hasPrefix("track_ref") {
                f.builder.setAttribute(f.headers[0], kAXTitleAttribute as String, "Original")
                f.builder.setAttribute(f.headers[1], kAXTitleAttribute as String, "Other")
            }
            let captureNow = ContinuousClock.now
            let cache = StateCache(sessionCaptureNow: {
                f.expireRetainedCapture ? captureNow.advanced(by: StateCache.sessionCaptureLifetime) : captureNow
            }), registry = TargetRegistry()
            let output = f.builder.element(1_965_950), replacement = f.builder.element(1_965_951)
            let newOutput = f.builder.element(1_965_952), root = f.builder.element(1_965_953)
            let parent = f.builder.element(1_965_954), submenu = f.builder.element(1_965_955)
            let leaf = f.builder.element(1_965_956)
            let decoyOutput = f.builder.element(1_965_959)
            for (button, label) in [(output, "Stereo Output"), (newOutput, "Output 3-4"), (decoyOutput, "Stereo Output")] {
                f.builder.setButton(button, description: label, help: "Output slot. Choose the channel strip output.",
                    x: 0, y: 0, width: 1, height: 1)
                f.builder.setChildren(button, [])
            }
            f.builder.setChildren(f.strips[1], f.builder.makeAXRuntime().children(f.strips[1]) + [output])
            f.builder.setChildren(f.strips[0], f.builder.makeAXRuntime().children(f.strips[0]) + [decoyOutput])
            f.builder.setRole(replacement, kAXLayoutItemRole as String)
            f.builder.setAttribute(replacement, kAXNumberOfCharactersAttribute as String, 0)
            f.builder.setAttribute(replacement, kAXInsertionPointLineNumberAttribute as String, 0)
            f.builder.setChildren(replacement, [newOutput])
            for menu in [root, submenu] { f.builder.setRole(menu, kAXMenuRole as String) }
            for (item, title) in [(parent, "Output"), (leaf, "Output 3-4")] {
                f.builder.setRole(item, kAXMenuItemRole as String)
                f.builder.setAttribute(item, kAXTitleAttribute as String, title)
                f.builder.setAttribute(item, kAXEnabledAttribute as String, true)
            }
            f.builder.setChildren(leaf, []); f.builder.setChildren(submenu, [leaf])
            f.builder.setChildren(parent, [submenu]); f.builder.setChildren(root, [f.builder.routingMenuLeaf(1_973_990, "No Output"), parent])
            if condition.hasPrefix("rail") {
                f.routingRead = { element, attribute in
                    guard f.routingReplacement != nil else { return }
                    if CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String {
                        f.builder.setAttribute(f.app, attribute, f.rail)
                    }
                    if CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String {
                        let selectedOther = AXValueExtractors.extractSelectedState(f.headers[1], runtime: f.builder.makeAXRuntime()) == true
                        f.builder.setAttribute(f.mixer, attribute, [selectedOther ? f.strips[0] : replacement])
                    }
                }
                f.routingReadResult = { element, attribute in
                    guard f.routingReplacement != nil else { return nil }
                    if CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String,
                       condition == "rail_missing_relationship" {
                        return .failure(.init(raw: AXError.noValue.rawValue))
                    }
                    if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                        kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute].map({ $0 as String }).contains(attribute) {
                        return .failure(.init(raw: AXError.noValue.rawValue))
                    }
                    return nil
                }
            }
            if condition == "deciding_read" {
                f.routingRead = { element, attribute in
                    if f.selections.count == 4, CFEqual(element, newOutput), attribute == kAXDescriptionAttribute as String {
                        f.routingLateScopeInjected = true
                        f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                    }
                }
            } else if condition == "partial_restore" {
                f.routingSelection = { _ in
                    if f.selections.count == 3 {
                        f.routingLateScopeInjected = true
                        f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                    }
                }
            }
            f.routingAction = { element, action in
                guard action == kAXPressAction as String else { Issue.record("unexpected routing action"); return false }
                if CFEqual(element, output) { f.builder.setChildren(f.mixer, f.strips + [root]); return true }
                if CFEqual(element, decoyOutput) {
                    f.routingWrongSourcePressed = true
                    f.builder.setChildren(f.mixer, f.strips + [root]); return true
                }
                if CFEqual(element, leaf) {
                    f.routingDestinationPresses += 1
                    if f.routingWrongSourcePressed {
                        f.builder.setAttribute(decoyOutput, kAXDescriptionAttribute as String, "Output 3-4")
                        f.builder.setChildren(f.mixer, f.strips)
                        return true
                    }
                    f.builder.removeAttribute(f.mixer, kAXSelectedChildrenAttribute as String)
                    f.routingReplacement = replacement
                    f.builder.setChildren(f.mixer, [f.strips[0], replacement])
                    f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String,
                        condition.hasPrefix("rail") ? f.rail : replacement)
                    if condition == "rail_editor" { f.builder.setRole(f.rail, kAXTextFieldRole as String) }
                    if condition == "rail_unselected_header" {
                        f.builder.setAttribute(f.headers[0], kAXSelectedAttribute as String, false)
                        f.builder.setAttribute(f.headers[1], kAXSelectedAttribute as String, true)
                    }
                    if condition == "replaced_header" {
                        let foreign = f.builder.element(1_965_957)
                        f.builder.setRole(foreign, kAXLayoutItemRole as String)
                        f.builder.setAttribute(foreign, kAXTitleAttribute as String, "Duplicate")
                        f.builder.setAttribute(foreign, kAXSelectedAttribute as String, true)
                        f.builder.setChildren(foreign, [])
                        f.builder.setChildren(f.rail, [foreign, f.headers[1]])
                    } else if condition == "foreign_project" {
                        f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                    } else if condition == "foreign_focus" {
                        let foreign = f.builder.element(1_965_958)
                        f.builder.setRole(foreign, kAXTextFieldRole as String)
                        f.builder.setAttributeSettable(foreign, kAXValueAttribute as String, true)
                        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, foreign)
                    }
                    return true
                }
                Issue.record("unowned routing action"); return false
            }
            let before = try await inspect(f, cache: cache, registry: registry)
            let id = try #require(before["snapshot_id"] as? String)
            let capture = try #require(await cache.retainedInspection(id: id)).capture
            let sourceRow = try #require(capture.channelStrips.indices.first {
                capture.channelStrips[$0].physicalBinding.map { CFEqual($0.strip, f.strips[1]) } == true
            })
            var target = try #require(capture.mixerReference(at: sourceRow))
            if condition.hasPrefix("track_ref") {
                let tracks = TrackReferenceIssuance.liveInventory(capture.tracks)
                let trackRow = try #require(tracks.indices.first {
                    tracks[$0].physicalBinding.map { CFEqual($0.header, f.headers[0]) } == true
                })
                target = try #require(capture.issued?.byRow[trackRow])
            }
            let project: String
            if case .issued(let issued)? = capture.projectIssuance { project = issued.rawValue }
            else { Issue.record("the actual capture must issue a project reference"); return }
            if condition == "missing_pair" || condition == "track_ref_missing_pair" { f.expireRetainedCapture = true }
            if condition == "track_ref_replaced_strip" {
                f.builder.setChildren(f.mixer, [f.strips[0], replacement])
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, replacement)
            }
            // The output write observes membership on the original strip.
            // After redraw each case supplies its own association evidence.
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
            let router = ChannelRouter(); await router.register(f.channel())
            let gate = LogicMutationGate()
            let dependencies = HandlerDependencies(router: router, cache: cache, targetRegistry: registry,
                poller: StatePoller(axChannel: f.channel(), cache: cache,
                    runtime: .init(hasVisibleWindow: { true }, projectFileReader: .unavailable,
                        keyboardFocus: { .notTextEditing })),
                dialogPresent: { false }, supportBundleExporter: nil, mutationGate: gate,
                liveTrackNames: { condition.hasPrefix("track_ref") ? [0: "Original", 1: "Other"] : [0: "Duplicate", 1: "Duplicate"] }, verifiedGate: VerifiedOpGate())
            let handler = try #require(OperationHandlerRegistry.handler(tool: "logic_mixer", command: "set_output_verified"))
            let params: [String: Value] = ["project_ref": .string(project), "target_ref": .string(target.rawValue),
                "destination": .object(["kind": .string("physical"), "ports": .array([.int(3), .int(4)])]),
                "expected_current": .object(["kind": .string("stereo_output")])]
            let result = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "set_output_verified",
                commandParams: params, mutationGate: gate) { await handler(dependencies, params) }
            let body = try #require(sharedJSONObject(sharedToolText(result)))
            #expect(!f.routingWrongSourcePressed, "An Arrange ordinal must never choose an unrelated physical Mixer strip")
            if condition == "track_ref_missing_pair" || condition == "track_ref_replaced_strip" {
                #expect(body["state"] as? String == "C")
                let wrote = try #require(body["write_attempted"] as? Bool)
                #expect(!wrote && f.routingDestinationPresses == 0)
                #expect(f.selections == [1, 0])
                return
            }
            let succeeds = condition == "paired" || condition == "track_ref" || condition == "rail"
            #expect(body["state"] as? String == (succeeds ? "A" : "B"), "Actual response: \(sharedToolText(result))")
            let verified = try #require(body["verified"] as? Bool)
            if succeeds {
                #expect(verified)
                let reread = try #require(body["reference_reread_required"] as? Bool)
                #expect(reread)
                #expect(body["source_renewal"] as? String == (condition == "rail"
                    ? "held_exclusive_selection_selected_child" : "held_exclusive_selection_focus"))
            } else { #expect(!verified) }
            #expect(f.routingReplacement != nil)
            let expectedSelections = condition == "partial_restore" ? [1, 0, 1]
                : ((succeeds || condition == "deciding_read") ? [1, 0, 1, 0] : [1, 0])
            #expect(f.selections == expectedSelections)
            if condition == "deciding_read" || condition == "partial_restore" { #expect(f.routingLateScopeInjected) }
            if condition == "partial_restore" {
                let effects = try #require(body["ui_effects"] as? [String: Any])
                #expect(effects["restoration"] as? String == "not_restored")
                let attempted = try #require(effects["attempted"] as? [String])
                #expect(attempted.contains("track_selection"))
            }
            #expect(f.routingDestinationPresses == 1)
            let refused = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "set_output_verified",
                commandParams: params, mutationGate: gate) { await handler(dependencies, params) }
            let refusal = try #require(sharedJSONObject(sharedToolText(refused)))
            #expect(refusal["state"] as? String == "C")
            let wrote = try #require(refusal["write_attempted"] as? Bool)
            #expect(!wrote && f.routingDestinationPresses == 1)
        }
    }

    @Test func occupiedSingleSendRenewsRetiredSourceThroughItsCapturedHeader() async throws {
        try await assertOccupiedSingleSendRenewal()
    }

    @Test func occupiedExistingBusSendRenewsOnlyItsCapturedSingleSlot() async throws {
        try await assertOccupiedSingleSendRenewal(existingBus: true)
    }

    @Test func occupiedExistingBusSendRefusesExpiredOriginalPairBeforeAnyLeaf() async throws {
        try await assertOccupiedSingleSendRenewal("expired_pair", existingBus: true)
    }

    @Test func registeredSendBypassReadsCapabilityAndChangesOnlyItsExactCheckbox() async throws {
        try await assertOccupiedSingleSendRenewal(emptyModeMenu: true, bypassMode: "roundtrip")
    }
}
