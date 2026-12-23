@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// A wrong plug-in insert is undone by one press of Edit > Undo, and only when the opened menu shows
/// a plug-in insert there.
@Suite("Undo of a plug-in insert")
struct PluginInsertUndoTests {
    private final class Fixture: @unchecked Sendable {
        let b = FakeAXRuntimeBuilder()
        let app: AXUIElement, edit: AXUIElement, undo: AXUIElement, menu: AXUIElement
        /// The menu session of Logic (LB-155): AXCancel on the title answers 0 and leaves it running.
        let session = MutableBox(false)
        var menuTakesCancel = true
        let presses = MutableBox(0)
        let openTitle: String

        /// `closed` is what the entry reads before the menu has been opened, `open` after.
        init(closed: String, open: String, enabled: Bool = true) {
            app = b.element(1); edit = b.element(3); undo = b.element(5); openTitle = open
            let bar = b.element(2)
            menu = b.element(4)
            b.setAttribute(app, kAXMenuBarAttribute as String, bar)
            b.setChildren(bar, [edit]); b.setChildren(edit, [menu]); b.setChildren(menu, [undo])
            b.setRole(edit, kAXMenuBarItemRole as String); b.setRole(menu, kAXMenuRole as String)
            b.setRole(undo, kAXMenuItemRole as String)
            b.setAttribute(edit, kAXTitleAttribute as String, "Edit")
            b.setAttribute(edit, kAXSelectedAttribute as String, false)
            b.setAttribute(undo, kAXTitleAttribute as String, closed)
            b.setAttribute(undo, kAXEnabledAttribute as String, enabled)
        }

        var runtime: AXLogicProElements.Runtime {
            b.makeLogicRuntime(appElement: app, setAttributeHandler: nil, performActionHandler: { [self] element, action in
                if CFEqual(element, edit), action == kAXPressAction as String {
                    b.setAttribute(edit, kAXSelectedAttribute as String, true)
                    b.setAttribute(undo, kAXTitleAttribute as String, openTitle)
                    session.value = true
                    b.setAttribute(menu, kAXSizeAttribute as String, axSize(332, 807))
                    return true
                }
                if CFEqual(element, edit), action == kAXCancelAction as String {
                    b.setAttribute(edit, kAXSelectedAttribute as String, false); return true
                }
                if CFEqual(element, menu), action == kAXCancelAction as String {
                    b.setAttribute(edit, kAXSelectedAttribute as String, false)
                    if menuTakesCancel { session.value = false; b.setAttribute(menu, kAXSizeAttribute as String, axSize(0, 0)) }
                    return true
                }
                // Logic answers a press that worked with an error (#1991).
                if CFEqual(element, undo) {
                    presses.value += 1; session.value = false; b.setAttribute(edit, kAXSelectedAttribute as String, false)
                }
                return false
            })
        }
        var menuIsOpen: Bool { b.attributeValue(edit, kAXSelectedAttribute as String) as? Bool ?? true }
    }

    @Test func aPressThatAnsweredAnErrorIsNotFollowedByAnotherUndo() async {
        let f = Fixture(closed: "Undo", open: "Undo Insert Plug-in in Channel Strip")
        #expect(await AccessibilityChannel.undoPluginInsert(runtime: f.runtime) == .pressed)
        #expect(f.presses.value == 1)
    }

    @Test func theUsersOwnActionOnTopIsLeftAloneAlsoWhenTheClosedMenuNamesAnInsert() async {
        let f = Fixture(closed: "Undo Insert Plug-in in Channel Strip", open: "Undo Delete")
        let undo = await AccessibilityChannel.undoPluginInsert(runtime: f.runtime)
        #expect(undo == .refused("undo_entry_is_not_a_plugin_insert"))
        #expect(f.presses.value == 0)
        #expect(!f.menuIsOpen)
        #expect(!f.session.value, "Logic is still in the menu")
    }

    @Test func aMenuThatDoesNotCloseIsNamed() async {
        let f = Fixture(closed: "Undo", open: "Undo Delete")
        f.menuTakesCancel = false
        #expect(await AccessibilityChannel.undoPluginInsert(runtime: f.runtime) == .refused("edit_menu_left_open"))
        #expect(f.presses.value == 0)
    }

    @Test func aDisabledEntryIsNotPressed() async {
        let f = Fixture(closed: "Undo", open: "Undo Insert Plug-in in Channel Strip", enabled: false)
        #expect(await AccessibilityChannel.undoPluginInsert(runtime: f.runtime) == .refused("undo_entry_is_not_a_plugin_insert"))
        #expect(f.presses.value == 0)
    }
}
