@preconcurrency import ApplicationServices
import Foundation
import Testing

@testable import LogicProMCP

/// set_instrument selects one row of Logic 13's Browser through its element. The track's new name is the proof.
@Suite("set_instrument loads a patch through the Browser's row")
struct PatchBrowserTests {
    /// Logic's Browser as measured on 13.0: AXConfirm filters and leaves a button named like the search text.
    final class Logic: @unchecked Sendable {
        let b = FakeAXRuntimeBuilder()
        let app: AXUIElement, window: AXUIElement, rail: AXUIElement, menuItem: AXUIElement, panel: AXUIElement
        let toggle: AXUIElement, field: AXUIElement, table: AXUIElement, chip: AXUIElement
        var shown = false, menuPresses = 0, selections = 0, replaces = true
        var previews: [String] = []
        var switchDuringPreview = false
        var patches = ["Soft Cinematic", "Sub Bass", "Easy"]
        var tracks = ["Drums", "Bass"], selected = 1
        var onStripRead: ((Logic) -> Void)?
        var rowReads = 0, confirmations = 0
        var nameReads = 0
        var countSamples: [ContinuousClock.Instant] = []
        var sortMenuAppears: ContinuousClock.Instant?
        var settingReads = 0
        var settingReady: ContinuousClock.Instant?
        var sortedMode: String?
        var scrollReads = 0
        var chipRedrawPending = false
        var sortWrites: [String] = []
        var priorChip = false
        var secondChip = false
        var editorClearsAt: ContinuousClock.Instant?
        var transientCounts: [Int] = []
        /// A redraw that ends by the clock, however slowly the machine samples it.
        var redraw: (count: Int, until: ContinuousClock.Instant)?
        var rejectConfirm = false
        var onSearch: ((Logic) -> Void)?
        /// 13.0.1 keeps the replace switch per category: a press on one of these shows its own value.
        var categories: [(box: AXUIElement, replaces: Bool)] = []
        /// It also builds the More button anew; the one before answers nothing.
        var more: (live: AXUIElement, spare: AXUIElement)?
        var onResultsRead: ((Logic) -> Void)?
        var onRemove: ((Logic) -> Void)?
        var loads = true, userNamed = false, menuWasOpened = false, strip = ["Studio Grand", "EQ"]

