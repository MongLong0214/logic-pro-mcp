@preconcurrency import ApplicationServices
import Foundation
import Testing

@testable import LogicProMCP

/// The Edit menu commands: nothing is sent without a read selection, one press, and Logic's regions
/// decide. Each test states the old behaviour it fails on.
@Suite("Edit commands press Logic's menu item once and read the regions")
struct RegionEditCommandTests {
    /// A two-track arrangement whose menu items change it the way Logic's do.
    final class Project: @unchecked Sendable {
        let b = FakeAXRuntimeBuilder()
        var pressed: [String] = []
        var clipboard = 0
        let regionClipboard = AccessibilityChannel.RegionClipboard()

        func selectTrack(_ track: Int) {
            for row in 0..<2 { b.setAttribute(b.element(10 + row), kAXSelectedAttribute, row == track) }
        }

        func playhead(_ bar: Int, beat: Int = 1) {
            let display = b.element(601)
            b.setAttribute(display, kAXRoleAttribute, kAXGroupRole)
            b.setAttribute(display, kAXDescriptionAttribute, AXLocalePolicy.playheadPositionGroupLabel.canonical)
            let sliders = [b.element(602), b.element(603)]
            for (i, label) in [AXLocalePolicy.barSliderLabel, AXLocalePolicy.beatSliderLabel].enumerated() {
                b.setAttribute(sliders[i], kAXRoleAttribute, kAXSliderRole)
                b.setAttribute(sliders[i], kAXDescriptionAttribute, label.canonical)
                b.setAttribute(sliders[i], kAXValueAttribute, i == 0 ? bar : beat)
            }
            b.setChildren(display, sliders)
            b.setChildren(b.element(60), [b.element(61), b.element(62), display])
        }

        /// What pressing an item does; nil is a press that does nothing.
        var effect: ((String) -> Void)?
        var pressAnswer = true
        var front = true
        /// The rail takes the focus as soon as a region's selection was read.
        var focusLeavesAfterReadingRegions = false
        /// What Logic answers for its focused element instead of one.
        var focusError: AXError?
        var focusIsStuck = false
        private var nextRegion = 100
        let window, content, rail, app, tracksArea: AXUIElement

