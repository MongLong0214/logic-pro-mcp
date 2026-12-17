@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

// Regression guard for the coord-removal feature-loss bug in
// `runLivePluginPresetScan` (plugin.scan_presets).
//
// LIVE ROOT CAUSE (verified against real Logic 12.3): the Setting AXPopUpButton
// returns a NON-ZERO AX status even when the action actually opens the menu
// (AXShowMenu → -25206 actionUnsupported; AXPress → -25204 cannotComplete WHILE
// ~141 AXMenuItems appear). The old loop gated the observed-menu poll on the
// performAction return code, so it skipped the poll and fail-closed with
// "Setting menu did not appear" — even though the menu was open. Unit fakes
// returned true, so they never caught it.
//
// These tests drive the fake `performAction` to return FALSE for the Setting
// popup (the exact live behavior) while the observed AX tree DOES expose the
// open AXMenu. The op MUST now scan the menu (success), not fail-closed.

/// Builds the AX tree `runLivePluginPresetScan` walks:
///   app
///     ├─ kAXWindows   = [pluginWindow]           (focusedSettingPopup)
///     │     pluginWindow ── Setting AXPopUpButton (value "Default Preset")
///     └─ kAXChildren  = [settingMenu?]           (linked to the popup after its action)
///           settingMenu ── N AXMenuItem leaves
///
/// `menuIsOpen` models whether the menu actually surfaced in the tree; the
/// popup's `performAction` always returns FALSE, mirroring live Logic.
private struct ScanPresetsFixture {
    let runtime: AXLogicProElements.Runtime

    init(menuIsOpen: Bool, menuItemCount: Int = 5, foreign: Bool = false,
         changeFocus: Bool = false, preexisting: Bool = false) {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(1)
        let pluginWindow = b.element(2)
        let popup = b.element(3)
        let menu = b.element(4)

        // Plugin window: title has no ".logicx"; holds the Setting popup.
        b.setAttribute(pluginWindow, kAXRoleAttribute as String, kAXWindowRole as String)
        b.setAttribute(pluginWindow, kAXTitleAttribute as String, "Compressor")
        b.setChildren(pluginWindow, [popup])

        // Setting popup: AXPopUpButton whose value matches settingPopupValue.
        b.setAttribute(popup, kAXRoleAttribute as String, kAXPopUpButtonRole as String)
        b.setAttribute(popup, kAXValueAttribute as String, "Default Preset")

        b.setAttribute(app, kAXWindowsAttribute as String, [pluginWindow])
        b.setAttribute(app, kAXFocusedWindowAttribute as String, pluginWindow)

        b.setChildren(app, preexisting ? [menu] : [])
        if menuIsOpen {
            b.setAttribute(menu, kAXRoleAttribute as String, kAXMenuRole as String)
            var items: [AXUIElement] = []
            for i in 0..<menuItemCount {
                let item = b.element(100 + i)
                b.setAttribute(item, kAXRoleAttribute as String, kAXMenuItemRole as String)
                b.setAttribute(item, kAXTitleAttribute as String, "Preset \(i)")
                items.append(item)
            }
            b.setChildren(menu, items)
            b.setAttribute(menu, kAXParentAttribute as String, foreign ? b.element(6) : popup)
        }

        // The Setting popup's action ALWAYS returns false — the live bug.
        let popupKey = b.elementID(popup)
        runtime = b.makeLogicRuntime(
            appElement: app,
            setAttributeHandler: nil,
            performActionHandler: { [b] element, _ in
                guard b.elementID(element) == popupKey else { return true }
                if menuIsOpen {
                    b.setChildren(b.element(1), [b.element(4)])
                    // setChildren also sets AXParent. Restore the popup link after publishing the menu.
                    b.setAttribute(b.element(4), kAXParentAttribute as String, b.element(foreign ? 6 : 3))
                    if changeFocus { b.setAttribute(b.element(1), kAXFocusedWindowAttribute as String, b.element(5)) }
                }
                return false
            }
        )
    }
}

@Test func testScanPresetsSucceedsWhenPopupActionFailsButMenuObserved() async {
    // Live scenario: popup AXShowMenu/AXPress both return false, yet the menu is
    // open in the AX tree. The scan MUST trust the observed menu and succeed.
    let fixture = ScanPresetsFixture(menuIsOpen: true, menuItemCount: 6)
    let result = await AccessibilityChannel.runLivePluginPresetScan(
        runtime: fixture.runtime, settleMs: 0
    )
    #expect(result.isSuccess)
    #expect(result.message.contains("Preset 0"))
    #expect(result.message.contains("Preset 5"))
    #expect(!result.message.contains("Setting menu did not appear"))
}

