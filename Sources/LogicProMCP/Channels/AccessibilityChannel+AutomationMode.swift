import AppKit
import ApplicationServices
import Foundation

enum AutomationRefusal {
    static func result(_ stop: OperationTraceContext.AutomationStop, fields: [String: Any]) -> ChannelResult {
        var facts = fields
        for key in ["state", "success", "verified", "error", "reason", "hint"] { facts.removeValue(forKey: key) }
        facts["operation"] = "track.set_automation"
        facts["write_attempted"] = false
        facts["automation_write_attempted"] = false
        facts["mode_before"] = facts["mode_before"] ?? NSNull()
        facts["observed_mode"] = facts["observed_mode"] ?? NSNull()
        facts["menu_closed"] = facts["menu_closed"] ?? true
        if stop == .deadline { facts["effect_unknown"] = false }
        let unchanged = (facts["mode_before"] as? String).map { $0 == (facts["observed_mode"] as? String) } == true
        let error: HonestContract.FailureError = switch stop {
        case .cancelled: .cancelled
        case .gateLost: .mutationGateNotOwned
        case .deadline: .operationTimeout
        }
        let reason: String = switch stop {
        case .cancelled: "Cancelled before the automation mode press."
        case .gateLost: "Mutation gate ownership was lost before the automation mode press."
        case .deadline: "The deadline expired before the automation mode press."
        }
        return .error(HonestContract.encodeStateC(error: error,
            hint: reason + (unchanged ? " The mode is unchanged." : ""), extras: facts))
    }
}

/// `track.set_automation`: the automation menu of the track's own Mixer strip.
///
/// The strip carries a group described "Read, automation enabled" with a list button. Pressing it opens the mode
/// menu under a pop-up button that Logic adds to the Mixer for as long as the menu is open (measured on 13.0). It
/// needs no focus and no control surface, and the group says afterwards which mode is on. The track header shows the
/// same group only while automation is shown. Choosing Write brings Logic's own warning (#1077).
///
/// Logic renews the group's text only when it draws the group. Above the Mixer's upper edge, or scrolled to the side,
/// the text stays at the old mode while the menu marks the new one (#2076, measured on 13.0.1). There the mark is read.
///
/// The checkbox beside the list button switches the track's automation off. The text then still names the mode, the menu
/// marks none, and choosing any mode in the menu, the same one too, switches it on again (#2048, measured on 13.0.1).
/// The checkbox itself is never pressed: beside Write's warning that ends Logic (LB-261).
extension AccessibilityChannel {
    private static let automationModes: [(mode: AutomationMode, label: AXLocalePolicy.LabelSet)] = [
        (.read, AXLocalePolicy.automationModeRead), (.touch, AXLocalePolicy.automationModeTouch),
        (.latch, AXLocalePolicy.automationModeLatch), (.write, AXLocalePolicy.automationModeWrite),
        (.trim, AXLocalePolicy.automationModeTrim), (.off, AXLocalePolicy.automationModeOff),
    ]