        init(regions: [(name: String, track: Int, from: Int, to: Int, selected: Bool)]) {
            app = b.element(1); window = b.element(2); rail = b.element(3); content = b.element(4); tracksArea = b.element(5)
            for (e, role) in [(window, kAXWindowRole), (rail, kAXGroupRole), (content, kAXGroupRole), (tracksArea, kAXGroupRole)] { b.setAttribute(e, kAXRoleAttribute, role) }
            b.setAttribute(app, kAXMainWindowAttribute, window); b.setAttribute(app, kAXWindowsAttribute, [window])
            b.setAttribute(app, kAXFocusedUIElementAttribute, rail)
            b.setAttribute(window, kAXModalAttribute, false)
            place(window, 0, 0, 1_200, 400)
            b.setAttribute(rail, kAXDescriptionAttribute, "Tracks header"); b.setAttribute(content, kAXDescriptionAttribute, "Tracks contents")
            let headers = (0..<2).map { row -> AXUIElement in
                let h = b.element(10 + row), field = b.element(20 + row)
                b.setAttribute(h, kAXRoleAttribute, kAXLayoutItemRole); place(h, 0, 100 + CGFloat(row) * 40, 200, 40)
                b.setAttribute(field, kAXRoleAttribute, kAXTextFieldRole); b.setAttribute(field, kAXDescriptionAttribute, "Track \(row)")
                b.setChildren(h, [field]); return h
            }
            let bar = b.element(60), play = b.element(61), record = b.element(62)
            b.setAttribute(bar, kAXRoleAttribute, kAXGroupRole); b.setAttribute(bar, kAXDescriptionAttribute, "Control Bar"); b.setChildren(bar, [play, record])
            for (e, label) in [(play, AXLocalePolicy.transportPlayControl), (record, AXLocalePolicy.transportRecordControl)] {
                b.setAttribute(e, kAXRoleAttribute, kAXCheckBoxRole); b.setAttribute(e, kAXDescriptionAttribute, label.canonical); b.setAttribute(e, kAXValueAttribute, 0)
            }
            b.setChildren(rail, headers); b.setChildren(window, [bar, rail, tracksArea])
            let scroll = b.element(6); b.setAttribute(scroll, kAXRoleAttribute, kAXScrollAreaRole)
            b.setAttribute(tracksArea, kAXDescriptionAttribute, "Tracks"); b.setChildren(tracksArea, [scroll]); b.setChildren(scroll, [content])
            let items = ["undo:", "redo:", "cut:", "copy:", "paste:", "delete:", "selectAll:"].enumerated().map { i, id -> AXUIElement in
                let e = b.element(30 + i); b.setAttribute(e, kAXIdentifierAttribute, id); return e
            }
            let split = node(40, AXLocalePolicy.editSplitMenuItem, leaf: node(41, AXLocalePolicy.editSplitAtPlayheadMenuItem))
            let again = node(48, AXLocalePolicy.editRepeatMenuItem, leaf: node(49, AXLocalePolicy.editRepeatOnceMenuItem))
            let join = node(43, AXLocalePolicy.editBounceOrJoinMenuItem, leaf: node(44, AXLocalePolicy.editJoinMenuItem))
            let move = node(46, AXLocalePolicy.moveMenuItem, leaf: node(47, AXLocalePolicy.toFocusedTrackMenuItem))
            for e in items + [split, join, move, again, b.element(41), b.element(44), b.element(47), b.element(49)] {
                b.setAttribute(e, kAXRoleAttribute, kAXMenuItemRole); b.setAttribute(e, kAXEnabledAttribute, true)
            }
            let menu = b.element(50), edit = b.element(51), menuBar = b.element(52)
            b.setAttribute(menu, kAXRoleAttribute, kAXMenuRole); b.setChildren(menu, items + [split, join, move, again])
            b.setAttribute(edit, kAXRoleAttribute, kAXMenuBarItemRole); b.setAttribute(edit, kAXTitleAttribute, AXLocalePolicy.editMenuBar.canonical)
            b.setChildren(edit, [menu]); b.setAttribute(menuBar, kAXRoleAttribute, kAXMenuBarRole); b.setChildren(menuBar, [edit])
            b.setAttribute(app, kAXMenuBarAttribute, menuBar)
            let made = regions.map { make($0.name, $0.track, $0.from, $0.to, $0.selected) }
            self.regions = made
            b.setChildren(content, made)
        }
        private func node(_ id: Int, _ label: AXLocalePolicy.LabelSet, leaf: AXUIElement? = nil) -> AXUIElement {
            let e = b.element(id); b.setAttribute(e, kAXTitleAttribute, label.canonical)
            if let leaf {
                let menu = b.element(id + 100); b.setAttribute(menu, kAXRoleAttribute, kAXMenuRole)
                b.setChildren(menu, [leaf]); b.setChildren(e, [menu])
            }
            return e
        }
        private func place(_ e: AXUIElement, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
            b.setAttribute(e, kAXPositionAttribute, axPoint(x, y)); b.setAttribute(e, kAXSizeAttribute, axSize(w, h))
        }
        func make(_ name: String, _ track: Int, _ from: Int, _ to: Int, _ selected: Bool) -> AXUIElement {
            nextRegion += 1; let r = b.element(nextRegion + 1_000)
            b.setAttribute(r, kAXRoleAttribute, kAXLayoutItemRole); b.setAttribute(r, kAXDescriptionAttribute, name)
            b.setAttribute(r, kAXHelpAttribute, "Region starts at \(from) bars and ends at \(to) bars, MIDI region.")
            place(r, 220 + CGFloat(from) * 20, 108 + CGFloat(track) * 40, CGFloat(to - from) * 20, 24)
            b.setAttribute(r, kAXSelectedAttribute, selected); return r
        }
        var regions: [AXUIElement] = [] { didSet { b.setChildren(content, regions) } }
        func isSelected(_ r: AXUIElement) -> Bool { b.attributeValue(r, kAXSelectedAttribute as String) as? Bool == true }

