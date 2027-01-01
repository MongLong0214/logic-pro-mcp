@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

// Cancel the actual SDK-facing task synchronously from a deterministic
// worker checkpoint. Forward the real admission closure on both sides of
// the lock. No sleep, task cancellation of the worker, or release switch.
func automationCancellationReceipt(
    at point: String,
    work: @escaping @Sendable (@escaping @Sendable (String) -> Void) async -> ChannelResult
) async -> String {
    let (stream, ready) = AsyncStream<@Sendable () -> Void>.makeStream()
    let caller = Task {
        await LogicProServer.runWithDeadline(tool: "logic_tracks", command: "set_automation",
                                             mutationGate: LogicMutationGate(staleHolderTTL: 60)) {
            var iterator = stream.makeAsyncIterator()
            guard let cancel = await iterator.next(), let claim = OperationTraceContext.current?.claimDeadlineEffect else {
                return toolTextResult("missing admission")
            }
            let fire: @Sendable (String) -> Void = { if point == $0 { cancel() } }
            let context = OperationTraceContext(mutationGateAcquired: true, claimDeadlineEffect: { stage in
                fire("before_" + stage)
                let admitted = claim(stage)
                if admitted { fire("after_" + stage) }
                return admitted
            })
            return await OperationTraceContext.$current.withValue(context) {
                let answer = await work(fire)
                #expect(!Task.isCancelled)
                return toolTextResult(answer)
            }
        }
    }
    ready.yield { caller.cancel() }
    ready.finish()
    return sharedToolText(await caller.value)
}

/// `tracks.set_automation` through the strip's own menu: a Mixer with two strips, each with the automation group
/// Logic 13.0 shows ("읽기, 오토메이션이 활성화됨", a checkbox and a list button whose menu hangs under the Mixer).
@Suite("#1906 automation mode by the strip's menu")
struct Issue1906AutomationModeTests {
    private final class Fixture: @unchecked Sendable {
        let b = FakeAXRuntimeBuilder(), app: AXUIElement, mixer: AXUIElement, popUp: AXUIElement, strips: [AXUIElement]
        var checkpoint: @Sendable (String) -> Void = { _ in }
        var acts = true, cancelled = 0, directMenu = false
        /// What the strips say for each mode of the menu.
        var names = ["Read": "읽기", "Touch": "터치", "Latch": "래치", "Write": "쓰기"]
        /// The modes that are on, and what else the menu marks. A group out of view keeps its old text (#2076).
        var modes = ["Read", "Read"], marks: Set<String> = [], on = [true, true]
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
                b.setAttribute(b.element(9203 + i * 10), kAXValueAttribute as String, NSNumber(value: 1))
                b.setFrame(group, x: 20 + CGFloat(i) * 80, y: 500, width: 66, height: 22)
                strips.append(make(9201 + i * 10, kAXLayoutItemRole, names[i], children: [make(9205 + i * 10, kAXSliderRole, "볼륨 페이더"), group]))
            }
            self.strips = strips
            mixer = make(9002, kAXGroupRole, "믹서", children: strips)
            b.setFrame(mixer, x: 0, y: 400, width: 400, height: 300)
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

        /// Drags the Mixer's upper edge. What comes into view is drawn again.
        func edge(at top: CGFloat) {
            b.setFrame(mixer, x: 0, y: top, width: 400, height: 700 - top)
            for strip in 0..<2 { draw(strip) }
        }

        /// The checkbox beside the list button. Its value and the strip's text are current only in view.
        func switchOff(_ strip: Int) { on[strip] = false; draw(strip) }