        init() {
            func e(_ n: Int) -> AXUIElement { b.element(n) }
            app = b.element(1); window = b.element(2); rail = b.element(3); menuItem = b.element(4); panel = b.element(5)
            toggle = b.element(6); field = b.element(7); table = b.element(8); chip = b.element(9)
            let bar = e(10), view = e(11), menu = e(12)
            b.setAttribute(app, kAXMainWindowAttribute, window); b.setAttribute(app, kAXWindowsAttribute, [window]); b.setAttribute(app, kAXMenuBarAttribute, bar)
            b.setAttribute(app, kAXFocusedUIElementAttribute, rail); b.setAttribute(window, kAXModalAttribute, false)
            b.setAttribute(rail, kAXRoleAttribute, kAXListRole); b.setAttribute(rail, kAXIdentifierAttribute, "Track Headers")
            b.setAttribute(bar, kAXRoleAttribute, kAXMenuBarRole); b.setChildren(bar, [view])
            b.setAttribute(view, kAXRoleAttribute, kAXMenuBarItemRole); b.setAttribute(view, kAXTitleAttribute, AXLocalePolicy.viewMenuBar.canonical); b.setChildren(view, [menu])
            b.setAttribute(menu, kAXRoleAttribute, kAXMenuRole); b.setChildren(menu, [menuItem])
            b.setAttribute(menuItem, kAXRoleAttribute, kAXMenuItemRole); b.setAttribute(menuItem, kAXTitleAttribute, AXLocalePolicy.browserMenuItem.canonical); b.setAttribute(menuItem, kAXEnabledAttribute, true)
            b.setAttribute(toggle, kAXRoleAttribute, kAXCheckBoxRole); b.setAttribute(toggle, kAXIdentifierAttribute, PatchBrowser.replaceIdentifier); b.setAttribute(toggle, kAXParentAttribute, panel)
            b.setAttribute(field, kAXRoleAttribute, kAXTextFieldRole); b.setAttribute(field, kAXValueAttribute, "")
            b.setAttribute(table, kAXRoleAttribute, kAXTableRole); b.setAttribute(chip, kAXRoleAttribute, kAXButtonRole)
            b.setAttribute(panel, kAXRoleAttribute, kAXGroupRole)
            draw(filter: nil)
        }
        func draw(filter: String?) {
            b.setAttribute(toggle, kAXValueAttribute, NSNumber(value: replaces ? 1 : 0))
            if menuWasOpened { b.setAttribute(menuItem, kAXTitleAttribute, (shown ? AXLocalePolicy.hideBrowserMenuItem : AXLocalePolicy.showBrowserMenuItem).canonical) }
            b.setChildren(window, shown ? [rail, panel] : [rail])
            let userChip = b.element(13), clear = b.element(14)
            b.setAttribute(userChip, kAXRoleAttribute, kAXButtonRole)
            b.setAttribute(userChip, kAXDescriptionAttribute, "Vintage")
            b.setAttribute(clear, kAXRoleAttribute, kAXButtonRole)
            b.setAttribute(clear, kAXIdentifierAttribute, PatchBrowser.clearFiltersIdentifier)
            let prior = priorChip ? [userChip, clear] : []
            b.setChildren(panel, [toggle, field] + prior + (filter == nil ? [] : [chip]) + [table])
            if sortedMode == "chipRedraw" || sortedMode == "concurrentSearch" || sortedMode == "twoChips" {
                let cancel = b.element(15)
                b.setAttribute(cancel, kAXRoleAttribute, kAXButtonRole)
                b.setAttribute(cancel, kAXDescriptionAttribute, AXLocalePolicy.patchBrowserCancel.canonical)
                var filters = priorChip ? prior + [cancel] : []
                if secondChip {
                    let second = b.element(16), remove = b.element(17)
                    b.setAttribute(second, kAXRoleAttribute, kAXButtonRole)
                    b.setAttribute(second, kAXDescriptionAttribute, "Keys")
                    b.setAttribute(remove, kAXRoleAttribute, kAXButtonRole)
                    b.setAttribute(remove, kAXDescriptionAttribute, AXLocalePolicy.patchBrowserCancel.canonical)
                    filters += [second, remove]
                }
                b.setChildren(panel, [toggle, field, b.element(30), b.element(31)] + filters + [table])
            }
            if let filter { b.setAttribute(chip, kAXDescriptionAttribute, filter) }
            b.setAttribute(table, kAXRowsAttribute, patches.enumerated().map { i, name in
                let row = b.element(200 + i * 3), cell = b.element(201 + i * 3), text = b.element(202 + i * 3)
                b.setAttribute(row, kAXRoleAttribute, kAXRowRole); b.setAttribute(cell, kAXRoleAttribute, kAXCellRole)
                b.setAttribute(text, kAXRoleAttribute, kAXStaticTextRole); b.setAttribute(text, kAXValueAttribute, name)
                b.setChildren(row, [cell]); b.setChildren(cell, [text]); return row
            })
            drawTracks()
        }
        func drawTracks() {
            b.setChildren(rail, tracks.enumerated().map { i, name in
                let h = b.element(100 + i)
                b.setAttribute(h, kAXRoleAttribute, kAXLayoutItemRole); b.setAttribute(h, kAXTitleAttribute, name)
                b.setAttribute(h, kAXSelectedAttribute, selected == i); b.setChildren(h, []); return h
            })
            b.installTrackMixer(window: window, rail: rail)
        }
        var filtered: Bool { AXHelpers.getChildren(panel, runtime: runtime.ax).contains { CFEqual($0, chip) } }
        var fieldText: String? { AXHelpers.getAttribute(field, kAXValueAttribute, runtime: runtime.ax) }
        var runtime: AXLogicProElements.Runtime {
            b.makeLogicRuntime(appElement: app, attributeValueHandler: { [self] element, key in
                if key == kAXValueAttribute as String, CFEqual(element, field),
                   let editorClearsAt, ContinuousClock.now >= editorClearsAt {
                    self.editorClearsAt = nil
                    b.setAttribute(field, kAXValueAttribute, "")
                }
                if key == kAXRoleAttribute as String, CFEqual(element, b.element(32)),
                   let sortMenuAppears, ContinuousClock.now < sortMenuAppears { return .some(nil) }
                if confirmations > 0, key == kAXValueAttribute as String, !CFEqual(element, field),
                   !CFEqual(element, toggle) { nameReads += 1 }
                if CFEqual(element, table), key == kAXRowsAttribute as String {
                    rowReads += 1
                    if confirmations > 0 { countSamples.append(.now) }
                    onResultsRead?(self)
                    if confirmations > 0, let redraw, ContinuousClock.now < redraw.until {
                        return (0..<redraw.count).map { b.element(200 + 3 * $0) } as NSArray
                    }
                    if confirmations > 0, !transientCounts.isEmpty {
                        let count = transientCounts.removeFirst()
                        return (0..<count).map { b.element(200 + 3 * $0) } as NSArray
                    }
                }
                return nil
            }, setAttributeHandler: { [self] element, attribute, value in
                if attribute == kAXSelectedAttribute as String, let i = patches.indices.first(where: { CFEqual(element, b.element(200 + $0 * 3)) }) {
                    if !replaces {
                        previews.append(patches[i])
                        if switchDuringPreview { selected = 0; drawTracks() }
                        for j in patches.indices {
                            b.setAttribute(b.element(200 + j * 3), kAXSelectedAttribute, i == j)
                        }
                        return true
                    }
                    selections += 1
                    if sortedMode == "slow" { settingReady = ContinuousClock.now + .seconds(2) }
                    if loads { strip[0] = patches[i]; if !userNamed { tracks[selected] = patches[i] }; drawTracks() }
                    return true
                }
                b.setAttribute(element, attribute, value); return true
            }, performActionHandler: { [self] element, action in
                if let pressed = categories.first(where: { CFEqual($0.box, element) }), action == "AXPress" {
                    for category in categories { b.setAttribute(category.box, kAXValueAttribute, CFEqual(category.box, element) ? 1 : 0) }
                    replaces = pressed.replaces
                    b.setAttribute(toggle, kAXValueAttribute, NSNumber(value: replaces ? 1 : 0))
                    if let pair = more {
                        more = (pair.spare, pair.live)
                        b.setChildren(panel, b.makeAXRuntime().children(panel).map { CFEqual($0, pair.live) ? pair.spare : $0 })
                    }
                    return true
                }
                if let more, CFEqual(element, more.spare) { return false }
                if CFEqual(element, toggle), action == "AXPress" {
                    replaces.toggle()
                    b.setAttribute(toggle, kAXValueAttribute, NSNumber(value: replaces ? 1 : 0))
                    return true
                }
                if sortedMode == "lateMenu", CFEqual(element, b.element(30)), sortMenuAppears == nil {
                    sortMenuAppears = ContinuousClock.now + .milliseconds(600)
                }
                if sortedMode != nil && (CFEqual(element, b.element(35)) || CFEqual(element, b.element(36))) {
                    for i in [35, 36] {
                        b.setAttribute(b.element(i), "AXMenuItemMarkChar", CFEqual(element, b.element(i)) ? "✓" : "")
                    }
                    if sortedMode == "changedTrack" && sortWrites.isEmpty {
                        tracks[1] = "Ba\u{301}ss"
                        drawTracks()
                    }
                    if sortedMode == "concurrentSearch" && !sortWrites.isEmpty {
                        b.setAttribute(field, kAXValueAttribute, "User edit")
                    }
                    sortWrites.append(CFEqual(element, b.element(35)) ? "Relevance" : "Name")
                }
                if CFEqual(element, menuItem) { menuPresses += 1; shown.toggle(); draw(filter: nil) }
                if CFEqual(element, field), action == "AXConfirm", rejectConfirm { return false }
                if CFEqual(element, field), action == "AXConfirm" { confirmations += 1; rowReads = 0; let text = fieldText; b.setAttribute(field, kAXValueAttribute, ""); draw(filter: text); onSearch?(self) }
                if CFEqual(element, chip) { onRemove?(self); draw(filter: nil) }
                if CFEqual(element, b.element(16)) { secondChip = false; draw(filter: nil) }
                if CFEqual(element, b.element(13)) { priorChip = false; draw(filter: nil) }
                return true
            })
        }
        func load(_ path: String = "Bass/Sub Bass", index: Int = 1, name: String = "Bass", disk: [String] = ["Bass/Sub Bass"], instrument: Bool? = true,
                  names: [String: String] = [:], collation: Locale = Locale(identifier: "en_US")) async -> [String: Any] {
            let result = await AccessibilityChannel.setTrackInstrument(
                params: ["index": String(index), "path": path, "name": name], library: { PatchBrowserTests.library(disk) },
                runtime: runtime, instrument: { _ in instrument }, ranges: PatchBrowser.Rows(count: { _ in
                    // AXConfirm exposes the chip before its results clear the editor.
                    if self.chipRedrawPending {
                        self.chipRedrawPending = false
                        self.b.setAttribute(self.field, kAXValueAttribute, "")
                    }
                    return self.patches.count
                }, row: { _, i in self.b.element(200 + i * 3) }),
                readSetting: { name in
                    if self.selections == 0 { self.onStripRead?(self) }
                    guard name == self.tracks[self.selected] else { return nil }
                    self.settingReads += 1
                    if self.sortedMode == "changedSetting", self.settingReads > 1 { return "Other" }
                    if self.sortedMode == "noSetting" || self.sortedMode == "mixerOnly" { return nil }
                    if self.sortedMode == "wrongSetting" { return "Studio Grand" }
                    if let ready = self.settingReady, ContinuousClock.now < ready { return "Studio Grand" }
                    return self.strip.first
                }, readMixerSetting: { _ in self.sortedMode == "mixerOnly" ? self.strip.first : nil }, patchNames: names,
                collation: collation, seconds: sortedMode == "slow" ? 3 : 0.1, rebuild: 0.1)
            return sharedJSONObject(result.message) ?? [:]
        }
    }

