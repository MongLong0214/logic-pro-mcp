@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// `tracks.set_automation` through the strip's own menu: a Mixer with two strips, each with the automation group
/// Logic 13.0 shows ("읽기, 오토메이션이 활성화됨", a checkbox and a list button whose menu hangs under the Mixer).
@Suite("#1906 automation mode by the strip's menu")
struct Issue1906AutomationModeTests {
    private final class Fixture: @unchecked Sendable {
        let b = FakeAXRuntimeBuilder(), app: AXUIElement, mixer: AXUIElement, popUp: AXUIElement, strips: [AXUIElement]
        var acts = true, cancelled = 0, directMenu = false
        var windowOnly = false, systemAlert = false, escapes = 0, focusedPID: pid_t = 4242

        init(names: [String] = ["Bass", "Drums"], items: [String] = ["Read", "Touch", "Latch", "Write"]) {
            let b = self.b
            func make(_ id: Int, _ role: String, _ description: String? = nil, title: String? = nil, children: [AXUIElement] = []) -> AXUIElement {
                let element = b.element(id)
                b.setAttribute(element, kAXRoleAttribute as String, role)
                if let description { b.setAttribute(element, kAXDescriptionAttribute as String, description) }
                if let title { b.setAttribute(element, kAXTitleAttribute as String, title) }
                b.setChildren(element, children)
                return element
            }
            var headers: [AXUIElement] = [], strips: [AXUIElement] = []
            for (i, name) in ["Bass", "Drums"].enumerated() {
                headers.append(make(9100 + i * 10, kAXLayoutItemRole, title: name, children: [make(9101 + i * 10, kAXCheckBoxRole, "음소거")]))
                let group = make(9202 + i * 10, kAXGroupRole, "읽기, 오토메이션이 활성화됨", children: [
                    make(9203 + i * 10, kAXCheckBoxRole, "오토메이션"), make(9204 + i * 10, kAXButtonRole, "목록"),
                ])
                strips.append(make(9201 + i * 10, kAXLayoutItemRole, names[i], children: [make(9205 + i * 10, kAXSliderRole, "볼륨 페이더"), group]))
            }
            self.strips = strips
            mixer = make(9002, kAXGroupRole, "믹서", children: strips)
            b.setAttribute(mixer, kAXIdentifierAttribute as String, AXLocalePolicy.controlBarMixerToggle.canonical)
            // Logic adds a pop-up button to the Mixer while the menu is open; the menu is its child.
            popUp = make(9299, kAXPopUpButtonRole, children: [
                make(9300, kAXMenuRole, children: items.enumerated().map { make(9301 + $0.offset, kAXMenuItemRole, title: $0.element) }),
            ])
            let rail = make(9001, kAXListRole, children: headers)
            b.setAttribute(rail, kAXIdentifierAttribute as String, "Track Headers")
            let window = make(9003, kAXWindowRole, children: [rail, mixer])
            app = b.element(9000)
            b.setAttribute(window, kAXModalAttribute as String, false)
            b.setAttribute(window, kAXSubroleAttribute as String, kAXStandardWindowSubrole as String)
            b.setAttribute(app, kAXMainWindowAttribute as String, window)
            b.setAttribute(app, kAXFocusedWindowAttribute as String, window)
            b.setAttribute(app, kAXWindowsAttribute as String, [window])
        }

        func mode(_ strip: Int) -> String? {
            b.attributeValue(b.element(9202 + strip * 10), kAXDescriptionAttribute as String) as? String
        }

        var runtime: AXLogicProElements.Runtime {
            .init(logicProPID: { 4242 }, ax: b.makeAXRuntime(appElement: app, setAttributeHandler: nil, performActionHandler: { [self] element, action in
                if action == kAXCancelAction as String, CFEqual(element, b.element(9400)) {
                    cancelled += 1
                    b.setChildren(b.element(9003), [b.element(9001), mixer])
                    return true
                }
                if action == kAXCancelAction as String { cancelled += 1; b.setChildren(mixer, strips); return true }
                for strip in 0..<2 where CFEqual(element, b.element(9204 + strip * 10)) {
                    opened = strip
                    if !windowOnly { b.setChildren(mixer, strips + [directMenu ? b.element(9300) : popUp]) }
                    return false   // Logic answers -25204 although its menu is open
                }
                if let title = b.attributeValue(element, kAXTitleAttribute as String) as? String, let opened {
                    if acts { b.setAttribute(b.element(9202 + opened * 10), kAXDescriptionAttribute as String, "\(["Read": "읽기", "Touch": "터치", "Latch": "래치", "Write": "쓰기"][title] ?? title), 오토메이션이 활성화됨") }
                    b.setChildren(mixer, strips)
                }
                return true
            }), onScreenWindowList: { [self] in
                var windows: [[String: Any]] = [[kCGWindowOwnerPID as String: 4242,
                    kCGWindowNumber as String: 1, kCGWindowLayer as String: 0]]
                if systemAlert {
                    windows.insert([kCGWindowOwnerPID as String: 999, kCGWindowNumber as String: 3,
                                    kCGWindowLayer as String: LogicOnScreenWindows.modalPanelLevel], at: 0)
                }
                if windowOnly && opened != nil {
                    windows.append([kCGWindowOwnerPID as String: 4242, kCGWindowNumber as String: 2,
                                    kCGWindowLayer as String: LogicOnScreenWindows.popupMenuLevel])
                }
                return windows
            }, focusedApplicationPID: { [self] in focusedPID })
        }
        private var opened: Int?