@Test(arguments: ["foreign", "focusChanged", "both", "preexisting"])
func testScanPresetsRejectsUnownedMenu(_ scenario: String) async {
    let fixture = ScanPresetsFixture(
        menuIsOpen: true, foreign: ["foreign", "both"].contains(scenario),
        changeFocus: ["focusChanged", "both"].contains(scenario), preexisting: scenario == "preexisting")
    let result = await AccessibilityChannel.runLivePluginPresetScan(runtime: fixture.runtime, settleMs: 0)
    #expect(!result.isSuccess)
    #expect(!result.message.contains("Preset 0"))
}

@Test func testScanPresetsFailsClosedWhenActionFiresButNoMenuOpens() async {
    // Complement: popup action fires but NOTHING opens (no menu in the tree).
    // The fix must remain fail-closed — never fabricate a State-A success.
    let fixture = ScanPresetsFixture(menuIsOpen: false)
    let result = await AccessibilityChannel.runLivePluginPresetScan(
        runtime: fixture.runtime, settleMs: 0
    )
    #expect(!result.isSuccess)
    #expect(result.message.contains("Setting menu did not appear"))
}

@Test func testScanPresetsMissingPluginWindowTerminatesWithoutHumanRecovery() async throws {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(91_000)
    let result = await AccessibilityChannel.runLivePluginPresetScan(
        runtime: builder.makeLogicRuntime(appElement: app),
        settleMs: 0
    )
    let object = try #require(
        JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any]
    )

    #expect(!result.isSuccess)
    #expect(HonestContract.isTerminalStateC(result.message))
    #expect(object["error"] as? String == "plugin_window_unavailable")
    #expect(object["operation"] as? String == "plugin.scan_presets")
    #expect(object["precondition"] as? String == "focused_plugin_window_unavailable")
    let terminal = try #require(object["terminal"] as? Bool)
    let humanInterventionRequired = try #require(object["human_intervention_required"] as? Bool)
    #expect(terminal)
    #expect(!humanInterventionRequired)
    #expect(object["human_intervention_requests"] as? Int == 0)
    #expect(object["human_dependent_transitions"] as? Int == 0)
    #expect(!result.message.contains("Open an instrument plugin window"))
}

@Test(arguments: ["missingFocus", "otherWindow", "duplicate", "foreignBank", "focusChanged", "replaced", "wrongRole"])
func presetLookupRequiresOneStableFocusedPopup(_ scenario: String) async {
    let b = FakeAXRuntimeBuilder()
    let app = b.element(1)
    let editor = b.element(2)
    let other = b.element(3)
    let popup = b.element(4)
    let sibling = b.element(5)
    for window in [editor, other] {
        b.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
        b.setAttribute(window, kAXTitleAttribute as String, "Instrument")
    }
    if scenario == "wrongRole" {
        b.setAttribute(editor, kAXRoleAttribute as String, kAXGroupRole as String)
    }
    b.setAttribute(app, kAXWindowsAttribute as String, [editor, other])
    if scenario != "missingFocus" {
        b.setAttribute(app, kAXFocusedWindowAttribute as String, scenario == "otherWindow" ? other : editor)
    }
    for button in [popup, sibling] {
        b.setAttribute(button, kAXRoleAttribute as String, kAXPopUpButtonRole as String)
        b.setAttribute(button, kAXValueAttribute as String, "Default Preset")
    }
    if scenario == "foreignBank" {
        b.setAttribute(popup, kAXValueAttribute as String, "Warm Bass")
        b.setAttribute(sibling, kAXValueAttribute as String, "Préréglage par défaut")
    }
    b.setChildren(editor, ["duplicate", "foreignBank"].contains(scenario) ? [popup, sibling] : [popup])
    let runtime = b.makeLogicRuntime(appElement: app, setAttributeHandler: nil,
        performActionHandler: { [b] _, _ in
            let count = b.attributeValue(b.element(1), "actions") as? Int ?? 0
            b.setAttribute(b.element(1), "actions", count + 1)
            if scenario == "focusChanged" {
                b.setAttribute(b.element(1), kAXFocusedWindowAttribute as String, b.element(3))
            }
            if scenario == "replaced" { b.setChildren(b.element(2), [b.element(5)]) }
            return false
        })
    let result = await AccessibilityChannel.runLivePluginPresetScan(runtime: runtime, settleMs: 0)
    #expect(!result.isSuccess)
    let expected = ["focusChanged", "replaced"].contains(scenario) ? 1 : 0
    let count = b.attributeValue(app, "actions") as? Int ?? 0
    #expect(count == expected)
}