    @Test("Logic 13 ko lists the patch table without loading a patch", arguments: [true, false])
    func listLibraryUsesTheButtonWhenPresent(hasButton: Bool) async throws {
        let logic = Logic(), b = logic.b
        let bar = b.element(40), group = b.element(41), box = b.element(42)
        b.setRole(bar, kAXToolbarRole)
        b.setAttribute(bar, kAXDescriptionAttribute, "컨트롤 막대")
        b.setRole(group, kAXGroupRole)
        b.setRole(box, kAXCheckBoxRole)
        b.setAttribute(box, kAXDescriptionAttribute, "라이브러리")
        b.setAttribute(box, kAXIdentifierAttribute, "controlBar/libraryButton")
        b.setAttribute(box, kAXValueAttribute, 0)
        b.setChildren(bar, [group])
        b.setChildren(group, hasButton ? [box] : [])
        b.setChildren(logic.window, [bar, logic.rail])
        b.setAttribute(b.element(11), kAXTitleAttribute, "보기")
        b.setAttribute(logic.menuItem, kAXTitleAttribute, "브라우저 보기")
        b.setAttribute(logic.app, kAXFocusedWindowAttribute, logic.window)
        b.setAttribute(logic.app, kAXFocusedUIElementAttribute, logic.rail)
        // The table fills after the pane is shown: one row for the first 0.4 seconds.
        let opened = LockedValue<ContinuousClock.Instant?>(nil)
        let first = b.element(200)
        let runtime = b.makeLogicRuntime(appElement: logic.app, attributeValueHandler: { element, attribute in
            guard element == logic.table, attribute == kAXRowsAttribute as String,
                  let since = opened.value, ContinuousClock.now - since < .milliseconds(400) else { return nil }
            return .some([first] as CFArray)
        }, setAttributeHandler: { element, attribute, _ in
            if attribute == kAXFocusedAttribute as String, element == logic.rail { b.setAttribute(logic.app, kAXFocusedUIElementAttribute, logic.rail) }
            return true
        }, performActionHandler: { el, action in
            if action == kAXPressAction as String, el == box || el == logic.menuItem {
                logic.shown.toggle()
                // Logic gives the patch table the keyboard focus when the Browser opens.
                if logic.shown {
                    opened.value = .now
                    b.setAttribute(logic.app, kAXFocusedUIElementAttribute, logic.panel)
                }
                b.setAttribute(box, kAXValueAttribute, logic.shown ? 1 : 0)
                b.setChildren(logic.window, logic.shown ? [bar, logic.rail, logic.panel] : [bar, logic.rail])
            }
            return false
        })
        for _ in 0..<2 {
            let result = await AccessibilityChannel.listLibrary(runtime: runtime)
            try #require(result.isSuccess)
            let inventory = try JSONDecoder().decode(LibraryAccessor.Inventory.self, from: Data(result.message.utf8))
            #expect(inventory.presetsByCategory["Browser"] == logic.patches)
            #expect(AXHelpers.getAttribute(logic.app, kAXFocusedUIElementAttribute, runtime: runtime.ax) == logic.rail)
        }
        let expected = hasButton ? [box, box, box, box] : [b.element(11), logic.menuItem]
        #expect(b.allActionCalls.map { $0.elementID } == expected.map { b.elementID($0) })
        #expect(logic.shown == !hasButton)
    }

    /// Logic does not give the focus back to the track contents. Then it goes to the Tracks area around them, never
    /// stays in the Browser, and the answer says that this is not the place where it was.
    @Test("Listing with the focus in the track contents returns it to the Tracks area and says so")
    func listLibraryFromTheTrackContents() async throws {
        let logic = Logic(), b = logic.b
        let bar = b.element(40), group = b.element(41), box = b.element(42), area = b.element(60), content = b.element(61)
        b.setRole(bar, kAXToolbarRole); b.setAttribute(bar, kAXDescriptionAttribute, "컨트롤 막대"); b.setChildren(bar, [group])
        b.setRole(group, kAXGroupRole); b.setChildren(group, [box])
        b.setRole(box, kAXCheckBoxRole); b.setAttribute(box, kAXIdentifierAttribute, "controlBar/libraryButton")
        b.setAttribute(box, kAXDescriptionAttribute, "라이브러리"); b.setAttribute(box, kAXValueAttribute, 0)
        b.setRole(area, kAXGroupRole); b.setAttribute(area, kAXDescriptionAttribute, "트랙"); b.setChildren(area, [content])
        b.setRole(content, kAXGroupRole); b.setAttribute(content, kAXDescriptionAttribute, "트랙 콘텐츠")
        b.setAttribute(content, kAXParentAttribute, area); b.setAttribute(area, kAXParentAttribute, logic.window); b.setChildren(content, [])
        b.setChildren(logic.window, [bar, logic.rail, area])
        b.setAttribute(logic.app, kAXFocusedWindowAttribute, logic.window)
        b.setAttribute(logic.app, kAXFocusedUIElementAttribute, content)
        let runtime = b.makeLogicRuntime(appElement: logic.app, setAttributeHandler: { element, attribute, _ in
            if attribute == kAXFocusedAttribute as String, element == area { b.setAttribute(logic.app, kAXFocusedUIElementAttribute, area) }
            return true // Logic accepts the write to the contents and ignores it.
        }, performActionHandler: { element, action in
            if action == kAXPressAction as String, element == box {
                logic.shown.toggle()
                b.setAttribute(box, kAXValueAttribute, logic.shown ? 1 : 0)
                b.setChildren(logic.window, logic.shown ? [bar, logic.rail, area, logic.panel] : [bar, logic.rail, area])
                if logic.shown { b.setAttribute(logic.app, kAXFocusedUIElementAttribute, logic.table) }
            }
            return true
        })
        let result = await AccessibilityChannel.listLibrary(runtime: runtime)
        try #require(result.isSuccess)
        let object = try #require(sharedJSONObject(result.message))
        let restored = try #require(object["focus_restored"] as? Bool)
        #expect(!restored)
        #expect(object["focus_returned_to"] as? String == "tracks_area")
        #expect(AXHelpers.getAttribute(logic.app, kAXFocusedUIElementAttribute, runtime: runtime.ax) == area)
        #expect(!logic.shown)
    }

    @Test("A long patch table gives its first rows and says how many there are")
    func listLibraryOfThousands() async throws {
        let logic = Logic()
        logic.patches = (0..<1_000).map { "Patch \($0)" }
        logic.shown = true
        logic.draw(filter: nil)
        let result = await AccessibilityChannel.listLibrary(runtime: logic.runtime)
        let inventory = try JSONDecoder().decode(LibraryAccessor.Inventory.self, from: Data(result.message.utf8))
        #expect(inventory.presetsByCategory["Browser"] == Array(logic.patches.prefix(AccessibilityChannel.libraryListLimit)))
        let object = try #require(sharedJSONObject(result.message))
        let complete = try #require(object["complete"] as? Bool)
        #expect(!complete)
        #expect(object["rows_shown"] as? Int == 1_000)
    }

    static func library(_ paths: [String]) -> LibraryRoot {
        let folders = Dictionary(grouping: paths) { String($0.split(separator: "/")[0]) }
        let children = folders.keys.sorted().map { folder in
            LibraryNode(name: folder, path: folder, kind: .folder, children: folders[folder]!.map {
                LibraryNode(name: String($0.split(separator: "/").last!), path: $0, kind: .leaf, children: [])
            })
        }
        return LibraryRoot(generatedAt: "", scanDurationMs: 0, measuredSettleDelayMs: 0, selectionRestored: false, truncatedBranches: 0, probeTimeouts: 0,
                           cycleCount: 0, nodeCount: 0, leafCount: paths.count, folderCount: folders.count,
                           root: LibraryNode(name: "(library-root)", path: "", kind: .folder, children: children), categories: [], presetsByCategory: [:])
    }

    /// Before: the server looked for View > Show Library and an AXBrowser, which 13.0 does not have, and then clicked at screen points.
    @Test func theRowIsSelectedOnceAndTheBrowserIsLeftAsItWas() async throws {
        let logic = Logic()
        let answer = await logic.load()
        #expect(answer["state"] as? String == "A")
        #expect(answer["observed_patch_name"] as? String == "Sub Bass")
        let restored = try #require(answer["browser_restored"] as? Bool)
        #expect(restored)
        #expect(logic.selections == 1 && logic.menuPresses == 2 && !logic.shown && !logic.filtered)
    }

    /// Once the user has opened the View menu, Logic titles the item Show Browser or Hide Browser.
    @Test func theBrowserOpensAndClosesAfterItsMenuWasOpened() async {
        let logic = Logic(); logic.menuWasOpened = true; logic.draw(filter: nil)
        #expect(await logic.load()["state"] as? String == "A")
        #expect(logic.menuPresses == 2 && !logic.shown)
    }

    @Test func anOpenBrowserStaysOpenAndKeepsTheTypedText() async throws {
        let logic = Logic(); logic.shown = true; logic.draw(filter: nil); logic.b.setAttribute(logic.field, kAXValueAttribute, "warm pad")
        let answer = await logic.load()
        let restored = try #require(answer["browser_restored"] as? Bool)
        #expect(restored)
        #expect(logic.shown && logic.menuPresses == 0 && logic.fieldText == "warm pad" && !logic.filtered)
    }

