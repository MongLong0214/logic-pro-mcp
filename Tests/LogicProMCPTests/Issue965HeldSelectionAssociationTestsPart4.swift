@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

extension Issue965HeldSelectionAssociationTests {
    func assertOccupiedSingleSendRenewal(_ fault: String? = nil, existingBus: Bool = false,
                                               removing: Bool = false, restoring: Bool = false,
                                               inverseFault: String? = nil, survivingSource: Bool = false,
                                               emptyModeMenu: Bool = false, observeRemoval: Bool = false,
                                               readRestored: String? = nil, sagaMode: String? = nil,
                                               inspectSendWitness: String? = nil,
                                               noOpDestination: OutputAssignment? = nil,
                                               bypassMode: String? = nil,
                                               bypassBoundary: BypassCensusBoundary? = nil,
                                               levelMode: String? = nil,
                                               freshEmpty: String? = nil, freshAfterTargetReads: Int? = nil,
                                               recordFreshFinalPeerRead: (@Sendable (Int) -> Void)? = nil,
                                               modeCommand: String? = nil,
                                               modePeerBoundary: ModePeerBoundary? = nil,
                                               modeSaga: String? = nil,
                                               modeEffectBoundary: ModeEffectBoundary? = nil,
                                               levelSaga: String? = nil,
                                               creationSaga: String? = nil,
                                               canonicalSend: String? = nil,
                                               canonicalPhysical: Bool = false,
                                               canonicalBus: Bool = false,
                                               canonicalBusChange: Bool = false,
                                               canonicalBusStereoReturn: Bool = false,
                                               canonicalBusReceiverFault: String? = nil,
                                               inverseHelpRole: Int = 1,
                                               canonicalName: Bool = false,
                                               combinedOutputSend: String? = nil,
                                               stableDestinationControls: Bool = false,
                                               stableDestinationBulkReads: Bool = false,
                                               coupledMixerName: Bool = false,
                                               inverseNameMenu: Bool = false,
                                               inverseNameFault: String? = nil,
                                               delayedMixerName: String? = nil,
                                               mixerNameAfterInputRead: String? = nil,
                                               expireInspectionBeforeSendDispatch: Bool = false,
                                               expireInspectionBeforeSendRead: Bool = false,
                                               freshPhysicalReturn: Bool = false,
                                               freshBusStereoReturn: Bool = false,
                                               canonicalMatching: Bool = false,
                                               matchingFault: String? = nil,
                                               sendGeometry: Bool = false,
                                               auxCreation: Bool = false,
                                               decidingSendFault: String? = nil,
                                               scopedInputAdditionalWindow: Bool = false,
                                               captureInputReadScope: String? = nil,
                                               measureNamedBusPreInput: Bool = false,
                                               measureChangedPermissionCensus: Bool = false,
                                               singleInverseWriterPopup: Bool = false,
                                               measureInverseAssociations: Bool = false,
                                               measureForwardAssociations: Bool = false,
                                               forwardNameMovesFocus: Bool = false,
                                               initialNameRailFocus: Bool = false,
                                               peerDisplayHydration: Bool = false,
                                               peerDisplaySecondSampleFault: String? = nil,
                                               restoredNameCaption: RestoredNameCaptionScenario? = nil) async throws {
        func assertTerminalAssociationRefusal(_ body: [String: Any]) throws {
            let hint = try #require(body["hint"] as? String)
            #expect(!hint.localizedCaseInsensitiveContains("acquire"))
            #expect(!hint.localizedCaseInsensitiveContains("inspection"))
            #expect(!hint.localizedCaseInsensitiveContains("retry"))
            #expect(try #require(body["terminal"] as? Bool))
            #expect(try #require(body["terminal_scope"] as? String) == "mcp_request_only")
            #expect(!(try #require(body["safe_to_retry"] as? Bool)))
            #expect(try #require(body["automatic_precondition_attempts_exhausted"] as? Bool))
            #expect(!(try #require(body["human_intervention_required"] as? Bool)))
            #expect(try #require(body["human_intervention_requests"] as? Int) == 0)
            #expect(try #require(body["human_dependent_transitions"] as? Int) == 0)
        }
        func run() async throws {
            let f = try Fixture(fourTracks: measureInverseAssociations || measureForwardAssociations), b = f.builder
            let hydrationPeer = peerDisplayHydration ? b.element(1_971_800) : nil
            let hydrationInput = b.element(1_971_801), hydrationOutput = b.element(1_971_802)
            defer {
                if measureForwardAssociations {
                    #expect(f.routingBusLeafPresses == [2] && f.routingDestinationPresses == 1,
                        "The real occupied Send Bus leaf must execute exactly once")
                    #expect(f.routingForwardSelections == [1, 0],
                        "Verify the actual source and checked receiver without unrelated post-write headers")
                }
                if measureChangedPermissionCensus {
                    #expect(f.routingChangedSendPublished, "Every measured case must reach the actual native effect publisher")
                }
            }
            let inverseInputReadRenewal = canonicalBusReceiverFault?.hasPrefix("physical_source_inverse_read_renewal") == true
            let sourceInputReadRenewal = canonicalBusReceiverFault == "physical_source_read_renewal" || inverseInputReadRenewal
            f.measureNamedBusPreInput = measureNamedBusPreInput
            if stableDestinationBulkReads { f.useBulkReads = true }
            if decidingSendFault == "late_leaf_refusal" { f.useBulkReads = true }
            let nameField = b.element(1_971_400)
            let inverseEditor = b.element(1_971_402), renameItem = b.element(1_971_406)
            if canonicalName {
                restoredNameCaption?.prepare(f)
                // No real AX activation or mouse fallback from an injected fixture.
                f.routingMenuRename = true
                b.setRole(nameField, kAXTextFieldRole as String)
                b.setAttribute(nameField, kAXDescriptionAttribute as String, "Duplicate")
                b.setAttribute(nameField, kAXValueAttribute as String, "0")
                b.setAttribute(nameField, kAXWindowAttribute as String, f.window)
                b.setChildren(nameField, [])
                b.setChildren(f.headers[0], [nameField])
                if inverseNameMenu {
                    try f.configureOriginalPlateClick()
                    b.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, true)
                    b.setAttributeSettable(f.rail, kAXValueAttribute as String, false)
                    let bar = b.element(1_971_403), trackMenu = b.element(1_971_404), menu = b.element(1_971_405)
                    for (node, role) in [(bar, kAXMenuBarRole), (trackMenu, kAXMenuBarItemRole),
                        (menu, kAXMenuRole), (renameItem, kAXMenuItemRole), (inverseEditor, kAXTextFieldRole)] {
                        b.setRole(node, role as String)
                    }
                    b.setAttribute(trackMenu, kAXTitleAttribute as String, AXLocalePolicy.trackMenuBar.canonical)
                    b.setAttribute(renameItem, kAXTitleAttribute as String, AXLocalePolicy.renameTrackMenuItem.canonical)
                    b.setChildren(bar, [trackMenu]); b.setChildren(trackMenu, [menu]); b.setChildren(menu, [renameItem])
                    b.setAttribute(f.app, kAXMenuBarAttribute as String, bar)
                    b.setAttribute(inverseEditor, kAXWindowAttribute as String, f.window)
                    // The actual menu editor is parented by, but not exported in, the original rail.
                    b.setAttribute(inverseEditor, kAXParentAttribute as String, f.rail)
                    b.setAttributeSettable(inverseEditor, kAXValueAttribute as String, true)
                    b.setChildren(inverseEditor, [])
                    f.routingNameReturn = {
                        guard let name = b.attributeValue(inverseEditor, kAXValueAttribute as String) as? String else { return false }
                        f.routingNameConfirms += 1
                        b.setAttribute(nameField, kAXDescriptionAttribute as String, name)
                        b.setAttribute(f.headers[0], kAXTitleAttribute as String, name)
                        b.setAttribute(b.element(1_965_711), kAXValueAttribute as String, name)
                        b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
                        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
                        return true
                    }
                }
                f.routingSetter = { element, attribute, value in
                    if inverseNameMenu, CFEqual(element, inverseEditor), attribute == kAXValueAttribute as String,
                       let name = value as? String {
                        f.routingNameWrites.append(name)
                        b.setAttribute(inverseEditor, kAXValueAttribute as String, name)
                        return true
                    }
                    guard CFEqual(element, nameField), attribute == kAXValueAttribute as String,
                          let name = value as? String else { return nil }
                    if inverseNameMenu, f.routingDestinationPresses == 2 { return false }
                    f.routingNameWrites.append(name)
                    b.setAttribute(nameField, kAXDescriptionAttribute as String, name)
                    b.setAttribute(nameField, kAXValueAttribute as String, name)
                    b.setAttribute(f.headers[0], kAXTitleAttribute as String, name)
                    if coupledMixerName { b.setAttribute(b.element(1_965_711), kAXValueAttribute as String, name) }
                    restoredNameCaption?.nameWritten(f, name: name)
                    if mixerNameAfterInputRead != nil, f.routingNamePropagatedDuringInputRead {
                        // Once the actual name has propagated, a later owned
                        // rename affects this same source, including its redraw.
                        b.setAttribute(b.element(1_965_711), kAXValueAttribute as String, name)
                        b.setAttribute(b.element(1_965_2608), kAXValueAttribute as String, name)
                    }
                    return true
                }
            }
            let inspectTypedMode = inspectSendWitness?.hasPrefix("typed_mode") == true
            let projectionWitness = inspectSendWitness.map {
                $0.hasPrefix("typed_mode_projection_") ? String($0.dropFirst("typed_mode_".count)) : $0
            }
            let mixerOwner = b.element(1_965_2599)
            b.setRole(mixerOwner, kAXGroupRole as String); b.setAttribute(mixerOwner, kAXDescriptionAttribute as String, "Mixer")
            b.setRole(f.mixer, kAXLayoutAreaRole as String); b.setAttribute(f.mixer, kAXDescriptionAttribute as String, "Mixer")
            let windowChildren = b.makeAXRuntime().children(f.window)
            b.setChildren(mixerOwner, [f.mixer])
            b.setChildren(f.window, windowChildren.map { CFEqual($0, f.mixer) ? mixerOwner : $0 })
            let captureNow = ContinuousClock.now
            let cache = StateCache(sessionCaptureNow: {
                if expireInspectionBeforeSendRead, !f.routingNameWrites.isEmpty,
                   SendRemovalSagaAdapter.checkedSourcePair == nil {
                    f.inspectionExpiredBeforeSendRead = true
                    f.expireRetainedCapture = true
                }
                if expireInspectionBeforeSendDispatch, !f.routingNameWrites.isEmpty,
                   SendRemovalSagaAdapter.checkedSourcePair != nil {
                    // Expire at the actual admitted Send dispatch, after its
                    // independent before-read, regardless of earlier lookup count.
                    f.captureExpiredAtCheckedSendDispatch = true
                    f.expireRetainedCapture = true
                }
                return f.expireRetainedCapture ? captureNow.advanced(by: StateCache.sessionCaptureLifetime) : captureNow
            }), registry = TargetRegistry()
            let replacement = b.element(1_965_2600), root = b.element(1_965_2601)
            let restoredSource = b.element(1_965_2700)
            let echo = b.element(1_965_2602), mode = b.element(1_965_2603)
            let parent = b.element(1_965_2604), menu = b.element(1_965_2605)
            let stereo = b.element(1_965_2606), destination = b.element(1_965_2607)
            let competitor = b.element(1_965_2720), leafChild = b.element(1_965_2721)
            let preFader = b.element(1_965_2771), postPan = b.element(1_965_2772), independentPan = b.element(1_965_2773)
            let lateRemovalChoice = removing && fault?.hasPrefix("late_") == true
            func send(_ base: Int) -> [AXUIElement] {
                let anchor = b.element(base), group = b.element(base + 1), bypass = b.element(base + 2)
                let list = b.element(base + 3), level = b.element(base + 4)
                b.setButton(anchor, description: "send button", help: "Send slot. Route signal.", x: 0, y: 0, width: 1, height: 1)
                b.setChildren(anchor, [])
                b.setRole(group, kAXGroupRole as String)
                b.setAttribute(group, kAXDescriptionAttribute as String, "not an endpoint identity")
                b.setRole(bypass, kAXCheckBoxRole as String); b.setAttribute(bypass, kAXValueAttribute as String, 0)
                b.setChildren(bypass, [])
                b.setButton(list, description: "list", x: 0, y: 0, width: 1, height: 1)
                b.setChildren(list, []); b.setActionNames(list, [kAXPressAction as String])
                b.setChildren(group, [bypass, list])
                b.setRole(level, kAXSliderRole as String)
                b.setAttribute(level, kAXHelpAttribute as String, "Send Level knob. Set level.")
                b.setAttribute(level, kAXValueAttribute as String, 0); b.setChildren(level, [])
                return [anchor, group, level]
            }
            let originalSend = send(1_965_2620), renewedSend = send(1_965_2640), extraSend = send(1_965_2660)
            b.setButton(b.element(1_965_2970), description: "send button", help: "Send slot. Route signal.",
                x: 0, y: 0, width: 1, height: 1)
            b.setChildren(b.element(1_965_2970), [])
            if freshEmpty != nil || modeCommand != nil || inspectTypedMode { f.useBulkReads = true }
            if levelMode != nil {
                func configureLevelMode() async throws {
                    f.useBulkReads = true
                    let knob = b.element(1_965_2624), editor = b.element(1_965_2800), field = b.element(1_965_2801)
                    b.setFrame(knob, x: 20, y: 30, width: 40, height: 20)
                    b.setAttribute(knob, kAXValueDescriptionAttribute as String, "-∞")
                    b.setAttribute(knob, kAXWindowAttribute as String, f.window)
                    b.setRole(editor, kAXWindowRole as String); b.setChildren(editor, [field])
                    b.setRole(field, kAXTextFieldRole as String); b.setChildren(field, [])
                    b.setAttribute(field, kAXWindowAttribute as String, editor)
                    b.setAttributeSettable(field, kAXValueAttribute as String, true)
                    b.setAttribute(field, kAXValueAttribute as String, "-∞")
                    b.setAttribute(editor, kAXTitleAttribute as String, "")
                    f.routingLevelHit = knob
                    f.routingSetter = { element, attribute, value in
                        guard CFEqual(element, field), attribute == kAXValueAttribute as String else { return nil }
                        guard let text = value as? String else { Issue.record("No raw knob setter"); return false }
                        f.routingLevelWrites.append(text)
                        if levelMode != "setter_ack_only" { b.setAttribute(field, attribute, text) }
                        return true
                    }
                    @Sendable func finishLevelCommit() {
                        let text = b.attributeValue(field, kAXValueAttribute as String) as? String ?? ""
                        if levelMode != "commit_ack_only" {
                            b.setAttribute(knob, kAXValueAttribute as String, text == "-∞" ? 0 : 123456)
                            b.setAttribute(knob, kAXValueDescriptionAttribute as String, text)
                        }
                        if levelMode == "source_lost_after" { b.setChildren(f.mixer, [f.strips[0]]) }
                        if levelMode == "route_changed_after" {
                            b.setAttribute(echo, kAXTitleAttribute as String, "Output 3-4")
                            b.setAttribute(stereo, "AXMenuItemMarkChar", "")
                            b.setAttribute(destination, "AXMenuItemMarkChar", "✓")
                        }
                        b.setAttribute(f.app, kAXWindowsAttribute as String, [f.window])
                        b.setAttribute(f.app, kAXFocusedWindowAttribute as String, f.window)
                        // Logic 13 leaves the focus on the Mixer's selected strip after the editor closes.
                        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String,
                            levelMode == "first_click_selected_child_focus" ? f.strips[0] : f.strips[1])
                        f.routingLevelCommitPending = false
                    }
                    f.routingLevelMouse = .init(postMouseEvent: { type, _, count in
                        guard type == .leftMouseDown || type == .leftMouseUp else { Issue.record("Only paired click"); return false }
                        if type == .leftMouseUp {
                            f.routingLevelClicks.append(count)
                            if count == 1 { f.routingLevelPairExpired = false }
                            if levelMode == "incomplete_up" { return false }
                            if count == 1, levelMode?.hasPrefix("first_click_") == true,
                               levelMode != "first_click_deferred_source_focus" {
                                f.routingLateScopeInjected = true
                                b.setAttribute(f.app, kAXFocusedUIElementAttribute as String,
                                    ["first_click_foreign_focus", "first_click_selected_child_focus",
                                     "first_click_selected_child_moved"].contains(levelMode ?? "") ? f.strips[0] : f.strips[1])
                                if levelMode == "first_click_selected_child_moved" {
                                    b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
                                }
                                if levelMode == "first_click_document" {
                                    b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                                }
                                if levelMode == "first_click_control" {
                                    b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]).filter { !CFEqual($0, knob) })
                                }
                                if levelMode == "first_click_play" {
                                    b.setAttribute(b.element(1_965_721), kAXValueAttribute as String, 1)
                                }
                                if levelMode == "first_click_knob_window" {
                                    b.setAttribute(knob, kAXWindowAttribute as String, b.element(1_965_2897))
                                }
                                if levelMode == "first_click_window_type" {
                                    b.setAttribute(knob, kAXWindowAttribute as String, "not a native window")
                                }
                                if levelMode == "first_click_population" { b.setChildren(f.mixer, [f.strips[1]]) }
                            }
                            if count == 2, levelMode != "no_editor",
                               !(["slow_pair", "slow_transport_pair"].contains(levelMode ?? "") && f.routingLevelPairExpired) {
                                let display = b.attributeValue(knob, kAXValueDescriptionAttribute as String) as? String ?? ""
                                b.setAttribute(field, kAXValueAttribute as String, display == "-6.0" ? "-6" : display == "-95.0" ? "-95" : display)
                                b.setAttribute(f.app, kAXWindowsAttribute as String, [f.window, editor])
                                if levelMode == "return_window_before_fields_retired_peer" {
                                    b.setAttribute(f.app, kAXWindowsAttribute as String,
                                        [f.window, b.element(1_965_2892), editor])
                                }
                                b.setAttribute(f.app, kAXFocusedWindowAttribute as String, editor)
                                b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, field)
                                switch levelMode {
                                case "editor_foreign":
                                    f.routingLateScopeInjected = true
                                    b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, b.element(1_965_2899))
                                case "editor_window":
                                    f.routingLateScopeInjected = true
                                    b.setAttribute(field, kAXWindowAttribute as String, f.window)
                                case "editor_value":
                                    f.routingLateScopeInjected = true
                                    b.setAttribute(field, kAXValueAttribute as String, "-95")
                                default: break
                                }
                            }
                        }
                        return true
                    }, postKeyEvent: { key in
                        guard key == 36 else { Issue.record("No fallback key"); return false }
                        f.routingLevelCommits += 1
                        if levelMode?.hasPrefix("deferred") == true || levelMode?.hasPrefix("return_window") == true {
                            f.routingLevelCommitPending = true
                            f.routingLevelPendingFieldReads = 0
                            switch levelMode {
                            case "deferred_foreign":
                                let foreign = b.element(1_965_2896)
                                b.setRole(foreign, kAXTextFieldRole as String)
                                b.setAttribute(foreign, kAXWindowAttribute as String, editor)
                                b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, foreign)
                            case "deferred_window": b.setAttribute(f.app, kAXFocusedWindowAttribute as String, f.window)
                            case "deferred_source": b.setChildren(f.mixer, [f.strips[0]])
                            case "deferred_cancel": f.routingLevelCancelled = true
                            default: break
                            }
                            return true // A real Return ACK need not synchronously close its own editor.
                        }
                        finishLevelCommit()
                        return true
                    }, postUnicodeScalar: { _ in Issue.record("No Unicode typing fallback"); return false }, sleepMicros: { delay in
                        if delay == 40_000, levelMode == "first_click_deferred_source_focus" {
                            f.routingLateScopeInjected = true
                            b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[1])
                        }
                        guard delay == 25_000, f.routingLevelCommitPending else { return }
                        f.routingLevelWaits += 1
                        if levelMode == "deferred" || levelMode == "deferred_minus95" { finishLevelCommit() }
                    })
                }
                try await configureLevelMode()
            }
            if bypassMode != nil {
                f.useBulkReads = true
                b.setActionNames(b.element(1_965_2622), [kAXPressAction as String])
                b.setAttribute(b.element(1_965_2622), kAXEnabledAttribute as String, false)
                b.setActionNames(b.element(1_965_2642), [kAXPressAction as String])
                b.setAttribute(b.element(1_965_2642), kAXEnabledAttribute as String, false)
            }
            let originalList = b.element(1_965_2623), renewedList = b.element(1_965_2643)
            let originalChildren = b.makeAXRuntime().children(f.strips[1])
            b.setChildren(f.strips[1], originalChildren + (freshEmpty == nil ? originalSend : [originalSend[0]]))
            if freshEmpty != nil { b.setActionNames(originalSend[0], [kAXPressAction as String]) }
            // #1618: a padded all-empty source; Logic fills the last empty row.
            if freshEmpty == "padded_source" { b.setChildren(f.strips[1], originalChildren + [extraSend[0], originalSend[0]]) }
            if freshEmpty == "three_empty" {
                b.setChildren(f.strips[1], originalChildren + [extraSend[0], renewedSend[0], originalSend[0]])
            }
            if freshEmpty == "occupied" { b.setChildren(f.strips[1], originalChildren + originalSend) }
            let peerChildren = b.makeAXRuntime().children(f.strips[0])
            if ["occupied_peer", "missing_peer_level", "missing_peer_bypass"].contains(freshEmpty ?? "") {
                b.setChildren(f.strips[0], peerChildren + extraSend)
                if freshEmpty == "missing_peer_level" { b.setAttribute(extraSend[2], kAXValueAttribute as String, false) }
                if freshEmpty == "missing_peer_bypass" { b.setAttribute(b.element(1_965_2662), kAXValueAttribute as String, 2) }
            }
            if modePeerBoundary != nil || freshEmpty?.hasPrefix("peer_") == true || ["calibrate_late_target", "late_target"].contains(freshEmpty ?? "") {
                b.setChildren(f.strips[0], peerChildren + [extraSend[0]])
            }
            b.setRole(replacement, kAXLayoutItemRole as String)
            b.setAttribute(replacement, kAXNumberOfCharactersAttribute as String, 0)
            b.setAttribute(replacement, kAXInsertionPointLineNumberAttribute as String, 0)
            let name = b.element(1_965_2608)
            b.setRole(name, kAXTextFieldRole as String); b.setAttribute(name, kAXDescriptionAttribute as String, "Name")
            b.setAttribute(name, kAXValueAttribute as String, "Duplicate"); b.setChildren(name, [])
            b.setChildren(replacement, [name] + renewedSend)
            b.setRole(restoredSource, kAXLayoutItemRole as String)
            b.setAttribute(restoredSource, kAXNumberOfCharactersAttribute as String, 0)
            b.setAttribute(restoredSource, kAXInsertionPointLineNumberAttribute as String, 0)
            b.setChildren(restoredSource, [name] + extraSend)
            b.setActionNames(renewedSend[0], [kAXPressAction as String])
            for container in [root, menu] { b.setRole(container, kAXMenuRole as String) }
            for (item, title) in [(echo, freshPhysicalReturn ? "Output 3-4" : "Stereo Output"), (mode, emptyModeMenu || modeCommand != nil || inspectTypedMode ? "Post Fader" : "Post Pan"), (parent, "Output"),
                                  (stereo, freshPhysicalReturn ? "Output 3-4" : "Stereo Output"),
                                  (destination, freshPhysicalReturn ? "Stereo Output" : "Output 3-4")] {
                b.setRole(item, kAXMenuItemRole as String); b.setAttribute(item, kAXTitleAttribute as String, title)
                b.setAttribute(item, kAXEnabledAttribute as String, true); b.setChildren(item, [])
                b.setActionNames(item, [kAXPressAction as String])
            }
            for item in [echo, mode, stereo] { b.setAttribute(item, "AXMenuItemMarkChar", "✓") }
            b.setChildren(menu, [stereo, destination]); b.setChildren(parent, [menu]); b.setChildren(root, [echo, mode, parent])
            if modeCommand != nil || inspectTypedMode || creationSaga != nil {
                for (item, title) in [(preFader, "Pre Fader"), (postPan, "Post Pan"), (independentPan, "Independent Pan")] {
                    b.setRole(item, kAXMenuItemRole as String); b.setAttribute(item, kAXTitleAttribute as String, title)
                    b.setAttribute(item, kAXEnabledAttribute as String, true); b.setChildren(item, [])
                    b.setAttribute(item, "AXMenuItemMarkChar", ""); b.setActionNames(item, [kAXPressAction as String])
                }
                b.setChildren(root, [echo, independentPan, postPan, mode, preFader, parent])
                if modeCommand == "independent_pan" { b.setAttribute(independentPan, "AXMenuItemMarkChar", "✓") }
                if inspectTypedMode {
                    b.setAttribute(mode, "AXMenuItemMarkChar", "")
                    b.setAttribute(preFader, "AXMenuItemMarkChar", "✓")
                    b.setAttribute(independentPan, "AXMenuItemMarkChar", "✓")
                    switch inspectSendWitness {
                    case "typed_mode_missing": b.setChildren(root, [echo, independentPan, mode, preFader, parent])
                    case "typed_mode_duplicate":
                        b.setRole(competitor, kAXMenuItemRole as String)
                        b.setAttribute(competitor, kAXTitleAttribute as String, "Pre Fader")
                        b.setAttribute(competitor, "AXMenuItemMarkChar", ""); b.setChildren(competitor, [])
                        b.setChildren(root, [echo, independentPan, postPan, mode, preFader, competitor, parent])
                    case "typed_mode_conflict": b.setAttribute(mode, "AXMenuItemMarkChar", "✓")
                    default: break
                    }
                }
            }
            if freshEmpty != nil {
                b.setAttribute(echo, kAXTitleAttribute as String, "No Send")
                b.setAttribute(mode, "AXMenuItemMarkChar", "")
                b.setAttribute(mode, kAXEnabledAttribute as String, false)
                b.setAttribute(stereo, "AXMenuItemMarkChar", "")
            }
            if removing {
                b.setAttribute(destination, kAXTitleAttribute as String, "No Send")
                b.setChildren(menu, [stereo]); b.setChildren(root, [echo, mode, parent, destination])
                if lateRemovalChoice {
                    b.setRole(competitor, kAXMenuItemRole as String)
                    b.setAttribute(competitor, kAXTitleAttribute as String, "Unselected alternative")
                    b.setChildren(competitor, [])
                    b.setRole(leafChild, kAXStaticTextRole as String); b.setChildren(leafChild, [])
                    b.setChildren(root, [echo, mode, parent, destination, competitor])
                    if fault == "late_child_role" { b.setChildren(destination, [leafChild]) }
                }
            }
            if existingBus {
                let input = b.element(1_965_2680), busParent = b.element(1_965_2681), busMenu = b.element(1_965_2682)
                b.setButton(input, description: "Bus 1", help: "Input slot. Choose the channel strip input source.",
                    x: 0, y: 0, width: 1, height: 1)
                b.setChildren(input, [])
                b.setChildren(f.strips[0], b.makeAXRuntime().children(f.strips[0]) + [input])
                b.setRole(busParent, kAXMenuItemRole as String); b.setAttribute(busParent, kAXTitleAttribute as String, "Bus")
                b.setRole(busMenu, kAXMenuRole as String)
                b.setAttribute(destination, kAXTitleAttribute as String, "Bus 1 → Existing")
                b.setChildren(menu, [stereo]); b.setChildren(busMenu, [destination]); b.setChildren(busParent, [busMenu])
                b.setChildren(root, [echo, mode, parent, busParent])
                if freshBusStereoReturn {
                    b.setAttribute(echo, kAXTitleAttribute as String, "Bus 1 → Existing")
                    b.setAttribute(stereo, kAXTitleAttribute as String, "Bus 1 → Existing")
                    b.setAttribute(destination, kAXTitleAttribute as String, "Stereo Output")
                    b.setChildren(menu, [destination]); b.setChildren(busMenu, [stereo])
                }
            }
            if auxCreation {
                // Nothing reads Bus 1: Logic creates the receiving Aux itself, and every peer says what it is.
                b.setAttribute(b.element(1_965_2680), kAXDescriptionAttribute as String, "Input 1")
                for (index, strip) in f.strips.enumerated() { b.setAttribute(strip, kAXDescriptionAttribute as String, "Strip \(index)") }
                if fault == "source_display_unread" {
                    // The source's own group display does not read in either sample.
                    b.removeAttribute(b.element(1_965_2621), kAXDescriptionAttribute as String)
                }
                if fault?.hasPrefix("clustered_peer") == true {
                    // A peer in the layout whose levels the reader leaves empty on purpose: two groups, then their knobs.
                    let first = send(1_965_3100), second = send(1_965_3110)
                    b.setAttribute(first[2], kAXValueAttribute as String, 0.2)
                    b.setAttribute(second[2], kAXValueAttribute as String, 0.8)
                    b.setChildren(f.strips[0], b.makeAXRuntime().children(f.strips[0])
                        + [first[0], first[1], second[1], first[2], second[2]])
                }
            }
            if let noOpDestination, noOpDestination != .stereoOutput {
                b.setAttribute(echo, kAXTitleAttribute as String, existingBus ? "Bus 1 → Existing" : "Output 3-4")
                b.setAttribute(stereo, "AXMenuItemMarkChar", "")
                b.setAttribute(destination, "AXMenuItemMarkChar", "✓")
            }
            func configureRoutingResponders() async throws {
                b.setActionNames(root, [kAXCancelAction as String])
                f.routingAction = { element, action in
                    if inverseNameMenu, CFEqual(element, renameItem), action == kAXPressAction as String {
                        f.routingMenuNameOpens += 1
                        b.setAttribute(inverseEditor, kAXValueAttribute as String,
                            b.attributeValue(nameField, kAXDescriptionAttribute as String))
                        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, inverseEditor)
                        if let inverseNameFault, !["foreign_focus", "late_membership"].contains(inverseNameFault) {
                            f.routingLateScopeInjected = true
                            switch inverseNameFault {
                            case "foreign_rail":
                                let foreign = b.element(1_971_407)
                                b.setRole(foreign, kAXGroupRole as String); b.setChildren(foreign, [])
                                b.setAttribute(foreign, kAXWindowAttribute as String, f.window)
                                b.setAttribute(inverseEditor, kAXParentAttribute as String, foreign)
                            case "missing_header": b.setChildren(f.rail, [f.headers[0]])
                            case "project": b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                            case "peer": b.setAttribute(f.headers[1], kAXTitleAttribute as String, "External")
                            default: Issue.record("Unknown inverse name fault")
                            }
                        }
                        return true
                    }
                    if canonicalName, CFEqual(element, nameField) {
                        if inverseNameMenu, f.routingDestinationPresses == 2 { return false }
                        if action == kAXConfirmAction as String {
                            f.routingNameConfirms += 1
                            if forwardNameMovesFocus, f.routingNameConfirms == 1 {
                                b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
                                b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
                            }
                        }
                        return [kAXPressAction as String, kAXConfirmAction as String].contains(action)
                    }
                    if modeCommand != nil, action == kAXPressAction as String,
                       CFEqual(element, mode) || CFEqual(element, preFader) || CFEqual(element, postPan) {
                        modePeerBoundary?.beforeLeafPeerReads = modePeerBoundary?.peerReads ?? 0
                        f.routingModePresses += 1
                        if modeCommand != "after_ack_only" {
                            b.setAttribute(mode, "AXMenuItemMarkChar", CFEqual(element, mode) ? "✓" : "")
                            b.setAttribute(preFader, "AXMenuItemMarkChar", CFEqual(element, preFader) ? "✓" : "")
                            b.setAttribute(postPan, "AXMenuItemMarkChar", CFEqual(element, postPan) ? "✓" : "")
                        }
                        if survivingSource, f.routingModePresses == 1 {
                            b.setChildren(f.strips[1], originalChildren + renewedSend)
                            if fault == "mode_control_peer" { b.setChildren(f.strips[0], peerChildren + extraSend) }
                            if fault == "mode_control_raw" { b.setAttribute(b.element(1_965_2644), kAXValueAttribute as String, 99) }
                            if fault == "mode_control_duplicate" { b.setChildren(f.strips[1], originalChildren + renewedSend + extraSend) }
                        }
                        switch modeCommand {
                        case "after_route":
                            b.setAttribute(echo, kAXTitleAttribute as String, "Output 3-4")
                            b.setAttribute(stereo, "AXMenuItemMarkChar", ""); b.setAttribute(destination, "AXMenuItemMarkChar", "✓")
                        case "after_level": b.setAttribute(b.element(1_965_2624), kAXValueAttribute as String, 99)
                        case "after_bypass": b.setAttribute(b.element(1_965_2622), kAXValueAttribute as String, 1)
                        case "after_independent_pan": b.setAttribute(independentPan, "AXMenuItemMarkChar", "✓")
                        case "after_source": b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                        case "after_peer": b.setChildren(f.strips[0], peerChildren + extraSend)
                        case "after_boolean_raw": b.setAttribute(b.element(1_965_2624), kAXValueAttribute as String, false)
                        default: break
                        }
                        b.setChildren(f.mixer, f.strips); return true
                    }
                    if bypassMode != nil, CFEqual(element, b.element(1_965_2622)), action == kAXPressAction as String {
                        f.routingBypassPresses += 1
                        if bypassMode == "press_failed" { return false }
                        let value: NSNumber? = AXHelpers.getAttribute(element, kAXValueAttribute as String, runtime: b.makeAXRuntime())
                        if ["delayed_on", "delayed_off"].contains(bypassMode ?? "") {
                            f.routingBypassPendingValue = value?.intValue == 0
                            return true // Native ACK precedes the independent bit landing.
                        }
                        b.setAttribute(element, kAXValueAttribute as String, value?.intValue == 0 ? 1 : 0)
                        if bypassMode == "malformed_after" { b.setAttribute(element, kAXValueAttribute as String, 2) }
                        if bypassMode == "lost_source_after" { b.setChildren(f.mixer, [f.strips[0]]) }
                        return true
                    }
                    let source = f.routingReplacement ?? f.strips[1]
                    if freshEmpty != nil, action == kAXPressAction as String, CFEqual(element, originalSend[0]) {
                        if freshEmpty == "three_empty" { f.routingWrongSourcePressed = true }
                        b.setChildren(f.mixer, [f.routingOtherReplacement ?? f.strips[0], source, root]); return true
                    }
                    if freshEmpty != nil, action == kAXPressAction as String, CFEqual(element, stereo) {
                        f.routingDestinationPresses += 1; f.routingReplacement = replacement
                        b.setAttribute(echo, kAXTitleAttribute as String, "Stereo Output")
                        b.setAttribute(stereo, "AXMenuItemMarkChar", "✓")
                        b.setAttribute(mode, kAXEnabledAttribute as String, true)
                        b.setAttribute(mode, "AXMenuItemMarkChar", "✓")
                        if creationSaga != nil {
                            // A real occupied menu retains its checked routing echo
                            // and a separate unselected No Send action.
                            b.setAttribute(destination, kAXTitleAttribute as String, "No Send")
                            b.setAttribute(destination, "AXMenuItemMarkChar", "")
                            b.setChildren(menu, [stereo])
                            b.setChildren(root, [echo, independentPan, postPan, mode, preFader, parent, destination])
                            if creationSaga == "unknown_creation_mode" {
                                b.setChildren(root, [echo, independentPan, mode, preFader, parent, destination])
                                f.routingLateScopeInjected = true
                            }
                        }
                        b.setChildren(f.mixer, [f.routingOtherReplacement ?? f.strips[0], replacement])
                        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, replacement)
                        if freshEmpty?.hasPrefix("peer_") == true {
                            var padding: [AXUIElement] = []
                            for offset in 0..<(freshEmpty == "peer_padding_three" ? 2 : 1) {
                                let button = b.element(1_965_2780 + offset)
                                b.setButton(button, description: "send button", help: "Send slot. Route signal.", x: 0, y: 0, width: 1, height: 1)
                                b.setChildren(button, []); padding.append(button)
                            }
                            b.setChildren(f.strips[0], peerChildren + [extraSend[0]] + padding)
                            if freshEmpty == "peer_occupied" { b.setChildren(f.strips[0], peerChildren + extraSend) }
                        }
                        if freshEmpty == "after_source" { b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx") }
                        if freshEmpty == "after_mode" { b.setAttribute(mode, "AXMenuItemMarkChar", "") }
                        if freshEmpty == "boolean_after" { b.setAttribute(b.element(1_965_2644), kAXValueAttribute as String, true) }
                        return true
                    }
                    if creationSaga != nil, f.routingDestinationPresses == 1,
                       action == kAXPressAction as String, CFEqual(element, destination) {
                        modePeerBoundary?.beforeLeafPeerReads = modePeerBoundary?.peerReads ?? 0
                        f.routingDestinationPresses += 1; f.routingReplacement = restoredSource
                        b.setChildren(restoredSource, [name, b.element(1_965_2970)])
                        if freshEmpty == "peer_padding" { b.setChildren(f.strips[0], peerChildren + [extraSend[0]]) }
                        b.setAttribute(echo, kAXTitleAttribute as String, "No Send")
                        b.setAttribute(echo, "AXMenuItemMarkChar", "✓")
                        b.setAttribute(stereo, "AXMenuItemMarkChar", "")
                        b.setAttribute(mode, kAXEnabledAttribute as String, false)
                        b.setAttribute(mode, "AXMenuItemMarkChar", "")
                        b.setChildren(root, [echo, independentPan, postPan, mode, preFader, parent])
                        b.setChildren(f.mixer, [f.strips[0], restoredSource])
                        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, restoredSource)
                        return true
                    }
                    if action == kAXPressAction as String, CFEqual(element, originalList) || CFEqual(element, renewedList)
                        || (canonicalSend != nil && CFEqual(element, b.element(1_965_2799)))
                        || (restoring && CFEqual(element, b.element(1_965_2663))) {
                        if freshEmpty == "peer_padding_lost", CFEqual(element, renewedList) {
                            f.routingLateScopeInjected = true
                            b.setChildren(f.strips[0], peerChildren + [extraSend[0]])
                        }
                        if f.routingInputReadRenewed, f.routingDestinationPresses == 1 {
                            f.routingInverseRenewedSendMenuOpens += 1
                        }
                        if captureInputReadScope != nil, !f.routingInputReadRenewalArmed {
                            f.routingOutputOpenDiscoveryStart = f.coupledGuardPopulationScans
                        }
                        if let decidingSendFault, f.routingDestinationPresses == 0 {
                            f.routingBeforeSendMenuOpens += 1
                            if decidingSendFault != "healthy", !decidingSendFault.hasPrefix("late_"),
                               !f.routingDecidingSendFaultInjected,
                               SendRemovalSagaAdapter.requiredSendControl != nil {
                                f.routingDecidingSendFaultInjected = true
                                switch decidingSendFault {
                                case "level": b.setAttribute(b.element(1_965_2624), kAXValueAttribute as String, 1)
                                case "bypass": b.setAttribute(b.element(1_965_2622), kAXValueAttribute as String, 1)
                                case "mode":
                                    b.setAttribute(mode, "AXMenuItemMarkChar", "")
                                    b.setAttribute(preFader, "AXMenuItemMarkChar", "✓")
                                case "project": b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///different.logicx/")
                                default: Issue.record("Unknown deciding Send fault")
                                }
                            }
                        }
                        if canonicalSend == "late_replacement", CFEqual(element, b.element(1_965_2799)) {
                            f.routingBypassMenuOpens += 1
                        }
                        if bypassMode != nil || canonicalMatching { f.routingBypassMenuOpens += 1 }
                        if f.routingBypassMenuOpens == 3, let pending = f.routingBypassPendingValue {
                            f.routingLateScopeInjected = true
                            b.setAttribute(b.element(1_965_2622), kAXValueAttribute as String, pending ? 1 : 0)
                            f.routingBypassPendingValue = nil
                        }
                        b.setChildren(f.mixer, [f.strips[0], source] + Array(f.strips.dropFirst(2)) + [root]); return true
                    }
                    if restoring, action == kAXPressAction as String, CFEqual(element, renewedSend[0]) {
                        b.setChildren(f.mixer, [f.strips[0], source] + Array(f.strips.dropFirst(2)) + [root]); return true
                    }
                    if action == kAXCancelAction as String, CFEqual(element, root) {
                        f.observeNamedSendBeforeRead()
                        if let start = f.routingOutputOpenDiscoveryStart {
                            f.routingOutputOpenDiscoveryCounts.append(f.coupledGuardPopulationScans - start)
                            f.routingOutputOpenDiscoveryStart = nil
                        }
                        if bypassMode != nil { f.routingBypassMenuCancels += 1 }
                        b.setChildren(f.mixer, [f.strips[0], source] + Array(f.strips.dropFirst(2))); return true
                    }
                    if action == kAXPressAction as String, CFEqual(element, destination) {
                        if let delayedMixerName {
                            b.setAttribute(stableDestinationControls ? b.element(1_965_711) : name,
                                kAXValueAttribute as String, delayedMixerName)
                        }
                        if stableDestinationControls {
                            f.routingDestinationPresses += 1
                            if inverseNameMenu {
                                b.setAttribute(nameField, kAXValueAttribute as String, NSNumber(value: 0))
                                b.setAttributeSettable(nameField, kAXValueAttribute as String, false)
                            }
                            b.setAttribute(echo, kAXTitleAttribute as String, freshPhysicalReturn ? "Stereo Output" : "Output 3-4")
                            b.setAttribute(stereo, "AXMenuItemMarkChar", "")
                            b.setAttribute(destination, "AXMenuItemMarkChar", "✓")
                            b.setChildren(f.mixer, f.strips)
                            b.setAttribute(f.app, kAXFocusedUIElementAttribute as String,
                                initialNameRailFocus ? f.rail : f.strips[1])
                            return true
                        }
                        f.routingDestinationPresses += 1; f.routingReplacement = replacement
                        b.setAttribute(echo, kAXTitleAttribute as String, freshBusStereoReturn ? "Stereo Output" : existingBus ? "Bus 1 → Existing" : freshPhysicalReturn ? "Stereo Output" : "Output 3-4")
                        b.setAttribute(stereo, "AXMenuItemMarkChar", ""); b.setAttribute(destination, "AXMenuItemMarkChar", "✓")
                        if removing {
                            b.setChildren(replacement, [name, renewedSend[0]])
                            b.setAttribute(echo, "AXMenuItemMarkChar", "")
                            if emptyModeMenu {
                                b.setAttribute(mode, kAXEnabledAttribute as String, false)
                                b.setAttribute(mode, "AXMenuItemMarkChar", "")
                            }
                        }
                        if fault == "multiple_occupied" { b.setChildren(replacement, [name] + renewedSend + extraSend) }
                        if fault == "footprint" { b.setChildren(replacement, [name] + renewedSend + [extraSend[0]]) }
                        if fault == "level" { b.setAttribute(b.element(1_965_2644), kAXValueAttribute as String, 1) }
                        if fault == "bypass" { b.setAttribute(b.element(1_965_2642), kAXValueAttribute as String, 1) }
                        if fault == "mode" { b.setAttribute(mode, kAXTitleAttribute as String, "Pre Fader") }
                        b.setChildren(f.mixer, [f.strips[0], replacement] + Array(f.strips.dropFirst(2)))
                        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, replacement)
                        if survivingSource {
                            f.routingReplacement = nil
                            b.setChildren(f.strips[1], originalChildren + [renewedSend[0]])
                            b.setChildren(f.mixer, f.strips)
                            b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[1])
                            if fault == "healthy_sibling_replaced" {
                                f.routingOtherReplacement = replacement
                                b.setChildren(f.mixer, [replacement, f.strips[1]])
                            }
                            if fault == "healthy_occupied" { b.setChildren(f.strips[1], originalChildren + renewedSend) }
                            if fault == "healthy_header_retired" {
                                let foreignHeader = b.element(1_965_2730)
                                b.setRole(foreignHeader, kAXLayoutItemRole as String)
                                b.setAttribute(foreignHeader, kAXTitleAttribute as String, "Duplicate")
                                b.setChildren(foreignHeader, [])
                                b.setChildren(f.rail, [foreignHeader, f.headers[1]])
                            }
                        }
                        if fault == "foreign_project" { b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx") }
                        if fault == "foreign_focus" { b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, name) }
                        return true
                    }
                    if restoring, action == kAXPressAction as String, CFEqual(element, stereo) {
                        if measureInverseAssociations, f.routingDestinationPresses == 1 {
                            f.routingSelectionsAtInverseLeaf = f.selections.count
                        }
                        if stableDestinationControls {
                            f.routingDestinationPresses += 1
                            b.setAttribute(echo, kAXTitleAttribute as String, freshPhysicalReturn ? "Output 3-4" : "Stereo Output")
                            b.setAttribute(stereo, "AXMenuItemMarkChar", "✓")
                            b.setAttribute(destination, "AXMenuItemMarkChar", "")
                            b.setChildren(f.mixer, f.strips)
                            b.setAttribute(f.app, kAXFocusedUIElementAttribute as String,
                                initialNameRailFocus ? f.rail : f.strips[1])
                            return true
                        }
                        f.routingDestinationPresses += 1; f.routingReplacement = restoredSource
                        b.setAttribute(echo, kAXTitleAttribute as String, freshBusStereoReturn ? "Bus 1 → Existing" : freshPhysicalReturn ? "Output 3-4" : "Stereo Output")
                        b.setAttribute(echo, "AXMenuItemMarkChar", "✓")
                        b.setAttribute(stereo, "AXMenuItemMarkChar", "✓")
                        b.setAttribute(destination, "AXMenuItemMarkChar", "")
                        if emptyModeMenu {
                            b.setAttribute(mode, kAXEnabledAttribute as String, true)
                            b.setAttribute(mode, "AXMenuItemMarkChar", "✓")
                        }
                        b.setChildren(f.mixer, [f.strips[0], restoredSource] + Array(f.strips.dropFirst(2)))
                        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, restoredSource)
                        if let inverseFault, inverseFault.hasPrefix("after_") {
                            f.routingLateScopeInjected = true
                            if inverseFault == "after_level" { b.setAttribute(b.element(1_965_2664), kAXValueAttribute as String, 1) }
                            if inverseFault == "after_bypass" { b.setAttribute(b.element(1_965_2662), kAXValueAttribute as String, 1) }
                            if inverseFault == "after_mode" { b.setAttribute(mode, kAXTitleAttribute as String, "Pre Fader") }
                        }
                        return true
                    }
                    Issue.record("Only the owned send popup, one destination leaf and Cancel may run"); return false
                }
                f.routingRead = { element, attribute in
                    // The inverse already committed its own name. Lose a peer
                    // while the pure renewed peer-name group is being read: its
                    // final complete membership bookend must still reject it.
                    if inverseNameFault == "late_membership", f.routingNameConfirms == 2,
                       CFEqual(element, b.element(1_965_710)), attribute == kAXValueAttribute as String,
                       !f.routingLateScopeInjected {
                        f.routingLateScopeInjected = true
                        b.setChildren(f.rail, [f.headers[0]])
                    }
                    if inverseNameFault == "foreign_focus", f.routingMenuNameOpens == 1,
                       CFEqual(element, inverseEditor), attribute == kAXParentAttribute as String,
                       !f.routingLateScopeInjected {
                        f.routingLateScopeInjected = true
                        let foreign = b.element(1_971_408)
                        b.setRole(foreign, kAXTextFieldRole as String)
                        b.setAttribute(foreign, kAXValueAttribute as String, "Selected Canonical")
                        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, foreign)
                    }
                }
                f.routingReadResult = { element, attribute in
                    // The source's own knob is read many times once the last menu read is behind. The 14th read (the last one
                    // custody makes) is where `census_level_changes` moves its raw level; the 15th, the protected-values walk
                    // (step 5), is where `walk_foreground_lost` and `walk_gate_lost` take foreground or the request's gate away.
                    // Identities, popup, focus and receiver stay as they were.
                    // Reads of the source's own knob once the last menu read is behind and before any press.
                    if auxCreation, f.routingModeMarkReads >= 3, f.routingDestinationPresses == 0,
                       CFEqual(element, b.element(1_965_2624)), attribute == kAXValueAttribute as String {
                        f.routingKnobReads += 1
                        f.routingKnobReadsAtLast = f.routingKnobReads
                        if fault == "census_level_changes", f.routingKnobReads == 14, !f.routingLateScopeInjected {
                            f.routingLateScopeInjected = true
                            b.setAttribute(b.element(1_965_2624), kAXValueAttribute as String, 1)
                        }
                    }
                    if auxCreation, fault == "walk_foreground_lost" || fault == "walk_gate_lost", f.routingKnobReads == 15,
                       f.routingModeMarkReads >= 3, f.routingDestinationPresses == 0, !f.routingLateScopeInjected,
                       CFEqual(element, b.element(1_965_2624)), attribute == kAXValueAttribute as String {
                        f.routingLateScopeInjected = true
                        if fault == "walk_foreground_lost" { b.setAttribute(f.app, kAXFrontmostAttribute as String, false) }
                        else { f.routingGateLoss?() }
                    }
                    if auxCreation, fault == "clustered_peer_unread_knob", CFEqual(element, b.element(1_965_3104)),
                       attribute == kAXValueAttribute as String {
                        return .failure(.init(raw: AXError.cannotComplete.rawValue))
                    }
                    // Foreground ownership moves during the last header lookup, after every menu read: the header and
                    // document stay current, so only the final foreground check can refuse it.
                    if removing || auxCreation, fault == "foreground_moves_in_final_reads", f.routingModeMarkReads >= 3, !f.routingLateScopeInjected,
                       CFEqual(element, f.rail) || f.headers.contains(where: { CFEqual($0, element) }) {
                        f.routingLateScopeInjected = true
                        b.setAttribute(f.app, kAXFrontmostAttribute as String, false)
                    }
                    if removing || auxCreation, CFEqual(element, mode), attribute == "AXMenuItemMarkChar" {
                        f.routingModeMarkReads += 1
                        // The deciding menu reads right before the press: the Arrange header retires during the last one.
                        if f.routingModeMarkReads == 3, !f.routingLateScopeInjected {
                            if fault == "header_retires_in_final_reads" {
                                f.routingLateScopeInjected = true
                                b.setChildren(f.rail, Array(f.headers.dropFirst()))
                            } else if fault == "second_send_in_final_reads" {
                                f.routingLateScopeInjected = true
                                let children = b.attributeValue(f.strips[1], kAXChildrenAttribute as String) as? [AXUIElement] ?? []
                                b.setChildren(f.strips[1], children + extraSend)
                            }
                        }
                    }
                    if inverseNameMenu, CFEqual(element, f.rail),
                       [kAXValueAttribute, kAXSelectedTextAttribute, kAXNumberOfCharactersAttribute,
                        kAXInsertionPointLineNumberAttribute].map({ $0 as String }).contains(attribute) {
                        return .failure(.init(raw: AXError.noValue.rawValue))
                    }
                    if ["late_inverse_mode", "late_inverse_bus_receiver"].contains(sagaMode ?? ""),
                       f.routingDestinationPresses == 1, CFEqual(element, stereo) {
                        if attribute == kAXTitleAttribute as String, f.routingClassifierHelpReads > 0 {
                            f.routingClassifierHelpReads += 1
                            // The fresh checked-current scan is followed by the
                            // final offered-leaf lookup; mutate only that later read.
                            if f.routingClassifierHelpReads == 3 {
                                if sagaMode == "late_inverse_bus_receiver" {
                                    b.setAttribute(b.element(1_965_2680), kAXDescriptionAttribute as String, "Bus 2")
                                } else { b.setAttribute(mode, kAXTitleAttribute as String, "Pre Fader") }
                                f.routingLateScopeInjected = true
                            }
                        }
                    }
                    if sagaMode == "unknown_after", f.routingLateScopeInjected,
                       CFEqual(element, renewedList), attribute == kAXDescriptionAttribute as String {
                        return .failure(.init(raw: AXError.cannotComplete.rawValue))
                    }
                    if let inspectSendWitness, CFEqual(element, mode),
                       b.makeAXRuntime().children(f.mixer).contains(where: { CFEqual($0, root) }) {
                        if inspectSendWitness == "malformed_title", attribute == kAXTitleAttribute as String {
                            f.routingLateScopeInjected = true; return .success(NSNumber(value: 123))
                        }
                        if attribute == "AXMenuItemMarkChar" {
                            if inspectTypedMode {
                                f.routingModeInspectionReads += 1
                                if inspectSendWitness == "typed_mode_unreadable" {
                                    f.routingLateScopeInjected = true
                                    return .failure(.init(raw: AXError.cannotComplete.rawValue))
                                }
                                // Change before the first census or inside the final per-item read.
                                let phase = f.routingModeInspectionReads == 2 ? "early" : "late"
                                if [2, 5].contains(f.routingModeInspectionReads) {
                                    if inspectSendWitness == "typed_mode_\(phase)_mode" {
                                        f.routingLateScopeInjected = true
                                        b.setAttribute(preFader, "AXMenuItemMarkChar", "")
                                        b.setAttribute(mode, "AXMenuItemMarkChar", "✓")
                                    } else if inspectSendWitness == "typed_mode_\(phase)_pan" {
                                        f.routingLateScopeInjected = true
                                        b.setAttribute(independentPan, "AXMenuItemMarkChar", "")
                                    }
                                }
                                if inspectSendWitness == "typed_mode_disagree", f.routingModeInspectionReads == 4 {
                                    f.routingLateScopeInjected = true
                                    b.setAttribute(preFader, "AXMenuItemMarkChar", "")
                                    b.setAttribute(mode, "AXMenuItemMarkChar", "✓")
                                }
                            }
                            if ["unsupported_mark", "unread_mark"].contains(inspectSendWitness) {
                                f.routingLateScopeInjected = true
                                return .failure(.init(raw: inspectSendWitness == "unsupported_mark"
                                    ? AXError.noValue.rawValue : AXError.cannotComplete.rawValue))
                            }
                            if ["changed_control", "typed_mode_changed_control"].contains(inspectSendWitness), !f.routingLateScopeInjected {
                                f.routingLateScopeInjected = true
                                b.setChildren(originalSend[1], [b.element(1_965_2622), renewedList])
                            }
                        }
                    }
                    if readRestored == "retired_source", f.routingLateScopeInjected, CFEqual(element, restoredSource) {
                        return .failure(.init(raw: AXError.invalidUIElement.rawValue))
                    }
                    if emptyModeMenu, removing, f.routingDestinationPresses == 1, CFEqual(element, mode) {
                        if attribute == "AXMenuItemMarkChar" {
                            f.routingClassifierHelpReads += 1
                            if inverseFault == "empty_mode_mark_unreadable" {
                                f.routingLateScopeInjected = true
                                return .failure(.init(raw: AXError.cannotComplete.rawValue))
                            }
                            return .failure(.init(raw: AXError.noValue.rawValue))
                        }
                        if attribute == kAXEnabledAttribute as String, inverseFault == "empty_mode_enabled_unreadable" {
                            f.routingLateScopeInjected = true
                            return .failure(.init(raw: AXError.cannotComplete.rawValue))
                        }
                    }
                    if survivingSource, modeCommand != nil, f.routingModePresses > 0 {
                        if fault == "mode_control_header", CFEqual(element, f.headers[0]) {
                            return .failure(.init(raw: AXError.invalidUIElement.rawValue))
                        }
                        if (originalSend + [originalList, b.element(1_965_2622)]).contains(where: { CFEqual($0, element) }) {
                            return .failure(.init(raw: AXError.invalidUIElement.rawValue))
                        }
                    }
                    if survivingSource, f.routingDestinationPresses == 1 {
                        if fault == "healthy_header_retired", CFEqual(element, f.headers[0]) {
                            return .failure(.init(raw: AXError.invalidUIElement.rawValue))
                        }
                        if fault == "healthy_unreadable", CFEqual(element, renewedSend[0]) {
                            return .failure(.init(raw: AXError.cannotComplete.rawValue))
                        }
                        if (originalSend + [originalList, b.element(1_965_2622)]).contains(where: { CFEqual($0, element) }) {
                            return .failure(.init(raw: AXError.invalidUIElement.rawValue))
                        }
                    }
                    if lateRemovalChoice {
                        if CFEqual(element, b.element(1_965_2622)), attribute == kAXIdentifierAttribute as String {
                            f.routingClassifierHelpReads = 1
                        }
                        if CFEqual(element, destination), attribute == kAXTitleAttribute as String,
                           f.routingClassifierHelpReads > 0 { f.routingClassifierHelpReads += 1 }
                        let candidate = fault == "late_child_role" ? leafChild : competitor
                        let decidingAttribute = fault?.hasPrefix("late_title") == true ? kAXTitleAttribute : kAXRoleAttribute
                        if f.routingClassifierHelpReads == 5, !f.routingLateScopeInjected,
                           CFEqual(element, candidate), attribute == decidingAttribute as String {
                            f.routingLateScopeInjected = true
                            return fault?.hasSuffix("number") == true ? .success(NSNumber(value: 123)) : .success(nil)
                        }
                    }
                    if restoring, inverseFault == "unreadable_echo_mark", f.routingLateScopeInjected,
                       f.routingDestinationPresses == 1, CFEqual(element, echo), attribute == "AXMenuItemMarkChar" {
                        return .failure(.init(raw: AXError.cannotComplete.rawValue))
                    }
                    if removing, fault == "unreadable", f.routingReplacement != nil,
                       CFEqual(element, renewedSend[0]) {
                        return .failure(.init(raw: AXError.cannotComplete.rawValue))
                    }
                    if fault == "unreadable", f.routingReplacement != nil, CFEqual(element, b.element(1_965_2644)) {
                        return .failure(.init(raw: AXError.cannotComplete.rawValue))
                    }
                    guard f.routingReplacement != nil,
                          (originalSend + [originalList, b.element(1_965_2622)]).contains(where: { CFEqual($0, element) })
                    else { return nil }
                    return .failure(.init(raw: AXError.invalidUIElement.rawValue))
                }
            }
            try await configureRoutingResponders()
            if canonicalBusChange {
                func configureCanonicalBusChange() async throws {
                    let receiver = b.element(1_971_500), receiverName = b.element(1_971_501)
                    let input = b.element(1_971_502), busTwo = b.element(1_971_503)
                    b.setRole(receiver, kAXLayoutItemRole as String)
                    b.setAttribute(receiver, kAXNumberOfCharactersAttribute as String, 0)
                    b.setAttribute(receiver, kAXInsertionPointLineNumberAttribute as String, 0)
                    b.setRole(receiverName, kAXTextFieldRole as String)
                    b.setAttribute(receiverName, kAXDescriptionAttribute as String, "Name")
                    b.setAttribute(receiverName, kAXValueAttribute as String, "Existing Bus 2")
                    b.setChildren(receiverName, [])
                    b.setButton(input, description: canonicalBusReceiverFault == "missing_after" ? "Bus 3" : "Bus 2",
                        help: "Input slot. Choose the channel strip input source.",
                        x: 0, y: 0, width: 1, height: 1)
                    b.setChildren(input, [])
                    b.setChildren(receiver, [receiverName, input])
                    let inputRoot = b.element(1_971_510), inputEcho = b.element(1_971_511)
                    let inputBusParent = b.element(1_971_512), inputBusMenu = b.element(1_971_513)
                    let inputBuses = (1...3).map { b.element(1_971_513 + $0) }
                    let sourceInput = b.element(1_971_517), physicalParent = b.element(1_971_518)
                    let physicalMenu = b.element(1_971_519), physicalLeaf = b.element(1_971_520)
                    let mainRoot = b.element(1_971_550), mainEcho = b.element(1_971_551)
                    let mainParent = b.element(1_971_552), mainMenu = b.element(1_971_553), mainLeaf = b.element(1_971_554)
                    let mainPhysical = b.element(1_971_555)
                    if canonicalBusReceiverFault?.contains("source") == true {
                        b.setButton(sourceInput, description: "Input 1",
                            help: "Input slot. Choose the channel strip input source.", x: 0, y: 0, width: 1, height: 1)
                        b.setChildren(sourceInput, []); b.setActionNames(sourceInput, [kAXPressAction as String])
                        b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]) + [sourceInput])
                        b.setRole(physicalParent, kAXMenuItemRole as String)
                        b.setAttribute(physicalParent, kAXTitleAttribute as String, "Input")
                        b.setRole(physicalMenu, kAXMenuRole as String)
                        b.setRole(physicalLeaf, kAXMenuItemRole as String)
                        b.setAttribute(physicalLeaf, kAXTitleAttribute as String, "Input 1")
                        b.setChildren(physicalLeaf, []); b.setChildren(physicalMenu, [physicalLeaf])
                        b.setChildren(physicalParent, [physicalMenu])
                    }
                    for node in [inputRoot, inputBusMenu] { b.setRole(node, kAXMenuRole as String) }
                    b.setRole(inputBusParent, kAXMenuItemRole as String)
                    b.setAttribute(inputBusParent, kAXTitleAttribute as String, "Bus")
                    b.setChildren(inputBusParent, [inputBusMenu]); b.setChildren(inputBusMenu, inputBuses)
                    b.setRole(inputEcho, kAXMenuItemRole as String); b.setChildren(inputEcho, [])
                    b.setAttribute(inputEcho, "AXMenuItemMarkChar", "✓")
                    for (offset, leaf) in inputBuses.enumerated() {
                        b.setRole(leaf, kAXMenuItemRole as String)
                        b.setAttribute(leaf, kAXTitleAttribute as String, "Bus \(offset + 1)")
                        b.setChildren(leaf, [])
                    }
                    b.setActionNames(inputRoot, [kAXCancelAction as String])
                    for slot in [input, b.element(1_965_2680)] {
                        b.setActionNames(slot, [kAXPressAction as String])
                    }
                    b.setRole(busTwo, kAXMenuItemRole as String)
                    b.setAttribute(busTwo, kAXTitleAttribute as String, "Bus 2 → Existing")
                    b.setAttribute(busTwo, kAXEnabledAttribute as String, true)
                    b.setAttribute(busTwo, "AXMenuItemMarkChar", "")
                    b.setChildren(busTwo, []); b.setActionNames(busTwo, [kAXPressAction as String])
                    b.setChildren(b.element(1_965_2682), [destination, busTwo])
                    b.setChildren(f.mixer, f.strips + [receiver])
                    do {
                        // Read renewal must preserve independently observed scalars,
                        // inserts and the unchanged main output, not just Send values.
                        for (index, owner) in (f.strips + [receiver]).enumerated() {
                            let volume = b.element(1_971_530 + index * 3), pan = b.element(1_971_531 + index * 3)
                            let output = b.element(1_971_532 + index * 3)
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
                            b.setButton(output, description: "Stereo Output",
                                help: "Output slot. Choose the channel strip output.", x: 0, y: 0, width: 1, height: 1)
                            b.setChildren(output, []); b.setActionNames(output, [kAXPressAction as String])
                            b.setChildren(owner, b.makeAXRuntime().children(owner) + [volume, pan, output])
                        }
                        for node in [mainRoot, mainMenu] { b.setRole(node, kAXMenuRole as String) }
                        for (node, title) in [(mainEcho, "Stereo Output"), (mainParent, "Output"),
                                              (mainLeaf, "Stereo Output"), (mainPhysical, "Output 3-4")] {
                            b.setRole(node, kAXMenuItemRole as String)
                            b.setAttribute(node, kAXTitleAttribute as String, title)
                            b.setAttribute(node, kAXEnabledAttribute as String, true)
                            b.setChildren(node, []); b.setActionNames(node, [kAXPressAction as String])
                        }
                        for node in [mainEcho, mainLeaf] { b.setAttribute(node, "AXMenuItemMarkChar", "✓") }
                        b.setAttribute(mainPhysical, "AXMenuItemMarkChar", "")
                        b.setChildren(mainRoot, [mainEcho, mainParent]); b.setChildren(mainParent, [mainMenu])
                        b.setChildren(mainMenu, combinedOutputSend == nil ? [mainLeaf] : [mainLeaf, mainPhysical])
                        b.setActionNames(mainRoot, [kAXCancelAction as String])
                    }
                    if canonicalBusReceiverFault == "missing_before" {
                        b.setChildren(f.strips[0], b.makeAXRuntime().children(f.strips[0]).filter {
                            !CFEqual($0, b.element(1_965_2680))
                        })
                    }
                    let originalAction = try #require(f.routingAction)
                    let originalRead = f.routingRead
                    if canonicalBusReceiverFault == "checked_inverse_help" {
                        f.routingRead = { element, attribute in
                            originalRead?(element, attribute)
                            if f.routingChangedSendPublished, !f.routingLateScopeInjected,
                               CFEqual(element, renewedSend[1]), attribute == kAXRoleAttribute as String {
                                f.routingClassifierHelpReads += 1
                                if f.routingClassifierHelpReads == inverseHelpRole {
                                    f.routingLateScopeInjected = true
                                    b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                                }
                            }
                            if f.routingLateScopeInjected, attribute == kAXHelpAttribute as String {
                                if f.routingForeignHelpReads == 0 {
                                    f.routingForeignHelpFirstStack = Thread.callStackSymbols
                                }
                                f.routingForeignHelpReads += 1
                            }
                        }
                    }
                    f.routingAction = { element, action in
                        do {
                            if action == kAXPressAction as String,
                               (0...f.strips.count).contains(where: { CFEqual(element, b.element(1_971_532 + $0 * 3)) }) {
                                if captureInputReadScope != nil, !f.routingInputReadRenewalArmed {
                                    f.routingOutputOpenDiscoveryStart = f.coupledGuardPopulationScans
                                }
                                b.setChildren(f.mixer, b.makeAXRuntime().children(f.mixer) + [mainRoot])
                                return true
                            }
                            if CFEqual(element, mainRoot), action == kAXCancelAction as String {
                                if let start = f.routingOutputOpenDiscoveryStart {
                                    f.routingOutputOpenDiscoveryCounts.append(f.coupledGuardPopulationScans - start)
                                    f.routingOutputOpenDiscoveryStart = nil
                                }
                                b.setChildren(f.mixer, b.makeAXRuntime().children(f.mixer).filter { !CFEqual($0, mainRoot) })
                                return true
                            }
                            if combinedOutputSend != nil, action == kAXPressAction as String,
                               CFEqual(element, mainPhysical) || CFEqual(element, mainLeaf) {
                                f.routingMainOutputPresses += 1
                                let physical = CFEqual(element, mainPhysical)
                                b.setAttribute(b.element(1_971_535), kAXDescriptionAttribute as String,
                                    physical ? "Output 3-4" : "Stereo Output")
                                b.setAttribute(mainEcho, kAXTitleAttribute as String,
                                    physical ? "Output 3-4" : "Stereo Output")
                                b.setAttribute(mainEcho, "AXMenuItemMarkChar", "✓")
                                b.setAttribute(mainLeaf, "AXMenuItemMarkChar", physical ? "" : "✓")
                                b.setAttribute(mainPhysical, "AXMenuItemMarkChar", physical ? "✓" : "")
                                var rows = b.makeAXRuntime().children(f.mixer).filter { !CFEqual($0, mainRoot) }
                                if combinedOutputSend == "output_replacement_cancel_after_both", physical {
                                    let retained = b.makeAXRuntime().children(f.strips[1]).filter { child in
                                        !originalSend.contains(where: { CFEqual($0, child) })
                                    }
                                    b.setChildren(replacement, retained + renewedSend)
                                    f.routingReplacement = replacement
                                    rows = rows.map { CFEqual($0, f.strips[1]) ? replacement : $0 }
                                    b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, replacement)
                                }
                                b.setChildren(f.mixer, rows)
                                return true
                            }
                        }
                        if action == kAXPressAction as String,
                           CFEqual(element, input) || CFEqual(element, b.element(1_965_2680)) || CFEqual(element, sourceInput) {
                            let ownInput = CFEqual(element, sourceInput)
                            let bus = CFEqual(element, input) ? 2 : 1
                            if f.routingInputReadRenewalArmed, canonicalBusReceiverFault == "physical_source", !ownInput,
                               let count = f.routingSourceInputCancelledAtSelectionCount {
                                #expect(f.selections.count > count,
                                    "The canonical caller must actually re-observe its header after Source Input Cancel")
                                f.routingSourceInputFreshHeaderChallenges += 1
                                f.routingSourceInputCancelledAtSelectionCount = nil
                            }
                            f.routingCanonicalInputBuses.append(ownInput ? 0 : bus)
                            let appliesToReceiver = canonicalBusReceiverFault?.hasPrefix(ownInput ? "checked_source_"
                                : bus == 1 ? "checked_before_" : "checked_after_") == true
                            let contradicted = appliesToReceiver && (canonicalBusReceiverFault?.hasSuffix("at_capture") == true
                                || f.routingLateScopeInjected
                                || (canonicalBusReceiverFault?.hasSuffix("after_forward") == true && f.routingDestinationPresses > 0))
                            if contradicted { f.routingCanonicalContradictedInputs.append(ownInput ? 0 : bus) }
                            // The original caption and native owner stay unchanged. Only the actual
                            // checked input differs, which a caption-only guard cannot observe.
                            b.setAttribute(inputEcho, kAXTitleAttribute as String, ownInput ? "Input 1" : "Bus \(bus)")
                            for (offset, leaf) in inputBuses.enumerated() {
                                let checked = ownInput ? (contradicted ? 2 : 0) : (contradicted ? 3 : bus)
                                b.setAttribute(leaf, "AXMenuItemMarkChar", offset + 1 == checked ? "✓" : "")
                            }
                            if ownInput { b.setAttribute(physicalLeaf, "AXMenuItemMarkChar", contradicted ? "" : "✓") }
                            b.setChildren(inputRoot, [inputEcho] + (ownInput ? [physicalParent] : []) + [inputBusParent])
                            let rows = b.makeAXRuntime().children(f.mixer)
                            b.setChildren(f.mixer, rows + [inputRoot]); f.inputMenuPresses += 1
                            if canonicalBusReceiverFault == "physical_source_scoped_input",
                               f.routingInputReadRenewalArmed || captureInputReadScope != nil {
                                f.routingInputOpenDiscoveryStart = f.coupledGuardPopulationScans
                            }
                            return true
                        }
                        if CFEqual(element, inputRoot), action == kAXCancelAction as String {
                            if let start = f.routingInputOpenDiscoveryStart {
                                f.routingInputOpenDiscoveryCounts.append(f.coupledGuardPopulationScans - start)
                                f.routingInputOpenDiscoveryStart = nil
                            }
                            b.setChildren(f.mixer, b.makeAXRuntime().children(f.mixer).filter { !CFEqual($0, inputRoot) })
                            if f.routingInputReadRenewalArmed, canonicalBusReceiverFault == "physical_source",
                               f.routingCanonicalInputBuses.last == 0 {
                                f.routingSourceInputCancelledAtSelectionCount = f.selections.count
                            }
                            if sourceInputReadRenewal, f.routingInputReadRenewalArmed, !f.routingInputReadRenewed,
                               canonicalBusReceiverFault == "physical_source_read_renewal" || f.routingDestinationPresses == 1 {
                                f.routingInputReadRenewed = true
                                let readSource = canonicalBusReceiverFault == "physical_source_read_renewal"
                                    ? replacement : b.element(1_971_570)
                                b.setRole(readSource, kAXLayoutItemRole as String)
                                b.setAttribute(readSource, kAXNumberOfCharactersAttribute as String, 0)
                                b.setAttribute(readSource, kAXInsertionPointLineNumberAttribute as String, 0)
                                f.routingReplacement = readSource
                                b.setChildren(readSource, [name] + renewedSend + [sourceInput]
                                    + [b.element(1_971_533), b.element(1_971_534), b.element(1_971_535)])
                                let peer = b.element(1_971_560)
                                b.setRole(peer, kAXLayoutItemRole as String)
                                b.setAttribute(peer, kAXNumberOfCharactersAttribute as String, 0)
                                b.setAttribute(peer, kAXInsertionPointLineNumberAttribute as String, 0)
                                b.setChildren(peer, b.makeAXRuntime().children(f.strips[0]))
                                f.routingOtherReplacement = peer
                                b.setChildren(f.mixer, [peer, readSource] + Array(f.strips.dropFirst(2))
                                    + [receiver] + (hydrationPeer.map { [$0] } ?? []))
                                if hydrationPeer != nil {
                                    #expect(f.routingNameWrites == ["Selected Canonical"],
                                        "The peer must become readable only after the actual owned name and Input renewal")
                                    b.setAttribute(hydrationInput, kAXDescriptionAttribute as String, "Bus 9")
                                    b.setAttribute(hydrationInput, kAXHelpAttribute as String, "Input slot. Choose the channel strip input.")
                                    b.setAttribute(hydrationOutput, kAXDescriptionAttribute as String, "Stereo Output")
                                }
                                b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, readSource)
                                switch canonicalBusReceiverFault {
                                case "physical_source_inverse_read_renewal_peer_volume":
                                    b.setAttribute(b.element(1_971_530), kAXValueAttribute as String, NSNumber(value: 101.0))
                                case "physical_source_inverse_read_renewal_level":
                                    b.setAttribute(b.element(1_965_2644), kAXValueAttribute as String, 1)
                                case "physical_source_inverse_read_renewal_mode":
                                    b.setAttribute(mode, kAXTitleAttribute as String, "Pre Fader")
                                case "physical_source_inverse_read_renewal_destination":
                                    b.setAttribute(echo, kAXTitleAttribute as String, "Bus 1 → Existing")
                                    b.setAttribute(destination, "AXMenuItemMarkChar", "✓")
                                    b.setAttribute(busTwo, "AXMenuItemMarkChar", "")
                                case "physical_source_inverse_read_renewal_project":
                                    b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                                default: break
                                }
                            }
                            if let mixerNameAfterInputRead, !f.routingNamePropagatedDuringInputRead,
                               f.routingNameWrites == ["Selected Canonical"], f.routingDestinationPresses == 0 {
                                f.routingNamePropagatedDuringInputRead = true
                                b.setAttribute(f.routingReplacement == nil || stableDestinationControls
                                    ? b.element(1_965_711) : name, kAXValueAttribute as String, mixerNameAfterInputRead)
                                // A Send redraw must retain that actual source name;
                                // it is not a second external rename back to Duplicate.
                                b.setAttribute(name, kAXValueAttribute as String, mixerNameAfterInputRead)
                            }
                            return true
                        }
                        let forward = CFEqual(element, canonicalBusStereoReturn ? stereo : busTwo) && action == kAXPressAction as String
                        let inverse = combinedOutputSend != "main_output_drift_after_send_removal"
                            && CFEqual(element, destination) && action == kAXPressAction as String
                        if (forward && !canonicalBusStereoReturn) || inverse {
                            f.routingBusLeafPresses.append(forward ? 2 : 1)
                        }
                        // Reuse the source redraw model while retaining this untouched receiver.
                        let acknowledged = originalAction(forward ? destination : inverse ? stereo : element, action)
                        if sourceInputReadRenewal, let peer = f.routingOtherReplacement {
                            b.setChildren(f.mixer, b.makeAXRuntime().children(f.mixer).map {
                                CFEqual($0, f.strips[0]) ? peer : $0
                            })
                        }
                        let currentSource = f.routingReplacement ?? f.strips[1]
                        if canonicalBusReceiverFault?.contains("source") == true {
                            let currentChildren = b.makeAXRuntime().children(currentSource)
                            if !currentChildren.contains(where: { CFEqual($0, sourceInput) }) {
                                b.setChildren(currentSource, currentChildren + [sourceInput])
                            }
                        }
                        do {
                            let fields = [b.element(1_971_533), b.element(1_971_534), b.element(1_971_535)]
                            let observed = b.makeAXRuntime().children(currentSource)
                            b.setChildren(currentSource, observed + fields.filter { control in
                                !observed.contains(where: { CFEqual($0, control) })
                            })
                        }
                        if forward || inverse {
                            b.setAttribute(echo, kAXTitleAttribute as String, forward
                                ? (canonicalBusStereoReturn ? "Stereo Output" : "Bus 2 → Existing") : "Bus 1 → Existing")
                            b.setAttribute(echo, "AXMenuItemMarkChar", "✓")
                            b.setAttribute(stereo, "AXMenuItemMarkChar", forward && canonicalBusStereoReturn ? "✓" : "")
                            b.setAttribute(destination, "AXMenuItemMarkChar", forward ? "" : "✓")
                            b.setAttribute(busTwo, "AXMenuItemMarkChar", forward && !canonicalBusStereoReturn ? "✓" : "")
                        }
                        for owner in [receiver] + (hydrationPeer.map { [$0] } ?? []) {
                            let children = b.makeAXRuntime().children(f.mixer)
                            if !children.contains(where: { CFEqual($0, owner) }) {
                                b.setChildren(f.mixer, children + [owner])
                            }
                        }
                        return acknowledged
                    }
                }
                try await configureCanonicalBusChange()
            }
            if let hydrationPeer {
                b.setRole(hydrationPeer, kAXLayoutItemRole as String)
                b.setAttribute(hydrationPeer, kAXNumberOfCharactersAttribute as String, 0)
                b.setAttribute(hydrationPeer, kAXInsertionPointLineNumberAttribute as String, 0)
                let peerName = b.element(1_971_803)
                b.setRole(peerName, kAXTextFieldRole as String)
                b.setAttribute(peerName, kAXDescriptionAttribute as String, "Name")
                b.setAttribute(peerName, kAXValueAttribute as String, "Unrequested Peer")
                b.setChildren(peerName, [])
                b.setButton(hydrationInput, description: "Input", help: "", x: 0, y: 0, width: 1, height: 1)
                b.setButton(hydrationOutput, description: "Output",
                    help: "Output slot. Choose the channel strip output.", x: 0, y: 0, width: 1, height: 1)
                b.setChildren(hydrationInput, []); b.setChildren(hydrationOutput, [])
                b.setChildren(hydrationPeer, [peerName, hydrationInput, hydrationOutput])
                b.setChildren(f.mixer, b.makeAXRuntime().children(f.mixer) + [hydrationPeer])
                if let fault = peerDisplaySecondSampleFault {
                    let originalRead = f.routingRead
                    f.routingRead = { element, attribute in
                        originalRead?(element, attribute)
                        guard f.routingInputReadRenewed, f.routingNameWrites.first == "Selected Canonical",
                              f.routingDestinationPresses == 0, CFEqual(element, peerName),
                              attribute == kAXValueAttribute as String,
                              let sample = AXHelpers.StripHelpSamples.current else { return }
                        // Retain each actual row sampler, so a recycled address
                        // cannot manufacture a distinct corroborating read.
                        if !f.peerHydrationSamples.contains(where: { $0 === sample }) {
                            f.peerHydrationSamples.append(sample)
                        }
                        guard f.peerHydrationSamples.count == 2, !f.peerHydrationFaultInjected else { return }
                        f.peerHydrationFaultInjected = true
                        switch fault {
                        case "input": b.setAttribute(hydrationInput, kAXDescriptionAttribute as String, "Bus 10")
                        case "slot":
                            let replacement = b.element(1_971_804)
                            b.setButton(replacement, description: "Bus 9", help: "Input slot. Choose the channel strip input.",
                                x: 0, y: 0, width: 1, height: 1)
                            b.setChildren(replacement, [])
                            b.setChildren(hydrationPeer, [peerName, replacement, hydrationOutput])
                        case "owner":
                            let replacement = b.element(1_971_805)
                            b.setRole(replacement, kAXLayoutItemRole as String)
                            b.setAttribute(replacement, kAXNumberOfCharactersAttribute as String, 0)
                            b.setAttribute(replacement, kAXInsertionPointLineNumberAttribute as String, 0)
                            b.setChildren(replacement, [peerName, hydrationInput, hydrationOutput])
                            b.setChildren(f.mixer, b.makeAXRuntime().children(f.mixer).map {
                                CFEqual($0, hydrationPeer) ? replacement : $0
                            })
                        case "project": b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                        default: Issue.record("Unknown corroborating peer fault")
                        }
                    }
                }
            }
            if sendGeometry {
                f.setInputGeometry(top: 100, renewed: false)
                f.routingSelection = { index in
                    if index == 0, f.routingDestinationPresses > 0 {
                        f.setInputGeometry(top: 100, renewed: true)
                    }
                }
                let originalAction = try #require(f.routingAction)
                f.routingAction = { element, action in
                    let writes = f.routingDestinationPresses
                    let acknowledged = originalAction(element, action)
                    if f.routingDestinationPresses > writes {
                        // Native counterexample: a transient post-press layout
                        // is not the original presentation restoration duty.
                        f.setInputGeometry(top: 115, renewed: true)
                    }
                    return acknowledged
                }
            }
            if forwardNameMovesFocus {
                let selection = f.routingSelection
                f.routingSelection = { index in
                    selection?(index)
                    guard f.routingNameConfirms > 0 else { return }
                    b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String,
                        [index == 0 ? f.routingReplacement ?? f.strips[1] : f.routingOtherReplacement ?? f.strips[0]])
                    restoredNameCaption?.headerSelected(f, index: index)
                }
            }
            if initialNameRailFocus {
                f.selectionKeepsPassiveRailFocus = true
                b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
                b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
            }
            if measureForwardAssociations {
                let selection = f.routingSelection
                f.routingSelection = { index in
                    selection?(index)
                    if f.routingDestinationPresses == 1 { f.routingForwardSelections.append(index) }
                }
            }
            let before = try await inspect(f, cache: cache, registry: registry,
                domains: inspectSendWitness == nil && canonicalSend == nil ? ["associations"] : ["tracks", "strips", "associations", "routing"],
                scope: initialNameRailFocus ? "selection"
                    : captureInputReadScope ?? (canonicalBusReceiverFault == "physical_source_read_renewal" ? "selection" : "whole_project"))
            if let captureInputReadScope {
                #expect(f.routingDestinationPresses == 0 && f.routingNameWrites.isEmpty,
                    "Capture reads must not cross a data-write boundary")
                let scans = f.routingInputOpenDiscoveryCounts
                let outputScans = f.routingOutputOpenDiscoveryCounts
                #expect(!scans.isEmpty, "Reach the captured source's actual Input popup")
                #expect(outputScans.count >= 2, "Reach the captured source's actual main Output and Send popups")
                if captureInputReadScope == "selection" {
                    #expect(scans.allSatisfy { $0 == 0 },
                        "The admitted selected capture must retain its original native scope during Input reads: \(scans)")
                    #expect(outputScans.allSatisfy { $0 == 0 },
                        "Main Output and Send reads retain that same actual scope: \(outputScans)")
                } else {
                    #expect(scans.contains { $0 > 0 }, "Whole-project capture keeps its existing discovery path")
                    #expect(outputScans.contains { $0 > 0 }, "Whole-project Output capture keeps its existing discovery path")
                }
                f.routingInputOpenDiscoveryCounts.removeAll()
            }
            if ["changed_control", "typed_mode_changed_control"].contains(inspectSendWitness ?? ""), before["snapshot_id"] == nil {
                #expect(f.routingLateScopeInjected && f.routingDestinationPresses == 0)
                #expect(before["state"] as? String == "C")
                return
            }
            let id = try #require(before["snapshot_id"] as? String, "Actual initial capture: \(before)")
            let capture = try #require(await cache.retainedInspection(id: id)).capture
            if let hydrationPeer {
                let peer = try #require(capture.channelStrips.first {
                    $0.physicalBinding.map { CFEqual($0.strip, hydrationPeer) } == true
                })
                #expect(peer.input == nil && peer.inputObservation?.state == .unreadable)
                #expect(peer.output == "Output")
            }
            let row = try #require(capture.channelStrips.indices.first {
                capture.channelStrips[$0].physicalBinding.map { CFEqual($0.strip, f.strips[1]) } == true
            })
            let reference = try #require(capture.mixerReference(at: row))
            let originalPair = try #require(capture.freshPopulation?.selectionAssociations.first {
                CFEqual($0.strip.strip, f.strips[1])
            })
            #expect(CFEqual(originalPair.track.header, f.headers[0]))
            if canonicalBus {
                let checked = capture.freshPopulation?.checkedOutputs.filter {
                    $0.source.matches(originalPair.strip) && $0.sendOrdinal == 1
                } ?? []
                try #require(checked.count == 1, "The matching Bus case must begin with an actual captured checked Send")
                #expect(checked.first?.assignment == .bus(1))
                #expect(checked.first?.sendNonRoutingChecks == ["Post Fader"])
                #expect(checked.first?.sendControl != nil)
                if canonicalBusChange {
                    let receiver = try #require(capture.channelStrips.first {
                        $0.physicalBinding.map { CFEqual($0.strip, b.element(1_971_500)) } == true
                    })
                    #expect(receiver.inputObservation?.source == (canonicalBusReceiverFault == "missing_after" ? "Bus 3" : "Bus 2"))
                    #expect(receiver.inputSlotBinding != nil)
                }
            }
            if let canonicalSend {
                func runCanonicalSendPhase() async throws {
                    let router = ChannelRouter(), gate = LogicMutationGate()
                    guard case .issued(let project)? = capture.projectIssuance else {
                        Issue.record("The capture must issue its actual project"); return
                    }
                    let target = try #require(capture.issued?.byRow[0])
                    let key = combinedOutputSend.map { "canonical-output-send-" + $0 }
                        ?? (canonicalPhysical ? "canonical-physical-send-" : "canonical-send-") + canonicalSend
                    let journal = SagaJournal()
                    await router.register(SendRemovalSagaResultBoundary(base: f.channel(), journal: journal,
                        mode: ["cancel_after_output", "output_replacement_cancel_after_both"].contains(combinedOutputSend ?? "") ? "cancel"
                            : canonicalSend == "cancel" ? "cancel" : "completed",
                        operation: combinedOutputSend == nil
                            || ["output_replacement_cancel_after_both", "main_output_drift_after_send",
                                "main_output_drift_after_send_removal"].contains(combinedOutputSend ?? "")
                            ? "mixer.set_send_output_verified" : "mixer.set_output_verified",
                        idempotencyKey: key,
                        afterForward: {
                            if combinedOutputSend == "post_output_send_drift" {
                                b.setAttribute(mode, "AXMenuItemMarkChar", "")
                                b.setAttribute(preFader, "AXMenuItemMarkChar", "✓")
                                f.routingLateScopeInjected = true
                            }
                            if ["main_output_drift_after_send", "main_output_drift_after_send_removal"]
                                .contains(combinedOutputSend ?? "") {
                                b.setAttribute(b.element(1_971_535), kAXDescriptionAttribute as String, "Stereo Output")
                                b.setAttribute(b.element(1_971_551), kAXTitleAttribute as String, "Stereo Output")
                                b.setAttribute(b.element(1_971_551), "AXMenuItemMarkChar", "✓")
                                b.setAttribute(b.element(1_971_554), "AXMenuItemMarkChar", "✓")
                                b.setAttribute(b.element(1_971_555), "AXMenuItemMarkChar", "")
                                f.routingLateScopeInjected = true
                            }
                        },
                        beforeForward: {
                            if canonicalName, canonicalSend == "late_name" {
                                b.setAttribute(nameField, kAXDescriptionAttribute as String, "External")
                                b.setAttribute(f.headers[0], kAXTitleAttribute as String, "External")
                                f.routingLateScopeInjected = true
                            }
                            if canonicalSend == "late_replacement" {
                                let decoy = b.element(1_965_2799)
                                b.setButton(decoy, description: "list", x: 0, y: 0, width: 1, height: 1)
                                b.setChildren(decoy, []); b.setActionNames(decoy, [kAXPressAction as String])
                                b.setChildren(b.element(1_965_2621), [b.element(1_965_2622), decoy])
                                f.routingLateScopeInjected = true
                            }
                        }))
                    let dependencies = HandlerDependencies(router: router, cache: cache, targetRegistry: registry,
                        poller: StatePoller(axChannel: f.channel(), cache: cache,
                            runtime: .init(hasVisibleWindow: { false }, keyboardFocus: { .notTextEditing })),
                        dialogPresent: { false }, supportBundleExporter: nil, sagaJournal: journal,
                        mutationGate: gate, liveTrackNames: { [:] }, verifiedGate: VerifiedOpGate())
                    let planHandler = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "plan_session_repair"))
                    var sendIntent: [String: Value] = ["target": .string("source"),
                        canonicalSend == "physical_slot" ? "physical_slot" : "observed_ordinal": .int(1)]
                    if combinedOutputSend == "main_output_drift_after_send_removal" {
                        sendIntent["remove"] = .bool(true)
                    } else if canonicalBusStereoReturn {
                        sendIntent["output"] = .object(["kind": .string("stereo_output")])
                    } else if canonicalBus {
                        sendIntent["bus"] = .int(canonicalBusChange || canonicalSend == "nonmatching_bus" ? 2 : 1)
                    } else if canonicalPhysical {
                        sendIntent["output"] = (freshBusStereoReturn || (canonicalMatching ? !freshPhysicalReturn : freshPhysicalReturn && canonicalSend != "unsupported_pair")) ? .object(["kind": .string("stereo_output")])
                            : .object(["kind": .string("physical"), "ports": .array(canonicalSend == "unsupported_pair" ? [.int(1), .int(2)] : [.int(3), .int(4)])])
                    } else { sendIntent["remove"] = .bool(true) }
                    if canonicalSend == "physical_removal" {
                        sendIntent["output"] = nil
                        sendIntent["remove"] = .bool(true)
                    }
                    var policy: [String: Value] = ["schema": .string(ProjectSessionAudit.intentPolicySchema),
                        "project_ref": .string(project.rawValue),
                        "targets": .array([.object(["handle": .string("source"), "track_ref": .string(target.rawValue)])]),
                        "sends": .array([.object(sendIntent)])]
                    if combinedOutputSend != nil {
                        policy["outputs"] = .array([.object(["target": .string("source"),
                            "output": .object(["kind": .string("physical"),
                                "ports": .array([.int(3), .int(4)])])])])
                    }
                    if canonicalSend == "mixed" { policy["presentation"] = .object(["mixer_visible": .bool(true)]) }
                    if ["missing_witness", "decoded"].contains(canonicalSend) {
                        var fresh = capture.freshPopulation
                        let withoutControl: [SessionPopulationObservation.HeldCheckedOutput] = (fresh?.checkedOutputs ?? []).map { reading in
                            var copy = reading; copy.sendControl = nil; return copy
                        }
                        fresh?.checkedOutputs = withoutControl
                        let rows = canonicalSend == "decoded"
                            ? try JSONDecoder().decode([ChannelStripState].self, from: JSONEncoder().encode(capture.channelStrips))
                            : capture.channelStrips
                        let altered = SessionPopulationObservation.Capture(before: capture.before, after: capture.after,
                            projectEpoch: capture.projectEpoch, project: capture.project, tracks: capture.tracks,
                            tracksFetchedAt: capture.tracksFetchedAt, channelStrips: rows,
                            mixerFetchedAt: capture.mixerFetchedAt, fileTrackCount: capture.fileTrackCount,
                            projectFileNotBound: capture.projectFileNotBound, requestedProjectMatches: capture.requestedProjectMatches,
                            referencesEnabled: capture.referencesEnabled, targetSnapshot: capture.targetSnapshot,
                            issued: capture.issued, projectIssuance: capture.projectIssuance,
                            beganAt: capture.beganAt, endedAt: capture.endedAt, captureID: capture.captureID,
                            freshPopulation: fresh, mixerReferences: capture.mixerReferences)
                        guard case .accepted(let parsed) = ProjectSessionAudit.parseIntentPolicy(policy) else {
                            Issue.record("The explicit selector must parse"); return
                        }
                        let request = try #require(await cache.retainedInspection(id: id)).request
                        let blocked = try ProjectSessionAudit.buildCanonicalRepairPlan(policy: parsed, policyValue: .object(policy),
                            names: canonicalName ? [.init(target: "source", name: "Selected Canonical")] : [],
                            capture: altered, request: request, snapshotCurrent: true)
                        let executable = try #require(sharedJSONObject(blocked.json)?["executable"] as? Bool)
                        #expect(!executable)
                        #expect(f.routingDestinationPresses == 0)
                        if canonicalName { #expect(f.routingNameWrites.isEmpty) }
                        return
                    }
                    var planArguments: [String: Value] = ["snapshot_id": .string(id), "policy": .object(policy)]
                    if canonicalName {
                        #expect(ExactTrackNameAdapter.hasCapturedCoupledFootprint(.init(projectReference: project,
                            targetReference: target, expectedBefore: "Duplicate", desiredAfter: "Selected Canonical"), capture: capture))
                        planArguments["names"] = .array([.object([
                            "target": .string("source"), "name": .string("Selected Canonical")])])
                    }
                    let plannedText = sharedToolText(await planHandler(dependencies, planArguments))
                    let planned = try #require(sharedJSONObject(plannedText))
                    if canonicalBusReceiverFault?.hasPrefix("missing_") == true
                        && !(canonicalBusStereoReturn && canonicalBusReceiverFault == "missing_after") {
                        let executable = try #require(planned["executable"] as? Bool)
                        #expect(!executable)
                        #expect(f.routingDestinationPresses == 0)
                        #expect(f.routingBusLeafPresses.isEmpty)
                        return
                    }
                    if ["physical_slot", "mixed", "unsupported_pair", "physical_removal", "nonmatching_bus"].contains(canonicalSend) {
                        let executable = try #require(planned["executable"] as? Bool)
                        #expect(!executable)
                        #expect(f.routingDestinationPresses == 0)
                        if canonicalName { #expect(f.routingNameWrites.isEmpty) }
                        return
                    }
                    let executable = try #require(planned["executable"] as? Bool)
                    try #require(executable, "Actual plan: \(plannedText)")
                    let planID = try #require(planned["plan_id"] as? String)
                    let digest = try #require(planned["digest"] as? String)
                    let preview = try #require(planned["steps"] as? [[String: Any]])
                    let contradictionsBeforeApply = f.routingCanonicalContradictedInputs.count
                    if canonicalBusReceiverFault?.hasSuffix("after_preview") == true { f.routingLateScopeInjected = true }
                    if sourceInputReadRenewal || canonicalBusReceiverFault == "physical_source"
                        || canonicalBusReceiverFault == "physical_source_scoped_input" {
                        f.routingInputReadRenewalArmed = true
                    }
                    if canonicalName {
                        try #require(executable, "The combined task must be executable, not a supported subset")
                        if initialNameRailFocus {
                            let focus: AXUIElement = try #require(AXHelpers.getAttribute(f.app,
                                kAXFocusedUIElementAttribute as String, runtime: b.makeAXRuntime()))
                            #expect(CFEqual(focus, f.rail), "The accepted capture must retain the observed initial rail focus")
                            #expect(f.routingNameWrites.isEmpty && f.routingDestinationPresses == 0)
                        }
                        #expect(preview.count == 2)
                        #expect(preview.first?["kind"] as? String == "name")
                        #expect(preview.last?["kind"] as? String == "local_send_output")
                        #expect(preview.last?["dependencies"] as? [String] == ["name_source"])
                        if canonicalSend == "replacement" {
                            let decoy = b.element(1_965_2799)
                            b.setButton(decoy, description: "list", x: 0, y: 0, width: 1, height: 1)
                            b.setChildren(decoy, []); b.setActionNames(decoy, [kAXPressAction as String])
                            b.setChildren(b.element(1_965_2621), [b.element(1_965_2622), decoy])
                        }
                        if canonicalSend == "wrong_project" {
                            b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                        }
                        let apply = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "apply_session_repair"))
                        let arguments: [String: Value] = ["plan_id": .string(planID),
                            "digest": .string(canonicalSend == "wrong_digest" ? String(repeating: "0", count: 64) : digest),
                            "confirmed": .bool(true), "idempotency_key": .string(key)]
                        if canonicalSend == "expired" { f.expireRetainedCapture = true }
                        let result: CallTool.Result
                        if measureChangedPermissionCensus {
                            result = await AccessibilityChannel.$sendChangeObserver.withValue({ proof in
                                let priorChildrenRead = f.routingChildrenRead
                                f.routingChildrenRead = { element in
                                    priorChildrenRead?(element)
                                    if CFEqual(element, proof.control.list) {
                                        f.routingChangedPermissionControlWalks += 1
                                    }
                                }
                                defer { f.routingChildrenRead = priorChildrenRead }
                                f.routingChangedPermissionControlWalks = 0
                                let current = AXLogicProElements.assignedSendMenuControl(in: proof.source.pair.strip.strip,
                                    ordinal: proof.control.ordinal, runtime: f.logic().ax)
                                if let current {
                                    #expect(proof.control.matches(current),
                                        "Measure the current native control from the actual published effect")
                                } else { Issue.record("The actual published effect must retain its current native control") }
                                let singleCensusControlWalks = f.routingChangedPermissionControlWalks
                                #expect(singleCensusControlWalks > 0, "The independent calibration must actually walk the native Send control")
                                f.routingChangedPermissionControlWalks = 0
                                #expect(proof.permits(runtime: f.logic()), "The actual current effect remains owned")
                                print("Changed Send control walks: calibration=\(singleCensusControlWalks), custody=\(f.routingChangedPermissionControlWalks)")
                                #expect(f.routingChangedPermissionControlWalks == singleCensusControlWalks,
                                    "Control identity and protected slots need one complete native Send census, retaining its source/Help bookends")
                                f.routingChangedSendPublished = true
                            }) { await apply(dependencies, arguments) }
                        } else { result = await apply(dependencies, arguments) }
                        let body = try #require(sharedJSONObject(sharedToolText(result)))
                        try f.expectCanonicalInverseMeasurements(body, measuringAssociations: measureInverseAssociations,
                            singleWriterPopup: singleInverseWriterPopup)
                        if restoredNameCaption?.verifyRefusal(f, body: body) == true { return }
                        if sourceInputReadRenewal { #expect(f.routingInputReadRenewed, "Reach the actual owned Input source renewal") }
                        if let fault = peerDisplaySecondSampleFault {
                            #expect(f.peerHydrationFaultInjected && f.peerHydrationSamples.count >= 2,
                                "The fault must reach two distinct actual native population samplers after the owned name")
                            #expect(f.routingNameWrites.first == "Selected Canonical")
                            #expect(f.routingDestinationPresses == 0 && f.routingBusLeafPresses.isEmpty)
                            #expect(body["state"] as? String != "A" && body["saga_state"] as? String != "completed",
                                "Actual corroboration refusal: \(sharedToolText(result))")
                            if fault == "input" {
                                #expect(b.attributeValue(hydrationInput, kAXDescriptionAttribute as String) as? String == "Bus 10")
                            }
                            if fault == "slot" {
                                #expect(b.makeAXRuntime().children(hydrationPeer!).contains { CFEqual($0, b.element(1_971_804)) })
                            }
                            if fault == "project" {
                                #expect(b.attributeValue(f.window, kAXDocumentAttribute as String) as? String == "file:///tmp/Foreign.logicx")
                            }
                            return
                        }
                        try f.expectNamedSendInputFootprint()
                        if expireInspectionBeforeSendDispatch {
                            #expect(f.captureExpiredAtCheckedSendDispatch)
                            #expect(f.expireRetainedCapture)
                            #expect(await cache.retainedInspection(id: id) == nil)
                        }
                        if expireInspectionBeforeSendRead {
                            #expect(f.inspectionExpiredBeforeSendRead)
                            #expect(await cache.retainedInspection(id: id) == nil)
                        }
                        if mixerNameAfterInputRead != nil {
                            #expect(f.routingNamePropagatedDuringInputRead,
                                "The changed Mixer name must be observed after an actual owned name and input popup")
                        }
                        if canonicalBusReceiverFault?.hasPrefix("checked_") == true {
                            #expect(f.routingCanonicalContradictedInputs.count > contradictionsBeforeApply,
                                "The named task must reach the actual changed input proof")
                            let afterForward = canonicalBusReceiverFault?.hasSuffix("after_forward") == true
                            let expectedDestinationPresses: Int = afterForward ? 1 : 0
                            #expect(f.routingDestinationPresses == expectedDestinationPresses)
                            #expect(f.routingBusLeafPresses == (afterForward ? [2] : []),
                                "A changed receiver cannot authorize the forward or owned inverse leaf")
                            #expect(body["state"] as? String == (afterForward ? "B" : "C"),
                                "Actual named refusal: \(sharedToolText(result))")
                            #expect(body["saga_state"] as? String == (afterForward ? "partiallyCompensated" : "fullyCompensated"))
                            #expect(f.routingNameWrites == ["Selected Canonical", "Duplicate"])
                            #expect(b.attributeValue(f.headers[0], kAXTitleAttribute as String) as? String == "Duplicate")
                        } else if decidingSendFault == "mode" {
                            #expect(f.routingDecidingSendFaultInjected, "Reach the renewed source's actual deciding writer popup")
                            #expect(f.routingDestinationPresses == 0 && f.routingBusLeafPresses.isEmpty)
                            #expect(body["state"] as? String == "C")
                            #expect(body["saga_state"] as? String == "fullyCompensated")
                            #expect(f.routingNameWrites == ["Selected Canonical", "Duplicate"])
                            #expect(b.attributeValue(mode, "AXMenuItemMarkChar") as? String == "")
                            #expect(b.attributeValue(preFader, "AXMenuItemMarkChar") as? String == "✓",
                                "The refusal retains the external mode change")
                        } else if inverseNameFault != nil {
                            #expect(f.routingLateScopeInjected)
                            #expect(body["saga_state"] as? String == "rollbackUncertain")
                            #expect(f.routingNameWrites == (inverseNameFault == "late_membership"
                                ? ["Selected Canonical", "Duplicate"] : ["Selected Canonical"]))
                            #expect(f.routingDestinationPresses == 2)
                            #expect(b.attributeValue(f.headers[0], kAXTitleAttribute as String) as? String
                                == (inverseNameFault == "late_membership" ? "Duplicate" : "Selected Canonical"))
                        } else if mixerNameAfterInputRead == "External" {
                            #expect(body["state"] as? String == "B")
                            #expect(body["saga_state"] as? String == "rollbackUncertain")
                            #expect(f.routingNameWrites == ["Selected Canonical"])
                            #expect(f.routingDestinationPresses == 0 && f.routingBusLeafPresses.isEmpty)
                            #expect(b.attributeValue(f.headers[0], kAXTitleAttribute as String) as? String == "Selected Canonical")
                            #expect(b.attributeValue(f.routingReplacement == nil || stableDestinationControls
                                ? b.element(1_965_711) : name, kAXValueAttribute as String) as? String == "External")
                        } else if delayedMixerName == "External" {
                            #expect(body["state"] as? String == "B")
                            #expect(body["saga_state"] as? String != "completed")
                            #expect(body["saga_state"] as? String != "fullyCompensated")
                            #expect(f.routingNameWrites == ["Selected Canonical"])
                            #expect(b.attributeValue(stableDestinationControls ? b.element(1_965_711) : name,
                                kAXValueAttribute as String) as? String == "External")
                        } else if canonicalSend == "late_name" {
                            #expect(f.routingLateScopeInjected)
                            #expect(f.routingNameWrites == ["Selected Canonical"])
                            #expect(f.routingDestinationPresses == 0, "The later Send must refuse after the approved name is lost")
                            #expect(b.attributeValue(f.headers[0], kAXTitleAttribute as String) as? String == "External")
                            #expect(body["saga_state"] as? String != "completed")
                            #expect(body["saga_state"] as? String != "fullyCompensated")
                        } else if ["replacement", "wrong_digest", "wrong_project", "expired"].contains(canonicalSend) {
                            #expect(body["state"] as? String == "C", "Actual refusal: \(sharedToolText(result))")
                            #expect(f.routingNameWrites.isEmpty && f.routingDestinationPresses == 0)
                        } else {
                            let compensated = canonicalSend == "cancel" || canonicalSend == "late_replacement"
                            #expect(body["saga_state"] as? String == (compensated ? "fullyCompensated" : "completed"),
                                "Actual apply: \(sharedToolText(result))")
                            #expect(f.routingNameWrites == (compensated ? ["Selected Canonical", "Duplicate"] : ["Selected Canonical"]))
                            #expect(f.routingDestinationPresses == (canonicalSend == "late_replacement" ? 0 : compensated ? 2 : 1))
                            #expect(b.attributeValue(f.headers[0], kAXTitleAttribute as String) as? String == (compensated ? "Duplicate" : "Selected Canonical"))
                            if mixerNameAfterInputRead != nil {
                                #expect(b.attributeValue(f.routingReplacement == nil || stableDestinationControls
                                    ? b.element(1_965_711) : name, kAXValueAttribute as String) as? String
                                    == (compensated ? "Duplicate" : "Selected Canonical"))
                            }
                            if canonicalSend == "late_replacement" {
                                #expect(f.routingLateScopeInjected && f.routingBypassMenuOpens == 0)
                            }
                        }
                        let writes = f.routingDestinationPresses
                        let nameWrites = f.routingNameWrites
                        if inverseNameMenu {
                            #expect(f.routingMenuNameOpens == 1)
                            #expect(f.routingNameConfirms == (inverseNameFault == nil || inverseNameFault == "late_membership" ? 2 : 1))
                            if inverseNameFault == nil {
                                let expectedClicks: [CGEventType] = initialNameRailFocus ? [] : forwardNameMovesFocus
                                    ? [.leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp]
                                    : [.leftMouseDown, .leftMouseUp]
                                #expect(f.routingFocusClickEvents == expectedClicks)
                                let focus: AXUIElement = try #require(AXHelpers.getAttribute(f.app,
                                    kAXFocusedUIElementAttribute as String, runtime: b.makeAXRuntime()))
                                #expect(CFEqual(focus, initialNameRailFocus ? f.rail : f.strips[1]))
                                let steps = try #require(body["steps"] as? [[String: Any]])
                                #expect(steps.count == 2)
                                for step in steps {
                                    let compensation = try #require(step["compensation"] as? [String: Any])
                                    #expect(compensation["disposition"] as? String == "verified")
                                }
                                restoredNameCaption?.verify(f)
                            }
                        }
                        _ = await apply(dependencies, arguments)
                        #expect(f.routingDestinationPresses == writes && f.routingNameWrites == nameWrites)
                        #expect(!gate.isHeldByEntitledHolder())
                        return
                    }
                    if canonicalMatching {
                        try #require(executable)
                        #expect(preview.isEmpty)
                        #expect(planned["unchanged_tasks"] as? [String] == ["send.target.source.ordinal.1"])
                        let apply = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "apply_session_repair"))
                        let arguments: [String: Value] = ["plan_id": .string(planID),
                            "digest": .string(matchingFault == "wrong_digest" ? String(repeating: "0", count: 64) : digest),
                            "confirmed": .bool(matchingFault != "unconfirmed"), "idempotency_key": .string(key)]
                        switch matchingFault {
                        case "replacement":
                            let decoy = b.element(1_965_2799)
                            b.setButton(decoy, description: "list", x: 0, y: 0, width: 1, height: 1)
                            b.setChildren(decoy, []); b.setActionNames(decoy, [kAXPressAction as String])
                            b.setChildren(b.element(1_965_2621), [b.element(1_965_2622), decoy])
                        case "late_replacement":
                            f.routingRead = { element, attribute in
                                guard CFEqual(element, b.element(1_965_721)), attribute == kAXValueAttribute as String,
                                      !f.routingLateScopeInjected else { return }
                                f.routingLateScopeInjected = true
                                let decoy = b.element(1_965_2799)
                                b.setButton(decoy, description: "list", x: 0, y: 0, width: 1, height: 1)
                                b.setChildren(decoy, []); b.setActionNames(decoy, [kAXPressAction as String])
                                b.setChildren(b.element(1_965_2621), [b.element(1_965_2622), decoy])
                            }
                        case "wrong_project": b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                        case "destination":
                            b.setAttribute(echo, kAXTitleAttribute as String, freshPhysicalReturn ? "Stereo Output" : "Output 3-4")
                            b.setAttribute(stereo, "AXMenuItemMarkChar", "")
                            b.setAttribute(destination, "AXMenuItemMarkChar", "✓")
                        case "level": b.setAttribute(b.element(1_965_2624), kAXValueAttribute as String, 1)
                        case "bypass": b.setAttribute(b.element(1_965_2622), kAXValueAttribute as String, 1)
                        case "mode": b.setAttribute(mode, kAXTitleAttribute as String, "Pre Fader")
                        case "unread_mark":
                            b.setAttribute(echo, "AXMenuItemMarkChar", "")
                            b.setAttribute(stereo, "AXMenuItemMarkChar", "")
                        case "source_retired": b.setChildren(f.mixer, [f.strips[0]])
                        case "cleanup_focus":
                            let prior = f.routingAction
                            f.routingAction = { element, action in
                                let result = prior?(element, action) ?? false
                                if CFEqual(element, root), action == kAXCancelAction as String {
                                    f.routingLateScopeInjected = true
                                    b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[0])
                                }
                                return result
                            }
                        default: break
                        }
                        let readsBeforeApply = f.routingBypassMenuOpens
                        let result = await apply(dependencies, arguments)
                        let body = try #require(sharedJSONObject(sharedToolText(result)))
                        if let matchingFault {
                            #expect(body["state"] as? String == "C", "Actual refusal for \(matchingFault): \(sharedToolText(result))")
                            #expect(f.routingDestinationPresses == 0)
                            if matchingFault == "cleanup_focus" {
                                #expect(f.routingLateScopeInjected)
                                let receipt = try #require(body["send_read_receipt"] as? [String: Any])
                                #expect(receipt["focus_restoration"] as? String == "not_restored")
                                #expect(receipt["popup_menu_state"] as? String == "closed")
                            }
                            if matchingFault == "late_replacement" { #expect(f.routingLateScopeInjected) }
                            if ["replacement", "late_replacement", "wrong_project", "level", "bypass", "source_retired", "wrong_digest", "unconfirmed"].contains(matchingFault) {
                                #expect(f.routingBypassMenuOpens == readsBeforeApply, "Invalid custody/approval refuses before opening a popup")
                            } else { #expect(f.routingBypassMenuOpens > readsBeforeApply) }
                            #expect(!gate.isHeldByEntitledHolder())
                            return
                        }
                        #expect(body["saga_state"] as? String == "completed")
                        let attempted = try #require(body["write_attempted"] as? Bool)
                        #expect(!attempted)
                        #expect(body["writes_performed"] as? Int == 0)
                        #expect(f.routingDestinationPresses == 0)
                        #expect(f.routingBypassMenuOpens > readsBeforeApply)
                        let evidence = try #require(body["goal_evidence"] as? [[String: Any]])
                        #expect(evidence.count == 1)
                        let read = try #require(evidence.first?["read"] as? [String: Any])
                        #expect(read["read_source"] as? String == "ax_send_menu_checkmark")
                        #expect(read["provenance"] as? String == "live_independent")
                        let expected = canonicalBus ? OutputAssignment.bus(1)
                            : freshPhysicalReturn ? .physical(3, 4) : .stereoOutput
                        #expect(read["observed"] as? String == expected.token)
                        let readsBeforeReplay = f.routingBypassMenuOpens
                        _ = await apply(dependencies, arguments)
                        #expect(f.routingDestinationPresses == 0)
                        #expect(f.routingBypassMenuOpens == readsBeforeReplay)
                        #expect(!gate.isHeldByEntitledHolder())
                        return
                    }
                    if combinedOutputSend != nil {
                        let sendKind = combinedOutputSend == "main_output_drift_after_send_removal"
                            ? "local_send_removal" : "local_send_output"
                        #expect(preview.map { $0["kind"] as? String } == ["local_output", sendKind])
                        #expect(preview[0]["dependencies"] as? [String] == [])
                        #expect(preview[1]["dependencies"] as? [String] == ["output_source"])
                    } else {
                        let expectedKind = combinedOutputSend == "main_output_drift_after_send_removal"
                            ? "local_send_removal" : canonicalPhysical || canonicalBusChange ? "local_send_output" : "local_send_removal"
                        #expect(preview.count == 1 && preview[0]["kind"] as? String == expectedKind)
                    }
                    let sendPreview = try #require(preview.last)
                    #expect(sendPreview["observed_ordinal"] as? Int == 1 && sendPreview["physical_slot"] == nil)
                    if canonicalPhysical {
                        let before = try #require(preview[0]["before"] as? [String: Any])
                        let after = try #require(preview[0]["after"] as? [String: Any])
                        if freshPhysicalReturn {
                            #expect(before["kind"] as? String == "physical" && before["ports"] as? [Int] == [3, 4])
                            #expect(after["kind"] as? String == "stereo_output" && after["ports"] == nil)
                        } else {
                            #expect(before["kind"] as? String == "stereo_output")
                            #expect(after["kind"] as? String == "physical" && after["ports"] as? [Int] == [3, 4])
                        }
                        #expect(before["level_raw"] as? Int == 0)
                        let bypassed = try #require(before["bypassed"] as? Bool)
                        #expect(!bypassed)
                    }
                    if canonicalSend == "replacement" {
                        let decoy = b.element(1_965_2799)
                        b.setButton(decoy, description: "list", x: 0, y: 0, width: 1, height: 1)
                        b.setChildren(decoy, []); b.setActionNames(decoy, [kAXPressAction as String])
                        b.setChildren(b.element(1_965_2621), [b.element(1_965_2622), decoy])
                    }
                    if canonicalSend == "wrong_project" {
                        b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                    }
                    if scopedInputAdditionalWindow {
                        let additional = b.element(1_971_999)
                        b.setRole(additional, kAXWindowRole as String)
                        b.setAttribute(additional, kAXTitleAttribute as String, "Auxiliary")
                        b.setChildren(additional, [])
                        b.setAttribute(f.app, kAXWindowsAttribute as String, [f.window, additional])
                        let unrelated = b.element(1_971_998)
                        b.setRole(unrelated, kAXGroupRole as String)
                        b.setChildren(unrelated, [])
                        let container = b.element(1_971_997)
                        b.setRole(container, kAXGroupRole as String)
                        b.setChildren(container, [unrelated])
                        // Modal guards inspect direct window children. Only a full
                        // descendant walk reaches this unrelated nested probe.
                        b.setChildren(f.window, b.makeAXRuntime().children(f.window) + [container])
                        f.routingInputDiscoveryProbe = unrelated
                    }
                    let apply = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "apply_session_repair"))
                    let arguments: [String: Value] = ["plan_id": .string(planID),
                        "digest": .string(canonicalSend == "wrong_digest" ? String(repeating: "0", count: 64) : digest),
                        "confirmed": .bool(true), "idempotency_key": .string(key)]
                    let result: CallTool.Result
                    let inputReadsBeforeApply = f.routingCanonicalInputBuses.count
                    if combinedOutputSend == "preflight_drift" {
                        b.setAttribute(mode, "AXMenuItemMarkChar", "")
                        b.setAttribute(preFader, "AXMenuItemMarkChar", "✓")
                        f.routingLateScopeInjected = true
                    }
                    if decidingSendFault != nil { f.routingBeforeSendMenuOpens = 0 }
                    if let decidingSendFault, decidingSendFault.hasPrefix("late_") {
                        let priorActions = f.routingActionNames, priorRead = f.routingRead
                        @Sendable func changeMode() {
                            b.setAttribute(mode, "AXMenuItemMarkChar", "")
                            b.setAttribute(preFader, "AXMenuItemMarkChar", "✓")
                            f.routingDecidingSendFaultInjected = true
                        }
                        f.routingActionNames = { element in
                            let prior = priorActions?(element)
                            if decidingSendFault == "late_leaf_refusal",
                               f.routingInputReadRenewed,
                               SendRemovalSagaAdapter.requiredBeforeState != nil,
                               CFEqual(element, b.element(1_971_503)) {
                                f.routingDecidingSendFaultInjected = true
                                return .success([])
                            }
                            if CFEqual(element, b.element(1_971_503)),
                               SendRemovalSagaAdapter.requiredBeforeState != nil,
                               f.routingDestinationPresses == 0 {
                                f.routingDecidingLeafActionsRead = true
                                if decidingSendFault == "late_action_mode", !f.routingDecidingSendFaultInjected { changeMode() }
                            }
                            return prior
                        }
                        f.routingRead = { element, attribute in
                            priorRead?(element, attribute)
                            guard f.routingDecidingLeafActionsRead, !f.routingDecidingSendFaultInjected,
                                  SendRemovalSagaAdapter.requiredBeforeState != nil else { return }
                            if CFEqual(element, mode), attribute == "AXMenuItemMarkChar" { f.routingDecidingModeRead = true }
                            if f.routingDecidingModeRead, CFEqual(element, b.element(1_971_503)),
                               attribute == kAXTitleAttribute as String {
                                f.routingDecidingFinalChoiceRead = true
                                if decidingSendFault == "late_choice_mode" { changeMode() }
                            }
                            if decidingSendFault == "late_bus_mode", f.routingDecidingFinalChoiceRead,
                               CFEqual(element, b.element(1_971_502)), attribute == kAXHelpAttribute as String { changeMode() }
                        }
                    }
                    if canonicalBusReceiverFault == "checked_inverse_help" {
                        result = await AccessibilityChannel.$sendChangeObserver.withValue({ _ in
                            f.routingChangedSendPublished = true
                        }) { await apply(dependencies, arguments) }
                    } else { result = await apply(dependencies, arguments) }
                    let body = try #require(sharedJSONObject(sharedToolText(result)))
                    try f.expectCanonicalInverseMeasurements(body, measuringAssociations: measureInverseAssociations,
                        singleWriterPopup: singleInverseWriterPopup)
                    if let combinedOutputSend {
                        switch combinedOutputSend {
                        case "completed":
                            #expect(body["saga_state"] as? String == "completed")
                            #expect(body["final_disposition"] as? String == "completed_verified")
                            #expect(f.routingMainOutputPresses == 1 && f.routingDestinationPresses == 1)
                            #expect(f.routingBusLeafPresses == [2])
                            let records = try #require(body["steps"] as? [[String: Any]])
                            #expect(records.count == 2)
                            #expect(records.allSatisfy {
                                ($0["result"] as? [String: Any])?["write_boundary_crossed"] as? Bool == true
                            })
                            #expect(body["compensation"] == nil)
                        case "preflight_drift":
                            #expect(body["final_disposition"] as? String == "refused_before_write")
                            #expect(f.routingMainOutputPresses == 0 && f.routingDestinationPresses == 0)
                            #expect(f.routingBusLeafPresses.isEmpty)
                            let availability = try #require(body["before_state_availability"] as? [[String: Any]])
                            #expect(availability.count == 2)
                            let outputAvailable = try #require(availability[0]["available"] as? Bool)
                            let sendAvailable = try #require(availability[1]["available"] as? Bool)
                            #expect(outputAvailable)
                            #expect(!sendAvailable)
                            #expect(body["compensation"] == nil)
                        case "cancel_after_output":
                            #expect(body["saga_state"] as? String == "fullyCompensated")
                            #expect(body["final_disposition"] as? String == "stopped_fully_compensated")
                            #expect(f.routingMainOutputPresses == 2 && f.routingDestinationPresses == 0)
                            let summary = try #require((body["compensation"] as? [String: Any])?["journal_summary"] as? [String: Any])
                            #expect(summary["record_count"] as? Int == 1)
                            #expect(summary["forward_write_boundary_count"] as? Int == 1)
                            #expect(summary["compensation_write_boundary_count"] as? Int == 1)
                        case "post_output_send_drift":
                            #expect(body["final_disposition"] as? String == "stopped_with_residuals")
                            #expect(f.routingMainOutputPresses == 1 && f.routingDestinationPresses == 0)
                            #expect(f.routingLateScopeInjected)
                            let summary = try #require((body["compensation"] as? [String: Any])?["journal_summary"] as? [String: Any])
                            #expect(summary["record_count"] as? Int == 2)
                            #expect(summary["forward_write_boundary_count"] as? Int == 1)
                            #expect(summary["compensation_write_boundary_count"] as? Int == 0)
                        case "output_replacement_cancel_after_both":
                            #expect(body["saga_state"] as? String == "fullyCompensated")
                            #expect(body["final_disposition"] as? String == "stopped_fully_compensated")
                            #expect(f.routingMainOutputPresses == 2 && f.routingDestinationPresses == 2)
                            #expect(f.routingBusLeafPresses == [2, 1])
                            let summary = try #require((body["compensation"] as? [String: Any])?["journal_summary"] as? [String: Any])
                            #expect(summary["record_count"] as? Int == 2)
                            #expect(summary["forward_write_boundary_count"] as? Int == 2)
                            #expect(summary["compensation_write_boundary_count"] as? Int == 2)
                        case "main_output_drift_after_send":
                            #expect(body["saga_state"] as? String == "rollbackUncertain")
                            #expect(body["final_disposition"] as? String == "stopped_with_residuals")
                            #expect(f.routingMainOutputPresses == 1 && f.routingDestinationPresses == 1)
                            #expect(f.routingBusLeafPresses == [2])
                            #expect(f.routingLateScopeInjected)
                            let summary = try #require((body["compensation"] as? [String: Any])?["journal_summary"] as? [String: Any])
                            #expect(summary["record_count"] as? Int == 2)
                            #expect(summary["forward_write_boundary_count"] as? Int == 2)
                            #expect(summary["compensation_write_boundary_count"] as? Int == 0)
                        case "main_output_drift_after_send_removal":
                            #expect(body["saga_state"] as? String == "rollbackUncertain")
                            #expect(body["final_disposition"] as? String == "stopped_with_residuals")
                            #expect(f.routingMainOutputPresses == 1 && f.routingDestinationPresses == 1)
                            #expect(f.routingBusLeafPresses.isEmpty)
                            #expect(f.routingLateScopeInjected)
                            let summary = try #require((body["compensation"] as? [String: Any])?["journal_summary"] as? [String: Any])
                            #expect(summary["record_count"] as? Int == 2)
                            #expect(summary["forward_write_boundary_count"] as? Int == 2)
                            #expect(summary["compensation_write_boundary_count"] as? Int == 0)
                        case "send_prewrite_refusal_after_renewal":
                            #expect(f.routingInputReadRenewed,
                                "Reach the exact source/control renewal before the deciding Send writer")
                            #expect(f.routingDecidingSendFaultInjected,
                                "Reach the deciding Send writer and refuse before its leaf")
                            #expect(b.attributeValue(mode, "AXMenuItemMarkChar") as? String == "✓",
                                "The refusal must not change the captured Send baseline")
                            #expect(body["saga_state"] as? String == "fullyCompensated")
                            #expect(body["final_disposition"] as? String == "stopped_fully_compensated")
                            #expect(f.routingMainOutputPresses == 2 && f.routingDestinationPresses == 0)
                            #expect(f.routingBusLeafPresses.isEmpty)
                            let summary = try #require((body["compensation"] as? [String: Any])?["journal_summary"] as? [String: Any])
                            #expect(summary["record_count"] as? Int == 2)
                            #expect(summary["forward_write_boundary_count"] as? Int == 1)
                            #expect(summary["compensation_write_boundary_count"] as? Int == 1)
                        default:
                            Issue.record("Unknown combined Output/Send outcome")
                        }
                        let mainWrites = f.routingMainOutputPresses
                        let sendWrites = f.routingDestinationPresses
                        let replay = await apply(dependencies, arguments)
                        let replayBody = try #require(sharedJSONObject(sharedToolText(replay)))
                        let duplicate = try #require(replayBody["duplicate"] as? Bool)
                        #expect(duplicate)
                        #expect(f.routingMainOutputPresses == mainWrites && f.routingDestinationPresses == sendWrites)
                        #expect(replayBody["final_disposition"] as? String == body["final_disposition"] as? String)
                        #expect(!gate.isHeldByEntitledHolder())
                        return
                    }
                    if let decidingSendFault {
                        if decidingSendFault == "healthy" {
                            #expect(f.routingBeforeSendMenuOpens == 4,
                                "Keep approval, prerequisite and independent Saga reads plus the deciding writer; remove only the duplicate adapter read-and-Cancel lifecycle")
                        } else {
                            #expect(f.routingDecidingSendFaultInjected, "Reach the actual deciding writer popup")
                            #expect(body["state"] as? String == "C", "Changed approved before-state must refuse before a Send leaf: \(sharedToolText(result))")
                            #expect(f.routingDestinationPresses == 0)
                            if decidingSendFault.hasSuffix("mode") {
                                #expect(b.attributeValue(mode, "AXMenuItemMarkChar") as? String == "")
                                #expect(b.attributeValue(preFader, "AXMenuItemMarkChar") as? String == "✓",
                                    "Refusal must retain the externally changed mode")
                            }
                            #expect(!gate.isHeldByEntitledHolder())
                            return
                        }
                    }
                    if canonicalBusReceiverFault == "physical_source_scoped_input" {
                        #expect(f.routingInputOpenDiscoveryCounts.count >= (canonicalSend == "cancel" ? 6 : 3),
                            "Reach checked source and both receivers, including inverse prerequisites when cancelling")
                        #expect(f.routingInputOpenDiscoveryCounts.allSatisfy { $0 == 0 },
                            "Read the admitted original native census instead of rediscovering the whole window during Input popups: \(f.routingInputOpenDiscoveryCounts)")
                        #expect(f.routingInputOpenWindowScans == 0,
                            "An admitted Input popup must not rescan the whole Arrange window when another non-dialog window exists")
                    }
                    if sourceInputReadRenewal {
                        #expect(f.routingInputReadRenewed, "Reach actual post-menu retirement before routing")
                    }
                    if inverseInputReadRenewal, canonicalBusReceiverFault != "physical_source_inverse_read_renewal" {
                        #expect(f.routingBusLeafPresses == (canonicalBusStereoReturn ? [] : [2]), "Read renewal must not adopt any changed protected value")
                        #expect(f.routingDestinationPresses == 1)
                        #expect(body["saga_state"] as? String != "fullyCompensated")
                        #expect(!gate.isHeldByEntitledHolder())
                        return
                    }
                    if canonicalBusReceiverFault == "checked_inverse_help" {
                        #expect(f.routingChangedSendPublished)
                        #expect(f.routingLateScopeInjected, "Reach the actual post-effect Send control Role read")
                        #expect(f.routingForeignHelpReads == 0,
                            "A later scope refusal cannot excuse foreign-scope Help reads: \(f.routingForeignHelpFirstStack.joined(separator: "\n"))")
                        #expect(f.routingBusLeafPresses == [2])
                        #expect(body["saga_state"] as? String != "fullyCompensated")
                        #expect(!gate.isHeldByEntitledHolder())
                        return
                    }
                    if canonicalBusReceiverFault?.hasPrefix("checked_") == true {
                        if canonicalBusStereoReturn {
                            #expect(f.routingCanonicalContradictedInputs.count > contradictionsBeforeApply,
                                "Refusal must reach the actual changed input proof, not an earlier unsupported path")
                            let expectedDestinationPresses: Int = canonicalBusReceiverFault?.hasSuffix("after_forward") == true ? 1 : 0
                            #expect(f.routingDestinationPresses == expectedDestinationPresses)
                        }
                        if canonicalBusReceiverFault?.hasSuffix("after_forward") == true {
                            #expect(f.routingBusLeafPresses == (canonicalBusStereoReturn ? [] : [2]), "An invalid original receiver must prevent the owned inverse")
                            #expect(body["saga_state"] as? String != "fullyCompensated")
                        } else {
                            #expect(body["state"] as? String == "C", "Actual refusal: \(sharedToolText(result))")
                            #expect(f.routingBusLeafPresses.isEmpty, "No routing leaf may run from a misleading receiver caption")
                            #expect(f.routingDestinationPresses == 0)
                        }
                        #expect(!gate.isHeldByEntitledHolder())
                        return
                    }
                    if ["replacement", "late_replacement", "wrong_digest", "wrong_project"].contains(canonicalSend) {
                        #expect(body["state"] as? String == "C", "Actual refusal: \(sharedToolText(result))")
                        #expect(f.routingDestinationPresses == 0)
                        if canonicalSend == "late_replacement" {
                            #expect(f.routingLateScopeInjected)
                            #expect(f.routingBypassMenuOpens == 0, "Refuse the same-valued replacement before its popup is opened")
                        }
                    } else {
                        #expect(body["saga_state"] as? String == (canonicalSend == "cancel" ? "fullyCompensated" : "completed"),
                            "Actual apply: \(sharedToolText(result))")
                        #expect(f.routingDestinationPresses == (canonicalSend == "cancel" ? 2 : 1))
                        if canonicalBusChange {
                            let expectedBusLeaves = canonicalBusStereoReturn
                                ? (canonicalSend == "cancel" ? [1] : []) : (canonicalSend == "cancel" ? [2, 1] : [2])
                            #expect(f.routingBusLeafPresses == expectedBusLeaves)
                            if canonicalBusStereoReturn {
                                let checkedInputs = f.routingCanonicalInputBuses.dropFirst(inputReadsBeforeApply)
                                #expect(checkedInputs.filter { $0 == 1 }.count >= (canonicalSend == "cancel" ? 2 : 1))
                                #expect(!checkedInputs.contains(2), "An unrelated Bus receiver is not a routing prerequisite")
                                if canonicalBusReceiverFault?.contains("source") == true {
                                    #expect(checkedInputs.contains(0))
                                }
                            }
                            if canonicalBusReceiverFault == "physical_source" {
                                #expect(f.routingSourceInputFreshHeaderChallenges >= (canonicalSend == "cancel" ? 2 : 1),
                                    "Each checked physical-input read must actually renew its original native header before old-source Help")
                            }
                            let steps = try #require(body["steps"] as? [[String: Any]])
                            let evidence = try #require(steps.first?["evidence"] as? [String: Any])
                            let verification = try #require(evidence["verification"] as? [String: Any])
                            let readback = try #require(verification["readback"] as? [String: Any])
                            #expect(readback["observed"] as? String == (canonicalBusStereoReturn ? .stereoOutput : OutputAssignment.bus(2)).token)
                            if canonicalSend == "cancel" {
                                let compensation = try #require(steps.first?["compensation"] as? [String: Any])
                                let restored = try #require(compensation["readback"] as? [String: Any])
                                #expect(restored["observed"] as? String == OutputAssignment.bus(1).token)
                            }
                        }
                        if canonicalPhysical {
                            let steps = try #require(body["steps"] as? [[String: Any]])
                            let evidence = try #require(steps[0]["evidence"] as? [String: Any])
                            let verification = try #require(evidence["verification"] as? [String: Any])
                            let readback = try #require(verification["readback"] as? [String: Any])
                            #expect(readback["observed"] as? String == (freshPhysicalReturn ? OutputAssignment.stereoOutput : .physical(3, 4)).token)
                            if canonicalSend == "cancel" {
                                let compensation = try #require(steps[0]["compensation"] as? [String: Any])
                                let inverseRead = try #require(compensation["readback"] as? [String: Any])
                                #expect(inverseRead["observed"] as? String == (freshPhysicalReturn ? OutputAssignment.physical(3, 4) : .stereoOutput).token)
                            }
                        }
                        let beforeReplay = f.routingDestinationPresses
                        _ = await apply(dependencies, arguments)
                        #expect(f.routingDestinationPresses == beforeReplay)
                    }
                    #expect(!gate.isHeldByEntitledHolder())
                    return
                }
                try await runCanonicalSendPhase()
                return
            }
            if inspectSendWitness != nil {
                func runInspectSendWitnessPhase() async throws {
                    let checked = capture.freshPopulation?.checkedOutputs.filter {
                        $0.source.matches(originalPair.strip) && $0.sendOrdinal == 1
                    } ?? []
                    let healthy = inspectSendWitness == "typed_mode" || inspectSendWitness == "observed"
                        || projectionWitness?.hasPrefix("projection_") == true
                    if healthy { #expect(checked.count == 1 && checked.first?.assignment == .stereoOutput) }
                    else if !inspectTypedMode { #expect(f.routingLateScopeInjected) }
                    let strips = try #require((before["strips"] as? [String: Any])?["rows"] as? [[String: Any]])
                    let target = try #require(strips.first { $0["mixer_strip_ref"] as? String == reference.rawValue })
                    let slots = try #require(target["send_slots"] as? [[String: Any]])
                    let send = try #require(slots.first { $0["ordinal"] as? Int == 1 })
                    if inspectTypedMode {
                        if healthy {
                            #expect(send["mode"] as? String == "pre_fader")
                            let observedPan = try #require(send["independent_pan"] as? Bool)
                            #expect(observedPan)
                            #expect(send["mode_source"] as? String == "ax_send_mode_menu_census")
                            #expect(send["checked_destination"] as? String == OutputAssignment.stereoOutput.token)
                        } else {
                            #expect(send["mode"] == nil && send["independent_pan"] == nil && send["mode_source"] == nil)
                            #expect(f.routingModeInspectionReads > 0)
                            if inspectSendWitness?.hasPrefix("typed_mode_early_") == true
                                || inspectSendWitness?.hasPrefix("typed_mode_late_") == true {
                                #expect(f.routingLateScopeInjected)
                                #expect(send["checked_nonrouting_titles"] == nil && send["nonrouting_source"] == nil)
                                #expect(send["checked_destination"] as? String == OutputAssignment.stereoOutput.token)
                            }
                            if ["typed_mode_unreadable", "typed_mode_disagree", "typed_mode_changed_control"].contains(inspectSendWitness ?? "") {
                                #expect(f.routingLateScopeInjected)
                            }
                        }
                        #expect(send["level_raw"] as? Double == 0)
                        let observedBypass = try #require(send["bypassed"] as? Bool)
                        #expect(!observedBypass)
                        #expect(send["physical_slot"] == nil)
                        #expect(f.routingDestinationPresses == 0 && f.routingModePresses == 0)
                        if projectionWitness?.hasPrefix("projection_") != true { return }
                    }
                    if healthy && !inspectTypedMode {
                        #expect(send["checked_nonrouting_titles"] as? [String] == ["Post Pan"])
                        #expect(send["nonrouting_source"] as? String == "ax_send_menu_checkmark")
                    } else if !inspectTypedMode {
                        #expect(send["checked_nonrouting_titles"] == nil && send["nonrouting_source"] == nil)
                    }
                    #expect(send["physical_slot"] == nil)
                    if !inspectTypedMode { #expect(send["mode"] == nil) }
                    #expect(f.routingDestinationPresses == 0)
                    if inspectSendWitness != "changed_control" {
                        #expect((before["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
                    }
                    if let inspectSendWitness = projectionWitness, inspectSendWitness.hasPrefix("projection_") {
                        var forged = capture.channelStrips[row]
                        forged.sendSlots = forged.sendSlots?.map { slot in
                            var result = slot
                            result.checkedNonRoutingTitles = ["forged mode"]
                            result.nonRoutingSource = "forged source"
                            result.mode = "forged mode"; result.independentPan = false; result.modeSource = "forged source"
                            return result
                        }
                        if inspectSendWitness == "projection_duplicate_ordinal", let slot = forged.sendSlots?.first(where: { $0.ordinal == 1 }) {
                            forged.sendSlots?.append(slot)
                        }
                        if inspectSendWitness == "projection_decoded" {
                            forged = try JSONDecoder().decode(ChannelStripState.self, from: JSONEncoder().encode(forged))
                            #expect(forged.physicalBinding == nil)
                        }
                        var fresh = capture.freshPopulation
                        if inspectSendWitness == "projection_duplicate" { fresh?.checkedOutputs += checked }
                        if inspectSendWitness == "projection_foreign", let witness = checked.first {
                            fresh?.checkedOutputs = [.init(source: .init(window: witness.source.window, mixer: witness.source.mixer,
                                strip: f.strips[0], document: witness.source.document), assignment: witness.assignment,
                                sendOrdinal: 1, sendNonRoutingChecks: ["foreign mode"], sendMode: witness.sendMode)]
                        }
                        if inspectSendWitness == "projection_cached" { fresh = nil }
                        if inspectSendWitness == "projection_unstable" { fresh?.stable = false }
                        let altered = SessionPopulationObservation.Capture(before: capture.before, after: capture.after,
                            projectEpoch: capture.projectEpoch, project: capture.project, tracks: capture.tracks,
                            tracksFetchedAt: capture.tracksFetchedAt, channelStrips: capture.channelStrips,
                            mixerFetchedAt: capture.mixerFetchedAt, fileTrackCount: capture.fileTrackCount,
                            projectFileNotBound: capture.projectFileNotBound, requestedProjectMatches: capture.requestedProjectMatches,
                            referencesEnabled: capture.referencesEnabled, targetSnapshot: capture.targetSnapshot,
                            issued: capture.issued, projectIssuance: capture.projectIssuance,
                            beganAt: capture.beganAt, endedAt: capture.endedAt, captureID: capture.captureID,
                            freshPopulation: fresh, mixerReferences: capture.mixerReferences)
                        let projected = try #require(SessionPopulationObservation.reportedSendSlots(of: forged,
                            capture: altered, qualified: inspectSendWitness != "projection_unqualified"))
                        #expect(projected.allSatisfy { $0.checkedNonRoutingTitles == nil && $0.nonRoutingSource == nil })
                        #expect(projected.allSatisfy { $0.mode == nil && $0.independentPan == nil && $0.modeSource == nil })
                    }
                    return
                }
                try await runInspectSendWitnessPhase()
                return
            }
            let initialSelections = f.selections
            if fault == "missing_pair" || fault == "expired_pair" || fault == "expired_noop" { f.expireRetainedCapture = true }
            // The cached pair is still issued, but its Arrange header has retired: the press must not run.
            if fault == "retired_header" { b.setChildren(f.rail, Array(f.headers.dropFirst())) }
            if fault == "expired_pair" || fault == "expired_noop" {
                #expect(await cache.retainedInspection(id: id) == nil)
                #expect(await cache.retainedMixerAssociation(reference: reference, source: originalPair.strip,
                    snapshot: await registry.currentSnapshot) == nil)
                let stillIssued = try #require(await registry.resolve(reference)?.physicalMixerStrip)
                #expect(stillIssued.matches(originalPair.strip), "The physical ref outlives only the retained header tether")
                #expect(f.routingDestinationPresses == 0 && f.routingReplacement == nil)
            }
            f.routingRead = { element, attribute in
                if ["renewed_control_read", "renewed_control_peer_level"].contains(bypassMode ?? ""),
                   f.routingBypassControlRenewalArmed,
                   CFEqual(element, b.element(1_965_721)), attribute == kAXValueAttribute as String {
                    f.routingBypassControlRenewalArmed = false
                    f.routingLateScopeInjected = true
                    b.setChildren(f.strips[1], originalChildren + renewedSend)
                    if bypassMode == "renewed_control_peer_level" {
                        b.setAttribute(renewedSend[2], kAXValueAttribute as String, 1)
                    }
                }
                if let boundary = modePeerBoundary, f.routingModePresses == 0,
                   CFEqual(element, extraSend[0]), attribute == kAXHelpAttribute as String {
                    boundary.peerReads += 1
                    if boundary.peerReads == boundary.injectAt {
                        boundary.mutations += 1
                        if creationSaga != nil { f.routingLateScopeInjected = true }
                        if boundary.independentPan { b.setAttribute(independentPan, "AXMenuItemMarkChar", "✓") }
                        else {
                            b.setAttribute(mode, "AXMenuItemMarkChar", "")
                            b.setAttribute(postPan, "AXMenuItemMarkChar", "✓")
                        }
                    }
                }
                if ["calibrate_late_target", "late_target"].contains(freshEmpty ?? ""), f.routingDestinationPresses == 1 {
                    if CFEqual(element, b.element(1_965_2644)), attribute == kAXValueAttribute as String {
                        f.routingIndependentSendReads += 1
                    }
                    if CFEqual(element, extraSend[0]), attribute == kAXHelpAttribute as String,
                       f.routingIndependentSendReads > 0 {
                        f.routingBypassFinalValueReads = f.routingIndependentSendReads
                        if let freshAfterTargetReads, f.routingIndependentSendReads == freshAfterTargetReads,
                           !f.routingLateScopeInjected {
                            f.routingLateScopeInjected = true
                            b.setAttribute(b.element(1_965_2644), kAXValueAttribute as String, 1)
                            b.setAttribute(b.element(1_965_2642), kAXValueAttribute as String, 1)
                        }
                    }
                }
                if bypassMode == "final_record_document", f.routingBypassFinalCapabilityRead,
                   CFEqual(element, b.element(1_965_722)), attribute == kAXValueAttribute as String,
                   !f.routingLateScopeInjected {
                    f.routingLateScopeInjected = true
                    b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                }
                if ["changed_route", "changed_mode"].contains(bypassMode ?? ""),
                   f.routingBypassMenuOpens == 2, CFEqual(element, echo),
                   attribute == kAXTitleAttribute as String, !f.routingLateScopeInjected {
                    f.routingLateScopeInjected = true
                    if bypassMode == "changed_route" {
                        b.setAttribute(echo, kAXTitleAttribute as String, "Output 3-4")
                        b.setAttribute(stereo, "AXMenuItemMarkChar", "")
                        b.setAttribute(destination, "AXMenuItemMarkChar", "✓")
                    } else { b.setAttribute(mode, kAXTitleAttribute as String, "Pre Fader") }
                }
                if ["late_bit", "measure_late_bit"].contains(bypassMode ?? ""), f.routingBypassMenuCancels == 3 {
                    if CFEqual(element, b.element(1_965_2622)), attribute == kAXValueAttribute as String {
                        f.routingBypassFinalValueReads += 1
                    }
                }
                if ["late_inverse_mode", "late_inverse_bus_receiver"].contains(sagaMode ?? ""), f.routingDestinationPresses == 1,
                   CFEqual(element, stereo), attribute == kAXEnabledAttribute as String {
                    f.routingClassifierHelpReads = 1
                }
                if readRestored != nil, f.routingDestinationPresses == 2,
                   CFEqual(element, b.element(1_965_2663)), attribute == kAXDescriptionAttribute as String {
                    f.routingIndependentSendReads += 1
                }
                // Legacy getRole uses the untyped attribute channel, whereas
                // the strict selector uses the typed result channel above.
                if lateRemovalChoice, fault == "late_child_role", f.routingClassifierHelpReads == 5,
                   !f.routingLateScopeInjected, CFEqual(element, leafChild), attribute == kAXRoleAttribute as String {
                    f.routingLateScopeInjected = true
                    b.setAttribute(leafChild, kAXRoleAttribute as String, NSNumber(value: 123))
                    return
                }
                guard f.routingReplacement != nil, f.selections.count == initialSelections.count + 2,
                      CFEqual(element, renewedList), attribute == kAXDescriptionAttribute as String,
                      b.makeAXRuntime().children(f.mixer).contains(where: { CFEqual($0, root) }),
                      ["deciding_control", "deciding_level"].contains(fault ?? ""), !f.routingLateScopeInjected else { return }
                f.routingLateScopeInjected = true
                if fault == "deciding_level" { b.setAttribute(b.element(1_965_2644), kAXValueAttribute as String, 1) }
                else {
                    let decoy = b.element(1_965_2690)
                    b.setButton(decoy, description: "list", x: 0, y: 0, width: 1, height: 1)
                    b.setChildren(decoy, []); b.setActionNames(decoy, [kAXPressAction as String])
                    b.setChildren(b.element(1_965_2641), [b.element(1_965_2642), decoy])
                }
            }
            let router = ChannelRouter()
            if let boundary = bypassBoundary {
                await router.register(SendRemovalSagaResultBoundary(base: f.channel(), journal: SagaJournal(),
                    mode: "observe", operation: "mixer.set_send_bypass_verified",
                    beforeForward: { boundary.insideNativeWriter = true },
                    observedResult: { _ in boundary.insideNativeWriter = false }))
            } else { await router.register(f.channel()) }
            // An Aux witness takes the gate away from the request by letting a successor reclaim it (TTL 0).
            let gate = LogicMutationGate(staleHolderTTL: auxCreation ? 0 : 360)
            f.routingGateLoss = { _ = gate.tryAcquire(operation: "successor") }
            let dependencies = HandlerDependencies(router: router, cache: cache, targetRegistry: registry,
                poller: StatePoller(axChannel: f.channel(), cache: cache,
                    runtime: .init(hasVisibleWindow: { true }, projectFileReader: .unavailable, keyboardFocus: { .notTextEditing })),
                dialogPresent: { false }, supportBundleExporter: nil, mutationGate: gate, liveTrackNames: { [:] }, verifiedGate: VerifiedOpGate())
            if levelMode != nil {
                func runLevelModePhase() async throws {
                    let set = try #require(OperationHandlerRegistry.handler(tool: "logic_mixer", command: "set_send_level_verified"))
                    let knob = b.element(1_965_2624), field = b.element(1_965_2801)
                    if levelMode?.hasPrefix("first_click_") == true {
                        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
                    }
                    if ["first_click_selected_child_focus", "first_click_selected_child_moved"].contains(levelMode ?? "") {
                        b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[0]])
                    }
                    let minus95 = ["minus95", "deferred_minus95", "return_window_minus95"].contains(levelMode ?? "")
                    let desired = minus95 ? "-95.0" : "-6.0"
                    if levelMode == "preexisting_editor" {
                        b.setAttribute(f.app, kAXWindowsAttribute as String, [f.window, b.element(1_965_2800)])
                    }
                    if levelMode == "return_window_before_fields_retired_peer" {
                        // The measured host retired a different original window
                        // along with its numeric editor, not the owned source.
                        b.setAttribute(f.app, kAXWindowsAttribute as String, [f.window, b.element(1_965_2892)])
                    }
                    var prepared: [String: Value] = ["target_ref": .string(reference.rawValue), "ordinal": .int(1),
                        "level_db": .string(desired), "expected_current": .string("-∞")]
                    switch levelMode {
                    case "boolean_raw": b.setAttribute(knob, kAXValueAttribute as String, true)
                    case "wrong_expected": prepared["expected_current"] = .string("-95")
                    case "unsupported_level": prepared["level_db"] = .string("-12")
                    case "wrong_target": prepared["target_ref"] = .string(try #require(capture.issued?.byRow[0]).rawValue)
                    case "wrong_project": prepared["project_ref"] = .string("prj_foreign")
                    case "extra_param": prepared["value"] = .double(0.5)
                    case "scalar_level": prepared["level_db"] = .double(-6)
                    case "noop": prepared["level_db"] = .string("-∞")
                    case "wrong_hit": f.routingLevelHit = f.strips[0]
                    default: break
                    }
                    if levelMode == "late_hit_document" {
                        f.routingLevelHitEffect = {
                            f.routingLateScopeInjected = true
                            b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                        }
                    }
                    let priorRead = f.routingRead
                    if levelMode == "slow_transport_pair" {
                        f.routingLegacyChildrenRead = { element in
                            // This unrelated peer subtree is reached by the full
                            // transport-bar search, never a held control/path read.
                            if f.routingLevelClicks.last == 1, CFEqual(element, f.strips[0]) {
                                f.routingLevelPairExpired = true
                            }
                        }
                    }
                    @Sendable func returnedWindow() {
                        let text = b.attributeValue(field, kAXValueAttribute as String) as? String ?? ""
                        b.setAttribute(knob, kAXValueAttribute as String, text == "-∞" ? 0 : 123456)
                        b.setAttribute(knob, kAXValueDescriptionAttribute as String, text)
                        b.setAttribute(f.app, kAXWindowsAttribute as String, [f.window])
                        b.setAttribute(f.app, kAXFocusedWindowAttribute as String, f.window)
                        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[1])
                        f.routingLevelReturnTransitions += 1
                        f.routingLevelCommitPending = false
                        if ["return_window_foreign_focus", "return_window_before_fields_foreign_focus"].contains(levelMode ?? "") {
                            let foreign = b.element(1_965_2895)
                            b.setRole(foreign, kAXTextFieldRole as String)
                            b.setAttribute(foreign, kAXWindowAttribute as String, f.window)
                            b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, foreign)
                        }
                        if ["return_window_foreign_window", "return_window_before_fields_foreign_window"].contains(levelMode ?? "") {
                            b.setAttribute(f.app, kAXFocusedWindowAttribute as String, b.element(1_965_2894))
                        }
                    }
                    let priorResult = f.routingReadResult
                    f.routingReadResult = { element, attribute in
                        if levelMode == "first_click_window_unreadable", f.routingLevelClicks.last == 1,
                           CFEqual(element, knob), attribute == kAXWindowAttribute as String {
                            return .failure(.init(raw: AXError.cannotComplete.rawValue))
                        }
                        // Virtual host clock at the strict metadata seam used by
                        // the expensive complete Mixer discovery, not a sleep/SLA.
                        if levelMode == "slow_pair", f.routingLevelClicks.last == 1,
                           attribute == kAXIdentifierAttribute as String {
                            f.routingLevelPairExpired = true
                        }
                        if levelMode == "return_window_source", f.routingLevelCommitPending,
                           f.routingLevelPendingFieldReads > 0, CFEqual(element, f.window),
                           attribute == kAXDocumentAttribute as String, !f.routingLevelTransientSourceLost {
                            returnedWindow()
                            f.routingLevelTransientSourceLost = true
                            return .success("file:///tmp/Foreign.logicx" as NSString)
                            // Subsequent source reads are healthy: a failed owner must still stay lost.
                        }
                        return priorResult?(element, attribute)
                    }
                    f.routingRead = { element, attribute in
                        priorRead?(element, attribute)
                        if levelMode?.hasPrefix("return_window_before_fields") == true, f.routingLevelCommitPending,
                           CFEqual(element, f.app), attribute == kAXMainWindowAttribute as String {
                            // Return completed while the first ownership census
                            // ran, before any read of the retiring editor field.
                            returnedWindow()
                            if levelMode == "return_window_before_fields_source" {
                                f.routingLevelTransientSourceLost = true
                                b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                            }
                            if levelMode == "return_window_before_fields_new_window" {
                                b.setAttribute(f.app, kAXWindowsAttribute as String, [f.window, b.element(1_965_2893)])
                            }
                            if levelMode == "return_window_before_fields_duplicate_source" {
                                b.setAttribute(f.app, kAXWindowsAttribute as String, [f.window, f.window])
                            }
                        }
                        if levelMode == "slow_pair", f.routingLevelClicks.last == 1,
                           attribute == kAXIdentifierAttribute as String {
                            f.routingLevelPairExpired = true
                        }
                        if levelMode?.hasPrefix("return_window") == true, f.routingLevelCommitPending {
                            if CFEqual(element, field), attribute == kAXValueAttribute as String {
                                f.routingLevelPendingFieldReads += 1
                            }
                            if !["return_window_source", "return_window_gate"].contains(levelMode ?? ""),
                               f.routingLevelPendingFieldReads > 0, CFEqual(element, f.app),
                               attribute == kAXFocusedWindowAttribute as String { returnedWindow() }
                        }
                        guard ["late_play", "late_record", "late_document", "changed_raw", "replaced_control"].contains(levelMode ?? ""),
                              CFEqual(element, field), attribute == kAXValueAttribute as String,
                              f.routingLevelWrites.isEmpty, !f.routingLateScopeInjected else { return }
                        f.routingLateScopeInjected = true
                        switch levelMode {
                        case "late_document": b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                        case "changed_raw": b.setAttribute(knob, kAXValueAttribute as String, 99)
                        case "replaced_control":
                            let replacementKnob = b.element(1_965_2898)
                            b.setRole(replacementKnob, kAXSliderRole as String)
                            b.setAttribute(replacementKnob, kAXHelpAttribute as String, "Send Level knob. Set level.")
                            b.setAttribute(replacementKnob, kAXValueAttribute as String, 0)
                            b.setAttribute(replacementKnob, kAXValueDescriptionAttribute as String, "-∞")
                            b.setChildren(replacementKnob, [])
                            b.setChildren(f.strips[1], (b.makeAXRuntime().children(f.strips[1])).map { CFEqual($0, knob) ? replacementKnob : $0 })
                        default: b.setAttribute(b.element(levelMode == "late_play" ? 1_965_721 : 1_965_722), kAXValueAttribute as String, 1)
                        }
                    }
                    let params = prepared
                    if let levelSaga {
                        let journal = SagaJournal(maxRecords: 1), key = "owned-send-level-saga"
                        await router.register(SendRemovalSagaResultBoundary(base: f.channel(), journal: journal,
                            mode: levelSaga, operation: "mixer.set_send_level_verified", idempotencyKey: key,
                            afterForward: {
                                if levelSaga == "late_inverse_level" {
                                    b.setAttribute(knob, kAXValueAttribute as String, 99)
                                    b.setAttribute(knob, kAXValueDescriptionAttribute as String, "-95")
                                    f.routingLateScopeInjected = true
                                }
                                if levelSaga == "late_inverse_document" {
                                    b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                                    f.routingLateScopeInjected = true
                                }
                                if levelSaga == "late_inverse_mode" {
                                    b.setAttribute(mode, kAXTitleAttribute as String, "Post Pan")
                                    f.routingLateScopeInjected = true
                                }
                                if levelSaga == "late_inverse_bypass" {
                                    b.setAttribute(b.element(1_965_2622), kAXValueAttribute as String, true)
                                    f.routingLateScopeInjected = true
                                }
                                if levelSaga == "late_inverse_peer" {
                                    b.setChildren(f.strips[0], peerChildren + [extraSend[0]])
                                    f.routingLateScopeInjected = true
                                }
                                if levelSaga == "late_inverse_control" {
                                    let originalGroup = b.element(1_965_2621), replacementGroup = b.element(1_965_2899)
                                    b.setRole(replacementGroup, kAXGroupRole as String)
                                    b.setChildren(replacementGroup, b.makeAXRuntime().children(originalGroup))
                                    b.setChildren(f.strips[1], b.makeAXRuntime().children(f.strips[1]).map {
                                        CFEqual($0, originalGroup) ? replacementGroup : $0
                                    })
                                    f.routingLateScopeInjected = true
                                }
                            }))
                        let sagaDependencies = HandlerDependencies(router: router, cache: cache, targetRegistry: registry,
                            poller: StatePoller(axChannel: f.channel(), cache: cache,
                                runtime: .init(hasVisibleWindow: { true }, projectFileReader: .unavailable, keyboardFocus: { .notTextEditing })),
                            dialogPresent: { false }, supportBundleExporter: nil, sagaJournal: journal,
                            mutationGate: gate, liveTrackNames: { [:] }, verifiedGate: VerifiedOpGate())
                        var stepParams = params
                        stepParams.removeValue(forKey: "target_ref")
                        stepParams["level_db"] = .string("-6")
                        if case .issued(let project)? = capture.projectIssuance { stepParams["project_ref"] = .string(project.rawValue) }
                        if levelSaga == "wrong_project" { stepParams["project_ref"] = .string("prj_foreign") }
                        if levelSaga == "wrong_slot" { stepParams["ordinal"] = .int(0) }
                        let levelTarget = levelSaga == "wrong_target" ? try #require(capture.mixerReference(at: 0)) : reference
                        var wire: [String: Value] = ["idempotency_key": .string(key), "steps": .array([.object([
                            "operation_id": .string(OperationID.mixerSetSendLevelVerified.rawValue),
                            "target_ref": .string(levelTarget.rawValue), "params": .object(stepParams),
                            "expected_inverse": .object(["operation_id": .string(OperationID.mixerSetSendLevelVerified.rawValue),
                                "value_parameter": .string("level_db")])])])]
                        wire["confirmed_plan_hash"] = .string(SagaJournal.planHash(try SagaWire.plan(from: wire)))
                        if levelSaga == "wrong_hash" { wire["confirmed_plan_hash"] = .string(String(repeating: "0", count: 64)) }
                        let preflight = try #require(OperationHandlerRegistry.handler(tool: "logic_system", command: "saga_preflight"))
                        let preview = await FeatureFlags.withAdr004MutationSagaForTests(true) { await preflight(sagaDependencies, wire) }
                        let previewBody = try #require(sharedJSONObject(sharedToolText(preview)))
                        let ready = try #require(previewBody["ok"] as? Bool,
                            "Actual registered level preflight: \(sharedToolText(preview))")
                        if ["wrong_project", "wrong_target", "wrong_slot"].contains(levelSaga) {
                            #expect(!ready)
                            #expect(f.routingLevelWrites.isEmpty && f.routingLevelCommits == 0)
                            return
                        }
                        #expect(ready)
                        #expect(f.routingLevelWrites.isEmpty && f.routingLevelCommits == 0)
                        if levelSaga == "preflight" { return }
                        let execute = try #require(OperationHandlerRegistry.handler(tool: "logic_system", command: "saga_execute"))
                        let result = await FeatureFlags.withAdr004MutationSagaForTests(true) { await execute(sagaDependencies, wire) }
                        let resultBody = try #require(sharedJSONObject(sharedToolText(result)))
                        if levelSaga == "wrong_hash" {
                            #expect(resultBody["state"] as? String == "C")
                            let wrote = try #require(resultBody["write_attempted"] as? Bool); #expect(!wrote)
                            #expect(f.routingLevelWrites.isEmpty && f.routingLevelCommits == 0)
                            return
                        }
                        if ["no_observer", "lost_observer"].contains(levelSaga) || levelSaga.hasPrefix("late_inverse_") {
                            let terminal = try #require(resultBody["saga_state"] as? String)
                            #expect(terminal != "completed" && terminal != "fullyCompensated")
                            #expect(resultBody["state"] as? String == "B", "\(sharedToolText(result))")
                            let expectedWrites = levelSaga == "no_observer" ? 0 : 1
                            #expect(f.routingLevelWrites.count == expectedWrites && f.routingLevelCommits == expectedWrites)
                            #expect(f.routingDestinationPresses == 0 && !gate.isHeldByEntitledHolder())
                            if levelSaga.hasPrefix("late_inverse_") { #expect(f.routingLateScopeInjected) }
                            if levelSaga == "late_inverse_level" {
                                #expect(b.attributeValue(knob, kAXValueDescriptionAttribute as String) as? String == "-95")
                            }
                            let replay = await FeatureFlags.withAdr004MutationSagaForTests(true) { await execute(sagaDependencies, wire) }
                            let replayBody = try #require(sharedJSONObject(sharedToolText(replay)))
                            let duplicate = try #require(replayBody["duplicate"] as? Bool); #expect(duplicate)
                            #expect(replayBody["state"] as? String == "B")
                            #expect(f.routingLevelWrites.count == expectedWrites && f.routingLevelCommits == expectedWrites)
                            return
                        }
                        #expect(resultBody["saga_state"] as? String == "fullyCompensated", "\(sharedToolText(result))")
                        #expect(f.routingLevelWrites == ["-6", "-∞"] && f.routingLevelCommits == 2)
                        #expect(b.attributeValue(knob, kAXValueDescriptionAttribute as String) as? String == "-∞")
                        #expect(f.routingDestinationPresses == 0 && !gate.isHeldByEntitledHolder())
                        let replay = await FeatureFlags.withAdr004MutationSagaForTests(true) { await execute(sagaDependencies, wire) }
                        let replayBody = try #require(sharedJSONObject(sharedToolText(replay)))
                        if levelSaga == "cancel" {
                            #expect(replayBody["error"] as? String == HonestContract.FailureError.unsupportedState.rawValue)
                        } else {
                            let duplicate = try #require(replayBody["duplicate"] as? Bool); #expect(duplicate)
                        }
                        #expect(f.routingLevelWrites.count == 2 && f.routingLevelCommits == 2)
                        return
                    }
                    let result = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "set_send_level_verified",
                        commandParams: params, mutationGate: gate) {
                        if ["expired_deadline", "lost_gate", "deferred_cancel", "return_window_gate"].contains(levelMode ?? "") {
                            let parent = OperationTraceContext.current
                            let child = OperationTraceContext(mutationGateAcquired: parent?.mutationGateAcquired ?? false,
                                ownsGate: {
                                    if levelMode == "return_window_gate", f.routingLevelCommitPending,
                                       f.routingLevelPendingFieldReads > 0, !f.routingLevelTransientGateLost {
                                        returnedWindow(); f.routingLevelTransientGateLost = true; return false
                                    }
                                    return levelMode == "lost_gate" ? false : parent?.ownsGate() == true
                                },
                                deadline: levelMode == "expired_deadline" ? ContinuousClock.now : parent?.deadline,
                                cancellationRequested: { f.routingLevelCancelled || parent?.cancellationRequested() == true })
                            return await OperationTraceContext.$current.withValue(child) { await set(dependencies, params) }
                        }
                        return await set(dependencies, params)
                    }
                    let body = try #require(sharedJSONObject(sharedToolText(result)))
                    if !["roundtrip", "slow_pair", "slow_transport_pair", "first_click_source_focus", "first_click_selected_child_focus", "first_click_deferred_source_focus", "minus95", "noop", "deferred", "deferred_minus95", "return_window", "return_window_minus95", "return_window_before_fields", "return_window_before_fields_retired_peer"].contains(levelMode ?? "") {
                        if ["setter_ack_only", "commit_ack_only", "source_lost_after", "route_changed_after",
                            "deferred_foreign", "deferred_window", "deferred_source", "deferred_cancel", "deferred_never",
                            "return_window_foreign_focus", "return_window_foreign_window", "return_window_source", "return_window_gate",
                            "return_window_before_fields_foreign_focus", "return_window_before_fields_foreign_window",
                            "return_window_before_fields_source", "return_window_before_fields_new_window",
                            "return_window_before_fields_duplicate_source"].contains(levelMode ?? "") {
                            #expect(body["state"] as? String == "B", "\(sharedToolText(result))")
                            let attempted = try #require(body["write_attempted"] as? Bool)
                            #expect(attempted)
                            #expect(f.routingLevelWrites.count == 1 && f.routingLevelCommits <= 1)
                            #expect(f.routingDestinationPresses == 0)
                            if levelMode?.hasPrefix("deferred") == true {
                                #expect(f.routingLevelCommits == 1 && f.routingLevelCommitPending)
                                if levelMode == "deferred_never" { #expect(f.routingLevelWaits <= 2) }
                                else { #expect(f.routingLevelWaits == 0) }
                            }
                            if levelMode?.hasPrefix("return_window") == true {
                                #expect(f.routingLevelReturnTransitions == 1 && f.routingLevelWaits == 0)
                                if ["return_window_source", "return_window_before_fields_source"].contains(levelMode ?? "") { #expect(f.routingLevelTransientSourceLost) }
                                if levelMode == "return_window_gate" { #expect(f.routingLevelTransientGateLost) }
                            }
                            return
                        }
                        #expect(body["state"] as? String == "C", "\(sharedToolText(result))")
                        #expect(f.routingLevelWrites.isEmpty && f.routingLevelCommits == 0)
                        if levelMode == "preexisting_editor" { #expect(f.routingLevelClicks == [1, 2]) }
                        if levelMode == "late_hit_document" {
                            #expect(f.routingLateScopeInjected && f.routingLevelClicks.isEmpty)
                        }
                        if levelMode?.hasPrefix("first_click_") == true {
                            #expect(f.routingLateScopeInjected && f.routingLevelClicks == [1],
                                "A changed deciding source/focus after our first click must prevent the second click and data write")
                        }
                        if ["late_play", "late_record", "late_document", "changed_raw", "replaced_control", "editor_foreign", "editor_window", "editor_value"].contains(levelMode ?? "") {
                            #expect(f.routingLateScopeInjected, "Reach the actual owned editor boundary")
                        }
                        return
                    }
                    #expect(body["state"] as? String == "A", "\(sharedToolText(result))")
                    if ["first_click_source_focus", "first_click_selected_child_focus", "first_click_deferred_source_focus"].contains(levelMode ?? "") {
                        #expect(f.routingLateScopeInjected && f.routingLevelClicks == [1, 2],
                            "Reach the native-shaped exact-source focus landing after the first paired click")
                        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "not_restored",
                            "Verified level data must not impersonate restoration of the original Tracks focus")
                    }
                    guard body["state"] as? String == "A" else {
                        if ["slow_pair", "slow_transport_pair"].contains(levelMode ?? "") {
                            #expect(f.routingLevelPairExpired && f.routingLevelClicks == [1, 2],
                                "Reach the costly discovery between the actual paired clicks")
                            return
                        }
                        if ["first_click_source_focus", "first_click_selected_child_focus", "first_click_deferred_source_focus"].contains(levelMode ?? "") { return }
                        if levelMode?.hasPrefix("return_window") == true {
                            #expect(f.routingLevelCommits == 1 && f.routingLevelReturnTransitions == 1 && !f.routingLevelCommitPending)
                        } else {
                            #expect(f.routingLevelCommits == 1 && f.routingLevelCommitPending,
                                "The real registered Return must reach the deferred owned editor before refusing its after-state")
                        }
                        return // Never send a dependent inverse after an unverified forward.
                    }
                    if levelMode == "noop" {
                        #expect(f.routingLevelWrites.isEmpty && f.routingLevelClicks.isEmpty && f.routingLevelCommits == 0)
                        return
                    }
                    #expect(f.routingLevelWrites == [desired] && f.routingLevelClicks == [1, 2] && f.routingLevelCommits == 1)
                    #expect(f.routingDestinationPresses == 0 && f.routingBypassPresses == 0)
                    let inverse = params.merging(["level_db": Value.string("-∞"), "expected_current": .string(minus95 ? "-95" : "-6")]) { _, new in new }
                    let restored = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "set_send_level_verified",
                        commandParams: inverse, mutationGate: gate) { await set(dependencies, inverse) }
                    #expect(sharedJSONObject(sharedToolText(restored))?["state"] as? String == "A", "\(sharedToolText(restored))")
                    #expect(f.routingLevelWrites == [desired, "-∞"] && f.routingLevelCommits == 2)
                    if levelMode == "deferred" || levelMode == "deferred_minus95" {
                        #expect(f.routingLevelWaits == 2 && !f.routingLevelCommitPending)
                    }
                    if levelMode?.hasPrefix("return_window") == true {
                        #expect(f.routingLevelReturnTransitions == 2 && f.routingLevelWaits == 0)
                    }
                    return
                }
                try await runLevelModePhase()
                return
            }
            if ["renewed_control_read", "renewed_control_peer_level"].contains(bypassMode ?? "") {
                f.routingBypassControlRenewalArmed = true
                f.routingBypassMenuOpens = 0; f.routingBypassMenuCancels = 0
                let result = await LogicProServer.runWithDeadline(tool: "logic_mixer",
                    command: "get_send_bypass_verified", commandParams: ["ordinal": .int(1)], mutationGate: gate) {
                    await AXMixerStripBinding.$current.withValue(originalPair.strip) {
                        await AXMixerStripBinding.$outputAssociation.withValue(originalPair) {
                            toolTextResult(await AccessibilityChannel.sendBypassVerified(
                                params: ["ordinal": "1"], writing: false, runtime: f.logic()))
                        }
                    }
                }
                let body = try #require(sharedJSONObject(sharedToolText(result)))
                if bypassMode == "renewed_control_peer_level" {
                    #expect(body["state"] as? String == "C",
                        "Peer drift during renewed checked-route bypass read: \(sharedToolText(result))")
                } else {
                    #expect(body["state"] as? String == "A", "Actual renewed checked-route bypass read: \(sharedToolText(result))")
                    let bypassed = try #require(body["bypassed"] as? Bool)
                    #expect(!bypassed)
                }
                #expect(f.routingLateScopeInjected && !f.routingBypassControlRenewalArmed)
                #expect(f.routingBypassMenuOpens == 1 && f.routingBypassMenuCancels == 1)
                #expect(f.routingBypassPresses == 0 && f.routingDestinationPresses == 0)
                #expect(!gate.isHeldByEntitledHolder())
                return
            }
            if bypassMode != nil {
                func runBypassModePhase() async throws {
                    let get = try #require(OperationHandlerRegistry.handler(tool: "logic_mixer", command: "get_send_bypass_verified"))
                    let set = try #require(OperationHandlerRegistry.handler(tool: "logic_mixer", command: "set_send_bypass_verified"))
                    let getterParams: [String: Value] = ["target_ref": .string(reference.rawValue), "ordinal": .int(1)]
                    let beforeSlots = try #require(AXLogicProElements.sendSlotObservations(in: f.strips[1], runtime: f.logic().ax))
                    let read = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "get_send_bypass_verified",
                        commandParams: getterParams, mutationGate: gate) {
                        await FeatureFlags.withAdr002TargetRefForTests(true) { await get(dependencies, getterParams) }
                    }
                    let initial = try #require(sharedJSONObject(sharedToolText(read)))
                    #expect(initial["state"] as? String == "A", "Actual registered bypass read: \(sharedToolText(read))")
                    let initialBypass = try #require(initial["bypassed"] as? Bool)
                    #expect(!initialBypass)
                    #expect(initial["ax_action_names"] as? [String] == [kAXPressAction as String])
                    #expect(initial["ax_action_names_status"] as? Int == 0)
                    f.routingBypassMenuOpens = 0; f.routingBypassMenuCancels = 0
                    f.routingActionNames = { element in
                        if bypassMode == "final_record_document", f.routingBypassMenuCancels == 2,
                           CFEqual(element, b.element(1_965_2622)) {
                            f.routingBypassFinalCapabilityRead = true
                        }
                        guard ["late_play", "late_record", "changed_raw", "replaced_control", "foreign_document"].contains(bypassMode ?? ""),
                              f.routingBypassMenuCancels == 2, CFEqual(element, b.element(1_965_2622)),
                              !f.routingLateScopeInjected else { return nil }
                        f.routingLateScopeInjected = true
                        switch bypassMode {
                        case "changed_raw": b.setAttribute(b.element(1_965_2624), kAXValueAttribute as String, 1)
                        case "foreign_document": b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                        case "replaced_control":
                            let decoy = b.element(1_965_2797)
                            b.setRole(decoy, kAXCheckBoxRole as String); b.setAttribute(decoy, kAXValueAttribute as String, 0)
                            b.setChildren(decoy, []); b.setActionNames(decoy, [kAXPressAction as String])
                            b.setChildren(b.element(1_965_2621), [decoy, originalList])
                        default:
                            b.setAttribute(b.element(bypassMode == "late_play" ? 1_965_721 : 1_965_722),
                                kAXValueAttribute as String, 1)
                        }
                        return .success([kAXPressAction as String])
                    }
                    f.routingChildrenRead = { element in
                        // Exercise each actual custody census following a new
                        // post-write checkbox observation. Unrelated whole-window
                        // discovery counts do not choose the race boundary.
                        guard let boundary = bypassBoundary, boundary.insideNativeWriter,
                              f.routingBypassMenuCancels == 3,
                              f.routingBypassFinalValueReads > 0, CFEqual(element, f.mixer),
                              boundary.lastValueReads != f.routingBypassFinalValueReads else { return }
                        boundary.lastValueReads = f.routingBypassFinalValueReads
                        boundary.censuses += 1
                        guard bypassMode == "late_bit", boundary.censuses == boundary.injectAt,
                              !f.routingLateScopeInjected else { return }
                        f.routingLateScopeInjected = true
                        b.setAttribute(b.element(1_965_2622), kAXValueAttribute as String, 0)
                    }
                    if bypassMode != "roundtrip" {
                        var prepared: [String: Value] = getterParams.merging([
                            "bypassed": .bool(true), "expected_current": .bool(false)]) { _, new in new }
                        switch bypassMode {
                        case "delayed_off":
                            b.setAttribute(b.element(1_965_2622), kAXValueAttribute as String, 1)
                            prepared["bypassed"] = .bool(false); prepared["expected_current"] = .bool(true)
                        case "malformed_binary": b.setAttribute(b.element(1_965_2622), kAXValueAttribute as String, 2)
                        case "wrong_expected": prepared["expected_current"] = .bool(true)
                        case "wrong_target": prepared["target_ref"] = .string(try #require(capture.issued?.byRow[0]).rawValue)
                        case "wrong_project": prepared["project_ref"] = .string("prj_foreign")
                        case "extra_param": prepared["destination"] = .object(["kind": .string("no_send")])
                        case "missing_target": prepared.removeValue(forKey: "target_ref")
                        case "scalar_boolean": prepared["bypassed"] = .int(1)
                        case "negative_ordinal": prepared["ordinal"] = .int(-1)
                        case "unsupported_press": b.setActionNames(b.element(1_965_2622), [])
                        default: break
                        }
                        let setterParams = prepared
                        let result = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "set_send_bypass_verified",
                            commandParams: setterParams, mutationGate: gate) {
                            await FeatureFlags.withAdr002TargetRefForTests(bypassMode != "refs_disabled") {
                                if ["expired_deadline", "lost_gate"].contains(bypassMode ?? "") {
                                    let parent = OperationTraceContext.current
                                    let child = OperationTraceContext(mutationGateAcquired: parent?.mutationGateAcquired ?? false,
                                        ownsGate: { bypassMode == "lost_gate" ? false : parent?.ownsGate() == true },
                                        deadline: bypassMode == "expired_deadline" ? ContinuousClock.now : parent?.deadline,
                                        cancellationRequested: { parent?.cancellationRequested() == true })
                                    return await OperationTraceContext.$current.withValue(child) { await set(dependencies, setterParams) }
                                }
                                return await set(dependencies, setterParams)
                            }
                        }
                        let body = try #require(sharedJSONObject(sharedToolText(result)))
                        if bypassMode == "measure_late_bit" {
                            #expect(body["state"] as? String == "A", "\(sharedToolText(result))")
                            #expect(f.routingBypassPresses == 1 && f.routingBypassMenuCancels == 3)
                            return
                        }
                        if ["delayed_on", "delayed_off"].contains(bypassMode ?? "") {
                            #expect(f.routingLateScopeInjected && f.routingBypassPendingValue == nil)
                            #expect(f.routingBypassMenuOpens >= 3 && f.routingBypassPresses == 1)
                            #expect(body["state"] as? String == "A", "\(sharedToolText(result))")
                            let observed = try #require(body["bypassed"] as? Bool)
                            let observedBefore = try #require(body["before"] as? Bool)
                            if bypassMode == "delayed_on" { #expect(observed); #expect(!observedBefore) }
                            else { #expect(!observed); #expect(observedBefore) }
                            #expect(f.routingDestinationPresses == 0 && !gate.isHeldByEntitledHolder())
                            return
                        }
                        if ["late_play", "late_record", "late_bit", "final_record_document", "changed_route", "changed_mode", "changed_raw", "replaced_control", "foreign_document"].contains(bypassMode ?? "") {
                            #expect(f.routingLateScopeInjected, "The actual deciding boundary must be reached")
                        }
                        let afterAttempt = ["late_bit", "malformed_after", "lost_source_after", "press_failed"].contains(bypassMode ?? "")
                        #expect(body["state"] as? String == (afterAttempt ? "B" : "C"),
                            "Native census \(bypassBoundary?.injectAt ?? 0) of \(bypassBoundary?.censuses ?? 0): \(sharedToolText(result))")
                        #expect(f.routingBypassPresses == (afterAttempt ? 1 : 0))
                        #expect(f.routingDestinationPresses == 0)
                        #expect(!gate.isHeldByEntitledHolder())
                        return
                    }
                    for desired in [true, false, false] {
                        var prepared = getterParams
                        prepared["bypassed"] = .bool(desired)
                        prepared["expected_current"] = .bool(f.routingBypassPresses == 1)
                        let setterParams = prepared
                        let result = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "set_send_bypass_verified",
                            commandParams: setterParams, mutationGate: gate) {
                            await FeatureFlags.withAdr002TargetRefForTests(true) { await set(dependencies, setterParams) }
                        }
                        let body = try #require(sharedJSONObject(sharedToolText(result)))
                        #expect(body["state"] as? String == "A", "Actual exact checkbox mutation: \(sharedToolText(result))")
                        let observed = try #require(body["bypassed"] as? Bool)
                        if desired { #expect(observed) } else { #expect(!observed) }
                    }
                    #expect(f.routingBypassPresses == 2 && f.routingDestinationPresses == 0)
                    #expect(f.routingReplacement == nil && f.selections == initialSelections)
                    #expect(AXLogicProElements.sendSlotObservations(in: f.strips[1], runtime: f.logic().ax) == beforeSlots)
                    #expect(!gate.isHeldByEntitledHolder())
                    return
                }
                try await runBypassModePhase()
                return
            }
            if let modeCommand {
                func runModeCommandPhase() async throws {
                    let effectObserver: (@Sendable (AccessibilityChannel.ChangedSendModeObservation) -> Void)?
                    if let boundary = modeEffectBoundary {
                        effectObserver = { proof in
                            boundary.observed.append(proof)
                            boundary.permittedAtCapture.append(proof.permits(runtime: proof.current.track.runtime))
                            switch boundary.fault {
                            case "foreign_document":
                                b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                                boundary.faultReached = true
                            case "changed_control":
                                if let parent: AXUIElement = AXHelpers.getAttribute(proof.control.group,
                                    kAXParentAttribute as String, runtime: b.makeAXRuntime()),
                                   let role = AXHelpers.getRole(proof.control.group, runtime: b.makeAXRuntime()) {
                                    let replacement = b.element(1_965_2698)
                                    b.setRole(replacement, role)
                                    b.setChildren(replacement, b.makeAXRuntime().children(proof.control.group))
                                    b.setChildren(parent, b.makeAXRuntime().children(parent).map {
                                        CFEqual($0, proof.control.group) ? replacement : $0
                                    })
                                    boundary.faultReached = true
                                }
                            case "changed_peer":
                                b.setChildren(f.strips[0], peerChildren + extraSend)
                                boundary.faultReached = true
                            case "boolean_raw":
                                if let level = proof.control.level {
                                    b.setAttribute(level, kAXValueAttribute as String, false)
                                    boundary.faultReached = true
                                }
                            default: break
                            }
                            if boundary.fault != nil {
                                boundary.permittedAfterFault.append(proof.permits(runtime: proof.current.track.runtime))
                            }
                        }
                    } else { effectObserver = nil }
                    let handler = try #require(OperationHandlerRegistry.handler(tool: "logic_mixer", command: "set_send_mode_verified"))
                    let desiredMode = modeCommand == "noop" ? "post_fader"
                        : modeCommand == "post_pan_roundtrip" ? "post_pan" : "pre_fader"
                    var prepared: [String: Value] = ["target_ref": .string(reference.rawValue), "ordinal": .int(1),
                        "mode": .string(desiredMode), "expected_current": .string("post_fader")]
                    switch modeCommand {
                    case "boolean_raw": b.setAttribute(b.element(1_965_2624), kAXValueAttribute as String, false)
                    case "wrong_target": prepared["target_ref"] = .string(try #require(capture.mixerReference(at: 0)).rawValue)
                    case "wrong_project": prepared["project_ref"] = .string("prj_foreign")
                    case "expired_pair": f.expireRetainedCapture = true
                    case "unsupported_mode": prepared["mode"] = .string("post_pan_extra")
                    case "boolean_mode": prepared["mode"] = .bool(true)
                    case "extra_param": prepared["value"] = .double(0.5)
                    case "missing": b.setChildren(root, [echo, independentPan, mode, preFader, parent])
                    case "duplicate":
                        b.setRole(competitor, kAXMenuItemRole as String); b.setAttribute(competitor, kAXTitleAttribute as String, "Pre Fader")
                        b.setChildren(competitor, []); b.setChildren(root, [echo, independentPan, postPan, mode, preFader, competitor, parent])
                    case "no_checked_mode": b.setAttribute(mode, "AXMenuItemMarkChar", "")
                    case "two_checked_modes": b.setAttribute(preFader, "AXMenuItemMarkChar", "✓")
                    default: break
                    }
                    if modeCommand == "unread_mark" {
                        let prior = f.routingReadResult
                        f.routingReadResult = { element, attribute in
                            if CFEqual(element, postPan), attribute == "AXMenuItemMarkChar" {
                                f.routingLateScopeInjected = true; return .failure(.init(raw: AXError.cannotComplete.rawValue))
                            }
                            return prior?(element, attribute)
                        }
                    }
                    f.routingActionNames = { element in
                        guard CFEqual(element, preFader), !f.routingLateScopeInjected else { return nil }
                        switch modeCommand {
                        case "late_document": b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                        case "late_level": b.setAttribute(b.element(1_965_2624), kAXValueAttribute as String, 99)
                        case "late_bypass": b.setAttribute(b.element(1_965_2622), kAXValueAttribute as String, 1)
                        case "late_play": b.setAttribute(b.element(1_965_721), kAXValueAttribute as String, 1)
                        case "late_mode": b.setAttribute(mode, "AXMenuItemMarkChar", ""); b.setAttribute(preFader, "AXMenuItemMarkChar", "✓")
                        case "late_peer": b.setChildren(f.strips[0], peerChildren + extraSend)
                        default: return nil
                        }
                        f.routingLateScopeInjected = true; return nil
                    }
                    let params = prepared
                    if let modeSaga {
                        let journal = SagaJournal(maxRecords: 1), key = "owned-send-mode-saga"
                        await router.register(SendRemovalSagaResultBoundary(base: f.channel(), journal: journal,
                            mode: modeSaga, operation: "mixer.set_send_mode_verified", idempotencyKey: key,
                            afterForward: {
                                switch modeSaga {
                                case "late_inverse_mode":
                                    b.setAttribute(mode, "AXMenuItemMarkChar", "✓")
                                    b.setAttribute(preFader, "AXMenuItemMarkChar", "")
                                    b.setAttribute(postPan, "AXMenuItemMarkChar", "")
                                case "late_inverse_level": b.setAttribute(b.element(1_965_2624), kAXValueAttribute as String, 99)
                                case "late_inverse_document": b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                                default: return
                                }
                                f.routingLateScopeInjected = true
                            }))
                        let sagaDependencies = HandlerDependencies(router: router, cache: cache, targetRegistry: registry,
                            poller: StatePoller(axChannel: f.channel(), cache: cache,
                                runtime: .init(hasVisibleWindow: { true }, projectFileReader: .unavailable, keyboardFocus: { .notTextEditing })),
                            dialogPresent: { false }, supportBundleExporter: nil, sagaJournal: journal,
                            mutationGate: gate, liveTrackNames: { [:] }, verifiedGate: VerifiedOpGate())
                        var stepParams = params
                        stepParams.removeValue(forKey: "target_ref")
                        if case .issued(let project)? = capture.projectIssuance { stepParams["project_ref"] = .string(project.rawValue) }
                        if modeSaga == "wrong_project" { stepParams["project_ref"] = .string("prj_foreign") }
                        if modeSaga == "wrong_slot" { stepParams["ordinal"] = .int(0) }
                        let modeTarget = modeSaga == "wrong_target" ? try #require(capture.mixerReference(at: 0)) : reference
                        var wire: [String: Value] = ["idempotency_key": .string(key), "steps": .array([.object([
                            "operation_id": .string(OperationID.mixerSetSendModeVerified.rawValue),
                            "target_ref": .string(modeTarget.rawValue), "params": .object(stepParams),
                            "expected_inverse": .object(["operation_id": .string(OperationID.mixerSetSendModeVerified.rawValue),
                                "value_parameter": .string("mode")])])])]
                        wire["confirmed_plan_hash"] = .string(SagaJournal.planHash(try SagaWire.plan(from: wire)))
                        if modeSaga == "wrong_hash" { wire["confirmed_plan_hash"] = .string(String(repeating: "0", count: 64)) }
                        let preflight = try #require(OperationHandlerRegistry.handler(tool: "logic_system", command: "saga_preflight"))
                        let preview = await FeatureFlags.withAdr004MutationSagaForTests(true) { await preflight(sagaDependencies, wire) }
                        let previewBody = try #require(sharedJSONObject(sharedToolText(preview)))
                        let ready = try #require(previewBody["ok"] as? Bool,
                            "Actual registered mode preflight response: \(sharedToolText(preview))")
                        if ["wrong_project", "wrong_target", "wrong_slot"].contains(modeSaga) {
                            #expect(!ready)
                            #expect(f.routingModePresses == 0 && f.routingDestinationPresses == 0)
                            return
                        }
                        #expect(ready, "Actual registered mode preflight: \(sharedToolText(preview))")
                        #expect(f.routingModePresses == 0 && f.routingDestinationPresses == 0)
                        if modeSaga == "preflight" { return }
                        let execute = try #require(OperationHandlerRegistry.handler(tool: "logic_system", command: "saga_execute"))
                        let result = await FeatureFlags.withAdr004MutationSagaForTests(true) { await execute(sagaDependencies, wire) }
                        let body = try #require(sharedJSONObject(sharedToolText(result)))
                        if modeSaga == "wrong_hash" {
                            #expect(body["state"] as? String == "C")
                            let wrote = try #require(body["write_attempted"] as? Bool); #expect(!wrote)
                            #expect(f.routingModePresses == 0 && f.routingDestinationPresses == 0)
                            return
                        }
                        if ["no_observer", "lost_observer"].contains(modeSaga) || modeSaga.hasPrefix("late_inverse_") {
                            let terminal = try #require(body["saga_state"] as? String)
                            #expect(terminal != "completed" && terminal != "fullyCompensated", "\(sharedToolText(result))")
                            #expect(body["state"] as? String == "B", "\(sharedToolText(result))")
                            #expect(f.routingModePresses == (modeSaga == "no_observer" ? 0 : 1))
                            #expect(f.routingDestinationPresses == 0 && !gate.isHeldByEntitledHolder())
                            if modeSaga.hasPrefix("late_inverse_") { #expect(f.routingLateScopeInjected) }
                            if modeSaga == "late_inverse_mode" {
                                #expect(b.attributeValue(mode, "AXMenuItemMarkChar") as? String == "✓")
                                #expect(b.attributeValue(preFader, "AXMenuItemMarkChar") as? String == "")
                                #expect(b.attributeValue(postPan, "AXMenuItemMarkChar") as? String == "")
                            }
                            let count = f.routingModePresses
                            let replay = await FeatureFlags.withAdr004MutationSagaForTests(true) { await execute(sagaDependencies, wire) }
                            let replayBody = try #require(sharedJSONObject(sharedToolText(replay)))
                            let duplicate = try #require(replayBody["duplicate"] as? Bool); #expect(duplicate)
                            #expect(replayBody["state"] as? String == "B")
                            #expect(f.routingModePresses == count, "An uncertain same-key replay must not repeat a mode leaf")
                            return
                        }
                        #expect(body["saga_state"] as? String == "fullyCompensated", "\(sharedToolText(result))")
                        #expect(f.routingModePresses == 2 && f.routingDestinationPresses == 0)
                        #expect(b.attributeValue(mode, "AXMenuItemMarkChar") as? String == "✓")
                        #expect(b.attributeValue(preFader, "AXMenuItemMarkChar") as? String == "")
                        #expect(b.attributeValue(postPan, "AXMenuItemMarkChar") as? String == "")
                        #expect(!gate.isHeldByEntitledHolder())
                        let count = f.routingModePresses
                        let replay = await FeatureFlags.withAdr004MutationSagaForTests(true) { await execute(sagaDependencies, wire) }
                        let replayBody = try #require(sharedJSONObject(sharedToolText(replay)))
                        if modeSaga == "cancel" {
                            #expect(replayBody["error"] as? String == HonestContract.FailureError.unsupportedState.rawValue)
                        } else {
                            let duplicate = try #require(replayBody["duplicate"] as? Bool)
                            #expect(duplicate)
                        }
                        #expect(f.routingModePresses == count)
                        return
                    }
                    let beforeModeSelections = f.selections.count
                    let result = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "set_send_mode_verified",
                        commandParams: params, mutationGate: gate) {
                        await AccessibilityChannel.$sendModeChangeObserver.withValue(effectObserver) { await handler(dependencies, params) }
                    }
                    let body = try #require(sharedJSONObject(sharedToolText(result)))
                    if let boundary = modePeerBoundary {
                        boundary.state = body["state"] as? String ?? "missing"
                        boundary.leafCount = f.routingModePresses
                        boundary.receipt = sharedToolText(result)
                        return
                    }
                    if modeCommand.hasPrefix("after_") {
                        #expect(body["state"] as? String == "B", "\(sharedToolText(result))")
                        #expect(f.routingModePresses == 1 && f.routingDestinationPresses == 0)
                        return
                    }
                    if !["roundtrip", "post_pan_roundtrip", "noop", "independent_pan"].contains(modeCommand) {
                        #expect(body["state"] as? String == "C", "\(sharedToolText(result))")
                        #expect(f.routingModePresses == 0 && f.routingDestinationPresses == 0)
                        if modeCommand == "expired_pair" { try assertTerminalAssociationRefusal(body) }
                        if modeCommand.hasPrefix("late_") || modeCommand == "unread_mark" { #expect(f.routingLateScopeInjected) }
                        return
                    }
                    #expect(body["state"] as? String == "A", "\(sharedToolText(result))")
                    guard body["state"] as? String == "A" else { return }
                    if modeCommand == "noop" { #expect(f.routingModePresses == 0); return }
                    if survivingSource {
                        assertSurvivingModeControlReadback(f, originalList: originalList,
                            body: body, selectionsBefore: beforeModeSelections)
                    }
                    #expect(body["after"] as? String == desiredMode)
                    if modeCommand == "post_pan_roundtrip" {
                        #expect(b.attributeValue(postPan, "AXMenuItemMarkChar") as? String == "✓")
                        #expect(b.attributeValue(mode, "AXMenuItemMarkChar") as? String == "")
                        #expect(b.attributeValue(independentPan, "AXMenuItemMarkChar") as? String == "")
                    }
                    let inverse = params.merging(["mode": Value.string("post_fader"), "expected_current": .string(desiredMode)]) { _, new in new }
                    let restored = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "set_send_mode_verified",
                        commandParams: inverse, mutationGate: gate) {
                        await AccessibilityChannel.$sendModeChangeObserver.withValue(effectObserver) { await handler(dependencies, inverse) }
                    }
                    #expect(sharedJSONObject(sharedToolText(restored))?["state"] as? String == "A", "\(sharedToolText(restored))")
                    #expect(f.routingModePresses == 2 && f.routingDestinationPresses == 0)
                    #expect(b.attributeValue(mode, "AXMenuItemMarkChar") as? String == "✓")
                    if modeCommand == "post_pan_roundtrip" {
                        #expect(b.attributeValue(postPan, "AXMenuItemMarkChar") as? String == "")
                        #expect(b.attributeValue(independentPan, "AXMenuItemMarkChar") as? String == "")
                    }
                    return
                }
                try await runModeCommandPhase()
                return
            }
            let handler = try #require(OperationHandlerRegistry.handler(tool: "logic_mixer", command: "set_send_output_verified"))
            if freshEmpty != nil {
                func runFreshEmptyPhase() async throws {
                    var prepared: [String: Value] = ["target_ref": .string(reference.rawValue), "ordinal": .int(0),
                        "destination": .object(["kind": .string("stereo_output")]),
                        "expected_current": .object(["kind": .string("no_send")]), "replace_existing": .bool(false)]
                    if freshEmpty == "wrong_target" { prepared["target_ref"] = .string(try #require(capture.mixerReference(at: 0)).rawValue) }
                    if freshEmpty == "wrong_project" { prepared["project_ref"] = .string("prj_foreign") }
                    if freshEmpty == "expired_pair" { f.expireRetainedCapture = true }
                    if freshEmpty == "conflicting_route" { b.setAttribute(stereo, "AXMenuItemMarkChar", "✓") }
                    if freshEmpty == "unread_mark" {
                        let prior = f.routingReadResult
                        f.routingReadResult = { element, attribute in
                            if CFEqual(element, stereo), attribute == "AXMenuItemMarkChar" {
                                f.routingLateScopeInjected = true
                                return .failure(.init(raw: AXError.cannotComplete.rawValue))
                            }
                            return prior?(element, attribute)
                        }
                    }
                    f.routingActionNames = { element in
                        let trigger = freshEmpty == "before_peer" ? originalSend[0] : stereo
                        if creationSaga == "late_inverse_leaf_mode", f.routingDestinationPresses == 1,
                           CFEqual(element, destination), !f.routingLateScopeInjected {
                            f.routingLateScopeInjected = true
                            b.setAttribute(mode, "AXMenuItemMarkChar", "")
                            b.setAttribute(preFader, "AXMenuItemMarkChar", "✓")
                        }
                        guard CFEqual(element, trigger), !f.routingLateScopeInjected else { return nil }
                        switch freshEmpty {
                        case "before_peer":
                            let peer = b.element(1_965_2790)
                            b.setRole(peer, kAXLayoutItemRole as String); b.setChildren(peer, peerChildren)
                            f.routingOtherReplacement = peer
                            b.setChildren(f.mixer, [peer, f.strips[1]])
                        case "late_disabled": b.setAttribute(stereo, kAXEnabledAttribute as String, false)
                        case "final_cancel", "final_gate_loss":
                            let prior = f.routingReadResult
                            f.routingReadResult = { item, attribute in
                                if CFEqual(item, stereo), attribute == kAXEnabledAttribute as String {
                                    f.routingLateScopeInjected = true
                                } else if f.routingLateScopeInjected, CFEqual(item, f.window),
                                          attribute == kAXDocumentAttribute as String {
                                    f.routingLevelCancelled = true
                                }
                                return prior?(item, attribute)
                            }
                            return nil
                        case "leaf_focused_window", "leaf_focus_unreadable", "leaf_popup_no_value":
                            let prior = f.routingReadResult
                            f.routingReadResult = { item, attribute in
                                if CFEqual(item, stereo), attribute == kAXEnabledAttribute as String {
                                    f.routingLateScopeInjected = true
                                }
                                if f.routingLateScopeInjected, f.routingDestinationPresses == 0,
                                   CFEqual(item, f.app), attribute == kAXFocusedWindowAttribute as String {
                                    if freshEmpty == "leaf_popup_no_value" {
                                        return .failure(.init(raw: AXError.noValue.rawValue))
                                    }
                                    if freshEmpty == "leaf_focus_unreadable" {
                                        return .failure(.init(raw: AXError.cannotComplete.rawValue))
                                    }
                                    return .success(b.element(1_965_2790))
                                }
                                return prior?(item, attribute)
                            }
                            return nil
                        case "late_popup_role", "late_leaf_role", "late_leaf_title", "leaf_document", "leaf_window":
                            let prior = f.routingReadResult
                            f.routingReadResult = { item, attribute in
                                if CFEqual(item, stereo), attribute == kAXEnabledAttribute as String {
                                    f.routingLateScopeInjected = true
                                    if freshEmpty == "leaf_document" {
                                        b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Other.logicx")
                                    } else if freshEmpty == "leaf_window" {
                                        b.setAttribute(f.app, kAXMainWindowAttribute as String, b.element(1_965_2790))
                                    } else if freshEmpty == "late_leaf_title" {
                                        b.setAttribute(stereo, kAXTitleAttribute as String, "Output 5-6")
                                    } else {
                                        b.setRole(freshEmpty == "late_popup_role" ? root : stereo, kAXGroupRole as String)
                                    }
                                }
                                return prior?(item, attribute)
                            }
                            return nil
                        case "late_empty": b.setChildren(f.strips[1], originalChildren + [extraSend[0]])
                        case "late_document": b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                        case "late_play": b.setAttribute(b.element(1_965_721), kAXValueAttribute as String, 1)
                        default: return nil
                        }
                        f.routingLateScopeInjected = true
                        return nil
                    }
                    let params = prepared
                    let slots = try #require(AXLogicProElements.sendSlotObservations(in: f.strips[1], runtime: f.logic().ax))
                    if freshEmpty != "occupied" {
                        let count = freshEmpty == "three_empty" ? 3 : (freshEmpty == "padded_source" ? 2 : 1)
                        #expect(slots.count == count && slots.allSatisfy { $0.state == .observedEmpty })
                    }
                    #expect(f.routingRemovedSend == nil && f.routingDestinationPresses == 0)
                    if let creationSaga {
                        try await assertFreshCreationSaga(creationSaga, fixture: f, cache: cache, registry: registry,
                            router: router, gate: gate, reference: reference, params: params)
                        return
                    }
                    let result = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "set_send_output_verified",
                        commandParams: params, mutationGate: gate) {
                        guard freshEmpty == "final_cancel" || freshEmpty == "final_gate_loss" else {
                            return await handler(dependencies, params)
                        }
                        let parent = OperationTraceContext.current
                        let child = OperationTraceContext(mutationGateAcquired: parent?.mutationGateAcquired ?? false,
                            ownsGate: { parent?.ownsGate() == true && !(freshEmpty == "final_gate_loss" && f.routingLevelCancelled) },
                            deadline: parent?.deadline,
                            cancellationRequested: { (freshEmpty == "final_cancel" && f.routingLevelCancelled)
                                || parent?.cancellationRequested() == true })
                        return await OperationTraceContext.$current.withValue(child) { await handler(dependencies, params) }
                    }
                    if freshEmpty == "final_cancel" || freshEmpty == "final_gate_loss" { #expect(f.routingLevelCancelled) }
                    let body = try #require(sharedJSONObject(sharedToolText(result)))
                    if !["observed", "leaf_popup_no_value", "occupied_peer", "padded_source", "peer_padding", "peer_occupied", "peer_padding_three", "peer_padding_lost", "after_source", "after_mode",
                         "calibrate_late_target", "late_target", "boolean_after"].contains(freshEmpty ?? "") {
                        #expect(body["state"] as? String == "C", "Actual refused fresh-empty source: \(sharedToolText(result))")
                        #expect(f.routingDestinationPresses == 0)
                        if freshEmpty == "three_empty" { #expect(!f.routingWrongSourcePressed) }
                        if freshEmpty == "expired_pair" { try assertTerminalAssociationRefusal(body) }
                        if ["unread_mark", "late_empty", "late_disabled", "late_popup_role", "late_leaf_role", "late_leaf_title", "leaf_document", "leaf_window", "leaf_focused_window", "leaf_focus_unreadable", "final_cancel", "final_gate_loss", "late_document", "late_play", "before_peer"].contains(freshEmpty ?? "") { #expect(f.routingLateScopeInjected) }
                        return
                    }
                    if ["peer_occupied", "peer_padding_three", "peer_padding_lost", "after_source", "after_mode", "late_target", "boolean_after"].contains(freshEmpty ?? "") {
                        #expect(body["state"] as? String == "B", "Actual unverified fresh-empty after-state: \(sharedToolText(result))")
                        #expect(f.routingDestinationPresses == 1)
                        if freshEmpty == "late_target" || freshEmpty == "peer_padding_lost" { #expect(f.routingLateScopeInjected) }
                        return
                    }
                    if freshEmpty == "calibrate_late_target" {
                        #expect(f.routingBypassFinalValueReads > 0)
                        recordFreshFinalPeerRead?(f.routingBypassFinalValueReads)
                    }
                    if freshEmpty == "leaf_popup_no_value" { #expect(f.routingLateScopeInjected) }
                    #expect(body["state"] as? String == "A", "Actual registered fresh-empty creation: \(sharedToolText(result))")
                    #expect(f.routingDestinationPresses == 1)
                    #expect(f.routingRemovedSend == nil, "Fresh creation never forges a removed-send capsule")
                    return
                }
                try await runFreshEmptyPhase()
                return
            }
            var preparedParams: [String: Value] = ["target_ref": .string(reference.rawValue), "ordinal": .int(1),
                "destination": removing ? .object(["kind": .string("no_send")])
                    : existingBus ? .object(["kind": .string("bus"), "number": .int(1)])
                    : .object(["kind": .string("physical"), "ports": .array([.int(3), .int(4)])]),
                "expected_current": .object(["kind": .string("stereo_output")]), "replace_existing": .bool(true)]
            if freshPhysicalReturn {
                preparedParams["destination"] = .object(["kind": .string("stereo_output")])
                preparedParams["expected_current"] = freshBusStereoReturn
                    ? .object(["kind": .string("bus"), "number": .int(1)])
                    : .object(["kind": .string("physical"), "ports": .array([.int(3), .int(4)])])
            }
            if let noOpDestination {
                let value: Value = switch noOpDestination {
                case .bus(let number): .object(["kind": .string("bus"), "number": .int(number)])
                case .physical(let first, let second): .object(["kind": .string("physical"),
                    "ports": .array([.int(first), .int(second)])])
                case .stereoOutput: .object(["kind": .string("stereo_output")])
                default: .null
                }
                preparedParams["destination"] = value
                preparedParams["expected_current"] = value
            }
            if auxCreation { preparedParams["allow_create_aux"] = .bool(true) }
            let params = preparedParams
            if let sagaMode {
                func runSagaModePhase() async throws {
                    let journal = SagaJournal(maxRecords: 1)
                    if sagaMode == "raw_level" { b.setAttribute(b.element(1_965_2624), kAXValueAttribute as String, 1) }
                    if sagaMode == "raw_bypass" { b.setAttribute(b.element(1_965_2622), kAXValueAttribute as String, 1) }
                    if sagaMode == "nondefault_mode" { b.setAttribute(mode, kAXTitleAttribute as String, "Post Pan") }
                    if sagaMode == "expired_pair" { f.expireRetainedCapture = true }
                    await router.register(SendRemovalSagaResultBoundary(base: f.channel(), journal: journal, mode: sagaMode,
                        afterForward: {
                            if sagaMode == "external_empty" {
                                b.setChildren(replacement, [name, extraSend[0]]); f.routingLateScopeInjected = true
                            } else if sagaMode == "foreign_after" {
                                b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                                f.routingLateScopeInjected = true
                            } else if existingBus || !removing {
                                switch sagaMode {
                                case "external_destination":
                                    let changed = existingBus ? "Bus 2 → Existing" : "Output 5-6"
                                    b.setAttribute(echo, kAXTitleAttribute as String, changed)
                                    b.setAttribute(destination, kAXTitleAttribute as String, changed)
                                case "external_level": b.setAttribute(b.element(1_965_2644), kAXValueAttribute as String, 1)
                                case "external_mode": b.setAttribute(mode, kAXTitleAttribute as String, "Pre Fader")
                                case "late_inverse_missing_bus_receiver":
                                    b.setAttribute(b.element(1_965_2680), kAXDescriptionAttribute as String, "Bus 2")
                                case "replaced_control":
                                    let decoy = b.element(1_965_2799)
                                    b.setButton(decoy, description: "list", x: 0, y: 0, width: 1, height: 1)
                                    b.setChildren(decoy, []); b.setActionNames(decoy, [kAXPressAction as String])
                                    b.setChildren(b.element(1_965_2641), [b.element(1_965_2642), decoy])
                                case "unknown_after", "lost_observer": break
                                default: return
                                }
                                f.routingLateScopeInjected = true
                            }
                        }))
                    let dependencies = HandlerDependencies(router: router, cache: cache, targetRegistry: registry,
                        poller: StatePoller(axChannel: f.channel(), cache: cache,
                            runtime: .init(hasVisibleWindow: { true }, projectFileReader: .unavailable, keyboardFocus: { .notTextEditing })),
                        dialogPresent: { false }, supportBundleExporter: nil, sagaJournal: journal,
                        mutationGate: gate, liveTrackNames: { [:] }, verifiedGate: VerifiedOpGate())
                    var stepParams = params; stepParams.removeValue(forKey: "target_ref")
                    if sagaMode != "refs_disabled", case .issued(let project)? = capture.projectIssuance {
                        stepParams["project_ref"] = .string(project.rawValue)
                    }
                    if sagaMode == "wrong_project" { stepParams["project_ref"] = .string("project_wrong_session") }
                    if sagaMode == "extra_param" { stepParams["native_proof"] = .object([:]) }
                    var wire: [String: Value] = ["idempotency_key": .string("owned-send-removal-saga"),
                        "steps": .array([.object(["operation_id": .string(OperationID.mixerSetSendOutputVerified.rawValue),
                            "target_ref": .string(reference.rawValue), "params": .object(stepParams),
                            "expected_inverse": .object(["operation_id": .string(OperationID.mixerSetSendOutputVerified.rawValue),
                                "value_parameter": .string("destination")])])])]
                    if sagaMode == "wrong_target" {
                        let otherRow = try #require(capture.channelStrips.indices.first {
                            capture.channelStrips[$0].physicalBinding.map { CFEqual($0.strip, f.strips[0]) } == true
                        })
                        let otherReference = try #require(capture.mixerReference(at: otherRow))
                        var wrongStep = try #require(wire["steps"]?.arrayValue?.first?.objectValue)
                        wrongStep["target_ref"] = .string(otherReference.rawValue)
                        wire["steps"] = .array([.object(wrongStep)])
                    }
                    if sagaMode == "invalid_later" {
                        wire["steps"] = .array((wire["steps"]?.arrayValue ?? []) + [.object([
                            "operation_id": .string(OperationID.tracksMute.rawValue), "target_ref": .string(reference.rawValue),
                            "params": .object(["enabled": .string("invalid")]),
                            "expected_inverse": .object(["operation_id": .string(OperationID.tracksMute.rawValue),
                                "value_parameter": .string("enabled")])])])
                    }
                    if sagaMode == "multiple", let steps = wire["steps"]?.arrayValue { wire["steps"] = .array(steps + steps) }
                    if sagaMode != "missing_confirmation" {
                        wire["confirmed_plan_hash"] = .string(sagaMode == "wrong_confirmation" ? "wrong_hash"
                            : (try? SagaWire.plan(from: wire)).map(SagaJournal.planHash) ?? "invalid_hash")
                    }
                    if sagaMode == "foreign_document" { b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx") }
                    let preflight = ["preflight", "wrong_project", "foreign_document", "refs_disabled"].contains(sagaMode)
                    let sagaHandler = try #require(OperationHandlerRegistry.handler(tool: "logic_system",
                        command: preflight ? "saga_preflight" : "saga_execute"))
                    let result = await FeatureFlags.withAdr004MutationSagaForTests(true) {
                        await FeatureFlags.withAdr002TargetRefForTests(sagaMode != "refs_disabled") {
                            await sagaHandler(dependencies, wire)
                        }
                    }
                    let body = try #require(sharedJSONObject(sharedToolText(result)))
                    if preflight {
                        let ready = try #require(body["ok"] as? Bool)
                        if sagaMode == "preflight" { #expect(ready) }
                        else { #expect(!ready, "Actual preflight: \(sharedToolText(result))") }
                        #expect(f.routingDestinationPresses == 0 && !gate.isHeldByEntitledHolder())
                        return
                    }
                    if ["wrong_target", "missing_confirmation", "wrong_confirmation", "extra_param", "invalid_later", "multiple", "raw_level", "raw_bypass", "nondefault_mode", "expired_pair"].contains(sagaMode) {
                        #expect(body["state"] as? String == "C" && f.routingDestinationPresses == 0)
                        if ["missing_confirmation", "wrong_confirmation", "extra_param", "invalid_later", "multiple"].contains(sagaMode) {
                            #expect(await journal.record(for: "owned-send-removal-saga") == nil)
                        }
                        return
                    }
                    if ["late_inverse_missing_bus_receiver", "late_inverse_bus_receiver"].contains(sagaMode) {
                        #expect(f.routingLateScopeInjected && f.routingDestinationPresses == 1)
                        let state = try #require(body["saga_state"] as? String)
                        #expect(["compensationFailed", "rollbackUncertain"].contains(state))
                        #expect(b.attributeValue(b.element(1_965_2680), kAXDescriptionAttribute as String) as? String == "Bus 2")
                        #expect(!gate.isHeldByEntitledHolder())
                        return
                    }
                    if ["external_empty", "foreign_after", "no_observer", "external_destination", "external_level",
                        "external_mode", "replaced_control", "unknown_after", "late_inverse_mode", "lost_observer"].contains(sagaMode) {
                        if sagaMode == "no_observer" { #expect(f.routingDestinationPresses == 0) }
                        else { #expect(f.routingLateScopeInjected && f.routingDestinationPresses == 1) }
                        if sagaMode == "late_inverse_mode" {
                            #expect(body["saga_state"] as? String == "compensationFailed", "Known protected-state conflict refuses the inverse before its leaf")
                        } else {
                            #expect(body["saga_state"] as? String == "rollbackUncertain", "Actual lost-custody receipt: \(sharedToolText(result))")
                        }
                        #expect(!gate.isHeldByEntitledHolder())
                        return
                    }
                    let completed = sagaMode == "completed"
                    #expect(f.routingDestinationPresses == (completed ? 1 : 2), "Actual registered Send response: \(sharedToolText(result))")
                    if completed {
                        #expect(body["state"] as? String == "A")
                        #expect(body["saga_state"] as? String == "completed")
                        let verified = try #require(body["verified"] as? Bool)
                        #expect(verified)
                    } else {
                        let compensation = try #require(body["compensation"] as? [String: Any])
                        let fullyCompensated = try #require(compensation["fully_compensated"] as? Bool)
                        #expect(fullyCompensated)
                    }
                    if freshPhysicalReturn {
                        let steps = try #require(body["steps"] as? [[String: Any]])
                        let evidence = try #require(steps[0]["evidence"] as? [String: Any])
                        let beforeState = try #require(evidence["before_state"] as? [String: Any])
                        #expect(beforeState["observed"] as? String == (freshBusStereoReturn ? "bus:1" : "physical:3-4"))
                        let verification = try #require(evidence["verification"] as? [String: Any])
                        let readback = try #require(verification["readback"] as? [String: Any])
                        #expect(readback["observed"] as? String == "stereo_output")
                        if !completed {
                            let compensation = try #require(steps[0]["compensation"] as? [String: Any])
                            let inverseReadback = try #require(compensation["readback"] as? [String: Any])
                            #expect(inverseReadback["observed"] as? String == (freshBusStereoReturn ? "bus:1" : "physical:3-4"))
                        }
                    }
                    let slots = try #require(AXLogicProElements.sendSlotObservations(in: completed ? replacement : restoredSource,
                        runtime: f.logic().ax))
                    #expect(slots.filter { $0.state == .occupiedUnknownDestination }.count == 1)
                    #expect(!gate.isHeldByEntitledHolder())
                    let beforeReplay = f.routingDestinationPresses
                    let replay = await FeatureFlags.withAdr004MutationSagaForTests(true) { await sagaHandler(dependencies, wire) }
                    let replayBody = try #require(sharedJSONObject(sharedToolText(replay)))
                    if sagaMode == "cancel" {
                        #expect(replayBody["state"] as? String == "C")
                        #expect(replayBody["error"] as? String == HonestContract.FailureError.unsupportedState.rawValue)
                        #expect(replayBody["duplicate"] == nil)
                    } else {
                        let duplicate = try #require(replayBody["duplicate"] as? Bool)
                        #expect(duplicate)
                    }
                    #expect(f.routingDestinationPresses == beforeReplay, "Existing journal replay never reissues removal or inverse")
                    var conflicting = wire
                    var conflictingStep = try #require(wire["steps"]?.arrayValue?.first?.objectValue)
                    var conflictingParams = try #require(conflictingStep["params"]?.objectValue)
                    conflictingParams["ordinal"] = .int(0); conflictingStep["params"] = .object(conflictingParams)
                    conflicting["steps"] = .array([.object(conflictingStep)])
                    conflicting.removeValue(forKey: "confirmed_plan_hash")
                    conflicting["confirmed_plan_hash"] = .string(SagaJournal.planHash(try SagaWire.plan(from: conflicting)))
                    let conflict = await FeatureFlags.withAdr004MutationSagaForTests(true) { await sagaHandler(dependencies, conflicting) }
                    #expect(sharedJSONObject(sharedToolText(conflict))?["error"] as? String == HonestContract.FailureError.idempotencyKeyConflict.rawValue)
                    _ = await journal.begin(.init(steps: [], idempotencyKey: "body-pressure"))
                    let evicted = await FeatureFlags.withAdr004MutationSagaForTests(true) { await sagaHandler(dependencies, wire) }
                    #expect(sharedJSONObject(sharedToolText(evicted))?["error"] as? String == HonestContract.FailureError.sagaOutcomeUnavailable.rawValue)
                    #expect(f.routingDestinationPresses == beforeReplay)
                    return
                }
                try await runSagaModePhase()
                return
            }
            let result = await LogicProServer.runWithDeadline(tool: "logic_mixer", command: "set_send_output_verified",
                commandParams: params, mutationGate: gate) {
                await FeatureFlags.withAdr002TargetRefForTests(true) {
                    if restoring {
                        return await AXMixerStripBinding.$current.withValue(originalPair.strip) {
                            await AXMixerStripBinding.$outputAssociation.withValue(originalPair) {
                                let removed = await AccessibilityChannel.removeAssignedSendObservation(ordinal: 1,
                                    expected: .stereoOutput, runtime: f.logic(), timing: .immediate)
                                let proof = try? #require(removed.removedSend)
                                guard let proof else { return toolTextResult(removed.result) }
                                #expect(proof.permits(runtime: f.logic()))
                                guard let beforeBypassed = try? #require(proof.before.bypassed) else {
                                    return toolTextResult(removed.result)
                                }
                                #expect(proof.before.levelRaw == 0 && !beforeBypassed)
                                #expect(proof.checkedDestination == .stereoOutput
                                    && proof.nonRoutingChecks == [emptyModeMenu ? "Post Fader" : "Post Pan"])
                                if survivingSource {
                                    let originalRole: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                                        f.strips[1], kAXRoleAttribute as String, runtime: f.logic().ax)
                                    if case .success(let role) = originalRole { #expect(role == kAXLayoutItemRole as String) }
                                    else { Issue.record("The original physical source must survive before the explicit inverse") }
                                    let deleted: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                                        originalList, kAXRoleAttribute as String, runtime: f.logic().ax)
                                    if case .failure(let error) = deleted { #expect(error.raw == AXError.invalidUIElement.rawValue) }
                                    else { Issue.record("The original occupied send control must retire at removal") }
                                }
                                if let inverseFault, !inverseFault.hasPrefix("after_") {
                                    f.routingLateScopeInjected = true
                                    switch inverseFault {
                                    case "empty_replaced": b.setChildren(replacement, [name, extraSend[0]])
                                    case "empty_shifted":
                                        b.setChildren(replacement, [name, extraSend[0], renewedSend[0]])
                                        #expect(!proof.permits(runtime: f.logic()))
                                    case "another_occupied": b.setChildren(replacement, [name] + renewedSend)
                                    case "foreign_project": b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                                    case "conflicting_echo": b.setAttribute(echo, "AXMenuItemMarkChar", "✓")
                                    case "unreadable_echo_mark": break
                                    case "empty_mode_mark_unreadable", "empty_mode_enabled_unreadable":
                                        f.routingLateScopeInjected = false
                                    case "empty_mode_still_enabled": b.setAttribute(mode, kAXEnabledAttribute as String, true)
                                    default: Issue.record("Unknown inverse fixture fault")
                                    }
                                }
                                let restored = await AccessibilityChannel.restoreRemovedSendObservation(proof,
                                    runtime: f.logic(), timing: .immediate)
                                if let readRestored {
                                    #expect(restored.assignment == .stereoOutput)
                                    #expect(restored.restoredSend != nil, "Successful restoration must retain its native renewed source and control")
                                    let expectedOriginal = readRestored == "wrong_original"
                                        ? AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer,
                                            strip: f.strips[0], document: proof.source.pair.strip.document)
                                        : proof.source.pair.strip
                                    f.routingIndependentSendReads = 0
                                    switch readRestored {
                                    case "changed_destination":
                                        b.setAttribute(echo, kAXTitleAttribute as String, "Output 3-4")
                                        b.setAttribute(stereo, kAXTitleAttribute as String, "Output 3-4")
                                    case "foreign_project": b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                                    case "retired_source":
                                        f.routingLateScopeInjected = true
                                        b.setChildren(f.mixer, [f.strips[0], replacement])
                                    case "replaced_control": b.setChildren(restoredSource, [name] + renewedSend)
                                    case "wrong_original": break
                                    default: Issue.record("Unknown renewed send read fixture")
                                    }
                                    let reading = await AccessibilityChannel.readRestoredSendObservation(restored,
                                        original: expectedOriginal, runtime: f.logic(), timing: .immediate)
                                    let readBody = try? sharedJSONObject(reading.result.message)
                                    if readRestored == "changed_destination" {
                                        #expect(reading.assignment == OutputAssignment.physical(3, 4))
                                        #expect(readBody?["state"] as? String == "A")
                                        #expect(readBody?["output_checkmark_reads_observed"] as? Int == 2)
                                        #expect(f.routingIndependentSendReads > 0)
                                    } else {
                                        #expect(reading.assignment == nil && readBody?["state"] as? String == "C")
                                        #expect(f.routingIndependentSendReads == 0)
                                    }
                                    #expect(f.routingDestinationPresses == 2, "The independent reader never selects a routing destination")
                                }
                                return toolTextResult(restored.result)
                            }
                        }
                    }
                    if observeRemoval {
                        return await AccessibilityChannel.$sendRemovalObserver.withValue({ proof in
                            f.routingRemovalPublications += 1
                            f.routingRemovedSend = proof
                            f.routingRemovalPermittedAtPublication = proof.permits(runtime: f.logic())
                        }) { await handler(dependencies, params) }
                    }
                    return await handler(dependencies, params)
                }
            }
            let body = try #require(sharedJSONObject(sharedToolText(result)))
            if noOpDestination != nil {
                #expect(body["state"] as? String == "A", "An observed no-op does not need retirement authority")
                let verified = try #require(body["verified"] as? Bool)
                #expect(verified)
                let attempted = try #require(body["write_attempted"] as? Bool)
                #expect(!attempted)
                #expect(f.routingDestinationPresses == 0 && f.routingReplacement == nil)
                #expect(f.selections == initialSelections)
                #expect(!gate.isHeldByEntitledHolder())
                return
            }
            if fault == "expired_pair" {
                #expect(body["state"] as? String == "C", "An expired restoration tether must refuse before the send mutation")
                let attempted = try #require(body["write_attempted"] as? Bool)
                #expect(!attempted)
                #expect(f.routingDestinationPresses == 0 && f.routingReplacement == nil)
                #expect(f.selections == initialSelections)
                #expect(!gate.isHeldByEntitledHolder())
                return
            }
            if auxCreation {
                #expect(f.routingModeMarkReads >= 3 || fault == "clustered_peer_unread_knob", "The deciding menu reads must run")
                if fault == nil || fault == "clustered_peer" {
                    // The press is reached once nothing changed: it is the positive counterpart of the refusals.
                    #expect(f.routingDestinationPresses == 1, "An Aux creation with unchanged custody must press: \(sharedToolText(result))")
                    #expect(try #require(body["write_attempted"] as? Bool))
                } else if fault == "clustered_peer_unread_knob" {
                    #expect(body["state"] as? String == "C", "\(sharedToolText(result))")
                    #expect(body["error"] as? String == "routing_dependency_unknown")
                    #expect(!(try #require(body["write_attempted"] as? Bool)))
                    #expect(f.routingDestinationPresses == 0 && f.routingReplacement == nil)
                } else {
                    if fault != "source_display_unread" { #expect(f.routingLateScopeInjected, "The deciding read must inject the change") }
                    #expect(body["state"] as? String == "C", "\(sharedToolText(result))")
                    #expect(body["error"] as? String == "stale_snapshot")
                    #expect(!(try #require(body["write_attempted"] as? Bool)))
                    #expect(f.routingDestinationPresses == 0 && f.routingReplacement == nil)
                    #expect(!(try #require(body["safe_to_retry"] as? Bool)))
                    // Nothing was created: the Mixer still has exactly its original strips.
                    if fault == "census_level_changes" { #expect(b.makeAXRuntime().children(f.mixer).count == f.strips.count) }
                }
                #expect(!gate.isHeldByEntitledHolder())
                return
            }
            if removing, ["missing_pair", "retired_header", "header_retires_in_final_reads", "second_send_in_final_reads", "foreground_moves_in_final_reads"].contains(fault ?? "") {
                if fault?.hasSuffix("_in_final_reads") == true {
                    #expect(f.routingLateScopeInjected, "The deciding menu read must inject the change")
                    #expect(!(try #require(body["safe_to_retry"] as? Bool)))
                    #expect(try #require(body["hint"] as? String).contains("retry only the step still needed"))
                }
                // #1618: a removal whose strip reference has no retained original-header association used to press
                // No Send and then report State B for a slot that was in fact empty. It now refuses before writing.
                #expect(body["state"] as? String == "C", "A removal without its retained pair must refuse before the write: \(sharedToolText(result))")
                if fault == "missing_pair" {
                    // The R1 shape: the dispatcher refuses before the channel, and says what the channel's refusals say.
                    #expect(!(try #require(body["safe_to_retry"] as? Bool)))
                    #expect(try #require(body["hint"] as? String).contains("repeat only the step still needed"))
                }
                #expect(body["error"] as? String == "stale_snapshot")
                let attempted = try #require(body["write_attempted"] as? Bool)
                #expect(!attempted)
                #expect(f.routingDestinationPresses == 0 && f.routingReplacement == nil)
                #expect(f.selections == initialSelections)
                #expect(!gate.isHeldByEntitledHolder())
                return
            }
            if lateRemovalChoice {
                #expect(f.routingLateScopeInjected, "The actual second removal selector must reach the unknown read after strict checked/menu reads")
                #expect(f.routingDestinationPresses == 0)
                #expect(body["state"] as? String == "C", "Actual final selector response: \(sharedToolText(result))")
                let attempted = try #require(body["write_attempted"] as? Bool)
                #expect(!attempted && f.routingReplacement == nil)
                return
            }
            let inverseReached = restoring && (inverseFault == nil || inverseFault?.hasPrefix("after_") == true)
            #expect(f.routingDestinationPresses == (inverseReached ? 2 : 1), "Actual removal and explicit inverse leaves must be reached")
            let originalRole: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                f.strips[1], kAXRoleAttribute as String, runtime: f.logic().ax)
            if survivingSource && !inverseReached {
                if case .success(let role) = originalRole { #expect(role == kAXLayoutItemRole as String) }
                else { Issue.record("The original physical source must actually survive this observed No Send shape") }
                let deleted: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(originalList,
                    kAXRoleAttribute as String, runtime: f.logic().ax)
                if case .failure(let error) = deleted { #expect(error.raw == AXError.invalidUIElement.rawValue) }
                else { Issue.record("The original occupied send control must actually retire, not mutate in place") }
            } else {
                if case .failure(let error) = originalRole { #expect(error.raw == AXError.invalidUIElement.rawValue) }
                else { Issue.record("The original source must actually be retired") }
            }
            if restoring {
                if emptyModeMenu { #expect(f.routingClassifierHelpReads > 0, "The actual empty-menu absent mode check must be read") }
                if let inverseFault {
                    #expect(f.routingLateScopeInjected, "The calibrated native state boundary must be reached")
                    #expect(body["state"] as? String == (inverseReached ? "B" : "C"), "Actual inverse refusal: \(sharedToolText(result))")
                    let attempted = try #require(body["write_attempted"] as? Bool)
                    #expect(attempted == inverseReached)
                    #expect(body["after"] == nil)
                    if inverseReached {
                        let verified = try #require(body["verified"] as? Bool)
                        #expect(!verified)
                    }
                    #expect(f.routingDestinationPresses == (inverseReached ? 2 : 1), "No blind retry/compensation after lost ownership")
                    return
                }
                #expect(body["state"] as? String == "A", "Actual inverse response: \(sharedToolText(result))")
                #expect(body["before"] as? [String: String] == ["state": "observed_empty"])
                let verified = try #require(body["verified"] as? Bool)
                #expect(verified)
                let slots = try #require(AXLogicProElements.sendSlotObservations(in: restoredSource, runtime: f.logic().ax))
                #expect(slots.count == 2)
                let restoredBypassed = try #require(slots[1].bypassed)
                #expect(slots[1].levelRaw == 0 && !restoredBypassed)
                #expect(Array(f.selections.dropFirst(initialSelections.count)) == [1, 0, 1, 0])
                return
            }
            if let fault {
                if observeRemoval { #expect(f.routingRemovalPublications == 0 && f.routingRemovedSend == nil) }
                #expect(body["state"] as? String == "B", "Actual uncertain retired-send response: \(sharedToolText(result))")
                let verified = try #require(body["verified"] as? Bool)
                #expect(!verified)
                #expect(body["after"] == nil)
                #expect(f.routingDestinationPresses == 1, "No guessed retry or inverse after a lost correspondence")
                if fault.hasPrefix("deciding_") { #expect(f.routingLateScopeInjected, "The actual deciding control read must reach the fault") }
                #expect(!gate.isHeldByEntitledHolder())
                return
            }
            #expect(body["state"] as? String == "A", "Actual retired-send response: \(sharedToolText(result))")
            if observeRemoval {
                #expect(f.routingRemovalPublications == 1)
                let observed = try #require(f.routingRemovedSend)
                let permittedAtPublication = try #require(f.routingRemovalPermittedAtPublication)
                #expect(permittedAtPublication)
                #expect(!observed.permits(runtime: f.logic()), "Native authority expires with the request's actual operation claim")
                let beforeBypassed = try #require(observed.before.bypassed)
                #expect(observed.checkedDestination == .stereoOutput && observed.before.levelRaw == 0 && !beforeBypassed)
            }
            #expect(body["before"] as? [String: String] == ["kind": "stereo_output"])
            let verified = try #require(body["verified"] as? Bool)
            #expect(verified)
            let reread = try #require(body["reference_reread_required"] as? Bool)
            #expect(reread)
            #expect(Array(f.selections.dropFirst(initialSelections.count)) == [1, 0])
            #expect(body["after"] as? [String: Any] != nil)
            if removing {
                let after = try #require(body["after"] as? [String: Any])
                #expect(after["state"] as? String == "observed_empty")
                let slots = try #require(AXLogicProElements.sendSlotObservations(in: survivingSource ? f.strips[1] : replacement,
                    runtime: f.logic().ax))
                #expect(slots.count == 1 && slots.allSatisfy { $0.state == .observedEmpty })
            }
            #expect(!gate.isHeldByEntitledHolder())
        }
        try await FeatureFlags.withAdr002TargetRefForTests(true) { try await run() }
    }
}
