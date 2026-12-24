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
        func menus() -> [AXUIElement] {
            AXHelpers.getChildren(mixer.mixer, runtime: ax)
                .filter { AXHelpers.getRole($0, runtime: ax) == (kAXPopUpButtonRole as String) }
                .flatMap { AXHelpers.getChildren($0, runtime: ax) }
                .filter { AXHelpers.getRole($0, runtime: ax) == (kAXMenuRole as String) }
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
        guard AXTrackStackSurface.actuate({ Press.once(lists[0], runtime: ax); return true }), wait(2, { !menus().isEmpty }),
              let menu = menus().first else { return refuse(.elementNotFound, "The automation menu did not open") }
        let items = AXHelpers.getChildren(menu, runtime: ax).filter { label.containsNormalized(AXHelpers.getTitle($0, runtime: ax)) }
        guard items.count == 1 else {
            _ = AXHelpers.performAction(menu, kAXCancelAction as String, runtime: ax)
            let closed = wait(1) { menus().isEmpty }
            return refuse(.elementNotFound, "The automation menu does not offer \(requested.rawValue)" + (closed ? "" : " and could not be closed"))
        }
        Press.once(items[0], runtime: ax)
        _ = wait(2) { observed() == requested }
        // Two clean reads after the mode: the warning can come a moment later than the mode does.
        var modal = AutomationModalWatch()
        let reconcileModal = automationModalReconciler(runtime: runtime)
        for _ in 0..<10 where modal.cleanStreak < 2 {
            await modal.poll(reconcileModal)
            _ = wait(0.05) { false }
        }
        modal.apply(to: &extras)
        switch modal.lastRead {
        case .open: return .success(HonestContract.encodeStateB(reason: .modalLeftOpen, extras: extras))
        case .unreadable: return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras))
        case .clear: return finish(true)
        }
    }
}
