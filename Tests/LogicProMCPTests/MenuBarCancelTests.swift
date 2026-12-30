@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// The View menu the Mixer reveal opens, closed again through its AXMenu.
///
/// AXCancel on the title answers 0 and the title reads unselected, but Logic stays in the menu's event loop
/// and answers nobody until it is restarted (LB-155). The fake does the same.
@Suite("A menu-bar menu is cancelled on the menu, never on its title")
struct MenuBarCancelTests {
    private final class Fixture: @unchecked Sendable {
        enum Item: CaseIterable { case missing, disabled, pressFails }
        let b = FakeAXRuntimeBuilder()
        let app: AXUIElement, view: AXUIElement, menu: AXUIElement, item: AXUIElement
        let session = MutableBox(false), opens = MutableBox(0), keys = MutableBox(0)
        var menuTakesCancel = true
        var revealOnFailedPress = false
        var menuClock: LateMenuClock?
        var cancelSleep = false
        /// Logic answers an error to the press on the title and opens the menu; or another window comes to the front.
        var titleAnswersError = false, windowGoesAway = false
        let keysIntoMenu = MutableBox(0)

        init(_ kind: Item) {
            app = b.element(1); view = b.element(4); menu = b.element(5); item = b.element(6)
            let window = b.element(2), bar = b.element(3)
            b.setAttribute(app, kAXWindowsAttribute as String, [window])
            b.setAttribute(app, kAXMainWindowAttribute as String, window)
            b.setAttribute(app, kAXMenuBarAttribute as String, bar)
            b.setRole(window, kAXWindowRole as String)
            b.setAttribute(window, kAXTitleAttribute as String, "P - Tracks")
            b.setRole(bar, kAXMenuBarRole as String); b.setRole(view, kAXMenuBarItemRole as String)
            b.setRole(menu, kAXMenuRole as String); b.setRole(item, kAXMenuItemRole as String)
            b.setAttribute(view, kAXTitleAttribute as String, "View")
            b.setAttribute(view, kAXSelectedAttribute as String, false)
            b.setAttribute(item, kAXTitleAttribute as String, kind == .missing ? "Something Else" : "Show Mixer")
            b.setAttribute(item, kAXEnabledAttribute as String, kind != .disabled)
            b.setAttribute(menu, kAXSizeAttribute as String, axSize(0, 0))
            b.setChildren(bar, [view]); b.setChildren(view, [menu]); b.setChildren(menu, [item])
        }

        func runtime() -> AXLogicProElements.Runtime {
            let ax = b.makeAXRuntime(appElement: app, setAttributeHandler: nil, performActionHandler: { [self] element, action in
                if CFEqual(element, view), action == kAXPressAction as String {
                    opens.value += 1; session.value = true
                    menuClock?.expire()
                    if cancelSleep { withUnsafeCurrentTask { $0?.cancel() } }
                    b.setAttribute(menu, kAXSizeAttribute as String, axSize(313, 436))
                    b.setAttribute(view, kAXSelectedAttribute as String, true)
                    if windowGoesAway { b.setAttribute(app, kAXWindowsAttribute as String, [AXUIElement]()) }
                    return !titleAnswersError
                }
                if revealOnFailedPress, CFEqual(element, item), action == kAXPressAction as String {
                    let mixer = b.element(7)
                    b.setRole(mixer, kAXGroupRole as String)
                    b.setAttribute(mixer, kAXIdentifierAttribute as String, "Mixer")
                    let strips = [b.element(8), b.element(9)]
                    for strip in strips { b.setRole(strip, kAXLayoutItemRole as String) }
                    b.setChildren(mixer, strips)
                    b.setChildren(b.element(2), [mixer])
                    b.setAttribute(view, kAXSelectedAttribute as String, false)
                    b.setAttribute(menu, kAXSizeAttribute as String, axSize(0, 0))
                    session.value = false
                    return false
                }
                if CFEqual(element, view), action == kAXCancelAction as String {
                    b.setAttribute(view, kAXSelectedAttribute as String, false)
                    return true
                }
                if CFEqual(element, menu), action == kAXCancelAction as String {
                    b.setAttribute(view, kAXSelectedAttribute as String, false)
                    if menuTakesCancel { session.value = false; b.setAttribute(menu, kAXSizeAttribute as String, axSize(0, 0)) }
                    return true
                }
                return false
            })
            return AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: ax, executeAppleScript: { _ in .error("unused") })
        }

