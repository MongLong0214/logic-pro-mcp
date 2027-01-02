@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #2048, findings 4 and 5 of an outside tester (Logic 13.0.1 Creator Studio, French, macOS 27.3.1).
///
/// The geometry cannot be produced on a Mac with macOS 26.3, where a pop-up menu's window has the menu's own frame.
/// These tests carry the numbers measured there: a 467 x 350 pt window around a 317 x 200 pt AXMenu, 75 pt on each side.
@Suite("#2048 menu windows, automation titles and a bus with a source")
struct Issue2048MenuWindowTests {
    static let menu = CGRect(x: 95, y: 175, width: 317, height: 200)
    static let window273 = CGRect(x: 20, y: 100, width: 467, height: 350)

    @Test("A menu window holds its menu with one margin on all sides, up to the limit", arguments: [
        ("macOS 26.3: the menu's own frame", menu, true),
        ("macOS 27.3.1: 75 pt on every side", window273, true),
        ("at the limit", menu.insetBy(dx: -100, dy: -100), true),
        ("past the limit", menu.insetBy(dx: -101, dy: -101), false),
        ("one point off centre", window273.offsetBy(dx: 1, dy: 0), false),
        ("wider than tall margins", menu.insetBy(dx: -75, dy: -60), false),
        ("smaller than the menu", menu.insetBy(dx: 10, dy: 10), false),
        ("another place", CGRect(x: 600, y: 100, width: 467, height: 350), false),
    ] as [(String, CGRect, Bool)])
    func windowHoldsMenu(_ name: String, _ window: CGRect, _ expected: Bool) {
        let held = LogicOnScreenWindows.window(window, holdsMenuAt: Self.menu.origin, size: Self.menu.size)
        if expected { #expect(held, "\(name)") } else { #expect(!held, "\(name)") }
    }

    @Test func anUnreadMenuFrameHoldsNothing() {
        let noOrigin = LogicOnScreenWindows.window(Self.window273, holdsMenuAt: nil, size: Self.menu.size)
        let noSize = LogicOnScreenWindows.window(Self.window273, holdsMenuAt: Self.menu.origin, size: nil)
        let empty = LogicOnScreenWindows.window(Self.window273, holdsMenuAt: Self.menu.origin, size: .zero)
        #expect(!noOrigin)
        #expect(!noSize)
        #expect(!empty)
    }

    // MARK: the native reader (outputs, inputs, automation)

    @Test("The native reader takes the 27.3.1 window and still refuses a second popup beside it",
          arguments: ["one", "second_popup", "off_centre"])
    func nativeReaderTakesTheMeasuredWindow(_ scene: String) throws {
        let f = try Issue291PhysicalStripReferenceTests.Fixture()
        defer { f.removeBundle() }
        let wrapper = f.b.element(2_048_870), item = f.b.element(2_048_871)
        f.b.setAttribute(f.app, kAXFrontmostAttribute as String, true)
        f.b.setRole(wrapper, kAXPopUpButtonRole as String)
        f.b.setAttribute(wrapper, kAXParentAttribute as String, f.mixer)
        f.b.setAttribute(wrapper, kAXWindowAttribute as String, f.window)
        f.b.setChildren(wrapper, [f.root])
        f.b.setAttribute(f.root, kAXParentAttribute as String, wrapper)
        f.b.setRole(f.root, kAXMenuRole as String)
        f.b.setFrame(f.root, x: Self.menu.minX, y: Self.menu.minY, width: Self.menu.width, height: Self.menu.height)
        f.b.setRole(item, kAXMenuItemRole as String)
        f.b.setAttribute(item, kAXParentAttribute as String, f.root)
        f.b.setChildren(f.root, [item])
        final class Points: @unchecked Sendable { var hit: [CGPoint] = [] }
        let points = Points()
        f.outputHitTest = { _, point in points.hit.append(point); return .success(item) }
        let ours = scene == "off_centre" ? Self.window273.offsetBy(dx: 1, dy: 0) : Self.window273
        var windows: [[String: Any]] = [
            [kCGWindowOwnerPID as String: f.pid, kCGWindowNumber as String: 291_900, kCGWindowLayer as String: 0],
            [kCGWindowOwnerPID as String: f.pid, kCGWindowNumber as String: 291_901,
             kCGWindowLayer as String: LogicOnScreenWindows.popupMenuLevel,
             kCGWindowBounds as String: ours.dictionaryRepresentation]]
        if scene == "second_popup" {
            windows.append([kCGWindowOwnerPID as String: f.pid, kCGWindowNumber as String: 291_902,
                            kCGWindowLayer as String: LogicOnScreenWindows.popupMenuLevel,
                            kCGWindowBounds as String: Self.window273.offsetBy(dx: 500, dy: 0).dictionaryRepresentation])
        }
        f.popupWindowsOverride = windows
        let physical = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer, strip: f.strips[0],
                                                   document: f.bundle.absoluteString)
        let observed = AccessibilityChannel.NativeOutputReadPopup.read(physical: physical, app: f.app, pid: f.pid, runtime: f.logic)
        if scene == "one" {
            #expect(observed != nil)
            // The hit-test only finds the object, at the window's centre, which is the menu's.
            #expect(points.hit == [CGPoint(x: Self.menu.midX, y: Self.menu.midY)])
        } else {
            #expect(observed == nil)
        }
        #expect(f.mutations.isEmpty)
    }

