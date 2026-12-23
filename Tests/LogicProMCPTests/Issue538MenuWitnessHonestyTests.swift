@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

@Suite("Issue #538 — stray-menu witness honesty")
struct Issue538MenuWitnessHonestyTests {

    @Test("an accepted cancel with a gone menu reports observations, not causation")
    func acceptedCancelGoneMenuIsNotPerformed() async {
        let fixture = makeMenuFixture(cancelAccepted: true, menuGoneAfterCancel: true)

        let outcome = await AccessibilityChannel.reconcilePreflight(
            runtime: fixture.runtime,
            witnessAttempts: 1,
            witnessDelayNanoseconds: 0
        )

        // Mutation `menu-close-causation`: restore the accepted-cancel plus
        // gone-witness `performed` conjunction. Another actor can close the
        // menu before the bound target is polled.
        #expect(!outcome.performed)
        #expect(outcome.actionAttempted)
        #expect(fixture.state.isAttempted(), "the menu itself was cancelled")
    }

    @Test("an accepted cancel with a persistent menu is not performed")
    func acceptedCancelPersistentMenuIsNotPerformed() async {
        let fixture = makeMenuFixture(cancelAccepted: true, menuGoneAfterCancel: false)

        let outcome = await AccessibilityChannel.reconcilePreflight(
            runtime: fixture.runtime,
            witnessAttempts: 1,
            witnessDelayNanoseconds: 0
        )

        #expect(
            !outcome.performed,
            "Mutation caught: replace `actionAccepted && summary.observedGone` with `actionAccepted`; an accepted cancel while the menu remains selected would become performed."
        )
    }

    @Test("a rejected cancel with a gone menu is not performed")
    func rejectedCancelGoneMenuIsNotPerformed() async {
        let fixture = makeMenuFixture(cancelAccepted: false, menuGoneAfterCancel: true)

        let outcome = await AccessibilityChannel.reconcilePreflight(
            runtime: fixture.runtime,
            witnessAttempts: 1,
            witnessDelayNanoseconds: 0
        )

        #expect(
            !outcome.performed,
            "Mutation caught: remove `actionAccepted &&` and use only `summary.observedGone`; a rejected cancel with an independently closed menu would become performed."
        )
    }
}

private final class MenuCancelState: @unchecked Sendable {
    private let lock = NSLock()
    private var attempted = false

    func markAttempted() {
        lock.lock()
        attempted = true
        lock.unlock()
    }

    func isAttempted() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return attempted
    }
}

private struct MenuFixture {
    let runtime: AXLogicProElements.Runtime
    let state: MenuCancelState
}

private func makeMenuFixture(
    cancelAccepted: Bool,
    menuGoneAfterCancel: Bool
) -> MenuFixture {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(1)
    let window = builder.element(2)
    let menuBar = builder.element(3)
    let menuItem = builder.element(4)
    let menu = builder.element(5)
    let state = MenuCancelState()
    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setAttribute(app, kAXMenuBarAttribute as String, menuBar)
    builder.setChildren(menuBar, [menuItem])
    builder.setChildren(menuItem, [menu])
    builder.setAttribute(menu, kAXRoleAttribute as String, kAXMenuRole as String)

    let runtime = builder.makeLogicRuntime(
        appElement: app,
        attributeValueHandler: { element, attribute in
            guard CFEqual(element, menuItem), attribute == (kAXSelectedAttribute as String) else { return nil }
            let isGone = state.isAttempted() && menuGoneAfterCancel
            return .some(NSNumber(value: !isGone))
        },
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            guard CFEqual(element, menu), action == kAXCancelAction as String else { return false }
            state.markAttempted()
            return cancelAccepted
        },
        executeAppleScript: { _ in
            Issue.record("a menu is closed through its own element, not by a key")
            return .error("no script expected")
        }
    )
    return MenuFixture(runtime: runtime, state: state)
}