        func set(_ index: Int, _ mode: String) async -> [String: Any] {
            sharedJSONObject(await AccessibilityChannel.setAutomationMode(params: ["index": String(index), "mode": mode], runtime: runtime,
                escape: { [self] pid in
                    #expect(pid == 4242)
                    escapes += 1
                    opened = nil
                }, wait: { _, check in check() }).message) ?? [:]
        }
    }

    @Test("the asked track's strip changes, no other, and the strip says it")
    func changes() async {
        let f = Fixture(), reply = await f.set(1, "touch")
        #expect(reply["state"] as? String == "A" && reply["observed_mode"] as? String == "touch", "\(reply)")
        #expect(f.mode(1) == "터치, 오토메이션이 활성화됨" && f.mode(0) == "읽기, 오토메이션이 활성화됨")
    }

    @Test(arguments: [true, false])
    func inaccessiblePopupRequiresKeyboardOwnership(owned: Bool) async {
        let f = Fixture()
        f.windowOnly = true
        if !owned { f.focusedPID = 999 }
        let reply = await f.set(1, "touch")
        #expect(reply["state"] as? String == "C")
        #expect(f.escapes == (owned ? 1 : 0))
        #expect(reply["popup_menu_state"] as? String == (owned ? "dismissed" : "could_not_be_dismissed"))
        #expect(reply["popup_menu_remaining_window_count"] as? Int == (owned ? 0 : 1))
    }

    @Test func aSystemAlertAboveLogicBlocksEvenTargetedEscape() async {
        let f = Fixture()
        f.windowOnly = true
        f.systemAlert = true
        let reply = await f.set(1, "touch")
        #expect(f.escapes == 0)
        #expect(reply["popup_menu_state"] as? String == "could_not_be_dismissed")
    }

    @Test(arguments: ["mixer.set_send_mode_verified", "mixer.set_output_verified", "mixer.set_input_bus_verified",
                      "mixer.get_input_bus_verified", "mixer.set_send_output_verified", "plugin.insert_verified",
                      "plugin.scan_presets", "chord.write", "region.create", "nav.delete_marker",
                      "edit.normalize", "edit.bounce_in_place", "track.duplicate", "track.delete", "edit.undo"])
    func popupGuardCoversOtherMixerOpeners(operation: String) {
        #expect(AccessibilityChannel.PopupWatch.covers(operation))
    }

    @Test func cleanupNeedsEvidenceBeyondOneNewSheetAndNeverAcceptsAReplacement() throws {
        let f = Fixture(), b = f.b
        let window = b.element(9003), rail = b.element(9001), sheet = b.element(9400), other = b.element(9401)
        let watch = try #require(AccessibilityChannel.PanelWatch(owner: window, runtime: f.runtime, kind: .stack))
        for item in [sheet, other] {
            b.setRole(item, kAXSheetRole as String)
            b.setChildren(item, [])
        }
        b.setChildren(window, [rail, f.mixer, sheet, other])
        #expect(!watch.close())
        b.setChildren(window, [rail, f.mixer, sheet])
        #expect(AccessibilityChannel.PanelWatch(owner: window, runtime: f.runtime, kind: .stack) == nil)
        #expect(watch.identified() == nil)
        #expect(!watch.close())
        for (index, item) in [sheet, other].enumerated() {
            let radios = [AXLocalePolicy.folderStackRadio, AXLocalePolicy.summingStackRadio].enumerated().map { i, label in
                let radio = b.element(9500 + 10 * index + i)
                b.setRole(radio, kAXRadioButtonRole as String)
                b.setAttribute(radio, kAXTitleAttribute as String, label.canonical)
                return radio
            }
            b.setChildren(item, radios)
        }
        #expect(watch.identified() != nil)
        b.setChildren(window, [rail, f.mixer, other])
        #expect(!watch.close())
        #expect(f.cancelled == 0)
        b.setChildren(window, [rail, f.mixer, sheet])
        #expect(watch.close())
        #expect(f.cancelled == 1)
    }