    /// Off means that Logic loads nothing on selection. The switch is the user's and is not touched.
    @Test func replaceOnSelectionOffIsRefusedAndNotSwitched() async {
        let logic = Logic(); logic.replaces = false
        #expect(await logic.load()["error"] as? String == "unsupported_state")
        #expect(logic.selections == 0 && !logic.shown)
        #expect(AXHelpers.getAttribute(logic.toggle, kAXValueAttribute, runtime: logic.runtime.ax) == NSNumber(value: 0))
    }

    @Test func aNameThatSeveralPatchesShareIsRefusedWithItsNumber() async {
        let onDisk = Logic()
        let first = await onDisk.load(disk: ["Bass/Sub Bass", "Synthesizer/Sub Bass"])
        #expect(first["error"] as? String == "ambiguous_target_name" && first["patches_with_this_name"] as? Int == 2)
        #expect(onDisk.menuPresses == 0)
        let inBrowser = Logic(); inBrowser.patches = ["Sub Bass", "Sub Bass"]
        let second = await inBrowser.load()
        #expect(second["error"] as? String == "ambiguous_target_name" && second["patches_with_this_name"] as? Int == 2)
        #expect(inBrowser.selections == 0 && !inBrowser.shown)
    }

    /// Traditional Chinese Logic 13.0.1 shows "Punchy Bottom.patch" as 寬闊底部 in the Browser and on the Setting button
    /// (its Library's Item.strings). Before, the server searched the file's name and found no row.
    @Test(arguments: [false, true])
    func aPatchIsFoundAndConfirmedUnderTheNameLogicShows(userNamed: Bool) async throws {
        let logic = Logic(); logic.userNamed = userNamed
        logic.patches = ["寬闊底部", "Punchy Bottom Bass", "Easy"]; logic.draw(filter: nil)
        let answer = await logic.load("Bass/Punchy Bottom", disk: ["Bass/Punchy Bottom"], names: ["Punchy Bottom": "寬闊底部"])
        #expect(answer["state"] as? String == "A")
        #expect(answer["observed_patch_name"] as? String == "Punchy Bottom")
        #expect(answer["shown_patch_name"] as? String == "寬闊底部")
        #expect(logic.selections == 1 && logic.strip.first == "寬闊底部")
    }

    /// Two files that Logic shows under one name cannot be told apart in its Browser (33 such pairs in Traditional Chinese).
    @Test func twoFilesThatLogicShowsUnderOneNameAreRefused() async {
        let logic = Logic(); logic.patches = ["用力敲擊", "Easy"]; logic.draw(filter: nil)
        let answer = await logic.load("Drums/Hard Knock", disk: ["Drums/Hard Knock", "Drums/Hard Knocking"],
                                      names: ["Hard Knock": "用力敲擊", "Hard Knocking": "用力敲擊"])
        #expect(answer["error"] as? String == "ambiguous_target_name" && answer["patches_with_this_name"] as? Int == 2)
        #expect(logic.selections == 0 && logic.menuPresses == 0)
    }