        private func draw(_ strip: Int) {
            guard AccessibilityChannel.isDrawn(b.element(9202 + strip * 10), in: mixer, runtime: b.makeAXRuntime()) else { return }
            b.setAttribute(b.element(9202 + strip * 10), kAXDescriptionAttribute as String,
                           "\(names[modes[strip]] ?? modes[strip]), \(on[strip] ? "오토메이션이 활성화됨" : "오토메이션이 비활성화됨")")
            b.setAttribute(b.element(9203 + strip * 10), kAXValueAttribute as String, NSNumber(value: on[strip]))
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
                    for item in AXHelpers.getChildren(b.element(9300), runtime: b.makeAXRuntime()) {
                        let title = b.attributeValue(item, kAXTitleAttribute as String) as? String ?? ""
                        let on = on[strip] && (title == modes[strip] || marks.contains(title))
                        b.setAttribute(item, kAXMenuItemMarkCharAttribute as String, on ? "✓" : "")
                    }
                    if !windowOnly { b.setChildren(mixer, strips + [directMenu ? b.element(9300) : popUp]) }
                    checkpoint("menu_open")
                    return false   // Logic answers -25204 although its menu is open
                }
                if let title = b.attributeValue(element, kAXTitleAttribute as String) as? String, let opened {
                    if acts { modes[opened] = title; on[opened] = true; draw(opened) }
                    b.setChildren(mixer, strips)
                    checkpoint("pressed")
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

    @Test(arguments: ["before_automation_menu", "menu_open", "before_automation_change",
                      "after_automation_change", "pressed", "unreadable", "unreadable_after_press"])
    func cancelAtBoundary(point: String) async throws {
        let f = Fixture()
        let committed = ["after_automation_change", "pressed", "unreadable_after_press"].contains(point)
        let text = await automationCancellationReceipt(at: point) { fire in
            f.checkpoint = { stage in
                if (stage == "menu_open" && point == "unreadable") ||
                   (stage == "pressed" && point == "unreadable_after_press") {
                    f.b.setAttribute(f.b.element(9212), kAXDescriptionAttribute as String, "unknown")
                    fire(point)
                } else {
                    fire(stage)
                }
            }
            return await AccessibilityChannel.setAutomationMode(params: ["index": "1", "mode": "touch"],
                runtime: f.runtime, wait: { _, check in check() })
        }
        f.checkpoint = { _ in }
        let body = try #require(decodedJSONObject(text))
        #expect(body["mode_before"] as? String == "read")
        do {
            let held = body["menu_closed"] as? Bool == true
            #expect(held)
        }
        do {
            let held = body["write_attempted"] as? Bool == committed
            #expect(held)
        }
        if point == "unreadable" {
            #expect(body["observed_mode"] is NSNull)
            #expect(!(body["hint"] as? String ?? "").contains("unchanged"))
        } else {
            #expect(body["observed_mode"] as? String == (committed ? "touch" : "read"))
        }
        if committed {
            // A text that says nothing is made up for by the menu's mark, in a menu of ours that is closed again.
            #expect(body["state"] as? String == "A")
            #expect(body["cancel_received"] as? String == "after_change")
            #expect(f.cancelled == (point == "unreadable_after_press" ? 1 : 0))
        } else {
            #expect(body["state"] as? String == "C")
            #expect(body["error"] as? String == "cancelled")
            #expect(body["cancel_received"] == nil)
            if point == "before_automation_menu" {
                #expect(f.b.allActionCalls.isEmpty)
            } else {
                #expect(f.cancelled == 1)
            }
        }
    }

    @Test func existingUserMenuIsNamedAndNeverDismissed() async {
        let f = Fixture()
        let foreign = f.b.element(9411)
        f.b.setAttribute(foreign, kAXRoleAttribute as String, kAXMenuRole as String)
        f.b.setAttribute(foreign, kAXTitleAttribute as String, "User menu")
        f.b.setChildren(f.mixer, f.strips + [foreign])
        let body = await f.set(1, "touch")
        #expect(body["menus_left_open"] as? [String] == ["User menu"])
        do {
            let held = body["menu_closed"] as? Bool == false
            #expect(held)
        }
        #expect(f.b.allActionCalls.isEmpty)
        #expect(f.escapes == 0)
    }

    @Test func userMenuReplacingOurMenuSurvivesCancellation() async throws {
        let f = Fixture()
        let text = await automationCancellationReceipt(at: "replace") { fire in
            await AccessibilityChannel.setAutomationMode(params: ["index": "1", "mode": "touch"],
                runtime: f.runtime, escape: { _ in f.escapes += 1 }, wait: { _, check in
                    let ready = check()
                    let foreign = f.b.element(9411)
                    f.b.setAttribute(foreign, kAXRoleAttribute as String, kAXMenuRole as String)
                    f.b.setAttribute(foreign, kAXTitleAttribute as String, "Replacement")
                    f.b.setChildren(f.mixer, f.strips + [foreign])
                    fire("replace")
                    return ready
                })
        }
        let body = try #require(decodedJSONObject(text))
        #expect(body["error"] as? String == "cancelled")
        #expect(body["menus_left_open"] as? [String] == ["Replacement"])
        do {
            let held = body["menu_closed"] as? Bool == false
            #expect(held)
        }
        #expect(f.escapes == 0 && f.cancelled == 0)
        #expect(f.mode(1) == "읽기, 오토메이션이 활성화됨")
    }

    @Test func gateLostAfterOpeningRefusesTheItem() async {
        let f = Fixture()
        let context = OperationTraceContext(ownsGate: { f.b.allActionCalls.isEmpty })
        let body = await OperationTraceContext.$current.withValue(context) { await f.set(1, "touch") }
        #expect(body["error"] as? String == "mutation_gate_not_owned")
        do {
            let held = body["write_attempted"] as? Bool == false
            #expect(held)
        }
        #expect(f.cancelled == 1)
        #expect(f.mode(1) == "읽기, 오토메이션이 활성화됨")
    }

    @Test(arguments: [true, false])
    func overdueWorkerCannotChooseEvenBeforeTimerDelivery(deliverTimer: Bool) async throws {
        final class Clock: @unchecked Sendable {
            let lock = NSLock()
            var time = ContinuousClock.now
            var timer: DispatchWorkItem?
            func advance(deliver: Bool) {
                let item = lock.withLock {
                    time = time.advanced(by: .seconds(10))
                    defer { timer = nil }
                    return timer
                }
                if deliver { item?.perform() }
            }
        }
        let clock = Clock(), f = Fixture()
        let (installed, signal) = AsyncStream<Void>.makeStream()
        let (drained, finish) = AsyncStream<Void>.makeStream()
        f.checkpoint = { if $0 == "menu_open" { clock.advance(deliver: deliverTimer) } }
        let deadline = LogicProServer.DeadlineClock(now: { clock.lock.withLock { clock.time } },
            schedule: { _, item in
                clock.lock.withLock { clock.timer = item }
                signal.finish()
            })
        let reply = await LogicProServer.runWithDeadline(tool: "logic_tracks", command: "set_automation",
            deadlineOverride: 1, deadlineClock: deadline) {
            defer { finish.finish() }
            for await _ in installed {}
            #expect(OperationTraceContext.claimDeadlineEffect("write_boundary"))
            return toolTextResult(await AccessibilityChannel.setAutomationMode(params: ["index": "1", "mode": "touch"],
                runtime: f.runtime, wait: { _, check in check() }))
        }
        for await _ in drained {}
        let body = try #require(decodedJSONObject(sharedToolText(reply)))
        #expect(body["error"] as? String == "operation_timeout")
        #expect(body["state"] as? String == "C")
        do {
            let held = body["write_attempted"] as? Bool == false
            #expect(held)
        }
        do {
            let held = body["effect_unknown"] as? Bool == false
            #expect(held)
        }
        #expect(f.cancelled == 1)
        #expect(f.mode(1) == "읽기, 오토메이션이 활성화됨")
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

    @Test(arguments: ["stack", "bounce", "normalize", "import"], ["standing", "appearing", "gone"])
    func panelOwnershipSurvivesHelpTags(operation: String, timing: String) throws {
        let f = Fixture(), b = f.b
        let window = b.element(9003), tag = b.element(9401), panel = b.element(9400)
        b.setRole(tag, "AXHelpTag")
        b.setFrame(tag, x: 550, y: 230, width: 108, height: 18)
        b.setAttribute(f.app, "AXWindows", timing == "appearing" ? [window] : [tag, window])
        var next = 9410
        func node(_ role: String, _ id: String, _ title: String? = nil) -> AXUIElement {
            next += 1
            let item = b.element(next)
            b.setRole(item, role)
            b.setAttribute(item, "AXIdentifier", id)
            if let title { b.setAttribute(item, "AXTitle", title) }
            b.setChildren(item, [])
            return item
        }
        let kind: AccessibilityChannel.PanelWatch.Kind
        let attached = operation == "stack" || operation == "bounce"
        b.setRole(panel, attached ? "AXSheet" : "AXWindow")
        switch operation {
        case "stack":
            kind = .stack
            b.setAttribute(panel, "AXIdentifier", "_NS:125")
            b.setChildren(panel, [node("AXRadioButton", "folder", AXLocalePolicy.folderStackRadio.canonical),
                                  node("AXRadioButton", "summing", AXLocalePolicy.summingStackRadio.canonical)])
        case "bounce":
            kind = .bounce
            b.setAttribute(panel, "AXIdentifier", "_NS:182")
            b.setChildren(panel, [node("AXStaticText", "_NS:169"), node("AXPopUpButton", "_NS:126"),
                                  node("AXCheckBox", "_NS:104"), node("AXCheckBox", "_NS:21"),
                                  node("AXButton", "_NS:202"), node("AXButton", "_NS:195")])
        case "normalize":
            kind = .normalize
            b.setAttribute(panel, "AXIdentifier", "_NS:103")
            b.setAttribute(panel, "AXSubrole", "AXFloatingWindow")
            b.setChildren(panel, [node("AXPopUpButton", "_NS:23"), node("AXPopUpButton", "_NS:58"),
                                  node("AXStaticText", "_NS:111"), node("AXButton", "_NS:124")])
        default:
            kind = .midi("/ours.mid")
            b.setAttribute(panel, "AXIdentifier", "open-panel")
            b.setAttribute(panel, "AXTitle", AXLocalePolicy.midiImportPanelTitle.canonical)
            let sheet = node("AXSheet", "GoToWindow"), field = node("AXTextField", "PathTextField")
            b.setAttribute(field, "AXValue", "/ours.mid")
            b.setChildren(sheet, [field])
            b.setChildren(panel, [node("AXButton", "OKButton", AXLocalePolicy.midiImportCommitButton.canonical), sheet])
        }
        let watch = try #require(AccessibilityChannel.PanelWatch(owner: window, runtime: f.runtime, kind: kind))
        if attached { b.setChildren(window, [b.element(9001), f.mixer, panel]) }
        let windows = attached ? [window] : [window, panel]
        b.setAttribute(f.app, "AXWindows", timing == "gone" ? windows : [tag] + windows)
        #expect(try #require(watch.identified()) == panel)
        b.setAttribute(f.app, "AXWindows", [tag, window])
        b.setChildren(window, [b.element(9001), f.mixer])
        #expect(watch.close())
        #expect(f.cancelled == 0)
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

    private static let offered = ["Read", "Touch", "Latch", "Write", "Record Automation with MIDI Regions", "Trim", "Relative"]

    @Test("#2076: out of view the mode is read from the menu's mark, before and after the press",
          arguments: ["touch", "latch", "write"])
    func hiddenControl(mode: String) async throws {
        let f = Fixture(items: Self.offered)
        f.edge(at: 530)
        let reply = await f.set(1, mode)
        #expect(reply["state"] as? String == "A", "\(reply)")
        #expect(reply["mode_before"] as? String == "read")
        #expect(reply["observed_mode"] as? String == mode)
        #expect(reply["mode_read_from"] as? String == "menu_mark")
        #expect(f.mode(1) == "읽기, 오토메이션이 활성화됨")
        // The text still says Read. It was believed, and the answer was State A without a press.
        let back = await f.set(1, "read")
        #expect(back["state"] as? String == "A", "\(back)")
        #expect(back["mode_before"] as? String == mode)
        let wrote = try #require(back["write_attempted"] as? Bool)
        #expect(wrote)
        #expect(f.modes == ["Read", "Read"])
        let again = await f.set(1, "read")
        let wroteAgain = try #require(again["write_attempted"] as? Bool)
        #expect(!wroteAgain)
        #expect(again["state"] as? String == "A", "\(again)")
        let closed = try #require(again["menu_closed"] as? Bool)
        #expect(closed)
    }

    @Test("#2076: a control cut by the Mixer's edge counts as out of view")
    func partlyHiddenControl() async {
        let f = Fixture(items: Self.offered)
        f.edge(at: 511)
        #expect(await f.set(1, "touch")["mode_read_from"] as? String == "menu_mark")
        f.edge(at: 400)
        #expect(await f.set(1, "latch")["mode_read_from"] == nil)
        // Scrolled to the side: the strip lies left of what the Mixer shows.
        f.b.setFrame(f.mixer, x: 200, y: 400, width: 200, height: 300)
        #expect(await f.set(1, "read")["mode_read_from"] as? String == "menu_mark")
    }

    @Test("#2076: out of view a press that changed nothing is not reported as done")
    func hiddenPressWithoutEffect() async {
        let f = Fixture(items: Self.offered)
        f.edge(at: 530)
        f.acts = false
        let reply = await f.set(0, "touch")
        #expect(reply["state"] as? String == "B" && reply["observed_mode"] as? String == "read", "\(reply)")
    }

    @Test("#2076: out of view a menu that marks no single plain mode is closed, and nothing is chosen",
          arguments: ["Trim", "Relative"])
    func hiddenWithoutOneMark(_ what: String) async throws {
        let f = Fixture(items: Self.offered)
        f.modes[1] = "Touch"
        f.edge(at: 530)
        f.marks = [what]
        let reply = await f.set(1, "touch")
        #expect(reply["state"] as? String == "C", "\(reply)")
        let wrote = try #require(reply["write_attempted"] as? Bool)
        #expect(!wrote)
        let hint = try #require(reply["hint"] as? String)
        #expect(hint.contains("Drag the Mixer's upper edge up"))
        #expect(f.cancelled == 1 && f.modes[1] == "Touch")
    }

    @Test("#2048: a strip that says the mode in a word no table here holds is read by the menu's mark")
    func unknownWordOnTheStrip() async throws {
        let f = Fixture(items: Self.offered)
        f.names["Write"] = "Schreiben"
        let wrote = await f.set(1, "write")
        #expect(wrote["state"] as? String == "A", "\(wrote)")
        #expect(wrote["mode_read_from"] as? String == "menu_mark")
        let again = await f.set(1, "write")
        #expect(again["state"] as? String == "A", "\(again)")
        let pressed = try #require(again["write_attempted"] as? Bool)
        #expect(!pressed)
        let back = await f.set(1, "read")
        #expect(back["state"] as? String == "A" && back["mode_before"] as? String == "write", "\(back)")
    }

    @Test("#2048: with its automation switched off a strip is switched on by choosing the mode, the same one too",
          arguments: ["read", "touch", "latch", "write"], [400.0, 530.0])
    func switchedOff(mode: String, top: Double) async throws {
        let f = Fixture(items: Self.offered)
        f.modes[1] = mode.capitalized
        f.edge(at: top)
        f.switchOff(1)
        let reply = await f.set(1, mode)
        #expect(reply["state"] as? String == "A", "\(reply)")
        let wrote = try #require(reply["write_attempted"] as? Bool)
        #expect(wrote)
        let before = try #require(reply["automation_enabled_before"] as? Bool)
        #expect(!before)
        let after = try #require(reply["automation_enabled"] as? Bool)
        #expect(after)
        #expect(f.on == [true, true])
        let again = await f.set(1, mode)
        let wroteAgain = try #require(again["write_attempted"] as? Bool)
        #expect(!wroteAgain)
        #expect(again["state"] as? String == "A", "\(again)")
    }

    @Test("#2048: a strip that stays switched off is not reported as done, in and out of view", arguments: [400.0, 530.0])
    func staysOff(top: Double) async {
        let f = Fixture(items: Self.offered)
        f.edge(at: top)
        f.switchOff(1)
        f.acts = false
        let reply = await f.set(1, "read")
        #expect(reply["state"] as? String == "B" && reply["reason"] as? String == "readback_mismatch", "\(reply)")
    }

    @Test("#2048: a checkbox that does not read gives the menu's mark the word")
    func unreadCheckbox() async {
        let f = Fixture(items: Self.offered)
        f.b.setAttribute(f.b.element(9213), kAXValueAttribute as String, "")
        #expect(await f.set(1, "read")["mode_read_from"] as? String == "menu_mark")
    }

    @Test("In Read the menu also marks the switch for MIDI regions, and Trim has no effect")
    func readWithOtherMarks() async {
        let f = Fixture(items: Self.offered)
        f.edge(at: 530)
        f.marks = ["Record Automation with MIDI Regions", "Trim"]
        #expect(await f.set(1, "read")["state"] as? String == "A")
    }

    @Test("#2076: the folder's mode is read without a change, in and out of view", arguments: [400.0, 530.0])
    func observingChangesNothing(top: Double) async {
        let f = Fixture(items: Self.offered)
        f.edge(at: top)
        #expect(await AccessibilityChannel.isInReadMode(track: 1, runtime: f.runtime))
        f.modes[1] = "Latch"
        f.edge(at: top)
        let inRead = await AccessibilityChannel.isInReadMode(track: 1, runtime: f.runtime)
        #expect(!inRead)
        #expect(f.modes[1] == "Latch")
    }

    @Test("strips that are not the tracks' own are left alone")
    func otherStrips() async {
        let f = Fixture(names: ["Drums", "Bass"])
        #expect(await f.set(0, "touch")["state"] as? String == "C" && f.b.allActionCalls.isEmpty)
    }

    @Test("the group's words name one mode or none", arguments: [
        ("Read, automation enabled", AutomationMode.read), ("터치, 오토메이션이 활성화됨", .touch),
        ("Écriture, automation activée", .write), ("Write, automation activée", .write), ("Lesen, Automation aktiviert", .read),
        ("Toucher, automation activée", .touch), ("寫入，已啟用自動混音", .write), ("Trim-Touch, automation enabled", nil), ("", nil),
    ] as [(String, AutomationMode?)])
    func words(text: String, mode: AutomationMode?) {
        #expect(AccessibilityChannel.automationMode(named: text) == mode)
    }
}
