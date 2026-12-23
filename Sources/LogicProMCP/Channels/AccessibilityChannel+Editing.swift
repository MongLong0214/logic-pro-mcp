import ApplicationServices
import Foundation

extension AccessibilityChannel {
    static func defaultToggleStepInputKeyboard(
        runtime: AXLogicProElements.Runtime = .production
    ) -> ChannelResult {
        guard let app = AXLogicProElements.appRoot(runtime: runtime),
              let menuBar = AXLogicProElements.getMenuBar(runtime: runtime),
              let windowMenu = AXLocalePolicy.findMenuBarItem(
                in: menuBar,
                matching: AXLocalePolicy.showStepInputKeyboardMenuPath.bar,
                runtime: runtime.ax
              ),
              let menuItem = AXLocalePolicy.findMenuItem(
                under: windowMenu,
                matching: AXLocalePolicy.showStepInputKeyboardMenuPath.item,
                mode: AXLocalePolicy.showStepInputKeyboardMenuPath.itemMode,
                runtime: runtime.ax
              ) else {
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "Window > Step Input Keyboard was not found."
            ))
        }

        let enabled: NSNumber? = AXHelpers.getAttribute(
            menuItem,
            kAXEnabledAttribute,
            runtime: runtime.ax
        )
        guard enabled?.boolValue != false else {
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "Window > Step Input Keyboard is disabled."
            ))
        }

        let previousOpen = stepInputKeyboardIsOpen(app: app, runtime: runtime.ax)
        guard AXHelpers.performAction(menuItem, kAXPressAction, runtime: runtime.ax) else {
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "AXPress was attempted on Window > Step Input Keyboard, but its return value "
                    + "does not prove whether the toggle landed. Automatic handling terminated "
                    + "without another write.",
                extras: [
                    "operation": "edit.toggle_step_input",
                    "previous_open": previousOpen,
                    "action": "axpress",
                    "write_attempted": true,
                    "safe_to_retry": false,
                    "fallback_unsafe": true,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                ]
            ))
        }

        for _ in 0..<20 {
            let observedOpen = stepInputKeyboardIsOpen(app: app, runtime: runtime.ax)
            if observedOpen != previousOpen {
                return .success(HonestContract.encodeStateA(extras: [
                    "operation": "edit.toggle_step_input",
                    "previous_open": previousOpen,
                    "observed_open": observedOpen,
                    "via": "window-menu",
                ]))
            }
            usleep(50_000)
        }

        // #1042: the menu item was pressed and the window did not read as changed. It toggles, so
        // a press that landed with the window list lagging and the next channel's key command
        // would close what the first opened. No other channel may press it.
        return .error(HonestContract.encodeStateC(
            error: .readbackMismatch,
            hint: "Step Input Keyboard window state remained unchanged after the bounded readback. "
                + "The press may already have landed; automatic handling terminated after the bounded "
                + "readback without another write.",
            extras: [
                "operation": "edit.toggle_step_input",
                "previous_open": previousOpen,
                "observed_open": previousOpen,
                "write_attempted": true,
                "safe_to_retry": false,
                "fallback_unsafe": true,
                "automatic_read_attempts_exhausted": true,
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
            ]
        ))
    }

    private static func stepInputKeyboardIsOpen(
        app: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        let windows: [AXUIElement] = AXHelpers.getAttribute(
            app,
            kAXWindowsAttribute,
            runtime: runtime
        ) ?? []
        return windows.contains { window in
            AXLocalePolicy.stepInputKeyboardWindowTitle.matches(
                AXHelpers.getTitle(window, runtime: runtime),
                mode: .contains
            )
        }
    }
}
