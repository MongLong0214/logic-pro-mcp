@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// A marker operation that opens Logic's Marker List closes it again and puts the focus back.
/// Measured on Logic 13: after create_marker the Marker List window stayed open and the key view
/// was an AXTable inside it, so the next operation read focus_moved.
@Suite(.serialized) struct MarkerListRestorationTests {
    private final class Screen: @unchecked Sendable {
        let builder = FakeAXRuntimeBuilder()
        let app: AXUIElement
        let arrange: AXUIElement
        let list: AXUIElement
        let close: AXUIElement
        let strip: AXUIElement
        let listTable: AXUIElement
        /// A second project, for the user switching to it while an operation holds the list.
        let otherArrange: AXUIElement
        let otherList: AXUIElement
        let otherClose: AXUIElement
        let otherStrip: AXUIElement
        let lock = NSLock()
        var closePressable = true
        var focusWritable = true
        var presses = 0
        var otherPresses = 0
        /// The app's AXWindows read fails (the census is unavailable), as an AX status, not as [].
        var windowsUnreadable = false
        /// After the close is pressed, the census can no longer be read.
        var windowsUnreadableAfterPress = false
        /// The app's focused-window and focused-element reads fail.
        var focusUnreadable = false
        /// The main window's AXDocument read fails.
        var mainDocumentUnreadable = false

        init(listOpen: Bool) {
            app = builder.element(1)
            arrange = builder.element(2)
            list = builder.element(3)
            close = builder.element(4)
            strip = builder.element(5)
            listTable = builder.element(6)
            otherArrange = builder.element(7)
            otherList = builder.element(8)
            otherClose = builder.element(9)
            otherStrip = builder.element(10)
            builder.setAttribute(otherArrange, kAXTitleAttribute as String, "Q.logicx - 트랙")
            builder.setAttribute(otherArrange, kAXDocumentAttribute as String, "/Q.logicx")
            builder.setAttribute(otherList, kAXTitleAttribute as String, "Q.logicx - 마커 목록")
            builder.setAttribute(otherList, kAXDocumentAttribute as String, "/Q.logicx")
            builder.setAttribute(otherList, kAXCloseButtonAttribute as String, otherClose)
            builder.setAttribute(otherClose, kAXRoleAttribute as String, kAXButtonRole as String)
            builder.setAttribute(otherStrip, kAXWindowAttribute as String, otherArrange)
            builder.setAttribute(app, kAXMainWindowAttribute as String, arrange)
            builder.setAttribute(arrange, kAXTitleAttribute as String, "P.logicx - 트랙")
            builder.setAttribute(arrange, kAXDocumentAttribute as String, "/P.logicx")
            builder.setAttribute(list, kAXTitleAttribute as String, "P.logicx - 마커 목록")
            builder.setAttribute(list, kAXDocumentAttribute as String, "/P.logicx")
            builder.setAttribute(list, kAXCloseButtonAttribute as String, close)
            builder.setAttribute(close, kAXRoleAttribute as String, kAXButtonRole as String)
            builder.setAttribute(strip, kAXWindowAttribute as String, arrange)
            builder.setAttribute(listTable, kAXWindowAttribute as String, list)
            builder.setAttribute(app, kAXFocusedWindowAttribute as String, arrange)
            builder.setAttribute(app, kAXFocusedUIElementAttribute as String, strip)
            builder.setAttribute(app, kAXWindowsAttribute as String, listOpen ? [arrange, list] : [arrange])
        }

        /// What the operation does to the screen: open the list and move the key view into it.
        /// `between` runs after the list appears and before the opener registers it: the window in
        /// which the opener awaits the menu action and the user can still act.
        func openList(
            _ ledgerRuntime: AXLogicProElements.Runtime,
            record: Bool = true,
            between: () -> Void = {}
        ) {
            // The opener reads the screen it found, then records the exact list window it saw
            // appear and that window's project, as `defaultOpenMarkerList` does.
            let origin = record
                ? AccessibilityChannel.markerListOrigin(runtime: ledgerRuntime, listWasOpen: false) : nil
            builder.setAttribute(app, kAXWindowsAttribute as String, [arrange, list])
            builder.setAttribute(app, kAXFocusedWindowAttribute as String, list)
            builder.setAttribute(app, kAXFocusedUIElementAttribute as String, listTable)
            between()
            if let origin, let binding = AXLogicProElements.markerListBinding(runtime: ledgerRuntime) {
                AccessibilityChannel.recordOpenedMarkerList(origin, opened: binding)
            }
        }

        /// The user switches to another open project and opens ITS Marker List.
        func switchToOtherProject() {
            setWindows(windows + [otherArrange, otherList])
            builder.setAttribute(app, kAXMainWindowAttribute as String, otherArrange)
            builder.setAttribute(app, kAXFocusedWindowAttribute as String, otherArrange)
            builder.setAttribute(app, kAXFocusedUIElementAttribute as String, otherStrip)
        }

        var windows: [AXUIElement] {
            builder.attributeValue(app, kAXWindowsAttribute as String) as? [AXUIElement] ?? []
        }

        func setWindows(_ value: [AXUIElement]) {
            builder.setAttribute(app, kAXWindowsAttribute as String, value)
        }

        var windowCount: Int {
            (builder.makeAXRuntime().attributeValue(app, kAXWindowsAttribute as String) as? [AXUIElement])?.count ?? -1
        }

        var focusedElement: AXUIElement? {
            builder.makeAXRuntime().attributeValue(app, kAXFocusedUIElementAttribute as String) as! AXUIElement?
        }

        /// Whether a read of `attribute` on `element` fails with an AX status right now.
        private func readFails(_ element: AXUIElement, _ attribute: String) -> Bool {
            if mainDocumentUnreadable, CFEqual(element, arrange), attribute == kAXDocumentAttribute as String {
                return true
            }
            guard CFEqual(element, app) else { return false }
            if attribute == kAXWindowsAttribute as String { return windowsUnreadable }
            if attribute == kAXFocusedWindowAttribute as String
                || attribute == kAXFocusedUIElementAttribute as String { return focusUnreadable }
            return false
        }