    /// The table is Logic's own: the installed Library's Item.strings for the language of the menus.
    @Test func theShownNamesAreReadFromLogicsLibraryForItsLanguage() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("names-\(UUID().uuidString).app")
        let folder = app.appendingPathComponent("Contents/Resources/Library.bundle/ContentDatabaseV02.db/zh_TW.lproj")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: app) }
        let strings = ["InsP/Punchy Bottom": "寬闊底部", "AdiP/Punchy Bottom": "other", "InsP/Studio Grand": "錄音室大鋼琴"]
        try PropertyListSerialization.data(fromPropertyList: strings, format: .binary, options: 0)
            .write(to: folder.appendingPathComponent("Item.strings"))
        let table = try #require(PatchNames.table(locale: "zh-TW", app: app.path))
        #expect(table == ["Punchy Bottom": "寬闊底部", "Studio Grand": "錄音室大鋼琴"])
        #expect(PatchNames.table(locale: "zh-CN", app: app.path) == nil)
        #expect(PatchNames.table(locale: nil, app: app.path) == nil)
    }

    @Test(arguments: ["unfiltered", "chip and text", "just removed"])
    func loadThroughTransientBrowserResults(_ state: String) async throws {
        let logic = Logic()
        logic.shown = true
        logic.userNamed = true
        logic.patches = ["Other", "Vintage Upright"]
        if state != "chip and text" {
            logic.patches += (0..<1_000).map { "Other \($0)" }
        }
        logic.priorChip = state != "unfiltered"
        logic.draw(filter: nil)
        if state == "just removed" {
            #expect(AXHelpers.performAction(logic.b.element(13), kAXPressAction as String, runtime: logic.runtime.ax))
        }
        let typed = state == "chip and text" ? "warm pad" : ""
        logic.b.setAttribute(logic.field, kAXValueAttribute, typed)
        // A short intermediate list can persist across several polls.
        logic.transientCounts = state == "unfiltered" ? [] : [0, 1, 1, 1, 1, 0]
        let path = "Acoustic Piano/Vintage Upright"
        let result = await logic.load(path, disk: [path])
        #expect(result["state"] as? String == "A")
        #expect(logic.confirmations == 1 && logic.selections == 1)
        #expect(result["verify_source"] as? String == "channel_strip_setting")
        #expect(logic.strip.first == "Vintage Upright" && logic.tracks == ["Drums", "Bass"])
        let browser = try #require(PatchBrowser(in: logic.window, runtime: logic.runtime.ax))
        #expect(browser.filterButtons("Vintage").count == (state == "chip and text" ? 1 : 0))
        #expect(browser.searchText == typed && !logic.filtered)
    }

    @Test(arguments: [true, false], [3, 4])
    func originalHitDisappearsWhenTheFilterTakesEffect(_ reappears: Bool, redraw: Int) async {
        let logic = Logic()
        logic.shown = true
        logic.userNamed = true
        logic.strip[0] = "Vintage Upright"
        let original = (0..<120).map { $0 == 9 ? "Studio Grand" : "Other \($0)" }
        logic.patches = original
        logic.draw(filter: nil)
        logic.onResultsRead = { model in
            if model.confirmations == 1 && model.rowReads == redraw {
                model.onResultsRead = nil
                model.patches = Array(original.prefix(101))
                model.patches[9] = "Rim 1 - Doing Science"
                model.draw(filter: "Studio Grand")
            }
        }
        logic.onRemove = { model in
            model.patches = original
            if !reappears { model.patches[9] = "Other" }
        }
        let path = "Acoustic Piano/Studio Grand"
        let answer = await logic.load(path, disk: [path])
        #expect(answer["state"] as? String == (reappears ? "A" : "C"))
        #expect(logic.selections == (reappears ? 1 : 0))
        #expect(logic.strip.first == (reappears ? "Studio Grand" : "Vintage Upright"))
        #expect(logic.confirmations == 1 && !logic.filtered)
    }

    @Test func unavailableSortFallsBackToExactSearchOnTheSameTrack() async throws {
        let logic = Logic()
        logic.shown = true
        logic.userNamed = true
        logic.patches = ["Other", "Punchy Bottom"]
        logic.draw(filter: nil)
        let b = logic.b
        let more = b.element(30), instruments = b.element(31)
        b.setAttribute(more, kAXRoleAttribute, "AXButton")
        b.setAttribute(more, kAXDescriptionAttribute, AXLocalePolicy.patchBrowserMore.canonical)
        b.setAttribute(instruments, kAXRoleAttribute, "AXCheckBox")
        b.setAttribute(instruments, kAXDescriptionAttribute, AXLocalePolicy.patchBrowserInstruments.canonical)
        b.setAttribute(instruments, kAXValueAttribute, 1)
        b.setChildren(logic.panel, [logic.toggle, logic.field, more, instruments, logic.table])
        b.setAttribute(logic.field, kAXValueAttribute, "pending")
        let path = "Bass/Punchy Bottom"
        let answer = await logic.load(path, disk: [path])
        #expect(answer["state"] as? String == "A")
        #expect(answer["lookup_method"] as? String == "browser_search")
        let unavailable = try #require(answer["sort_unavailable"] as? Bool)
        #expect(unavailable)
        #expect(logic.confirmations == 1 && logic.selections == 1)
        #expect(logic.strip.first == "Punchy Bottom")
        #expect(logic.fieldText == "pending" && !logic.filtered && logic.shown)
    }

    @Test(arguments: ["ordinary", "allCategory", "instrumentsOff", "unreadScroll", "twoChips", "chipRedraw", "concurrentSearch", "retained", "mixerOnly", "noSetting", "wrongSetting", "slow", "duplicate", "descending", "windowMenu", "lateMenu", "duplicateMenu", "changedTrack", "changedSetting", "zh-Hans", "zh-Hans by a Korean Mac"])
    func sortedBrowserUsesRangesAndAccountsForEveryLoad(_ mode: String) async throws {
        let logic = Logic()
        logic.shown = true
        logic.userNamed = !["noSetting", "wrongSetting", "mixerOnly"].contains(mode)
        logic.patches = ["", "7th Player", "8-Bit Grit", "Studio Grand", "Sub Bass", "Warm Pad", ""]
        if mode == "changedTrack" { logic.tracks[1] = "Báss" }
        if mode == "descending" { logic.patches.reverse() }
        if mode == "duplicate" { logic.patches[5] = "Sub Bass" }
        // Rows of Logic 13.0.1 zh-CN in the order it shows them (indices 0, 31, 37, 5754 and 5830 of 5831): Han by pinyin, Latin
        // after Han. A Korean Mac puts 暗黑剧院 before 阿贝伍德, so its comparison passes the wanted row by.
        let chinese = mode.hasPrefix("zh-Hans")
        if chinese { logic.patches = ["", "8-Bit 粗糙感", "阿贝伍德", "暗黑剧院", "重击底部", "ZappBass - 深蓝色", ""] }
        let wanted = chinese ? "阿贝伍德" : "Sub Bass"
        logic.draw(filter: nil)
        let b = logic.b
        func e(_ n: Int) -> AXUIElement { b.element(n) }
        b.setAttribute(e(mode == "descending" || chinese ? 206 : 212), kAXSelectedAttribute, mode == "retained")
        b.setAttribute(logic.field, kAXValueAttribute, "pending")
        b.setAttribute(e(30), kAXRoleAttribute, "AXButton")
        b.setAttribute(e(30), kAXDescriptionAttribute, "More")
        b.setAttribute(e(31), kAXRoleAttribute, "AXCheckBox")
        b.setAttribute(e(31), kAXDescriptionAttribute, "Instruments")
        b.setAttribute(e(31), kAXValueAttribute, 1)
        b.setChildren(logic.panel, [logic.toggle, logic.field, e(30), e(31), logic.table])
        if mode == "windowMenu" || mode == "lateMenu" {
            b.setChildren(logic.window, b.makeAXRuntime().children(logic.window) + [e(32)])
            if mode == "windowMenu" {
                b.setAttribute(e(30), kAXDescriptionAttribute, "추가")
                b.setAttribute(e(31), kAXDescriptionAttribute, "악기")
            }
        } else {
            b.setChildren(logic.app, [e(32)])
        }
        b.setAttribute(e(32), kAXRoleAttribute, "AXMenu")
        b.setAttribute(e(34), kAXRoleAttribute, "AXMenu")
        for id in [33, 35, 36, 39, 40] {
            b.setAttribute(e(id), kAXRoleAttribute, "AXMenuItem")
            b.setAttribute(e(id), kAXEnabledAttribute, true)
        }
        b.setChildren(e(32), [e(33)])
        let korean = mode == "windowMenu" || mode == "ascendingKO"
        b.setAttribute(e(33), kAXTitleAttribute, korean ? "정렬 기준" : "Sort By")
        b.setChildren(e(33), [e(34)])
        b.setChildren(e(34), [e(35), e(36)])
        b.setAttribute(e(35), kAXTitleAttribute, korean ? "관련도" : "Relevance")
        b.setAttribute(e(36), kAXTitleAttribute, korean ? "이름" : "Name")
        if mode == "descending" || mode == "ascendingKO" {
            b.setChildren(e(34), [e(35), e(36), e(39)])
            b.setAttribute(e(39), kAXTitleAttribute, mode == "ascendingKO" ? "오름차순" : "Descending")
            b.setAttribute(e(39), "AXMenuItemMarkChar", "✓")
            b.setAttribute(e(36), "AXMenuItemMarkChar", "✓")
        } else {
            b.setAttribute(e(35), "AXMenuItemMarkChar", "✓")
        }
        if mode == "duplicateMenu" {
            b.setAttribute(e(40), kAXTitleAttribute, AXLocalePolicy.patchBrowserName.canonical)
            b.setChildren(e(34), [e(35), e(36), e(40)])
        }
        b.setAttribute(logic.table, kAXParentAttribute, e(37))
        b.setAttribute(e(37), "AXVerticalScrollBar", e(38))
        if mode != "unreadScroll" { b.setAttribute(e(38), kAXValueAttribute, 0.3) }
        logic.sortedMode = mode
        if mode == "allCategory" || mode == "instrumentsOff" {
            b.setAttribute(e(31), kAXValueAttribute, 0)
            b.setAttribute(e(45), kAXRoleAttribute, "AXCheckBox")
            b.setAttribute(e(45), kAXDescriptionAttribute, "All")
            b.setAttribute(e(45), kAXValueAttribute, 1)
            b.setChildren(logic.panel, [logic.toggle, logic.field, e(30), e(45), e(31), logic.table])
            logic.categories = [(e(45), mode == "instrumentsOff"), (e(31), mode == "allCategory")]
            b.setAttribute(e(46), kAXRoleAttribute, "AXButton")
            b.setAttribute(e(46), kAXDescriptionAttribute, "More")
            logic.more = (e(30), e(46))
            logic.replaces = mode == "instrumentsOff"
            b.setAttribute(logic.toggle, kAXValueAttribute, NSNumber(value: logic.replaces ? 1 : 0))
        }
        if mode == "twoChips" {
            logic.priorChip = true
            logic.secondChip = true
            logic.draw(filter: nil)
            logic.onSearch = { model in
                let label = model.b.attributeValue(model.chip, kAXDescriptionAttribute as String) as? String
                if label == "Vintage" {
                    model.priorChip = true
                    model.b.setAttribute(model.field, kAXValueAttribute, "Vintage")
                    model.editorClearsAt = .now + .milliseconds(80)
                } else if label == "Keys" { model.secondChip = true }
                model.draw(filter: nil)
            }
        }
        if mode == "chipRedraw" || mode == "concurrentSearch" {
            logic.priorChip = true
            logic.draw(filter: nil)
            logic.onSearch = { model in
                model.priorChip = model.b.attributeValue(model.chip, kAXDescriptionAttribute as String) as? String == "Vintage"
                model.draw(filter: nil)
                model.chipRedrawPending = true
            }
        }
        let path = chinese ? "Piano/Abbey Wood" : "Bass/Sub Bass"
        let answer = await logic.load(path, name: logic.tracks[1], disk: [path, "Piano/Studio Grand"],
                                      names: chinese ? ["Abbey Wood": "阿贝伍德"] : [:],
                                      collation: Locale(identifier: mode == "zh-Hans" ? "zh-Hans" : mode.hasPrefix("zh") ? "ko_KR" : "en_US"))
        if mode == "concurrentSearch" {
            #expect(logic.fieldText == "User edit" && logic.confirmations == 0)
            let restored = try #require(answer["browser_restored"] as? Bool)
            #expect(!restored)
            let failed = try #require(answer["browser_unrestored"] as? [String])
            #expect(failed.contains("text") && failed.contains("chips"))
            #expect(answer["state"] as? String == "A" && logic.strip.first == "Sub Bass")
            return
        }
        if mode == "twoChips" {
            #expect(logic.confirmations == 2 && logic.priorChip && logic.secondChip)
        } else if mode == "chipRedraw" {
            #expect(logic.confirmations == 1 && logic.priorChip)
            #expect(!logic.chipRedrawPending)
        } else {
            #expect(logic.confirmations == 0)
        }
        #expect(logic.rowReads == 0)
        #expect(answer["lookup_method"] as? String == "sorted_name")
        #expect(logic.fieldText == "pending")
        if mode == "duplicateMenu" {
            #expect(answer["state"] as? String == "C")
            #expect(logic.sortWrites.isEmpty && logic.selections == 0)
            return
        }
        let restored = try #require(answer["browser_restored"] as? Bool)
        if mode == "unreadScroll" {
            let unread = try #require(answer["scroll_unreadable"] as? Bool)
            #expect(unread && !restored)
            #expect(answer["browser_unrestored"] as? [String] == ["scroll_unreadable"])
        } else {
            #expect(restored, "\(answer["browser_unrestored"] ?? "")")
            if mode == "chipRedraw" { #expect(answer["scroll_unreadable"] == nil) }
        }
        #expect(logic.sortWrites == (mode == "descending" ? [] : ["Name", "Relevance"]))
        if !logic.categories.isEmpty {
            #expect(b.attributeValue(e(45), kAXValueAttribute as String) as? Int == 1)
            #expect(mode == "instrumentsOff" ? logic.replaces : !logic.replaces)
        }
        switch mode {
        case "instrumentsOff":
            #expect(answer["error"] as? String == "unsupported_state")
            #expect(logic.selections == 0)
        case "noSetting", "wrongSetting":
            #expect(logic.tracks[1] == "Sub Bass")
            #expect(answer["state"] as? String == "B")
            #expect(answer["verify_source"] == nil)
            if mode == "noSetting" { _ = try #require(answer["setting_unread"] as? String) }
        case "duplicate", "changedTrack", "changedSetting":
            #expect(answer["state"] as? String == "C")
            #expect(logic.selections == 0)
        case "zh-Hans by a Korean Mac":
            #expect(answer["state"] as? String == "C" && answer["error"] as? String == "element_not_found")
            #expect(logic.selections == 0)
        case "retained":
            #expect(answer["state"] as? String == "A")
            let retained = try #require(answer["row_already_selected"] as? Bool)
            #expect(retained && logic.replaces && logic.previews == ["Studio Grand"])
            #expect(logic.selections == 1 && logic.strip[0] == "Sub Bass")
            #expect(answer["verify_source"] as? String == "channel_strip_setting")
        default:
            #expect(answer["state"] as? String == "A", "\(answer["hint"] ?? "")")
            #expect(logic.selections == 1)
            #expect(logic.strip[0] == wanted)
            #expect(answer["verify_source"] as? String == "channel_strip_setting")
        }
    }

    @Test func restoredRowsHaveTimeForTheDuplicateCheckAfterTwoRedraws() async {
        // Real time decides here. A CI machine that stood still during one of the redraws gets three tries.
        for attempt in 1...3 {
            let logic = Logic()
            logic.shown = true
            logic.userNamed = true
            logic.strip[0] = "Vintage Upright"
            let original = (0..<120).map { $0 == 9 ? "Studio Grand" : "Other \($0)" }
            logic.patches = original
            logic.draw(filter: nil)
            // Each redraw ends within its own limit (1.5 s, then 3 s), but together
            // they exhaust the old shared 2.5 s limit.
            logic.onSearch = { model in
                model.patches = Array(original.suffix(101))
                model.draw(filter: "Studio Grand")
                model.redraw = (original.count, .now + .milliseconds(900))
            }
            logic.onRemove = { model in
                model.patches = original
                model.redraw = (101, .now + .milliseconds(1700))
            }
            let path = "Acoustic Piano/Studio Grand"
            let result = await logic.load(path, disk: [path])
            guard result["state"] as? String == "A" || attempt == 3 else { continue }
            #expect(result["state"] as? String == "A")
            #expect(logic.strip.first == "Studio Grand")
            #expect(logic.confirmations == 1 && logic.selections == 1 && !logic.filtered)
            return
        }
    }

    @Test func waitsForNewCountAndBisectsTheNameColumn() async {
        let logic = Logic()
        let column = logic.b.element(16)
        logic.b.setAttribute(logic.table, kAXColumnsAttribute, [column])
        logic.b.setAttribute(column, kAXTitleAttribute, "Name")
        logic.b.setAttribute(column, kAXSortDirectionAttribute, kAXAscendingSortDirectionValue)
        logic.onResultsRead = { model in
            if model.confirmations == 1 && model.rowReads == 3 {
                #expect(model.nameReads == 0)
                model.patches = (0..<1001).map { "Other \($0)" } + ["Sub Bass"]
                model.draw(filter: "Sub Bass")
            }
        }
        let result = await logic.load()
        #expect(result["state"] as? String == "A")
        #expect(logic.selections == 1 && logic.nameReads < 25)
        if logic.countSamples.count >= 4 {
            #expect(logic.countSamples[2].duration(to: logic.countSamples[3]) >= .milliseconds(100))
        } else { Issue.record("Missing changed-count confirmation") }
    }

    @Test func localSearchLimitReportsTheTableAndWorkDone() async {
        let logic = Logic()
        logic.onSearch = { $0.patches = []; $0.draw(filter: "Sub Bass") }
        let result = await logic.load()
        #expect(result["error"] as? String == "search_limit_reached")
        #expect(result["rows"] as? Int == 0 && result["scanned"] as? Int == 0)
        #expect(logic.selections == 0 && !logic.filtered)
    }

    @Test func stableFilteredTableMayHaveMoreThanAThousandRows() async {
        let logic = Logic()
        logic.patches += (0..<999).map { "Other \($0)" }
        let result = await logic.load()
        #expect(result["state"] as? String == "A")
        #expect(logic.selections == 1 && logic.strip.first == "Sub Bass")
        #expect(logic.confirmations == 1 && !logic.filtered && !logic.shown)
    }

    @Test(arguments: [1, 2])
    func rebuiltListIsSearchedAgainOnlyOnceBeforeSelection(_ rebuilds: Int) async {
        let logic = Logic()
        logic.onStripRead = { model in
            #expect(model.rowReads >= 2)
            if model.patches.count == 3 || rebuilds == 2 {
                model.patches.insert("New", at: 0)
                model.draw(filter: "Sub Bass")
            }
        }
        let result = await logic.load()
        #expect(logic.confirmations == 1)
        #expect(logic.selections == (rebuilds == 1 ? 1 : 0))
        #expect(result["state"] as? String == (rebuilds == 1 ? "A" : "C"))
        #expect(!logic.filtered && !logic.shown)
    }

    @Test func sameCountWithAReusedRowNeedsAFreshName() async {
        let logic = Logic()
        logic.onStripRead = { model in
            model.onStripRead = nil
            model.patches.swapAt(0, 1)
            model.draw(filter: "Sub Bass")
        }
        let result = await logic.load()
        #expect(result["state"] as? String == "A")
        #expect(logic.selections == 1 && logic.strip.first == "Sub Bass")
    }

    /// Measured: 'Kick - Neo Soul' stood at row 471 of its own search.
    @Test func anExactNameFarDownTheHitsIsFound() async {
        let logic = Logic(); logic.patches = (0..<150).map { "Other \($0)" } + ["Sub Bass"]
        #expect(await logic.load()["state"] as? String == "A")
        #expect(logic.selections == 1)
    }

    @Test func onlyTheExactNameCounts() async {
        let logic = Logic(); logic.patches = ["Sub Bass 2", "sub bass"]
        #expect(await logic.load()["error"] as? String == "element_not_found")
        #expect(logic.selections == 0 && !logic.shown)
    }

    @Test func aPathThatIsNotOnDiskTouchesNothing() async {
        let logic = Logic()
        #expect(await logic.load("Bass/Nothing")["error"] as? String == "path_not_in_library")
        #expect(logic.menuPresses == 0 && logic.selections == 0)
    }

    @Test(arguments: [(false, "unsupported_track_type"), (nil, "readback_unavailable")] as [(Bool?, String)])
    func onlyAReadInstrumentTrackIsATarget(_ reading: Bool?, _ error: String) async {
        let logic = Logic()
        #expect(await logic.load(instrument: reading)["error"] as? String == error)
        #expect(logic.menuPresses == 0 && logic.selections == 0)
    }

    /// Logic loads the patch on whatever is selected at that moment.
    @Test func aSelectionThatMovesWhileTheBrowserIsReadLoadsNothing() async {
        let logic = Logic(); logic.onSearch = { $0.selected = 0; $0.drawTracks() }
        #expect(await logic.load()["error"] as? String == "target_identity_mismatch")
        #expect(logic.selections == 0 && logic.tracks == ["Drums", "Bass"] && !logic.shown)
    }

    @Test func targetSwitchDuringSettingReadStopsFallback() async {
        let logic = Logic()
        logic.onStripRead = { model in model.selected = 0; model.drawTracks() }
        let result = await logic.load()
        #expect(result["state"] as? String == "C")
        #expect(logic.selections == 0 && logic.strip.first == "Studio Grand")
    }

    @Test func failedConfirmRestoresPendingSearch() async {
        let logic = Logic()
        logic.shown = true
        logic.draw(filter: nil)
        logic.b.setAttribute(logic.field, kAXValueAttribute, "pending")
        logic.rejectConfirm = true
        let result = await logic.load()
        #expect(result["state"] as? String == "C")
        #expect(logic.fieldText == "pending" && logic.selections == 0)
    }

    @Test func anotherTrackSelectedOrRenamedIsRefusedBeforeTheBrowserOpens() async {
        let logic = Logic(); logic.selected = 0; logic.drawTracks()
        #expect(await logic.load()["error"] as? String == "selection_not_exclusive")
        let renamed = Logic()
        #expect(await renamed.load(name: "Lead")["state"] as? String == "C")
        #expect(logic.menuPresses == 0 && renamed.menuPresses == 0)
    }

    @Test func targetChangeDuringPreviewRestoresReplaceWithoutLoading() async {
        let logic = Logic()
        logic.patches[0] = "Studio Grand"
        logic.switchDuringPreview = true
        logic.b.setAttribute(logic.b.element(203), kAXSelectedAttribute, true)
        let result = await logic.load()
        #expect(result["state"] as? String == "C")
        #expect(logic.previews == ["Studio Grand"] && logic.replaces)
        #expect(logic.selected == 0 && logic.selections == 0 && logic.strip.first == "Studio Grand")
    }

    @Test(arguments: [true, false])
    func retainedBrowserRowDoesNotProveATrackLoad(_ samePatch: Bool) async {
        let logic = Logic()
        logic.patches[0] = "Studio Grand"
        if samePatch { logic.strip[0] = "Sub Bass" }
        logic.b.setAttribute(logic.b.element(203), kAXSelectedAttribute, true)
        let before = logic.strip
        let answer = await logic.load()
        if !samePatch {
            #expect(answer["state"] as? String == "A")
            #expect(logic.replaces && logic.previews == ["Studio Grand"])
            #expect(logic.selections == 1 && logic.strip.first == "Sub Bass")
            return
        }
        #expect(answer["state"] as? String == "C")
        do {
            let held = answer["row_already_selected"] as? Bool == true
            #expect(held)
        }
        do {
            let held = answer["write_attempted"] as? Bool == false
            #expect(held)
        }
        do {
            let held = answer["safe_to_retry"] as? Bool == false
            #expect(held)
        }
        #expect(logic.selections == 0 && logic.strip == before && !logic.shown && !logic.filtered)
    }

    @Test func deadlineDuringSearchRemovesTheFilterAndClosesTheBrowser() async {
        let logic = Logic()
        let end = ContinuousClock.now + .milliseconds(300)
        logic.onSearch = { _ in
            while ContinuousClock.now < end { Thread.sleep(forTimeInterval: 0.005) }
        }
        let answer = await OperationTraceContext.$current.withValue(OperationTraceContext(deadline: end)) {
            await logic.load()
        }
        #expect(answer["error"] as? String == "readback_unavailable")
        do {
            let held = answer["browser_restored"] as? Bool == true
            #expect(held)
        }
        #expect(logic.menuPresses == 2 && !logic.shown && !logic.filtered && logic.selections == 0)
    }

    @Test func aPatchThatDoesNotShowUpOnTheTrackIsNotConfirmed() async throws {
        let logic = Logic(); logic.loads = false
        let answer = await logic.load()
        #expect(answer["state"] as? String == "B" && answer["reason"] as? String == "readback_mismatch")
        let retry = try #require(answer["safe_to_retry"] as? Bool)
        #expect(!retry)
        #expect(logic.selections == 1)
    }

    /// Logic keeps a name the user gave the track. The strip's Setting button then shows the patch.
    @Test(arguments: ["Bass", "Sub Bass"])
    func aTrackTheUserNamedIsProvedByItsChannelStrip(_ name: String) async {
        let logic = Logic(); logic.userNamed = true; logic.tracks = ["Drums", name]; logic.drawTracks()
        let answer = await logic.load(name: name)
        #expect(answer["state"] as? String == "A" && answer["verify_source"] as? String == "channel_strip_setting")
        #expect(answer["observed_track_name"] as? String == name && answer["observed_patch_name"] as? String == "Sub Bass")
    }

    @Test(arguments: ["noSetting", "wrongSetting"])
    func searchCannotCertifyByTrackNameAlone(_ mode: String) async {
        let logic = Logic()
        logic.sortedMode = mode
        let answer = await logic.load()
        #expect(logic.tracks[1] == "Sub Bass")
        #expect(answer["state"] as? String == "B")
    }

    /// Nothing on the track changes when the patch was there before, so nothing proves a load.
    @Test func aPatchThatWasAlreadyOnTheTrackIsNotConfirmed() async {
        let logic = Logic(); logic.tracks = ["Drums", "Sub Bass"]; logic.strip[0] = "Sub Bass"; logic.drawTracks()
        let answer = await logic.load(name: "Sub Bass")
        #expect(answer["state"] as? String == "B" && answer["reason"] as? String == "noop_unobservable")
        #expect(logic.selections == 1)
    }
}

/// Logic's Browser puts a table of thousands of rows into the main window. Measured on 13.0: with it open, one
/// mute took 21 to 25 s, nearly all of it in the search for the track rail, which read every row and cell.
@Suite("Searches for a part of the main window do not read the Browser's rows")
struct OpenBrowserWindowSearchTests {
    private final class Reads: @unchecked Sendable { var rows = 0 }

    @Test func deadlineExpiresDuringTheFirstRead() {
        let b = FakeAXRuntimeBuilder(), reads = Reads()
        let root = b.element(1), child = b.element(2)
        let ax = b.makeAXRuntime(attributeValueHandler: { _, _ in reads.rows += 1; return nil },
            childrenHandler: { _ in
                reads.rows += 1
                Thread.sleep(forTimeInterval: 0.025)
                return [child]
            }, setAttributeHandler: nil, performActionHandler: nil)
        OperationTraceContext.$current.withValue(OperationTraceContext(deadline: .now + .milliseconds(10))) {
            let hits = AXHelpers.deadlineSearch { AXHelpers.findAllDescendants(of: root, role: kAXGroupRole, runtime: ax) }
            #expect(hits.isEmpty)
        }
        #expect(reads.rows == 1)
    }

    @Test func walkersStopAtTheRequestBoundary() {
        let b = FakeAXRuntimeBuilder(), reads = Reads()
        let root = b.element(1), child = b.element(2)
        b.setChildren(root, [child])
        b.setAttribute(child, kAXRoleAttribute, kAXGroupRole)
        let ax = b.makeLogicRuntime(appElement: root, attributeValueHandler: { _, _ in
            reads.rows += 1
            return nil
        }, childrenHandler: { _ in reads.rows += 1; return nil },
        setAttributeHandler: nil, performActionHandler: nil).ax
        OperationTraceContext.$current.withValue(OperationTraceContext(deadline: .now)) {
            let runtime = b.makeLogicRuntime(appElement: root)
            if case .unreadable = AXLogicProElements.allTrackHeadersRead(in: root, runtime: runtime) {
            } else { Issue.record("An interrupted rail must be unreadable") }
            AXHelpers.deadlineSearch {
                if case .success = AccessibilityChannel.trackContent(in: root, runtime: runtime) {
                    Issue.record("An interrupted search cannot identify track content")
                }
                if case .absent = AXLogicProElements.arrangeWindowRead(runtime: runtime) {
                    Issue.record("A stopped window read cannot prove absence")
                }
                #expect(AXHelpers.findDescendant(of: root, runtime: ax) == nil)
                #expect(AXHelpers.findAllDescendants(of: root, runtime: ax).isEmpty)
                #expect(AXHelpers.findOutsideFileLists(in: root, maxDepth: 4, runtime: ax).isEmpty)
                if case .success = AXHelpers.censusDescendantResult(of: root, runtime: ax) {
                    Issue.record("A stopped census cannot prove absence")
                }
            }
            #expect(reads.rows == 0)
            #expect(!AXHelpers.walkStopped)
            #expect(AXHelpers.findChild(of: root, role: kAXGroupRole, runtime: ax) != nil)
        }
        OperationTraceContext.$current.withValue(OperationTraceContext(cancellationRequested: { true })) {
            AXHelpers.deadlineSearch {
                #expect(!AXHelpers.walkStopped)
                #expect(AXHelpers.findAllDescendants(of: root, role: kAXGroupRole, runtime: ax).count == 1)
            }
        }
    }

    @Test func theRailTheTracksTheMixerTheTransportAndTheZoomAreSearchedOutsideTheTable() throws {
        let b = FakeAXRuntimeBuilder(), reads = Reads()
        let app = b.element(1), window = b.element(2), panel = b.element(3), table = b.element(4), rail = b.element(5), header = b.element(6), content = b.element(7)
        b.setAttribute(app, kAXMainWindowAttribute, window); b.setAttribute(app, kAXWindowsAttribute, [window])
        for (e, role) in [(panel, kAXGroupRole), (table, kAXTableRole), (rail, kAXGroupRole), (header, kAXLayoutItemRole), (content, kAXGroupRole)] { b.setAttribute(e, kAXRoleAttribute, role) }
        b.setAttribute(rail, kAXSelectedChildrenAttribute, [header]); b.setChildren(rail, [header])
        b.setAttribute(content, kAXDescriptionAttribute, AXLocalePolicy.trackContentExplicit.canonical)
        let rows = (0..<4_600).map { b.element(100 + $0) }
        for row in rows { b.setAttribute(row, kAXRoleAttribute, kAXRowRole) }
        b.setChildren(window, [panel, rail, content]); b.setChildren(panel, [table]); b.setChildren(table, rows)
        let rowIDs = Set(rows.map { b.elementID($0) })
        let isRow: @Sendable (AXUIElement) -> Bool = { rowIDs.contains(b.elementID($0)) }
        let runtime = b.makeLogicRuntime(
            appElement: app,
            attributeValueHandler: { e, _ in if isRow(e) { reads.rows += 1 }; return nil },
            childrenHandler: { e in if isRow(e) { reads.rows += 1 }; return nil },
            setAttributeHandler: nil, performActionHandler: nil)

        let found = try #require(AXLogicProElements.getTrackHeaders(runtime: runtime))
        #expect(CFEqual(found, rail))
        let tracks = try AccessibilityChannel.trackContent(in: window, runtime: runtime).get()
        #expect(CFEqual(tracks, content))
        guard case .read(let shared) = AXLogicProElements.allTrackHeadersRead(in: window, runtime: runtime),
              case .read(let verified) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime) else {
            Issue.record("the headers did not read"); return
        }
        #expect(shared.count == 1 && verified.count == 1)
        _ = AXLogicProElements.getMixerArea(runtime: runtime)
        _ = AXLogicProElements.getTransportBar(runtime: runtime)
        _ = AXLogicProElements.getArrangementArea(runtime: runtime)
        #expect(reads.rows == 0)

        b.controlBatchReadsEnabled = true
        let guarded = b.makeLogicRuntime(appElement: app, attributeValueHandler: nil, childrenHandler: { e in
            if CFEqual(e, table) { reads.rows += 1 }
            return nil
        }, childrenResultHandler: { e in
            if CFEqual(e, table) { reads.rows += 1 }
            return nil
        }, setAttributeHandler: nil, performActionHandler: nil).ax
        _ = AXHelpers.findAllDescendants(of: window, role: kAXGroupRole, outsideContentTables: true,
                                         runtime: guarded, batchingRoleAndChildren: true)
        _ = try AXHelpers.censusDescendantResult(of: window, role: kAXTableRole, runtime: guarded,
                                                leafRoles: AXHelpers.contentTableRoles).get()
        #expect(reads.rows == 0)

        // A search that wants what is in the table still gets it.
        #expect(AXHelpers.findAllDescendants(of: window, role: kAXRowRole, runtime: runtime.ax).count == rows.count)
        #expect(AXHelpers.findAllDescendants(of: window, role: kAXTableRole, outsideContentTables: true, runtime: runtime.ax).count == 1)
    }

    /// After a rename Logic 13 keeps the old name in the strip's description until it rebuilds the strip.
    @Test func theInspectorStripIsFoundByItsNameField() {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(1), window = b.element(2), strip = b.element(3), name = b.element(4), slot = b.element(5), setting = b.element(6)
        b.setAttribute(app, kAXMainWindowAttribute, window); b.setAttribute(app, kAXWindowsAttribute, [window])
        b.setAttribute(strip, kAXRoleAttribute, kAXLayoutItemRole); b.setAttribute(strip, kAXDescriptionAttribute, "Imported take")
        b.setAttribute(strip, kAXHelpAttribute, AXLocalePolicy.inspectorChannelStripHelpPrefix.canonical + ". ")
        b.setAttribute(name, kAXRoleAttribute, kAXTextFieldRole); b.setAttribute(name, kAXDescriptionAttribute, AXLocalePolicy.mixerStripNameField.canonical)
        b.setAttribute(name, kAXValueAttribute, "피아노 Übung")
        b.setAttribute(slot, kAXRoleAttribute, kAXButtonRole); b.setAttribute(slot, kAXHelpAttribute, AXLocalePolicy.midiEffectSlotHelpKeyword.canonical + ". ")
        b.setAttribute(setting, kAXRoleAttribute, kAXButtonRole); b.setAttribute(setting, kAXDescriptionAttribute, "Vintage Upright")
        b.setChildren(window, [strip]); b.setChildren(strip, [name, slot, setting])
        let runtime = b.makeLogicRuntime(appElement: app)
        #expect(AXLogicProElements.inspectorStripReading(expectedName: "피아노 Übung", runtime: runtime) == .instrumentFamily)
        #expect(AXLogicProElements.inspectorStripButtons(expectedName: "피아노 Übung", runtime: runtime) == ["Vintage Upright"])
        #expect(AXLogicProElements.inspectorStripButtons(expectedName: "Imported take", runtime: runtime) == nil)
    }
}

private final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
