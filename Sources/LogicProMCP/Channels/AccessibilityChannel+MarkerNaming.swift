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

    /// Presses the control `find` names until it reads `wanted`, for at most a second. `failure` is nil
    /// when it does; otherwise it names the step and the last answer to a press.
    ///
    /// A press is repeated only on a control that still reads the other way, so a press that worked
    /// although it was reported as refused is not undone. An element that no longer exists was never
    /// pressed and is looked up at once; after any other answer the state gets time to follow.
    ///
    /// Only an AXButton (the control before Logic 13) has no state, and it is pressed once. A
    /// checkbox whose value, or a control whose role, does not read is looked up again and never
    /// pressed: this window answers -25200 and -25202 while it is rebuilt, and a press on a checkbox
    /// that is already on would turn it off.
    private static func press(
        to wanted: Bool,
        stage: String,
        runtime: AXHelpers.Runtime,
        find: () -> AXUIElement?
    ) -> (control: AXUIElement?, failure: String?) {
        var answer: String?
        var unreached = "not_found"
        var looksBeforeNextPress = 0
        for look in 1...20 {
            if look > 1 { usleep(50_000) }
            guard let control = find() else { continue }
            let isButton = AXHelpers.getRole(control, runtime: runtime) == (kAXButtonRole as String)
            let state: NSNumber? = isButton
                ? nil : AXHelpers.getAttribute(control, kAXValueAttribute, runtime: runtime)
            if !isButton {
                guard let state else {
                    unreached = "state_unread"
                    continue
                }
                if state.boolValue == wanted {
                    Log.info("marker_name step=\(stage) looks=\(look) press=\(answer ?? "none")", subsystem: "ax")
                    return (control, nil)
                }
            }
            if looksBeforeNextPress > 0 {
                looksBeforeNextPress -= 1
                continue
            }
            switch AXHelpers.performActionResult(control, kAXPressAction, runtime: runtime) {
            case .success:
                if isButton { return (control, nil) }
                answer = "accepted"
                looksBeforeNextPress = 8
            case .failure(.status(let status)) where status.raw == AXError.invalidUIElement.rawValue:
                answer = status.diagnosticLabel
                Log.info("marker_name step=\(stage) look=\(look) press_refused=\(status.diagnosticLabel)", subsystem: "ax")
            case .failure(let error):
                let label: String
                if case .status(let status) = error { label = status.diagnosticLabel } else { label = "unavailable" }
                answer = label
                Log.info("marker_name step=\(stage) look=\(look) press_refused=\(label)", subsystem: "ax")
                if isButton { return (nil, "\(stage)_press \(label)") }
                looksBeforeNextPress = 4
            }
        }
        return (nil, answer.map { "\(stage)_press \($0)" } ?? "\(stage) \(unreached)")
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

        // The answer to a press is not its result here. On Logic 13.0 with Logic in front, the press on
        // the text-area toggle was answered -25205 (attribute unsupported) both times it was measured,
        // and at the next look the toggle was on. Giving up on that answer left every such marker
        // unnamed. So a step is a state to reach, read again within one bound.
        let shown = press(to: true, stage: "text_area_toggle", runtime: runtime.ax) {
            markerTextAreaToggle(in: window, runtime: runtime.ax)
        }
        if let failure = shown.failure { return .notAttempted(.axWriteFailed, stage: failure) }
        // On Logic 13 the control is a checkbox that is on while the name is being edited.
        let editing = press(to: true, stage: "edit_control", runtime: runtime.ax) {
            markerEditControl(in: window, runtime: runtime.ax)
        }
        if let failure = editing.failure { return .notAttempted(.axWriteFailed, stage: failure) }

        var focusLooks = 0
        let focusedEditor = settled { () -> AXUIElement? in
            focusLooks += 1
            guard let editor = AXHelpers.findAllDescendants(
                of: window, role: kAXTextAreaRole, maxDepth: 8, runtime: runtime.ax
            ).first, AXHelpers.setAttribute(
                editor, kAXFocusedAttribute, kCFBooleanTrue, runtime: runtime.ax
            ) else { return nil }
            let focused: NSNumber? = AXHelpers.getAttribute(editor, kAXFocusedAttribute, runtime: runtime.ax)
            return focused?.boolValue == true ? editor : nil
        }
        Log.info("marker_name step=editor_focus looks=\(focusLooks) held=\(focusedEditor != nil)", subsystem: "ax")
        guard let editor = focusedEditor else { return .notAttempted(.axWriteFailed, stage: "editor_focus") }

        if AXHelpers.setAttribute(
            editor,
            kAXValueAttribute,
            name as CFString,
            runtime: runtime.ax
        ) {
            // Ending the editing keeps the name. The caller reads the list back either way.
            _ = press(to: false, stage: "edit_control", runtime: runtime.ax) {
                markerEditControl(in: window, runtime: runtime.ax)
            }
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