        var runtime: AXLogicProElements.Runtime {
            builder.makeLogicRuntime(
                appElement: app,
                attributeValueHandler: { [self] element, attribute in
                    readFails(element, attribute) ? .some(nil) : nil
                },
                attributeValueResultHandler: { [self] element, attribute in
                    readFails(element, attribute)
                        ? .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)) : nil
                },
                setAttributeHandler: { [self] element, attribute, value in
                    guard attribute == kAXFocusedAttribute as String, focusWritable else { return false }
                    let owner = CFEqual(element, strip) ? arrange
                        : CFEqual(element, otherStrip) ? otherArrange : list
                    builder.setAttribute(app, kAXFocusedUIElementAttribute as String, element)
                    builder.setAttribute(app, kAXFocusedWindowAttribute as String, owner)
                    return true
                },
                performActionHandler: { [self] element, action in
                    guard action == kAXPressAction as String else { return false }
                    if CFEqual(element, otherClose) {
                        otherPresses += 1
                        setWindows(windows.filter { !CFEqual($0, otherList) })
                        return true
                    }
                    guard CFEqual(element, close) else { return false }
                    presses += 1
                    if closePressable { setWindows(windows.filter { !CFEqual($0, list) }) }
                    if windowsUnreadableAfterPress { windowsUnreadable = true }
                    return true
                })
        }
    }

    private static func body(_ result: ChannelResult) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any] ?? [:]
    }

    @Test func aListTheOperationOpenedIsClosedAndFocusReturns() async {
        let screen = Screen(listOpen: false)
        let runtime = screen.runtime
        let result = await AccessibilityChannel.withMarkerListRestored(runtime: runtime) {
            screen.openList(runtime)
            return .success(#"{"success":true}"#)
        }
        let body = Self.body(result)
        let closedReported = body["marker_list_closed"] as? Bool ?? false
        #expect(closedReported, "\(body)")
        let restoredReported = body["ui_restored"] as? Bool ?? false
        #expect(restoredReported, "\(body)")
        #expect(screen.windowCount == 1)
        let focusBack = screen.focusedElement.map { CFEqual($0, screen.strip) } ?? false
        #expect(focusBack)
        #expect(result.isSuccess)
    }

    @Test func aListTheUserAlreadyHadOpenIsLeftAlone() async {
        let screen = Screen(listOpen: true)
        let runtime = screen.runtime
        let result = await AccessibilityChannel.withMarkerListRestored(runtime: runtime) {
            .success(#"{"success":true}"#)
        }
        #expect(screen.presses == 0)
        #expect(screen.windowCount == 2)
        #expect(Self.body(result)["marker_list_closed"] == nil)
    }

    /// #2048: create_marker opens the list, names the marker with a command of its own and reads the list again.
    @Test func aStepLeavesTheListOfItsCallerOpenAndTheCallerClosesIt() async {
        let screen = Screen(listOpen: false)
        let runtime = screen.runtime
        screen.openList(runtime)
        let step = await AccessibilityChannel.withMarkerListRestored(runtime: runtime) { .success(#"{"success":true}"#) }
        #expect(Self.body(step)["marker_list_closed"] == nil)
        #expect(screen.presses == 0)
        #expect(screen.windowCount == 2)
        let released = Self.body(await AccessibilityChannel.releaseMarkerList(runtime: runtime))
        let closedReported = released["marker_list_closed"] as? Bool ?? false
        #expect(closedReported, "\(released)")
        #expect(screen.presses == 1)
        #expect(screen.windowCount == 1)
    }

    @Test func aListThatWillNotCloseIsReportedAsStillOpen() async {
        let screen = Screen(listOpen: false)
        screen.closePressable = false
        let runtime = screen.runtime
        let result = await AccessibilityChannel.withMarkerListRestored(runtime: runtime) {
            screen.openList(runtime)
            return .success(#"{"success":true}"#)
        }
        let body = Self.body(result)
        let closedReported = body["marker_list_closed"] as? Bool ?? true
        #expect(!closedReported, "\(body)")
        let restoredReported = body["ui_restored"] as? Bool ?? true
        #expect(!restoredReported, "\(body)")
        #expect(body["ui_restore_reason"] as? String == "the Marker List window did not close", "\(body)")
    }

    @Test func focusThatCannotBeRestoredIsReportedNotClaimed() async {
        let screen = Screen(listOpen: false)
        screen.focusWritable = false
        let runtime = screen.runtime
        let result = await AccessibilityChannel.withMarkerListRestored(runtime: runtime) {
            screen.openList(runtime)
            return .success(#"{"success":true}"#)
        }
        let body = Self.body(result)
        let closedReported = body["marker_list_closed"] as? Bool ?? false
        #expect(closedReported, "\(body)")
        let restoredReported = body["ui_restored"] as? Bool ?? true
        #expect(!restoredReported, "\(body)")
    }

    @Test func aFailedOperationStillClosesWhatItOpened() async {
        let screen = Screen(listOpen: false)
        let runtime = screen.runtime
        let result = await AccessibilityChannel.withMarkerListRestored(runtime: runtime) {
            screen.openList(runtime)
            return .error(#"{"success":false}"#)
        }
        #expect(!result.isSuccess)
        #expect(screen.windowCount == 1)
    }

    @Test func anEntryThatMovedFocusIsFollowedByARestoreAndTheReReadDecides() {
        let screen = Screen(listOpen: false)
        let runtime = screen.runtime
        let result = AccessibilityChannel.withFocusRestored(runtime: runtime) {
            screen.openList(runtime, record: false)
            return .success(#"{"success":true}"#)
        }
        let restored = Self.body(result)["focus_restored"] as? Bool ?? false
        #expect(restored, "\(Self.body(result))")
        let focusBack = screen.focusedElement.map { CFEqual($0, screen.strip) } ?? false
        #expect(focusBack)
    }

    @Test func anEntryWhoseFocusCannotBeRestoredSaysSo() {
        let screen = Screen(listOpen: false)
        screen.focusWritable = false
        let runtime = screen.runtime
        let result = AccessibilityChannel.withFocusRestored(runtime: runtime) {
            screen.openList(runtime, record: false)
            return .success(#"{"success":true}"#)
        }
        let restored = Self.body(result)["focus_restored"] as? Bool ?? true
        #expect(!restored, "\(Self.body(result))")
    }

    // MARK: - Ownership and observation

    /// The user moves to another project and opens ITS Marker List while this operation holds its
    /// own. Cleanup closes only the window it opened, never the other project's, and does not pull
    /// the focus back to a project the user has left.
    @Test func anotherProjectsMarkerListIsNeverClosedAndItsFocusIsNotTaken() async {
        let screen = Screen(listOpen: false)
        let runtime = screen.runtime
        let result = await AccessibilityChannel.withMarkerListRestored(runtime: runtime) {
            screen.openList(runtime)
            screen.switchToOtherProject()
            return .success(#"{"success":true}"#)
        }
        let body = Self.body(result)
        #expect(screen.otherPresses == 0, "the other project's list was pressed closed: \(body)")
        #expect(screen.windows.contains { CFEqual($0, screen.otherList) }, "\(body)")
        #expect(!screen.windows.contains { CFEqual($0, screen.list) }, "the list this operation opened is closed")
        let focusStayed = screen.focusedElement.map { CFEqual($0, screen.otherStrip) } ?? false
        #expect(focusStayed, "focus was pulled back to the project the user left: \(body)")
        let restoredReported = body["ui_restored"] as? Bool ?? true
        #expect(!restoredReported, "\(body)")
    }

    /// A window census that cannot be read proves nothing about the list: it is not "closed".
    @Test func aCensusThatCannotBeReadNeverReportsTheListClosed() async {
        let screen = Screen(listOpen: false)
        let runtime = screen.runtime
        let result = await AccessibilityChannel.withMarkerListRestored(runtime: runtime) {
            screen.openList(runtime)
            screen.windowsUnreadable = true
            return .success(#"{"success":true}"#)
        }
        let body = Self.body(result)
        let closedReported = body["marker_list_closed"] as? Bool ?? true
        #expect(!closedReported, "\(body)")
        let restoredReported = body["ui_restored"] as? Bool ?? true
        #expect(!restoredReported, "\(body)")
    }

    /// The close was pressed, and the census then failed. The list may still be open.
    @Test func aCensusThatFailsAfterTheCloseIsPressedLeavesClosureUnverified() async {
        let screen = Screen(listOpen: false)
        screen.closePressable = false
        screen.windowsUnreadableAfterPress = true
        let runtime = screen.runtime
        let result = await AccessibilityChannel.withMarkerListRestored(runtime: runtime) {
            screen.openList(runtime)
            return .success(#"{"success":true}"#)
        }
        let body = Self.body(result)
        #expect(screen.presses == 1, "\(body)")
        let closedReported = body["marker_list_closed"] as? Bool ?? true
        #expect(!closedReported, "\(body)")
        let restoredReported = body["ui_restored"] as? Bool ?? true
        #expect(!restoredReported, "\(body)")
    }

    /// Two failed focus reads are not two equal focus readings.
    @Test func focusThatCannotBeReadIsNotReportedRestored() async {
        let screen = Screen(listOpen: false)
        screen.focusUnreadable = true
        let runtime = screen.runtime
        let result = await AccessibilityChannel.withMarkerListRestored(runtime: runtime) {
            screen.openList(runtime)
            return .success(#"{"success":true}"#)
        }
        let body = Self.body(result)
        let restoredReported = body["ui_restored"] as? Bool ?? true
        #expect(!restoredReported, "\(body)")
    }

    /// The tempo entry shares the focus restoration: unreadable focus is not restored focus.
    @Test func aTypedEntryWhoseFocusCannotBeReadIsNotReportedRestored() {
        let screen = Screen(listOpen: false)
        screen.focusUnreadable = true
        let runtime = screen.runtime
        let result = AccessibilityChannel.withFocusRestored(runtime: runtime) {
            screen.openList(runtime, record: false)
            return .success(#"{"success":true}"#)
        }
        let restored = Self.body(result)["focus_restored"] as? Bool ?? true
        #expect(!restored, "\(Self.body(result))")
    }

    /// The user switches to another project and opens ITS list while the opener is still awaiting
    /// the menu action, so the binding read at registration is the other project's list. That
    /// list is never adopted: it is not closed, and focus is not pulled back from it.
    @Test func aListFromAProjectSwitchedToBeforeRegistrationIsNeverAdopted() async {
        let screen = Screen(listOpen: false)
        let runtime = screen.runtime
        let result = await AccessibilityChannel.withMarkerListRestored(runtime: runtime) {
            screen.openList(runtime, between: { screen.switchToOtherProject() })
            return .success(#"{"success":true}"#)
        }
        let body = Self.body(result)
        #expect(screen.otherPresses == 0, "the other project's list was pressed closed: \(body)")
        #expect(screen.windows.contains { CFEqual($0, screen.otherList) }, "\(body)")
        let focusStayed = screen.focusedElement.map { CFEqual($0, screen.otherStrip) } ?? false
        #expect(focusStayed, "focus was pulled back to the project the user left: \(body)")
        #expect(body["marker_list_closed"] == nil, "nothing is claimed for a list never owned: \(body)")
    }

    /// The origin project could not be read before the open, so no list that appears can be shown
    /// to be this operation's: none is adopted or closed.
    @Test func anOriginProjectThatCannotBeReadAdoptsNothing() async {
        let screen = Screen(listOpen: false)
        screen.mainDocumentUnreadable = true
        let runtime = screen.runtime
        let result = await AccessibilityChannel.withMarkerListRestored(runtime: runtime) {
            screen.openList(runtime, between: { screen.mainDocumentUnreadable = false })
            return .success(#"{"success":true}"#)
        }
        let body = Self.body(result)
        #expect(screen.presses == 0, "a list with no proven origin project was closed: \(body)")
        #expect(body["marker_list_closed"] == nil, "\(body)")
    }

    /// The list is opened this way: an AX press on the menu item and nothing else. A
    /// disabled item is refused, because a press on one reports success and does nothing.
    @Test(arguments: [true, false])
    func openingPressesOnlyAnEnabledMenuItem(enabled: Bool) async throws {
        let screen = Screen(listOpen: false)
        let builder = screen.builder
        let bar = builder.element(20), navigate = builder.element(21)
        let menu = builder.element(22), item = builder.element(23)
        builder.setAttribute(screen.app, kAXMenuBarAttribute as String, bar)
        for (element, role) in [(bar, kAXMenuBarRole), (navigate, kAXMenuBarItemRole),
                                (menu, kAXMenuRole), (item, kAXMenuItemRole)] {
            builder.setAttribute(element, kAXRoleAttribute as String, role as String)
        }
        builder.setAttribute(navigate, kAXTitleAttribute as String, AXLocalePolicy.navigateMenuBar.canonical)
        builder.setAttribute(item, kAXTitleAttribute as String, AXLocalePolicy.openMarkerListMenuItem.canonical)
        builder.setAttribute(item, kAXEnabledAttribute as String, enabled)
        builder.setChildren(bar, [navigate])
        builder.setChildren(navigate, [menu])
        builder.setChildren(menu, [item])
        let runtime = builder.makeLogicRuntime(
            appElement: screen.app, setAttributeHandler: nil,
            performActionHandler: { element, action in
                guard CFEqual(element, item), action == kAXPressAction as String else { return false }
                screen.setWindows([screen.arrange, screen.list])
                return true
            }
        )

        let result = await AccessibilityChannel.defaultOpenMarkerList(runtime: runtime)

        let data = try #require(result.message.data(using: .utf8))
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(body["state"] as? String == (enabled ? "A" : "C"))
        #expect(screen.windowCount == (enabled ? 2 : 1))
        // Empties the shared ledger the open recorded into.
        if enabled { _ = await AccessibilityChannel.releaseMarkerList(runtime: runtime) }
    }

    /// Logic 13's Marker List beside the window Navigate > Open Marker Text opens. As measured on 13.0:
    /// both have one title; the text window opens on the marker under the playhead, follows the
    /// playhead only while its Catch switch is on, and remembers that switch; an automatic name is
    /// stored as `마커 ##`; and the list shows the first paragraph.
    private final class NamingScreen: @unchecked Sendable {
        let builder = FakeAXRuntimeBuilder()
        private let lock = NSRecursiveLock()
        private let bars: [Int]
        private let controlBar: FakeControlBar
        private let app: AXUIElement, arrange: AXUIElement, list: AXUIElement, table: AXUIElement
        private let textWindow: AXUIElement, catching: AXUIElement, edit: AXUIElement
        private let editor: AXUIElement, close: AXUIElement, item: AXUIElement
        /// Navigate > Rename Marker, the field it opens, and the ruler that shows the playhead.
        private let renameItem: AXUIElement, field: AXUIElement, ruler: AXUIElement, thumb: AXUIElement
        private var fieldOn: Int?
        private var fieldsOpened = 0
        /// Runs when Rename Marker is pressed, before Logic opens the field, and once it is open.
        var beforeFieldOpens: @Sendable (NamingScreen) -> Void = { _ in }
        var whenFieldOpen: @Sendable (NamingScreen) -> Void = { _ in }
        /// Logic opens the field this long after the press; negative is never.
        var fieldDelay = 0.0
        private var pendingFields: [(marker: Int, due: Double)] = []
        private var paneTable: AXUIElement?, tracksGroup: AXUIElement?
        /// Whether Logic is in front; behind another application the focus stays in the pane.
        private(set) var isInFront = true, timesBroughtForward = 0
        private var walkedRows = 0
        private var texts: [String]
        private var head = (bar: 1, beat: 1, playing: false)
        private var bound = 0
        private var focusWrites = 0
        private var editPresses = 0
        private var opened = 0
        var focusesNeeded = 1
        /// AX's answers to the first presses of the edit switch; `true` means it worked anyway.
        var editAnswers: [(status: AXError, worked: Bool)] = []
        var catchUnreadFor = 0
        var editLabelUnreadFor = 0
        var itemEnabled = true
        /// How Logic answers the write of the text: accepted, or an error with one of three outcomes.
        enum TextWrite: Sendable { case accepted, errorButWritten, errorNotWritten, errorThenTextUnread, errorThenAllUnread }
        var textWrite = TextWrite.accepted
        private var textUnreadable = false
        /// Runs when the menu item is pressed, before Logic binds the window, and when the window has it.
        var whilePressed: @Sendable (NamingScreen) -> Void = { _ in }
        var whenBound: @Sendable (NamingScreen) -> Void = { _ in }
        /// Runs before a press on the Catch switch takes effect, and after it.
        var beforeCatchSwitches: @Sendable (NamingScreen) -> Void = { _ in }
        var afterCatchSwitched: @Sendable (NamingScreen) -> Void = { _ in }
        /// Runs once Catch is off and the editor is focused.
        var whenEditing: @Sendable (NamingScreen) -> Void = { _ in }

        init(bars: [Int], texts: [String], catches: Bool = false) {
            self.bars = bars
            self.texts = texts
            app = builder.element(1); arrange = builder.element(2); list = builder.element(3); table = builder.element(4)
            textWindow = builder.element(5); edit = builder.element(6); editor = builder.element(7)
            catching = builder.element(8); close = builder.element(9)
            controlBar = FakeControlBar(builder, base: 50)
            let bar = builder.element(20), navigate = builder.element(21), menu = builder.element(22)
            item = builder.element(23)
            renameItem = builder.element(24); field = builder.element(25)
            ruler = builder.element(26); thumb = builder.element(27)
            builder.setAttribute(renameItem, kAXRoleAttribute as String, kAXMenuItemRole as String)
            builder.setAttribute(renameItem, kAXTitleAttribute as String, AXLocalePolicy.renameMarkerMenuItem.canonical)
            builder.setAttribute(field, kAXRoleAttribute as String, kAXTextFieldRole as String)
            builder.setAttribute(ruler, kAXPositionAttribute as String, axPoint(90, 40))
            builder.setAttribute(ruler, kAXSizeAttribute as String, axSize(2000, 40))
            builder.setAttribute(thumb, kAXRoleAttribute as String, kAXValueIndicatorRole as String)
            builder.setAttribute(thumb, kAXDescriptionAttribute as String, "재생헤드 썸네일")
            builder.setAttribute(thumb, kAXParentAttribute as String, ruler)
            builder.setChildren(ruler, [thumb])
            builder.setAttribute(app, kAXMainWindowAttribute as String, arrange)
            builder.setAttribute(app, kAXWindowsAttribute as String, [arrange, list])
            builder.setAttribute(app, kAXMenuBarAttribute as String, bar)
            for (window, title) in [(arrange, "P - 트랙"), (list, "P - 마커 목록"), (textWindow, "P - 마커 목록")] {
                builder.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
                builder.setAttribute(window, kAXTitleAttribute as String, title)
                builder.setAttribute(window, kAXDocumentAttribute as String, "/P.logicx")
            }
            builder.setAttribute(textWindow, kAXCloseButtonAttribute as String, close)
            let parts: [(AXUIElement, String, String)] = [
                (table, kAXTableRole as String, ""), (editor, kAXTextAreaRole as String, ""),
                (edit, kAXCheckBoxRole as String, "편집"), (catching, kAXCheckBoxRole as String, "재생헤드 캐치"),
                (close, kAXButtonRole as String, ""), (bar, kAXMenuBarRole as String, ""),
                (navigate, kAXMenuBarItemRole as String, ""), (menu, kAXMenuRole as String, ""),
                (item, kAXMenuItemRole as String, ""),
            ]
            for (element, role, name) in parts {
                builder.setAttribute(element, kAXRoleAttribute as String, role)
                builder.setAttribute(element, kAXDescriptionAttribute as String, name)
            }
            builder.setAttribute(edit, kAXValueAttribute as String, 0)
            builder.setAttribute(catching, kAXValueAttribute as String, catches ? 1 : 0)
            builder.setAttribute(navigate, kAXTitleAttribute as String, AXLocalePolicy.navigateMenuBar.canonical)
            builder.setAttribute(item, kAXTitleAttribute as String, AXLocalePolicy.openMarkerTextMenuItem.canonical)
            builder.setChildren(bar, [navigate])
            builder.setChildren(navigate, [menu])
            builder.setChildren(menu, [item, renameItem])
            var rows: [AXUIElement] = []
            for index in bars.indices {
                let row = builder.element(100 + index)
                builder.setAttribute(row, kAXRoleAttribute as String, kAXRowRole as String)
                var cells: [AXUIElement] = []
                for column in 0..<3 {
                    let cell = builder.element(1000 + index * 10 + column)
                    builder.setAttribute(cell, kAXRoleAttribute as String, kAXCellRole as String)
                    builder.setChildren(cell, [builder.element(5000 + index * 10 + column)])
                    cells.append(cell)
                }
                builder.setChildren(row, cells)
                rows.append(row)
            }
            builder.setAttribute(table, "AXRows", rows)
            builder.setChildren(table, rows)
            // The Browser, whose thousands of rows nobody asks for.
            let browser = builder.element(28), browserRow = builder.element(29)
            builder.setAttribute(browser, kAXRoleAttribute as String, kAXTableRole as String)
            builder.setAttribute(browserRow, kAXRoleAttribute as String, kAXRowRole as String)
            builder.setChildren(browser, [browserRow])
            builder.setChildren(arrange, [controlBar.bar, browser, ruler])
            builder.setChildren(list, [table])
            builder.setChildren(textWindow, [catching, edit, editor])
            refresh()
        }

        /// The List Editors of the Tracks window have the focus; Rename Marker then opens no field.
        func focusListEditors(behindAnotherApplication: Bool = false) {
            isInFront = !behindAnotherApplication
            let group = builder.element(30), content = builder.element(31), pane = builder.element(32)
            builder.setAttribute(group, kAXRoleAttribute as String, kAXGroupRole as String)
            builder.setAttribute(content, kAXRoleAttribute as String, kAXGroupRole as String)
            builder.setAttribute(content, kAXDescriptionAttribute as String, AXLocalePolicy.trackContentExplicit.canonical)
            builder.setAttribute(content, kAXParentAttribute as String, group)
            builder.setAttribute(pane, kAXRoleAttribute as String, kAXTableRole as String)
            builder.setChildren(group, [content])
            builder.setChildren(arrange, [controlBar.bar, builder.element(28), ruler, group, pane])
            builder.setAttribute(app, kAXFocusedUIElementAttribute as String, pane)
            paneTable = pane; tracksGroup = group
        }

        private var underPlayhead: Int { bars.lastIndex { $0 <= head.bar } ?? 0 }

        private func refresh() {
            for index in bars.indices {
                let name = texts[index].prefix { !$0.isNewline }.replacingOccurrences(of: "##", with: "\(index + 1)")
                builder.setAttribute(
                    builder.element(5001 + index * 10), kAXDescriptionAttribute as String, "\(bars[index]) 1 1 1 ")
                builder.setAttribute(builder.element(5002 + index * 10), kAXDescriptionAttribute as String, name)
            }
            if isOn(catching) { bound = underPlayhead }
            builder.setAttribute(editor, kAXValueAttribute as String, texts[bound])
            controlBar.show(bar: head.bar, beat: head.beat, playing: head.playing)
            builder.setAttribute(thumb, kAXPositionAttribute as String, axPoint(x(bar: head.bar) + CGFloat(head.beat - 1) * 5, 60))
        }

        private func x(bar: Int) -> CGFloat { 100 + CGFloat(bar - 1) * 20 }

        /// Navigate > Rename Marker: the field shows the first line, and the notes are gone (LB-96, 24 of 24).
        private func openField() {
            let pressedOn = lock.withLock { underPlayhead }
            beforeFieldOpens(self)
            if let paneTable, let focused = builder.attributeValue(app, kAXFocusedUIElementAttribute as String),
               CFEqual(focused as CFTypeRef, paneTable) { return }
            if fieldDelay < 0 { return }
            if fieldDelay > 0 {
                pendingFields.append((pressedOn, ReadbackPoll.timing.now() + fieldDelay))
            } else {
                showField(on: lock.withLock { underPlayhead })
            }
        }

        func deliverDueFields() {
            while let pending = pendingFields.first, ReadbackPoll.timing.now() >= pending.due {
                pendingFields.removeFirst()
                showField(on: pending.marker)
            }
        }

        private func showField(on marker: Int) {
            lock.withLock {
                fieldsOpened += 1
                fieldOn = marker
                texts[marker] = String(texts[marker].prefix { !$0.isNewline })
                builder.setAttribute(field, kAXValueAttribute as String, texts[marker])
                builder.setAttribute(field, kAXPositionAttribute as String, axPoint(x(bar: bars[marker]) + 10, 60))
                builder.setAttribute(app, kAXFocusedUIElementAttribute as String, field)
                refresh()
            }
            whenFieldOpen(self)
        }

        private func leaveField() {
            lock.withLock {
                if let marker = fieldOn { texts[marker] = builder.attributeValue(field, kAXValueAttribute as String) as? String ?? "" }
                fieldOn = nil
                builder.removeAttribute(app, kAXFocusedUIElementAttribute as String)
                refresh()
            }
        }

        var timesFieldOpened: Int { lock.withLock { fieldsOpened } }
        var fieldIsOpen: Bool { lock.withLock { fieldOn != nil } }
        var browserRowsWalked: Int { lock.withLock { walkedRows } }
        /// The ruler's width, or nil when Logic does not say it.
        func setRuler(width: CGFloat?) {
            if let width {
                builder.setAttribute(ruler, kAXSizeAttribute as String, axSize(width, 40))
            } else {
                builder.removeAttribute(ruler, kAXSizeAttribute as String)
            }
        }

        func movePlayhead(bar: Int, beat: Int = 1, playing: Bool = false) {
            lock.withLock { head = (bar, beat, playing); refresh() }
        }

        /// Navigate > Open Marker Text, as the user or the server presses it.
        func openTextWindow() {
            whilePressed(self)
            lock.withLock {
                opened += 1
                bound = underPlayhead
                refresh()
                builder.setAttribute(app, kAXWindowsAttribute as String, [arrange, textWindow, list])
            }
            whenBound(self)
        }

        var stored: [String] { lock.withLock { texts } }
        var editPressCount: Int { lock.withLock { editPresses } }
        var timesOpened: Int { lock.withLock { opened } }
        var catches: Bool { isOn(catching) }
        var isEditing: Bool { isOn(edit) }
        var textWindowIsOpen: Bool {
            (builder.attributeValue(app, kAXWindowsAttribute as String) as? [AXUIElement])?.count == 3
        }
        private func isOn(_ box: AXUIElement) -> Bool {
            (builder.attributeValue(box, kAXValueAttribute as String) as? NSNumber)?.boolValue == true
        }

        private func press(_ element: AXUIElement) -> Result<Void, AXHelpers.AXStatusError> {
            if CFEqual(element, item) { openTextWindow(); return .success(()) }
            if CFEqual(element, renameItem) { openField(); return .success(()) }
            if CFEqual(element, field) { leaveField(); return .success(()) }
            let switchesCatch = CFEqual(element, catching)
            if switchesCatch { beforeCatchSwitches(self) }
            defer { if switchesCatch { afterCatchSwitched(self) } }
            return lock.withLock {
                if CFEqual(element, close) {
                    builder.setAttribute(app, kAXWindowsAttribute as String, [arrange, list])
                    return .success(())
                }
                var answer: (status: AXError, worked: Bool) = (.success, true)
                if CFEqual(element, edit) {
                    if editPresses < editAnswers.count { answer = editAnswers[editPresses] }
                    editPresses += 1
                } else if !CFEqual(element, catching) { return .success(()) }
                if answer.worked {
                    builder.setAttribute(element, kAXValueAttribute as String, isOn(element) ? 0 : 1)
                    refresh()
                }
                return answer.status == .success
                    ? .success(()) : .failure(AXHelpers.AXStatusError(raw: answer.status.rawValue))
            }
        }

        var runtime: AXLogicProElements.Runtime {
            builder.setAttribute(item, kAXEnabledAttribute as String, itemEnabled)
            let late = FlakyRead(element: edit, attribute: kAXDescriptionAttribute as String, times: editLabelUnreadFor)
            let unread = FlakyRead(element: catching, attribute: kAXValueAttribute as String, times: catchUnreadFor)
            return builder.makeLogicRuntime(
                appElement: app,
                attributeValueHandler: { [self] element, attribute in
                    if CFEqual(element, app), attribute == kAXFocusedUIElementAttribute as String {
                        deliverDueFields()
                    }
                    let unreadable = lock.withLock { textUnreadable ? textWrite : .accepted }
                    if unreadable != .accepted, CFEqual(element, editor), attribute == kAXValueAttribute as String {
                        return .some(nil)
                    }
                    if unreadable == .errorThenAllUnread, CFEqual(element, table), attribute == "AXRows" {
                        return .some(nil)
                    }
                    return late.fails(element, attribute, counting: true)
                        || unread.fails(element, attribute, counting: true) ? .some(nil) : nil
                },
                childrenHandler: { [self] element in
                    if CFEqual(element, builder.element(29)) { lock.withLock { walkedRows += 1 } }
                    return nil
                },
                setAttributeHandler: { [self] element, attribute, value in
                    if CFEqual(element, field) { builder.setAttribute(field, attribute, value) }
                    if let tracksGroup, CFEqual(element, tracksGroup), attribute == kAXFocusedAttribute as String {
                        guard isInFront else { return true }
                        builder.setAttribute(app, kAXFocusedUIElementAttribute as String, tracksGroup)
                        return true
                    }
                    guard CFEqual(element, editor) else { return true }
                    if attribute == kAXFocusedAttribute as String {
                        let focused = lock.withLock { () -> Bool in focusWrites += 1; return focusWrites >= focusesNeeded }
                        if focused { whenEditing(self) }
                        return focused
                    }
                    guard attribute == kAXValueAttribute as String, isOn(edit) else { return false }
                    let text = (value as? String) ?? ""
                    return lock.withLock {
                        if textWrite != .errorNotWritten { texts[bound] = text; refresh() }
                        textUnreadable = textWrite == .errorThenTextUnread || textWrite == .errorThenAllUnread
                        if textWrite == .errorThenAllUnread { builder.setChildren(table, []) }
                        return textWrite == .accepted
                    }
                },
                performActionHandler: { [self] element, _ in
                    if case .success = press(element) { return true }
                    return false
                },
                performActionResultHandler: { [self] element, _ in press(element) }
            )
        }

        func rename(_ index: Int = 0, to name: String = "Verse") async throws -> [String: Any] {
            let result = await AccessibilityChannel.defaultRenameMarker(
                params: ["index": String(index), "name": name], runtime: runtime,
                bringForward: { isInFront = true; timesBroughtForward += 1 })
            return try #require(try JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
        }
    }

    /// One automatic marker, whose text no other marker can hold, and two named ones.
    private static let threeMarkers = ["마커 ##\nsoft", "Bridge\nloud", "Outro"]
    private func threeMarkerScreen(catches: Bool = false) -> NamingScreen {
        NamingScreen(bars: [1, 9, 17], texts: Self.threeMarkers, catches: catches)
    }

    @Test func theNameIsWrittenWhenTheTextWindowTakesAMomentToSettle() async throws {
        let screen = threeMarkerScreen()
        screen.focusesNeeded = 3
        screen.editLabelUnreadFor = 4
        screen.catchUnreadFor = 2
        let body = try await screen.rename()
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(screen.stored == ["Verse\nsoft", "Bridge\nloud", "Outro"])
        #expect(screen.editPressCount == 2, "one press starts the editing and one ends it")
        #expect(!screen.textWindowIsOpen)
    }

    @Test(arguments: [false, true])
    func theFieldOpensAlsoWhenTheListEditorsHadTheFocus(behindAnotherApplication: Bool) async throws {
        let screen = NamingScreen(bars: [1, 9, 17], texts: ["마커 ##", "마커 ##", "마커 ##"])
        screen.focusListEditors(behindAnotherApplication: behindAnotherApplication)
        let body = try await screen.rename()
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(screen.stored == ["Verse", "마커 ##", "마커 ##"])
        #expect(screen.timesFieldOpened == 1)
        #expect(screen.timesBroughtForward == 1)
    }

    /// Tries the switch again only while it still reads off, whatever AX answered to the press.
    @Test func aPressIsJudgedByTheSwitchNotByItsAnswer() async throws {
        let refused = threeMarkerScreen()
        refused.editAnswers = [(.invalidUIElement, false), (.failure, false)]
        #expect(try await refused.rename()["state"] as? String == "A")
        #expect(refused.editPressCount == 4)

        let worked = threeMarkerScreen()
        worked.editAnswers = [(.attributeUnsupported, true)]
        #expect(try await worked.rename()["state"] as? String == "A")
        #expect(worked.editPressCount == 2)
    }

    @Test func aNameThatCannotBeWrittenSaysWhichStepFailed() async throws {
        let closed = threeMarkerScreen()
        closed.itemEnabled = false
        #expect(try await closed.rename()["name_write_failure_stage"] as? String == "text_window_menu")
        let refused = threeMarkerScreen()
        refused.editAnswers = Array(repeating: (.failure, false), count: 40)
        #expect(try await refused.rename()["name_write_failure_stage"] as? String == "edit_control_press -25200")
        let unfocused = threeMarkerScreen()
        unfocused.focusesNeeded = .max
        let body = try await unfocused.rename()
        #expect(body["name_write_failure_stage"] as? String == "editor_focus")
        for screen in [closed, refused, unfocused] {
            #expect(screen.stored == Self.threeMarkers)
            #expect(!screen.textWindowIsOpen)
            #expect(!screen.isEditing)
        }
    }

    /// The paragraphs below the name are the marker's notes.
    @Test func theNotesBelowTheNameAreKept() async throws {
        let screen = NamingScreen(bars: [1, 9], texts: ["Old\nsecond line\nthird line", "마커 ##"])
        let body = try await screen.rename()
        #expect(body["state"] as? String == "A")
        #expect(screen.stored == ["Verse\nsecond line\nthird line", "마커 ##"])
    }

    /// Logic can answer an error to a write it made, so the text read afterwards decides.
    @Test func aWriteAnsweredWithAnErrorIsJudgedByTheText() async throws {
        let written = threeMarkerScreen()
        written.textWrite = .errorButWritten
        #expect(try await written.rename()["state"] as? String == "A")

        let notWritten = threeMarkerScreen()
        notWritten.textWrite = .errorNotWritten
        let refusal = try await notWritten.rename()
        #expect(refusal["state"] as? String == "C")
        #expect(refusal["name_write_failure_stage"] as? String == "editor_value")
        #expect(!(try #require(refusal["write_attempted"] as? Bool)))

        let listed = threeMarkerScreen()
        listed.textWrite = .errorThenTextUnread
        let confirmed = try await listed.rename()
        #expect(confirmed["state"] as? String == "A", "the list shows the name")
        #expect(confirmed["hint"] == nil)

        let unknown = threeMarkerScreen()
        unknown.textWrite = .errorThenAllUnread
        let body = try await unknown.rename()
        #expect(try #require(body["write_attempted"] as? Bool))
        #expect(!(try #require(body["safe_to_retry"] as? Bool)))
        #expect(body["name_write_failure_stage"] as? String == "text_value_unknown")
        #expect(body["state"] as? String == "B")
    }

    // MARK: - The name goes to one marker or nowhere

    @Test func aMarkerThePlayheadIsNotInIsNotRenamed() async throws {
        let screen = threeMarkerScreen()
        screen.movePlayhead(bar: 10, beat: 3)
        let body = try await screen.rename(0)
        #expect(body["state"] as? String == "C")
        #expect(body["name_write_failure_stage"] as? String == "target_unproved")
        #expect(body["target_position"] as? String == "1.1.1.1")
        #expect(screen.stored == Self.threeMarkers)
        #expect(screen.timesOpened == 0)
    }

    /// The playhead is in another marker when Logic binds the window, and back before anyone looks.
    @Test(arguments: [false, true])
    func aPlayheadThatMovesWhileTheWindowOpensStopsTheWrite(comesBack: Bool) async throws {
        let screen = threeMarkerScreen()
        screen.whilePressed = { $0.movePlayhead(bar: 10) }
        if comesBack { screen.whenBound = { $0.movePlayhead(bar: 1) } }
        let body = try await screen.rename(0)
        #expect(body["state"] as? String == "C", "\(body)")
        #expect(body["name_write_failure_stage"] as? String == "bound_text")
        #expect(!(try #require(body["write_attempted"] as? Bool)))
        #expect(screen.stored == Self.threeMarkers)
        #expect(!screen.textWindowIsOpen)
    }

    /// The window still holds another marker when Catch goes off, and the playhead is back before
    /// anyone looks: measured in 5 of 8 trips that were over before the press.
    @Test func aPlayheadThatMovesAroundTheCatchSwitchStopsTheWrite() async throws {
        let screen = threeMarkerScreen(catches: true)
        screen.beforeCatchSwitches = { if $0.catches { $0.movePlayhead(bar: 10) } }
        screen.afterCatchSwitched = { if !$0.catches { $0.movePlayhead(bar: 1) } }
        let body = try await screen.rename(0)
        #expect(body["state"] as? String == "C", "\(body)")
        #expect(body["name_write_failure_stage"] as? String == "bound_text")
        #expect(screen.stored == Self.threeMarkers)
        #expect(screen.catches, "the switch is put back")
        #expect(!screen.textWindowIsOpen)
    }

    /// With Catch off the window keeps its marker, so a move after that changes nothing.
    @Test(arguments: [false, true])
    func aPlayheadThatMovesOnceCatchIsOffDoesNotMoveTheName(playing: Bool) async throws {
        let screen = threeMarkerScreen()
        screen.whenEditing = { $0.movePlayhead(bar: 10, playing: playing) }
        let body = try await screen.rename(0)
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(screen.stored == ["Verse\nsoft", "Bridge\nloud", "Outro"])
    }

    @Test func aRememberedCatchIsTurnedOffForTheWriteAndOnAgain() async throws {
        let screen = threeMarkerScreen(catches: true)
        screen.whenEditing = { screen in
            #expect(!screen.catches)
            screen.movePlayhead(bar: 10)
        }
        let body = try await screen.rename(0)
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(screen.stored == ["Verse\nsoft", "Bridge\nloud", "Outro"])
        #expect(screen.catches)
    }

    // MARK: - Markers whose text cannot be told apart

    @Test(arguments: [["마커 ##", "마커 ##\nloud"], ["마커 ##", "마커 ##"], ["Verse", "Verse"]])
    func aMarkerWhoseTextFitsAnotherIsNamedInItsField(texts: [String]) async throws {
        let screen = NamingScreen(bars: [1, 9], texts: texts)
        let body = try await screen.rename(0, to: "Bridge")
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(screen.stored == ["Bridge", texts[1]])
        #expect(!screen.textWindowIsOpen)
        #expect(screen.editPressCount == 0)
        #expect(screen.timesFieldOpened == 1)
    }

    /// Opening the field deletes the notes however it is left, so it is not opened.
    @Test func aMarkerWithNotesIsNotNamedInItsField() async throws {
        let texts = ["마커 ##\nsoft", "마커 ##\nloud"]
        let screen = NamingScreen(bars: [1, 9], texts: texts)
        let body = try await screen.rename(0, to: "Bridge")
        #expect(body["state"] as? String == "C")
        #expect(body["error"] as? String == "ambiguous_target_name")
        #expect(body["name_write_failure_stage"] as? String == "marker_has_notes")
        #expect(body["indistinguishable_marker_index"] as? Int == 1)
        #expect(!(try #require(body["write_attempted"] as? Bool)))
        #expect(screen.stored == texts)
        #expect(screen.timesFieldOpened == 0)
        #expect(!screen.textWindowIsOpen)
    }

    @Test func aMarkerWhoseNotesDoNotReadIsNotNamedInItsField() async throws {
        let screen = NamingScreen(bars: [1, 9], texts: ["마커 ##", "마커 ##"])
        screen.itemEnabled = false
        let body = try await screen.rename(0, to: "Bridge")
        #expect(body["name_write_failure_stage"] as? String == "notes_unread")
        #expect(screen.timesFieldOpened == 0)
    }

    /// The text that was read may be the other marker's when the playhead did not stay.
    @Test func aPlayheadThatMovesWhileTheNotesAreReadStopsTheField() async throws {
        let screen = NamingScreen(bars: [1, 9], texts: ["마커 ##\nsoft", "마커 ##"])
        screen.whilePressed = { $0.movePlayhead(bar: 9) }
        let body = try await screen.rename(0, to: "Bridge")
        #expect(body["state"] as? String == "C", "\(body)")
        #expect(screen.stored == ["마커 ##\nsoft", "마커 ##"])
        #expect(screen.timesFieldOpened == 0)
    }

    /// The field starts at its marker's start, so it is opened only with the playhead there.
    @Test func theFieldNeedsThePlayheadAtTheStart() async throws {
        let screen = NamingScreen(bars: [1, 9], texts: ["마커 ##", "마커 ##"])
        screen.movePlayhead(bar: 3)
        let body = try await screen.rename(0, to: "Bridge")
        #expect(body["name_write_failure_stage"] as? String == "target_unproved")
        #expect(body["target_position"] as? String == "1.1.1.1")
        #expect(screen.timesOpened == 0)
        #expect(screen.timesFieldOpened == 0)
    }

    /// The playhead was in the other marker at the press and is back before anyone looks.
    @Test(arguments: [false, true])
    func aFieldOnAnotherMarkerGetsNoName(comesBack: Bool) async throws {
        let screen = NamingScreen(bars: [1, 9], texts: ["마커 ##", "마커 ##"])
        screen.beforeFieldOpens = { $0.movePlayhead(bar: 9) }
        if comesBack { screen.whenFieldOpen = { $0.movePlayhead(bar: 1) } }
        let body = try await screen.rename(0, to: "Bridge")
        #expect(body["state"] as? String == "B", "\(body)")
        #expect(body["name_write_failure_stage"] as? String == "field_place")
        #expect(try #require(body["other_marker_notes_may_be_lost"] as? Bool))
        #expect(!(try #require(body["safe_to_retry"] as? Bool)))
        #expect(screen.stored == ["마커 ##", "마커 ##"])
    }

    /// The field comes after the wait for it, and the playhead has moved on by then.
    @Test func aLateFieldIsLeftAndTheAnswerSaysSo() async throws {
        let screen = NamingScreen(bars: [1, 9], texts: ["마커 ##", "마커 ##"])
        screen.fieldDelay = 0.7
        screen.beforeFieldOpens = { $0.movePlayhead(bar: 9) }
        let body = try await ReadbackPoll.$timing.withValue(TestReadbackClock().timing) {
            let reply = try await screen.rename(0, to: "Bridge")
            ReadbackPoll.timing.pause(seconds: 0.5)
            screen.deliverDueFields()
            return reply
        }
        #expect(screen.timesFieldOpened == 1)
        #expect(!screen.fieldIsOpen)
        #expect(body["state"] as? String == "B", "\(body)")
        #expect(body["name_write_failure_stage"] as? String == "field_place")
        #expect(try #require(body["write_attempted"] as? Bool))
        #expect(screen.stored == ["마커 ##", "마커 ##"])
    }

    @Test func aLateFieldOnItsMarkerGetsTheName() async throws {
        let screen = NamingScreen(bars: [1, 9], texts: ["마커 ##", "마커 ##"])
        screen.fieldDelay = 0.7
        let body = try await ReadbackPoll.$timing.withValue(TestReadbackClock().timing) {
            try await screen.rename(0, to: "Bridge")
        }
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(screen.stored == ["Bridge", "마커 ##"])
    }

    /// A field that was asked for can still come, so this is not an answer that nothing was done.
    @Test func aFieldThatWasNotSeenIsNotAnUntouchedProject() async throws {
        let screen = NamingScreen(bars: [1, 9], texts: ["마커 ##", "마커 ##"])
        screen.fieldDelay = -1
        let body = try await screen.rename(0, to: "Bridge")
        #expect(body["state"] as? String == "B", "\(body)")
        #expect(body["name_write_failure_stage"] as? String == "rename_field")
        #expect(try #require(body["write_attempted"] as? Bool))
        #expect(!(try #require(body["safe_to_retry"] as? Bool)))
    }

    /// Whether the field would fit does not read, or it would not and nothing scrolls.
    @Test(arguments: [nil, 200] as [CGFloat?])
    func aFieldThatMayNotBeInViewIsNotOpened(rulerWidth: CGFloat?) async throws {
        let screen = NamingScreen(bars: [1, 9], texts: ["마커 ##", "마커 ##"])
        screen.setRuler(width: rulerWidth)
        let body = try await screen.rename(0, to: "Bridge")
        #expect(body["state"] as? String == "C", "\(body)")
        #expect(body["name_write_failure_stage"] as? String == "field_out_of_view")
        #expect(!(try #require(body["write_attempted"] as? Bool)))
        #expect(screen.timesFieldOpened == 0)
    }

    @Test func theFieldIsFoundWithoutWalkingTheBrowser() async throws {
        let screen = NamingScreen(bars: [1, 9], texts: ["마커 ##", "마커 ##"])
        #expect(try await screen.rename(0, to: "Bridge")["state"] as? String == "A")
        #expect(screen.browserRowsWalked == 0)
    }

    @Test func markersLessThanABarApartAreTooCloseForTheField() {
        func marker(_ id: Int, _ position: String) -> MarkerState {
            MarkerState(id: id, name: "마커 \(id + 1)", position: position, positionSource: .parser)
        }
        #expect(AccessibilityChannel.isABarAway([9, 1, 1, 1], from: [marker(0, "8.1.1.1"), marker(1, "10.1.1.1")]))
        #expect(!AccessibilityChannel.isABarAway([9, 1, 1, 1], from: [marker(0, "8.3.1.1")]))
        #expect(!AccessibilityChannel.isABarAway([9, 1, 1, 1], from: [marker(0, "9.4.1.1")]))
        #expect(!AccessibilityChannel.isABarAway([9, 1, 1, 1], from: [marker(0, "9.1.1.1")]))
    }

    /// Next to automatic markers a new one can be named, so it is made.
    @Test func aMarkerToBeNamedIsMadeNextToAutomaticOnes() async throws {
        let screen = NamingScreen(bars: [1, 9], texts: ["Intro", "마커 ##"])
        screen.movePlayhead(bar: 20)
        let body = Self.body(await AccessibilityChannel.defaultCreateMarker(toBeNamed: true, runtime: screen.runtime))
        #expect(body["name_write_failure_stage"] == nil, "\(body)")
    }

    /// `Take ##` was typed by a user: the list shows a number in it, which only the text reveals.
    @Test func aTypedNameWithANumberSignIsNotTakenForAnother() async throws {
        let texts = ["Take ##", "Take ##\nloud"]
        let screen = NamingScreen(bars: [1, 9], texts: texts)
        let body = try await screen.rename(0, to: "Bridge")
        #expect(body["state"] as? String == "C")
        #expect(body["name_write_failure_stage"] as? String == "bound_text_not_unique")
        #expect(screen.stored == texts)
        #expect(!screen.textWindowIsOpen)
    }

    /// The user's own Marker Text window shows a marker nobody can name; opening it again would lose that.
    @Test func theUsersMarkerTextWindowIsLeftAlone() async throws {
        let screen = threeMarkerScreen()
        screen.movePlayhead(bar: 10)
        screen.openTextWindow()
        screen.movePlayhead(bar: 1)
        let body = try await screen.rename(0)
        #expect(body["state"] as? String == "C", "\(body)")
        #expect(body["name_write_failure_stage"] as? String == "text_window_open")
        #expect(screen.stored == Self.threeMarkers)
        #expect(screen.timesOpened == 1)
        #expect(screen.textWindowIsOpen)
        #expect(screen.editPressCount == 0)
    }

    /// Both windows have the title of the Marker List.
    @Test func theMarkerListIsReadWhileAMarkerTextWindowIsOpen() throws {
        let screen = threeMarkerScreen()
        screen.openTextWindow()
        let runtime = screen.runtime
        let window = try #require(AXLogicProElements.findMarkerListWindow(runtime: runtime))
        #expect(!AXLogicProElements.hasUnverifiedMarkerListWindow(runtime: runtime))
        guard case .success(let markers) = AXLogicProElements.enumerateMarkersFromListWindow(window, runtime: runtime.ax)
        else { Issue.record("the list was not read"); return }
        #expect(markers.map(\.name) == ["마커 1", "Bridge", "Outro"])
        #expect(AXLogicProElements.markerTextWindows(runtime: runtime).count == 1)
    }

    @Test func duringPlaybackNoMarkerTextIsOpened() async throws {
        let screen = threeMarkerScreen()
        screen.movePlayhead(bar: 1, playing: true)
        let body = try await screen.rename(0)
        #expect(body["state"] as? String == "C")
        #expect(body["name_write_failure_stage"] as? String == "transport_running")
        #expect(screen.timesOpened == 0)
        #expect(screen.stored == Self.threeMarkers)
    }

    /// What would stop the name is known before the marker is made, so none is made.
    @Test(arguments: [("transport_running", true, false, ["Intro"]), ("text_window_open", false, true, ["Intro"]),
                      ("target_not_unique", false, false, ["Intro", "마커 ##"])])
    func aMarkerThatCouldNotBeNamedIsNotMade(
        stage: String, playing: Bool, textWindow: Bool, texts: [String]
    ) async throws {
        let screen = NamingScreen(bars: Array([1, 20].prefix(texts.count)), texts: texts)
        screen.movePlayhead(bar: 20, playing: playing)
        if textWindow { screen.openTextWindow() }
        let result = await AccessibilityChannel.defaultCreateMarker(toBeNamed: true, runtime: screen.runtime)
        let body = Self.body(result)
        #expect(body["state"] as? String == "C", "\(body)")
        #expect(body["name_write_failure_stage"] as? String == stage)
        #expect(!(try #require(body["write_attempted"] as? Bool)))
        #expect(!(try #require(body["marker_may_exist"] as? Bool)))
        #expect(screen.stored == texts)
    }

    @Test func oneOfTwoMarkersAtAPositionIsNotRenamed() async throws {
        let texts = ["마커 ##", "Verse 1", "Outro"]
        let screen = NamingScreen(bars: [1, 1, 9], texts: texts)
        let body = try await screen.rename(1, to: "Bridge")
        #expect(body["state"] as? String == "C")
        #expect(body["error"] as? String == "ambiguous_target_name")
        #expect(screen.stored == texts)
    }

    @Test func thePlayheadIsInsideAMarkerUntilTheNextOneStarts() {
        let markers = ["1.1.1.1", "9.1.1.1", "17.1.3.1", "25.1.1.1"].enumerated().map {
            MarkerState(id: $0.offset, name: "M\($0.offset)", position: $0.element, positionSource: .parser)
        }
        func inside(_ index: Int, _ shown: String?, playing: Bool = false, recording: Bool = false) -> Bool {
            var transport = TransportState()
            transport.isPlaying = playing
            transport.isRecording = recording
            if let shown {
                let count = shown.split(separator: ".").count
                transport.positionReadback = TransportPositionReadback(
                    value: shown, observedComponents: Array(TransportPositionComponent.allCases.prefix(count)))
            }
            return AccessibilityChannel.playheadIsInside(marker: index, of: markers, transport: transport)
        }
        #expect(inside(1, "9.1"))
        #expect(inside(1, "16.4"))
        #expect(!inside(1, "8.4"))
        #expect(!inside(0, "9.1"))
        // Marker 2 starts inside beat 17.1, which bar and beat alone cannot place.
        #expect(!inside(1, "17.1"))
        #expect(!inside(2, "17.1"))
        #expect(inside(2, "17.1.3.1"))
        #expect(inside(2, "17.2"))
        #expect(inside(3, "300.1"))
        #expect(!inside(1, "9.1", playing: true))
        #expect(!inside(1, "9.1", recording: true))
        #expect(!inside(1, nil))
        #expect(!inside(1, "9"))
    }

    /// A marker made in front of them renumbers the automatic names; that is no change. A typed name
    /// that is different, or an automatic one with another number than its row's, is.
    @Test func renumberedAutomaticNamesAreNoChange() {
        func marker(_ id: Int, _ name: String, _ bar: Int) -> MarkerState {
            MarkerState(id: id, name: name, position: "\(bar).1.1.1", positionSource: .parser)
        }
        let before = [marker(0, "마커 1", 1), marker(1, "Verse", 9), marker(2, "마커 3", 17)]
        let after = [marker(0, "마커 1", 1), marker(2, "Verse", 9), marker(3, "마커 4", 17)]
        #expect(AccessibilityChannel.markerChanges(from: before, to: after).isEmpty)
        var renamed = after
        renamed[1].name = "Chorus"
        let changed = AccessibilityChannel.markerChanges(from: before, to: renamed)
        #expect(changed.count == 1)
        #expect(changed.first?["name_before"] as? String == "Verse")
        renamed = after
        renamed[2].name = "마커 9"
        #expect(AccessibilityChannel.markerChanges(from: before, to: renamed).count == 1)
    }

    // MARK: - A list longer than its window

    /// 26 markers in a window that shows 20. As on Logic 13.0, the cells of a row out of view answer
    /// -25200 and the scroll bar moves the window. `changesAfterScroll` replaces the last row then.
    private final class LongList: @unchecked Sendable {
        let builder: FakeAXRuntimeBuilder
        let window: AXUIElement, table: AXUIElement, bar: AXUIElement
        let rows: [AXUIElement]
        private let labelRow: [CFHashCode: Int]
        private let lock = NSLock()
        private var position = 1.0
        private(set) var writes: [Double] = []
        private let changesAfterScroll: Bool
        var scrollPosition: Double { lock.withLock { position } }

        init(changesAfterScroll: Bool = false) {
            let builder = FakeAXRuntimeBuilder()
            let window = builder.element(1), table = builder.element(2), bar = builder.element(3)
            let area = builder.element(4)
            var labels: [CFHashCode: Int] = [:]
            var rows: [AXUIElement] = []
            for index in 0..<26 {
                let row = builder.element(100 + index)
                builder.setAttribute(row, kAXRoleAttribute as String, kAXRowRole as String)
                let cells = [nil, "\(index + 1) 1 1 1 ", "M\(index)"].enumerated().map { offset, text -> AXUIElement in
                    let cell = builder.element(1000 + index * 10 + offset)
                    builder.setAttribute(cell, kAXRoleAttribute as String, kAXCellRole as String)
                    if let text {
                        let label = builder.element(5000 + index * 10 + offset)
                        builder.setAttribute(label, kAXDescriptionAttribute as String, text)
                        builder.setChildren(cell, [label])
                        labels[CFHash(label)] = index
                    }
                    return cell
                }
                builder.setChildren(row, cells)
                rows.append(row)
            }
            self.changesAfterScroll = changesAfterScroll
            self.builder = builder
            self.window = window
            self.table = table
            self.bar = bar
            self.rows = rows
            labelRow = labels
            builder.setAttribute(table, kAXRoleAttribute as String, kAXTableRole as String)
            builder.setAttribute(table, "AXRows", rows)
            builder.setAttribute(table, kAXParentAttribute as String, area)
            builder.setChildren(table, rows)
            builder.setAttribute(bar, kAXRoleAttribute as String, kAXScrollBarRole as String)
            builder.setAttribute(bar, kAXOrientationAttribute as String, kAXVerticalOrientationValue as String)
            builder.setChildren(area, [table, bar])
            builder.setChildren(window, [area])
        }

        private var firstInView: Int { lock.withLock { Int((position * 6).rounded()) } }

        func read() -> Result<AXLogicProElements.MarkerListInventory, AXLogicProElements.MarkerListReadFailure> {
            let runtime = builder.makeAXRuntime(
                attributeValueHandler: { [self] element, attribute in
                    if CFEqual(element, bar), attribute == kAXValueAttribute as String {
                        return NSNumber(value: scrollPosition)
                    }
                    if CFEqual(element, table), attribute == "AXVisibleRows" {
                        return Array(rows[firstInView..<(firstInView + 20)]) as CFArray
                    }
                    return nil
                },
                attributeValueResultHandler: { [self] element, attribute in
                    guard attribute == kAXDescriptionAttribute as String, let row = labelRow[CFHash(element)],
                          !(firstInView..<(firstInView + 20)).contains(row) else { return nil }
                    return .failure(AXHelpers.AXStatusError(raw: AXError.failure.rawValue))
                },
                setAttributeHandler: { [self] element, attribute, value in
                    guard CFEqual(element, bar), attribute == kAXValueAttribute as String,
                          let value = value as? NSNumber else { return false }
                    lock.withLock { position = value.doubleValue; writes.append(value.doubleValue) }
                    if changesAfterScroll {
                        builder.setAttribute(table, "AXRows", Array(rows.dropLast()) + [builder.element(999)])
                    }
                    return true
                },
                performActionHandler: nil
            )
            return AXLogicProElements.markerListInventoryFromListWindowWithReadFailure(window, runtime: runtime)
        }
    }

    @Test func rowsOutOfViewAreReadByScrollingAndTheListIsPutBack() throws {
        let list = LongList()
        let inventory = try list.read().get()
        #expect(inventory.markers.map(\.name) == (0..<26).map { "M\($0)" })
        #expect(inventory.markers.map(\.id) == Array(0..<26))
        #expect(list.scrollPosition == 1)
        #expect(list.writes == [0, 1])
    }

    @Test func aReadThatMayNotScrollNamesTheRowsItCouldNotRead() {
        let list = LongList()
        let result = AXLogicProElements.$markerListMayScroll.withValue(false) { list.read() }
        guard case .failure(let failure) = result else {
            Issue.record("a partial list was returned as the whole list")
            return
        }
        #expect(failure.unreadRows == Array(0..<6))
        #expect(list.writes.isEmpty)
    }

    @Test func aListThatChangesBetweenTwoWindowsIsNotPutTogether() {
        let list = LongList(changesAfterScroll: true)
        guard case .failure(let failure) = list.read() else {
            Issue.record("rows of two different lists were joined")
            return
        }
        #expect(failure.origin == .corroboration)
        #expect(list.scrollPosition == 1)
    }

    // MARK: - One request, one marker

    private enum CreatePress: Sendable { case acceptedNoMarker, refusedButCreated, refusedNothing, refusedThenUnreadable }

    /// `create_marker` against an open list of one marker, whose menu item answers as `press` says.
    private func createMarker(_ press: CreatePress) async throws -> (body: [String: Any], menuPresses: Int, otherPresses: Int) {
        final class State: @unchecked Sendable {
            let lock = NSLock()
            var menuPresses = 0
            var otherPresses = 0
            var unreadable = false
        }
        let builder = FakeAXRuntimeBuilder(), state = State()
        let app = builder.element(1), arrange = builder.element(2), list = builder.element(3), table = builder.element(4)
        builder.setAttribute(app, kAXMainWindowAttribute as String, arrange)
        builder.setAttribute(app, kAXWindowsAttribute as String, [arrange, list])
        for (window, title) in [(arrange, "P - 트랙"), (list, "P - 마커 목록")] {
            builder.setAttribute(window, kAXTitleAttribute as String, title)
            builder.setAttribute(window, kAXDocumentAttribute as String, "/P.logicx")
        }
        builder.setAttribute(table, kAXRoleAttribute as String, kAXTableRole as String)
        let toggle = builder.element(5)
        builder.setAttribute(toggle, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        builder.setAttribute(toggle, kAXDescriptionAttribute as String, "마커 편집")
        builder.setAttribute(toggle, kAXValueAttribute as String, 0)
        builder.setChildren(list, [table, toggle])
        let rows = [10, 20].map { base -> AXUIElement in
            let row = builder.element(base)
            builder.setAttribute(row, kAXRoleAttribute as String, kAXRowRole as String)
            let cells = [nil, "\(base) 1 1 1 ", "마커 \(base)"].enumerated().map { offset, text -> AXUIElement in
                let cell = builder.element(base * 10 + offset)
                builder.setAttribute(cell, kAXRoleAttribute as String, kAXCellRole as String)
                if let text {
                    let label = builder.element(base * 100 + offset)
                    builder.setAttribute(label, kAXDescriptionAttribute as String, text)
                    builder.setChildren(cell, [label])
                }
                return cell
            }
            builder.setChildren(row, cells)
            return row
        }
        builder.setAttribute(table, "AXRows", [rows[0]])
        builder.setChildren(table, [rows[0]])
        let bar = builder.element(30), navigate = builder.element(31), menu = builder.element(32), item = builder.element(33)
        builder.setAttribute(app, kAXMenuBarAttribute as String, bar)
        for (element, role) in [(bar, kAXMenuBarRole), (navigate, kAXMenuBarItemRole),
                                (menu, kAXMenuRole), (item, kAXMenuItemRole)] {
            builder.setAttribute(element, kAXRoleAttribute as String, role as String)
        }
        builder.setAttribute(navigate, kAXTitleAttribute as String, AXLocalePolicy.navigateMenuBar.canonical)
        builder.setAttribute(item, kAXTitleAttribute as String, AXLocalePolicy.createMarkerMenuItem.canonical)
        builder.setAttribute(item, kAXEnabledAttribute as String, true)
        builder.setChildren(bar, [navigate])
        builder.setChildren(navigate, [menu])
        builder.setChildren(menu, [item])
        let runtime = builder.makeLogicRuntime(
            appElement: app,
            attributeValueResultHandler: { element, attribute in
                guard CFEqual(element, table), attribute == "AXRows", state.lock.withLock({ state.unreadable }) else { return nil }
                return .failure(AXHelpers.AXStatusError(raw: AXError.failure.rawValue))
            },
            setAttributeHandler: { _, _, _ in true },
            performActionHandler: { _, _ in true },
            performActionResultHandler: { element, _ in
                guard CFEqual(element, item) else {
                    state.lock.withLock { state.otherPresses += 1 }
                    return .success(())
                }
                state.lock.withLock {
                    state.menuPresses += 1
                    if press == .refusedThenUnreadable { state.unreadable = true }
                }
                if press == .refusedButCreated {
                    builder.setAttribute(table, "AXRows", rows)
                    builder.setChildren(table, rows)
                }
                return press == .acceptedNoMarker
                    ? .success(()) : .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue))
            }
        )

        let result = await AccessibilityChannel.defaultCreateMarker(runtime: runtime)

        let body = try #require(try JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
        return state.lock.withLock { (body, state.menuPresses, state.otherPresses) }
    }

    @Test func aRefusedPressThatMadeAMarkerGoesOnAsCreated() async throws {
        let outcome = try await createMarker(.refusedButCreated)
        #expect(outcome.body["state"] as? String == "B", "the caller of the channel verifies the marker")
        #expect(outcome.body["marker_count_after_channel"] as? Int == 2)
        #expect(outcome.menuPresses == 1)
    }

    @Test func aRefusedPressThatMadeNothingSaysSo() async throws {
        let outcome = try await createMarker(.refusedNothing)
        #expect(outcome.body["state"] as? String == "C")
        #expect(!(try #require(outcome.body["marker_may_exist"] as? Bool)))
        #expect(outcome.otherPresses == 0)
        #expect(outcome.menuPresses == 1)
    }

    @Test func aRefusedPressWithAnUnreadableListIsUnknownAndNotToBeRepeated() async throws {
        let outcome = try await createMarker(.refusedThenUnreadable)
        #expect(outcome.body["state"] as? String == "B")
        #expect(try #require(outcome.body["marker_may_exist"] as? Bool))
        let hint = try #require(outcome.body["hint"] as? String)
        #expect(hint.contains("Read logic://markers"))
        #expect(!hint.contains("again"))
        #expect(outcome.otherPresses == 0)
        #expect(outcome.menuPresses == 1)
    }

    @Test func anAcceptedPressThatMadeNoMarkerSaysSo() async throws {
        let outcome = try await createMarker(.acceptedNoMarker)
        #expect(outcome.body["state"] as? String == "B")
        #expect(outcome.body["marker_count_before_channel"] as? Int == 1)
        #expect(outcome.body["marker_count_after_channel"] as? Int == 1)
        #expect(outcome.menuPresses == 1)
    }
}
