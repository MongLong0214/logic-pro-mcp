@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

extension Issue965HeldSelectionAssociationTests {
    func assertCapturedInputIntent(capture: SessionPopulationObservation.Capture, graph: RoutingGraph,
                                          originalHeader: AXUIElement, number: Int, inputGoal: Int) throws {
        guard case .issued(let project)? = capture.projectIssuance else {
            Issue.record("The actual capture must issue its project reference"); return
        }
        let tracks = capture.tracks.filter { $0.physicalBinding.map { CFEqual($0.header, originalHeader) } == true }
        #expect(tracks.count == 1)
        let track = try #require(tracks.first)
        let reference = try #require(capture.issued?.byTrackIndex[track.id])
        let raw: [String: Value] = ["schema": .string(ProjectSessionAudit.intentPolicySchema),
            "project_ref": .string(project.rawValue),
            "targets": .array([.object(["handle": .string("source"), "track_ref": .string(reference.rawValue)])]),
            "inputs": .array([.object(["target": .string("source"), "bus": .int(inputGoal)])])]
        guard case .accepted(let policy) = ProjectSessionAudit.parseIntentPolicy(raw) else {
            Issue.record("The explicit input intent must parse"); return
        }
        let assessment = ProjectSessionAudit.assessIntent(policy: policy, capture: capture, graph: graph)
        let findings = try #require(assessment.inputFindings)
        #expect(findings.count == 1)
        let finding = try #require(findings.first)
        #expect(finding.status == (inputGoal == number ? .compliant : .violation))
        #expect(finding.observed?.objectValue?["kind"] == .string("bus"))
        #expect(finding.observed?.objectValue?["number"] == .int(number))
        #expect(finding.target.trackRef == reference.rawValue)
        let plan = try ProjectSessionAudit.buildCanonicalRepairPlan(policy: policy, policyValue: .object(raw),
            names: [], capture: capture, request: .init(scope: .selection,
                domains: [.tracks, .strips, .associations, .routing], allowUINavigation: true), snapshotCurrent: true)
        let preview = try #require(sharedJSONObject(plan.json))
        let steps = try #require(preview["steps"] as? [[String: Any]])
        let input = try #require(steps.first { $0["kind"] as? String == "input_assignment" })
        #expect((input["before"] as? [String: Any])?["kind"] as? String == "bus")
        #expect((input["before"] as? [String: Any])?["number"] as? Int == number)
        let executable = try #require(preview["executable"] as? Bool)
        #expect(!executable, "A historical checked value is not a retained canonical execution adapter")
    }

