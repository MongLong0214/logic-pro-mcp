import ApplicationServices
import Foundation

extension AccessibilityChannel {
    enum MarkerRenameWriteResult: Sendable, Equatable {
        /// Nothing was written; `stage` names the step that did not hold.
        case notAttempted(HonestContract.FailureError, stage: String)
        case attempted

        var writeAttempted: Bool { self == .attempted }

        var failureError: HonestContract.FailureError? {
            guard case .notAttempted(let error, _) = self else { return nil }
            return error
        }

        var failureStage: String? {
            guard case .notAttempted(_, let stage) = self else { return nil }
            return stage
        }
    }

    /// The first answer of `read`, asked again every 50 ms for at most half a second.
    private static func settled<Value>(_ read: () -> Value?) -> Value? {
        for attempt in 1...10 {
            if let value = read() { return value }
            if attempt < 10 { usleep(50_000) }
        }
        return nil
    }

    private static func isOn(_ control: AXUIElement, runtime: AXHelpers.Runtime) -> Bool {
        let value: NSNumber? = AXHelpers.getAttribute(control, kAXValueAttribute, runtime: runtime)
        return value?.boolValue == true
    }

    static func renameSelectedMarker(
        _ name: String,
        in window: AXUIElement,
        runtime: AXLogicProElements.Runtime
    ) async -> MarkerRenameWriteResult {
        let madeMain = AXHelpers.setAttribute(
            window,
            kAXMainAttribute,
            kCFBooleanTrue,
            runtime: runtime.ax
        )
        let raised = AXHelpers.performAction(window, kAXRaiseAction, runtime: runtime.ax)
        guard madeMain || raised else { return .notAttempted(.axWriteFailed, stage: "window") }
        usleep(100_000)

        // Logic rebuilds this window after a marker is created and again after each press, and a read
        // in between finds no control or one it has just replaced. So every step below is looked up
        // again until it holds, within one bound, instead of once after a fixed pause: on Logic 13.0
        // the single lookups wrote the name in one run and gave up twice in the next.
        guard let showControl = settled({ markerTextAreaToggle(in: window, runtime: runtime.ax) }) else {
            return .notAttempted(.axWriteFailed, stage: "text_area_toggle")
        }
        if !isOn(showControl, runtime: runtime.ax) {
            guard AXHelpers.performAction(showControl, kAXPressAction, runtime: runtime.ax) else {
                return .notAttempted(.axWriteFailed, stage: "text_area_toggle_press")
            }
        }

        guard let editControl = settled({ markerEditControl(in: window, runtime: runtime.ax) }) else {
            return .notAttempted(.axWriteFailed, stage: "edit_control")
        }
        // On Logic 13 the control is a checkbox that is on while the name is being edited; pressing it
        // then would end the editing.
        if !isOn(editControl, runtime: runtime.ax) {
            guard AXHelpers.performAction(editControl, kAXPressAction, runtime: runtime.ax) else {
                return .notAttempted(.axWriteFailed, stage: "edit_control_press")
            }
        }

        let focusedEditor = settled { () -> AXUIElement? in
            guard let editor = AXHelpers.findAllDescendants(
                of: window, role: kAXTextAreaRole, maxDepth: 8, runtime: runtime.ax
            ).first, AXHelpers.setAttribute(
                editor, kAXFocusedAttribute, kCFBooleanTrue, runtime: runtime.ax
            ) else { return nil }
            let focused: NSNumber? = AXHelpers.getAttribute(editor, kAXFocusedAttribute, runtime: runtime.ax)
            return focused?.boolValue == true ? editor : nil
        }
        guard let editor = focusedEditor else { return .notAttempted(.axWriteFailed, stage: "editor_focus") }

        if AXHelpers.setAttribute(
            editor,
            kAXValueAttribute,
            name as CFString,
            runtime: runtime.ax
        ) {
            let commit = markerEditControl(in: window, runtime: runtime.ax) ?? editControl
            _ = AXHelpers.performAction(commit, kAXPressAction, runtime: runtime.ax)
            usleep(200_000)
            return .attempted
        }

        guard let windowTitle = AXHelpers.getTitle(window, runtime: runtime.ax) else {
            return .notAttempted(.axWriteFailed, stage: "window_title")
        }
        guard markerWindows(named: windowTitle, runtime: runtime).count == 1 else {
            return .notAttempted(.axWriteFailed, stage: "window_title")
        }
        let escapedName = AppleScriptSafety.escapeForScript(name)
        let escapedWindowTitle = AppleScriptSafety.escapeForScript(windowTitle)
        let target = LogicProTarget.appleScriptTarget()
        // #892: the marker group and its Edit button, resolved from AXLocalePolicy rather than
        // from an English `try` with a Korean `on error` fallback. That pair covered two of the
        // ten languages Logic ships, and it failed in a way worth naming: `first group ... whose
        // description is` RAISES -1719 when nothing matches, so on a German or Japanese Logic both
        // arms errored and the rename reported a write failure about a window that was open. The
        // English arm being first also means an ENGLISH Logic was the one that worked -- the
        // Korean fallback existed because somebody hit it, and nobody hit the other eight.
        let markerGroupResolution = AppleScriptMenuResolution.groupWithDescription(
            AXLocalePolicy.markerContainerKeywords,
            of: "markerWindow",
            variableName: "markerGroup",
            notFoundError: "MARKER_GROUP_NOT_FOUND"
        )
        // By DESCRIPTION, like the group above it. `candidateResolution` emits a by-NAME reference,
        // which is right for a dialog's Cancel and wrong here: this button's label is its
        // AXDescription and its AXTitle is empty. Measured 2026-09-18 on a running Logic -- 412 of
        // 439 buttons report no name at all -- and the first version of this change used the
        // by-name form, which would have returned MARKER_EDIT_BUTTON_NOT_FOUND in every locale
        // including the two that worked before.
        let editButtonResolution = AppleScriptMenuResolution.buttonWithDescription(
            AXLocalePolicy.markerListEditMenuButton,
            of: "markerGroup",
            variableName: "editButton",
            notFoundError: "MARKER_EDIT_BUTTON_NOT_FOUND"
        )
        let script = """
        tell application "System Events"
            tell \(target.systemEventsProcessTarget)
                set markerWindow to first window whose name is "\(escapedWindowTitle)"
                \(markerGroupResolution)
                \(editButtonResolution)
                set editor to first text area of first scroll area of markerGroup
                if focused of editor is false then error "marker editor is not focused"
                keystroke "a" using command down
                keystroke "\(escapedName)"
                delay 0.1
                click editButton
            end tell
        end tell
        return "renamed"
        """
        let result = await runtime.executeAppleScript(script)
        if !result.isSuccess,
           HonestContract.stateCErrorCode(result.message)
            == HonestContract.FailureError.systemEventsAutomationDenied.rawValue {
            return .notAttempted(.systemEventsAutomationDenied, stage: "keystrokes")
        }
        usleep(200_000)
        return .attempted
    }