        var runtime: AXLogicProElements.Runtime {
            b.makeLogicRuntime(appElement: app, attributeValueHandler: { [self] element, name in
                focusError != nil && CFEqual(element, app) && name == kAXFocusedUIElementAttribute as String ? .some(nil) : nil
            }, attributeValueResultHandler: { [self] element, name in
                if focusLeavesAfterReadingRegions, name == kAXSelectedAttribute as String, regions.contains(where: { CFEqual($0, element) }) {
                    b.setAttribute(app, kAXFocusedUIElementAttribute as String, rail)
                }
                if let focusError, CFEqual(element, app), name == kAXFocusedUIElementAttribute as String {
                    return .failure(AXHelpers.AXStatusError(raw: focusError.rawValue))
                }
                return nil
            }, setAttributeHandler: { [self] element, name, value in
                if CFEqual(element, tracksArea), name == kAXFocusedAttribute as String, !focusIsStuck {
                    focusError = nil; b.setAttribute(app, kAXFocusedUIElementAttribute as String, tracksArea)
                }
                b.setAttribute(element, name, value)
                return true
            }, performActionHandler: { [self] item, action in
                if action == kAXCancelAction as String { b.setAttribute(b.element(51), kAXSelectedAttribute as String, false) }
                guard action == kAXPressAction as String else { return true }
                let name = b.attributeValue(item, kAXIdentifierAttribute as String) as? String
                    ?? b.attributeValue(item, kAXTitleAttribute as String) as? String ?? "?"
                pressed.append(name)
                effect?(name)
                return pressAnswer
            })
        }
        func run(_ command: RegionEditCommand, move: RegionMove? = nil) async -> [String: Any] {
            let process = ProcessUtils.Runtime(
                logicProPID: { 4242 }, fallbackLogicProPID: { 4242 }, logicProRunning: { true }, activateLogicPro: { false },
                logicIsFrontmost: { [self] in front }, logicProBundleURL: { nil })
            let result = await AccessibilityChannel.runRegionEdit(command, move: move, runtime: runtime, processRuntime: process,
                regionClipboard: regionClipboard, clipboardChanges: { [self] in clipboard }, seconds: 0.1)
            return sharedJSONObject(result.message) ?? [:]
        }
        func undo(redo: Bool = false) async -> [String: Any] {
            sharedJSONObject(await AccessibilityChannel.runUndo(redo: redo, runtime: runtime, seconds: 0.1).message) ?? [:]
        }
    }

    private func project(selected: Bool = true) -> Project {
        Project(regions: [("Piano", 0, 1, 5, selected), ("Bass", 1, 1, 9, false)])
    }

    /// Old: Command-X, -V, -T, -J were posted whatever was selected, and answered `success`.
    @Test(arguments: [RegionEditCommand.cut, .copy, .delete, .split, .join])
    func nothingSelectedSendsNothing(_ command: RegionEditCommand) async throws {
        let p = project(selected: false)
        let reply = await p.run(command)
        #expect(reply["state"] as? String == "C")
        let writeAttempted = try #require(reply["write_attempted"] as? Bool)
        #expect(!writeAttempted)
        #expect(p.pressed.isEmpty)
    }