        func reveal() async -> AccessibilityChannel.MixerRevealResult {
            let runtime = runtime()
            let actuators = AccessibilityChannel.MenuClickActuators(
                activateLogic: { true }, postKeyEvent: { [self] _, _, _ in
                    keys.value += 1
                    if session.value { keysIntoMenu.value += 1 }
                    return false
                }, raiseMixerWindow: { true })
            return await AccessibilityChannel.ensureMixerAreaVisibleForInventory(runtime: runtime, actuators: actuators).result
        }
    }

    @Test func interruptedFailedPressReadsRevealedMixerWithoutAnotherKey() async {
        let f = Fixture(.pressFails)
        f.revealOnFailedPress = true
        let trace = OperationTraceContext(menuChoiceRefusal: { _, _ in
            f.b.allActionCalls.contains(where: { $0.elementID == f.b.elementID(f.item) }) ? .operationTimeout : nil
        }, menuReadbackDeadline: { _ in nil })
        let result = await OperationTraceContext.$current.withValue(trace) { await f.reveal() }
        #expect(result.mixerVisible)
        #expect(f.keys.value == 0)
        #expect(f.opens.value == 1)
    }

    @Test(arguments: ["mixer", "library", "project", "cancelled_sleep"])
    func expiryClosesOnlyTheOpenedMenu(path: String) async {
        let f = Fixture(.pressFails), clock = LateMenuClock()
        f.cancelSleep = path == "cancelled_sleep"
        if !f.cancelSleep { f.menuClock = clock }
        let task = Task {
            await OperationTraceContext.$current.withValue(clock.context) {
                switch path {
                case "mixer":
                    _ = await f.reveal()
                case "library":
                    f.b.setAttribute(f.item, kAXTitleAttribute as String, "Show Library")
                    await AccessibilityChannel.openLibraryPanelViaKeyCommand(runtime: f.runtime())
                default:
                    f.b.setAttribute(f.app, kAXWindowsAttribute as String, [AXUIElement]())
                    f.b.setAttribute(f.view, kAXTitleAttribute as String, "File")
                    f.b.setAttribute(f.item, kAXTitleAttribute as String, "New")
                    let result = await AccessibilityChannel.createEmptyProjectFromQualifiedState(runtime: f.runtime())
                    do {
                        let held = sharedJSONObject(result.message)?["write_attempted"] as? Bool == false
                        #expect(held)
                    }
                }
            }
        }
        await task.value
        do {
            let held = f.opens.value == 1 && !f.session.value
            #expect(held)
        }
        #expect(f.keys.value == 0)
        #expect(f.b.allActionCalls.map { $0.elementID } == [f.b.elementID(f.view), f.b.elementID(f.menu)])
    }

    @Test(arguments: Fixture.Item.allCases)
    private func theRevealLeavesNoMenuSessionBehind(kind: Fixture.Item) async {
        let f = Fixture(kind)
        _ = await f.reveal()
        #expect(f.opens.value > 0, "control: the menu was opened")
        #expect(!f.session.value, "Logic is still in the menu")
    }

    @Test(arguments: Fixture.Item.allCases)
    private func aMenuWhosePressAnsweredAnErrorIsClosed(kind: Fixture.Item) async {
        let f = Fixture(kind)
        f.titleAnswersError = true
        _ = await f.reveal()
        #expect(f.opens.value > 0, "control: the menu was opened")
        #expect(!f.session.value, "Logic is still in the menu")
        #expect(f.keysIntoMenu.value == 0, "a key was sent into the open menu")
    }

    @Test(arguments: Fixture.Item.allCases)
    private func aMenuIsClosedWhenItsWindowIsNoLongerInFront(kind: Fixture.Item) async {
        let f = Fixture(kind)
        f.windowGoesAway = true
        _ = await f.reveal()
        #expect(f.opens.value == 1)
        #expect(!f.session.value, "Logic is still in the menu")
    }

    @Test(arguments: Fixture.Item.allCases)
    private func aMenuThatDoesNotCloseEndsTheReveal(kind: Fixture.Item) async {
        let f = Fixture(kind)
        f.menuTakesCancel = false
        let result = await f.reveal()
        #expect(f.opens.value == 1, "the title was pressed again")
        #expect(f.keys.value == 0, "a key was sent into the open menu")
        #expect(result.strategies.last == "view_menu_left_open")
        #expect(!result.mixerVisible)
    }
}
