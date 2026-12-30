@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

// Logic Pro 13.0 (7801, Korean) control-bar display-mode popup, measured 2026-11-16 in the Aqua
// session (impl-logic13/B12-dmprobe-showpress.stdout, B13-menuat.stdout, B14-menuparent.stdout):
// AXShowMenu opens the menu (CG layer 101 at 1077,98 234x355) whose AXParent is the popup, but the
// popup's AXChildren stays empty. A hit-test at 1096,124 lands on the "비트" item inside the AXMenu.
// AXCancel on the menu closes it (CG layer gone); afterwards the held menu element still answers
// role AXMenu while the same hit-test lands on an AXGroup. No AX element is read from a running Logic.
private final class HiddenMenuState: @unchecked Sendable {
    var open = false
    var releaseReads = 0
    var openHits = 0
    var actions: [String] = []
    /// Set once a mode item has been pressed; the read failures below start only then, so the menu
    /// is first observed open through fully readable reads.
    var itemPressed = false
}

private struct HiddenMenuFixture {
    let b = FakeAXRuntimeBuilder()
    let app: AXUIElement, window: AXUIElement, popup: AXUIElement, menu: AXUIElement, background: AXUIElement
    let items: [String: AXUIElement]
    let state = HiddenMenuState()
    static let titles = ["비트 및 프로젝트", "비트 및 시간", "비트", "박자"]

    init() {
        app = b.element(4242); window = b.element(143_002); popup = b.element(143_000)
        menu = b.element(143_001); background = b.element(143_003)
        b.setRole(window, kAXWindowRole as String)
        b.setAttribute(window, kAXTitleAttribute as String, "NativeLogic13-9995.logicx - 트랙")
        b.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/NativeLogic13-9995.logicx")
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        b.setRole(popup, kAXPopUpButtonRole as String)
        b.setAttribute(popup, kAXDescriptionAttribute as String, "표시 모드")
        b.setAttribute(popup, kAXValueAttribute as String, "비트 및 프로젝트")
        b.setAttribute(popup, kAXPositionAttribute as String, axPoint(1076, 56))
        b.setAttribute(popup, kAXSizeAttribute as String, axSize(16, 48))
        b.setActionNames(popup, [kAXShowMenuAction as String, kAXPressAction as String])
        b.setChildren(popup, [])
        b.setRole(menu, kAXMenuRole as String)
        b.setAttribute(menu, kAXParentAttribute as String, popup)
        b.setActionNames(menu, [kAXCancelAction as String])
        b.setRole(background, kAXGroupRole as String)
        var items: [String: AXUIElement] = [:]
        var ordered: [AXUIElement] = []
        for (offset, title) in Self.titles.enumerated() {
            let item = b.element(143_010 + offset)
            b.setRole(item, kAXMenuItemRole as String)
            b.setAttribute(item, kAXTitleAttribute as String, title)
            b.setAttribute(item, kAXEnabledAttribute as String, true)
            b.setAttribute(item, kAXParentAttribute as String, menu)
            b.setActionNames(item, [kAXPressAction as String])
            if offset == 0 { b.setAttribute(item, "AXMenuItemMarkChar", "✓") }
            items[title] = item; ordered.append(item)
        }
        self.items = items
        b.setChildren(menu, ordered)
        b.setChildren(window, [popup])
    }

