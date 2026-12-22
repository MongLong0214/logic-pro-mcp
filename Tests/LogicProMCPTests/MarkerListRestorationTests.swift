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

    /// Logic 13's Marker List: the edit control is a checkbox named exactly `편집`, beside a menu button
    /// of that name and the `마커 편집` text-area toggle.
    @Test func theNameEditorIsOpenedByLogic13sCheckbox() throws {
        let builder = FakeAXRuntimeBuilder()
        let window = builder.element(1)
        let controls: [(Int, String, String)] = [
            (2, kAXMenuButtonRole as String, "편집"), (3, kAXCheckBoxRole as String, "마커 편집"),
            (4, kAXButtonRole as String, "새로운 마커 생성"), (5, kAXCheckBoxRole as String, "편집"),
        ]
        for (id, role, description) in controls {
            builder.setAttribute(builder.element(id), kAXRoleAttribute as String, role)
            builder.setAttribute(builder.element(id), kAXDescriptionAttribute as String, description)
        }
        builder.setChildren(window, controls.map { builder.element($0.0) })

        let found = try #require(AccessibilityChannel.markerEditControl(in: window, runtime: builder.makeAXRuntime()))

        #expect(CFEqual(found, builder.element(5)))
    }

    /// Logic 13's marker name editor, in which the edit control and the focus take a few reads to
    /// settle. `neverFocuses` keeps the text area from ever taking the focus. `toggleAnswers` are AX's
    /// answers to the first presses of the text-area toggle; `true` beside one means it worked anyway.
    private func renameOnASlowEditor(
        neverFocuses: Bool = false, toggleAnswers: [(status: AXError, worked: Bool)] = [],
        toggleIsOnButUnreadFor unreadLooks: Int = 0
    ) async -> (result: AccessibilityChannel.MarkerRenameWriteResult, name: String?, presses: Int, togglePresses: Int) {
        final class Counts: @unchecked Sendable {
            let lock = NSLock()
            var focusWrites = 0
            var editPresses = 0
            var togglePresses = 0
        }
        let builder = FakeAXRuntimeBuilder(), counts = Counts()
        let window = builder.element(1), toggle = builder.element(2), edit = builder.element(3), editor = builder.element(4)
        for (element, role, description) in [(toggle, kAXCheckBoxRole as String, "마커 편집"),
                                             (edit, kAXCheckBoxRole as String, "편집"),
                                             (editor, kAXTextAreaRole as String, "")] {
            builder.setAttribute(element, kAXRoleAttribute as String, role)
            builder.setAttribute(element, kAXDescriptionAttribute as String, description)
        }
        builder.setAttribute(toggle, kAXValueAttribute as String, unreadLooks > 0 ? 1 : 0)
        builder.setAttribute(edit, kAXValueAttribute as String, 0)
        builder.setChildren(window, [toggle, edit, editor])
        let late = FlakyRead(element: edit, attribute: kAXDescriptionAttribute as String, times: 4)
        let unread = FlakyRead(element: toggle, attribute: kAXValueAttribute as String, times: unreadLooks)
        let runtime = builder.makeLogicRuntime(
            attributeValueHandler: {
                late.fails($0, $1, counting: true) || unread.fails($0, $1, counting: true) ? .some(nil) : nil
            },
            setAttributeHandler: { element, attribute, value in
                if CFEqual(element, editor), attribute == kAXFocusedAttribute as String {
                    let writes = counts.lock.withLock { () -> Int in counts.focusWrites += 1; return counts.focusWrites }
                    if writes >= 3, !neverFocuses { builder.setAttribute(editor, attribute, true) }
                } else if CFEqual(element, editor), attribute == kAXValueAttribute as String {
                    builder.setAttribute(editor, attribute, (value as? String) ?? "")
                }
                return true
            },
            performActionHandler: { _, _ in true },
            performActionResultHandler: { element, _ in
                if CFEqual(element, toggle) {
                    let press = counts.lock.withLock { () -> Int in counts.togglePresses += 1; return counts.togglePresses }
                    let answer = press <= toggleAnswers.count ? toggleAnswers[press - 1] : (.success, true)
                    if answer.1 {
                        let on = (builder.makeAXRuntime().attributeValue(toggle, kAXValueAttribute as String) as? NSNumber)?.boolValue == true
                        builder.setAttribute(toggle, kAXValueAttribute as String, on ? 0 : 1)
                    }
                    if answer.0 != .success { return .failure(AXHelpers.AXStatusError(raw: answer.0.rawValue)) }
                }
                if CFEqual(element, edit) {
                    let presses = counts.lock.withLock { () -> Int in counts.editPresses += 1; return counts.editPresses }
                    builder.setAttribute(edit, kAXValueAttribute as String, presses % 2)
                }
                return .success(())
            }
        )
        let result = await AccessibilityChannel.renameSelectedMarker("Verse", in: window, runtime: runtime)
        let name = builder.makeAXRuntime().attributeValue(editor, kAXValueAttribute as String) as? String
        return (result, name, counts.lock.withLock { counts.editPresses }, counts.lock.withLock { counts.togglePresses })
    }

    @Test func theNameIsWrittenWhenTheEditorTakesAMomentToSettle() async {
        let outcome = await renameOnASlowEditor()
        #expect(outcome.result == .attempted)
        #expect(outcome.name == "Verse")
        #expect(outcome.presses == 2, "one press opens the editor and one ends the editing")
    }

    /// A checkbox that is on must not be pressed because its value did not read for a moment.
    @Test func aCheckboxWhoseValueDoesNotReadIsNotPressed() async {
        let outcome = await renameOnASlowEditor(toggleIsOnButUnreadFor: 2)
        #expect(outcome.result == .attempted)
        #expect(outcome.togglePresses == 0)
    }

    /// The control found was replaced before the press reached it.
    @Test func aRefusedPressIsTriedAgainOnTheControlThatIsThereNow() async {
        let outcome = await renameOnASlowEditor(toggleAnswers: [(.invalidUIElement, false), (.failure, false)])
        #expect(outcome.result == .attempted)
        #expect(outcome.name == "Verse")
        #expect(outcome.togglePresses == 3)
    }

    @Test func aPressThatWorkedAlthoughItWasRefusedIsNotUndone() async {
        // Logic 13.0's own answer to the press that turned the toggle on.
        let outcome = await renameOnASlowEditor(toggleAnswers: [(.attributeUnsupported, true)])
        #expect(outcome.result == .attempted)
        #expect(outcome.togglePresses == 1)
    }

    @Test func aPressThatIsAlwaysRefusedReportsTheAXStatus() async {
        let outcome = await renameOnASlowEditor(toggleAnswers: Array(repeating: (.failure, false), count: 40))
        #expect(outcome.result.failureStage == "text_area_toggle_press -25200")
        #expect(outcome.name == nil)
    }

    @Test func aNameThatCannotBeWrittenSaysWhichStepFailed() async {
        let outcome = await renameOnASlowEditor(neverFocuses: true)
        #expect(outcome.result.failureStage == "editor_focus")
        #expect(outcome.name == nil)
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

        let result = await AccessibilityChannel.defaultCreateMarker(params: ["name": "Verse"], runtime: runtime)

        let body = try #require(try JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
        return state.lock.withLock { (body, state.menuPresses, state.otherPresses) }
    }

    @Test func aRefusedPressThatMadeAMarkerGoesOnAsCreated() async throws {
        let outcome = try await createMarker(.refusedButCreated)
        #expect(outcome.body["state"] as? String == "B", "the caller of the channel verifies the marker")
        #expect(outcome.body["marker_count_after_channel"] as? Int == 2)
        #expect(outcome.otherPresses > 0, "the name step ran on the new marker")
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

    @Test func withoutANewMarkerNoExistingMarkerIsRenamed() async throws {
        let outcome = try await createMarker(.acceptedNoMarker)
        #expect(outcome.body["state"] as? String == "B")
        #expect(outcome.body["name_write_failure_stage"] as? String == "no_new_marker")
        #expect(outcome.otherPresses == 0, "the selected marker is one the caller never named")
        #expect(outcome.menuPresses == 1)
    }
}