    // MARK: the top-level output menu (outputs, sends, inputs)

    @Test("A top-level output menu in the 27.3.1 window is read and closed; a second popup is refused",
          arguments: ["one", "second_popup"])
    func topLevelOutputMenuInTheMeasuredWindow(_ scene: String) async throws {
        final class Probe: @unchecked Sendable { var promoted = false; var closed = false }
        let f = try Issue291PhysicalStripReferenceTests.Fixture()
        defer { f.removeBundle() }
        let echo = f.b.element(2_048_850), parent = f.b.element(2_048_851)
        let submenu = f.b.element(2_048_852), stereo = f.b.element(2_048_853)
        for (node, title) in [(echo, "Stereo Output"), (parent, "Output"), (stereo, "Stereo Output")] {
            f.b.setRole(node, kAXMenuItemRole as String)
            f.b.setAttribute(node, kAXTitleAttribute as String, title)
            f.b.setChildren(node, [])
        }
        f.b.setAttribute(echo, "AXMenuItemMarkChar", "✓")
        f.b.setAttribute(stereo, "AXMenuItemMarkChar", "✓")
        f.b.setRole(submenu, kAXMenuRole as String)
        f.b.setChildren(submenu, [stereo])
        f.b.setChildren(parent, [submenu])
        f.b.setChildren(f.root, [echo, parent])
        f.b.setAttribute(f.app, kAXFrontmostAttribute as String, true)
        f.b.setChildren(f.app, [f.window])
        f.b.setAttribute(f.root, kAXParentAttribute as String, f.app)
        f.b.setFrame(f.root, x: Self.menu.minX, y: Self.menu.minY, width: Self.menu.width, height: Self.menu.height)
        f.popupFrame = Self.window273
        let probe = Probe()
        f.onChildrenResultRead = { node in
            if CFEqual(node, f.mixer), !f.mutations.isEmpty, !probe.promoted {
                probe.promoted = true
                f.b.setChildren(f.mixer, f.strips)
                f.b.setChildren(f.app, [f.window, f.root])
                if scene == "second_popup" {
                    f.popupWindowsOverride = [
                        [kCGWindowOwnerPID as String: f.pid, kCGWindowNumber as String: 291_900, kCGWindowLayer as String: 0],
                        [kCGWindowOwnerPID as String: f.pid, kCGWindowNumber as String: 291_901,
                         kCGWindowLayer as String: LogicOnScreenWindows.popupMenuLevel,
                         kCGWindowBounds as String: Self.window273.dictionaryRepresentation],
                        [kCGWindowOwnerPID as String: f.pid, kCGWindowNumber as String: 291_902,
                         kCGWindowLayer as String: LogicOnScreenWindows.popupMenuLevel,
                         kCGWindowBounds as String: Self.window273.dictionaryRepresentation]]
                }
            }
            if CFEqual(node, f.app),
               f.mutations.contains(where: { CFEqual($0.0, f.root) && $0.1 == kAXCancelAction as String }), !probe.closed {
                probe.closed = true
                f.b.setChildren(f.app, [f.window])
            }
        }
        f.attributeReadResult = { node, attribute in
            guard probe.promoted, !probe.closed, CFEqual(node, f.outputs[0]),
                  attribute == kAXDescriptionAttribute as String else { return nil }
            return .failure(.init(raw: AXError.cannotComplete.rawValue))
        }
        let binding = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer, strip: f.strips[0],
                                                  document: f.bundle.absoluteString)
        let result = await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true)) {
            await AXMixerStripBinding.$current.withValue(binding) {
                await AccessibilityChannel.getOutputVerified(params: [:], runtime: f.logic, timing: .immediate)
            }
        }
        let body = try #require(sharedJSONObject(result.message))
        #expect(probe.promoted)
        if scene == "one" {
            #expect(body["state"] as? String == "A", "\(body)")
            #expect((body["current_output"] as? [String: Any])?["kind"] as? String == "stereo_output")
            #expect(body["popup_menu_state"] as? String == "closed")
        } else {
            #expect(body["state"] as? String == "C", "\(body)")
            #expect(body["current_output"] == nil)
        }
        #expect(!f.mutations.contains { CFEqual($0.0, f.pair) && $0.1 == kAXPressAction as String })
    }

    // MARK: set_automation through the native popup

    /// A Mixer of two strips whose automation menu Logic does not list under the Mixer, the group or the application:
    /// only the native reader finds it, as on the tester's Mac. The titles are what the tester's French Logic showed.
    private final class AutomationFixture: @unchecked Sendable {
        let b = FakeAXRuntimeBuilder()
        let pid: pid_t = 4242
        let app: AXUIElement, window: AXUIElement, mixer: AXUIElement, wrapper: AXUIElement, menu: AXUIElement
        var strips: [AXUIElement] = [], items: [AXUIElement] = []
        var opened: Int?, second = false, escapes = 0, behind = false
        var window273 = Issue2048MenuWindowTests.window273

        init(titles: [String] = ["Read", "Touch", "Latch", "Write", "Ajuster", "Relatif"]) {
            let b = self.b
            func make(_ id: Int, _ role: String, _ description: String? = nil, title: String? = nil,
                      children: [AXUIElement] = []) -> AXUIElement {
                let element = b.element(id)
                b.setAttribute(element, kAXRoleAttribute as String, role)
                if let description { b.setAttribute(element, kAXDescriptionAttribute as String, description) }
                if let title { b.setAttribute(element, kAXTitleAttribute as String, title) }
                b.setChildren(element, children)
                return element
            }
            var headers: [AXUIElement] = []
            for (i, name) in ["Bass", "Drums"].enumerated() {
                headers.append(make(9100 + i * 10, kAXLayoutItemRole, title: name, children: [make(9101 + i * 10, kAXCheckBoxRole, "음소거")]))
                let group = make(9202 + i * 10, kAXGroupRole, "읽기, 오토메이션이 활성화됨", children: [
                    make(9203 + i * 10, kAXCheckBoxRole, "오토메이션"), make(9204 + i * 10, kAXButtonRole, "목록"),
                ])
                b.setAttribute(b.element(9203 + i * 10), kAXValueAttribute as String, NSNumber(value: 1))
                b.setFrame(group, x: 20 + CGFloat(i) * 80, y: 500, width: 66, height: 22)
                strips.append(make(9201 + i * 10, kAXLayoutItemRole, name, children: [make(9205 + i * 10, kAXSliderRole, "볼륨 페이더"), group]))
            }
            mixer = make(9002, kAXGroupRole, "믹서", children: strips)
            b.setFrame(mixer, x: 0, y: 400, width: 400, height: 300)
            b.setAttribute(mixer, kAXIdentifierAttribute as String, AXLocalePolicy.controlBarMixerToggle.canonical)
            items = titles.enumerated().map { make(9301 + $0.offset, kAXMenuItemRole, title: $0.element) }
            menu = make(9300, kAXMenuRole, children: items)
            wrapper = make(9299, kAXPopUpButtonRole, children: [menu])
            for item in items { b.setAttribute(item, kAXParentAttribute as String, menu) }
            b.setAttribute(menu, kAXParentAttribute as String, wrapper)
            b.setFrame(menu, x: Issue2048MenuWindowTests.menu.minX, y: Issue2048MenuWindowTests.menu.minY,
                       width: Issue2048MenuWindowTests.menu.width, height: Issue2048MenuWindowTests.menu.height)
            b.setAttribute(wrapper, kAXParentAttribute as String, mixer)
            let rail = make(9001, kAXListRole, children: headers)
            b.setAttribute(rail, kAXIdentifierAttribute as String, "Track Headers")
            window = make(9003, kAXWindowRole, children: [rail, mixer])
            b.setAttribute(wrapper, kAXWindowAttribute as String, window)
            app = b.element(9000)
            b.setAttribute(app, kAXRoleAttribute as String, kAXApplicationRole as String)
            b.setAttribute(app, kAXFrontmostAttribute as String, true)
            b.setChildren(app, [window])
            b.setAttribute(window, kAXModalAttribute as String, false)
            b.setAttribute(window, kAXSubroleAttribute as String, kAXStandardWindowSubrole as String)
            b.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/Issue2048.logicx")
            b.setAttribute(app, kAXMainWindowAttribute as String, window)
            b.setAttribute(app, kAXFocusedWindowAttribute as String, window)
            b.setAttribute(app, kAXWindowsAttribute as String, [window])
        }

        func mode(_ strip: Int) -> String? {
            b.attributeValue(b.element(9202 + strip * 10), kAXDescriptionAttribute as String) as? String
        }

        var runtime: AXLogicProElements.Runtime {
            .init(logicProPID: { [self] in pid }, ax: b.makeAXRuntime(appElement: app, setAttributeHandler: nil,
                performActionHandler: { [self] element, action in
                    if action == kAXCancelAction as String { opened = nil; return true }
                    for strip in 0..<2 where CFEqual(element, b.element(9204 + strip * 10)) {
                        opened = strip
                        return false   // Logic answers -25204 although its menu is open
                    }
                    if let opened, let title = b.attributeValue(element, kAXTitleAttribute as String) as? String {
                        b.setAttribute(b.element(9202 + opened * 10), kAXDescriptionAttribute as String, "\(title), 오토메이션이 활성화됨")
                        self.opened = nil
                    }
                    return true
                }, elementAtPosition: { [self] _, point in
                    guard opened != nil, window273.contains(point) else { return .success(nil) }
                    return .success(items[items.count / 2])
                }), onScreenWindowList: { [self] in
                var windows: [[String: Any]] = [[kCGWindowOwnerPID as String: pid, kCGWindowNumber as String: 1,
                                                 kCGWindowLayer as String: 0]]
                if opened != nil {
                    windows.append([kCGWindowOwnerPID as String: pid, kCGWindowNumber as String: 2,
                                    kCGWindowLayer as String: LogicOnScreenWindows.popupMenuLevel,
                                    kCGWindowBounds as String: window273.dictionaryRepresentation])
                    if second {
                        windows.append([kCGWindowOwnerPID as String: pid, kCGWindowNumber as String: 3,
                                        kCGWindowLayer as String: LogicOnScreenWindows.popupMenuLevel,
                                        kCGWindowBounds as String: window273.offsetBy(dx: 500, dy: 0).dictionaryRepresentation])
                    }
                }
                return windows
            }, focusedApplicationPID: { [self] in behind ? 999_999 : pid })
        }

        func set(_ index: Int, _ mode: String) async -> [String: Any] {
            sharedJSONObject(await AccessibilityChannel.setAutomationMode(params: ["index": String(index), "mode": mode],
                runtime: runtime, escape: { [self] _ in escapes += 1; opened = nil },
                wait: { _, check in check() }).message) ?? [:]
        }
    }

    @Test("set_automation uses and closes its own menu with another app in front", arguments: ["touch", "no such item"])
    func automationBehindAnotherApp(_ scene: String) async throws {
        let f = scene == "touch" ? AutomationFixture() : AutomationFixture(titles: ["Read", "Latch"])
        f.behind = true
        f.b.setAttribute(f.app, kAXFrontmostAttribute as String, false)
        let reply = await f.set(1, "touch")
        #expect(f.opened == nil)
        #expect(f.escapes == 0)
        let closed = try #require(reply["menu_closed"] as? Bool)
        #expect(closed, "\(reply)")
        #expect(reply["state"] as? String == (scene == "touch" ? "A" : "C"), "\(reply)")
        #expect(reply["app_in_front"] as? String == (scene == "touch" ? nil : "another app"))
    }

    @Test("set_automation finds the French menu in the 27.3.1 window and chooses each mode",
          arguments: [("touch", "Touch"), ("latch", "Latch"), ("write", "Write")])
    func automationInTheMeasuredWindow(_ mode: String, _ title: String) async {
        let f = AutomationFixture()
        let reply = await f.set(1, mode)
        #expect(reply["state"] as? String == "A", "\(reply)")
        #expect(reply["observed_mode"] as? String == mode)
        #expect(f.mode(1) == "\(title), 오토메이션이 활성화됨")
        #expect(f.mode(0) == "읽기, 오토메이션이 활성화됨")
    }

    @Test("Trim is a switch over the modes, so it is refused and nothing in Logic is pressed")
    func trimIsRefused() async throws {
        let f = AutomationFixture()
        let reply = await f.set(1, "trim")
        #expect(reply["state"] as? String == "C", "\(reply)")
        let wrote = try #require(reply["write_attempted"] as? Bool)
        #expect(!wrote)
        #expect(f.mode(1) == "읽기, 오토메이션이 활성화됨")
    }

    @Test func automationRefusesASecondPopupBesideItsOwn() async throws {
        let f = AutomationFixture()
        f.second = true
        let reply = await f.set(1, "touch")
        #expect(reply["state"] as? String == "C", "\(reply)")
        let wrote = try #require(reply["write_attempted"] as? Bool)
        #expect(!wrote)
        #expect(f.mode(1) == "읽기, 오토메이션이 활성화됨")
        #expect(f.escapes == 0)
    }

    @Test func automationRefusesAWindowThatDoesNotHoldItsMenu() async {
        let f = AutomationFixture()
        f.window273 = Issue2048MenuWindowTests.window273.offsetBy(dx: 1, dy: 0)
        let reply = await f.set(1, "touch")
        #expect(reply["state"] as? String == "C", "\(reply)")
        #expect(f.mode(1) == "읽기, 오토메이션이 활성화됨")
    }

    // MARK: automation mode titles

    @Test("The tester's French menu names each mode once", arguments: [
        ("Read", AutomationMode.read), ("Touch", .touch), ("Latch", .latch), ("Write", .write), ("Ajuster", .trim), ("Relatif", nil),
    ] as [(String, AutomationMode?)])
    func frenchMenuTitles(_ title: String, _ mode: AutomationMode?) {
        #expect(AccessibilityChannel.automationMode(named: title) == mode)
    }

    @Test("Trim is Apple's own row in every language, not a typed word")
    func trimIsItsRow() throws {
        let trim = AXLocalePolicy.automationModeTrim
        let cited = try #require(trim.derivedFrom)
        #expect(cited.hasSuffix("Logic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Trim#value"))
        let typed = trim.labels.contains("트림")
        #expect(!typed)
        #expect(trim.labels.count == 10)
        for label in trim.labels { #expect(AccessibilityChannel.automationMode(named: label) == .trim, "\(label)") }
    }

    // MARK: side chain from a bus with a source

    @Test("A bus a strip feeds is read at its receiver arrow, as the input menus read it", arguments: [
        "Bus 1 ← Keys", "Bus 1 ← Keys  (버스 1)", "Bus 1  (버스 1) ← Keys", "Bus 1 ← Pad (Inst 3)",
    ])
    func busWithASource(_ title: String) {
        #expect(SideChainSource.read(title) == .bus(1))
        let entries = [SideChainSource.Entry(title: title, inSubmenu: false, checked: true),
                       SideChainSource.Entry(title: "Inside", inSubmenu: false, checked: false),
                       SideChainSource.Entry(title: title, inSubmenu: true, checked: true),
                       SideChainSource.Entry(title: "Bus 2", inSubmenu: true, checked: false)]
        #expect(SideChainSource.bus(1).matches(in: entries) == [2])
        #expect(SideChainSource.current(in: entries)?.source == .bus(1))
        #expect(SideChainSource.current(in: entries)?.title == title)
    }

    @Test func theArrowDoesNotTurnOtherTitlesIntoABus() {
        #expect(SideChainSource.read("Bus 10 ← Keys") == .bus(10))
        #expect(SideChainSource.read("Keys (Inst 1)  (Instr 1)") == .track("Keys"))
        #expect(SideChainSource.read("Input 1  (Entrée 1)") == .input([1]))
    }

    @Test func theCaptionNamesTheBusBeforeItsArrow() {
        #expect(SideChainSource.caption("Bus 1", names: "Bus 1 ← Keys"))
        #expect(SideChainSource.caption("Bus 1 ← Keys", names: "Bus 1 ← Keys"))
        #expect(!SideChainSource.caption("Bus 1", names: "Bus 10 ← Keys"))
        #expect(!SideChainSource.caption("Keys", names: "Bus 1 ← Keys"))
    }
}
