import AppKit
import Carbon
import Foundation

extension DoctorSnapshot {
    static func layout(_ id: String?) -> String {
        guard let id else { return "unknown" }
        switch id {
        case "com.apple.keylayout.ABC": return "ABC"
        case "com.apple.keylayout.US": return "US"
        case "com.apple.inputmethod.Korean.2SetKorean": return "Korean 2-Set"
        case "com.apple.keylayout.Spanish": return "Spanish"
        case "com.apple.keylayout.French": return "French"
        case "com.apple.keylayout.German": return "German"
        case "com.apple.keylayout.British": return "British"
        default: return "other"
        }
    }

    static func language(_ tag: String?) -> String {
        guard let tag, let code = Locale(identifier: tag).language.languageCode?.identifier else { return "unknown" }
        return ["en", "de", "es", "fr", "it", "ja", "ko", "pt", "zh"].contains(code) ? code : "unrecognized"
    }

    mutating func environment(accessibility: Bool) {
        observations["Secure keyboard entry"] = IsSecureEventInputEnabled() ? "on" : "off"
        let source = CGEventChannel.readCurrentInputSource()
        observations["Input source"] = Self.layout(source?.id)
        observations["ASCII layout"] = Self.layout(CGEventChannel.readASCIICapableLayoutID())
        observations["Typing"] = source.map { $0.isASCIICapable ? "ASCII capable" : "non-ASCII input" } ?? "unknown"
        switch ArmKeyAssignment.production() {
        case .unassigned: observations["Record arm"] = "no key assigned"
        case .unreadable: observations["Record arm"] = "assignment unknown"
        case .chord(let key, let flags):
            observations["Record arm"] = ArmKeyAssignment.chord(key, flags) == .shipped
                ? "Control-R" : "key code \(key), modifiers \(flags.rawValue)"
        }
        let bundle = LogicProTarget.current.bundleID
        let preferred = CFPreferencesCopyAppValue("AppleLanguages" as CFString, bundle as CFString) as? [String]
        observations["Logic language preference"] = Self.language(preferred?.first ?? Locale.preferredLanguages.first)
        guard let pid = ProcessUtils.logicProPID() else { return }
        let screen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        // NSWorkspace keeps its first answer in a server, which runs no run loop (ProcessUtils.KeyboardOwnershipObservation).
        // Without any window the accessibility server names no application; the command line has just started and may ask it.
        let front = ProcessUtils.focusedApplicationPID()
            ?? (client == nil ? NSWorkspace.shared.frontmostApplication?.processIdentifier : nil)
        observations["Frontmost"] = front.map { $0 == pid ? "Logic" : "another app" } ?? "unknown"
        if let rows = screen,
           let first = LogicOnScreenWindows.keyboardWindow(rows),
           let owner = ProcessUtils.pidValue(from: first[kCGWindowOwnerPID as String]) {
            observations["Keyboard window"] = owner == pid ? "Logic" : "another app"
            if owner != pid, let cover = LogicOnScreenWindows.logicOwned([first], logicPID: owner).first?.bounds,
               let project = LogicOnScreenWindows.logicOwned(rows, logicPID: pid).first(where: { $0.layer == 0 })?.bounds {
                observations["Overlap"] = cover.intersects(project) ? "yes" : "no"
            }
        }
        guard accessibility else { return }
        let deadline = DispatchTime.now() + 1.0
        let runtime = AXLogicProElements.Runtime.production.stopping { DispatchTime.now() >= deadline }
        observations["Logic interface language"] = AXLogicProElements.logicUILocaleIdentifier(runtime: runtime) ?? "unknown"
        guard DispatchTime.now() < deadline else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 2.5)
        if let focused: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String),
           let role = AXHelpers.getRole(focused) {
            observations["Text focus"] = [kAXTextFieldRole as String, kAXTextAreaRole as String, kAXComboBoxRole as String].contains(role) ? "yes" : "no"
        }
        if let window: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute as String),
           let full: Bool = AXHelpers.getAttribute(window, "AXFullScreen") {
            observations["Full screen"] = full ? "yes" : "no"
        }
    }
}