    /// A region does not take the focus from elsewhere, the Tracks area around it does (Logic 13.0).
    @Test(arguments: [true, false])
    func focusTakenFromARegionGoesBackToTheTracksArea(startsOnARegion: Bool) async throws {
        let p = project()
        let list = p.b.element(900)
        p.b.setAttribute(p.app, kAXFocusedWindowAttribute as String, p.window)
        p.b.setAttribute(p.app, kAXFocusedUIElementAttribute as String, startsOnARegion ? p.regions[0] : p.rail)
        let result = AccessibilityChannel.withFocusRestored(runtime: p.runtime) {
            p.b.setAttribute(p.app, kAXFocusedUIElementAttribute as String, list)
            return .success(#"{"success":true}"#)
        }
        let body = try #require(sharedJSONObject(result.message))
        let restored = try #require(body["focus_restored"] as? Bool)
        #expect(!restored)
        #expect(body["focus_returned_to"] as? String == (startsOnARegion ? "tracks_area" : nil))
        let focus = try #require(p.b.attributeValue(p.app, kAXFocusedUIElementAttribute as String))
        #expect(CFEqual(focus as CFTypeRef, startsOnARegion ? p.tracksArea : list))
    }

    /// Old: the keystroke went out with no reading at all.
    @Test func anUnreadableSelectionSendsNothing() async {
        let p = project()
        p.b.removeAttribute(p.regions[1], kAXSelectedAttribute as String)
        let reply = await p.run(.cut)
        #expect(reply["error"] as? String == "readback_unavailable")
        #expect(p.pressed.isEmpty)
    }

    /// Old: a region or track scrolled out of the window made every command refuse.
    @Test func aRegionOutOfViewIsReadAndCounts() async {
        let p = Project(regions: [("Piano", 0, 1, 5, true), ("Bass", 1, 200, 209, true)])
        p.b.setAttribute(p.b.element(11), kAXPositionAttribute as String, axPoint(0, 900))
        p.b.setAttribute(p.regions[1], kAXPositionAttribute as String, axPoint(4_220, 908))
        p.effect = { _ in p.regions.removeAll(where: p.isSelected) }
        let reply = await p.run(.cut)
        #expect(reply["state"] as? String == "A")
        #expect(reply["selected_before"] as? Int == 2)
    }

    /// A folded stack's regions are not in the tree, so the selection is not known.
    @Test func aFoldedStackSendsNothing() async {
        let p = project(); let arrow = p.b.element(71)
        p.b.setAttribute(arrow, kAXRoleAttribute as String, kAXDisclosureTriangleRole); p.b.setAttribute(arrow, kAXValueAttribute as String, 0)
        p.b.setChildren(p.b.element(11), [p.b.element(21), arrow])
        #expect(await p.run(.cut)["error"] as? String == "readback_unavailable")
        #expect(p.pressed.isEmpty)
    }

    @Test func anotherApplicationInFrontSendsNothing() async {
        let p = project(); p.front = false
        #expect(await p.run(.delete)["error"] as? String == "logic_not_frontmost")
        #expect(p.pressed.isEmpty)
    }

    /// Old: State B for every one of them, because nothing was read back.
    @Test func eachCommandIsVerifiedByItsOwnEffect() async {
        let effects: [(RegionEditCommand, Bool, (Project) -> Void)] = [
            (.cut, true, { p in p.regions.removeAll(where: p.isSelected) }),
            (.delete, true, { p in p.regions.removeAll(where: p.isSelected) }),
            (.copy, true, { p in p.clipboard += 1 }),
            (.paste, false, { p in p.regions.append(p.make("Piano", 0, 12, 16, true)) }),
            (.duplicate, true, { p in p.regions.append(p.make("Piano", 0, 5, 9, true)) }),
            (.selectAll, false, { p in for r in p.regions { p.b.setAttribute(r, kAXSelectedAttribute as String, true) } }),
            (.split, true, { p in p.regions = [p.make("Piano", 0, 1, 3, false), p.make("Piano", 0, 3, 5, true), p.regions[1]] }),
        ]
        for (command, selected, effect) in effects {
            let p = project(selected: selected); p.effect = { _ in effect(p) }
            if command == .paste { p.playhead(12); p.selectTrack(0) }
            if command == .split { p.playhead(3) }
            let reply = await p.run(command)
            #expect(reply["state"] as? String == "A", "\(command): \(reply)")
            #expect(p.pressed.count == 1, "\(command)")
        }
        let p = Project(regions: [("Piano", 0, 1, 3, true), ("Piano", 0, 3, 5, true), ("Bass", 1, 1, 9, false)])
        p.effect = { _ in p.regions = [p.make("Piano", 0, 1, 5, true), p.regions[2]] }
        #expect(await p.run(.join)["state"] as? String == "A")
    }

    /// Old: a press Logic answered as refused was a failure, whatever it had done (#1991).
    @Test func aRefusedPressThatTookIsJudgedByTheRegions() async throws {
        let p = project(); p.pressAnswer = false; p.effect = { _ in p.regions.removeAll(where: p.isSelected) }
        let reply = await p.run(.cut)
        #expect(reply["state"] as? String == "A")
        let pressReturned = try #require(reply["press_returned"] as? Bool)
        #expect(!pressReturned)
    }

    @Test(arguments: [true, false])
    func unresolvedRowCannotProveEmptyTrack(_ header: Bool) throws {
        let p = Project(regions: [("Piano", 0, 1, 5, true)])
        p.b.setAttribute(header ? p.b.element(10) : p.regions[0], kAXPositionAttribute, "unreadable")
        let inventory = try AccessibilityChannel.enumerateRegionItems(
            runtime: p.runtime, requiringCompleteTraversal: true, keepingOutOfView: true).get()
        #expect(inventory.readsWholeTree)
        #expect(inventory.rowsUnresolved)
        #expect(!inventory.coversWholePopulation)
        #expect(inventory.regions.first?.info.trackIndex == -1)
    }

    @Test func duplicateAcrossBarWithoutMeterIsUnproven() async {
        let p = Project(regions: [("A", 0, 1, 2, true)])
        p.b.setAttribute(p.regions[0], kAXHelpAttribute,
            "Region starts at 1 bar 3 beats and ends at 1 bar 4 beats, MIDI region.")
        p.effect = { _ in
            let copy = p.make("A", 0, 1, 2, true)
            p.b.setAttribute(copy, kAXHelpAttribute,
                "Region starts at 1 bar 4 beats and ends at 2 bars, MIDI region.")
            p.regions.append(copy)
        }
        let reply = await p.run(.duplicate)
        #expect(reply["reason"] as? String == "readback_unavailable")
    }

    @Test func splitMustCoverEveryCrossingSelection() async {
        let p = Project(regions: [("A", 0, 1, 5, true), ("B", 1, 2, 6, true)])
        p.playhead(3)
        p.effect = { _ in
            p.regions = [p.make("A", 0, 1, 3, false), p.make("A", 0, 3, 5, true), p.regions[1]]
        }
        let reply = await p.run(.split)
        #expect(reply["state"] as? String == "B")
        #expect(reply["reason"] as? String == "readback_mismatch")
    }

    @Test(arguments: ["wrong_start", "wrong_end", "unread", "beat"])
    func placementRequiresBothBoundaries(_ fault: String) async throws {
        for command in [RegionEditCommand.split, .join, .duplicate, .paste] {
            let p = command == .join
                ? Project(regions: [("Piano", 0, 1, 3, true), ("Piano", 0, 3, 5, true)])
                : project()
            if command == .paste {
                p.effect = { _ in p.clipboard += 1 }
                let copy = await p.run(.copy)
                #expect(copy["state"] as? String == "A")
            }
            let at = command == .split ? 3 : 17
            p.selectTrack(0)
            if fault != "unread" { p.playhead(at, beat: fault == "beat" ? 2 : 1) }
            if fault == "beat", command == .duplicate || command == .join { continue }
            let shift = fault == "wrong_start" ? 1 : 0
            let extra = fault == "wrong_end" ? 1 : 0
            p.effect = { _ in
                switch command {
                case .split:
                    p.regions = [p.make("Piano", 0, 1, 3 + shift, false),
                                 p.make("Piano", 0, 3 + shift, 5 + extra, true), p.regions[1]]
                case .join: p.regions = [p.make("Piano", 0, 1 + shift, 5 + extra, true)]
                default:
                    let bar = (command == .paste ? 17 : 5) + shift
                    p.regions.append(p.make("Piano", 0, bar, bar + 4 + extra, true))
                }
                if fault == "unread" && (command == .join || command == .duplicate) {
                    p.b.setAttribute(p.regions.last!, kAXHelpAttribute, "Region starts at 5 and ends at 9, MIDI region.")
                }
            }
            let reply = await p.run(command)
            #expect(reply["state"] as? String == "B", "\(command) \(reply)")
            #expect(reply["reason"] as? String == (fault == "unread" ? "readback_unavailable" : "readback_mismatch"))
            let retry = try #require(reply["safe_to_retry"] as? Bool)
            #expect(!retry)
        }
    }

    @Test(arguments: ["ok", "track", "name", "spacing", "changed"])
    func pasteComparesOnlyTheCurrentCopy(_ mode: String) async throws {
        let p = Project(regions: [("Piano", 0, 1, 2, true), ("Bass", 1, 4, 5, true)])
        p.effect = { _ in p.clipboard += 1 }
        #expect(await p.run(.copy)["state"] as? String == "A")
        if mode == "changed" { p.clipboard += 1 }
        p.playhead(17)
        p.effect = { _ in
            let bar = mode == "spacing" ? 21 : 20
            if mode != "changed" {
                p.regions.append(p.make(mode == "name" ? "Lead" : "Bass", mode == "track" ? 0 : 1, bar, bar + 1, true))
            }
            p.regions.append(p.make("Piano", 0, 17, 18, true))
        }
        let reply = await p.run(.paste)
        let valid = ["ok", "changed"].contains(mode)
        #expect(reply["state"] as? String == (valid ? "A" : "B"))
        #expect(reply["playhead"] as? String == "17.1")
        if valid { #expect(reply["placement"] as? String == "verified") }
        else { #expect(reply["reason"] as? String == "readback_mismatch") }
    }

    /// Logic 13.0.1: one region is pasted on the selected track, not on the one it was copied from.
    @Test(arguments: [1, 0, nil] as [Int?])
    func oneRegionIsPastedOnTheSelectedTrack(_ lands: Int?) async {
        let p = Project(regions: [("Piano", 0, 1, 2, true), ("Bass", 1, 4, 5, false)])
        p.effect = { _ in p.clipboard += 1 }
        #expect(await p.run(.copy)["state"] as? String == "A")
        p.playhead(17)
        if lands != nil { p.selectTrack(1) }
        p.effect = { _ in p.regions.append(p.make("Piano", lands ?? 1, 17, 18, true)) }
        let reply = await p.run(.paste)
        #expect(reply["state"] as? String == (lands == 1 ? "A" : "B"))
        if lands != 1 {
            #expect(reply["reason"] as? String == (lands == nil ? "readback_unavailable" : "readback_mismatch"))
        }
    }

    /// Logic 13.0.1: Repeat Once moves every copy by the length of the whole selection.
    @Test(arguments: [0, 1])
    func repeatingSeveralRegionsKeepsTheirDistance(_ off: Int) async {
        let p = Project(regions: [("Piano", 0, 1, 2, true), ("Bass", 1, 4, 5, true)])
        p.effect = { _ in
            p.regions.append(p.make("Piano", 0, 5, 6, true))
            p.regions.append(p.make("Bass", 1, 8 + off, 9 + off, true))
        }
        let reply = await p.run(.duplicate)
        #expect(reply["state"] as? String == (off == 0 ? "A" : "B"))
    }

    /// A copy on a track that had no selected region is not what Repeat makes.
    @Test func aCopyOnAnotherTrackIsNotADuplicate() async {
        let p = project(); p.effect = { _ in p.regions.append(p.make("Piano", 1, 12, 16, true)) }
        #expect(await p.run(.duplicate)["state"] as? String == "B")
    }

    @Test func anotherEffectIsStateBAndIsNotSentAgain() async {
        let p = project(); p.effect = { _ in p.regions = [] }
        let reply = await p.run(.cut)
        #expect(reply["state"] as? String == "B")
        #expect(p.pressed == ["cut:"])
        let still = project(); let unchanged = await still.run(.delete)
        #expect(unchanged["state"] as? String == "B")
        #expect(still.pressed == ["delete:"])
    }

    /// A closed menu can show an item disabled that would work, so a press on it is the command: never
    /// before the selection is read, and never twice.
    @Test func anItemShownDisabledIsPressedOnlyAfterTheSelectionIsRead() async throws {
        let nothing = project(selected: false); nothing.effect = { if $0 == "cut:" { nothing.regions = [] } }
        nothing.b.setAttribute(nothing.b.element(32), kAXEnabledAttribute as String, false)
        let writeAttempted = try #require(await nothing.run(.cut)["write_attempted"] as? Bool)
        #expect(!writeAttempted)
        #expect(nothing.pressed == ["Edit"])
        #expect(nothing.regions.count == 2)
        let p = project(); p.b.setAttribute(p.b.element(32), kAXEnabledAttribute as String, false)
        let reply = await p.run(.cut)
        #expect(reply["state"] as? String == "B")
        let menuItemShownEnabled = try #require(reply["menu_item_shown_enabled"] as? Bool)
        #expect(!menuItemShownEnabled)
        #expect(p.pressed == ["Edit", "cut:"])
    }

    @Test func anUnreadableEnabledMarkSendsNothing() async {
        let p = project(); p.b.removeAttribute(p.b.element(32), kAXEnabledAttribute as String)
        #expect(await p.run(.cut)["error"] as? String == "readback_unavailable")
        #expect(p.pressed.isEmpty)
    }

    /// Old: Undo was judged by the menu title, which a closed menu does not keep current.
    @Test func undoIsJudgedByTheProject() async {
        let p = project(); p.b.setAttribute(p.b.element(30), kAXTitleAttribute as String, "Undo Cut")
        p.effect = { _ in p.b.setAttribute(p.b.element(30), kAXTitleAttribute as String, "Undo") }
        #expect(await p.undo()["state"] as? String == "B", "a new title alone is no evidence")
        p.effect = { _ in p.regions.append(p.make("Lead", 1, 10, 12, false)) }
        let reply = await p.undo(redo: true)
        #expect(reply["state"] as? String == "A")
        #expect(reply["changed"] as? [String] == ["regions"])
        #expect(p.pressed == ["undo:", "redo:"])
    }

    /// Old: Logic's question whether to undo work from before the project was opened stayed open, and Logic
    /// refused everything after it.
    @Test func aQuestionAfterUndoIsAnsweredWithCancel() async throws {
        let p = project(), dialog = p.b.element(80), cancel = p.b.element(81), ok = p.b.element(82)
        p.b.setAttribute(dialog, kAXRoleAttribute as String, kAXWindowRole); p.b.setAttribute(dialog, kAXSubroleAttribute as String, kAXDialogSubrole)
        p.b.setAttribute(dialog, kAXModalAttribute as String, true); p.b.setChildren(dialog, [cancel, ok])
        for (button, title) in [(cancel, "Cancel"), (ok, "OK")] {
            p.b.setAttribute(button, kAXRoleAttribute as String, kAXButtonRole); p.b.setAttribute(button, kAXTitleAttribute as String, title)
        }
        p.effect = { name in p.b.setAttribute(p.app, kAXWindowsAttribute as String, name == "undo:" ? [p.window, dialog] : [p.window]) }
        let reply = await p.undo()
        #expect(reply["state"] as? String == "C")
        let dialogCancelled = try #require(reply["dialog_cancelled"] as? Bool)
        #expect(dialogCancelled)
        #expect(p.pressed == ["undo:", "Cancel"])
    }

    /// Old: a fader that automation moved during playback made an empty Undo a proved one.
    @Test func whilePlayingAMovedControlOrRegionDoesNotProveUndo() async throws {
        let mute = AXLocalePolicy.trackMuteButton.canonical
        func withMute(_ p: Project) -> AXUIElement {
            let box = p.b.element(70)
            p.b.setAttribute(box, kAXRoleAttribute, kAXCheckBoxRole); p.b.setAttribute(box, kAXDescriptionAttribute, mute); p.b.setAttribute(box, kAXValueAttribute, 0)
            p.b.setChildren(p.b.element(10), [p.b.element(20), box]); return box
        }
        let stopped = project(); let a = withMute(stopped); stopped.effect = { _ in stopped.b.setAttribute(a, kAXValueAttribute as String, 1) }
        #expect(await stopped.undo()["state"] as? String == "A", "control: the same change while stopped")
        for control in [61, 62] {
            let p = project(); let box = withMute(p); p.b.setAttribute(p.b.element(control), kAXValueAttribute as String, 1)
            p.effect = { _ in p.b.setAttribute(box, kAXValueAttribute as String, 1); p.regions.append(p.make("Take", 1, 10, 12, false)) }
            let reply = await p.undo()
            #expect(reply["state"] as? String == "B")
            let transportStopped = try #require(reply["transport_stopped"] as? Bool)
            #expect(!transportStopped)
            p.effect = { _ in p.b.setAttribute(p.b.element(20), kAXDescriptionAttribute as String, "Renamed") }
            #expect(await p.undo()["changed"] as? [String] == ["track_names"])
        }
    }

    @Test func keyPreparationMustEstablishTheTracksAreaFromNoFocus() throws {
        let p = project()
        p.focusError = .noValue
        p.b.setAttribute(p.app, kAXFocusedWindowAttribute, p.window)
        p.b.setAttribute(p.window, kAXTitleAttribute, "Session.logicx - Tracks")
        let logic = AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: p.runtime.ax, onScreenWindowList: { [] })
        let process = ProcessUtils.Runtime(
            logicProPID: { 4242 }, fallbackLogicProPID: { 4242 }, logicProRunning: { true }, activateLogicPro: { false },
            logicIsFrontmost: { true }, logicProBundleURL: { nil })
        #expect(AccessibilityChannel.syntheticKeyFocusRefusal(runtime: logic, preparingTracksFor: process) == nil)
        let focus: AXUIElement? = AXHelpers.getAttribute(p.app, kAXFocusedUIElementAttribute, runtime: logic.ax)
        let recipient = try #require(focus)
        #expect(CFEqual(recipient, p.tracksArea))
    }

    /// Old: after Cut the region that had the focus was gone, and Undo and every edit command refused from then on.
    @Test func afterTheFocusedRegionIsGoneTheTracksAreaGetsTheFocus() async {
        let p = project(); p.focusError = .failure; p.effect = { _ in p.regions.append(p.make("Lead", 1, 10, 12, false)) }
        #expect(await p.undo()["state"] as? String == "A")
        p.focusError = .failure; p.effect = { _ in p.regions.removeAll(where: p.isSelected) }
        #expect(await p.run(.cut)["state"] as? String == "A")
        let unread = project(); unread.focusError = .cannotComplete
        #expect(await unread.undo()["error"] as? String == "unsafe_focus_for_synthetic_key")
        #expect(unread.pressed.isEmpty)
    }

    /// Old: AXFocused was set on the content group, which did nothing while the Mixer had the focus.
    @Test func aTracksAreaThatDoesNotGetTheFocusSendsNothing() async {
        let p = project(); p.focusIsStuck = true
        #expect(await p.run(.cut)["error"] as? String == "element_not_found")
        #expect(p.pressed.isEmpty)
    }

    /// Old: the press on a Redo shown disabled only refreshed the menu, and Redo did nothing.
    @Test func aRedoShownDisabledIsRefreshedByOpeningTheMenu() async throws {
        let p = project(), redo = p.b.element(31), title = p.b.element(51); p.b.setAttribute(redo, kAXEnabledAttribute as String, false)
        p.effect = { name in
            if name == "Edit" { p.b.setAttribute(redo, kAXEnabledAttribute as String, true); p.b.setAttribute(title, kAXSelectedAttribute as String, true) }
            if name == "redo:" { p.regions.append(p.make("Lead", 1, 10, 12, false)) }
        }
        let reply = await p.undo(redo: true)
        #expect(reply["state"] as? String == "A")
        #expect(p.pressed == ["Edit", "redo:"])
    }

    /// Old: the focus was proved before the regions were read, and not again.
    @Test func aFocusThatLeavesDuringTheReadSendsNothing() async {
        let p = project(); p.focusLeavesAfterReadingRegions = true
        let reply = await p.run(.cut)
        #expect(reply["error"] as? String == "unsupported_state")
        #expect(p.pressed.isEmpty)
    }

    /// Old: Copy, a new selection, the playhead and Paste, with whatever was on the clipboard at stake.
    @Test func aRegionMovesToTheFocusedTrackAndNowhereElse() async {
        func headers(_ p: Project, selected: Int) {
            for row in 0..<2 { p.b.setAttribute(p.b.element(10 + row), kAXSelectedAttribute as String, row == selected) }
        }
        let move = RegionMove(from: 0, region: "Piano", to: 1, track: "Track 1")
        func project(selected: Bool) -> Project { Project(regions: [("Piano", 0, 1, 5, selected), ("Bass", 1, 7, 9, false)]) }
        let p = project(selected: false); headers(p, selected: 1)
        p.effect = { _ in p.regions = [p.make("Piano", 1, 1, 5, true), p.regions[1]] }
        #expect(await p.run(.moveToFocusedTrack, move: move)["state"] as? String == "A")
        #expect(p.pressed == [AXLocalePolicy.toFocusedTrackMenuItem.canonical])
        let late = project(selected: false); headers(late, selected: 1)
        late.effect = { _ in late.regions = [late.make("Piano", 1, 2, 6, true), late.regions[1]] }
        #expect(await late.run(.moveToFocusedTrack, move: move)["state"] as? String == "B", "other bars")
        // Seen live: a region at the same bars on the target was gone after the move.
        for (from, to) in [(1, 5), (3, 4), (5, 9)] {
            let occupied = Project(regions: [("Piano", 0, 1, 5, false), ("Bass", 1, from, to, false)]); headers(occupied, selected: 1)
            #expect(await occupied.run(.moveToFocusedTrack, move: move)["error"] as? String == "unsupported_state")
            #expect(occupied.pressed.isEmpty)
        }
        let elsewhere = project(selected: false); headers(elsewhere, selected: 0)
        #expect(await elsewhere.run(.moveToFocusedTrack, move: move)["error"] as? String == "selection_not_exclusive")
        #expect(elsewhere.pressed.isEmpty)
    }

    /// Old: `[.midiKeyCommands, .cgEvent]` behind or instead of the menu item.
    @Test func eachCommandHasOneRouteAndNoKeystroke() async throws {
        for operation in RegionEditCommand.allCases.map({ "edit." + $0.rawValue }) + ["edit.undo", "edit.redo"] {
            #expect(ChannelRouter.routingTable[operation] == [.accessibility], "\(operation)")
            #expect(CGEventChannel.keyMap[operation] == nil)
            if operation == "edit.split" {
                // #1516 reserves CC 35 for the separately verified Split Learn path.
                #expect(MIDIKeyCommandsChannel.mappingTable[operation] == 35)
                let transport = MockKeyCmdTransport()
                let channel = MIDIKeyCommandsChannel(transport: transport)
                let result = await channel.execute(operation: operation, params: [:])
                #expect(!result.isSuccess)
                let body = try #require(sharedJSONObject(result.message))
                let attempted = try #require(body["write_attempted"] as? Bool)
                #expect(!attempted)
                #expect(await transport.sentBytes.isEmpty)
            } else {
                #expect(MIDIKeyCommandsChannel.mappingTable[operation] == nil, "\(operation)")
            }
        }
    }
}
