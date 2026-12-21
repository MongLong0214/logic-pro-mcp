@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #1939 item 3: with Logic's Library open, the arrange window holds a very large table subtree
/// (rows, cells and the groups inside them), and the sheet scan of
/// `readModalSignalsAndAlertTarget` walked all of it on every modal observation. The scan no longer
/// descends into AXRow, AXCell, AXColumn, AXTable, AXOutline, AXList or AXBrowser.
///
/// These tests build a synthetic deep table and prove: (1) not one `AXChildren` read lands inside
/// the table, for each of the seven roles as the table's own role; (2) a table nested deeper than the
/// scan's depth cap no longer makes the observation incomplete; (3) a sheet that is a sibling of the
/// table, or deeper under an ordinary group, is still found (a non-regression check: these pass
/// without the change too); (4) the accepted trade-off: a sheet published INSIDE a table is not found.
@Suite("Issue #1939 — the sheet scan does not walk tables, lists, outlines, browsers, rows or cells")
struct Issue1939SheetScanTableTests {

    /// Element ids of the synthetic table subtree start here; see `pidID`.
    private static let tableSubtreeBase = 1_939_000

    private static let skippedRoles: [String] = [
        kAXTableRole as String, kAXOutlineRole as String, kAXListRole as String,
        kAXBrowserRole as String, kAXRowRole as String, kAXCellRole as String,
        kAXColumnRole as String,
    ]

    /// `FakeAXRuntimeBuilder.element(id)` is an application element for pid `id + 1000`.
    private static func pidID(_ element: AXUIElement) -> Int {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return Int(pid) - 1000
    }

    /// Builds `container` (with `containerRole`) holding `rowCount` rows of one cell each, and one
    /// extra row whose cell holds a chain of `chainDepth` nested groups: deeper than the scan's
    /// depth cap. Every element of that subtree gets an id at or above `tableSubtreeBase`.
    private static func buildDeepTable(
        _ builder: FakeAXRuntimeBuilder,
        containerRole: String,
        rowCount: Int,
        chainDepth: Int
    ) -> AXUIElement {
        var nextID = tableSubtreeBase
        func make(_ role: String) -> AXUIElement {
            let element = builder.element(nextID)
            nextID += 1
            builder.setAttribute(element, kAXRoleAttribute as String, role)
            return element
        }
        let container = make(containerRole)
        var rows: [AXUIElement] = []
        for _ in 0..<rowCount {
            let row = make(kAXRowRole as String)
            builder.setChildren(row, [make(kAXCellRole as String)])
            rows.append(row)
        }
        let deepRow = make(kAXRowRole as String)
        let deepCell = make(kAXCellRole as String)
        builder.setChildren(deepRow, [deepCell])
        var parent = deepCell
        for _ in 0..<chainDepth {
            let group = make(kAXGroupRole as String)
            builder.setChildren(parent, [group])
            parent = group
        }
        rows.append(deepRow)
        builder.setChildren(container, rows)
        return container
    }

