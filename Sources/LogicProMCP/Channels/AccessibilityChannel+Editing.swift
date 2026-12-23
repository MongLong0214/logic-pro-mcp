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

extension AccessibilityChannel {
    /// Open a menu-bar item and confirm it actually opened.
    ///
    /// #864 — this operation opens the Edit menu three times (read, press, read), and AXPress on a
    /// menu-bar item TOGGLES. A press that arrives while the previous Escape is still settling
    /// closes the menu instead of opening it, and the row search then finds nothing — which this
    /// function would have reported as "the entry vanished", a confident false statement about
    /// Logic caused by our own pacing. So the open is confirmed by looking for the AXMenu child
    /// rather than by the action's return value, and retried once. AX actions report what the API
    /// returned, not what the application did.
    static func openMenuAndConfirm(
        _ barItem: AXUIElement,
        runtime: AXLogicProElements.Runtime,
        stillAuthorized: @Sendable () -> Bool = {
            !Task.isCancelled && OperationTraceContext.claimDeadlineEffect("menu_open", rejectTaskCancellationWithoutContext: true)
        }
    ) async -> Bool {
        for attempt in 0..<2 {
            if !AXHelpers.getChildren(barItem, runtime: runtime.ax).contains(where: {
                (AXHelpers.getRole($0, runtime: runtime.ax) ?? "") == (kAXMenuRole as String)
            }) {
                // #1733 review: authorized after the preparatory read, right before the action.
                guard stillAuthorized() else { return false }
                _ = AXHelpers.performAction(barItem, kAXPressAction, runtime: runtime.ax)
            }
            try? await Task.sleep(for: .milliseconds(attempt == 0 ? 200 : 450))
            if AXHelpers.getChildren(barItem, runtime: runtime.ax).contains(where: {
                (AXHelpers.getRole($0, runtime: runtime.ax) ?? "") == (kAXMenuRole as String)
            }) {
                return true
            }
        }
        return false
    }
}