    @Test(arguments: ["open-panel", "save-panel"])
    func userFilePanelIsNeverCancelled(identifier: String) throws {
        let f = Fixture(), b = f.b
        let window = b.element(9003), panel = b.element(9400)
        let kinds: [AccessibilityChannel.PanelWatch.Kind] = [.normalize, .bounce, .stack, .midi("/tmp/ours.mid")]
        for kind in kinds {
            b.setAttribute(f.app, kAXWindowsAttribute as String, [window])
            let watch = try #require(AccessibilityChannel.PanelWatch(owner: window, runtime: f.runtime, kind: kind))
            b.setRole(panel, kAXWindowRole as String)
            b.setAttribute(panel, kAXTitleAttribute as String, "Open")
            b.setAttribute(panel, kAXIdentifierAttribute as String, identifier)
            b.setAttribute(panel, kAXSubroleAttribute as String, kAXDialogSubrole as String)
            b.setChildren(panel, [])
            b.setAttribute(f.app, kAXWindowsAttribute as String, [window, panel])
            #expect(watch.identified() == nil)
            #expect(!watch.close())
            #expect(watch.unclosed() == ["Open"])
            #expect(f.cancelled == 0)
        }
    }

    @Test func importNeedsItsOwnPathEvenWithTheRightTitleAndCommitButton() throws {
        let f = Fixture(), b = f.b
        let window = b.element(9003), panel = b.element(9400), sheet = b.element(9401)
        let field = b.element(9402), button = b.element(9403)
        let watch = try #require(AccessibilityChannel.PanelWatch(owner: window, runtime: f.runtime, kind: .midi("/ours.mid")))
        b.setRole(panel, kAXWindowRole as String)
        b.setAttribute(panel, kAXIdentifierAttribute as String, "open-panel")
        b.setAttribute(panel, kAXTitleAttribute as String, AXLocalePolicy.midiImportPanelTitle.canonical)
        b.setRole(button, kAXButtonRole as String)
        b.setAttribute(button, kAXIdentifierAttribute as String, "OKButton")
        b.setAttribute(button, kAXTitleAttribute as String, AXLocalePolicy.midiImportCommitButton.canonical)
        b.setRole(sheet, kAXSheetRole as String)
        b.setRole(field, kAXTextFieldRole as String)
        b.setAttribute(field, kAXIdentifierAttribute as String, "PathTextField")
        b.setChildren(sheet, [field])
        b.setChildren(panel, [button, sheet])
        b.setAttribute(f.app, kAXWindowsAttribute as String, [window, panel])
        b.setAttribute(field, kAXValueAttribute as String, "/theirs.mid")
        #expect(watch.identified() == nil)
        #expect(!watch.close())
        b.setAttribute(field, kAXValueAttribute as String, "/ours.mid")
        #expect(watch.identified() != nil)
        b.setAttribute(field, kAXValueAttribute as String, "/theirs.mid")
        #expect(!watch.close())
        #expect(f.cancelled == 0)
    }

    @Test func directMixerMenuIsUsedAndClosed() async {
        let f = Fixture()
        f.directMenu = true
        let reply = await f.set(1, "touch")
        #expect(reply["state"] as? String == "A")
        #expect(f.mode(1) == "터치, 오토메이션이 활성화됨")
        let absent = Fixture(items: ["Read"])
        absent.directMenu = true
        _ = await absent.set(1, "touch")
        #expect(absent.cancelled == 1)
    }

    @Test("a mode that is on already opens nothing")
    func already() async throws {
        let f = Fixture(), reply = await f.set(0, "read")
        let wrote = try #require(reply["write_attempted"] as? Bool)
        #expect(!wrote, "\(reply)")
        #expect(reply["state"] as? String == "A", "\(reply)")
        #expect(f.b.allActionCalls.isEmpty)
    }

    @Test("a press that changed nothing is not reported as done")
    func nothingHappened() async {
        let f = Fixture(); f.acts = false
        #expect(await f.set(0, "write")["state"] as? String == "B")
    }

    @Test("a mode the menu does not offer closes the menu again")
    func notOffered() async throws {
        let f = Fixture(items: ["Read", "Touch"]), reply = await f.set(0, "latch")
        let wrote = try #require(reply["write_attempted"] as? Bool)
        #expect(!wrote, "\(reply)")
        let closed = reply["popup_ax_absence_observed"] as? Bool
        do {
            let held = closed == true
            #expect(held)
        }
        #expect(reply["state"] as? String == "C" && f.cancelled == 1, "\(reply)")
    }

    @Test("strips that are not the tracks' own are left alone")
    func otherStrips() async {
        let f = Fixture(names: ["Drums", "Bass"])
        #expect(await f.set(0, "touch")["state"] as? String == "C" && f.b.allActionCalls.isEmpty)
    }

    @Test("the group's words name one mode or none", arguments: [
        ("Read, automation enabled", AutomationMode.read), ("터치, 오토메이션이 활성화됨", .touch), ("Trim-Touch, automation enabled", nil), ("", nil),
    ] as [(String, AutomationMode?)])
    func words(text: String, mode: AutomationMode?) {
        #expect(AccessibilityChannel.automationMode(named: text) == mode)
    }
}