    @Test("no AXChildren read lands inside a deep table subtree, whatever the container's role", arguments: skippedRoles)
    func deepTableSubtreeIsNotWalked(containerRole: String) throws {
        let builder = FakeAXRuntimeBuilder()
        let app = builder.element(19391)
        let window = builder.element(19392)
        let splitGroup = builder.element(19393)
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setAttribute(splitGroup, kAXRoleAttribute as String, kAXGroupRole as String)

        let table = Self.buildDeepTable(builder, containerRole: containerRole, rowCount: 200, chainDepth: 40)
        builder.setChildren(window, [splitGroup])
        builder.setChildren(splitGroup, [table])

        let readsInsideTable = LockedCounter1939()
        let base = Self.tableSubtreeBase
        let runtime = builder.makeLogicRuntime(
            appElement: app,
            childrenResultHandler: { element in
                if Self.pidID(element) >= base { _ = readsInsideTable.next() }
                return nil
            },
            setAttributeHandler: nil,
            performActionHandler: nil
        )

        let read = AccessibilityChannel.readModalSignalsAndAlertTarget(runtime: runtime)

        #expect(readsInsideTable.current() == 0, "the \(containerRole) subtree must not be walked")
        #expect(!read.signals.sheetPresent)
        #expect(read.unreadableReason == nil)
        #expect(read.sheetScanFailureDetail == nil)
        #expect(
            read.modalObservationIsComplete,
            "a table deeper than the depth cap must not make the observation incomplete"
        )
    }

    @Test("a sheet beside the table, and one deep under an ordinary group, are still found")
    func sheetsOutsideTheTableAreStillFound() throws {
        // The sheet as a sibling of the table: found in the direct-child pass.
        do {
            let builder = FakeAXRuntimeBuilder()
            let app = builder.element(19401)
            let window = builder.element(19402)
            let splitGroup = builder.element(19403)
            let sheet = builder.element(19404)
            builder.setAttribute(app, kAXMainWindowAttribute as String, window)
            builder.setAttribute(splitGroup, kAXRoleAttribute as String, kAXGroupRole as String)
            builder.setAttribute(sheet, kAXRoleAttribute as String, kAXSheetRole as String)
            let table = Self.buildDeepTable(builder, containerRole: kAXTableRole as String, rowCount: 50, chainDepth: 40)
            builder.setChildren(window, [splitGroup])
            builder.setChildren(splitGroup, [table, sheet])

            let read = AccessibilityChannel.readModalSignalsAndAlertTarget(runtime: builder.makeLogicRuntime(appElement: app))
            let found = try #require(read.sheet)
            #expect(CFEqual(found, sheet))
            #expect(read.signals.sheetPresent)
        }
        // The sheet three groups down, after a table sibling: the groups are still walked.
        do {
            let builder = FakeAXRuntimeBuilder()
            let app = builder.element(19411)
            let window = builder.element(19412)
            let groupA = builder.element(19413)
            let groupB = builder.element(19414)
            let groupC = builder.element(19415)
            let sheet = builder.element(19416)
            builder.setAttribute(app, kAXMainWindowAttribute as String, window)
            for group in [groupA, groupB, groupC] {
                builder.setAttribute(group, kAXRoleAttribute as String, kAXGroupRole as String)
            }
            builder.setAttribute(sheet, kAXRoleAttribute as String, kAXSheetRole as String)
            let table = Self.buildDeepTable(builder, containerRole: kAXOutlineRole as String, rowCount: 50, chainDepth: 40)
            builder.setChildren(window, [table, groupA])
            builder.setChildren(groupA, [groupB])
            builder.setChildren(groupB, [groupC])
            builder.setChildren(groupC, [sheet])

            let read = AccessibilityChannel.readModalSignalsAndAlertTarget(runtime: builder.makeLogicRuntime(appElement: app))
            let found = try #require(read.sheet)
            #expect(CFEqual(found, sheet))
        }
    }

    @Test("the accepted trade-off: a sheet published inside a table is not found")
    func sheetInsideATableIsNotFound() throws {
        let builder = FakeAXRuntimeBuilder()
        let app = builder.element(19421)
        let window = builder.element(19422)
        let table = builder.element(19423)
        let row = builder.element(19424)
        let sheet = builder.element(19425)
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setAttribute(table, kAXRoleAttribute as String, kAXTableRole as String)
        builder.setAttribute(row, kAXRoleAttribute as String, kAXRowRole as String)
        builder.setAttribute(sheet, kAXRoleAttribute as String, kAXSheetRole as String)
        builder.setChildren(window, [table])
        builder.setChildren(table, [row])
        builder.setChildren(row, [sheet])

        let read = AccessibilityChannel.readModalSignalsAndAlertTarget(runtime: builder.makeLogicRuntime(appElement: app))
        #expect(read.sheet == nil)
        #expect(!read.signals.sheetPresent)
    }
}

private final class LockedCounter1939: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }

    func current() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
