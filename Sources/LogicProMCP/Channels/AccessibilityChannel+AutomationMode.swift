import ApplicationServices
import Foundation

/// `track.set_automation`: the automation menu of the track's own Mixer strip.
///
/// The strip carries a group described "Read, automation enabled" with a list button. Pressing it opens the mode
/// menu under a pop-up button that Logic adds to the Mixer for as long as the menu is open (measured on 13.0). It
/// needs no focus and no control surface, and the group says afterwards which mode is on. The track header shows the
/// same group only while automation is shown. Choosing Write brings Logic's own warning (#1077).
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

    static func setAutomationMode(
        params: [String: String], runtime: AXLogicProElements.Runtime,
        escape: (pid_t) -> Void = PopupWatch.escape,
        wait: (Double, () -> Bool) -> Bool = {
            ReadbackPoll.until(bound: UInt32($0 * 1_000_000), step: 50_000, confirm: false, check: $1)
        }
    ) async -> ChannelResult {
        let watch = PopupWatch(runtime)
        let result = await runAutomationMode(params: params, runtime: runtime, wait: wait)
        return watch?.finishing(result, runtime: runtime, escape: escape) ?? result
    }

    private static func runAutomationMode(
        params: [String: String], runtime: AXLogicProElements.Runtime, wait: (Double, () -> Bool) -> Bool
    ) async -> ChannelResult {
        let ax = runtime.ax, operation = "track.set_automation"
        func refuse(_ error: HonestContract.FailureError, _ hint: String) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: hint + "; the mode was not changed",
                                               extras: ["operation": operation, "write_attempted": false]))
        }
        guard let track = params["index"].flatMap({ Int($0) }), track >= 0,
              let requested = params["mode"].flatMap({ AutomationMode(rawValue: $0) }),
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
        func observed() -> AutomationMode? { group().flatMap { automationMode(named: AXHelpers.getDescription($0, runtime: ax)) } }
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
               let popup = NativeOutputReadPopup.read(physical: source, app: app, pid: pid, runtime: runtime) {
                found.append(popup.root)
            }
            return found
        }
        guard let control = group(), let before = observed() else {
            return refuse(.elementNotFound, "The automation control of track \(track)'s strip could not be read")
        }
        var extras: [String: Any] = ["operation": operation, "track": track, "track_name": rows[track].name, "mode": requested.rawValue,
                                     "mode_before": before.rawValue, "via": "mixer_strip_menu"]
        func finish(_ written: Bool) -> ChannelResult {
            let now = observed()
            extras["observed_mode"] = now?.rawValue ?? NSNull()
            extras["write_attempted"] = written
            if now == requested { return .success(HonestContract.encodeStateA(extras: extras)) }
            return .success(HonestContract.encodeStateB(reason: now == nil ? .readbackUnavailable : .readbackMismatch, extras: extras))
        }
        if before == requested { return finish(false) }
        let lists = AXHelpers.getChildren(control, runtime: ax).filter { AXHelpers.getRole($0, runtime: ax) == (kAXButtonRole as String) }
        guard lists.count == 1, menus().isEmpty else { return refuse(.elementNotFound, "The automation menu cannot be opened") }
        guard PopupWatch(runtime) != nil else {
            return refuse(.unsupportedState, "Logic's popup layer is occupied or unreadable")
        }
        guard AXTrackStackSurface.actuate({ Press.once(lists[0], runtime: ax); return true }) else {
            return refuse(.elementNotFound, "The automation menu could not be pressed")
        }
        func closing(_ result: ChannelResult) -> ChannelResult {
            let remaining = menus()
            guard !remaining.isEmpty else { return result }
            for menu in remaining { _ = AXHelpers.performAction(menu, kAXCancelAction as String, runtime: ax) }
            let cleared = wait(1) { menus().isEmpty }
            guard var fields = decodedJSONObject(result.message) else { return result }
            fields["popup_ax_cancel_attempted"] = true
            fields["popup_ax_absence_observed"] = cleared
            if !cleared && result.isSuccess {
                fields["state"] = "B"
                fields["verified"] = false
                fields["reason"] = "popup_cleanup_unconfirmed"
            }
            return result.with(message: HonestContract.jsonString(fields))
        }
        var owned: AXUIElement?
        var choice: AXUIElement?
        _ = wait(2, {
            let open = menus()
            guard open.count == 1 else { return false }
            owned = open[0]
            let items = AXHelpers.getChildren(open[0], runtime: ax).filter {
                label.containsNormalized(AXHelpers.getTitle($0, runtime: ax))
            }
            guard items.count == 1 else { return false }
            choice = items[0]
            return true
        })
        guard let menu = owned, let item = choice, menus().count == 1,
              menus().contains(where: { CFEqual($0, menu) }),
              AXHelpers.getChildren(menu, runtime: ax).contains(where: { CFEqual($0, item) }),
              label.containsNormalized(AXHelpers.getTitle(item, runtime: ax)) else {
            return closing(refuse(.elementNotFound, owned == nil ? "The automation menu was not readable through Accessibility"
                : "The automation menu does not offer a unique \(requested.rawValue)"))
        }
        Press.once(item, runtime: ax)
        _ = wait(2) { observed() == requested && menus().isEmpty }
        // Two clean reads after the mode: the warning can come a moment later than the mode does.
        var modal = AutomationModalWatch()
        let reconcileModal = automationModalReconciler(runtime: runtime)
        for _ in 0..<10 where modal.cleanStreak < 2 {
            await modal.poll(reconcileModal)
            _ = wait(0.05) { false }
        }
        modal.apply(to: &extras)
        switch modal.lastRead {
        case .open: return closing(.success(HonestContract.encodeStateB(reason: .modalLeftOpen, extras: extras)))
        case .unreadable: return closing(.success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras)))
        case .clear: return closing(finish(true))
        }
    }
}