    /// The mode a strip's automation group names; nil when it names none or more than one.
    static func automationMode(named text: String?) -> AutomationMode? {
        let parts = (text ?? "").components(separatedBy: CharacterSet(charactersIn: ",，、"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let found = automationModes.filter { entry in parts.contains { entry.label.containsNormalized($0) } }
        return found.count == 1 ? found[0].mode : nil
    }

    /// Whether Logic draws all of `control` in the Mixer. The Mixer area's frame is its visible part, not its content.
    static func isDrawn(_ control: AXUIElement, in mixer: AXUIElement, runtime ax: AXHelpers.Runtime) -> Bool {
        func frame(_ element: AXUIElement) -> CGRect? {
            guard let point = AXHelpers.getPosition(element, runtime: ax), let size = AXHelpers.getSize(element, runtime: ax),
                  size.width > 0, size.height > 0 else { return nil }
            return CGRect(origin: point, size: size)
        }
        guard let view = frame(mixer), let shown = frame(control) else { return false }
        return view.contains(shown)
    }

    /// What an open automation menu marks: nothing at all while the track's automation is switched off.
    private enum Mark: Equatable { case mode(AutomationMode), off }

    /// Whether a strip's automation group is switched on; nil when its one checkbox does not say.
    static func isAutomationOn(_ group: AXUIElement, runtime ax: AXHelpers.Runtime) -> Bool? {
        let boxes = AXHelpers.getChildren(group, runtime: ax).filter { AXHelpers.getRole($0, runtime: ax) == (kAXCheckBoxRole as String) }
        guard boxes.count == 1 else { return nil }
        return (AXHelpers.getValue(boxes[0], runtime: ax) as? NSNumber)?.boolValue
    }

    /// The mode an open automation menu marks. Trim and Relative are switches below the modes, and a mode with one of
    /// them on is no plain mode. In Read they have no effect, and the switch for MIDI regions can be marked as well.
    private static func marked(in menu: AXUIElement, runtime ax: AXHelpers.Runtime) -> Mark? {
        var marked: [AXUIElement] = []
        for item in AXHelpers.getChildren(menu, runtime: ax) {
            let read: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                item, kAXMenuItemMarkCharAttribute as String, runtime: ax)
            switch read {
            case .success(let mark): if mark?.isEmpty == false { marked.append(item) }
            case .failure(let error): guard error.isDefinitiveAbsence else { return nil }
            }
        }
        if marked.isEmpty { return .off }
        let modes = marked.compactMap { automationMode(named: AXHelpers.getTitle($0, runtime: ax)) }.filter { $0 != .trim }
        guard modes.count == 1, modes[0] == .read || marked.count == 1 else { return nil }
        return .mode(modes[0])
    }

    /// Whether the strip is in Read, by its text or, out of view, by the menu's mark. Changes no mode.
    static func isInReadMode(track: Int, runtime: AXLogicProElements.Runtime) async -> Bool {
        let result = await setAutomationMode(params: ["index": String(track), "mode": AutomationMode.read.rawValue],
                                             runtime: runtime, observing: true)
        return channelResultIsVerified(result)
    }

    /// `observing` ends where the mode is known: it answers State A in the asked mode and refuses in another.
    static func setAutomationMode(
        params: [String: String], runtime: AXLogicProElements.Runtime, observing: Bool = false,
        escape: ((pid_t) -> Void)? = nil,
        wait: (Double, () -> Bool) -> Bool = {
            ReadbackPoll.until(bound: UInt32($0 * 1_000_000), step: 50_000, confirm: false, check: $1)
        }
    ) async -> ChannelResult {
        let ax = runtime.ax, operation = "track.set_automation"
        func refuse(_ error: HonestContract.FailureError, _ hint: String) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: hint + "; the mode was not changed",
                                               extras: ["operation": operation, "write_attempted": false]))
        }
        guard let track = params["index"].flatMap({ Int($0) }), track >= 0,
              let requested = params["mode"].flatMap({ AutomationMode(rawValue: $0) }),
              TrackDispatcher.automationModes.contains(requested.rawValue),
              let label = automationModes.first(where: { $0.mode == requested })?.label else {
            return refuse(.invalidParams, "track.set_automation needs index and a mode")
        }
        guard !AXLogicProElements.dialogPresent(runtime: runtime) else {
            return refuse(.unsupportedState, "A dialog is open in Logic")
        }
        let surface = AXTrackStackSurface(runtime: runtime)
        guard let rows = surface.rows(), let mixer = surface.mixerStrips(matching: rows) else {
            return refuse(.elementNotFound, "The Mixer is hidden, or its strips could not be matched to the tracks by name")
        }
        guard rows.indices.contains(track) else { return refuse(.indexOutOfRange, "Track \(track) is not in the track list") }
        func group() -> AXUIElement? {
            let groups = AXHelpers.getChildren(mixer.strips[track], runtime: ax).filter { child in
                AXHelpers.getRole(child, runtime: ax) == (kAXGroupRole as String)
                    && AXHelpers.getChildren(child, runtime: ax).contains {
                        AXHelpers.getRole($0, runtime: ax) == (kAXCheckBoxRole as String)
                            && AXLocalePolicy.automationModeContext.containsNormalized(AXHelpers.getDescription($0, runtime: ax))
                    }
            }
            return groups.count == 1 ? groups[0] : nil
        }
        func text() -> AutomationMode? { group().flatMap { automationMode(named: AXHelpers.getDescription($0, runtime: ax)) } }
        func drawn() -> Bool { group().map { isDrawn($0, in: mixer.mixer, runtime: ax) } == true }
        func switchedOn() -> Bool? { group().flatMap { isAutomationOn($0, runtime: ax) } }
        var mark: Mark?
        func readable() -> Bool { drawn() && text() != nil && switchedOn() != nil }
        func observed() -> AutomationMode? {
            if readable() { return text() }
            guard case .mode(let mode) = mark else { return nil }
            return mode
        }
        func isOn() -> Bool? { readable() ? switchedOn() : mark.map { $0 != .off } }
        let source: AXMixerStripBinding.Binding? = {
            guard case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime),
                  case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime)
            else { return nil }
            return .init(window: window, mixer: mixer.mixer, strip: mixer.strips[track], document: document)
        }()
        func menus() -> [AXUIElement] {
            // Depending on the presentation, Logic attaches AXMenu directly
            // to the Mixer, under its transient popup, or to the list button.
            var owners = [mixer.mixer]
            if let group = group() { owners.append(group) }
            if let app = AXLogicProElements.appRoot(runtime: runtime) { owners.append(app) }
            var found: [AXUIElement] = []
            for owner in owners {
                for child in AXHelpers.getChildren(owner, runtime: ax) {
                    let role = AXHelpers.getRole(child, runtime: ax)
                    let candidates = role == kAXPopUpButtonRole as String || role == kAXButtonRole as String
                        ? AXHelpers.getChildren(child, runtime: ax) : [child]
                    for item in candidates where AXHelpers.getRole(item, runtime: ax) == kAXMenuRole as String {
                        if !found.contains(where: { CFEqual($0, item) }) { found.append(item) }
                    }
                }
            }
            // A freshly exposed Mixer can omit the transient wrapper from
            // AXChildren. The native popup reader independently proves the
            // hit item's parent, window bounds and reciprocal Mixer ownership.
            if found.isEmpty, let source, let pid = runtime.logicProPID(),
               let app = AXLogicProElements.appRoot(runtime: runtime),
               let popup = NativeOutputReadPopup.read(physical: source, app: app, pid: pid, runtime: runtime, behind: true) {
                found.append(popup.root)
            }
            return found
        }
        // A text that names no known mode is no evidence either: Creator Studio's strip says `Écriture` where its menu
        // says Write (#2048). The menu decides, and refuses a mode with Trim or Relative on, such as `T-Touch`.
        let byMark = !readable()
        guard let control = group(), case let before = text() else {
            return refuse(.elementNotFound, "The automation control of track \(track)'s strip could not be read")
        }
        var extras: [String: Any] = ["operation": operation, "track": track, "track_name": rows[track].name, "mode": requested.rawValue,
                                     "mode_before": byMark ? NSNull() : before?.rawValue ?? NSNull(), "via": "mixer_strip_menu"]
        func interrupted(_ stop: OperationTraceContext.AutomationStop) -> ChannelResult {
            extras["observed_mode"] = observed()?.rawValue ?? NSNull()
            return AutomationRefusal.result(stop, fields: extras)
        }
        func finish(_ written: Bool, _ now: AutomationMode?) -> ChannelResult {
            let on = isOn()
            extras["observed_mode"] = now?.rawValue ?? NSNull()
            extras["automation_enabled"] = on ?? NSNull()
            extras["write_attempted"] = written
            if now == requested, on == true { return .success(HonestContract.encodeStateA(extras: extras)) }
            return .success(HonestContract.encodeStateB(reason: now == nil && on != false ? .readbackUnavailable : .readbackMismatch, extras: extras))
        }
        func popupNumbers() -> [Int]? {
            guard let pid = runtime.logicProPID(), let windows = runtime.onScreenWindowList() else { return nil }
            return LogicOnScreenWindows.logicOwned(windows, logicPID: pid)
                .filter { $0.layer == LogicOnScreenWindows.popupMenuLevel }.map(\.number)
        }
        func foreign(_ open: [AXUIElement]) {
            extras["menu_closed"] = false
            extras["menus_left_open"] = open.map {
                AXHelpers.getTitle($0, runtime: ax) ?? AXHelpers.getIdentifier($0, runtime: ax) ?? "unidentified AXMenu"
            }
            if let numbers = popupNumbers() { extras["popup_windows_left_open"] = numbers }
        }
        let lists = AXHelpers.getChildren(control, runtime: ax).filter { AXHelpers.getRole($0, runtime: ax) == (kAXButtonRole as String) }
        extras["menu_closed"] = true
        let preexisting = menus()
        guard preexisting.isEmpty, let watch = PopupWatch(runtime) else {
            foreign(preexisting)
            if let stop = OperationTraceContext.automationInterruption { return interrupted(stop) }
            extras["write_attempted"] = false
            return .error(HonestContract.encodeStateC(error: .unsupportedState,
                hint: "Logic's existing or unreadable popup was left alone.", extras: extras))
        }
        if let stop = OperationTraceContext.automationInterruption { return interrupted(stop) }
        if !byMark { extras["automation_enabled_before"] = isOn() }
        if !byMark, before == requested, isOn() == true { return finish(false, before) }
        if !byMark, observing { return refuse(.unsupportedState, "The strip is in another mode") }
        guard lists.count == 1 else { return refuse(.elementNotFound, "The automation menu cannot be opened") }
        guard OperationTraceContext.admitAutomation("automation_menu") else {
            return interrupted(OperationTraceContext.automationInterruption ?? .gateLost)
        }
        // Named in a refusal: behind another app Logic does not list the menu it opened (#2048).
        let front = runtime.focusedApplicationPID().flatMap { front -> String? in
            front == runtime.logicProPID() ? nil : NSRunningApplication(processIdentifier: front)?.localizedName ?? "another app"
        }
        Press.once(lists[0], runtime: ax)
        // Pin both witnesses. A replacement menu never inherits the opening
        // press, even if it offers the same mode or has the same parent.
        var owned: AXUIElement?
        var number: Int?
        var ambiguous = false
        var choice: AXUIElement?
        func capture() -> Bool {
            let open = menus()
            let numbers = popupNumbers() ?? []
            if numbers.count > 1 || open.count > 1 { ambiguous = true; return true }
            if let first = numbers.first {
                if let number, number != first { ambiguous = true; return true }
                number = first
            }
            guard let menu = open.first else { return false }
            if let owned, !CFEqual(menu, owned) { ambiguous = true; return true }
            let items = AXHelpers.getChildren(menu, runtime: ax)
            let modes = items.compactMap { automationMode(named: AXHelpers.getTitle($0, runtime: ax)) }
            guard byMark ? !modes.isEmpty : modes.contains(where: { $0 == before }) else {
                // Never fall back to Escape for an identifiable foreign menu.
                if !items.isEmpty { ambiguous = true; return true }
                return false
            }
            owned = menu
            let matches = items.filter { label.containsNormalized(AXHelpers.getTitle($0, runtime: ax)) }
            guard matches.count == 1 else { return false }
            choice = matches[0]
            return true
        }
        _ = wait(2) { capture() || OperationTraceContext.automationInterruption != nil }
        // AX may still be publishing our popup at the cancellation boundary.
        // Only wait for ownership evidence here, never for a selectable item.
        if owned == nil && !ambiguous && OperationTraceContext.automationInterruption != nil {
            _ = wait(0.3) {
                _ = capture()
                return owned != nil || ambiguous
            }
        }
        func closeOwned() {
            var open = menus()
            let numbers = popupNumbers()
            if !open.isEmpty {
                guard !ambiguous, open.count == 1, let owned, CFEqual(open[0], owned),
                      numbers?.isEmpty == true || number.map({ numbers == [$0] }) == true else {
                    foreign(open)
                    return
                }
                extras["popup_ax_cancel_attempted"] = true
                _ = AXHelpers.performAction(owned, kAXCancelAction as String, runtime: ax)
                extras["popup_ax_absence_observed"] = wait(1) { menus().isEmpty }
                open = menus()
            }
            if let number, !ambiguous, popupNumbers() == [number],
               (open.isEmpty || (open.count == 1 && owned.map { CFEqual(open[0], $0) } == true)),
               watch.held(runtime, popupNumber: number) {
                if let escape { escape(watch.pid) } else { PopupWatch.escape(watch.pid, popupNumber: number) }
                extras["popup_cleanup_action"] = "pid_escape"
                _ = wait(1) { popupNumbers()?.isEmpty == true }
            }
            let remaining = popupNumbers()
            open = menus()
            let closed = open.isEmpty && remaining?.isEmpty == true
            extras["menu_closed"] = closed
            if !closed { foreign(open) }
            if number != nil || !closed {
                extras["popup_menu_state"] = closed ? "dismissed" : "could_not_be_dismissed"
                extras["popup_menu_remaining_window_count"] = remaining.map { $0.count as Any } ?? NSNull()
            }
        }
        func stopBeforePress(_ stop: OperationTraceContext.AutomationStop) -> ChannelResult {
            closeOwned()
            return interrupted(stop)
        }
        if let stop = OperationTraceContext.automationInterruption { return stopBeforePress(stop) }
        let current = menus()
        guard !ambiguous, let menu = owned, let item = choice, current.count == 1, CFEqual(current[0], menu),
              popupNumbers() == (number.map { [$0] } ?? []),
              AXHelpers.getChildren(menu, runtime: ax).contains(where: { CFEqual($0, item) }),
              label.containsNormalized(AXHelpers.getTitle(item, runtime: ax)) else {
            closeOwned()
            if let stop = OperationTraceContext.automationInterruption { return interrupted(stop) }
            extras["write_attempted"] = false
            if let front { extras["app_in_front"] = front }
            let left = extras["menu_closed"] as? Bool == true ? "" : " Logic's automation menu is still open: press Escape in Logic."
            return .error(HonestContract.encodeStateC(error: .elementNotFound,
                hint: "The automation menu did not offer a verified, unique \(requested.rawValue) item." + left
                    + (front.map { " \($0) was in front; bring Logic to the front and try again." } ?? ""), extras: extras))
        }
        if byMark {
            mark = marked(in: menu, runtime: ax)
            extras["mode_before"] = observed()?.rawValue ?? NSNull()
            extras["automation_enabled_before"] = isOn() ?? NSNull()
            extras["mode_read_from"] = "menu_mark"
            if mark == nil || mark == .mode(requested) || observing {
                closeOwned()
                guard mark != nil else {
                    extras["write_attempted"] = false
                    return .error(HonestContract.encodeStateC(error: .elementNotFound, hint: "The menu of track \(track)'s strip marks no single "
                        + "automation mode; the strip shows \"\(AXHelpers.getDescription(control, runtime: ax) ?? "nothing")\""
                        + (drawn() ? "" : ", but it is out of view, where Logic does not renew its text. Drag the Mixer's upper edge up "
                            + "until the control is visible and try again") + "; the mode was not changed", extras: extras))
                }
                guard extras["menu_closed"] as? Bool == true else {
                    extras["observed_mode"] = observed()?.rawValue ?? NSNull()
                    extras["write_attempted"] = false
                    return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras))
                }
                return finish(false, observed())
            }
        }
        guard OperationTraceContext.admitAutomation("automation_change") else {
            return stopBeforePress(OperationTraceContext.automationInterruption ?? .gateLost)
        }
        Press.once(item, runtime: ax)
        extras["write_attempted"] = true
        mark = nil
        _ = wait(OperationTraceContext.menuReadbackSeconds) { (observed() == requested && isOn() == true || !readable()) && menus().isEmpty }
        closeOwned()
        // Two clean reads after the mode: the warning can come a moment later than the mode does.
        var modal = AutomationModalWatch()
        let reconcileModal = automationModalReconciler(runtime: runtime)
        for _ in 0..<10 where modal.cleanStreak < 2 {
            await modal.poll(reconcileModal)
            _ = wait(0.05) { false }
        }
        modal.apply(to: &extras)
        if !readable(), extras["menu_closed"] as? Bool == true, modal.lastRead == .clear,
           OperationTraceContext.current?.ownsGate() != false, PopupWatch(runtime) != nil {
            // The text is stale until the control is drawn again. The menu is opened a second time, for its mark alone.
            (owned, number, choice) = (nil, nil, nil)
            Press.once(lists[0], runtime: ax)
            _ = wait(2) { capture() }
            mark = ambiguous ? nil : owned.flatMap { marked(in: $0, runtime: ax) }
            extras["mode_read_from"] = "menu_mark"
            closeOwned()
        }
        let finalMode = observed()
        extras["observed_mode"] = finalMode?.rawValue ?? NSNull()
        if extras["menu_closed"] as? Bool != true {
            return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras))
        }
        switch modal.lastRead {
        case .open: return .success(HonestContract.encodeStateB(reason: .modalLeftOpen, extras: extras))
        case .unreadable: return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras))
        case .clear: return finish(true, finalMode)
        }
    }
}
