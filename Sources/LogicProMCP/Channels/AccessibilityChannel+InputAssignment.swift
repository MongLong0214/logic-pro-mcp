@preconcurrency import ApplicationServices
import Foundation

extension AccessibilityChannel {
    // The input read restores the user's selected header, which may be
    // different from the receiver. Reprove the held pair and its inverse.
    static func renewInputWriterSource(_ pair: HeldSelectionAssociation.Pair,
        original: AXMixerStripBinding.Binding, runtime: AXLogicProElements.Runtime,
        sourceDisposition: OriginalHeaderSourceDisposition = .retiredOriginal,
        mixerBefore: HeldSelectionAssociation.MixerViewportGeometry? = nil,
        focusBaseline: HeldSelectionAssociation.OriginalHeaderFocusBaseline? = nil
    ) async -> (source: OriginalHeaderSourceRenewal?, effects: SessionPopulationObservation.UIEffects) {
        await renewSourceThroughOriginalHeader(pair, original: original, runtime: runtime,
            selectedHeaderRequired: false, sourceDisposition: sourceDisposition,
            restoringMixerGeometry: mixerBefore, observingPeerHeaders: [], recoveringRetiredFocusFrom: focusBaseline)
    }

    static func finishVerifiedInput(_ fields: [String: Any], restoring: () -> Bool?) -> ChannelResult {
        var receipt = fields
        if let restored = restoring() {
            receipt["region_selection_restored"] = restored
            if !restored {
                receipt["safe_to_retry"] = false
                receipt["hint"] = "Input checked, but region selection restoration was not verified."
                return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: receipt))
            }
        }
        return .success(HonestContract.encodeStateA(extras: receipt))
    }

    /// Bounded bus-to-bus input replacement on an exact physical-output sink
    /// with no occupied sends. This grants no general partial-graph write,
    /// physical-input, aux creation, or input-format conversion authority.
    static func setInputBusVerified(params: [String: String],
        runtime: AXLogicProElements.Runtime = .production,
        timing: OutputAssignmentTiming? = nil,
        ownedInverse: ChangedInputObservation? = nil,
        ownedCreation: OwnedAuxLifecycle.InputInitializationProof? = nil) async -> ChannelResult {
        let timing = OutputAssignmentTiming.resolving(timing, for: runtime)
        let operation = "mixer.set_input_bus_verified"
        var extras: [String: Any] = ["operation": operation, "write_attempted": false,
            "navigation_attempted": false]
        func refusal(_ error: HonestContract.FailureError, _ hint: String) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: hint, extras: extras))
        }
        func uncertain(_ reason: HonestContract.UncertainReason, _ hint: String) -> ChannelResult {
            Log.info("Input verification uncertain: \(hint)", subsystem: "ax")
            extras["hint"] = hint
            return .success(HonestContract.encodeStateB(reason: reason, extras: extras))
        }
        func recordRead(_ read: CheckedOutputReading, key: String) {
            if let data = read.result.message.data(using: .utf8),
               let receipt = try? JSONSerialization.jsonObject(with: data) {
                extras[key] = receipt
                if let summary = receipt as? [String: Any], summary["state"] as? String != "A" {
                    let effects = summary["ui_effects"] as? [String: Any]
                    let status = ["state", "error", "popup_menu_state", "focus_restoration", "source_custody_after_cleanup"]
                        .map { "\($0)=\(summary[$0].map(String.init(describing:)) ?? "unavailable")" }.joined(separator: ",")
                    Log.info("Input acquisition unavailable: stage=\(key),\(status),restoration=\(effects?["restoration"] as? String ?? "unavailable"),reason=\(effects?["reason"] as? String ?? "none")", subsystem: "ax")
                }
                // The final acquisition may navigate after an earlier writer inverse restored.
                // Merge receipts only; no decoded field supplies source or write authority.
                if key == "after_acquisition",
                   let incoming = (receipt as? [String: Any])?["ui_effects"] as? [String: Any],
                   let navigated = incoming["navigation_performed"] as? Bool, navigated {
                    var effects = extras["ui_effects"] as? [String: Any] ?? [:]
                    effects["navigation_performed"] = true
                    for field in ["attempted", "changed"] {
                        let prior = effects[field] as? [String] ?? []
                        effects[field] = prior + (incoming[field] as? [String] ?? []).filter { !prior.contains($0) }
                    }
                    let earlier = effects["restoration"] as? String
                    if let restoration = incoming["restoration"] as? String,
                       restoration != "restored" || effects["restoration"] == nil { effects["restoration"] = restoration }
                    // The first failure keeps its reason. "Not verified" is none: a failure after it says why itself.
                    let fails = earlier != "not_restored" && incoming["restoration"] as? String == "not_restored"
                    if let reason = incoming["reason"] as? String, fails || effects["reason"] as? String == nil { effects["reason"] = reason }
                    extras["ui_effects"] = effects
                }
            }
        }
        guard params.keys.allSatisfy({ ["destination", "expected_current", "replace_existing", "inverse_id"].contains($0) }),
              params["replace_existing"] == "true",
              let rawDestination = params["destination"], case .bus(let destination)? = OutputAssignment(token: rawDestination),
              let original = AXMixerStripBinding.current, original.currentIndex(runtime: runtime) != nil else {
            return refusal(.invalidParams,
                "A current physical Mixer reference, Bus 1..256 destination and expected_current, and replace_existing:true are required.")
        }
        guard RoutingInverse.permits(params, command: "set_input_bus_verified", owner: original, runtime: runtime.ax) else {
            return refusal(.staleSnapshot, "The input inverse lost its original binding.")
        }
        let expected: InputAssignment
        if let ownedCreation {
            guard ownedInverse == nil, params["expected_current"] == nil,
                  ownedCreation.destination == destination, ownedCreation.permitsBefore(original) else {
                return refusal(.staleTargetReference, "The original creation does not authorize this exact initialization.")
            }
            expected = ownedCreation.before
        } else {
            guard let raw = params["expected_current"], case .bus(let number)? = OutputAssignment(token: raw) else {
                return refusal(.invalidParams, "Ordinary input replacement requires a checked Bus expected_current.")
            }
            expected = .bus(number)
        }
        guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else {
            return refusal(.staleTargetReference, "The operation no longer owns its mutation gate or deadline.")
        }
        extras["destination"] = OutputAssignment.bus(destination).json
        extras["navigation_attempted"] = true
        // This display-only preflight grants no write authority. The one checked
        // output acquisition below must corroborate it on the input's current owner.
        guard let outputLabel = AXLogicProElements.outputSlotDestination(in: original.strip, runtime: runtime.ax),
              let sink = OutputAssignment.observed(slotLabel: outputLabel), sink == .stereoOutput || {
            if case .physical = sink { return true }; return false
        }(), original.currentIndex(runtime: runtime) != nil else {
            return refusal(.routingDependencyUnknown, "Only a checked physical-output sink is supported; no input destination was pressed.")
        }
        if let ownedInverse {
            guard ownedInverse.current.strip.matches(original), ownedInverse.before == .bus(destination),
                  expected == .bus(ownedInverse.after), ownedInverse.creation == nil,
                  ownedInverse.sink == sink, ownedInverse.permits() else {
                return refusal(.staleTargetReference, "The original changed input no longer authorizes this inverse.")
            }
        }
        // The checked input read itself opens a popup and may temporarily
        // select its strip. A stop there must not start the sink or writer menu.
        let direct = ownedCreation == nil && ownedInverse == nil
        if direct {
            guard OperationTraceContext.canPrepareMenu else {
                return refusal(OperationTraceContext.menuChoiceError, "Stopped before checking the input.")
            }
            OperationTraceContext.current?.reserveMenuCleanup?()
        }
        let standalone = direct && OperationTraceContext.current?.menuRoute == operation
            && InputBusSagaAdapter.sourceRenewalObserver == nil
        let regions = standalone
            ? InspectionRegionSelection(runtime: runtime, strict: true) : nil
        func restoreInputSelection() -> Bool? {
            guard let regions, regions.before.scopeComplete,
                  regions.before.regions.contains(where: { $0.selected }) else { return nil }
            return OperationTraceContext.$dismissingOwnedMenu.withValue(true) {
                guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                      let pid = runtime.logicProPID(), runtime.focusedApplicationPID() == pid,
                      let windows = runtime.onScreenWindowList(),
                      LogicOnScreenWindows.popupMenuCount(windows, logicPID: pid) == 0,
                      checkedOutputPopupMenus(in: original.mixer, runtime: runtime.ax)?.isEmpty == true,
                      !AXLogicProElements.dialogPresenceReason(runtime: runtime).isBlocked,
                      runtime.modifiersDown().isEmpty else { return false }
                var effects = SessionPopulationObservation.UIEffects(navigationPerformed: true)
                return regions.restore(runtime: runtime, effects: &effects)
            }
        }
        // Even a read that rejects expected_current can clear the Arrange
        // selection while borrowing the Mixer. Finish the loan after popup
        // cleanup and before encoding any pre-press refusal.
        func refuseAfterRead(_ error: HonestContract.FailureError, _ hint: String) -> ChannelResult {
            if let restored = restoreInputSelection() {
                extras["region_selection_restored"] = restored
                if !restored { extras["safe_to_retry"] = false }
            }
            return refusal(error, hint)
        }
        func interruptedInput() -> ChannelResult? {
            guard direct, !OperationTraceContext.canPrepareMenu else { return nil }
            return refuseAfterRead(OperationTraceContext.menuChoiceError, "Stopped before selecting the input.")
        }
        let presentation = mixerBeforeWrite(on: original, pair: AXMixerStripBinding.outputAssociation, runtime: runtime)
        let mixerBefore = presentation?.geometry
        let before: CheckedOutputReading
        if let ownedCreation {
            guard let checked = ownedCreation.retainedCheckedRead() else {
                return refuseAfterRead(.staleTargetReference, "The actual created input observation is no longer current.")
            }
            before = checked; recordRead(before, key: "retained_created_input_acquisition")
        } else if let ownedInverse {
            guard let checked = ownedInverse.retainedCheckedRead() else {
                return refuseAfterRead(.staleTargetReference, "The independently checked changed input is no longer current.")
            }
            before = checked
            recordRead(before, key: "retained_before_acquisition")
        } else {
            #if FAULT_TEST_SEAM
            OperationTraceContext.traceMenuProbe("input_read")
            #endif
            before = await OperationTraceContext.$checkingInputBeforeWrite.withValue(true) {
                await getInputBusObservation(runtime: runtime, timing: timing,
                    requiringOriginalInputControl: InputBusSagaAdapter.requiredInputControl,
                    observingPeerHeaders: standalone ? [] : nil, readingOriginalScope: InputBusSagaAdapter.heldWriteFocus)
            }
            recordRead(before, key: "before_acquisition")
        }
        let observed = before.inputAssignment ?? before.assignment.flatMap { value -> InputAssignment? in
            if case .bus(let number) = value { return .bus(number) }; return nil
        }
        if let bus = observed?.busOutputAssignment { extras["before"] = bus.json }
        if let stopped = interruptedInput() { return stopped }
        guard let observed, ownedCreation != nil || observed.busOutputAssignment != nil else {
            return refuseAfterRead(.readbackUnavailable, "The current input did not have agreeing checked-bus evidence; no destination was pressed.")
        }
        if observed.busOutputAssignment == nil {
            extras["creation_owned_initialization"] = true
            extras["initial_input"] = String(describing: observed)
        }
        guard observed == expected else {
            return refuseAfterRead(.staleSnapshot, "expected_current does not match the checked input; no destination was pressed.")
        }
        let owner = before.inputRenewal?.pair.strip ?? original
        let formats = RouteFormats(owner.strip, receivers: [], runtime: runtime.ax)
        formats.report(&extras)
        let pair = before.inputRenewal?.pair ?? AXMixerStripBinding.outputAssociation
        // An inverse uses the already-owned retained read, not a new acquisition.
        // Its historical renewal has already been consumed by the name owner.
        if ownedInverse == nil, let source = before.inputRenewal, let observer = InputBusSagaAdapter.sourceRenewalObserver,
           !(await observer(source)) {
            return refuseAfterRead(.staleTargetReference, "Owned name continuity ended during input acquisition; no destination was pressed.")
        }
        if before.inputRenewal != nil {
            extras["reference_reread_required"] = true
            extras["source_renewal"] = before.inputRenewal?.pair.source
        }
        guard let checkedInput = before.inputSlot, checkedInput.owner.matches(owner),
              let population = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: owner.mixer, runtime: runtime.ax) else {
            return refuseAfterRead(.staleTargetReference, "The checked input has no current physical source/control binding.")
        }
        extras["strip_count_before"] = population.strips.count
        let inverseProtection: ChangedInputObservation?
        if let ownedInverse {
            guard ownedInverse.current.strip.matches(owner), ownedInverse.control.matches(checkedInput),
                  ownedInverse.sink == sink, ownedInverse.permits() else {
                return refuseAfterRead(.staleTargetReference, "The original changed input control is no longer current.")
            }
            inverseProtection = ownedInverse
        } else { inverseProtection = nil }
        let beforeScope = before.inputRenewal?.observation ?? InputBusSagaAdapter.heldWriteFocus
        func checkedSink(_ source: AXMixerStripBinding.Binding, scope: HeldSelectionAssociation?) async -> CheckedOutputReading {
            await AXMixerStripBinding.$current.withValue(source) {
                await getOutputObservation(runtime: runtime, timing: timing, readingOriginalScope: scope)
            }
        }
        if let stopped = interruptedInput() { return stopped }
        #if FAULT_TEST_SEAM
        OperationTraceContext.traceMenuProbe("sink_read")
        #endif
        let renewedOutput = await OperationTraceContext.$checkingInputBeforeWrite.withValue(direct) {
            await checkedSink(owner, scope: beforeScope)
        }
        recordRead(renewedOutput, key: "output_acquisition")
        recordRead(renewedOutput, key: "output_before_write")
        if let stopped = interruptedInput() { return stopped }
        guard renewedOutput.assignment == sink else {
            return refuseAfterRead(.routingDependencyUnknown, "The current receiver's checked physical output changed during input acquisition.")
        }
        // The intervening output popup can redraw the input as well.
        guard let returned = routingControlAfterMenu(ownerCurrent: {
            owner.currentIndex(runtime: runtime) != nil
        }, resolve: {
            let slot = AXLogicProElements.inputSlotRead(in: owner.strip, runtime: runtime.ax)
            guard case .source(let label) = slot.reading,
                  label.utf8.elementsEqual(checkedInput.source.utf8) else { return nil }
            return slot.control
        }, endpointMatches: { control in
            AXHelpers.getDescription(control, runtime: runtime.ax)?.utf8.elementsEqual(checkedInput.source.utf8) == true
        }) else {
            return refuseAfterRead(.staleTargetReference, "The checked input changed during output inspection.")
        }
        let heldInput = AXMixerInputSlotBinding(owner: owner, control: returned, source: checkedInput.source)
        @Sendable func sinkStillCurrent(_ source: AXMixerStripBinding.Binding) -> Bool {
            guard let label = AXLogicProElements.outputSlotDestination(in: source.strip, runtime: runtime.ax),
                  OutputAssignment.observed(slotLabel: label) == sink,
                  let sends = AXLogicProElements.sendSlotObservations(in: source.strip, runtime: runtime.ax),
                  sends.allSatisfy({ $0.state == .observedEmpty }) else { return false }
            return true
        }
        @Sendable func inverseStillCurrent(ownedPopup: AXUIElement?) -> Bool {
            guard let inverseProtection else { return true }
            guard inverseProtection.current.strip.matches(owner), inverseProtection.control.matches(heldInput),
                  inverseProtection.sink == sink,
                  inverseProtection.renewal.map({ $0.permits(runtime: runtime, ownedPopup: ownedPopup) }) ?? true,
                  let census = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: owner.mixer, runtime: runtime.ax)?.strips,
                  census.count == inverseProtection.population.count,
                  zip(census, inverseProtection.population).allSatisfy({ CFEqual($0, $1) }),
                  sinkStillCurrent(owner) else { return false }
            let input = AXLogicProElements.inputSlotRead(in: owner.strip, runtime: runtime.ax)
            guard case .source(let label) = input.reading, let control = input.control else { return false }
            return inverseProtection.control.matches(.init(owner: owner, control: control, source: label))
        }
        @Sendable func ownerStillCurrent(ownedPopup: AXUIElement? = nil) -> Bool {
            let currentInput = AXLogicProElements.inputSlotRead(in: owner.strip, runtime: runtime.ax)
            guard case .source(let label) = currentInput.reading, let control = currentInput.control,
                  heldInput.matches(.init(owner: owner, control: control, source: label)) else {
                Log.info("Input writer custody refused: input control/source", subsystem: "ax"); return false
            }
            guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  before.inputRenewal.map({ $0.permits(runtime: runtime, ownedPopup: ownedPopup) }) != false else {
                Log.info("Input writer custody refused: original association/gate", subsystem: "ax"); return false
            }
            guard inverseStillCurrent(ownedPopup: ownedPopup) else { return false }
            if let permission = InputBusSagaAdapter.writePermission {
                guard let pair, pair.strip.matches(owner),
                      permission(pair, before.inputRenewal, heldInput, ownedPopup) else { return false }
            }
            guard
                  sinkStillCurrent(owner),
                  AXLogicProElements.readControlBarCheckboxValue(matching: AXLocalePolicy.transportPlayControl, runtime: runtime) == false,
                  AXLogicProElements.readControlBarCheckboxValue(matching: AXLocalePolicy.transportRecordControl, runtime: runtime) == false,
                  !AXLogicProElements.dialogPresenceReason(runtime: runtime).isBlocked,
                  let pid = runtime.logicProPID(), runtime.focusedApplicationPID() == pid,
                  let app = AXLogicProElements.appRoot(runtime: runtime),
                  AXHelpers.getAttribute(app, kAXFrontmostAttribute as String, runtime: runtime.ax) as Bool? == true,
                  let main: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute as String, runtime: runtime.ax),
                  CFEqual(main, owner.window),
                  routingFocusedWindowMatches(AXHelpers.getAttributeResult(app, kAXFocusedWindowAttribute as String, runtime: runtime.ax),
                      window: owner.window, ownedPopup: ownedPopup, mixer: owner.mixer, runtime: runtime.ax),
                  owner.currentIndex(runtime: runtime) != nil,
                  case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime), CFEqual(window, owner.window),
                  case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(owner.window, runtime: runtime),
                  document.utf8.elementsEqual(owner.document.utf8),
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else {
                Log.info("Input writer custody refused: sink/transport/window/document", subsystem: "ax"); return false
            }
            return true
        }
        guard ownerStillCurrent() else {
            return refuseAfterRead(.routingDependencyUnknown, "The source must remain a stopped physical-output sink with every send observed empty.")
        }
        if observed == .bus(destination) {
            let deciding = await AXMixerStripBinding.$current.withValue(owner) {
                await getInputBusObservation(runtime: runtime, timing: timing,
                    requiringOriginalInputControl: heldInput, observingPeerHeaders: [], readingOriginalScope: beforeScope)
            }
            guard deciding.assignment == .bus(destination), let current = deciding.inputSlot,
                  current.owner.matches(owner), sinkStillCurrent(owner), owner.currentIndex(runtime: runtime) != nil else {
                return refuseAfterRead(.staleSnapshot, "The deciding input menu did not confirm the requested bus.")
            }
            extras["after"] = OutputAssignment.bus(destination).json; extras["changed"] = false
            extras["verify_source"] = "ax_input_menu_checkmark"
            return finishVerifiedInput(extras, restoring: restoreInputSelection)
        }
        // The checked read may already have replaced the strip that will receive the write.
        let writerFocus = before.inputRenewal?.focusedOriginalHeaderBaseline(runtime: runtime) ?? presentation?.focus
        guard let pid = runtime.logicProPID(), let windows = runtime.onScreenWindowList(),
              LogicOnScreenWindows.popupMenuCount(windows, logicPID: pid) == 0,
              checkedOutputPopupMenus(in: owner.mixer, runtime: runtime.ax)?.isEmpty == true,
              let app = AXLogicProElements.appRoot(runtime: runtime),
              let originalFocus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: runtime.ax),
              before.inputRenewal.map({ $0.permits(runtime: runtime) })
                ?? (readLogicKeyboardFocus(of: originalFocus, runtime: runtime) == .notTextEditing
                    || InputBusSagaAdapter.writePermission != nil),
              // The canonical context's exact held passive-focus proof is
              // renewed by ownerStillCurrent; default scalar focus is unchanged.
              ownerStillCurrent() else { return refuseAfterRead(.staleTargetReference, "Original input custody changed before its popup opened.") }
        if let stopped = interruptedInput() { return stopped }
        #if FAULT_TEST_SEAM
        OperationTraceContext.traceMenuProbe("input_popup")
        #endif
        let press = AXHelpers.pressOpeningMenu(heldInput.control, runtime: runtime.ax)
        let pressSucceeded: Bool
        if case .success = press { pressSucceeded = true } else { pressSucceeded = false }
        extras["popup_press_succeeded"] = pressSucceeded
        let deadline = Date().addingTimeInterval(Double(timing.popupOpenTimeoutMs) / 1_000)
        var menus: [AXUIElement]?
        repeat {
            menus = checkedOutputPopupMenus(in: owner.mixer, runtime: runtime.ax)
            if menus == nil || !(menus?.isEmpty ?? true) || !ownerStillCurrent() { break }
            if timing.pollIntervalMs > 0 { try? await Task.sleep(for: .milliseconds(timing.pollIntervalMs)) }
        } while !Task.isCancelled && Date() < deadline
        guard let menus, menus.count == 1, let root = menus.first else {
            extras["popup_menu_state"] = menus?.isEmpty == true ? "not_observed" : "unknown"
            return refuseAfterRead(.readbackUnavailable, "The original input did not expose one owned popup; no destination was pressed.")
        }
        @Sendable func popupOwned() -> Bool {
            guard let current = checkedOutputPopupMenus(in: owner.mixer, runtime: runtime.ax),
                  current.count == 1, CFEqual(current[0], root),
                  runtime.logicProPID() == pid, runtime.focusedApplicationPID() == pid else { return false }
            // Stable sources have no renewal object. They still need the same
            // exact popup focus boundary: unchanged non-editor focus, or this
            // root's actual reciprocal search field, never a foreign editor.
            guard let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: runtime.ax) else { return false }
            if CFEqual(focus, originalFocus) {
                guard before.inputRenewal.map({ $0.permits(runtime: runtime, ownedPopup: root) })
                    ?? (readLogicKeyboardFocus(of: focus, runtime: runtime) == .notTextEditing
                        || InputBusSagaAdapter.writePermission != nil) else { return false }
            } else {
                guard AXHelpers.getRole(focus, runtime: runtime.ax) == kAXTextFieldRole as String,
                      case .success(let rows) = AXHelpers.childrenResult(root, runtime: runtime.ax),
                      let parent: AXUIElement = AXHelpers.getAttribute(focus, kAXParentAttribute as String, runtime: runtime.ax) else { return false }
                if CFEqual(parent, root) {
                    guard rows.filter({ CFEqual($0, focus) }).count == 1 else { return false }
                } else {
                    guard rows.filter({ CFEqual($0, parent) }).count == 1,
                          let role = AXHelpers.getRole(parent, runtime: runtime.ax),
                          role == kAXGroupRole as String || role == "AXMenuItem",
                          let parentRoot: AXUIElement = AXHelpers.getAttribute(parent, kAXParentAttribute as String, runtime: runtime.ax),
                          CFEqual(parentRoot, root),
                          case .success(let children) = AXHelpers.childrenResult(parent, runtime: runtime.ax),
                          children.filter({ CFEqual($0, focus) }).count == 1 else { return false }
                }
            }
            guard let finalFocus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: runtime.ax),
                  CFEqual(finalFocus, focus) else { return false }
            return ownerStillCurrent(ownedPopup: root)
        }
        func closeOwnedPopup(waitForSelfClose: Bool) async -> [String: Any] {
            let result = await closeOutputPopup(runtime: runtime, timing: timing,
                waitForSelfClose: waitForSelfClose, cleaner: { runtime in
                    // The generic popup cleaner can traverse unrelated menus.
                    // This inverse acts only on the exact held root, with renewed
                    // source/document custody after its deciding capability read.
                    guard popupOwned(),
                          case .success(let actions) = AXHelpers.getActionNamesResult(root, runtime: runtime.ax),
                          actions.contains(kAXCancelAction as String), popupOwned() else {
                        return .couldNotDismiss(initialPopupCount: 1, remainingPopupCount: 1)
                    }
                    _ = AXHelpers.performActionResult(root, kAXCancelAction as String, runtime: runtime.ax)
                    guard checkedOutputPopupMenus(in: owner.mixer, runtime: runtime.ax)?.isEmpty == true,
                          let windows = runtime.onScreenWindowList(),
                          LogicOnScreenWindows.popupMenuCount(windows, logicPID: pid) == 0 else {
                        return .couldNotDismiss(initialPopupCount: 1, remainingPopupCount: 1)
                    }
                    return .dismissed
                }, permittingCleanup: popupOwned)
            // AXCancel can retire the root before its WindowServer window.
            // Observe only. Never press a second time or follow a new root.
            if !waitForSelfClose, result["popup_menu_state"] as? String == "could_not_be_dismissed" {
                let end = Date().addingTimeInterval(Double(timing.popupCloseTimeoutMs) / 1_000)
                repeat {
                    guard runtime.logicProPID() == pid, runtime.focusedApplicationPID() == pid,
                          let menus = checkedOutputPopupMenus(in: owner.mixer, runtime: runtime.ax),
                          menus.isEmpty || (menus.count == 1 && CFEqual(menus[0], root)),
                          let windows = runtime.onScreenWindowList() else { break }
                    if menus.isEmpty, LogicOnScreenWindows.popupMenuCount(windows, logicPID: pid) == 0 {
                        return ["popup_menu_state": "closed"]
                    }
                    guard timing.pollIntervalMs > 0, Date() < end else { break }
                    try? await Task.sleep(for: .milliseconds(timing.pollIntervalMs))
                } while Date() < end
            }
            // The choice makes Logic draw the strips again, and one read of the Mixer's children can fail meanwhile
            // (13.0.1, 12-29: 1 of 2 changes of an input). A failed read says nothing about the menu, so it is taken
            // again within the same limit. Only the held menu may still be there; nothing is pressed.
            let end = Date().addingTimeInterval(waitForSelfClose ? Double(timing.popupCloseTimeoutMs) / 1_000 : 0)
            var rereads = 0
            while true {
                let menus = checkedOutputPopupMenus(in: owner.mixer, runtime: runtime.ax)
                if menus?.isEmpty == true, let windows = runtime.onScreenWindowList(),
                   LogicOnScreenWindows.popupMenuCount(windows, logicPID: pid) == 0 {
                    return rereads > 0 ? ["popup_menu_state": "closed"] : result
                }
                guard menus?.allSatisfy({ CFEqual($0, root) }) ?? true, !Task.isCancelled,
                      Date() < end || (waitForSelfClose && rereads < 3) else { break }
                rereads += 1
                if timing.pollIntervalMs > 0 { try? await Task.sleep(for: .milliseconds(timing.pollIntervalMs)) }
            }
            return ["popup_menu_state": popupOwned() ? "not_restored" : "custody_lost"]
        }
        func refuseAndClose(_ error: HonestContract.FailureError, _ hint: String) async -> ChannelResult {
            // The request deadline cannot revoke the exact-root dismissal.
            // Keep all of the source, document, focus and gate checks.
            let cleanup = await OperationTraceContext.$dismissingOwnedMenu.withValue(true) {
                await closeOwnedPopup(waitForSelfClose: false)
            }
            extras.merge(cleanup) { _, new in new }
            if let stopped = interruptedInput() { return stopped }
            return refuseAfterRead(error, hint)
        }
        if direct && !OperationTraceContext.canPrepareMenu {
            return await refuseAndClose(OperationTraceContext.menuChoiceError, "Stopped with the input menu open.")
        }
        // AXPress can report failure after Logic actually opens the menu. The
        // observed owned root and agreeing checked values, not its ACK, decide.
        guard popupOwned(), currentInputMenuAssignment(in: root, runtime: runtime.ax) == expected,
              popupOwned(), currentInputMenuAssignment(in: root, runtime: runtime.ax) == expected else {
            return await refuseAndClose(.staleSnapshot, "Checked current input changed with the popup open; nothing was selected.")
        }
        #if FAULT_TEST_SEAM
        OperationTraceContext.traceMenuProbe("input_destination")
        #endif
        let choice = outputMenuChoice(for: .bus(destination), in: root, runtime: runtime.ax, requiring: .input)
        guard case .item(let item, let path) = choice else {
            extras["destination_choice_failure"] = choice.failureLabel
            return await refuseAndClose(.elementNotFound, "No uniquely offered input bus was observed; nothing was selected.")
        }
        guard AXHelpers.getAttribute(item, kAXEnabledAttribute as String, runtime: runtime.ax) as Bool? == true,
              case .success(let actions) = AXHelpers.getActionNamesResult(item, runtime: runtime.ax),
              actions.contains(kAXPressAction as String), popupOwned(),
              case .item(let finalItem, let finalPath) = outputMenuChoice(for: .bus(destination),
                  in: root, runtime: runtime.ax, requiring: .input),
              CFEqual(finalItem, item), finalPath == path, popupOwned(),
              ownedCreation.map({ $0.permitsBefore(owner, popup: root) }) ?? true,
              currentInputMenuAssignment(in: root, runtime: runtime.ax) == expected,
              AXHelpers.getAttribute(finalItem, kAXEnabledAttribute as String, runtime: runtime.ax) as Bool? == true,
              popupOwned() else {
            return await refuseAndClose(.staleTargetReference, "Original source/menu action custody changed; nothing was selected.")
        }
        guard formats.matches(owner.strip, runtime: runtime.ax, extras: &extras), popupOwned() else {
            return await refuseAndClose(.staleSnapshot, "The input channel format or popup changed.")
        }
        guard OperationTraceContext.admitMenuChoice() else {
            return await refuseAndClose(OperationTraceContext.menuChoiceError, "Stopped before selecting the input.")
        }
        extras["write_attempted"] = true; extras["menu_path"] = path
        _ = AXHelpers.performActionResult(item, kAXPressAction as String, runtime: runtime.ax)
        #if FAULT_TEST_SEAM
        OperationTraceContext.traceMenuProbe("input_close")
        #endif
        let cleanup = await closeOwnedPopup(waitForSelfClose: true)
        extras.merge(cleanup) { _, new in new }
        guard cleanup["popup_menu_state"] as? String == "closed" || cleanup["popup_menu_state"] as? String == "dismissed" else {
            return uncertain(.readbackUnavailable, "The input was pressed but its popup did not close under original custody; stop dependent writes.")
        }
        var afterOwner = owner
        var afterPair = pair
        var writerRenewal: OriginalHeaderSourceRenewal?
        if owner.currentIndex(runtime: runtime) == nil {
            guard let pair, pair.strip.matches(owner) else {
                return uncertain(.readbackUnavailable, "The physical source retired without an original held header pair; reread before any inverse.")
            }
            let renewal: (source: OriginalHeaderSourceRenewal?, effects: SessionPopulationObservation.UIEffects)
            let retiredFocus = writerFocus.flatMap {
                CFEqual($0.focus, owner.strip) && CFEqual(originalFocus, owner.strip) ? $0.stillFocused(runtime: runtime) : nil
            }
            if standalone {
                renewal = await renewInputWriterSource(pair, original: owner, runtime: runtime,
                    mixerBefore: mixerBefore, focusBaseline: retiredFocus)
            } else {
                renewal = await renewSourceThroughOriginalHeader(pair, original: owner, runtime: runtime,
                    restoringMixerGeometry: mixerBefore, observingPeerHeaders: [], recoveringRetiredFocusFrom: retiredFocus)
            }
            extras["ui_effects"] = uiEffects(of: renewal.effects, mixerBefore: mixerBefore)
            guard let source = renewal.source, source.permits(runtime: runtime) else {
                return uncertain(.readbackUnavailable, "The source retired and no verified original-header renewal survived; stop dependent writes.")
            }
            afterOwner = source.pair.strip; afterPair = source.pair
            writerRenewal = source
            if let observer = InputBusSagaAdapter.sourceRenewalObserver, !(await observer(source)) {
                return uncertain(.readbackUnavailable, "Owned name continuity ended after input actuation; stop dependent writes.")
            }
            extras["source_renewal"] = source.pair.source
            extras["reference_reread_required"] = true
        }
        // Finish output popup acquisition before the input's final original-header
        // witness: another popup can invalidate that request-local relationship.
        // The final same-owner output/send/control checks below still bookend it.
        #if FAULT_TEST_SEAM
        OperationTraceContext.traceMenuProbe("sink_after")
        #endif
        let afterScope = writerRenewal?.observation ?? beforeScope
        let finalOutput = await checkedSink(afterOwner, scope: afterScope)
        recordRead(finalOutput, key: "output_after_write")
        let after = await AXMixerStripBinding.$current.withValue(afterOwner) {
            await AXMixerStripBinding.$outputAssociation.withValue(afterPair) {
                await getInputBusObservation(runtime: runtime, timing: timing, observingPeerHeaders: standalone ? [] : nil,
                    readingOriginalScope: afterScope)
            }
        }
        #if FAULT_TEST_SEAM
        OperationTraceContext.traceMenuProbe("input_after")
        #endif
        recordRead(after, key: "after_acquisition")
        let finalOwner = after.inputRenewal?.pair.strip ?? afterOwner
        if let source = after.inputRenewal, let observer = InputBusSagaAdapter.sourceRenewalObserver,
           !(await observer(source)) {
            return uncertain(.readbackUnavailable, "Owned name continuity ended during final input acquisition; stop dependent writes.")
        }
        if after.inputRenewal != nil {
            extras["reference_reread_required"] = true
            extras["source_renewal"] = after.inputRenewal?.pair.source
        }
        guard let finalPopulation = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: finalOwner.mixer, runtime: runtime.ax) else {
            return uncertain(.readbackUnavailable, "Final population could not be independently read; stop dependent writes.")
        }
        extras["strip_count_after"] = finalPopulation.strips.count
        guard finalPopulation.strips.count == population.strips.count else {
            return refusal(.unexpectedSideEffect, "Input selection changed the strip population; no cleanup or inverse was attempted.")
        }
        guard case .bus(let actual)? = after.assignment, let finalSlot = after.inputSlot,
              finalSlot.owner.matches(finalOwner) else {
            return uncertain(.readbackUnavailable, "The same receiver's committed input did not have checked after-evidence; stop dependent writes.")
        }
        guard sinkStillCurrent(finalOwner), finalOutput.assignment == sink else {
            return uncertain(.readbackUnavailable, "The receiver's physical output or observed-empty sends changed after checked input readback; stop dependent writes.")
        }
        guard (after.inputRenewal ?? writerRenewal ?? before.inputRenewal).map({ $0.permits(runtime: runtime) }) != false else {
            return uncertain(.readbackUnavailable, "Original-header renewal custody ended after checked input readback; stop dependent writes.")
        }
        guard finalOwner.currentIndex(runtime: runtime) != nil else {
            return uncertain(.readbackUnavailable, "The checked receiver retired after final output readback; stop dependent writes.")
        }
        let finalInput = AXLogicProElements.inputSlotRead(in: finalOwner.strip, runtime: runtime.ax)
        guard case .source(let finalLabel) = finalInput.reading, let finalControl = finalInput.control,
              finalSlot.matches(.init(owner: finalOwner, control: finalControl, source: finalLabel)),
              (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
              checkedOutputPopupMenus(in: finalOwner.mixer, runtime: runtime.ax)?.isEmpty == true,
              let finalPID = runtime.logicProPID(), runtime.focusedApplicationPID() == finalPID,
              let finalWindows = runtime.onScreenWindowList(),
              LogicOnScreenWindows.popupMenuCount(finalWindows, logicPID: finalPID) == 0,
              (after.inputRenewal ?? writerRenewal ?? before.inputRenewal).map({ $0.permits(runtime: runtime) }) != false,
              AXLogicProElements.readControlBarCheckboxValue(matching: AXLocalePolicy.transportPlayControl, runtime: runtime) == false,
              AXLogicProElements.readControlBarCheckboxValue(matching: AXLocalePolicy.transportRecordControl, runtime: runtime) == false,
              !AXLogicProElements.dialogPresenceReason(runtime: runtime).isBlocked,
              let finalApp = AXLogicProElements.appRoot(runtime: runtime),
              AXHelpers.getAttribute(finalApp, kAXFrontmostAttribute as String, runtime: runtime.ax) as Bool? == true,
              let main: AXUIElement = AXHelpers.getAttribute(finalApp, kAXMainWindowAttribute as String, runtime: runtime.ax),
              let focused: AXUIElement = AXHelpers.getAttribute(finalApp, kAXFocusedWindowAttribute as String, runtime: runtime.ax),
              CFEqual(main, finalOwner.window), CFEqual(focused, finalOwner.window),
              finalOwner.currentIndex(runtime: runtime) != nil,
              case .success(.some(let finalDocument)) = AXLogicProElements.projectPickerDocumentRead(finalOwner.window, runtime: runtime),
              finalDocument.utf8.elementsEqual(finalOwner.document.utf8),
              (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else {
            extras["popup_menu_state"] = "unknown"
            return uncertain(.readbackUnavailable, "Final control or popup custody changed after checked readback; stop dependent writes.")
        }
        extras["popup_menu_state"] = "closed"
        extras["after"] = OutputAssignment.bus(actual).json
        extras["changed"] = InputAssignment.bus(actual) != observed
        guard formats.matches(finalOwner.strip, runtime: runtime.ax, extras: &extras) else {
            return uncertain(.readbackUnavailable, "The input channel format changed. Stop dependent writes.")
        }
        extras["verify_source"] = "ax_input_menu_checkmark"
        guard actual == destination else {
            return uncertain(.readbackMismatch, "The committed checked input differs from the request; no inverse was attempted.")
        }
        guard recordInputEffect(original: AXMixerStripBinding.outputAssociation, current: after.inputRenewal?.pair ?? afterPair,
            renewal: after.inputRenewal ?? writerRenewal ?? before.inputRenewal,
            control: finalSlot, population: finalPopulation.strips, sink: sink,
            before: observed, after: actual, checkedAfter: after, runtime: runtime, creation: ownedCreation) else {
            return uncertain(.readbackUnavailable, "The input changed but native effect custody could not be retained; stop dependent writes.")
        }
        if let old = observed.busOutputAssignment {
            extras["inverse"] = RoutingInverse(command: "set_input_bus_verified", owner: finalOwner,
                before: old, after: .bus(actual), control: finalControl, runtime: runtime.ax).issue()
        }
        return finishVerifiedInput(extras, restoring: restoreInputSelection)
    }
}