    /// `menuStaysOpen`: the item press and AXCancel are acknowledged but the menu stays on screen.
    /// `failingAfterPress`: once an item was pressed, this element's attribute read fails -25204 on both
    /// the plain and the status-preserving read path.
    func runtime(
        hitTestReadable: Bool = true, menuStaysOpen: Bool = false, replaceMenu: Bool = false,
        failingAfterPress: (element: AXUIElement, attribute: String)? = nil
    ) -> AXHelpers.Runtime {
        let b = b, popup = popup, menu = menu, background = background, items = items, state = state
        let failingID = failingAfterPress.map { b.elementID($0.element) }, failingAttribute = failingAfterPress?.attribute
        @Sendable func fails(_ element: AXUIElement, _ attribute: String) -> Bool {
            state.itemPressed && failingID == b.elementID(element) && failingAttribute == attribute
        }
        return b.makeAXRuntime(appElement: app, attributeValueHandler: { element, attribute -> AnyObject?? in
            fails(element, attribute) ? Optional<AnyObject?>.some(nil) : nil
        }, attributeValueResultHandler: { element, attribute in
            fails(element, attribute) ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : nil
        }, setAttributeHandler: nil, performActionHandler: { element, action in
            state.actions.append(action)
            if CFEqual(element, popup), action == (kAXShowMenuAction as String) { state.open = true; return true }
            if CFEqual(element, menu), action == (kAXCancelAction as String) {
                if !menuStaysOpen { state.open = false }
                return true
            }
            if action == (kAXPressAction as String), let title = b.attributeValue(element, kAXTitleAttribute as String) as? String {
                b.setAttribute(popup, kAXValueAttribute as String, title)
                for (candidate, item) in items {
                    if candidate == title { b.setAttribute(item, "AXMenuItemMarkChar", "✓") }
                    else { b.removeAttribute(item, "AXMenuItemMarkChar") }
                }
                state.itemPressed = true
                if !menuStaysOpen { state.open = false }
                return true
            }
            return false
        }, elementAtPosition: { _, point in
            guard hitTestReadable else { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
            let inMenu = point.x >= 1077 && point.x <= 1311 && point.y >= 98 && point.y <= 453
            if replaceMenu && state.open && inMenu {
                state.openHits += 1
                if state.openHits > 1 { return .success(background) }
            }
            return .success(state.open && inMenu ? items["비트"] : background)
        })
    }
}

@Test func logic13HiddenDisplayModeMenuSwitchesToBeatsAndLeavesNoMenu() {
    let f = HiddenMenuFixture()
    let runtime = f.runtime()
    let result = ControlBarDisplayMode.selectBeats(in: f.popup, window: f.window, runtime: runtime)
    // The menu must be gone whatever the switch answered: Logic 13 left it on screen (layer 101).
    #expect(!f.state.open)
    guard case .switched(let lease) = result else {
        Issue.record("expected .switched, got \(result)"); return
    }
    #expect(lease.original == "비트 및 프로젝트")
    let restored = ControlBarDisplayMode.restore(lease, window: f.window, popup: f.popup, runtime: runtime)
    #expect(!f.state.open)
    #expect(restored == .restored)
}

/// 13.0.1, 2026-12-30: the display-mode menu, with all its entries, had the group "Transport Display"
/// around the popup as its AXParent, not the popup (LB-243).
@Test(arguments: [true, false])
func logic13MenuOnTheGroupAroundThePopupIsItsMenu(sameGroup: Bool) {
    let f = HiddenMenuFixture()
    let group = f.b.element(143_004), other = f.b.element(143_005)
    f.b.setRole(group, kAXGroupRole as String)
    f.b.setRole(other, kAXGroupRole as String)
    f.b.setAttribute(f.popup, kAXParentAttribute as String, group)
    f.b.setAttribute(f.menu, kAXParentAttribute as String, sameGroup ? group : other)
    let result = ControlBarDisplayMode.selectBeats(in: f.popup, window: f.window, runtime: f.runtime())
    guard sameGroup else {
        if case .switched = result { Issue.record("the menu of another group was used") }
        #expect(!f.state.itemPressed)
        return
    }
    #expect(!f.state.open)
    guard case .switched(let lease) = result else { Issue.record("expected .switched, got \(result)"); return }
    let restored = ControlBarDisplayMode.restore(lease, window: f.window, popup: f.popup, runtime: f.runtime())
    #expect(restored == .restored)
}

@Test func logic13HiddenMenuWithUnreadableHitTestIsNeverCalledAbsent() {
    // A hit-test that cannot read must not be read as "no menu": a menu that may be open is unsettled.
    let f = HiddenMenuFixture()
    let result = ControlBarDisplayMode.selectBeats(in: f.popup, window: f.window, runtime: f.runtime(hitTestReadable: false))
    if case .unavailable = result { Issue.record("unreadable hit-test reported as unavailable: \(result)") }
    if case .switched = result { Issue.record("unreadable hit-test switched: \(result)") }
}

// A failed role or parent read on the hit-tested chain is not an empty traversal.
// The menu stays on screen (as Logic 13 leaves it); once it has been observed open, one read on the
// chain under the hit point fails -25204. Closure must not be certified from that failure.

private func expectMenuNotCertifiedClosed(_ result: ControlBarDisplayMode.Switch, open: Bool) {
    #expect(open, "the fixture menu must still be on screen")
    guard case .unsettled(_, let reason) = result else {
        Issue.record("a menu still on screen was reported closed: \(result)"); return
    }
    #expect(reason == "display_mode_menu_not_closed", "\(reason)")
}

@Test func logic13MenuStillOnScreenWithReadableChainIsNotClosed() {
    // Control: with every read answering, the open menu is seen and the switch reports it unclosed.
    let f = HiddenMenuFixture()
    let result = ControlBarDisplayMode.selectBeats(
        in: f.popup, window: f.window, runtime: f.runtime(menuStaysOpen: true))
    expectMenuNotCertifiedClosed(result, open: f.state.open)
}

@Test func logic13MenuWhoseParentCannotBeReadIsNotCertifiedClosed() {
    let f = HiddenMenuFixture()
    let result = ControlBarDisplayMode.selectBeats(
        in: f.popup, window: f.window,
        runtime: f.runtime(menuStaysOpen: true, failingAfterPress: (f.menu, kAXParentAttribute as String)))
    expectMenuNotCertifiedClosed(result, open: f.state.open)
}

@Test func logic13MenuWhoseRoleCannotBeReadIsNotCertifiedClosed() {
    let f = HiddenMenuFixture()
    let result = ControlBarDisplayMode.selectBeats(
        in: f.popup, window: f.window,
        runtime: f.runtime(menuStaysOpen: true, failingAfterPress: (f.menu, kAXRoleAttribute as String)))
    expectMenuNotCertifiedClosed(result, open: f.state.open)
}

@Test func logic13MenuItemWhoseParentCannotBeReadIsNotCertifiedClosed() {
    // The intermediate link: the hit lands on the "비트" item, whose AXParent is the menu.
    let f = HiddenMenuFixture()
    let item = f.items["비트"]!
    let result = ControlBarDisplayMode.selectBeats(
        in: f.popup, window: f.window,
        runtime: f.runtime(menuStaysOpen: true, failingAfterPress: (item, kAXParentAttribute as String)))
    expectMenuNotCertifiedClosed(result, open: f.state.open)
}

@Test func displayModeWaitsForTrackingAfterAXCancel() {
    let f = HiddenMenuFixture()
    let state = f.state
    var runtime = f.runtime()
    runtime.popupWindowsClear = { _ in
        guard state.actions.last == kAXCancelAction as String else { return true }
        state.releaseReads += 1
        return state.releaseReads > 1
    }
    let mode = ControlBarDisplayMode.checkedMode(in: f.popup, runtime: runtime.stopping(when: { false }))
    #expect(mode == "비트 및 프로젝트")
    #expect(state.releaseReads >= 2)
    #expect(state.actions == [kAXShowMenuAction as String, kAXCancelAction as String])
}

@Test func mixerPopupWaitsForTrackingAndRejectsReplacement() async {
    let f = HiddenMenuFixture()
    let state = f.state
    var runtime = f.runtime()
    runtime.popupWindowsClear = { _ in
        state.releaseReads += 1
        return state.releaseReads > 1
    }
    let popup = AccessibilityChannel.MixerPopup(menu: f.menu, hosts: [f.popup])
    let timing = AccessibilityChannel.MixerPopupTiming(popup: 0.3, poll: 0.001)
    let closed = await popup.close(timing: timing, runtime: runtime)
    #expect(closed)
    #expect(state.releaseReads >= 2)
    let replacement = f.b.element(143_099)
    f.b.setRole(replacement, kAXMenuRole as String)
    f.b.setChildren(f.popup, [replacement])
    let replaced = await popup.close(timing: .init(popup: 0, poll: 0), runtime: runtime)
    #expect(!replaced)
    f.b.setChildren(f.popup, [f.b.element(143_100)]) // unreadable role
    let unreadable = await popup.close(timing: .init(popup: 0, poll: 0), runtime: runtime)
    #expect(!unreadable)
    #expect(state.actions.isEmpty)
}

private final class PopupState: @unchecked Sendable { var windowOpen = true, escapes = 0 }

/// #2048: on macOS 27.2.1 the menu took AXCancel and stayed; Escape closed it.
@Test(arguments: ["menu_stays", "only_the_window_stays", "escape_does_nothing", "another_menu"])
func mixerPopupSendsEscapeOnlyToItsOwnMenuThatIgnoredTheCancel(_ situation: String) async {
    let f = HiddenMenuFixture()
    let b = f.b, state = f.state, host = f.popup, seen = PopupState()
    b.setChildren(host, [f.menu])
    let other = b.element(143_098)
    b.setRole(other, kAXMenuRole as String)
    var runtime = b.makeAXRuntime(appElement: f.app, setAttributeHandler: nil, performActionHandler: { _, action in
        state.actions.append(action)
        if situation == "only_the_window_stays" { b.setChildren(host, []) }
        if situation == "another_menu" { b.setChildren(host, [other]) }
        return true
    })
    runtime.popupWindowsClear = { _ in !seen.windowOpen }
    runtime.escapePopup = { _ in
        seen.escapes += 1
        guard situation != "escape_does_nothing" else { return }
        seen.windowOpen = false
        b.setChildren(host, [])
    }
    let popup = AccessibilityChannel.MixerPopup(menu: f.menu, hosts: [host])
    let closed = await popup.close(timing: .init(popup: 0.05, poll: 0.001), runtime: runtime)
    #expect(state.actions == [kAXCancelAction as String])
    let shouldClose = ["menu_stays", "only_the_window_stays"].contains(situation)
    #expect(closed == shouldClose)
    #expect(seen.escapes == (situation == "another_menu" ? 0 : 1))
}

@Test func displayModeDoesNotPressOrCancelADetachedMenu() {
    let f = HiddenMenuFixture()
    _ = ControlBarDisplayMode.selectBeats(in: f.popup, window: f.window, runtime: f.runtime(replaceMenu: true))
    #expect(f.state.actions == [kAXShowMenuAction as String])
}