    func assertInputBusRenewal(number: Int, condition: String, graph: Bool = false, keep: Bool = false,
                                      readOutputAfterRenewal: Bool = false, inputGoal: Int? = nil) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            try await runInputBusRenewal(number: number, condition: condition, graph: graph, keep: keep,
                readOutputAfterRenewal: readOutputAfterRenewal, inputGoal: inputGoal)
        }
    }

    func runInputBusRenewal(number: Int, condition: String, graph: Bool, keep: Bool,
                                    readOutputAfterRenewal: Bool, inputGoal: Int?) async throws {
        let hasUnrequestedPeer = condition.hasPrefix("cold_rail_input_unrequested_peer")
            || condition == "public_input_unrequested_peer"
        let f = try Fixture(fourTracks: hasUnrequestedPeer), registry = TargetRegistry()
        let coldRailInput = condition.hasPrefix("cold_rail_input_")
        let captureNow = ContinuousClock.now
        let cache = StateCache(sessionCaptureNow: {
            f.expireRetainedCapture ? captureNow.advanced(by: StateCache.sessionCaptureLifetime) : captureNow
        })
        let input = f.builder.element(1_965_960), replacement = f.builder.element(1_965_961)
        let newInput = f.builder.element(1_965_962), root = f.builder.element(1_965_963)
        let echo = f.builder.element(1_965_964), bus = f.builder.element(1_965_965)
        let submenu = f.builder.element(1_965_966), leaf = f.builder.element(1_965_967)
        let decoy = f.builder.element(1_965_968)
        let mixerOwner = f.builder.element(1_965_971)
        let unpairedStrip = f.builder.element(1_965_973), unpairedInput = f.builder.element(1_965_974)
        let unpairedRows = condition == "unpaired_bus" ? [unpairedStrip] : []
        let otherReplacement = f.builder.element(1_965_975)
        let retiresWholeCensus = condition.hasPrefix("whole_census_")
        if condition == "transient_cancel_geometry" {
            f.setInputGeometry(top: 350, renewed: false)
        }
        f.builder.setRole(f.mixer, kAXLayoutAreaRole as String)
        f.builder.setAttribute(f.mixer, kAXDescriptionAttribute as String, "Mixer")
        f.builder.setRole(mixerOwner, kAXGroupRole as String)
        f.builder.setAttribute(mixerOwner, kAXDescriptionAttribute as String, "Mixer")
        f.builder.setChildren(mixerOwner, [f.mixer])
        f.builder.setChildren(f.window, [f.rail, mixerOwner, f.builder.element(1_965_720)])
        for button in [input, newInput, decoy] {
            f.builder.setButton(button, description: "Bus 256", help: "Input slot. Choose the channel strip input source.",
                x: 0, y: 0, width: 1, height: 1)
            f.builder.setChildren(button, [])
            f.builder.setActionNames(button, [kAXPressAction as String])
        }
        // This Bus-renewal fixture deliberately supplies no owned physical-input
        // menu for the sibling. Keep it unknown, rather than advertising the
        // physical-input capability exercised by the separate input-domain suite.
        if graph { f.builder.setAttribute(decoy, kAXDescriptionAttribute as String, "Input unavailable") }
        if !unpairedRows.isEmpty {
            f.builder.setRole(unpairedStrip, kAXLayoutItemRole as String)
            f.builder.setButton(unpairedInput, description: "Bus 1", help: "Input slot. Choose the channel strip input source.",
                x: 0, y: 0, width: 1, height: 1)
            f.builder.setActionNames(unpairedInput, [kAXPressAction as String])
            f.builder.setChildren(unpairedInput, [])
            f.builder.setChildren(unpairedStrip, [unpairedInput])
            f.builder.setChildren(f.mixer, f.strips + unpairedRows)
        }
        f.builder.setChildren(f.strips[1], f.builder.makeAXRuntime().children(f.strips[1]) + [input])
        f.builder.setChildren(f.strips[0], f.builder.makeAXRuntime().children(f.strips[0]) + [decoy])
        if retiresWholeCensus {
            f.builder.setRole(otherReplacement, kAXLayoutItemRole as String)
            f.builder.setAttribute(otherReplacement, kAXNumberOfCharactersAttribute as String, 0)
            f.builder.setAttribute(otherReplacement, kAXInsertionPointLineNumberAttribute as String, 0)
            f.builder.setChildren(otherReplacement, f.builder.makeAXRuntime().children(f.strips[0]))
        }
        f.builder.setRole(replacement, kAXLayoutItemRole as String)
        f.builder.setAttribute(replacement, kAXNumberOfCharactersAttribute as String, 0)
        f.builder.setAttribute(replacement, kAXInsertionPointLineNumberAttribute as String, 0)
        f.builder.setChildren(replacement, graph
            ? f.builder.makeAXRuntime().children(f.strips[1]).filter { !CFEqual($0, input) } + [newInput]
            : [newInput])
        if keep {
            for (strip, id) in [(f.strips[1], 1_967_801), (replacement, 1_967_802)] {
                let label = f.builder.element(id)
                f.builder.setRole(label, kAXStaticTextRole as String)
                f.builder.setAttribute(label, kAXDescriptionAttribute as String, "label")
                f.builder.setAttribute(label, kAXValueAttribute as String, "Aux 7")
                f.builder.setChildren(label, [])
                f.builder.setChildren(strip, f.builder.makeAXRuntime().children(strip) + [label])
            }
        }
        for menu in [root, submenu] { f.builder.setRole(menu, kAXMenuRole as String) }
        f.builder.setActionNames(root, [kAXCancelAction as String])
        for (item, title) in [(echo, "Bus \(number) ← Audio 2"), (bus, "Bus"), (leaf, "Bus \(number) ← Audio 2")] {
            f.builder.setRole(item, kAXMenuItemRole as String)
            f.builder.setAttribute(item, kAXTitleAttribute as String, title)
            f.builder.setChildren(item, [])
        }
        for item in [echo, leaf] { f.builder.setAttribute(item, "AXMenuItemMarkChar", "✓") }
        f.builder.setChildren(submenu, [leaf]); f.builder.setChildren(bus, [submenu])
        f.builder.setChildren(root, [echo, bus])
        f.routingAction = { element, action in
            if CFEqual(element, input), action == kAXPressAction as String {
                f.inputMenuPresses += 1
                if let context = OperationTraceContext.current {
                    f.inputMenuHadOwnedClaim = context.mutationGateAcquired && context.ownsGate()
                }
                f.builder.setChildren(f.mixer, f.strips + unpairedRows + [root])
                return true
            }
            if CFEqual(element, root), action == kAXCancelAction as String {
                f.inputMenuCancels += 1
                if condition.hasPrefix("force_fresh_"), !condition.hasSuffix("retired_source") {
                    f.builder.setChildren(f.mixer, f.strips)
                    if condition == "force_fresh_changed_label" {
                        f.builder.setAttribute(input, kAXDescriptionAttribute as String, "Bus 9")
                    } else if condition == "force_fresh_foreign_project" {
                        f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                    }
                    return true
                }
                if keep, f.inputMenuCancels == 1 {
                    // Capture keeps its original owner; the independent apply read
                    // below performs the real replacement and must renew its own proof.
                    f.builder.setChildren(f.mixer, f.strips)
                    return true
                }
                f.routingReplacement = replacement
                if keep, condition == "renewed_label_changed" {
                    f.routingLateScopeInjected = true
                    f.builder.setAttribute(f.builder.element(1_967_802), kAXValueAttribute as String, "Aux 9")
                }
                if condition == "transient_cancel_geometry" {
                    // Native Cancel briefly reports every new strip 15 points
                    // lower. The existing selection excursion settles them
                    // back to the actual pre-popup viewport, not this transient.
                    f.setInputGeometry(top: 365, renewed: true)
                }
                if retiresWholeCensus { f.routingOtherReplacement = otherReplacement }
                if condition == "retirement_census_lag" {
                    f.inputRetirementCensusLag = true
                    f.inputRetiredSourceReadable = true
                }
                f.builder.setChildren(f.mixer, [f.routingOtherReplacement ?? f.strips[0], replacement]
                    + Array(f.strips.dropFirst(2)) + unpairedRows + (condition == "popup_still_open" ? [root] : []))
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String,
                    condition.hasPrefix("force_fresh_rail_") || coldRailInput ? f.rail
                        : condition == "unselected_pair" ? f.strips[0] : replacement)
                if condition == "retired_original_focus" {
                    f.inputRetiredSourceReadable = true
                    f.setInputGeometry(top: 50, renewed: true)
                    f.builder.setAttributeSettable(replacement, kAXFocusedAttribute as String, true)
                    f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[1])
                    f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [replacement])
                }
                if coldRailInput {
                    f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [replacement])
                }
                if graph, condition == "unselected_pair" {
                    f.builder.setAttribute(f.headers[0], kAXSelectedAttribute as String, false)
                    f.builder.setAttribute(f.headers[1], kAXSelectedAttribute as String, true)
                }
                if condition == "replaced_header" {
                    let foreign = f.builder.element(1_965_969)
                    f.builder.setRole(foreign, kAXLayoutItemRole as String)
                    f.builder.setAttribute(foreign, kAXTitleAttribute as String, "Duplicate")
                    f.builder.setAttribute(foreign, kAXSelectedAttribute as String, true)
                    f.builder.setChildren(foreign, [])
                    f.builder.setChildren(f.rail, [foreign, f.headers[1]])
                } else if condition == "foreign_project" {
                    f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                } else if condition == "foreign_focus" {
                    let foreign = f.builder.element(1_965_970)
                    f.builder.setRole(foreign, kAXTextFieldRole as String)
                    f.builder.setAttributeSettable(foreign, kAXValueAttribute as String, true)
                    f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, foreign)
                }
                return condition != "popup_still_open"
            }
            if CFEqual(element, decoy) { f.routingWrongSourcePressed = true }
            if CFEqual(element, leaf) { f.routingDestinationPresses += 1 }
            Issue.record("The input reader must not press any destination, decoy, or replacement popup")
            return false
        }
        if readOutputAfterRenewal {
            f.installLaterOutputProbe(original: f.strips[1], renewed: replacement)
        }
        if condition == "two_input_retirements" {
            let otherInput = decoy, renewedOtherInput = f.builder.element(1_965_976)
            let finalOther = f.builder.element(1_965_977), finalOtherInput = f.builder.element(1_965_978)
            for control in [otherInput, renewedOtherInput, finalOtherInput] {
                f.builder.setButton(control, description: "Bus 256", help: "Input slot. Choose the channel strip input source.",
                    x: 0, y: 0, width: 1, height: 1)
                f.builder.setChildren(control, []); f.builder.setActionNames(control, [kAXPressAction as String])
            }
            for strip in [otherReplacement, finalOther] {
                f.builder.setRole(strip, kAXLayoutItemRole as String)
                f.builder.setAttribute(strip, kAXNumberOfCharactersAttribute as String, 0)
                f.builder.setAttribute(strip, kAXInsertionPointLineNumberAttribute as String, 0)
            }
            f.routingAction = { element, action in
                if action == kAXPressAction as String, CFEqual(element, otherInput) || CFEqual(element, input) {
                    f.inputMenuPresses += 1
                    f.builder.setChildren(f.mixer, [f.routingOtherReplacement ?? f.strips[0], f.routingReplacement ?? f.strips[1], root])
                    return true
                }
                if CFEqual(element, root), action == kAXCancelAction as String {
                    f.inputMenuCancels += 1
                    if f.inputMenuCancels == 1 {
                        f.builder.setChildren(otherReplacement,
                            f.builder.makeAXRuntime().children(f.strips[0]).filter { !CFEqual($0, otherInput) } + [renewedOtherInput])
                        f.routingOtherReplacement = otherReplacement
                    } else {
                        f.builder.setChildren(finalOther,
                            f.builder.makeAXRuntime().children(otherReplacement).filter { !CFEqual($0, renewedOtherInput) } + [finalOtherInput])
                        f.routingOtherReplacement = finalOther
                        f.routingReplacement = replacement
                    }
                    f.builder.setChildren(f.mixer, [f.routingOtherReplacement ?? f.strips[0], f.routingReplacement ?? f.strips[1]])
                    f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.routingReplacement ?? f.strips[1])
                    return true
                }
                Issue.record("Only the two exact receiver input menus and their Cancel actions are permitted")
                return false
            }
        }
        let firstChallengeRetiresPeer = condition == "cold_rail_input_peer_retired"
            || condition == "cold_rail_input_unrequested_peer_changed"
        if firstChallengeRetiresPeer || condition == "cold_rail_input_unrequested_peer"
            || condition == "public_input_unrequested_peer" {
            f.routingSelection = { index in
                guard f.inputMenuCancels == 1, !f.routingLateScopeInjected else { return }
                if !firstChallengeRetiresPeer, index != 2 { return }
                f.routingLateScopeInjected = true
                // Native cold capture: Cancel retained the original rail focus,
                // then a peer CF retired during the original-header excursion.
                // The checked popup's earlier focus receipt cannot prove this
                // later selection inverse, and lost custody forbids forcing it.
                f.builder.setRole(otherReplacement, kAXLayoutItemRole as String)
                f.builder.setChildren(otherReplacement,
                    f.builder.makeAXRuntime().children(f.strips[hasUnrequestedPeer ? 3 : 0]))
                if hasUnrequestedPeer {
                    f.builder.setChildren(f.mixer, [f.strips[0], replacement, f.strips[2], otherReplacement])
                } else {
                    f.routingOtherReplacement = otherReplacement
                    f.builder.setChildren(f.mixer, [otherReplacement, replacement])
                }
            }
        } else if condition == "partial_restore" {
            f.routingSelection = { _ in
                if f.selections.count == (graph ? 5 : 3) {
                    f.routingLateScopeInjected = true
                    f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                }
            }
        }
        if condition == "retired_original_focus" {
            // Match Logic's reciprocal pre-popup selected-child relationship.
            // Cancel replaces that child but can leave the old strip CF focused.
            f.configureDelayedReceiverMixerGeometry()
            if let geometryOwner = f.routingDelayedMixerOwner {
                f.builder.setRole(geometryOwner, kAXGroupRole as String)
                f.builder.setAttribute(geometryOwner, kAXDescriptionAttribute as String, "Mixer")
                f.builder.setChildren(geometryOwner, [f.mixer])
                f.builder.setChildren(f.window, [f.rail, geometryOwner, f.builder.element(1_965_720)])
            }
            f.selectionKeepsPassiveRailFocus = true
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        }
        f.routingRead = { element, attribute in
            if condition == "transient_cancel_geometry", f.routingReplacement != nil,
               f.selections.count > (graph ? 4 : 2) {
                f.inputTransientGeometrySettled = true
                f.setInputGeometry(top: 350, renewed: true)
            }
            if keep, !f.routingLateScopeInjected, f.routingReplacement != nil,
               CFEqual(element, f.builder.element(1_967_802)), attribute == kAXValueAttribute as String,
               condition == "deciding_read" || condition == "deciding_control_replaced" {
                f.routingLateScopeInjected = true
                if condition == "deciding_read" {
                    f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                } else {
                    let changedInput = f.builder.element(1_965_972)
                    f.builder.setButton(changedInput, description: "Bus 256",
                        help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 1, height: 1)
                    f.builder.setChildren(changedInput, [])
                    f.builder.setChildren(replacement, f.builder.makeAXRuntime().children(replacement).map {
                        CFEqual($0, newInput) ? changedInput : $0
                    })
                }
            }
            if condition == "selected_child", f.routingReplacement != nil,
               CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String {
                let selectedOther = AXValueExtractors.extractSelectedState(f.headers[1], runtime: f.builder.makeAXRuntime()) == true
                f.builder.setAttribute(f.mixer, attribute, [selectedOther ? f.strips[0] : replacement])
            }
            let inputDescription = !keep && f.selections.count == (graph ? 6 : 4) && CFEqual(element, newInput)
                && attribute == kAXDescriptionAttribute as String
            let decidingDescription = inputDescription && f.inputPreviousReadWasDescription
            f.inputPreviousReadWasDescription = inputDescription
            if inputDescription {
                if decidingDescription, condition == "whole_census_late_reorder" {
                    f.routingLateScopeInjected = true
                    f.builder.setChildren(f.mixer, [replacement, otherReplacement])
                }
                if decidingDescription, ["deciding_read", "deciding_control_replaced", "deciding_endpoint_changed"].contains(condition) {
                    f.routingLateScopeInjected = true
                    if condition != "deciding_read" {
                        let changedInput = f.builder.element(1_965_972)
                        f.builder.setButton(changedInput, description: condition == "deciding_endpoint_changed" ? "Bus 2" : "Bus 256",
                            help: "Input slot. Choose the channel strip input source.",
                            x: 0, y: 0, width: 1, height: 1)
                        f.builder.setChildren(changedInput, [])
                        f.builder.setChildren(replacement, [changedInput])
                    } else {
                        f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                    }
                }
            }
        }
        let before = try await inspect(f, cache: cache, registry: registry,
            scope: hasUnrequestedPeer ? "selection" : "whole_project")
        let id = try #require(before["snapshot_id"] as? String,
            "Initial held capture must succeed: \(before)")
        let capture = try #require(await cache.retainedInspection(id: id)).capture
        let row = try #require(capture.channelStrips.indices.first {
            capture.channelStrips[$0].physicalBinding.map { CFEqual($0.strip, f.strips[1]) } == true
        })
        let target = try #require(capture.mixerReference(at: row))
        let source = try #require(capture.channelStrips[row].physicalBinding)
        let pair = try #require(await cache.retainedMixerAssociation(reference: target,
            source: source, snapshot: await registry.currentSnapshot))
        #expect(CFEqual(pair.track.header, f.headers[0]) && CFEqual(pair.strip.strip, f.strips[1]),
            "Only the actual opposite-ordinal own-gesture pair may tether renewal")
        #expect(f.selections == [1, 0])
        if condition.hasPrefix("force_fresh_") {
            let gate = LogicMutationGate()
            let claim = try #require(gate.tryAcquire(operation: "fresh-original-input-read"))
            defer { gate.release(claim) }
            let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
            let suppliedPair: AccessibilityChannel.HeldSelectionAssociation.Pair? = condition == "force_fresh_missing_pair"
                ? nil : condition == "force_fresh_wrong_pair" ? .init(track: pair.track,
                    strip: .init(window: f.window, mixer: f.mixer, strip: f.strips[0], document: f.bundle.absoluteString)) : pair
            let railEntry = condition.hasPrefix("force_fresh_rail_")
            if railEntry {
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
                let previousResult = f.routingReadResult
                f.routingReadResult = { element, attribute in
                    if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                        kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute]
                        .map({ $0 as String }).contains(attribute) {
                        // Native non-editor absence, not an unknown success(nil).
                        return .failure(.init(raw: AXError.noValue.rawValue))
                    }
                    return previousResult?(element, attribute)
                }
                let previousRead = f.routingRead
                f.routingRead = { element, attribute in
                    previousRead?(element, attribute)
                    if CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String,
                       f.inputMenuCancels > 0, f.selections.count > 2, f.selections.last == 0 {
                        // Like the native Tracks entry, returning our original
                        // selected header restores its original rail focus.
                        f.builder.setAttribute(f.app, attribute, f.rail)
                    }
                    if CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String {
                        let originalSelected = AXValueExtractors.extractSelectedState(f.headers[0],
                            runtime: f.builder.makeAXRuntime()) == true
                        f.builder.setAttribute(f.mixer, attribute,
                            [originalSelected ? f.routingReplacement ?? f.strips[1] : f.strips[0]])
                    }
                }
            }
            let (read, permittedInClaim) = try await OperationTraceContext.$current.withValue(context) {
                let focus = AccessibilityChannel.OwnedTrackStackObservationNavigation.ReadFocusScope()
                let proof: AccessibilityChannel.HeldSelectionAssociation?
                if railEntry {
                    proof = try #require(AccessibilityChannel.HeldSelectionAssociation(
                        window: f.window, logic: f.logic(), expectedProject: nil, requiresProjectReference: false,
                        allowsSelectedChildRailEntry: true))
                } else { proof = nil }
                let guardian = AXHelpers.HelpReadGuard(allowHelpReads: true,
                    stop: { proof.map { !focus.permits() && !$0.permitsRead() } ?? false })
                let reading = await AXHelpers.HelpReadGuard.$current.withValue(guardian) {
                    await AXMixerStripBinding.$current.withValue(source) {
                        await AXMixerStripBinding.$outputAssociation.withValue(suppliedPair) {
                            await AccessibilityChannel.getInputBusObservation(runtime: f.logic(), timing: .immediate,
                                observingPopupFocus: { focus.retainRoutingPopupFocus($0) },
                                observingRenewedFocus: { focus.retainAssociation($0) },
                                refreshingOriginalSourceAfterCleanup: true)
                        }
                    }
                }
                if railEntry { #expect(!guardian.stopped, "The old census cannot authorize Help before the fresh observation is retained") }
                return (reading, reading.inputRenewal?.permits(runtime: f.logic()) == true)
            }
            if condition == "force_fresh_retired_source" {
                let body = try #require(sharedJSONObject(read.result.message))
                #expect(body["popup_menu_state"] as? String == "closed")
                #expect(read.renewalEffects?.restoration == "restored")
                #expect(permittedInClaim)
                let slot = try #require(read.inputSlot)
                #expect(CFEqual(slot.owner.strip, replacement))
            }
            if ["force_fresh_missing_pair", "force_fresh_wrong_pair"].contains(condition) {
                let body = try #require(sharedJSONObject(read.result.message))
                #expect(body["state"] as? String == "C")
                #expect(read.assignment == nil && read.inputRenewal == nil)
                #expect(f.inputMenuPresses == 0 && f.inputMenuCancels == 0)
                #expect(f.selections == [1, 0])
                return
            }
            if ["force_fresh_changed_label", "force_fresh_foreign_project"].contains(condition) {
                let body = try #require(sharedJSONObject(read.result.message))
                #expect(body["state"] as? String == "C")
                #expect(read.assignment == nil && read.inputRenewal == nil && !permittedInClaim)
                #expect(f.inputMenuPresses == 1 && f.inputMenuCancels == 1, "Reach the actual post-Cancel change")
                #expect(f.routingDestinationPresses == 0)
                if condition == "force_fresh_foreign_project" { #expect(f.selections == [1, 0]) }
                return
            }
            #expect(read.assignment == .bus(number))
            let renewed = try #require(read.inputRenewal, "Observe the original header before any post-Cancel source Help")
            let survives = condition.hasSuffix("surviving_source")
            #expect(renewed.original.matches(source))
            #expect(renewed.pair.strip.matches(source) == survives)
            #expect(CFEqual(renewed.pair.strip.strip, survives ? source.strip : replacement))
            #expect(renewed.originalTrack.matches(pair.track) && permittedInClaim)
            #expect(!renewed.permits(runtime: f.logic()), "No retained native permission outside its own claim context")
            if survives {
                #expect(f.routingReplacement == nil)
            } else {
                #expect(f.routingReplacement != nil)
            }
            #expect(source.currentIndex(runtime: f.logic()) == (survives ? 1 : nil))
            #expect(f.inputMenuPresses == 1 && f.inputMenuCancels == 1)
            #expect(f.selections == [1, 0, 1, 0], "Actual native header challenges, not a JSON restoration receipt")
            #expect(!f.routingWrongSourcePressed && f.routingDestinationPresses == 0 && f.scrollWrites.isEmpty)
            return
        }
        if graph {
            if coldRailInput {
                f.selectionKeepsPassiveRailFocus = true
                f.builder.setAttributeSettable(f.rail, kAXValueAttribute as String, false)
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
                f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
                f.routingReadResult = { element, attribute in
                    if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                        kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute]
                        .map({ $0 as String }).contains(attribute) {
                        return .failure(.init(raw: AXError.noValue.rawValue))
                    }
                    return nil
                }
            }
            let body = try await inspect(f, navigation: condition != "navigation_disabled", cache: cache,
                registry: registry, domains: keep || coldRailInput ? ["tracks", "strips", "associations", "routing"]
                    : condition == "missing_pair" ? ["routing"] : ["associations", "routing"],
                guardedRenewalFocus: !coldRailInput, scope: coldRailInput ? "selection" : "whole_project")
            let retained = if let id = body["snapshot_id"] as? String {
                await cache.retainedInspection(id: id)?.capture
            } else { nil as SessionPopulationObservation.Capture? }
            let routing = retained.map { SessionPopulationObservation.routingGraph(capture: $0) }
            let edges = routing?.edges.filter { $0.kind == .inputAssignment } ?? []
            if coldRailInput {
                #expect(f.inputMenuPresses == 1 && f.inputMenuCancels == 1)
                #expect(!f.routingWrongSourcePressed && f.routingDestinationPresses == 0 && f.scrollWrites.isEmpty)
                let effects = try #require(body["ui_effects"] as? [String: Any])
                if firstChallengeRetiresPeer {
                    #expect(f.routingLateScopeInjected && f.selections == [1, 0, 1, 0, 1],
                        "Reach the post-Cancel challenge, then refuse another write after its census retires")
                    let peerIsSelected = try #require(f.builder.attributeValue(f.headers[1], kAXSelectedAttribute as String) as? Bool)
                    #expect(peerIsSelected,
                        "The original header was not restored; a matching passive focus alone cannot claim otherwise")
                    let incomplete = try #require(retained)
                    let populationIsStable = try #require(incomplete.freshPopulation?.stable)
                    #expect(!populationIsStable,
                        "The report may retain an incomplete capture, but cannot preserve its earlier live authority")
                    let associations = (body["associations"] as? [String: Any])?["rows"] as? [[String: Any]] ?? []
                    #expect(associations.isEmpty)
                    #expect(effects["restoration"] as? String == "not_restored")
                    #expect(effects["reason"] as? String == "association_restoration_unverified")
                    guard case .issued(let originalProject)? = capture.projectIssuance else {
                        Issue.record("The original prepared capture must issue its project reference"); return
                    }
                    let raw: [String: Value] = ["schema": .string(ProjectSessionAudit.intentPolicySchema),
                        "project_ref": .string(originalProject.rawValue), "targets": .array([]),
                        "presentation": .object(["mixer_visible": .bool(false)])]
                    guard case .accepted(let policy) = ProjectSessionAudit.parseIntentPolicy(raw) else {
                        Issue.record("The explicit visibility intent must parse"); return
                    }
                    let plan = try ProjectSessionAudit.buildCanonicalRepairPlan(policy: policy, policyValue: .object(raw),
                        names: [], capture: incomplete,
                        request: .init(scope: .selection, domains: [.tracks, .strips, .associations, .routing],
                            allowUINavigation: true), snapshotCurrent: true)
                    let preview = try #require(sharedJSONObject(plan.json))
                    let executable = try #require(preview["executable"] as? Bool)
                    let reasons = try #require(preview["reasons"] as? [String])
                    #expect(!executable)
                    #expect(reasons.contains("project_view_binding_unavailable"),
                        "A cache-current snapshot still cannot authorize a repair through its failed acquisition")
                } else {
                    #expect(retained != nil && edges.count == 1)
                    #expect(f.selections == [1, 0, 1, 0, 1, 0])
                    #expect(effects["restoration"] as? String == "restored")
                    let originalIsSelected = try #require(f.builder.attributeValue(f.headers[0], kAXSelectedAttribute as String) as? Bool)
                    #expect(originalIsSelected)
                    if hasUnrequestedPeer {
                        #expect(!f.routingLateScopeInjected,
                            "The selected capture needs its original-header return, not an unrequested second peer excursion")
                    }
                }
                return
            }
            if let inputGoal {
                let fresh = try #require(retained)
                let observedGraph = try #require(routing)
                try assertCapturedInputIntent(capture: fresh, graph: observedGraph,
                    originalHeader: f.headers[0], number: number, inputGoal: inputGoal)
                #expect(f.routingDestinationPresses == 0 && !f.routingWrongSourcePressed)
                return
            }
            if keep {
                let snapshot = try #require(body["snapshot_id"] as? String)
                let project = try #require((body["project"] as? [String: Any])?["project_ref"] as? String)
                let fresh = try #require(retained)
                let originalRow = try #require(fresh.channelStrips.indices.first {
                    fresh.channelStrips[$0].physicalBinding?.matches(source) == true
                })
                let approvedRef = try #require(fresh.mixerReference(at: originalRow))
                #expect(edges.count == 1 && edges.first?.destination == approvedRef.rawValue)
                let gate = LogicMutationGate(), router = ChannelRouter(), journal = SagaJournal()
                let channel = f.channel(); await router.register(channel)
                let dependencies = HandlerDependencies(router: router, cache: cache, targetRegistry: registry,
                    poller: StatePoller(axChannel: channel, cache: cache,
                        runtime: .init(hasVisibleWindow: { true }, projectFileReader: .unavailable,
                            keyboardFocus: { .notTextEditing })),
                    dialogPresent: { false }, supportBundleExporter: nil, sagaJournal: journal,
                    mutationGate: gate, liveTrackNames: { [0: "Duplicate", 1: "Duplicate"] },
                    projectFileReader: .unavailable, verifiedGate: VerifiedOpGate())
                func call(_ command: String, _ params: [String: Value]) async throws -> [String: Any] {
                    let handler = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: command))
                    let execution = LogicProServer.sagaExecutionOwnsLifecycle(tool: "logic_project", command: command)
                    let lifecycle = execution ? ContinuousClock.now.advanced(by: .seconds(
                        LogicProServer.commandDeadlineSeconds(tool: "logic_project", command: command))) : nil
                    let scoped = lifecycle.map { dependencies.withSagaLifecycleDeadline($0) } ?? dependencies
                    let result = await LogicProServer.runWithDeadline(tool: "logic_project", command: command,
                        commandParams: params,
                        outerAbsoluteDeadline: lifecycle.map { LogicProServer.sagaOuterAbsoluteDeadline(lifecycleDeadline: $0) },
                        mutationGate: execution ? nil : gate, externallyManagedMutation: execution) {
                        await FeatureFlags.withAdr002TargetRefForTests(true) {
                            await FeatureFlags.withAdr004MutationSagaForTests(true) { await handler(scoped, params) }
                        }
                    }
                    return try #require(sharedJSONObject(sharedToolText(result)))
                }
                let planned = try await call("plan_session_repair", ["snapshot_id": .string(snapshot),
                    "policy": .object(["schema": .string(ProjectSessionAudit.intentPolicySchema),
                        "project_ref": .string(project), "targets": .array([]),
                        "receivers": .array([.object(["bus": .int(number), "aux": .string("keep")])])])])
                let executable = try #require(planned["executable"] as? Bool)
                #expect(executable, "The actual initial own-control capture must support KEEP: \(planned)")
                guard executable else { return }
                let arguments: [String: Value] = ["plan_id": .string(try #require(planned["plan_id"] as? String)),
                    "digest": .string(try #require(planned["digest"] as? String)), "confirmed": .bool(true),
                    "idempotency_key": .string("keep-renewed-original-header")]
                let result = try await call("apply_session_repair", arguments)
                #expect(f.inputMenuPresses == 2 && f.inputMenuCancels == 2,
                    "Apply must independently reopen and cancel the actual input after capture")
                #expect(source.currentIndex(runtime: f.builder.makeLogicRuntime(appElement: f.app)) == nil,
                    "The originally approved physical object really retired during apply")
                if condition != "paired" {
                    #expect(result["state"] as? String == "C", "A lost original KEEP renewal must refuse: \(result)")
                    let wrote = try #require(result["write_attempted"] as? Bool); #expect(!wrote)
                    #expect(!f.routingWrongSourcePressed && f.routingDestinationPresses == 0 && f.scrollWrites.isEmpty)
                    if ["partial_restore", "deciding_read", "deciding_control_replaced", "renewed_label_changed"].contains(condition) {
                        #expect(f.routingLateScopeInjected, "Reach the actual late original-source boundary")
                    }
                    return
                }
                #expect(result["saga_state"] as? String == "completed", "Actual registered KEEP renewal: \(result)")
                let verified = try #require(result["verified"] as? Bool); #expect(verified)
                let wrote = try #require(result["write_attempted"] as? Bool); #expect(!wrote)
                #expect(result["writes_performed"] as? Int == 0)
                let evidence = try #require(result["goal_evidence"] as? [[String: Any]])
                #expect(evidence.count == 1 && evidence.first?["target_ref"] as? String == approvedRef.rawValue)
                let beforeReplay = f.inputMenuPresses
                let replay = try await call("apply_session_repair", arguments)
                let duplicate = try #require(replay["duplicate"] as? Bool); #expect(duplicate)
                #expect(f.inputMenuPresses == beforeReplay)
                #expect(!f.routingWrongSourcePressed && f.routingDestinationPresses == 0 && f.scrollWrites.isEmpty)
                return
            }
            if condition == "two_input_retirements" {
                #expect(f.inputMenuPresses == 2 && f.inputMenuCancels == 2,
                    "Both registered input acquisitions must actually replace physical owners")
                let fresh = try #require(retained)
                let receiver = try #require(fresh.channelStrips.indices.first {
                    $0 < fresh.channelStrips.count && fresh.channelStrips[$0].physicalBinding.map { CFEqual($0.strip, replacement) } == true
                })
                #expect(edges.count == 1 && edges.first?.source == "bus_\(number)",
                    "Retain the last fresh checked receiver, not an all-or-nothing loss after a second renewal")
                #expect(edges.first?.destination == fresh.mixerReference(at: receiver)?.rawValue)
                #expect(edges.first?.provenance == .axInputMenuCheckmark)
                #expect(!fresh.channelStrips.contains {
                    $0.physicalBinding.map { CFEqual($0.strip, otherReplacement) } == true
                }, "The first checked physical owner really retired again; do not transfer its checked bus to a replacement")
                #expect(!f.routingWrongSourcePressed && f.routingDestinationPresses == 0 && f.scrollWrites.isEmpty)
                let complete = try #require(routing?.complete)
                #expect(!complete)
                return
            }
            if condition == "navigation_disabled" {
                #expect(edges.isEmpty && f.inputMenuPresses == 0 && f.inputMenuCancels == 0)
                #expect(f.selections == [1, 0])
                return
            }
            #expect(f.inputMenuPresses == 1 && f.inputMenuCancels == 1,
                "Registered acquisition must execute Cancel's real physical retirement")
            #expect(source.currentIndex(runtime: f.builder.makeLogicRuntime(appElement: f.app)) == nil)
            if condition != "paired" && condition != "retirement_census_lag" && condition != "unpaired_bus" && condition != "whole_census_retirement" && condition != "transient_cancel_geometry" && condition != "retired_original_focus" {
                #expect(edges.isEmpty, "Lost original authority must not publish a bus input")
                #expect(!f.routingWrongSourcePressed && f.routingDestinationPresses == 0 && f.scrollWrites.isEmpty)
                if ["partial_restore", "deciding_read", "deciding_control_replaced", "whole_census_late_reorder"].contains(condition) {
                    #expect(f.routingLateScopeInjected, "The refusing late boundary must actually execute")
                }
                return
            }
            if condition == "retired_original_focus" {
                #expect(f.inputRetiredSourceReadable)
                #expect((f.builder.attributeValue(f.mixer,
                    kAXSelectedChildrenAttribute as String) as? [AXUIElement])?.count == 1)
            }
            let fresh = try #require(retained,
                "Actual original-header recovery after Cancel retains retired focus: \(body)")
            if condition == "transient_cancel_geometry" {
                #expect(f.inputTransientGeometrySettled, "Reach the actual post-Cancel selection settling")
                #expect(f.scrollWrites.isEmpty, "Already-restored pre-popup geometry needs no scroll inverse")
            }
            if condition == "retirement_census_lag" { #expect(f.inputRetirementCensusLagObserved) }
            let edge = try #require(edges.first,
                "The checked input must survive only through the actual original-header renewal: selections=\(f.selections), report=\(body)")
            #expect(edges.count == 1 && edge.source == "bus_\(number)")
            #expect(edge.destination != target.rawValue, "Never rebind the retired reference")
            #expect(edge.provenance == .axInputMenuCheckmark)
            let receiverRow = try #require(fresh.channelStrips.indices.first {
                fresh.channelStrips[$0].physicalBinding.map { CFEqual($0.strip, replacement) } == true
            })
            #expect(edge.destination == fresh.mixerReference(at: receiverRow)?.rawValue)
            if readOutputAfterRenewal {
                #expect(f.renewedOutputPresses == 1 && f.renewedOutputCancels == 1)
                let output = try #require(routing?.edges.first {
                    $0.kind == .mainOutput && $0.source == edge.destination
                }, "Input renewal must not suppress the source's later checked output")
                #expect(output.destination == "output_stereo" && output.provenance == .axOutputMenuCheckmark)
            }
            if retiresWholeCensus {
                let currentPopulation = try #require(fresh.freshPopulation)
                #expect(!currentPopulation.selectionAssociations.contains { CFEqual($0.strip.strip, f.strips[0]) },
                    "A retired unrelated association must be dropped, never retargeted")
                let otherRow = try #require(fresh.channelStrips.indices.first {
                    fresh.channelStrips[$0].physicalBinding.map { CFEqual($0.strip, otherReplacement) } == true
                })
                let otherRef = try #require(fresh.mixerReference(at: otherRow))
                #expect(await cache.retainedMixerAssociation(reference: otherRef,
                    source: try #require(fresh.channelStrips[otherRow].physicalBinding),
                    snapshot: await registry.currentSnapshot) == nil)
            }
            #expect(f.selections == [1, 0, 1, 0, 1, 0])
            #expect(!f.routingWrongSourcePressed && f.routingDestinationPresses == 0 && f.scrollWrites.isEmpty)
            let currentRouting = try #require(routing)
            #expect(!currentRouting.complete && !currentRouting.nodes.contains { $0.kind == .aux })
            return
        }
        if condition == "unselected_pair" {
            // The retained target is still the exact captured header, but a
            // different track is selected when its input popup is read.
            f.builder.setAttribute(f.headers[0], kAXSelectedAttribute as String, false)
            f.builder.setAttribute(f.headers[1], kAXSelectedAttribute as String, true)
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[0])
        }
        if condition == "missing_pair" { f.expireRetainedCapture = true }
        let gate = LogicMutationGate(), router = ChannelRouter(), channel = f.channel()
        await router.register(channel)
        let dependencies = HandlerDependencies(router: router, cache: cache, targetRegistry: registry,
            poller: StatePoller(axChannel: channel, cache: cache,
                runtime: .init(hasVisibleWindow: { true }, projectFileReader: .unavailable,
                    keyboardFocus: { .notTextEditing })),
            dialogPresent: { false }, supportBundleExporter: nil, mutationGate: gate,
            liveTrackNames: { [0: "Duplicate", 1: "Duplicate"] }, projectFileReader: .unavailable, verifiedGate: VerifiedOpGate())
        let handler = try #require(OperationHandlerRegistry.handler(tool: "logic_mixer", command: "get_input_bus_verified"))
        let params: [String: Value] = ["target_ref": .string(target.rawValue)]
        let result = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "get_input_bus_verified",
            commandParams: params, mutationGate: gate) {
                return await FeatureFlags.withAdr002TargetRefForTests(true) {
                    await handler(dependencies, params)
                }
            }
        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(f.inputMenuPresses == 1 && f.inputMenuCancels == 1, "The owned input popup and its retirement must actually execute")
        #expect(f.routingReplacement != nil)
        #expect(!f.routingWrongSourcePressed && f.routingDestinationPresses == 0 && f.scrollWrites.isEmpty)
        let current = try #require(AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: f.mixer,
            runtime: f.builder.makeAXRuntime()))
        #expect(!current.strips.contains { CFEqual($0, f.strips[1]) }, "The original source is genuinely absent, not renamed in place")
        let succeeded = condition == "paired" || condition == "unselected_pair" || condition == "selected_child"
            || condition == "missing_pair"
            || condition == "public_input_unrequested_peer" || condition == "deciding_control_replaced"
        #expect(body["state"] as? String == (succeeded ? "A" : "C"), "Input renewal response: \(sharedToolText(result))")
        let attempted = try #require(body["write_attempted"] as? Bool)
        #expect(!attempted)
        if succeeded {
            if condition == "deciding_control_replaced" {
                #expect(f.routingLateScopeInjected)
                let children = f.builder.makeAXRuntime().children(replacement)
                #expect(children.count == 1)
                let button = try #require(children.first)
                #expect(CFEqual(button, f.builder.element(1_965_972)))
                #expect(!CFEqual(button, newInput))
            }
            #expect(f.inputMenuHadOwnedClaim, "The real read-only deadline path must hold the existing observation claim")
            let expectedSelections = condition == "missing_pair" ? [1, 0, 1, 0, 1, 0]
                : condition == "unselected_pair" ? [1, 0, 0, 1] : [1, 0, 1, 0]
            #expect(f.selections == expectedSelections)
            let input = try #require(body["current_input"] as? [String: Any])
            #expect(input["kind"] as? String == "bus" && input["number"] as? Int == number,
                "Bus 256 display text cannot assign the checked Bus 1 value")
            let reread = try #require(body["reference_reread_required"] as? Bool)
            #expect(reread)
            #expect(body["source_renewal"] as? String == (condition == "selected_child"
                ? "held_exclusive_selection_selected_child" : "held_exclusive_selection_focus"))
            #expect(body["popup_menu_state"] as? String == "closed")
            if condition == "unselected_pair" {
                let selected = try #require(f.builder.attributeValue(f.headers[1], kAXSelectedAttribute as String) as? Bool)
                #expect(selected)
                let focus: AXUIElement = try #require(AXHelpers.getAttribute(f.app,
                    kAXFocusedUIElementAttribute as String, runtime: f.builder.makeAXRuntime()))
                #expect(CFEqual(focus, f.strips[0]), "Renewal must restore the other originally selected track, not leave its target selected")
            }
            #expect(!gate.isHeldByEntitledHolder())
        } else {
            #expect(body["current_input"] == nil)
            if ["partial_restore", "deciding_read", "deciding_endpoint_changed"].contains(condition) {
                #expect(f.routingLateScopeInjected, "The refusing late boundary must actually be reached")
            } else { #expect(f.selections == [1, 0], "Unavailable original authority must not acquire by duplicate name or ordinal") }
        }
    }

    @Test("An input Saga compensates only its actual Bus change under its original pair",
          arguments: ["completed", "failure", "cancel", "wrong_target", "wrong_track", "wrong_project", "wrong_hash", "missing_hash",
                      "no_observer", "lost_observer", "late_inverse_input", "late_inverse_project",
                      "late_inverse_source", "late_inverse_control", "late_inverse_output",
                      "inverse_boundary_control", "inverse_boundary_sink", "inverse_boundary_peer",
                      "inverse_boundary_final_control", "inverse_boundary_final_sink", "inverse_boundary_final_peer",
                      "inverse_boundary_final_document_1", "inverse_boundary_final_document_4",
                      "retired_track_failure", "retired_track_cancel", "retired_track_changed_input", "retired_track_removed_header",
                      "retired_track_peer_failure", "retired_track_peer_cancel", "checked_inverse_input"])
    func registeredInputSagaOwnsItsActualCompensation(_ outcome: String) async throws {
        try await assertRegisteredInputSaga(outcome)
    }

    @Test("An approved singleton input repair reuses its checked capture, actual writer and journal",
          arguments: ["completed", "different_display", "owned_renewal", "owned_renewal_cancel", "owned_renewal_failure",
                      "cancel", "failure", "wrong_digest", "replaced_control", "foreign_project", "changed_peer", "foreign_focus",
                      "late_proof_document",
                      "dispatch_control", "dispatch_peer", "dispatch_focus", "late_inverse_input", "late_inverse_control",
                      "late_inverse_project", "late_inverse_output", "late_inverse_source", "no_observer", "lost_observer"])
    func canonicalInputRepairExecutesItsExactApprovedGoal(outcome: String) async throws {
        try await assertRegisteredInputSaga(outcome, canonical: true)
    }

    @Test("Canonical input preserves a production-normalized Solo presentation")
    func canonicalInputAcceptsNormalizedSoloPresentation() async throws {
        try await assertRegisteredInputSaga("completed", canonical: true,
            capturedSoloPresentation: true)
    }

    @Test(arguments: ["matching", "matching_different_display", "matching_renewal", "matching_renewal_rail", "matching_preopen_focus", "matching_checkmark", "matching_control",
                      "matching_project", "matching_focus", "matching_peer", "matching_cleanup", "matching_late_proof_document"])
    func matchingCanonicalInputUsesIndependentReadWithoutSetter(outcome: String) async throws {
        try await assertRegisteredInputSaga(outcome, canonical: true)
    }

    @Test("Selected receiver KEEP retains presentation only through the actual original-header input renewal",
          arguments: ["healthy", "no_type", "foreign_focus", "foreign_project"])
    func selectedReceiverKeepCaptureRenewsItsOriginalFocus(fault: String) async throws {
        try await assertRegisteredInputSaga("keep_capture_" + fault, canonical: true)
    }

    @Test func canonicalInputAndApprovedNameRetainOneOrderedPlan() async throws {
        try await assertRegisteredInputSaga("composed_name_preview", canonical: true)
    }

    @Test func matchingInputAndChangedOutputRetainBothApprovedGoals() async throws {
        try await assertRegisteredInputSaga("matching_output_preview", canonical: true)
    }

    @Test(arguments: ["completed", "source_renewal", "peer_renewal", "preflight_renewal", "ack_only", "wrong_digest", "before_control", "before_peer", "before_project",
                      "final_input", "final_output", "cancel"])
    func matchingInputAndChangedOutputExecuteOnlyTheOutputWriter(outcome: String) async throws {
        try await assertRegisteredInputSaga("matching_output_" + outcome, canonical: true)
    }

    @Test(arguments: ["completed", "different_display", "wrong_digest", "foreign_project", "changed_peer",
                      "changed_input", "replaced_control", "foreign_focus", "after_name_input", "external_name",
                      "between_name_input", "cancel", "preflight_renewal"])
    func changedNameDoesNotTurnAnAlreadyMatchingInputIntoASetter(outcome: String) async throws {
        try await assertRegisteredInputSaga("composed_name_matching_input_" + outcome, canonical: true)
    }

    @Test(arguments: ["completed", "wrong_digest", "foreign_project", "changed_peer", "changed_name",
                      "replaced_control", "foreign_focus", "dispatch_control", "dispatch_peer", "dispatch_name",
                      "owned_renewal", "owned_renewal_cancel", "cancel", "failure", "late_inverse_name"])
    func matchingApprovedNameRemainsAnObservedGoalDuringInputChange(outcome: String) async throws {
        try await assertRegisteredInputSaga("retained_name_" + outcome, canonical: true)
    }

    @Test(arguments: ["matching", "matching_different_display", "matching_renewal", "matching_renewal_rail",
                      "matching_preopen_focus", "matching_checkmark", "matching_control", "matching_project",
                      "matching_focus", "matching_peer", "matching_cleanup", "matching_late_proof_document",
                      "matching_name_before", "matching_final_name", "matching_final_checkmark",
                      "matching_between_name_input"])
    func alreadyMatchingNameAndInputAreBothIndependentlyVerified(outcome: String) async throws {
        try await assertRegisteredInputSaga("retained_name_" + outcome, canonical: true)
    }

    @Test(arguments: ["matching_peer_send", "retained_name_matching_peer_send",
                      "retained_name_matching_peer_send_changed", "retained_name_matching_peer_send_unread",
                      "retained_name_peer_send_changed_input", "composed_name_matching_input_peer_send",
                      "matching_output_peer_send", "retained_name_matching_peer_send_source"])
    func zeroWriteMatchingGoalsPreserveAnObservedOccupiedPeerSend(outcome: String) async throws {
        try await assertRegisteredInputSaga(outcome, canonical: true)
    }

    @Test(arguments: ["composed_name_execution", "composed_name_execution_preflight_renewal",
                      "composed_name_execution_wrong_digest", "composed_name_execution_foreign_project",
                      "composed_name_execution_changed_peer", "composed_name_execution_changed_input",
                      "composed_name_execution_replaced_control", "composed_name_execution_cancel",
                      "composed_name_execution_failure", "composed_name_execution_preflight_renewal_cancel",
                      "composed_name_execution_preflight_renewal_failure", "composed_name_execution_preflight_renewal_peer",
                      "composed_name_execution_preflight_renewal_project", "composed_name_execution_preflight_renewal_header",
                      "composed_name_execution_external_name", "composed_name_execution_caption_cancel",
                      "composed_name_execution_caption_peer_cancel", "composed_name_execution_caption_peer_changed_cancel",
                      "composed_name_execution_caption_project_cancel", "composed_name_execution_caption_control_cancel",
                      "composed_name_execution_caption_late_control_cancel", "composed_name_execution_caption_post_read_project_cancel",
                      "composed_name_execution_caption_header_refresh_cancel"])
    func canonicalInputAndApprovedNameExecuteBothActualWriters(outcome: String) async throws {
        try await assertRegisteredInputSaga(outcome, canonical: true)
    }

    @Test func canonicalInputStringsCannotConstructTheApprovedAdapter() {
        let step = SagaStep(operationID: .mixerSetInputBusVerified, targetRef: .init(rawValue: "trk_source"),
            params: ["destination": .object(["kind": .string("bus"), "number": .int(2)]),
                "expected_current": .object(["kind": .string("bus"), "number": .int(1)]), "replace_existing": .bool(true)],
            expectedInverse: .init(operationID: .mixerSetInputBusVerified, valueParameter: "destination"))
        let plain = SagaPlan(steps: [step], idempotencyKey: "input-custody-control")
        #expect(InputBusSagaAdapter(plan: plain) != nil)
        let forged = SagaPlan(steps: [step], idempotencyKey: "input-custody-forgery",
            canonicalPlanID: "plan_supplied", canonicalDigest: String(repeating: "0", count: 64))
        #expect(InputBusSagaAdapter(plan: forged) == nil)
        var unchanged = step.params
        unchanged["destination"] = .object(["kind": .string("bus"), "number": .int(1)])
        let noOp = SagaStep(operationID: step.operationID, targetRef: step.targetRef,
            params: unchanged, expectedInverse: step.expectedInverse)
        #expect(InputBusSagaAdapter(plan: .init(steps: [noOp], idempotencyKey: "generic-input-noop")) == nil)
    }

    func injectForeignInputEditor(_ f: Fixture) {
        let editor = f.builder.element(1_291_498)
        f.builder.setRole(editor, kAXTextFieldRole as String)
        f.builder.setAttribute(editor, kAXValueAttribute as String, "Unrelated editor")
        f.builder.setChildren(editor, [])
        f.builder.setChildren(f.window, f.builder.makeAXRuntime().children(f.window) + [editor])
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, editor)
    }

    func assertCanonicalInputExecution(_ f: Fixture, dependencies: HandlerDependencies,
                                               snapshotID: String, capture: SessionPopulationObservation.Capture,
                                               trackReference: TargetReference, key: String, outcome requestedOutcome: String) async throws {
        let retainedName = requestedOutcome.hasPrefix("retained_name_")
        let outcome = retainedName ? String(requestedOutcome.dropFirst("retained_name_".count)) : requestedOutcome
        let matchingInputWithChangedName = outcome.hasPrefix("composed_name_matching_input")
        try await FeatureFlags.withAdr004MutationSagaForTests(true) {
            guard case .issued(let project)? = capture.projectIssuance else {
                Issue.record("The captured input needs an issued project"); return
            }
            let fresh = try #require(capture.freshPopulation)
            #expect(fresh.stable && fresh.uiEffects.restoration == "restored")
            #expect(capture.channelStrips.count == 2)
            for strip in capture.channelStrips {
                #expect(strip.volumeReadback != nil && strip.panReadback != nil)
                #expect(strip.pluginsSource == "ax")
                let pluginsObserved = try #require(strip.pluginsFullyObserved as Bool?)
                #expect(pluginsObserved)
                let sends = try #require(strip.sendSlots)
                if outcome.contains("peer_send"), sends.contains(where: { $0.state == .occupiedUnknownDestination }) {
                    #expect(sends.filter { $0.state == .occupiedUnknownDestination }.count == 1)
                } else { #expect(sends.allSatisfy { $0.state == .observedEmpty }) }
            }
            let pair = try #require(fresh.selectionAssociations.first)
            let input = try #require(fresh.checkedInputs.first { $0.receiver.matches(pair.strip) })
            #expect(input.assignment == .bus(1))
            var policy: Value = .object(["schema": .string(ProjectSessionAudit.intentPolicySchema),
                "project_ref": .string(project.rawValue),
                "targets": .array([.object(["handle": .string("source"), "track_ref": .string(trackReference.rawValue)])]),
                "inputs": .array([.object(["target": .string("source"), "bus": .int(outcome.hasPrefix("matching") || matchingInputWithChangedName ? 1 : 2)])])])
            if outcome.hasPrefix("matching_output_"), var fields = policy.objectValue {
                fields["outputs"] = .array([.object(["target": .string("source"),
                    "output": .object(["kind": .string("physical"), "ports": .array([.int(3), .int(4)])])])])
                policy = .object(fields)
            }
            let planner = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "plan_session_repair"))
            var planning: [String: Value] = ["snapshot_id": .string(snapshotID), "policy": policy]
            if outcome.hasPrefix("composed_name_") {
                planning["names"] = .array([.object(["target": .string("source"), "name": .string("Approved Input Source")])])
            }
            if retainedName {
                let row = try #require(capture.tracks.first { $0.physicalBinding?.matches(pair.track) == true })
                planning["names"] = .array([.object(["target": .string("source"), "name": .string(row.name)])])
            }
            let planned = await planner(dependencies, planning)
            let preview = try #require(sharedJSONObject(sharedToolText(planned)))
            let executable = try #require(preview["executable"] as? Bool)
            if outcome.contains("peer_send"), outcome.hasSuffix("_unread") || outcome.hasSuffix("_changed_input")
                || outcome.hasSuffix("_source") || outcome.hasPrefix("composed_name_") || outcome.hasPrefix("matching_output_") {
                #expect(!executable, "Occupied Send preservation cannot extend any writer or an unread baseline")
                #expect(f.inputSetterDispatches == 0 && f.routingDestinationPresses == 0 && f.routingNameWrites.isEmpty)
                return
            }
            #expect(executable, "The qualified singleton input must have an executable plan: \(preview)")
            #expect(f.routingDestinationPresses == 0)
            guard executable else { return }
            if outcome.hasPrefix("matching_output_") {
                let steps = try #require(preview["steps"] as? [[String: Any]])
                #expect(steps.compactMap { $0["kind"] as? String } == ["local_output"])
                #expect(steps.first?["target_ref"] as? String == trackReference.rawValue)
                #expect((steps.first?["after"] as? [String: Any])?["ports"] as? [Int] == [3, 4])
                #expect(preview["unchanged_tasks"] as? [String] == ["input_source"])
                #expect(f.routingDestinationPresses == 0)
                if outcome == "matching_output_preview" { return }
                var params: [String: Value] = ["plan_id": .string(try #require(preview["plan_id"] as? String)),
                    "digest": .string(try #require(preview["digest"] as? String)),
                    "confirmed": .bool(true), "idempotency_key": .string(key)]
                let source = try #require(capture.freshPopulation?.selectionAssociations.first?.strip.strip)
                if outcome == "matching_output_wrong_digest" { params["digest"] = .string(String(repeating: "0", count: 64)) }
                if outcome == "matching_output_before_control" {
                    let control = f.builder.element(1_291_200), replacement = f.builder.element(1_291_219)
                    f.builder.setButton(replacement, description: "Bus 1", help: "Input slot.", x: 0, y: 0, width: 60, height: 20)
                    f.builder.setChildren(replacement, []); f.builder.setActionNames(replacement, [kAXPressAction as String])
                    f.builder.setChildren(source, f.builder.makeAXRuntime().children(source).map { CFEqual($0, control) ? replacement : $0 })
                }
                if outcome == "matching_output_before_peer" {
                    f.builder.setAttribute(f.routingScalarControls[0], kAXValueAttribute as String, NSNumber(value: 0.4))
                }
                if outcome == "matching_output_before_project" {
                    f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                }
                let apply = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "apply_session_repair"))
                let applied = await apply(dependencies, params)
                let result = try #require(sharedJSONObject(sharedToolText(applied)))
                if !["matching_output_completed", "matching_output_source_renewal", "matching_output_peer_renewal", "matching_output_preflight_renewal"].contains(outcome) {
                    let state = try #require(result["state"] as? String)
                    #expect(state == "B" || state == "C", "No failed retained goal may produce A: \(result)")
                    #expect(f.inputSetterDispatches == 0)
                    if outcome.contains("_before_") || outcome.hasSuffix("_wrong_digest") || outcome.hasSuffix("_ack_only") {
                        #expect(f.routingDestinationPresses == 0)
                    } else if outcome.hasSuffix("_cancel") {
                        #expect(f.routingDestinationPresses == 2)
                        #expect(f.builder.attributeValue(f.builder.element(1_291_201), kAXDescriptionAttribute as String) as? String == "Stereo Output")
                    } else {
                        #expect(f.routingLateScopeInjected && f.routingDestinationPresses > 0)
                        if outcome.hasSuffix("_final_input") {
                            #expect(f.builder.attributeValue(f.builder.element(1_291_207), "AXMenuItemMarkChar") as? String == "✓")
                        }
                    }
                    return
                }
                #expect(result["state"] as? String == "A", "Actual composed output result: \(result)")
                #expect(result["saga_state"] as? String == "completed")
                #expect(f.inputSetterDispatches == 0 && f.routingDestinationPresses == 1)
                if outcome.hasSuffix("_source_renewal") { #expect(f.routingReplacement != nil) }
                if outcome.hasSuffix("_peer_renewal") { #expect(f.inputReadReplacementPeer != nil) }
                if outcome.hasSuffix("_preflight_renewal") { #expect(f.routingReplacement != nil) }
                let evidence = try #require(result["goal_evidence"] as? [[String: Any]])
                let inputRead = try #require(evidence.first { ($0["read"] as? [String: Any])?["read_source"] as? String == "ax_input_menu_checkmark" })
                #expect(inputRead["target_ref"] as? String == trackReference.rawValue)
                #expect((inputRead["read"] as? [String: Any])?["observed"] as? String == "bus:1")
                let outputRead = try #require(evidence.first { ($0["read"] as? [String: Any])?["read_source"] as? String == "ax_output_menu_checkmark" })
                #expect(outputRead["target_ref"] as? String == trackReference.rawValue)
                #expect((outputRead["read"] as? [String: Any])?["observed"] as? String == "physical:3-4")
                let replay = await apply(dependencies, params)
                let replayBody = try #require(sharedJSONObject(sharedToolText(replay)))
                let duplicate = try #require(replayBody["duplicate"] as? Bool)
                #expect(duplicate)
                #expect(f.inputSetterDispatches == 0 && f.routingDestinationPresses == 1)
                return
            }
            if retainedName && !outcome.hasPrefix("matching") {
                let steps = try #require(preview["steps"] as? [[String: Any]])
                #expect(steps.compactMap { $0["kind"] as? String } == ["input_assignment"])
                #expect(steps.first?["dependencies"] as? [String] == [])
                #expect(preview["unchanged_tasks"] as? [String] == ["name_source"])
            }
            if outcome.hasPrefix("composed_name_") {
                let steps = try #require(preview["steps"] as? [[String: Any]])
                #expect(steps.compactMap { $0["kind"] as? String } == (matchingInputWithChangedName ? ["name"] : ["name", "input_assignment"]))
                if !matchingInputWithChangedName {
                    #expect(steps.last?["dependencies"] as? [String] == ["name_source"])
                }
                let id = try #require(preview["plan_id"] as? String)
                let digest = try #require(preview["digest"] as? String)
                let approval = try #require(await ApprovedSessionRepair.retained(
                    id: id, digest: digest, key: key,
                    cache: dependencies.cache, registry: dependencies.targetRegistry, journal: dependencies.sagaJournal))
                #expect(approval.plan.steps.map(\.operationID) == (matchingInputWithChangedName ? [.tracksRename] : [.tracksRename, .mixerSetInputBusVerified]))
                #expect(f.routingNameWrites.isEmpty && f.inputSetterDispatches == 0 && f.routingDestinationPresses == 0)
                if matchingInputWithChangedName {
                    #expect(preview["unchanged_tasks"] as? [String] == ["input_source"])
                    #expect(InputBusSagaAdapter(approved: approval) == nil)
                    #expect(InputBusSagaAdapter(matchingInput: approval) != nil)
                    let apply = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "apply_session_repair"))
                    var params: [String: Value] = ["plan_id": .string(id), "digest": .string(digest),
                        "confirmed": .bool(true), "idempotency_key": .string(key)]
                    let fault = String(outcome.dropFirst("composed_name_matching_input_".count)), b = f.builder
                    let prewriteRefusal = ["wrong_digest", "foreign_project", "changed_peer", "changed_input", "replaced_control", "foreign_focus"].contains(fault)
                    if fault == "wrong_digest" { params["digest"] = .string(String(repeating: "0", count: 64)) }
                    if fault == "foreign_project" { b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx") }
                    if fault == "changed_peer" { b.setAttribute(b.element(1_291_401), kAXValueAttribute as String, NSNumber(value: 0.4)) }
                    if fault == "foreign_focus" { injectForeignInputEditor(f) }
                    if fault == "changed_input" {
                        b.setAttribute(b.element(1_291_206), "AXMenuItemMarkChar", "")
                        b.setAttribute(b.element(1_291_207), "AXMenuItemMarkChar", "✓")
                    }
                    if fault == "replaced_control" {
                        let replacement = b.element(1_291_499)
                        b.setButton(replacement, description: "Bus 1", help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 60, height: 20)
                        b.setChildren(replacement, []); b.setActionNames(replacement, [kAXPressAction as String])
                        b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]).map { CFEqual($0, b.element(1_291_200)) ? replacement : $0 })
                    }
                    if fault == "after_name_input" || fault == "external_name" {
                        let previous = f.routingAction
                        f.routingAction = { element, action in
                            let result = previous?(element, action) ?? false
                            guard action == kAXConfirmAction as String, CFEqual(element, b.element(1_971_400)),
                                  f.routingNameConfirms == 1, !f.routingLateScopeInjected else { return result }
                            if fault == "after_name_input" {
                                b.setAttribute(b.element(1_291_206), "AXMenuItemMarkChar", "")
                                b.setAttribute(b.element(1_291_207), "AXMenuItemMarkChar", "✓")
                            } else {
                                b.setAttribute(b.element(1_971_400), kAXDescriptionAttribute as String, "External Name")
                                b.setAttribute(f.headers[0], kAXTitleAttribute as String, "External Name")
                                b.setAttribute(b.element(1_965_711), kAXValueAttribute as String, "External Name")
                            }
                            f.routingLateScopeInjected = true
                            return result
                        }
                    }
                    if fault == "between_name_input" || fault == "cancel" {
                        let previous = f.routingRead
                        f.routingRead = { element, attribute in
                            previous?(element, attribute)
                            guard CFEqual(element, f.headers[0]), attribute == kAXTitleAttribute as String,
                                  let context = OperationTraceContext.current else { return }
                            if f.matchingGoalContextID == nil { f.matchingGoalContextID = ObjectIdentifier(context) }
                            guard ObjectIdentifier(context) == f.matchingGoalContextID,
                                  f.routingNameWrites.count == 1, f.routingNameConfirms == 1 else { return }
                            if f.matchingAfterNameReads == nil { f.matchingAfterNameReads = f.inputMenuPresses }
                            guard let baseline = f.matchingAfterNameReads, f.inputMenuPresses == baseline + 1,
                                  !f.routingLateScopeInjected else { return }
                            f.routingLateScopeInjected = true
                            if fault == "cancel" {
                                f.matchingNameCancelTask = Task {
                                    await SystemDispatcher.handle(command: "saga_cancel",
                                        params: ["idempotency_key": .string(key)], router: dependencies.router,
                                        cache: dependencies.cache, targetRegistry: dependencies.targetRegistry,
                                        sagaJournal: dependencies.sagaJournal, mutationGate: dependencies.mutationGate)
                                }
                            } else {
                                b.setAttribute(b.element(1_291_206), "AXMenuItemMarkChar", "")
                                b.setAttribute(b.element(1_291_207), "AXMenuItemMarkChar", "✓")
                            }
                        }
                    }
                    let result = await apply(dependencies, params)
                    let body = try #require(sharedJSONObject(sharedToolText(result)))
                    #expect(f.inputSetterDispatches == 0 && f.routingDestinationPresses == 0)
                    if prewriteRefusal {
                        #expect(body["state"] as? String == "C", "Unqualified original input must block all writes: \(body)")
                        #expect(f.routingNameWrites.isEmpty && f.routingNameConfirms == 0)
                        return
                    }
                    let postwriteFault = ["after_name_input", "external_name", "between_name_input"].contains(fault)
                    if postwriteFault || fault == "cancel" {
                        #expect(f.routingLateScopeInjected, "The actual named phase must reach the fault")
                        let verified = try #require(body["verified"] as? Bool)
                        let state = try #require(body["state"] as? String)
                        #expect(!verified && ["B", "C"].contains(state), "A partial goal must not become success: \(body)")
                        if fault == "external_name" {
                            #expect(b.attributeValue(f.headers[0], kAXTitleAttribute as String) as? String == "External Name")
                            #expect(f.routingNameWrites == ["Approved Input Source"])
                        } else if fault == "cancel" {
                            let task = try #require(f.matchingNameCancelTask)
                            let cancelBody = try #require(sharedJSONObject(sharedToolText(await task.value)))
                            f.matchingNameCancelTask = nil
                            #expect(cancelBody["status"] as? String == "cancellation_requested")
                            #expect(body["saga_state"] as? String == "fullyCompensated", "Owned name cancellation: \(body)")
                            #expect(f.routingNameWrites == ["Approved Input Source", "Duplicate"])
                            #expect(b.attributeValue(f.headers[0], kAXTitleAttribute as String) as? String == "Duplicate")
                        } else {
                            #expect(b.attributeValue(b.element(1_291_207), "AXMenuItemMarkChar") as? String == "✓")
                            #expect(f.routingNameWrites == ["Approved Input Source"] || f.routingNameWrites == ["Approved Input Source", "Duplicate"])
                        }
                    } else {
                        #expect(body["state"] as? String == "A", "Changed name with unchanged input: \(body)")
                        #expect(body["saga_state"] as? String == "completed")
                        #expect(f.routingNameWrites == ["Approved Input Source"])
                        let evidence = try #require(body["goal_evidence"] as? [[String: Any]])
                        #expect(evidence.count == 2, "Both independently sampled goals must be present")
                        let samples = evidence.compactMap { $0["read"] as? [String: Any] }
                        let nameRead = try #require(samples.first { $0["field"] as? String == "name" })
                        let inputRead = try #require(samples.first { $0["field"] as? String == "input_bus" })
                        #expect(nameRead["read_source"] as? String == "ax_track_name" && nameRead["observed"] as? String == "Approved Input Source")
                        #expect(inputRead["read_source"] as? String == "ax_input_menu_checkmark" && inputRead["observed"] as? String == "bus:1")
                        if fault == "preflight_renewal" { #expect(f.routingReplacement != nil) }
                    }
                    let reads = f.inputMenuPresses
                    let writes = f.routingNameWrites
                    let replay = await apply(dependencies, params)
                    let replayBody = try #require(sharedJSONObject(sharedToolText(replay)))
                    let duplicate = try #require(replayBody["duplicate"] as? Bool)
                    #expect(duplicate && f.inputMenuPresses == reads)
                    #expect(f.routingNameWrites == writes && f.inputSetterDispatches == 0 && f.routingDestinationPresses == 0)
                    return
                }
                if outcome.hasPrefix("composed_name_execution") {
                    let apply = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "apply_session_repair"))
                    var params: [String: Value] = ["plan_id": .string(id), "digest": .string(digest),
                        "confirmed": .bool(true), "idempotency_key": .string(key)]
                    let b = f.builder
                    let refusal = ["_wrong_digest", "_foreign_project", "_changed_peer", "_changed_input", "_replaced_control",
                                   "_preflight_renewal_peer", "_preflight_renewal_project", "_preflight_renewal_header"]
                        .contains { outcome.hasSuffix($0) }
                    if outcome.hasSuffix("_wrong_digest") { params["digest"] = .string(String(repeating: "0", count: 64)) }
                    if outcome.hasSuffix("_foreign_project") {
                        b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                    }
                    if outcome.hasSuffix("_changed_peer") {
                        b.setAttribute(b.element(1_291_401), kAXValueAttribute as String, NSNumber(value: 0.4))
                    }
                    if outcome.hasSuffix("_changed_input") {
                        b.setAttribute(b.element(1_291_206), "AXMenuItemMarkChar", "")
                        b.setAttribute(b.element(1_291_207), "AXMenuItemMarkChar", "✓")
                    }
                    if outcome.hasSuffix("_replaced_control") {
                        let replacement = b.element(1_291_499)
                        b.setButton(replacement, description: "Bus 1", help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 60, height: 20)
                        b.setChildren(replacement, []); b.setActionNames(replacement, [kAXPressAction as String])
                        b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]).map {
                            CFEqual($0, b.element(1_291_200)) ? replacement : $0
                        })
                    }
                    if outcome == "composed_name_execution_caption_post_read_project_cancel" {
                        let previous = f.routingRead
                        f.routingRead = { element, attribute in
                            previous?(element, attribute)
                            guard !f.routingLateScopeInjected, f.routingNameConfirms == 2, f.routingDestinationPresses == 2,
                                  CFEqual(element, b.element(1_291_200)), attribute == kAXDescriptionAttribute as String else { return }
                            let stack = Thread.callStackSymbols
                            guard stack.contains(where: { $0.contains("ApprovedSessionRepair") && $0.contains("readState") }),
                                  stack.contains(where: { $0.contains("inputSlotRead") }),
                                  !stack.contains(where: { $0.contains("readOwnedCoupledName") || $0.contains("readCapturedCoupledName") }) else { return }
                            f.routingLateScopeInjected = true
                            b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                        }
                    }
                    let result = await apply(dependencies, params)
                    let body = try #require(sharedJSONObject(sharedToolText(result)))
                    if refusal {
                        #expect(body["state"] as? String == "C", "Whole composed-plan refusal: \(body)")
                        #expect(f.routingNameWrites.isEmpty && f.inputSetterDispatches == 0 && f.routingDestinationPresses == 0)
                        if outcome.contains("_preflight_renewal") {
                            #expect(f.routingReplacement != nil && f.routingLateScopeInjected,
                                "Reach the actual retired-source and changed protection boundary")
                        }
                        return
                    }
                    if outcome.hasSuffix("_external_name") {
                        #expect(body["state"] as? String == "B", "External edits must not be overwritten: \(body)")
                        #expect(f.routingLateScopeInjected && f.routingNameWrites == ["Approved Input Source"])
                        #expect(f.routingDestinationPresses == 1)
                        #expect(b.attributeValue(f.headers[0], kAXTitleAttribute as String) as? String == "External Name")
                        return
                    }
                    let compensated = outcome.hasSuffix("_cancel") || outcome.hasSuffix("_failure")
                    if compensated {
                        if ["composed_name_execution_caption_peer_changed_cancel", "composed_name_execution_caption_project_cancel",
                            "composed_name_execution_caption_control_cancel", "composed_name_execution_caption_late_control_cancel",
                            "composed_name_execution_caption_post_read_project_cancel"].contains(outcome) {
                            #expect(f.routingLateScopeInjected, "Reach the actual presentation cleanup fault")
                            #expect(body["state"] as? String == "B")
                            #expect(body["saga_state"] as? String == "rollbackUncertain")
                            #expect(f.routingNameWrites == ["Approved Input Source", "Duplicate"])
                            #expect(f.inputSetterDispatches == 1 && f.routingDestinationPresses == 2,
                                "Lost cleanup custody cannot dispatch another setter or inverse")
                            if outcome == "composed_name_execution_caption_peer_changed_cancel" {
                                let value = try #require(b.attributeValue(b.element(1_291_401), kAXValueAttribute as String) as? NSNumber)
                                #expect(value.doubleValue == 0.4, "The intervening peer edit remains intact")
                            }
                            return
                        }
                        #expect(body["state"] as? String == "C", "Composed compensation: \(body)")
                        #expect(body["saga_state"] as? String == "fullyCompensated")
                        #expect(f.routingNameWrites == ["Approved Input Source", "Duplicate"])
                        #expect(f.inputSetterDispatches == 1 && f.routingDestinationPresses == 2,
                            "The owned inverse uses its actual native capsule, not a second public dispatch")
                        #expect(b.attributeValue(b.element(1_291_206), "AXMenuItemMarkChar") as? String == "✓")
                        #expect(b.attributeValue(f.headers[0], kAXTitleAttribute as String) as? String == "Duplicate")
                        if outcome.hasPrefix("composed_name_execution_caption_") {
                            #expect(b.attributeValue(f.strips[1], kAXDescriptionAttribute as String) as? String == "Duplicate",
                                "Owned name/input compensation must refresh the original Mixer presentation, not leave its old name alias")
                            if outcome == "composed_name_execution_caption_header_refresh_cancel" {
                                #expect(f.routingHeaderPresentationRefreshed, "Reach the original-header presentation refresh")
                                #expect(b.makeAXRuntime().children(f.strips[1]).contains { CFEqual($0, b.element(1_291_200)) },
                                    "An unnecessary popup must not retire the already-verified original input control")
                            }
                            if outcome == "composed_name_execution_caption_peer_cancel" {
                                #expect(f.inputReadReplacementPeer != nil,
                                    "Reach the actual peer retirement during the presentation popup")
                            }
                        }
                    } else {
                        #expect(body["state"] as? String == "A", "Actual composed name/input: \(body)")
                        #expect(body["saga_state"] as? String == "completed")
                        #expect(f.routingNameWrites == ["Approved Input Source"])
                        #expect(f.inputSetterDispatches == 1 && f.routingDestinationPresses == 1)
                    }
                    if outcome.contains("_preflight_renewal") {
                        #expect(f.routingReplacement != nil, "Reach the actual preflight Cancel-retired source")
                    }
                    let replay = await apply(dependencies, params)
                    let replayBody = try #require(sharedJSONObject(sharedToolText(replay)))
                    let duplicate = try #require(replayBody["duplicate"] as? Bool)
                    #expect(duplicate)
                    let writes = compensated ? 2 : 1
                    #expect(f.routingNameWrites.count == writes && f.inputSetterDispatches == 1 && f.routingDestinationPresses == writes)
                }
                return
            }
            if outcome.hasPrefix("matching") {
                try await assertMatchingInputExecution(f, dependencies: dependencies, preview: preview, key: key,
                    outcome: outcome, retainedName: retainedName)
                return
            }
            let id = try #require(preview["plan_id"] as? String)
            let digest = try #require(preview["digest"] as? String)
            let apply = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "apply_session_repair"))
            var params: [String: Value] = ["plan_id": .string(id), "digest": .string(digest),
                "confirmed": .bool(true), "idempotency_key": .string(key)]
            let original = try #require(capture.channelStrips.first { $0.physicalBinding?.matches(pair.strip) == true }?.inputSlotBinding)
            if outcome == "wrong_digest" { params["digest"] = .string(String(repeating: "0", count: 64)) }
            if outcome == "foreign_project" { f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx") }
            if outcome == "foreign_focus" { injectForeignInputEditor(f) }
            if outcome == "changed_peer" {
                f.builder.setAttribute(f.builder.element(1_291_401), kAXValueAttribute as String, NSNumber(value: 0.4))
            }
            if outcome == "changed_name" {
                f.builder.setAttribute(f.headers[0], kAXTitleAttribute as String, "External Name")
            }
            if outcome == "replaced_control" {
                let replacement = f.builder.element(1_291_499)
                f.builder.setButton(replacement, description: "Bus 1", help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 60, height: 20)
                f.builder.setChildren(replacement, []); f.builder.setActionNames(replacement, [kAXPressAction as String])
                f.builder.setChildren(pair.strip.strip, f.builder.makeAXRuntime().children(pair.strip.strip).map {
                    CFEqual($0, original.control) ? replacement : $0
                })
            }
            if outcome == "late_proof_document" {
                let readsBeforeApply = f.inputMenuPresses
                f.routingWindowListRead = {
                    // Reach fresh proof construction only after the independent
                    // checked input has left its original binding scope. Earlier
                    // original-pair checks have already succeeded at this point.
                    guard f.inputMenuPresses > readsBeforeApply,
                          AXMixerStripBinding.current == nil, !f.routingLateScopeInjected else { return }
                    f.routingLateScopeInjected = true
                    f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                }
                let previous = f.routingRead
                f.routingRead = { element, attribute in
                    previous?(element, attribute)
                    if f.routingLateScopeInjected, attribute == kAXHelpAttribute as String,
                       f.builder.attributeValue(f.window, kAXDocumentAttribute as String) as? String == "file:///tmp/Foreign.logicx" {
                        f.inputForeignScopeHelpReads += 1
                    }
                }
            }
            let menusAtAdmission = f.inputMenuPresses
            let result = await apply(dependencies, params)
            // A matching name is still a second approved goal and keeps separate admission.
            let menusThroughJournal = menusAtAdmission + (retainedName ? 2 : 1)
            if outcome == "completed" {
                #expect(f.routingMenusAtFirstWrite == menusThroughJournal + 2, "Writer check and deciding Input")
            }
            if outcome == "dispatch_peer" {
                #expect(f.inputMenusAtDispatch == menusThroughJournal, "Inject peer drift just after the journal")
            }
            let body = try #require(sharedJSONObject(sharedToolText(result)))
            let prewriteRefusal = ["wrong_digest", "replaced_control", "foreign_project", "changed_peer", "changed_name", "foreign_focus", "dispatch_control", "dispatch_peer", "dispatch_focus", "dispatch_name", "late_proof_document"].contains(outcome)
            if prewriteRefusal {
                #expect(body["state"] as? String == "C", "Actual input refusal: \(body)")
                #expect(f.routingDestinationPresses == 0)
                if outcome.hasPrefix("dispatch_") { #expect(f.routingLateScopeInjected) }
                if outcome == "late_proof_document" {
                    #expect(f.routingLateScopeInjected, "Reach the late document transition during fresh proof construction")
                    #expect(f.inputForeignScopeHelpReads == 0, "Refuse before any raw Help read under the foreign scope")
                }
            } else if ["cancel", "failure", "owned_renewal_cancel", "owned_renewal_failure"].contains(outcome) {
                #expect(body["saga_state"] as? String == "fullyCompensated", "Actual canonical compensation: \(body)")
                #expect(body["state"] as? String != "A", "A restored input does not satisfy the requested Bus 2 goal")
                #expect(f.routingDestinationPresses == 2)
                #expect(f.builder.attributeValue(original.control, kAXDescriptionAttribute as String) as? String == "Bus 1")
            } else if ["completed", "different_display", "owned_renewal"].contains(outcome) {
                #expect(body["state"] as? String == "A", "Actual canonical input result: \(body)")
                #expect(body["saga_state"] as? String == "completed")
                #expect(f.routingDestinationPresses == 1)
                #expect(f.inputSetterDispatches == 1, "The same fixture observes actual changed-input dispatch")
                if retainedName {
                    let evidence = try #require(body["goal_evidence"] as? [[String: Any]])
                    #expect(evidence.count == 1)
                    let read = try #require(evidence.first?["read"] as? [String: Any])
                    #expect(read["observed"] as? String == "Duplicate")
                    #expect(read["read_source"] as? String == "ax_track_name")
                }
            } else {
                #expect(body["state"] as? String == "B", "Actual unverified input result: \(body)")
                #expect(f.routingDestinationPresses == (outcome == "no_observer" ? 0 : 1))
                if outcome.hasPrefix("late_inverse_") { #expect(f.routingLateScopeInjected) }
            }
            if retainedName {
                #expect(f.routingNameWrites.isEmpty && f.routingNameConfirms == 0,
                    "An unchanged approved name must never acquire a name writer")
                let expectedName = ["changed_name", "dispatch_name", "late_inverse_name"].contains(outcome) ? "External Name" : "Duplicate"
                #expect(f.builder.attributeValue(f.headers[0], kAXTitleAttribute as String) as? String == expectedName)
            }
            let presses = f.routingDestinationPresses
            let reads = f.inputMenuPresses
            if outcome.hasPrefix("owned_renewal") {
                let renewed = try #require(f.routingReplacement)
                #expect(!CFEqual(renewed, pair.strip.strip))
                let current = f.builder.makeAXRuntime().children(f.mixer)
                #expect(current.contains { CFEqual($0, renewed) })
                #expect(!current.contains { CFEqual($0, pair.strip.strip) })
            }
            let replay = await apply(dependencies, params)
            let replayBody = try #require(sharedJSONObject(sharedToolText(replay)))
            if outcome == "cancel" || outcome == "owned_renewal_cancel" { #expect(replayBody["state"] as? String == "C") }
            else if !prewriteRefusal {
                let duplicate = try #require(replayBody["duplicate"] as? Bool)
                #expect(duplicate)
            }
            #expect(f.routingDestinationPresses == presses)
            if !prewriteRefusal { #expect(f.inputMenuPresses == reads, "Replay must not reopen a native input") }
        }
    }

    func assertMatchingInputExecution(_ f: Fixture, dependencies: HandlerDependencies,
                                               preview: [String: Any], key: String, outcome: String,
                                               retainedName: Bool = false) async throws {
        let steps = try #require(preview["steps"] as? [[String: Any]])
        #expect(steps.isEmpty, "An already-matching input is not a mutating task")
        let unchanged = try #require(preview["unchanged_tasks"] as? [String])
        let expectedIDs = retainedName ? ["input_source", "name_source"] : ["input_source"]
        #expect(unchanged.count == expectedIDs.count && Set(unchanged) == Set(expectedIDs))
        let id = try #require(preview["plan_id"] as? String), digest = try #require(preview["digest"] as? String)
        let apply = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "apply_session_repair"))
        let params: [String: Value] = ["plan_id": .string(id), "digest": .string(digest),
            "confirmed": .bool(true), "idempotency_key": .string(key)]
        let approval = try #require(await ApprovedSessionRepair.retained(id: id, digest: digest, key: key,
            cache: dependencies.cache, registry: dependencies.targetRegistry, journal: dependencies.sagaJournal))
        #expect(InputBusSagaAdapter(approved: approval) == nil, "Matching approval is not an input writer")
        let readOnly = try #require(InputBusSagaAdapter(matchingInput: approval))
        let gate = try #require(dependencies.mutationGate)
        let claim = try #require(gate.tryAcquire(operation: "matching-input-readonly-control"))
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        let denied = await OperationTraceContext.$current.withValue(context) {
            #expect(gate.stillOwns(claim), "The read-only refusal is not caused by a missing gate")
            if retainedName && outcome == "matching" {
                let b = f.builder
                b.setAttribute(b.element(1_291_206), "AXMenuItemMarkChar", "")
                b.setAttribute(b.element(1_291_207), "AXMenuItemMarkChar", "✓")
                #expect(!approval.verifiesMatchingNamesOnly,
                    "An approved input goal cannot be completed by a names-only verifier")
                let namesOnly = await approval.verifyMatchingNames()
                let body = sharedJSONObject(namesOnly.body)
                #expect(body?["state"] as? String == "C",
                    "Checking names alone must not certify the unchecked changed input: \(namesOnly.body)")
                b.setAttribute(b.element(1_291_206), "AXMenuItemMarkChar", "✓")
                b.setAttribute(b.element(1_291_207), "AXMenuItemMarkChar", "")
            }
            return await readOnly.run(readOnly.forward, router: dependencies.router,
                cache: dependencies.cache, registry: dependencies.targetRegistry)
        }
        gate.release(claim)
        #expect(denied.state == .stateC && !denied.writeBoundaryCrossed)
        #expect(f.inputSetterDispatches == 0)
        let b = f.builder, input = b.element(1_291_200)
        switch outcome {
        case "matching_name_before":
            b.setAttribute(f.headers[0], kAXTitleAttribute as String, "External Name")
        case "matching_between_name_input":
            let reads = f.inputMenuPresses, previousRead = f.routingRead
            f.routingRead = { element, attribute in
                previousRead?(element, attribute)
                guard CFEqual(element, f.headers[0]), attribute == kAXTitleAttribute as String,
                      let context = OperationTraceContext.current else { return }
                if f.inputMenuPresses == reads, f.matchingGoalContextID == nil {
                    f.matchingGoalContextID = ObjectIdentifier(context)
                }
                guard f.inputMenuPresses == reads + 1, !f.routingLateScopeInjected,
                      ObjectIdentifier(context) == f.matchingGoalContextID else { return }
                // Mutate during the independent name sample, outside the first
                // input reader. This happens even if the final read is omitted.
                b.setAttribute(b.element(1_291_206), "AXMenuItemMarkChar", "")
                b.setAttribute(b.element(1_291_207), "AXMenuItemMarkChar", "✓")
                f.routingLateScopeInjected = true
            }
        case "matching_final_name", "matching_final_checkmark":
            let reads = f.inputMenuPresses, previous = f.routingAction
            f.routingAction = { element, action in
                let result = previous?(element, action) ?? false
                guard f.inputMenuPresses >= reads + 2, !f.routingLateScopeInjected else { return result }
                if outcome == "matching_final_name", action == kAXCancelAction as String,
                   CFEqual(element, b.element(1_291_202)) {
                    b.setAttribute(f.headers[0], kAXTitleAttribute as String, "External Name")
                    f.routingLateScopeInjected = true
                }
                if outcome == "matching_final_checkmark", action == kAXPressAction as String, CFEqual(element, input) {
                    b.setAttribute(b.element(1_291_206), "AXMenuItemMarkChar", "")
                    b.setAttribute(b.element(1_291_207), "AXMenuItemMarkChar", "✓")
                    f.routingLateScopeInjected = true
                }
                return result
            }
        case "matching_checkmark":
            b.setAttribute(b.element(1_291_203), kAXTitleAttribute as String, "Bus 2")
            b.setAttribute(b.element(1_291_206), "AXMenuItemMarkChar", "")
            b.setAttribute(b.element(1_291_207), "AXMenuItemMarkChar", "✓")
        case "matching_control":
            let replacement = b.element(1_291_499)
            b.setButton(replacement, description: "Bus 1", help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 60, height: 20)
            b.setChildren(replacement, []); b.setActionNames(replacement, [kAXPressAction as String])
            b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]).map { CFEqual($0, input) ? replacement : $0 })
        case "matching_project": b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
        case "matching_focus": injectForeignInputEditor(f)
        case "matching_peer": b.setAttribute(b.element(1_291_401), kAXValueAttribute as String, NSNumber(value: 0.4))
        case "matching_peer_send_changed":
            b.setAttribute(b.element(1_291_454), kAXValueAttribute as String, NSNumber(value: 0.5))
        case "matching_cleanup":
            let previous = f.routingAction
            f.routingAction = { element, action in
                let result = previous?(element, action) ?? false
                if action == kAXCancelAction as String, CFEqual(element, b.element(1_291_202)) {
                    f.routingLateScopeInjected = true
                    injectForeignInputEditor(f)
                }
                return result
            }
        case "matching_late_proof_document":
            let reads = f.inputMenuPresses
            f.routingWindowListRead = {
                guard f.inputMenuPresses > reads, AXMixerStripBinding.current == nil, !f.routingLateScopeInjected else { return }
                f.routingLateScopeInjected = true
                b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
            }
            let previous = f.routingRead
            f.routingRead = { element, attribute in
                previous?(element, attribute)
                if f.routingLateScopeInjected, attribute == kAXHelpAttribute as String { f.inputForeignScopeHelpReads += 1 }
            }
        case "matching_preopen_focus":
            let reads = f.inputMenuPresses
            f.routingWindowListRead = {
                guard AXMixerStripBinding.current != nil, f.inputMenuPresses == reads, !f.routingLateScopeInjected else { return }
                f.routingLateScopeInjected = true
                b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[0])
            }
        default: break
        }
        let beforeReads = f.inputMenuPresses
        let result = await apply(dependencies, params)
        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(f.routingNameWrites.isEmpty && f.routingNameConfirms == 0)
        if !["matching", "matching_different_display", "matching_renewal", "matching_peer_send"].contains(outcome) {
            #expect(body["state"] as? String == "C", "Actual matching refusal: \(body)")
            #expect(f.inputSetterDispatches == 0 && f.routingDestinationPresses == 0)
            if outcome == "matching_checkmark" { #expect(f.inputMenuPresses > beforeReads) }
            if outcome == "matching_peer_send_changed" {
                let level = try #require(b.attributeValue(b.element(1_291_454), kAXValueAttribute as String) as? NSNumber)
                #expect(level.doubleValue == 0.5)
            }
            if ["matching_cleanup", "matching_late_proof_document", "matching_preopen_focus"].contains(outcome) { #expect(f.routingLateScopeInjected) }
            if outcome == "matching_late_proof_document" { #expect(f.inputForeignScopeHelpReads == 0) }
            if ["matching_final_name", "matching_final_checkmark"].contains(outcome) {
                #expect(f.routingLateScopeInjected, "Reach the deciding second read, not only the earlier matching sample")
            }
            if outcome == "matching_between_name_input" {
                #expect(f.routingLateScopeInjected, "The input changed during the independently reached name sample")
                #expect(b.attributeValue(b.element(1_291_207), "AXMenuItemMarkChar") as? String == "✓")
                let receipt = try #require(body["input_read_receipt"] as? [String: Any])
                #expect(receipt["state"] as? String == "C")
            }
            if ["matching_name_before", "matching_final_name"].contains(outcome) {
                #expect(b.attributeValue(f.headers[0], kAXTitleAttribute as String) as? String == "External Name")
            }
            if outcome == "matching_name_before" { #expect(f.inputMenuPresses == beforeReads) }
            if outcome == "matching_renewal_rail" {
                #expect(f.routingReplacement != nil, "Reach the real Cancel-retired source before the reader refuses changed focus")
                let receipt = try #require(body["input_read_receipt"] as? [String: Any])
                #expect(receipt["state"] as? String == "C")
            }
            return
        }
        #expect(body["state"] as? String == "A", "Actual matching input result: \(body)")
        let verified = try #require(body["verified"] as? Bool)
        #expect(verified)
        let writeAttempted = try #require(body["write_attempted"] as? Bool)
        #expect(!writeAttempted)
        #expect(body["writes_performed"] as? Int == 0)
        #expect(f.inputMenuPresses > beforeReads, "Completion must independently reread the native input")
        #expect(f.inputSetterDispatches == 0)
        #expect(f.routingDestinationPresses == 0)
        #expect(f.routingNameWrites.isEmpty && f.routingNameConfirms == 0)
        if outcome == "matching_renewal" {
            #expect(f.routingReplacement != nil, "Reach the actual Cancel-retired source and original-header renewal")
        }
        let goals = try #require(body["goal_evidence"] as? [[String: Any]])
        let read = try #require(goals.compactMap { $0["read"] as? [String: Any] }
            .first { $0["read_source"] as? String == "ax_input_menu_checkmark" })
        #expect(read["read_source"] as? String == "ax_input_menu_checkmark")
        #expect(read["observed"] as? String == "bus:1")
        if retainedName {
            #expect(goals.count == 2)
            let name = try #require(goals.compactMap { $0["read"] as? [String: Any] }
                .first { $0["read_source"] as? String == "ax_track_name" })
            #expect(name["observed"] as? String == "Duplicate")
        }
        let reads = f.inputMenuPresses
        let replay = await apply(dependencies, params)
        let replayBody = try #require(sharedJSONObject(sharedToolText(replay)))
        let duplicate = try #require(replayBody["duplicate"] as? Bool)
        #expect(duplicate)
        #expect(f.inputMenuPresses == reads, "Replay must not reacquire a native popup")
        #expect(f.inputSetterDispatches == 0 && f.routingDestinationPresses == 0)
    }

    func assertRegisteredInputSaga(_ requestedOutcome: String, canonical: Bool = false,
                                           capturedSoloPresentation: Bool = false) async throws {
        let retainedName = requestedOutcome.hasPrefix("retained_name_")
        let outcome = retainedName ? String(requestedOutcome.dropFirst("retained_name_".count)) : requestedOutcome
        let composedNameExecution = outcome.hasPrefix("composed_name_execution") || outcome.hasPrefix("composed_name_matching_input")
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let f = try Fixture(), b = f.builder, cache = StateCache(), registry = TargetRegistry()
            f.enableControlSelection()
            if capturedSoloPresentation {
                for (index, header) in f.headers.enumerated() {
                    let mute = b.element(1_291_500 + index * 2)
                    let solo = b.element(1_291_501 + index * 2)
                    for (control, description, value) in [
                        (mute, AXLocalePolicy.trackMuteButton.canonical, 0),
                        (solo, AXLocalePolicy.trackSoloButton.canonical, 1),
                    ] {
                        b.setRole(control, kAXCheckBoxRole as String)
                        b.setAttribute(control, kAXDescriptionAttribute as String, description)
                        b.setAttribute(control, kAXValueAttribute as String, value)
                        b.setChildren(control, [])
                    }
                    b.setChildren(header, b.makeAXRuntime().children(header) + [mute, solo])
                }
            }
            f.useBulkReads = outcome.contains("_final_")
            let retiring = outcome.hasPrefix("retired_track_")
            let canonicalRenewal = canonical && outcome.hasPrefix("owned_renewal")
            let matchingRenewal = canonical && (outcome.hasPrefix("matching_renewal") || outcome == "matching_output_preflight_renewal")
            let captureKeep = canonical && outcome.hasPrefix("keep_capture_")
            let composedRenewal = canonical && composedNameExecution && outcome.contains("_preflight_renewal")
            if retiring || canonicalRenewal || matchingRenewal || composedRenewal || captureKeep
                || outcome == "matching_output_source_renewal" || outcome == "matching_output_peer_renewal"
                || outcome.hasPrefix("composed_name_execution_caption_") {
                f.routingSelection = { index in
                    b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String,
                        [index == 0 ? f.routingReplacement ?? f.strips[1] : f.inputReadReplacementPeer ?? f.strips[0]])
                    if outcome == "composed_name_execution_caption_header_refresh_cancel", index == 0,
                       f.routingNameConfirms == 2, f.routingDestinationPresses == 2,
                       AXMixerStripBinding.current == nil,
                       Thread.callStackSymbols.contains(where: { $0.contains("renewSourceThroughOriginalHeader") }) {
                        // A header excursion can refresh the stale presentation
                        // without opening another input popup or replacing its control.
                        b.setAttribute(f.strips[1], kAXDescriptionAttribute as String, "Duplicate")
                        f.routingHeaderPresentationRefreshed = true
                    }
                    if outcome == "composed_name_execution_caption_late_control_cancel", index == 1,
                       f.routingNameConfirms == 2, AXMixerStripBinding.current == nil, !f.routingLateScopeInjected,
                       b.attributeValue(f.strips[1], kAXDescriptionAttribute as String) as? String == "Duplicate" {
                        // The checked read and its Cancel already finished. Replace
                        // only the input control during the new all-header observer.
                        let replacement = b.element(1_291_215), original = b.element(1_291_200)
                        b.setButton(replacement, description: "Bus 1", help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 60, height: 20)
                        b.setChildren(replacement, []); b.setActionNames(replacement, [kAXPressAction as String])
                        b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]).map { CFEqual($0, original) ? replacement : $0 })
                        f.routingLateScopeInjected = true
                    }
                }
            }
            let input = b.element(1_291_200), output = b.element(1_291_201)
            let root = b.element(1_291_202), echo = b.element(1_291_203), parent = b.element(1_291_204)
            let submenu = b.element(1_291_205), one = b.element(1_291_206), two = b.element(1_291_207)
            let outputRoot = b.element(1_291_208), outputParent = b.element(1_291_209)
            let outputMenu = b.element(1_291_210), outputEcho = b.element(1_291_211), outputLeaf = b.element(1_291_212)
            let replacementInput = b.element(1_291_215)
            let replacementPeer = b.element(1_291_216)
            let trailingInputMarker = b.element(1_291_217)
            let physicalOutput = b.element(1_291_218)
            let matchingOutput = canonical && outcome.hasPrefix("matching_output_")
            b.setRole(f.mixer, kAXLayoutAreaRole as String); b.setAttribute(f.mixer, kAXDescriptionAttribute as String, "Mixer")
            let mixerOwner = b.element(1_291_213)
            b.setRole(mixerOwner, kAXGroupRole as String); b.setAttribute(mixerOwner, kAXDescriptionAttribute as String, "Mixer")
            b.setChildren(mixerOwner, [f.mixer]); b.setChildren(f.window, [f.rail, mixerOwner, b.element(1_965_720)])
            b.setButton(input, description: canonical && outcome.hasSuffix("different_display") ? "Bus 256" : "Bus 1",
                help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 60, height: 20)
            b.setButton(output, description: "Stereo Output", help: "Output slot. Choose the channel strip output destination.", x: 0, y: 30, width: 60, height: 20)
            for control in [input, output] { b.setChildren(control, []); b.setActionNames(control, [kAXPressAction as String]) }
            b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]) + [input, output])
            if captureKeep, outcome != "keep_capture_no_type" {
                let label = b.element(1_967_901)
                b.setRole(label, kAXStaticTextRole as String)
                b.setAttribute(label, kAXDescriptionAttribute as String, "label")
                b.setAttribute(label, kAXValueAttribute as String, "Aux 7")
                b.setChildren(label, [])
                b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]) + [label])
            }
            if canonical {
                for index in f.strips.indices {
                    let volume = b.element(1_291_400 + index * 2), pan = b.element(1_291_401 + index * 2)
                    for (control, description, value, minimum, maximum) in [
                        (volume, "Volume", 100.0, 0.0, 233.0), (pan, "Pan", 0.2, -1.0, 1.0)
                    ] {
                        b.setRole(control, kAXSliderRole as String)
                        b.setAttribute(control, kAXDescriptionAttribute as String, description)
                        b.setAttribute(control, kAXValueAttribute as String, NSNumber(value: value))
                        b.setAttribute(control, kAXMinValueAttribute as String, NSNumber(value: minimum))
                        b.setAttribute(control, kAXMaxValueAttribute as String, NSNumber(value: maximum))
                        b.setChildren(control, [])
                        f.routingScalarControls.append(control)
                    }
                    b.setChildren(f.strips[index], b.makeAXRuntime().children(f.strips[index]) + [volume, pan])
                }
            }
            if outcome.hasPrefix("inverse_boundary_final_document_") {
                b.setRole(trailingInputMarker, kAXStaticTextRole as String); b.setChildren(trailingInputMarker, [])
                b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]) + [trailingInputMarker])
            }
            for menu in [root, submenu, outputRoot, outputMenu] { b.setRole(menu, kAXMenuRole as String) }
            for menu in [root, outputRoot] { b.setActionNames(menu, [kAXCancelAction as String]) }
            for (node, title) in [(echo, "Bus 1"), (parent, "Bus"), (one, "Bus 1"), (two, "Bus 2"),
                                  (outputParent, "Output"), (outputEcho, "Stereo Output"), (outputLeaf, "Stereo Output")] {
                b.setRole(node, kAXMenuItemRole as String); b.setAttribute(node, kAXTitleAttribute as String, title)
                b.setAttribute(node, kAXEnabledAttribute as String, true); b.setChildren(node, [])
            }
            for leaf in [one, two] { b.setActionNames(leaf, [kAXPressAction as String]) }
            for node in [echo, one, outputEcho, outputLeaf] { b.setAttribute(node, "AXMenuItemMarkChar", "✓") }
            b.setAttribute(two, "AXMenuItemMarkChar", "")
            b.setChildren(submenu, [one, two]); b.setChildren(parent, [submenu]); b.setChildren(root, [echo, b.routingMenuLeaf(1_973_991, "No Input"), parent])
            b.setChildren(outputMenu, [outputLeaf]); b.setChildren(outputParent, [outputMenu])
            b.setChildren(outputRoot, [outputEcho, b.routingMenuLeaf(1_973_992, "No Output"), outputParent])
            if matchingOutput {
                b.setRole(physicalOutput, kAXMenuItemRole as String)
                b.setAttribute(physicalOutput, kAXTitleAttribute as String, "Output 3-4")
                b.setAttribute(physicalOutput, kAXEnabledAttribute as String, true)
                b.setAttribute(physicalOutput, "AXMenuItemMarkChar", "")
                b.setChildren(physicalOutput, [])
                for leaf in [physicalOutput, outputLeaf] { b.setActionNames(leaf, [kAXPressAction as String]) }
                b.setChildren(outputMenu, [outputLeaf, physicalOutput])
            }
            let nameField = b.element(1_971_400)
            if outcome.hasPrefix("composed_name_execution_caption_") {
                b.setAttribute(f.strips[1], kAXDescriptionAttribute as String, "Duplicate")
            }
            if composedNameExecution {
                // The real name writer receives only this fixture's native AX editor.
                // Any fallback remains inside the fake channel, never the desktop.
                f.routingMenuRename = true
                b.setRole(nameField, kAXTextFieldRole as String)
                b.setAttribute(nameField, kAXDescriptionAttribute as String, "Duplicate")
                b.setAttribute(nameField, kAXValueAttribute as String, "0")
                b.setAttribute(nameField, kAXWindowAttribute as String, f.window)
                b.setActionNames(nameField, [kAXPressAction as String, kAXConfirmAction as String])
                b.setChildren(nameField, []); b.setChildren(f.headers[0], [nameField])
                f.routingSetter = { element, attribute, value in
                    guard CFEqual(element, nameField), attribute == kAXValueAttribute as String,
                          let name = value as? String else { return nil }
                    f.routingNameWrites.append(name)
                    b.setAttribute(nameField, kAXDescriptionAttribute as String, name)
                    b.setAttribute(f.headers[0], kAXTitleAttribute as String, name)
                    return true
                }
            }
            f.routingAction = { element, action in
                let source = f.routingReplacement ?? f.strips[1]
                let peer = outcome.hasPrefix("inverse_boundary_") && outcome.hasSuffix("_peer") && f.routingLateScopeInjected ? replacementPeer : f.inputReadReplacementPeer ?? f.strips[0]
                let census = [peer, source]
                if composedNameExecution, CFEqual(element, nameField) {
                    if action == kAXPressAction as String {
                        b.setAttributeSettable(nameField, kAXValueAttribute as String, true)
                        b.setAttribute(nameField, kAXValueAttribute as String,
                            b.attributeValue(nameField, kAXDescriptionAttribute as String))
                        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, nameField); return true
                    }
                    if action == kAXConfirmAction as String {
                        f.routingNameConfirms += 1
                        if outcome.hasPrefix("composed_name_execution_caption_"), f.routingNameConfirms == 1 {
                            // The host keeps this alias after the inverse name commit;
                            // only a later native input-menu lifecycle refreshes it.
                            b.setAttribute(source, kAXDescriptionAttribute as String, "Approved Input Source")
                        }
                        b.setAttribute(b.element(1_965_711), kAXValueAttribute as String,
                            b.attributeValue(nameField, kAXDescriptionAttribute as String))
                        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, source); return true
                    }
                }
                if action == kAXPressAction as String, CFEqual(element, input) || CFEqual(element, replacementInput) || CFEqual(element, output) {
                    let inputPressed = !CFEqual(element, output)
                    if inputPressed { f.inputMenuPresses += 1 }
                    else { f.outputMenuPresses += 1 }
                    if outcome.hasPrefix("composed_name_execution_caption_"), inputPressed, f.routingNameConfirms == 2 {
                        b.setAttribute(source, kAXDescriptionAttribute as String, "Duplicate")
                    }
                    if matchingOutput, inputPressed, f.routingDestinationPresses == 1 { f.inputReadAfterOutput = true }
                    if outcome == "checked_inverse_input", inputPressed, f.inputSagaForwardVerified,
                       AccessibilityChannel.inputChangeObserver != nil, f.routingDestinationPresses == 1 {
                        // The display/control still say Bus 2. Only the freshly opened
                        // menu reveals the intervening change; retained evidence cannot win.
                        b.setAttribute(one, "AXMenuItemMarkChar", "✓")
                        b.setAttribute(two, "AXMenuItemMarkChar", "")
                        f.routingLateScopeInjected = true
                    }
                    b.setChildren(f.mixer, census + [inputPressed ? root : outputRoot]); return true
                }
                if matchingOutput, action == kAXPressAction as String,
                   CFEqual(element, physicalOutput) || CFEqual(element, outputLeaf) {
                    let physical = CFEqual(element, physicalOutput)
                    f.routingDestinationPresses += 1
                    b.setAttribute(output, kAXDescriptionAttribute as String, physical ? "Output 3-4" : "Stereo Output")
                    b.setAttribute(outputEcho, kAXTitleAttribute as String, physical ? "Output 3-4" : "Stereo Output")
                    b.setAttribute(physicalOutput, "AXMenuItemMarkChar", physical ? "✓" : "")
                    b.setAttribute(outputLeaf, "AXMenuItemMarkChar", physical ? "" : "✓")
                    if physical, outcome == "matching_output_source_renewal" {
                        let renewed = b.element(1_291_220)
                        b.setRole(renewed, kAXLayoutItemRole as String)
                        b.setAttribute(renewed, kAXNumberOfCharactersAttribute as String, 0)
                        b.setAttribute(renewed, kAXInsertionPointLineNumberAttribute as String, 0)
                        b.setChildren(renewed, b.makeAXRuntime().children(source))
                        f.routingReplacement = renewed
                    } else if physical, outcome == "matching_output_peer_renewal" {
                        b.setRole(replacementPeer, kAXLayoutItemRole as String)
                        b.setAttribute(replacementPeer, kAXNumberOfCharactersAttribute as String, 0)
                        b.setAttribute(replacementPeer, kAXInsertionPointLineNumberAttribute as String, 0)
                        b.setChildren(replacementPeer, b.makeAXRuntime().children(peer))
                        f.inputReadReplacementPeer = replacementPeer
                        f.routingOtherReplacement = replacementPeer
                    }
                    let current = f.routingReplacement ?? source
                    b.setChildren(f.mixer, [f.inputReadReplacementPeer ?? peer, current])
                    if outcome.hasSuffix("_renewal") {
                        b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [current])
                        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, current)
                    }
                    return true
                }
                if action == kAXPressAction as String, CFEqual(element, one) || CFEqual(element, two) {
                    if f.inputInverseLeafObserved, f.routingDestinationPresses == 1 {
                        f.inputInverseScopeOrderedAtWrite = f.inputInverseLastInput > 0
                            && f.inputInverseLastDocument > f.inputInverseLastInput
                    }
                    if f.routingDestinationPresses == 0 { f.routingMenusAtFirstWrite = f.inputMenuPresses }
                    f.routingDestinationPresses += 1
                    let title = CFEqual(element, one) ? "Bus 1" : "Bus 2"
                    b.setAttribute(input, kAXDescriptionAttribute as String, title); b.setAttribute(echo, kAXTitleAttribute as String, title)
                    if f.routingLateScopeInjected, outcome.hasPrefix("inverse_boundary_"), outcome.hasSuffix("_control") {
                        b.setAttribute(replacementInput, kAXDescriptionAttribute as String, title)
                    }
                    b.setAttribute(one, "AXMenuItemMarkChar", CFEqual(element, one) ? "✓" : "")
                    b.setAttribute(two, "AXMenuItemMarkChar", CFEqual(element, two) ? "✓" : "")
                    b.setChildren(f.mixer, census)
                    if !canonical || retiring {
                        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, retiring ? source : f.window)
                    }
                    return true
                }
                if action == kAXCancelAction as String, CFEqual(element, root) || CFEqual(element, outputRoot) {
                    if CFEqual(element, root) { f.inputMenuCancels += 1 }
                    let willRetire = retiring || (canonicalRenewal && InputBusSagaAdapter.writePermission != nil)
                        || (matchingRenewal && f.inputMenuCancels > 1)
                        || (composedRenewal && f.inputMenuCancels > 1)
                        || (captureKeep && f.inputMenuCancels == 1)
                    if willRetire, CFEqual(element, root) {
                        let replacement = b.element(1_291_300 + f.inputMenuCancels)
                        b.setRole(replacement, kAXLayoutItemRole as String)
                        b.setAttribute(replacement, kAXNumberOfCharactersAttribute as String, 0)
                        b.setAttribute(replacement, kAXInsertionPointLineNumberAttribute as String, 0)
                        b.setChildren(replacement, b.makeAXRuntime().children(source))
                        f.routingReplacement = replacement
                    }
                    let current = f.routingReplacement ?? f.strips[1]
                    if outcome.hasPrefix("composed_name_execution_caption_peer_"), f.routingNameConfirms == 2,
                       CFEqual(element, root) {
                        // Native presentation cleanup can retain the exact source
                        // and input control while retiring an unrelated peer.
                        b.setRole(replacementPeer, kAXLayoutItemRole as String)
                        b.setAttribute(replacementPeer, kAXNumberOfCharactersAttribute as String, 0)
                        b.setAttribute(replacementPeer, kAXInsertionPointLineNumberAttribute as String, 0)
                        b.setChildren(replacementPeer, b.makeAXRuntime().children(peer))
                        f.inputReadReplacementPeer = replacementPeer
                        f.routingOtherReplacement = replacementPeer
                        if outcome == "composed_name_execution_caption_peer_changed_cancel" {
                            b.setAttribute(b.element(1_291_401), kAXValueAttribute as String, NSNumber(value: 0.4))
                            f.routingLateScopeInjected = true
                        }
                    }
                    if outcome.hasPrefix("composed_name_execution_caption_"), f.routingNameConfirms == 2,
                       CFEqual(element, root) {
                        if outcome == "composed_name_execution_caption_project_cancel" {
                            b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                            f.routingLateScopeInjected = true
                        } else if outcome == "composed_name_execution_caption_control_cancel"
                            || outcome == "composed_name_execution_caption_header_refresh_cancel" {
                            b.setButton(replacementInput, description: "Bus 1", help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 60, height: 20)
                            b.setChildren(replacementInput, []); b.setActionNames(replacementInput, [kAXPressAction as String])
                            b.setChildren(current, b.makeAXRuntime().children(current).map { CFEqual($0, input) ? replacementInput : $0 })
                            f.routingLateScopeInjected = true
                        }
                    }
                    if outcome.hasPrefix("retired_track_peer_"), f.inputSagaForwardVerified,
                       f.routingDestinationPresses == 1, CFEqual(element, root) {
                        b.setRole(replacementPeer, kAXLayoutItemRole as String)
                        b.setChildren(replacementPeer, b.makeAXRuntime().children(peer))
                        f.inputReadReplacementPeer = replacementPeer
                    }
                    b.setChildren(f.mixer, [f.inputReadReplacementPeer ?? peer, current])
                    if willRetire { b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [current]) }
                    if !canonical || willRetire {
                        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String,
                            outcome == "matching_renewal_rail" && willRetire ? f.rail : willRetire ? current : f.window)
                    }
                    if captureKeep, willRetire {
                        if outcome == "keep_capture_foreign_focus" { injectForeignInputEditor(f) }
                        if outcome == "keep_capture_foreign_project" {
                            b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                        }
                    }
                    if composedRenewal, willRetire, !f.routingLateScopeInjected {
                        if outcome.hasSuffix("_peer") {
                            b.setAttribute(b.element(1_291_401), kAXValueAttribute as String, NSNumber(value: 0.4))
                        } else if outcome.hasSuffix("_project") {
                            b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                        } else if outcome.hasSuffix("_header") {
                            let foreign = b.element(1_971_499)
                            b.setRole(foreign, kAXGroupRole as String)
                            b.setAttribute(foreign, kAXTitleAttribute as String, "Duplicate")
                            b.setAttribute(foreign, kAXSelectedAttribute as String, true); b.setChildren(foreign, [])
                            b.setChildren(f.rail, b.makeAXRuntime().children(f.rail).map { CFEqual($0, f.headers[0]) ? foreign : $0 })
                        } else { return true }
                        f.routingLateScopeInjected = true
                    }
                    return true
                }
                Issue.record("Unexpected input Saga action"); return false
            }
            if outcome.contains("peer_send") {
                let anchor = b.element(1_291_450), group = b.element(1_291_451)
                let bypass = b.element(1_291_452), list = b.element(1_291_453), knob = b.element(1_291_454)
                b.setButton(anchor, description: "send button", help: "Send slot. Route signal.", x: 0, y: 0, width: 1, height: 1)
                b.setChildren(anchor, [])
                b.setRole(group, kAXGroupRole as String); b.setAttribute(group, kAXDescriptionAttribute as String, "Stereo Output")
                b.setRole(bypass, kAXCheckBoxRole as String); b.setAttribute(bypass, kAXValueAttribute as String, 0)
                b.setChildren(bypass, [])
                b.setRole(list, kAXButtonRole as String); b.setAttribute(list, kAXDescriptionAttribute as String, "list")
                b.setChildren(list, []); b.setChildren(group, [bypass, list])
                b.setRole(knob, kAXSliderRole as String); b.setAttribute(knob, kAXHelpAttribute as String, "Send Level knob. Set level.")
                b.setAttribute(knob, kAXValueAttribute as String, outcome.hasSuffix("_unread") ? NSNull() : NSNumber(value: 0))
                b.setAttribute(knob, kAXValueDescriptionAttribute as String, "-∞")
                b.setChildren(knob, []); f.routingScalarControls.append(knob)
                let owner = outcome.hasSuffix("_source") ? f.strips[1] : f.strips[0]
                b.setChildren(owner, b.makeAXRuntime().children(owner) + [anchor, group, knob])
            }
            let captured = try await inspect(f, cache: cache, registry: registry,
                domains: canonical ? ["tracks", "strips", "associations", "routing"] : ["associations"],
                scope: canonical ? "selection" : "whole_project")
            if captureKeep, ["keep_capture_foreign_focus", "keep_capture_foreign_project"].contains(outcome) {
                #expect(f.inputMenuPresses > 0 && f.routingReplacement != nil)
                #expect(captured["snapshot_id"] == nil && captured["error"] != nil,
                    "Foreign custody cannot publish a successful retained snapshot")
                #expect(f.routingDestinationPresses == 0 && f.inputSetterDispatches == 0)
                return
            }
            let snapshotID = try #require(captured["snapshot_id"] as? String, "Actual input capture: \(captured)")
            let capture = try #require(await cache.retainedInspection(id: snapshotID)).capture
            if captureKeep {
                #expect(f.inputMenuPresses > 0 && f.routingReplacement != nil,
                    "Reach the actual owned popup and native source retirement during capture")
                #expect(f.routingDestinationPresses == 0 && f.inputSetterDispatches == 0)
                guard case .issued(let project)? = capture.projectIssuance else {
                    #expect(outcome == "keep_capture_foreign_project"); return
                }
                let wire: Value = .object(["schema": .string(ProjectSessionAudit.intentPolicySchema),
                    "project_ref": .string(project.rawValue), "targets": .array([]),
                    "receivers": .array([.object(["bus": .int(1), "aux": .string("keep")])])])
                guard case .accepted(let policy) = ProjectSessionAudit.parseIntentPolicy(try #require(wire.objectValue))
                else { Issue.record("The receiver KEEP policy must parse"); return }
                let retained = try #require(await cache.retainedInspection(id: snapshotID))
                try await FeatureFlags.withAdr004MutationSagaForTests(true) {
                    let plan = try ProjectSessionAudit.buildCanonicalRepairPlan(policy: policy, policyValue: wire,
                        names: [], capture: capture, request: retained.request, snapshotCurrent: true)
                    let preview = try #require(sharedJSONObject(plan.json))
                    let executable = try #require(preview["executable"] as? Bool)
                    if outcome == "keep_capture_healthy" { #expect(executable, "\(preview)") }
                    else { #expect(!executable, "\(preview)") }
                    if outcome == "keep_capture_healthy" {
                        let fresh = try #require(capture.freshPopulation)
                        #expect(fresh.presentationBinding != nil && fresh.stable && fresh.uiEffects.restoration == "restored")
                        let focus = try #require(fresh.presentationBinding?.focus)
                        #expect(CFEqual(focus, try #require(f.routingReplacement)))
                    }
                }
                return
            }
            let row = try #require(capture.channelStrips.indices.first { capture.channelStrips[$0].physicalBinding.map { CFEqual($0.strip, f.strips[1]) } == true })
            let reference = try #require(capture.mixerReference(at: row))
            if !canonical {
                b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, retiring ? f.strips[1] : f.window)
            }
            let router = ChannelRouter(), gate = LogicMutationGate(), journal = SagaJournal(), key = "owned-input-saga"
            let boundaryOutcome = matchingOutput && outcome.hasSuffix("_ack_only") ? "no_observer"
                : matchingOutput && outcome.hasSuffix("_cancel") ? "cancel"
                : canonicalRenewal ? (outcome.hasSuffix("_cancel") ? "cancel" : outcome.hasSuffix("_failure") ? "failure" : "completed")
                : outcome.hasPrefix("composed_name_execution") ? (outcome.hasSuffix("_cancel") ? "cancel" : outcome.hasSuffix("_failure") || outcome.hasSuffix("_external_name") ? "failure" : "completed")
                : outcome.hasPrefix("inverse_boundary_") || outcome == "checked_inverse_input" ? "failure"
                : outcome.hasPrefix("retired_track_peer_") ? String(outcome.dropFirst("retired_track_peer_".count))
                : retiring ? String(outcome.dropFirst("retired_track_".count)) : outcome
            @Sendable func injectInverseBoundary() {
                guard outcome.hasPrefix("inverse_boundary_"), f.inputSagaForwardVerified, f.routingDestinationPresses == 1,
                      AccessibilityChannel.inputChangeObserver != nil, !f.routingLateScopeInjected else { return }
                f.routingLateScopeInjected = true
                if outcome.hasSuffix("_control") {
                    b.setButton(replacementInput, description: "Bus 2", help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 60, height: 20)
                    b.setChildren(replacementInput, []); b.setActionNames(replacementInput, [kAXPressAction as String])
                    b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]).filter { !CFEqual($0, input) } + [replacementInput])
                } else if outcome.hasSuffix("_sink") {
                    b.setAttribute(output, kAXDescriptionAttribute as String, "Output 3-4")
                    b.setAttribute(outputEcho, kAXTitleAttribute as String, "Output 3-4")
                    b.setAttribute(outputLeaf, kAXTitleAttribute as String, "Output 3-4")
                } else {
                    b.setRole(replacementPeer, kAXLayoutItemRole as String)
                    b.setChildren(replacementPeer, b.makeAXRuntime().children(f.strips[0]))
                    b.setChildren(f.mixer, b.makeAXRuntime().children(f.mixer).map { CFEqual($0, f.strips[0]) ? replacementPeer : $0 })
                }
            }
            f.routingRead = { element, attribute in
                if matchingOutput, f.routingDestinationPresses == 1, !f.routingLateScopeInjected {
                    if outcome == "matching_output_final_input", CFEqual(element, one), attribute == "AXMenuItemMarkChar" {
                        b.setAttribute(one, "AXMenuItemMarkChar", ""); b.setAttribute(two, "AXMenuItemMarkChar", "✓")
                        f.routingLateScopeInjected = true
                    }
                    if outcome == "matching_output_final_output", f.inputReadAfterOutput,
                       CFEqual(element, physicalOutput), attribute == "AXMenuItemMarkChar" {
                        b.setAttribute(physicalOutput, "AXMenuItemMarkChar", ""); b.setAttribute(outputLeaf, "AXMenuItemMarkChar", "✓")
                        f.routingLateScopeInjected = true
                    }
                }
                if f.inputInverseLeafObserved, f.routingDestinationPresses == 1 {
                    f.inputInverseReadSequence += 1
                    if CFEqual(element, f.window), attribute == kAXDocumentAttribute as String {
                        f.inputInverseLastDocument = f.inputInverseReadSequence
                    }
                    if CFEqual(element, trailingInputMarker), attribute == kAXRoleAttribute as String {
                        f.inputInverseLastInput = f.inputInverseReadSequence
                    }
                }
                if outcome.hasPrefix("inverse_boundary_final_document_"), f.inputInverseLeafObserved,
                   f.routingDestinationPresses == 1, !f.routingLateScopeInjected {
                    if CFEqual(element, f.window), attribute == kAXDocumentAttribute as String {
                        f.inputInverseDocumentRead = true; f.inputInverseDescriptionRead = false
                    }
                    if f.inputInverseDocumentRead, CFEqual(element, input), attribute == kAXDescriptionAttribute as String {
                        f.inputInverseDescriptionRead = true
                    }
                    if f.inputInverseDescriptionRead, CFEqual(element, trailingInputMarker), attribute == kAXRoleAttribute as String {
                        f.inputInverseDocumentRead = false; f.inputInverseDescriptionRead = false
                        f.inputInverseDocumentCandidates += 1
                        // Both popupOwned checks scan the input before and after their owner
                        // checks. The fourth group is the final, deciding pre-action scan;
                        // the first is the earlier refusal control. Neither runs after a write.
                        if f.inputInverseDocumentCandidates == Int(outcome.split(separator: "_").last ?? "") {
                            f.routingLateScopeInjected = true
                            b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                        }
                    }
                }
                // Mutate only after the actual verified forward, at inverse acquisition.
                if !outcome.contains("_final_"), CFEqual(element, output), attribute == kAXDescriptionAttribute as String {
                    injectInverseBoundary()
                }
            }
            f.routingActionNames = { element in
                // A separate witness reaches the actual inverse leaf's capability read.
                if outcome.hasPrefix("inverse_boundary_final_document_"), CFEqual(element, one), f.inputSagaForwardVerified,
                   AccessibilityChannel.inputChangeObserver != nil { f.inputInverseLeafObserved = true }
                else if outcome.contains("_final_"), CFEqual(element, one) { injectInverseBoundary() }
                return nil
            }
            await router.register(SendRemovalSagaResultBoundary(base: f.channel(), journal: journal, mode: boundaryOutcome,
                operation: matchingOutput ? "mixer.set_output_verified" : "mixer.set_input_bus_verified", idempotencyKey: key, afterForward: {
                    f.inputSagaForwardVerified = true
                    switch outcome {
                    case "late_inverse_name":
                        b.setAttribute(f.headers[0], kAXTitleAttribute as String, "External Name")
                    case "composed_name_execution_external_name":
                        b.setAttribute(b.element(1_971_400), kAXDescriptionAttribute as String, "External Name")
                        b.setAttribute(f.headers[0], kAXTitleAttribute as String, "External Name")
                        b.setAttribute(b.element(1_965_711), kAXValueAttribute as String, "External Name")
                    case "late_inverse_input": b.setAttribute(input, kAXDescriptionAttribute as String, "Bus 256")
                    case "late_inverse_project": b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                    case "late_inverse_source": b.setChildren(f.mixer, [f.strips[0]])
                    case "late_inverse_output": b.setAttribute(output, kAXDescriptionAttribute as String, "Bus 2")
                    case "late_inverse_control":
                        let foreign = b.element(1_291_214)
                        b.setButton(foreign, description: "Bus 2", help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 60, height: 20)
                        b.setChildren(foreign, [])
                        b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]).filter { !CFEqual($0, input) } + [foreign])
                    default: return
                    }
                    f.routingLateScopeInjected = true
                }, beforeForward: {
                    if !matchingOutput { f.inputSetterDispatches += 1 }
                    guard canonical, outcome.hasPrefix("dispatch_") else { return }
                    f.routingLateScopeInjected = true
                    if outcome == "dispatch_name" {
                        b.setAttribute(f.headers[0], kAXTitleAttribute as String, "External Name")
                    } else if outcome == "dispatch_focus" {
                        injectForeignInputEditor(f)
                    } else if outcome == "dispatch_peer" {
                        f.inputMenusAtDispatch = f.inputMenuPresses
                        b.setAttribute(b.element(1_291_401), kAXValueAttribute as String, NSNumber(value: 0.4))
                    } else {
                        b.setButton(replacementInput, description: "Bus 1", help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 60, height: 20)
                        b.setChildren(replacementInput, []); b.setActionNames(replacementInput, [kAXPressAction as String])
                        b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]).map { CFEqual($0, input) ? replacementInput : $0 })
                    }
                }, observedOperation: { operation in
                    if matchingOutput, operation == "mixer.set_input_bus_verified" { f.inputSetterDispatches += 1 }
                }, observedResult: { result in
                    let expected = canonical && outcome.hasPrefix("dispatch_") ? "C" : "A"
                    #expect(sharedJSONObject(result.message)?["state"] as? String == expected, "Actual scalar input result: \(result.message)")
                }))
            let dependencies = HandlerDependencies(router: router, cache: cache, targetRegistry: registry,
                poller: StatePoller(axChannel: f.channel(), cache: cache,
                    runtime: .init(hasVisibleWindow: { true }, projectFileReader: .unavailable, keyboardFocus: { .notTextEditing })),
                dialogPresent: { false }, supportBundleExporter: nil, sagaJournal: journal, mutationGate: gate,
                liveTrackNames: { [:] }, verifiedGate: VerifiedOpGate())
            var stepParams: [String: Value] = ["destination": .object(["kind": .string("bus"), "number": .int(2)]),
                "expected_current": .object(["kind": .string("bus"), "number": .int(1)]), "replace_existing": .bool(true)]
            if outcome == "wrong_project" { stepParams["project_ref"] = .string("prj_foreign") }
            let trackReference = try #require(capture.issued?.byRow.first ?? nil)
            let wrongTrackReference = try #require(capture.issued?.byRow.last ?? nil)
            if canonical {
                try await assertCanonicalInputExecution(f, dependencies: dependencies, snapshotID: snapshotID,
                    capture: capture, trackReference: trackReference, key: key, outcome: requestedOutcome)
                return
            }
            let target = outcome == "wrong_target" ? try #require(capture.mixerReference(at: 0))
                : outcome == "wrong_track" ? wrongTrackReference : retiring ? trackReference : reference
            var wire: [String: Value] = ["idempotency_key": .string(key), "steps": .array([.object([
                "operation_id": .string(OperationID.mixerSetInputBusVerified.rawValue), "target_ref": .string(target.rawValue),
                "params": .object(stepParams),
                "expected_inverse": .object(["operation_id": .string(OperationID.mixerSetInputBusVerified.rawValue), "value_parameter": .string("destination")])])])]
            wire["confirmed_plan_hash"] = .string(SagaJournal.planHash(try SagaWire.plan(from: wire)))
            if outcome == "wrong_hash" { wire["confirmed_plan_hash"] = .string(String(repeating: "0", count: 64)) }
            if outcome == "missing_hash" { wire.removeValue(forKey: "confirmed_plan_hash") }
            let preflight = try #require(OperationHandlerRegistry.handler(tool: "logic_system", command: "saga_preflight"))
            let preview = await FeatureFlags.withAdr004MutationSagaForTests(true) { await preflight(dependencies, wire) }
            let previewBody = try #require(sharedJSONObject(sharedToolText(preview)))
            if ["wrong_target", "wrong_track", "wrong_project"].contains(outcome) {
                let ok = try #require(previewBody["ok"] as? Bool)
                #expect(!ok)
                #expect(f.routingDestinationPresses == 0)
                return
            }
            let ok = try #require(previewBody["ok"] as? Bool)
            #expect(ok, "Actual input preflight: \(previewBody)")
            #expect(f.routingDestinationPresses == 0)
            if outcome == "retired_track_changed_input" {
                b.setAttribute(input, kAXDescriptionAttribute as String, "Bus 2")
                b.setAttribute(echo, kAXTitleAttribute as String, "Bus 2")
                b.setAttribute(one, "AXMenuItemMarkChar", ""); b.setAttribute(two, "AXMenuItemMarkChar", "✓")
            }
            if outcome == "retired_track_removed_header" { b.setChildren(f.rail, [f.headers[1]]) }
            let execute = try #require(OperationHandlerRegistry.handler(tool: "logic_system", command: "saga_execute"))
            let result = await FeatureFlags.withAdr004MutationSagaForTests(true) { await execute(dependencies, wire) }
            let body = try #require(sharedJSONObject(sharedToolText(result)))
            if ["wrong_hash", "missing_hash"].contains(outcome) {
                #expect(body["state"] as? String == "C")
                let wrote = try #require(body["write_attempted"] as? Bool)
                #expect(!wrote && f.routingDestinationPresses == 0)
                return
            }
            if ["retired_track_changed_input", "retired_track_removed_header"].contains(outcome) {
                #expect(body["state"] as? String == "C", "Changed original input target: \(body)")
                #expect(f.routingDestinationPresses == 0 && !gate.isHeldByEntitledHolder())
                return
            }
            // Moving the protected read before the final owner check removes the unsafe
            // fourth post-document group. If it is absent, require actual input reads AND
            // a later document check at the real inverse press, not mere non-injection.
            let orderedFinalScope = outcome == "inverse_boundary_final_document_4" && !f.routingLateScopeInjected
            if orderedFinalScope { #expect(f.inputInverseScopeOrderedAtWrite) }
            if !orderedFinalScope && (["no_observer", "lost_observer", "checked_inverse_input"].contains(outcome) || outcome.hasPrefix("late_inverse_") || outcome.hasPrefix("inverse_boundary_") || outcome == "completed") {
                #expect(body["state"] as? String == (outcome == "completed" ? "A" : "B"), "Actual input result: \(body)")
                #expect(body["saga_state"] as? String == (outcome == "completed" ? "completed"
                    : outcome.hasPrefix("inverse_boundary_") || outcome == "checked_inverse_input" ? "compensationFailed" : "rollbackUncertain"))
                #expect(f.routingDestinationPresses == (outcome == "no_observer" ? 0 : 1))
                if outcome.hasPrefix("late_inverse_") || outcome.hasPrefix("inverse_boundary_") || outcome == "checked_inverse_input" { #expect(f.routingLateScopeInjected) }
                let presses = f.routingDestinationPresses
                let replay = await FeatureFlags.withAdr004MutationSagaForTests(true) { await execute(dependencies, wire) }
                let replayBody = try #require(sharedJSONObject(sharedToolText(replay)))
                let duplicate = try #require(replayBody["duplicate"] as? Bool)
                #expect(duplicate)
                #expect(f.routingDestinationPresses == presses && !gate.isHeldByEntitledHolder())
                return
            }
            #expect(body["saga_state"] as? String == "fullyCompensated", "Actual input Saga: \(body)")
            #expect(f.routingDestinationPresses == 2)
            if outcome.hasPrefix("retired_track_peer_") {
                #expect(f.inputReadReplacementPeer == nil,
                    "Do not cancel a redundant input popup between the verified effect and its checked inverse")
            }
            #expect(b.attributeValue(one, "AXMenuItemMarkChar") as? String == "✓")
            #expect(b.attributeValue(two, "AXMenuItemMarkChar") as? String == "")
            if retiring { #expect(f.routingReplacement != nil && f.inputMenuCancels > 2) }
            let readsBeforeReplay = f.inputMenuPresses
            let replay = await FeatureFlags.withAdr004MutationSagaForTests(true) { await execute(dependencies, wire) }
            let replayBody = try #require(sharedJSONObject(sharedToolText(replay)))
            if boundaryOutcome == "cancel" {
                #expect(replayBody["error"] as? String == HonestContract.FailureError.unsupportedState.rawValue)
            } else {
                let duplicate = try #require(replayBody["duplicate"] as? Bool)
                #expect(duplicate)
            }
            #expect(f.routingDestinationPresses == 2 && !gate.isHeldByEntitledHolder())
            #expect(f.inputMenuPresses == readsBeforeReplay, "Replay must not reacquire a native input")
        }
    }

    @Test("A failed final input renewal cannot inherit an earlier restored writer receipt")
    func inputWriterFinalRenewalFailureOverridesEarlierRestoration() async throws {
        let f = try Fixture(), b = f.builder
        let input = b.element(1_291_100), output = b.element(1_291_101)
        let renewed = b.element(1_291_102), finalRetired = b.element(1_291_103)
        let inputRoot = b.element(1_291_104), inputEcho = b.element(1_291_105)
        let busParent = b.element(1_291_106), busMenu = b.element(1_291_107)
        let busOne = b.element(1_291_108), busTwo = b.element(1_291_109)
        let outputRoot = b.element(1_291_110), outputParent = b.element(1_291_111)
        let outputMenu = b.element(1_291_112), outputEcho = b.element(1_291_113), outputLeaf = b.element(1_291_114)
        b.setRole(f.mixer, kAXLayoutAreaRole as String); b.setAttribute(f.mixer, kAXDescriptionAttribute as String, "Mixer")
        let mixerOwner = b.element(1_291_115)
        b.setRole(mixerOwner, kAXGroupRole as String); b.setAttribute(mixerOwner, kAXDescriptionAttribute as String, "Mixer")
        b.setChildren(mixerOwner, [f.mixer])
        b.setChildren(f.window, [f.rail, mixerOwner, b.element(1_965_720)])
        b.setButton(input, description: "Bus 1", help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 60, height: 20)
        b.setButton(output, description: "Stereo Output", help: "Output slot. Choose the channel strip output destination.", x: 0, y: 30, width: 60, height: 20)
        for control in [input, output] { b.setChildren(control, []); b.setActionNames(control, [kAXPressAction as String]) }
        let name = try #require(b.makeAXRuntime().children(f.strips[1]).first)
        b.setChildren(f.strips[1], [name, input, output])
        for strip in [renewed, finalRetired] {
            b.setRole(strip, kAXLayoutItemRole as String)
            b.setAttribute(strip, kAXNumberOfCharactersAttribute as String, 0)
            b.setAttribute(strip, kAXInsertionPointLineNumberAttribute as String, 0)
        }
        for menu in [inputRoot, busMenu, outputRoot, outputMenu] { b.setRole(menu, kAXMenuRole as String) }
        for root in [inputRoot, outputRoot] { b.setActionNames(root, [kAXCancelAction as String]) }
        for (node, title) in [(inputEcho, "Bus 1"), (busParent, "Bus"), (busOne, "Bus 1"), (busTwo, "Bus 2"),
                              (outputParent, "Output"), (outputEcho, "Stereo Output"), (outputLeaf, "Stereo Output")] {
            b.setRole(node, kAXMenuItemRole as String); b.setAttribute(node, kAXTitleAttribute as String, title)
            b.setAttribute(node, kAXEnabledAttribute as String, true); b.setChildren(node, [])
        }
        b.setActionNames(busTwo, [kAXPressAction as String])
        b.setAttribute(inputEcho, "AXMenuItemMarkChar", "✓"); b.setAttribute(busOne, "AXMenuItemMarkChar", "✓")
        for node in [outputEcho, outputLeaf] { b.setAttribute(node, "AXMenuItemMarkChar", "✓") }
        b.setChildren(busMenu, [busOne, busTwo]); b.setChildren(busParent, [busMenu]); b.setChildren(inputRoot, [inputEcho, b.routingMenuLeaf(1_973_991, "No Input"), busParent])
        b.setChildren(outputMenu, [outputLeaf]); b.setChildren(outputParent, [outputMenu])
        b.setChildren(outputRoot, [outputEcho, b.routingMenuLeaf(1_973_992, "No Output"), outputParent])
        f.routingAction = { element, action in
            let source = f.routingReplacement ?? f.strips[1]
            if action == kAXPressAction as String, CFEqual(element, input) || CFEqual(element, output) {
                if CFEqual(element, input) { f.inputMenuPresses += 1 }
                b.setChildren(f.mixer, [f.strips[0], source, CFEqual(element, input) ? inputRoot : outputRoot])
                return true
            }
            if action == kAXPressAction as String, CFEqual(element, busTwo) {
                f.routingDestinationPresses += 1
                b.setAttribute(input, kAXDescriptionAttribute as String, "Bus 2")
                b.setAttribute(inputEcho, kAXTitleAttribute as String, "Bus 2")
                b.setAttribute(busOne, "AXMenuItemMarkChar", ""); b.setAttribute(busTwo, "AXMenuItemMarkChar", "✓")
                b.setChildren(renewed, [name, input, output]); f.routingReplacement = renewed
                b.setChildren(f.mixer, [f.strips[0], renewed]); b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, renewed)
                return true
            }
            if action == kAXCancelAction as String, CFEqual(element, inputRoot) || CFEqual(element, outputRoot) {
                if CFEqual(element, inputRoot) {
                    f.inputMenuCancels += 1
                    if f.inputMenuPresses == 3 {
                        b.setChildren(finalRetired, [name, input, output]); f.routingReplacement = finalRetired
                    }
                }
                let current = f.routingReplacement ?? f.strips[1]
                b.setChildren(f.mixer, [f.strips[0], current])
                b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.routingReplacement == nil ? f.window : current)
                return true
            }
            Issue.record("Only owned input/output popups, Cancel and the exact Bus 2 leaf are allowed"); return false
        }
        f.routingSelection = { _ in
            if f.inputMenuPresses == 3 {
                f.routingLateScopeInjected = true
                b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
            }
        }
        let gate = LogicMutationGate()
        let result = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "set_input_bus_verified", mutationGate: gate) {
            let runtime = f.logic()
            guard let observation = AccessibilityChannel.HeldSelectionAssociation(window: f.window, logic: runtime,
                expectedProject: nil, requiresProjectReference: false) else {
                Issue.record("The original pair must be actually acquired"); return toolTextResult(.error("fixture"))
            }
            let pairs = await observation.observe(referenceIsCurrent: { true }, stoppingWhen: { false }, allHeldHeaders: true)
            guard let pair = pairs.first(where: { CFEqual($0.track.header, f.headers[0]) }), observation.effects.restoration == "restored" else {
                Issue.record("The original selected header must have its actual restored physical pair"); return toolTextResult(.error("fixture"))
            }
            // Stable-source writer entry uses the same nonediting window focus
            // as the existing input-writer fixture; later retirement uses actual HSA focus.
            b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.window)
            return await AXMixerStripBinding.$current.withValue(pair.strip) {
                await AXMixerStripBinding.$outputAssociation.withValue(pair) {
                    toolTextResult(await AccessibilityChannel.setInputBusVerified(params: ["destination": "bus:2", "expected_current": "bus:1", "replace_existing": "true"], runtime: runtime, timing: .immediate))
                }
            }
        }
        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(f.routingDestinationPresses == 1 && f.inputMenuPresses == 3 && f.inputMenuCancels == 2)
        #expect(f.routingLateScopeInjected)
        #expect(body["state"] as? String == "B", "Input writer reached receipt: \(body)")
        let verified = try #require(body["verified"] as? Bool); #expect(!verified)
        let attempted = try #require(body["write_attempted"] as? Bool); #expect(attempted)
        let after = try #require(body["after_acquisition"] as? [String: Any])
        #expect(after["output_checkmark_reads_observed"] as? Int == 2)
        let afterEffects = try #require(after["ui_effects"] as? [String: Any])
        #expect(afterEffects["restoration"] as? String == "not_restored")
        #expect(afterEffects["reason"] as? String == "association_restoration_unverified")
        let effects = try #require(body["ui_effects"] as? [String: Any])
        #expect(effects["restoration"] as? String == "not_restored")
        #expect(effects["reason"] as? String == "association_restoration_unverified")
    }

    @Test(arguments: [1, 256], ["paired", "selected_child", "public_input_unrequested_peer"])
    func inputBusRenewsRetiredSourceThroughOriginalCapturedHeader(number: Int, condition: String) async throws {
        try await assertInputBusRenewal(number: number, condition: condition)
    }

    @Test(arguments: [1, 256])
    func registeredRoutingCapturePublishesRenewedInputReceiver(number: Int) async throws {
        try await assertInputBusRenewal(number: number, condition: "paired", graph: true)
    }

    @Test("Owned input Cancel may retire the focused strip while retaining its old focus CF")
    func registeredInputRecoveryStartsFromRetiredOriginalFocus() async throws {
        try await assertInputBusRenewal(number: 1, condition: "retired_original_focus", graph: true)
    }

    @Test("Input renewal restores pre-popup geometry, not a transient post-Cancel layout")
    func registeredInputGraphKeepsItsPrePopupGeometry() async throws {
        try await assertInputBusRenewal(number: 1, condition: "transient_cancel_geometry", graph: true)
    }

    @Test("Input intent assessment reuses the renewed original pair and checked input, not its label",
          arguments: [1, 256])
    func canonicalInputAssessmentUsesItsActualCapturedPair(desired: Int) async throws {
        try await assertInputBusRenewal(number: 256, condition: "paired", graph: true, inputGoal: desired)
    }

    @Test("An owned input renewal retains exact source authority for later checked output acquisition")
    func registeredInputRenewalPreservesLaterCheckedOutput() async throws {
        try await assertInputBusRenewal(number: 1, condition: "paired", graph: true, readOutputAfterRenewal: true)
    }

    @Test("A restored input popup cannot hide its later original-header inverse failure",
          arguments: ["healthy", "peer_retired", "unrequested_peer", "unrequested_peer_changed"])
    func selectedInputCaptureReportsItsActualRenewalRestoration(_ outcome: String) async throws {
        try await assertInputBusRenewal(number: 1, condition: "cold_rail_input_\(outcome)", graph: true)
    }

    @Test func registeredReceiverKeepRenewsOnlyItsOriginallyCapturedHeader() async throws {
        try await assertInputBusRenewal(number: 1, condition: "paired", graph: true, keep: true)
    }

    @Test(arguments: ["replaced_header", "foreign_project", "foreign_focus", "partial_restore",
                      "deciding_read", "deciding_control_replaced", "renewed_label_changed"])
    func registeredReceiverKeepRefusesLostOriginalRenewal(condition: String) async throws {
        try await assertInputBusRenewal(number: 1, condition: condition, graph: true, keep: true)
    }

    @Test(arguments: ["force_fresh_surviving_source", "force_fresh_retired_source", "force_fresh_missing_pair",
                      "force_fresh_wrong_pair", "force_fresh_changed_label", "force_fresh_foreign_project",
                      "force_fresh_rail_retired_source", "force_fresh_rail_surviving_source"])
    func requestedInputRefreshNeedsItsActualOriginalHeader(_ condition: String) async throws {
        try await assertInputBusRenewal(number: 1, condition: condition)
    }

    @Test(arguments: [1, 256])
    func registeredInputGraphDoesNotReadRetiredControlsAfterFocusMoves(number: Int) async throws {
        try await assertInputBusRenewal(number: number, condition: "retirement_census_lag", graph: true)
    }

    @Test func registeredPairedInputGraphDoesNotOpenAnUnpairedAuxPopup() async throws {
        try await assertInputBusRenewal(number: 256, condition: "unpaired_bus", graph: true)
    }

    @Test(arguments: [1, 256])
    func registeredInputGraphUsesActualRenewalCensusWithoutRetargetingOldAssociations(number: Int) async throws {
        try await assertInputBusRenewal(number: number, condition: "whole_census_retirement", graph: true)
    }

    @Test func registeredInputGraphKeepsOnlyTheSurvivingSecondRenewal() async throws {
        try await assertInputBusRenewal(number: 1, condition: "two_input_retirements", graph: true)
    }

    @Test(arguments: ["missing_pair", "replaced_header", "foreign_project", "foreign_focus", "partial_restore",
                      "deciding_read", "deciding_control_replaced", "popup_still_open", "unselected_pair", "navigation_disabled",
                      "whole_census_late_reorder"])
    func registeredInputGraphRefusesLostRenewalAuthority(condition: String) async throws {
        try await assertInputBusRenewal(number: 1, condition: condition, graph: true)
    }

    @Test func inputBusRenewsCapturedTargetWhileAnotherTrackIsSelected() async throws {
        try await assertInputBusRenewal(number: 1, condition: "unselected_pair")
    }

    @Test func inputBusRenewalReacquiresExpiredRetainedPairThroughPublicGate() async throws {
        try await assertInputBusRenewal(number: 1, condition: "missing_pair")
    }

    @Test func inputBusRenewalAcceptsRedrawnSameInputSlot() async throws {
        try await assertInputBusRenewal(number: 1, condition: "deciding_control_replaced")
    }

    @Test(arguments: ["replaced_header", "foreign_project", "foreign_focus", "partial_restore", "deciding_read", "deciding_endpoint_changed", "popup_still_open"])
    func inputBusRenewalRefusesLostOriginalAuthority(condition: String) async throws {
        try await assertInputBusRenewal(number: 1, condition: condition)
    }

    @Test func retiredMixerFocusLandsOnOwnerBeforeProof() throws {
        let f = try Fixture(), b = f.builder
        f.enableControlSelection()
        let pane = b.element(1_965_881), dead = b.element(1_965_995)
        b.setRole(pane, kAXGroupRole as String)
        b.setAttributeSettable(pane, kAXValueAttribute as String, false)
        b.setRole(f.mixer, kAXLayoutAreaRole as String)
        for element in [pane, f.mixer] { b.setAttribute(element, kAXDescriptionAttribute as String, "Mixer") }
        b.setChildren(pane, [f.mixer])
        b.setChildren(f.window, [f.rail, pane, b.element(1_965_720)])
        b.setRole(dead, kAXLayoutItemRole as String)
        b.setAttribute(dead, kAXDescriptionAttribute as String, "Duplicate")
        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, dead)
        b.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, true)
        f.routingSetter = { element, key, _ in
            guard key == kAXFocusedAttribute as String else { return nil }
            f.focusRestorationWrites.append(element)
            b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, pane)
            return true
        }
        f.routingReadResult = { element, key in
            if CFEqual(element, dead), key == kAXWindowAttribute as String {
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            guard CFEqual(element, pane), ["AXValue", "AXSelectedText", "AXNumberOfCharacters",
                "AXInsertionPointLineNumber"].contains(key) else { return nil }
            return .failure(.init(raw: AXError.noValue.rawValue))
        }
        let document = try #require(b.attributeValue(f.window, kAXDocumentAttribute as String) as? String)
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "mixer.set_send_output_verified"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try OperationTraceContext.$current.withValue(context) {
            var effects = SessionPopulationObservation.UIEffects()
            let held = AccessibilityChannel.HeldSelectionAssociation.enteringSelection(window: f.window, logic: f.logic(),
                expectedProject: nil, requiresProjectReference: false,
                retainedMixerSource: .init(window: f.window, mixer: f.mixer, strip: f.strips[0], document: document),
                mayMove: { true }, effects: &effects)
            let association = try #require(held)
            #expect(CFEqual(association.originalFocus, pane))
            #expect(f.focusRestorationWrites.count == 1 && CFEqual(f.focusRestorationWrites[0], f.strips[1]))
            #expect(f.selections.isEmpty && f.mixerSelectionWrites.isEmpty)
            let result = AccessibilityChannel.reportingMixerFocus(effects, in: .success("{}"))
            let receipt = try #require(decodedJSONObject(result.message)?["ui_effects"] as? [String: Any])
            #expect(receipt["changed"] as? [String] == ["keyboard_focus_replacement"])
        }
    }

    @Test(arguments: ["dead", "window", "passive", "passive window", "editor", "foreign", "stuck", "stuck window", "unreadable"])
    func retiredMixerFocusBeforeInspection(_ profile: String) async throws {
        let f = try Fixture()
        f.enableControlSelection()
        // LB-244: with no element in focus Logic names the window.
        let window = profile.hasSuffix("window")
        let focus = window ? f.window : f.builder.element(1_965_995)
        if !window { f.builder.setRole(focus, profile == "editor" ? kAXTextFieldRole as String : kAXLayoutItemRole as String) }
        if profile != "editor", !window {
            f.builder.setAttribute(focus, kAXDescriptionAttribute as String, "Duplicate")
        }
        if profile == "foreign" {
            f.builder.setAttribute(focus, kAXWindowAttribute as String, f.builder.element(1_965_996))
        }
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, focus)
        f.builder.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, true)
        f.focusRestorationAckOnly = profile.hasPrefix("stuck")
        if profile == "unreadable" { f.fault = "selected_child_unreadable" }

        let passive = profile.hasPrefix("passive"), lands = profile == "dead" || profile == "window"
        let body = try await inspect(f, navigation: !passive)
        let rows = (body["associations"] as? [String: Any])?["rows"] as? [[String: Any]] ?? []
        if passive {
            let gaps = try #require((body["associations"] as? [String: Any])?["unresolved"] as? [[String: Any]])
            #expect(gaps.first?["reason"] as? String == "select_a_track_or_allow_ui_navigation")
        }
        let attempted = lands || profile.hasPrefix("stuck")
        #expect(f.focusRestorationWrites.count == (attempted ? 1 : 0))
        #expect(f.mixerSelectionWrites.isEmpty)
        if attempted {
            let target = try #require(f.focusRestorationWrites.first)
            #expect(CFEqual(target, f.strips[1]))
            let effects = try #require(body["ui_effects"] as? [String: Any])
            let attempts = try #require(effects["attempted"] as? [String])
            let changes = try #require(effects["changed"] as? [String])
            #expect(attempts.filter { $0 == "mixer_focus_reacquisition" }.count == 1)
            #expect(changes.filter { $0 == "keyboard_focus_replacement" }.count == (lands ? 1 : 0))
        }
        if lands {
            #expect(rows.count == 2)
            #expect(f.selections == [1, 0])
        } else {
            #expect(rows.isEmpty)
            #expect(f.selections.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func heldWindowScopeUsesFreshTitleDocumentBatchOnlyOnCapableRuntimes(bulk: Bool) async throws {
        let f = try Fixture()
        f.useBulkReads = bulk
        let body = try await inspect(f)
        let rows = try #require((body["associations"] as? [String: Any])?["rows"] as? [[String: Any]])
        #expect(rows.count == 2 && f.selections == [1, 0])
        #expect(bulk ? f.windowScopeBatchCalls > 0 : f.windowScopeBatchCalls == 0)
    }

    @Test("One selected-child custody decision coalesces only its two app-window reads",
          arguments: [false, true])
    func selectedChildWindowCustodyUsesOneFreshBatch(bulk: Bool) async throws {
        let f = try Fixture(withViewport: true)
        f.useBulkReads = bulk
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[0]])
        f.routingReadResult = { element, attribute in
            if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute].map({ $0 as String }).contains(attribute) {
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            return nil
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let scalarDefault = AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false)
            #expect(scalarDefault == nil, "Request-owned rail entry must not change scalar/default acquisition")
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false,
                allowsSelectedChildRailEntry: true))
            f.windowCustodyBatchCalls = 0; f.windowCustodySingleReads = 0
            #expect(association.permitsRead())
            #expect(f.windowCustodyBatchCalls == (bulk ? 1 : 0))
            #expect(f.windowCustodySingleReads == (bulk ? 0 : 4))
            #expect(f.selections.isEmpty && f.focusRestorationWrites.isEmpty)
        }
    }

    @Test("Selected-child app-window custody refuses bad values and a later document change",
          arguments: ["absent", "main_type", "focused_type", "foreign_main", "foreign_focused", "late_document", "failure", "short"])
    func selectedChildWindowCustodyRetainsRefusals(fault: String) async throws {
        let f = try Fixture(withViewport: true)
        f.useBulkReads = true
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[0]])
        f.routingReadResult = { element, attribute in
            if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute].map({ $0 as String }).contains(attribute) {
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            return nil
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false,
                allowsSelectedChildRailEntry: true))
            f.windowCustodyBatchCalls = 0
            f.windowCustodyFault = fault
            #expect(!association.permitsRead())
            #expect(f.windowCustodyBatchCalls > 0)
            #expect(f.selections.isEmpty && f.focusRestorationWrites.isEmpty)
        }
    }

    @Test(arguments: ["failure", "short", "title_type", "document_type",
                      "foreign_title", "foreign_document", "document_after_batch"])
    func failedFreshWindowScopeBatchOrLaterDocumentChangeCannotAuthorizeSelection(fault: String) async throws {
        let f = try Fixture()
        f.useBulkReads = true
        f.windowScopeBatchFault = fault
        let body = try await inspect(f)
        #expect(f.windowScopeBatchCalls > 0)
        #expect(f.selections.isEmpty)
        let rows = (body["associations"] as? [String: Any])?["rows"] as? [[String: Any]]
        #expect((rows?.count ?? 0) == 0)
    }

    @Test(arguments: [false, true])
    func unchangedHeldMixerFocusRefusesAssociationButRestoresOwnedSelection(bulk: Bool) async throws {
        let f = try Fixture()
        f.useBulkReads = bulk
        f.fault = "unchanged_focus"
        let body = try await inspect(f)
        #expect(f.selections == [1, 0], "Actual Logic can change the held rail selection without changing its original passive Mixer focus")
        let selected = try #require(f.builder.attributeValue(f.headers[0], kAXSelectedAttribute as String) as? Bool)
        #expect(selected)
        let rows = (body["associations"] as? [String: Any])?["rows"] as? [[String: Any]]
        #expect((rows?.count ?? 0) == 0, "An unchanged physical focus proves no track-to-strip pair")
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        #expect(f.presentationCensusReads == 2, "A refused association publishes no population; do not repeat a whole native acquisition after its verified cleanup")
        let focus: AXUIElement = try #require(AXHelpers.getAttribute(f.app, kAXFocusedUIElementAttribute as String,
            runtime: f.builder.makeAXRuntime()))
        #expect(CFEqual(focus, f.strips[1]))
    }

    @Test func delayedOwnMixerFocusPublishesPairsAndRestoresOriginalSelection() async throws {
        let f = try Fixture()
        f.fault = "delayed_own_focus"
        let body = try await inspect(f)
        #expect(f.delayedOwnFocusRead, "The first post-selection read must actually return the original held focus")
        #expect(f.selections == [1, 0])
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        let rows = try #require((body["associations"] as? [String: Any])?["rows"] as? [[String: Any]])
        let tracks = try #require((body["tracks"] as? [String: Any])?["rows"] as? [[String: Any]])
        let strips = try #require((body["strips"] as? [String: Any])?["rows"] as? [[String: Any]])
        #expect(rows.count == 2)
        for row in rows {
            let index = try #require(row["track_index"] as? Int)
            #expect(row["track_ref"] as? String == tracks[index]["track_ref"] as? String)
            #expect(row["mixer_strip_ref"] as? String == strips[1 - index]["mixer_strip_ref"] as? String)
        }
        let selected = try #require(f.builder.attributeValue(f.headers[0], kAXSelectedAttribute as String) as? Bool)
        #expect(selected)
        let focus: AXUIElement = try #require(AXHelpers.getAttribute(f.app, kAXFocusedUIElementAttribute as String,
            runtime: f.builder.makeAXRuntime()))
        #expect(CFEqual(focus, f.strips[1]))
    }

    @Test func ownedMixerFocusMayLandAfterMoreThanFourSettlementAttempts() async throws {
        let f = try Fixture()
        f.delayedOwnFocusDuration = .milliseconds(350)
        let started = ContinuousClock.now
        let body = try await inspect(f)
        #expect(f.delayedOwnFocusUntil != nil)
        #expect(started.duration(to: .now) >= .milliseconds(350),
            "Exercise an owned focus landing beyond the former four-attempt settlement window")
        #expect(f.selections == [1, 0])
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        let rows = try #require((body["associations"] as? [String: Any])?["rows"] as? [[String: Any]])
        #expect(rows.count == 2)
    }

    @Test func anOwnedFocusThatNeverSettlesRemainsBoundedAndPublishesNoPair() async throws {
        let f = try Fixture()
        f.delayedOwnFocusDuration = .seconds(30)
        let started = ContinuousClock.now
        let body = try await inspect(f)
        #expect(started.duration(to: .now) < .seconds(3),
            "An exact held focus may settle late, but it never grants an unbounded wait")
        #expect(f.selections == [1, 0], "Restore without visiting an unrequested peer")
        let rows = (body["associations"] as? [String: Any])?["rows"] as? [[String: Any]] ?? []
        #expect(rows.isEmpty, "An unchanged challenge focus remains cleanup evidence only")
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
    }

    @Test func transientOwnedViewportUnreadAfterSelectionSettlesBeforeAdvancing() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.transientViewportValueFailures = 1
        f.routingReadResult = { element, attribute in
            if f.selections.last == 2, CFEqual(element, f.scroll),
               attribute == kAXValueAttribute as String, f.transientViewportValueFailures > 0 {
                f.transientViewportValueFailures -= 1
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            }
            return nil
        }
        let body = try await inspect(f)
        #expect(f.transientViewportValueFailures == 0)
        #expect(f.selections == [1, 2, 3, 0])
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        let rows = try #require((body["associations"] as? [String: Any])?["rows"] as? [[String: Any]])
        #expect(rows.count == 4)
    }
}