    private static func markerWindows(
        named title: String,
        runtime: AXLogicProElements.Runtime
    ) -> [AXUIElement] {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else { return [] }
        let windows: [AXUIElement] = AXHelpers.getAttribute(
            app,
            kAXWindowsAttribute,
            runtime: runtime.ax
        ) ?? []
        return windows.filter { AXHelpers.getTitle($0, runtime: runtime.ax) == title }
    }

    private static func markerTextAreaToggle(
        in window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> AXUIElement? {
        AXHelpers.findAllDescendants(
            of: window,
            role: kAXCheckBoxRole,
            maxDepth: 8,
            runtime: runtime
        ).first {
            AXLocalePolicy.markerEditToggle.matches(
                AXHelpers.getDescription($0, runtime: runtime))
        }
    }

    /// The control that puts the selected marker's text into editing. Logic 13 publishes it as a
    /// checkbox (measured on 13.0, ko-KR: AXCheckBox `편집`, off, and no AXButton of that name),
    /// earlier builds as a button. Looking for the button alone wrote no name on Logic 13.
    static func markerEditControl(
        in window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> AXUIElement? {
        AXHelpers.findAllDescendants(of: window, role: kAXButtonRole, maxDepth: 8, runtime: runtime).first {
            AXLocalePolicy.markerListEditMenuButton.matches(AXHelpers.getDescription($0, runtime: runtime))
        } ?? AXHelpers.findAllDescendants(of: window, role: kAXCheckBoxRole, maxDepth: 8, runtime: runtime).first {
            AXLocalePolicy.markerListEditMenuButton.matches(AXHelpers.getDescription($0, runtime: runtime))
        }
    }
}
