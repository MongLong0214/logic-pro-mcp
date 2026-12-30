@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

#if FAULT_TEST_SEAM
@Suite struct EventListReadbackCollectorTests {
    private static let headerTitles = [
        "L", "M", "Position", "Status", "Ch", "Num", "Val", "Length/Info",
    ]

    private struct RowFields {
        let position: AXUIElement
        let number: AXUIElement
        let value: AXUIElement
    }

    private struct Fixture {
        let builder: FakeAXRuntimeBuilder
        let app: AXUIElement
        let eventTab: AXUIElement
        let table: AXUIElement
        let viewButton: AXUIElement
        let viewMenu: AXUIElement
        let rows: [AXUIElement]
        let rowFields: [RowFields]
    }

    private final class SelectionCounter: @unchecked Sendable {
        var writes = 0
        var selectedIndices: [Int] = []
    }

    private final class AccessBoundaryState: @unchecked Sendable {
        private let lock = NSLock()
        private var cancellation = false
        private var ownership = true

        var cancellationRequested: Bool { lock.withLock { cancellation } }
        var ownsGate: Bool { lock.withLock { ownership } }
        func requestCancellation() { lock.withLock { cancellation = true } }
        func reclaimGate() { lock.withLock { ownership = false } }
    }

    private final class MenuActionCounter: @unchecked Sendable {
        var actions: [String] = []
        var viewButtonReadsAfterShow = 0
    }

    private static func fixture(
        headerTitles: [String] = Self.headerTitles,
        decoyHeaderTitles: [String]? = nil,
        rowCount: Int = 2,
        hollowRows: Set<Int> = [],
        omittedFilterTitle: String? = nil,
        filterControls: [(String, FilterControlID)] = Self.filterControls,
        uncheckedFilterTitle: String? = nil,
        extraCheckboxTitles: [String] = [],
        timeMark: String = "",
        positionText: String = "1 1 1 1",
        viewMenuInitiallyOpen: Bool = true,
        includeDisplayMode: Bool = true
    ) -> Fixture {
        let builder = FakeAXRuntimeBuilder()
        var nextID = 1
        func element() -> AXUIElement {
            defer { nextID += 1 }
            return builder.element(nextID)
        }

        let app = element()
        let window = element()
        let pane = element()
        let eventTab = element()
        let table = element()
        let header = element()

        builder.setAttribute(app, kAXWindowsAttribute as String, [window])
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setRole(window, kAXWindowRole as String)
        builder.setChildren(window, [pane])
        builder.setAttribute(pane, kAXParentAttribute as String, window)
        builder.setRole(pane, kAXGroupRole as String)
        builder.setAttribute(pane, kAXDescriptionAttribute as String, "Event")
        builder.setChildren(pane, [eventTab, table])
        builder.setAttribute(eventTab, kAXParentAttribute as String, pane)
        builder.setRole(eventTab, kAXRadioButtonRole as String)
        builder.setAttribute(eventTab, kAXDescriptionAttribute as String, "Event")
        builder.setAttribute(eventTab, kAXTitleAttribute as String, "")
        builder.setAttribute(eventTab, kAXValueAttribute as String, 0)
        builder.setAttribute(table, kAXParentAttribute as String, pane)
        builder.setRole(table, kAXTableRole as String)
        builder.setAttribute(table, kAXHeaderAttribute as String, header)

        let headerButtons = headerTitles.map { title -> AXUIElement in
            let button = element()
            builder.setRole(button, kAXButtonRole as String)
            builder.setAttribute(button, kAXSubroleAttribute as String, "AXSortButton")
            builder.setAttribute(button, kAXTitleAttribute as String, title)
            return button
        }
        builder.setChildren(header, headerButtons)

        // A sibling list in the same pane. Live Logic really does have one — resolving the table by
        // "first ancestor containing a table" threw `eventTableAmbiguous(count: 2)` against real
        // Logic (see findEventPaneAndTable). Every fixture here modelled a lone table, so nothing
        // made the collector say WHICH table was the Event pane's.
        if let decoyHeaderTitles {
            let decoy = element()
            let decoyHeader = element()
            builder.setAttribute(decoy, kAXParentAttribute as String, pane)
            builder.setRole(decoy, kAXTableRole as String)
            builder.setAttribute(decoy, kAXHeaderAttribute as String, decoyHeader)
            builder.setChildren(decoyHeader, decoyHeaderTitles.map { title -> AXUIElement in
                let button = element()
                builder.setRole(button, kAXButtonRole as String)
                builder.setAttribute(button, kAXSubroleAttribute as String, "AXSortButton")
                builder.setAttribute(button, kAXTitleAttribute as String, title)
                return button
            })
            builder.setChildren(pane, [eventTab, table, decoy])
        }

        var rows: [AXUIElement] = []
        var rowFields: [RowFields] = []
        for rowIndex in 0..<rowCount {
            let row = element()
            builder.setAttribute(row, "AXIndex", rowIndex)
            let isHollow = hollowRows.contains(rowIndex)
            var fields: RowFields?
            var cells: [AXUIElement] = []
            for title in Self.headerTitles {
                let cell = element()
                // #293: L and M are the Lock and Mute FLAGS, and an unset flag is an EMPTY cell.
                // Measured live on a three-note region, every row reads cell child counts
                // [0, 0, 1, 1, 1, 1, 1, 1] — and those two cells expose no value-bearing attribute
                // either (19 attribute names, all structural). This fixture used to give them a child
                // like every other column, which is a shape Logic does not produce, and the collector
                // was written against the fixture: run against a real note it threw
                // `cellChildCountMismatch(row: 0, column: "L", actual: 0)` on the very first cell.
                if title == "L" || title == "M" {
                    builder.setChildren(cell, [])
                    cells.append(cell)
                    continue
                }
                let child = element()
                builder.setChildren(cell, [child])
                switch title {
                case "Position":
                    if !isHollow {
                        builder.setAttribute(child, kAXDescriptionAttribute as String, positionText)
                    }
                    let number = element()
                    let velocity = element()
                    fields = RowFields(position: child, number: number, value: velocity)
                    // The extra elements are used by their respective columns below.
                case "Status":
                    builder.setAttribute(child, kAXDescriptionAttribute as String, "Note")
                case "Ch":
                    builder.setAttribute(child, kAXValueAttribute as String, 1)
                case "Num":
                    guard let fields else { fatalError("Position must precede Num") }
                    builder.setChildren(cell, [fields.number])
                    if !isHollow {
                        builder.setAttribute(fields.number, kAXValueAttribute as String, 60)
                    }
                case "Val":
                    guard let fields else { fatalError("Position must precede Val") }
                    builder.setChildren(cell, [fields.value])
                    builder.setAttribute(fields.value, kAXValueAttribute as String, 17)
                    if !isHollow {
                        builder.setAttribute(fields.value, kAXValueDescriptionAttribute as String, "100")
                    }
                case "Length/Info":
                    builder.setAttribute(child, kAXDescriptionAttribute as String, "0 1 0 0")
                default:
                    builder.setAttribute(child, kAXDescriptionAttribute as String, "")
                }
                cells.append(cell)
            }
            guard let fields else { fatalError("missing Position cell") }
            builder.setChildren(row, cells)
            rows.append(row)
            rowFields.append(fields)
        }
        builder.setAttribute(table, "AXRows", rows)
        builder.setAttribute(table, kAXSelectedRowsAttribute as String, rows.prefix(1).map { $0 })

        for (filterTitle, _) in filterControls where filterTitle != omittedFilterTitle {
            let checkbox = element()
            builder.setRole(checkbox, kAXCheckBoxRole as String)
            builder.setAttribute(checkbox, kAXTitleAttribute as String, filterTitle)
            builder.setAttribute(
                checkbox,
                kAXValueAttribute as String,
                filterTitle == uncheckedFilterTitle ? 0 : 1
            )
            builder.setAttribute(checkbox, kAXParentAttribute as String, pane)
            builder.setChildren(pane, AXHelpers.getChildren(pane, runtime: builder.makeAXRuntime()) + [checkbox])
        }

        for title in extraCheckboxTitles {
            let checkbox = element()
            builder.setRole(checkbox, kAXCheckBoxRole as String)
            builder.setAttribute(checkbox, kAXTitleAttribute as String, title)
            builder.setAttribute(checkbox, kAXValueAttribute as String, 1)
            builder.setAttribute(checkbox, kAXParentAttribute as String, pane)
            builder.setChildren(pane, AXHelpers.getChildren(pane, runtime: builder.makeAXRuntime()) + [checkbox])
        }

        for (help, value) in [("Number of Items", "\(rowCount) Events"), ("Region Path", "Region 1")] {
            let text = element()
            builder.setRole(text, kAXStaticTextRole as String)
            builder.setAttribute(text, kAXHelpAttribute as String, help)
            builder.setAttribute(text, kAXValueAttribute as String, value)
            builder.setAttribute(text, kAXParentAttribute as String, pane)
            builder.setChildren(pane, AXHelpers.getChildren(pane, runtime: builder.makeAXRuntime()) + [text])
        }

        // The display-mode setting hangs off the EVENT PANE's own View menu button, beside the
        // column toggles — not the application menu bar. This fixture used to place it on the menu
        // bar, which is why the collector could search there and pass here while failing on every
        // real Logic (#524). Measured on 12.3: the app View menu has sixteen entries and none is
        // this one.
        let viewButton = element()
        let viewMenu = element()
        let displayMode = element()
        builder.setRole(viewButton, kAXMenuButtonRole as String)
        builder.setAttribute(viewButton, kAXTitleAttribute as String, "View")
        builder.setAttribute(viewButton, kAXParentAttribute as String, pane)
        builder.setActionNames(viewButton, [kAXShowMenuAction as String])
        builder.setRole(viewMenu, kAXMenuRole as String)
        builder.setActionNames(viewMenu, [kAXCancelAction as String])
        builder.setRole(displayMode, kAXMenuItemRole as String)
        builder.setAttribute(displayMode, kAXTitleAttribute as String, "Event Position and Length as Time")
        builder.setAttribute(displayMode, kAXMenuItemMarkCharAttribute as String, timeMark)
        builder.setChildren(viewMenu, includeDisplayMode ? [displayMode] : [])
        builder.setChildren(viewButton, viewMenuInitiallyOpen ? [viewMenu] : [])
        builder.setChildren(pane, AXHelpers.getChildren(pane, runtime: builder.makeAXRuntime()) + [viewButton])

        return Fixture(
            builder: builder,
            app: app,
            eventTab: eventTab,
            table: table,
            viewButton: viewButton,
            viewMenu: viewMenu,
            rows: rows,
            rowFields: rowFields
        )
    }

    private static let filterControls = [
        ("Notes", FilterControlID.noteEvents),
        ("Progr. Change", FilterControlID.programChange),
        ("Pitch Bend", FilterControlID.pitchBend),
        ("Controller", FilterControlID.controller),
        ("Aftertouch", FilterControlID.aftertouch),
        ("Poly Aftertouch", FilterControlID.polyAftertouch),
        ("Syst. Exclusive", FilterControlID.systemExclusive),
        ("Additional Info", FilterControlID.additionalInfo),
    ]

    private static let koreanFilterControls = [
        ("노트", FilterControlID.noteEvents),
        ("프로그램 체인지", FilterControlID.programChange),
        ("피치 벤드", FilterControlID.pitchBend),
        ("컨트롤러", FilterControlID.controller),
        ("애프터터치", FilterControlID.aftertouch),
        ("폴리포닉 애프터터치", FilterControlID.polyAftertouch),
        ("시스템 고유", FilterControlID.systemExclusive),
        ("추가 정보", FilterControlID.additionalInfo),
    ]

    private static func collect(
        _ fixture: Fixture,
        runtime: AXLogicProElements.Runtime? = nil
    ) throws -> EventListReadbackEvidence {
        let region = MIDIRegionReference(
            targetRef: TargetReference(rawValue: "trk_event_list"),
            regionIndex: 0
        )
        let resolved = RegionIdentityRegistrySeam.mint(
            boundRegion: region,
            identity: ResolvedRegionIdentity(name: "Region 1", ordinal: 0, startTick: 0)
        )
        return try EventListReadbackCollector.collect(
            requestedRegion: region,
            resolvedIdentity: resolved,
            projectEpochBefore: 7,
            projectEpochAfter: 7,
            ppq: 480,
            runtime: runtime ?? fixture.builder.makeLogicRuntime(appElement: fixture.app)
        )
    }

    private static func toggleEventTabRuntime(_ fixture: Fixture) -> AXLogicProElements.Runtime {
        let builder = fixture.builder
        let eventTab = fixture.eventTab
        return builder.makeLogicRuntime(
            appElement: fixture.app,
            setAttributeHandler: nil,
            performActionHandler: { element, action in
                guard element == eventTab, action == (kAXPressAction as String) else { return true }
                let old = (builder.attributeValue(eventTab, kAXValueAttribute as String) as? Int) ?? 0
                builder.setAttribute(eventTab, kAXValueAttribute as String, old == 0 ? 1 : 0)
                return true
            }
        )
    }

    private static func ownedViewMenuRuntime(
        _ fixture: Fixture,
        cancelSucceeds: Bool = true,
        delayedAppearanceReads: Int = 0,
        closureReadFails: Bool = false,
        markFault: String? = nil
    ) -> (AXLogicProElements.Runtime, MenuActionCounter) {
        let builder = fixture.builder
        let eventTab = fixture.eventTab
        let viewButton = fixture.viewButton
        let viewMenu = fixture.viewMenu
        let counter = MenuActionCounter()
        let sibling = builder.element(90123)
        if markFault == "sibling" {
            builder.setRole(sibling, kAXMenuItemRole as String)
            builder.setChildren(viewMenu, builder.makeAXRuntime().children(viewMenu) + [sibling])
        }
        let runtime = builder.makeLogicRuntime(
            appElement: fixture.app,
            attributeValueResultHandler: { element, key in
                if element == sibling, key == kAXTitleAttribute as String {
                    return .failure(.init(raw: AXError.cannotComplete.rawValue))
                }
                guard key == kAXMenuItemMarkCharAttribute as String else { return nil }
                switch markFault {
                case "timeout": return .failure(.init(raw: AXError.cannotComplete.rawValue))
                case "malformed": return .success(NSNumber(value: 1))
                case "absent": return .failure(.init(raw: AXError.noValue.rawValue))
                default: return nil
                }
            },
            childrenHandler: { element in
                if counter.actions.contains(kAXCancelAction as String) { return nil }
                guard element == viewButton,
                      delayedAppearanceReads > 0,
                      counter.actions.contains(kAXShowMenuAction as String) else { return nil }
                counter.viewButtonReadsAfterShow += 1
                if counter.viewButtonReadsAfterShow <= delayedAppearanceReads { return [] }
                builder.setChildren(viewButton, [viewMenu])
                return [viewMenu]
            },
            childrenResultHandler: { element in
                if closureReadFails,
                   element == viewButton,
                   counter.actions.contains(kAXCancelAction as String) {
                    return .failure(.init(raw: AXError.cannotComplete.rawValue))
                }
                if counter.actions.contains(kAXCancelAction as String) { return nil }
                guard element == viewButton,
                      delayedAppearanceReads > 0,
                      counter.actions.contains(kAXShowMenuAction as String) else { return nil }
                counter.viewButtonReadsAfterShow += 1
                if counter.viewButtonReadsAfterShow <= delayedAppearanceReads { return .success([]) }
                builder.setChildren(viewButton, [viewMenu])
                return .success([viewMenu])
            },
            setAttributeHandler: nil,
            performActionHandler: { element, action in
                if element == eventTab, action == (kAXPressAction as String) {
                    let old = (builder.attributeValue(eventTab, kAXValueAttribute as String) as? Int) ?? 0
                    builder.setAttribute(eventTab, kAXValueAttribute as String, old == 0 ? 1 : 0)
                    return true
                }
                if element == viewButton, action == (kAXShowMenuAction as String) {
                    counter.actions.append(action)
                    if delayedAppearanceReads == 0 { builder.setChildren(viewButton, [viewMenu]) }
                    return true
                }
                if element == viewMenu, action == (kAXCancelAction as String) {
                    counter.actions.append(action)
                    if cancelSucceeds { builder.setChildren(viewButton, []) }
                    return cancelSucceeds
                }
                return true
            }
        )
        return (runtime, counter)
    }

    /// A six-column list that is NOT the region level. Arity-only matching accepted it — the note
    /// schema has eight columns and the region schema six, so "8 or 6" bound this too and the
    /// resolve went ambiguous. The labels are what separate them.
    private static let decoyHeaderTitles = ["L", "M", "Position", "Marker", "Color", "Note"]

    @Test func minimalScrollingNeedsAtMostFortySelectionsPerThousandRowPass() throws {
        let f = Self.fixture(rowCount: 1_000)
        let b = f.builder
        let rows = f.rows
        let table = f.table
        let width = 29
        let counter = SelectionCounter()
        let positions = rows.indices.map { "1 1 1 \($0 + 1)" }
        for index in rows.indices {
            b.setAttribute(f.rowFields[index].position, kAXDescriptionAttribute as String, positions[index])
        }
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        b.setAttribute(table, "AXVisibleRows", Array(rows.prefix(width)))
        let runtime = b.makeLogicRuntime(appElement: f.app, setAttributeHandler: { node, key, value in
            guard node == table, key == kAXSelectedRowsAttribute as String,
                  let row = (value as? [AXUIElement])?.first, let index = rows.firstIndex(of: row),
                  let visible = b.attributeValue(table, "AXVisibleRows") as? [AXUIElement],
                  let first = visible.first, let start = rows.firstIndex(of: first) else { return false }
            // Logic scrolls only far enough to put the target at the nearest edge.
            let newStart = min(index, max(start, index - width + 1))
            counter.selectedIndices.append(index)
            b.setAttribute(table, key, value)
            b.setAttribute(table, "AXVisibleRows", Array(rows[newStart..<(newStart + width)]))
            return true
        }, performActionHandler: nil)
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        let result = try attempt.result.get()
        #expect(result.rows.compactMap { $0[AXColumnID(id: "Position")]?.valueDescription } == positions)
        #expect(result.verificationRows == result.rows)
        let indices = counter.selectedIndices
        let turn = try #require(indices.firstIndex(of: 999))
        #expect(indices.first == 57)
        #expect(turn + 1 <= 40)
        #expect(indices.count - turn - 1 <= 40)
        #expect(indices.dropFirst(turn + 1).first == 942)
        #expect(indices.last == 0)
        #expect(attempt.rowSelectionRestored)
    }

    @Test func delayedCenteredPageRecoversFirstSkippedRowWithoutReselecting() throws {
        let f = Self.fixture(rowCount: 9)
        let b = f.builder
        let rows = f.rows
        let table = f.table
        let counter = SelectionCounter()
        let probe = Probe()
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        b.setAttribute(table, "AXVisibleRows", Array(rows.prefix(3)))
        let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { node, key in
            guard node == table, key == "AXVisibleRows", probe.pending else { return nil }
            probe.pending = false
            return .some(Array(rows.prefix(3)) as NSArray)
        }, childrenResultHandler: { node in
            if counter.selectedIndices == [5], node == rows[0] { probe.violations += 1 }
            return nil
        }, setAttributeHandler: { node, key, value in
            guard node == table, key == kAXSelectedRowsAttribute as String,
                  let row = (value as? [AXUIElement])?.first, let index = rows.firstIndex(of: row) else { return false }
            probe.pending = counter.selectedIndices.isEmpty
            counter.selectedIndices.append(index)
            let start = max(0, min(index - 1, rows.count - 3))
            b.setAttribute(table, key, value)
            b.setAttribute(table, "AXVisibleRows", Array(rows[start..<(start + 3)]))
            return true
        }, performActionHandler: nil)
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        let result = try attempt.result.get()
        #expect(Array(counter.selectedIndices.prefix(2)) == [5, 3])
        #expect(probe.violations == 0)
        #expect(result.rows.count == rows.count)
        #expect(result.verificationRows == result.rows)
        #expect(attempt.rowSelectionRestored)
    }

    @Test func measuredVirtualPagesReadEveryOccurrenceTwiceWithoutRescanningHiddenCells() throws {
        let f = Self.fixture(rowCount: 4)
        let b = f.builder
        let rows = f.rows
        let table = f.table
        let cells = rows.map { AXHelpers.getChildren($0, runtime: b.makeAXRuntime())[3] }
        let controls = cells.map { AXHelpers.getChildren($0, runtime: b.makeAXRuntime()) }
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        b.setAttribute(table, "AXVisibleRows", Array(rows.prefix(2)))
        let probe = Probe()
        let runtime = b.makeLogicRuntime(appElement: f.app, childrenResultHandler: { element in
            guard let i = cells.firstIndex(of: element) else { return nil }
            if (i >= 2) == probe.armed {
                probe.reads += 1
                return nil
            }
            probe.violations += 1
            // Undrawn rows borrow the drawn Status controls on either side of a turn.
            return .success(controls[(probe.armed ? 2 : 0) + i % 2])
        }, setAttributeHandler: { element, key, value in
            guard element == table, key == kAXSelectedRowsAttribute as String,
                  let row = (value as? [AXUIElement])?.first, let index = rows.firstIndex(of: row) else { return false }
            probe.armed = index >= 2
            b.setAttribute(table, key, value)
            b.setAttribute(table, "AXVisibleRows", Array(rows[(probe.armed ? 2..<4 : 0..<2)]))
            return true
        }, performActionHandler: nil)
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        let result = try attempt.result.get()
        #expect(result.rows.count == 4)
        #expect(result.verificationRows.count == 4)
        #expect(probe.violations == 0)
        #expect(probe.reads >= 8)
        #expect(attempt.rowSelectionRestored)
    }

    @Test(arguments: [false, true])
    func pageTurnDiscardsSharedControlsUntilSettled(permanent: Bool) throws {
        let f = Self.fixture(rowCount: 4)
        let b = f.builder
        let rows = f.rows
        let table = f.table
        let cells = rows.map { AXHelpers.getChildren($0, runtime: b.makeAXRuntime()) }
        let shared = AXHelpers.getChildren(cells[2][3], runtime: b.makeAXRuntime())
        let pitch = f.rowFields[2].number
        b.setAttribute(pitch, kAXValueAttribute as String, 61)
        let probe = Probe()
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        b.setAttribute(table, "AXVisibleRows", Array(rows.prefix(2)))
        let runtime = b.makeLogicRuntime(appElement: f.app, childrenResultHandler: { node in
            guard probe.writes == 1, node == cells[3][3] else { return nil }
            probe.reads += 1
            // The earlier row was already sampled with stale pitch on both discarded reads.
            if probe.reads == 2 { b.setAttribute(pitch, kAXValueAttribute as String, 60) }
            if permanent || probe.reads <= 2 { return .success(shared) }
            return nil
        }, setAttributeHandler: { node, key, value in
            guard node == table, key == kAXSelectedRowsAttribute as String,
                  let selected = (value as? [AXUIElement])?.first else { return false }
            probe.writes += 1
            b.setAttribute(table, key, value)
            b.setAttribute(table, "AXVisibleRows", rows.suffix(2).contains(selected) ? Array(rows.suffix(2)) : Array(rows.prefix(2)))
            return true
        }, performActionHandler: nil)
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        if permanent {
            #expect(throws: EventListReadbackCollectorError.contextChanged) { try attempt.result.get() }
            #expect(probe.reads == 5)
            #expect(probe.writes == 2)
        } else {
            let result = try attempt.result.get()
            try #require(result.rows.count == 4)
            #expect(result.rows[2][AXColumnID(id: "Num")]?.sliderValue == 60)
            #expect(result.verificationRows == result.rows)
            // The settled page also opens the second pass.
            #expect(probe.reads == 4)
        }
        #expect(attempt.rowSelectionRestored)
    }

    @Test(arguments: ["missing", "emptyFlag"])
    func drawnCellGetsOneRedrawWithoutSelecting(_ fault: String) throws {
        let f = Self.fixture()
        let b = f.builder
        let probe = Probe()
        let cells = AXHelpers.getChildren(f.rows[1], runtime: b.makeAXRuntime())
        let empty = b.element(6060)
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        b.setAttribute(f.table, "AXVisibleRows", f.rows)
        let runtime = b.makeLogicRuntime(appElement: f.app, childrenResultHandler: { node in
            guard node == cells[fault == "missing" ? 2 : 0] else { return nil }
            probe.reads += 1
            guard probe.reads == 1 else { return nil }
            return .success(fault == "missing" ? [] : [empty])
        }, setAttributeHandler: nil, performActionHandler: nil)
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        let result = try attempt.result.get()
        #expect(result.rows.count == 2)
        #expect(result.verificationRows == result.rows)
        #expect(probe.reads == 3)
        #expect(!attempt.rowSelectionWriteAttempted)
    }

    @Test(arguments: ["reused", "missing", "emptyFlag"])
    func malformedDrawnCellCannotAuthorizePaging(_ fault: String) {
        let f = Self.fixture(rowCount: 3)
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        b.setAttribute(f.table, "AXVisibleRows", Array(f.rows.prefix(2)))
        let cells = f.rows.map { AXHelpers.getChildren($0, runtime: b.makeAXRuntime()) }
        switch fault {
        case "reused": b.setChildren(cells[1][3], AXHelpers.getChildren(cells[0][3], runtime: b.makeAXRuntime()))
        case "missing": b.setChildren(cells[1][3], [])
        default: b.setChildren(cells[1][0], [b.element(6060)])
        }
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: b.makeLogicRuntime(appElement: f.app))
        #expect(throws: EventListReadbackCollectorError.contextChanged) { try attempt.result.get() }
        #expect(!attempt.rowSelectionWriteAttempted)
    }

    @Test(arguments: [false, true])
    func selectedVisibleRowGetsOneMaterializationRetry(stalled: Bool) throws {
        let f = try Self.arrangeFixture(hollow: true)
        let b = f.builder
        let position = AXHelpers.getChildren(f.rows[1], runtime: b.makeAXRuntime())[2]
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueHandler: { node, key in
            guard node == f.table, key == "AXVisibleRows" else { return nil }
            return .some((probe.writes == 1 ? f.rows : [f.rows[0]]) as NSArray)
        }, childrenResultHandler: { node in
            guard node == position, probe.writes == 1 else { return nil }
            probe.reads += 1
            return stalled || probe.reads == 1 ? .success([]) : nil
        })
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        if stalled {
            #expect(throws: EventListReadbackCollectorError.contextChanged) { try attempt.result.get() }
            #expect(probe.reads == 2)
        } else {
            let result = try attempt.result.get()
            #expect(result.rows.count == 2)
            #expect(result.rows == result.verificationRows)
        }
        #expect(attempt.rowSelectionRestored)
        #expect(probe.writes == 2)
    }

    @Test(arguments: [false, true])
    func viewportMovementRetriesSharedControlButNotAXFailure(alias: Bool) throws {
        let f = Self.fixture(rowCount: 3)
        let b = f.builder
        let probe = Probe()
        let rows = f.rows
        let table = f.table
        let cells = rows.map { AXHelpers.getChildren($0, runtime: b.makeAXRuntime())[3] }
        let shared = AXHelpers.getChildren(cells[0], runtime: b.makeAXRuntime())
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        b.setAttribute(table, "AXVisibleRows", Array(rows.prefix(2)))
        let runtime = b.makeLogicRuntime(appElement: f.app, childrenResultHandler: { node in
            guard node == cells[1], !probe.armed else { return nil }
            probe.armed = true
            b.setAttribute(table, "AXVisibleRows", rows)
            if alias { return .success(shared) }
            return .failure(.init(raw: AXError.cannotComplete.rawValue))
        }, setAttributeHandler: nil, performActionHandler: nil)
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        if alias {
            let result = try attempt.result.get()
            #expect(result.rows.count == 3)
            #expect(result.verificationRows == result.rows)
        } else {
            #expect(throws: EventListReadbackCollectorError.contextChanged) { try attempt.result.get() }
        }
        #expect(!attempt.rowSelectionWriteAttempted)
    }

    @Test(arguments: [false, true])
    func viewportMovementDiscardsWindowAndStopsAfterFiveAttempts(repeated: Bool) throws {
        let f = Self.fixture(rowCount: 3)
        let b = f.builder
        let probe = Probe()
        let rows = f.rows
        let table = f.table
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        b.setAttribute(table, "AXVisibleRows", Array(rows.prefix(2)))
        let runtime = b.makeLogicRuntime(appElement: f.app, childrenResultHandler: { node in
            guard node == rows[1] else { return nil }
            probe.reads += 1
            if probe.reads == 1 || repeated {
                b.setAttribute(table, "AXVisibleRows", probe.reads.isMultiple(of: 2) ? Array(rows.prefix(2)) : rows)
            }
            return nil
        }, setAttributeHandler: nil, performActionHandler: nil)
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        if repeated {
            #expect(throws: EventListReadbackCollectorError.contextChanged) { try attempt.result.get() }
            #expect(probe.reads == 5)
        } else {
            let result = try attempt.result.get()
            #expect(result.rows.count == 3)
            #expect(result.verificationRows == result.rows)
            #expect(probe.reads == 3)
        }
        #expect(!attempt.rowSelectionWriteAttempted)
    }

    @Test func paneMetadataDoesNotWalkEventDataForEveryField() throws {
        let f = Self.fixture(rowCount: 2)
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        b.setChildren(f.table, f.rows)
        let probe = Probe()
        let runtime = b.makeLogicRuntime(appElement: f.app, childrenResultHandler: { element in
            if CFEqual(element, f.table) { probe.reads += 1 }
            return nil
        }, setAttributeHandler: nil, performActionHandler: nil)
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        let result = try attempt.result.get()
        #expect(result.rows.count == 2)
        #expect(result.verificationRows.count == 2)
        #expect(probe.reads == 0)
    }

    @Test func aSiblingListWithSixColumnsIsNotTheEventTable() throws {
        let fixture = Self.fixture(decoyHeaderTitles: Self.decoyHeaderTitles)
        let runtime = fixture.builder.makeLogicRuntime(appElement: fixture.app)
        fixture.builder.setAttribute(fixture.eventTab, kAXValueAttribute as String, 1)

        // Binding by column COUNT throws `eventTableAmbiguous(count: 2)` here.
        let seen = try EventListReadbackCollector.observeNoteTable(runtime: runtime)
        #expect(seen.rows.count == 2)
        // The titles it REPORTS are the ones the header carried, not the canonical constants the
        // row keys are minted from — otherwise a harness reading them compares English to English.
        #expect(seen.liveHeaderTitles == Self.headerTitles)
        #expect(seen.rawItemCountText == "2 Events")
        #expect(seen.rawRegionPath == "Region 1")
    }

    @Test(arguments: ["header", "children", "subrole", "title", "readable", "absent", "malformed"])
    func unreadableSiblingCannotProveUniqueEventTable(fault: String) throws {
        let f = Self.fixture(decoyHeaderTitles: Self.headerTitles, hollowRows: [1])
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        let ax = b.makeAXRuntime()
        let sibling = try #require(ax.children(b.element(3)).first {
            $0 != f.table && AXHelpers.getRole($0, runtime: ax) == kAXTableRole as String
        })
        let header: AXUIElement = try #require(AXHelpers.getAttribute(sibling, kAXHeaderAttribute, runtime: ax))
        let button = try #require(ax.children(header).first)
        // The lossy children accessor returns an empty array on transport failure.
        if fault == "children" { b.setChildren(header, []) }
        @Sendable func fails(_ element: AXUIElement, _ key: String) -> Bool {
            (fault == "header" && element == sibling && key == kAXHeaderAttribute as String)
                || (fault == "subrole" && element == button && key == kAXSubroleAttribute as String)
                || (fault == "title" && element == button && key == kAXTitleAttribute as String)
        }
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueHandler: { element, key in
            fails(element, key) ? .some(nil) : nil
        }, attributeValueResultHandler: { element, key in
            if element == sibling, key == kAXHeaderAttribute as String {
                if fault == "absent" { return .failure(.init(raw: AXError.attributeUnsupported.rawValue)) }
                if fault == "malformed" { return .success(NSNumber(value: 1)) }
            }
            return fails(element, key) ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : nil
        }, childrenResultHandler: { element in
            fault == "children" && element == header ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : nil
        })
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        if fault == "absent" {
            let observation = try attempt.result.get()
            #expect(observation.rows.count == 2)
            #expect(probe.writes == 2)
            return
        }
        #expect(throws: EventListReadbackCollectorError.eventTableAmbiguous(count: 2)) {
            _ = try attempt.result.get()
        }
        #expect(!attempt.rowSelectionWriteAttempted)
        #expect(probe.writes == 0)
    }

    @Test func midiSlidersDoNotCoerceBooleansOrRoundFractionalText() throws {
        let f = Self.fixture()
        let runtime = f.builder.makeLogicRuntime(appElement: f.app)
        f.builder.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        let cells = AXHelpers.getChildren(f.rows[0], runtime: runtime.ax)
        for (index, title) in [(4, "Ch"), (5, "Num")] {
            let slider = try #require(AXHelpers.getChildren(cells[index], runtime: runtime.ax).first)
            let inputs: [(Any, Double?)] = [
                (true, nil), (false, nil), ("1.00000000000000001", nil),
                ("1", 1), ("1.00", 1), (1.0, 1), (1, 1), (0, 0),
            ]
            for (input, expected) in inputs {
                f.builder.setAttribute(slider, kAXValueAttribute as String, input)
                let seen = try EventListReadbackCollector.observeNoteTable(runtime: runtime)
                let cell = try #require(seen.rows[0][AXColumnID(id: title)])
                #expect(cell.sliderValue == expected)
            }
        }
    }

    @Test func theProbeRefusesRatherThanSelectingTheEventTab() throws {
        let fixture = Self.fixture()
        let runtime = fixture.builder.makeLogicRuntime(appElement: fixture.app)
        // AXValue 0: the pane is open on some other tab.
        #expect(throws: EventListProbeRefusal.eventTabNotSelected) {
            _ = try EventListReadbackCollector.observeNoteTable(runtime: runtime)
        }
        // ... and it did not press its way there.
        #expect((AXHelpers.getAttribute(fixture.eventTab, kAXValueAttribute as String, runtime: runtime.ax) as Int?) == 0)
        let refusal = EventListProbeRefusal.eventTabNotSelected.description
        #expect(refusal.contains("terminated without changing the Event List"))
        #expect(!refusal.contains("open the Event List"))
        #expect(!refusal.contains("choose the Event tab"))
    }

    @Test func headerMismatchIsRefused() throws {
        let fixture = Self.fixture(headerTitles: ["L", "M", "Position", "Status", "Ch", "Num", "Velocity", "Length/Info"])
        #expect(throws: EventListReadbackCollectorError.headerMismatch(expected: "Val", actual: "Velocity")) {
            try Self.collect(fixture, runtime: Self.toggleEventTabRuntime(fixture))
        }
    }

    @Test func hiddenColumnIsRefusedByName() throws {
        let fixture = Self.fixture(headerTitles: ["L", "M", "Position", "Status", "Ch", "Num", "Length/Info"])
        #expect(throws: EventListReadbackCollectorError.headerMismatch(expected: "Val", actual: "Length/Info")) {
            try Self.collect(fixture, runtime: Self.toggleEventTabRuntime(fixture))
        }
    }

    @Test(arguments: [false, true])
    func hollowRowsAreCompletedBySelectingFirstUnpopulatedRow(delayed: Bool) throws {
        let fixture = Self.fixture(rowCount: 3, hollowRows: [1, 2])
        let counter = SelectionCounter()
        let builder = fixture.builder
        let table = fixture.table
        let rows = fixture.rows
        let fields = fixture.rowFields
        let eventTab = fixture.eventTab
        let probe = Probe()
        let runtime = builder.makeLogicRuntime(
            appElement: fixture.app,
            attributeValueHandler: { element, key in
                guard delayed, counter.writes == 1, CFEqual(element, fields[1].position),
                      key == kAXDescriptionAttribute as String, probe.reads == 0 else { return nil }
                probe.reads += 1
                return .some("" as NSString)
            },
            setAttributeHandler: { element, attribute, value in
                if element == table, attribute == (kAXSelectedRowsAttribute as String) {
                    counter.writes += 1
                    builder.setAttribute(element, attribute, value)
                    let selected: [AXUIElement]? = builder.attributeValue(
                        table,
                        kAXSelectedRowsAttribute as String
                    ) as? [AXUIElement]
                    if let selectedRow = selected?.first,
                       let index = rows.firstIndex(where: { $0 == selectedRow }) {
                        counter.selectedIndices.append(index)
                        if index == 1 {
                            for field in fields {
                                builder.setAttribute(field.position, kAXDescriptionAttribute as String, "1 1 1 1")
                                builder.setAttribute(field.number, kAXValueAttribute as String, 60)
                                builder.setAttribute(field.value, kAXValueDescriptionAttribute as String, "100")
                            }
                        }
                    }
                    return true
                }
                builder.setAttribute(element, attribute, value)
                return true
            },
            performActionHandler: { element, action in
                guard element == eventTab, action == (kAXPressAction as String) else { return true }
                let old = (builder.attributeValue(eventTab, kAXValueAttribute as String) as? Int) ?? 0
                builder.setAttribute(eventTab, kAXValueAttribute as String, old == 0 ? 1 : 0)
                return true
            }
        )

        let evidence = try Self.collect(fixture, runtime: runtime)
        #expect(evidence.harvest.orderedRowKeys.count == 3)
        #expect(evidence.harvest.passA.count == 3)
        #expect(probe.reads == (delayed ? 1 : 0))
        #expect(counter.selectedIndices == [1, 0])
    }

    @Test(arguments: [96, 1_000], [32, 15])
    func publicPartialObserverHarvestsVirtualizedWindowsAcrossTwoIndependentPasses(total: Int, width: Int) throws {
        let fixture = Self.fixture(rowCount: total, hollowRows: Set(width..<total))
        let counter = SelectionCounter()
        let builder = fixture.builder
        let table = fixture.table
        let rows = fixture.rows
        let fields = fixture.rowFields
        let eventTab = fixture.eventTab

        // Adjacent occurrences straddle page boundaries, including rows 31 and 32.
        let positions = rows.indices.map { "1 1 1 \(($0 + 1) / 2 + 1)" }
        for rowIndex in 0..<width {
            builder.setAttribute(fields[rowIndex].position, kAXDescriptionAttribute as String, positions[rowIndex])
            builder.setAttribute(fields[rowIndex].number, kAXValueAttribute as String, 60 + ((rowIndex + 1) / 2 % 12))
            builder.setAttribute(fields[rowIndex].value, kAXValueDescriptionAttribute as String, "100")
        }

        let runtime = builder.makeLogicRuntime(
            appElement: fixture.app,
            setAttributeHandler: { element, attribute, value in
                if element == table, attribute == (kAXSelectedRowsAttribute as String) {
                    counter.writes += 1
                    builder.setAttribute(element, attribute, value)
                    let selected: [AXUIElement]? = builder.attributeValue(
                        table,
                        kAXSelectedRowsAttribute as String
                    ) as? [AXUIElement]
                    if let selectedRow = selected?.first,
                       let index = rows.firstIndex(where: { $0 == selectedRow }) {
                        counter.selectedIndices.append(index)
                        let start = (index / width) * width
                        let visible = start..<min(start + width, rows.count)
                        for rowIndex in rows.indices {
                            if visible.contains(rowIndex) {
                                builder.setAttribute(fields[rowIndex].position, kAXDescriptionAttribute as String, positions[rowIndex])
                                builder.setAttribute(fields[rowIndex].number, kAXValueAttribute as String, 60 + ((rowIndex + 1) / 2 % 12))
                                builder.setAttribute(fields[rowIndex].value, kAXValueDescriptionAttribute as String, "100")
                            } else {
                                builder.removeAttribute(fields[rowIndex].position, kAXDescriptionAttribute as String)
                                builder.removeAttribute(fields[rowIndex].number, kAXValueAttribute as String)
                                builder.removeAttribute(fields[rowIndex].value, kAXValueDescriptionAttribute as String)
                            }
                        }
                    }
                    return true
                }
                builder.setAttribute(element, attribute, value)
                return true
            },
            performActionHandler: { element, action in
                guard element == eventTab, action == (kAXPressAction as String) else { return true }
                let old = (builder.attributeValue(eventTab, kAXValueAttribute as String) as? Int) ?? 0
                builder.setAttribute(eventTab, kAXValueAttribute as String, old == 0 ? 1 : 0)
                return true
            }
        )

        builder.setAttribute(eventTab, kAXValueAttribute as String, 1)
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        let observation = try attempt.result.get()

        #expect(observation.rows.count == total)
        #expect(observation.verificationRows.count == total)
        #expect(observation.rows == observation.verificationRows)
        #expect(attempt.rowSelectionWriteAttempted)
        #expect(attempt.rowSelectionRestored)
        let position = AXColumnID(id: "Position")
        #expect(observation.rows.compactMap { $0[position]?.valueDescription } == positions)
        #expect(observation.rows[31] == observation.rows[32])
        // The second pass starts on the last page and wraps to the beginning.
        // The final selection restores the original row, even for a short last page.
        let pages = Array(stride(from: 0, to: total, by: width))
        let expected = Array(pages.dropFirst()) + Array(pages.dropLast()) + [0]
        #expect(counter.writes == expected.count)
        #expect(counter.selectedIndices == expected)
    }

    private static func arrangeFixture(
        hollow: Bool = false,
        headers: [String] = Self.headerTitles,
        omittedFilter: String? = nil
    ) throws -> Fixture {
        let fixture = fixture(headerTitles: headers, hollowRows: hollow ? [1] : [], omittedFilterTitle: omittedFilter)
        let b = fixture.builder
        let window = try #require(AXLogicProElements.mainWindow(runtime: b.makeLogicRuntime(appElement: fixture.app)))
        b.setFrame(window, x: 0, y: 0, width: 1200, height: 400)
        b.setAttribute(window, kAXDocumentAttribute as String, "file:///Fixture.logicx")
        b.setAttribute(fixture.eventTab, kAXValueAttribute as String, 1)
        func node(_ id: Int, _ role: String, _ description: String = "") -> AXUIElement {
            let element = b.element(id)
            b.setNamedContainer(element, role: role, description: description, x: 10, y: 100, width: 80, height: 40)
            return element
        }
        let rail = node(5000, kAXGroupRole, "Track Headers")
        let header = node(5001, kAXLayoutItemRole, "Piano")
        let content = node(5002, kAXGroupRole, "Tracks contents")
        let area = node(5003, kAXLayoutAreaRole, "Piano")
        let item = node(5004, kAXLayoutItemRole, "Region 1")
        b.setAttribute(content, kAXWindowAttribute as String, window)
        b.setAttribute(item, kAXHelpAttribute as String, "Region starts at 1 bars and ends at 2 bars, MIDI region.")
        b.setAttribute(item, kAXSelectedAttribute as String, true)
        b.setAttribute(area, kAXSelectedChildrenAttribute as String, [item])
        b.setChildren(content, [area])
        b.setChildren(area, [item])
        b.setChildren(rail, [header])
        let scroll = node(5005, kAXScrollAreaRole)
        let headerSplit = node(5006, kAXSplitGroupRole)
        let split = node(5007, kAXSplitGroupRole)
        let sibling = node(5008, kAXSplitGroupRole)
        let legend = node(5009, kAXGroupRole)
        let show = node(5010, kAXCheckBoxRole, "Show/Hide Hidden Tracks")
        b.setAttribute(show, kAXWindowAttribute as String, window)
        b.setAttribute(show, kAXValueAttribute as String, 1)
        b.setChildren(scroll, [rail])
        let workspace = node(5012, kAXScrollAreaRole)
        let vertical = node(5013, kAXScrollBarRole)
        let horizontal = node(5014, kAXScrollBarRole)
        for (bar, orientation) in [(vertical, kAXVerticalOrientationValue), (horizontal, kAXHorizontalOrientationValue)] {
            b.setAttribute(bar, kAXOrientationAttribute as String, orientation as String)
            b.setAttribute(bar, kAXEnabledAttribute as String, false)
            b.setAttribute(bar, kAXValueAttribute as String, 0)
            b.setAttribute(bar, kAXWindowAttribute as String, window)
        }
        b.setChildren(workspace, [content, horizontal, vertical])
        b.setChildren(headerSplit, [scroll, workspace])
        b.setChildren(split, [headerSplit, sibling])
        b.setChildren(sibling, [legend])
        b.setChildren(legend, [show])
        // The radio group and the Event pane are siblings on the measured window.
        let tabs = node(5015, kAXRadioGroupRole)
        let pane = b.element(3)
        b.setChildren(pane, b.makeAXRuntime().children(pane).filter { !CFEqual($0, fixture.eventTab) })
        b.setChildren(tabs, [fixture.eventTab])
        b.setChildren(window, [split, tabs, pane])
        return fixture
    }

    private static func rename(_ fixture: Fixture, to name: String) throws {
        let b = fixture.builder
        let text = try #require(b.makeAXRuntime().children(b.element(3)).first {
            b.attributeValue($0, kAXHelpAttribute as String) as? String == "Region Path"
        })
        b.setAttribute(b.element(5004), kAXDescriptionAttribute as String, name)
        b.setAttribute(text, kAXValueAttribute as String, name)
    }

    @Test(arguments: ["children", "role", "description", "malformed", "duplicate", "unnamed"])
    func incompleteWindowWalkCannotEstablishUniqueEventPane(fault: String) throws {
        let f = try Self.arrangeFixture(hollow: true)
        let b = f.builder
        let window = b.element(2), wrapper = b.element(5030), sibling = b.element(5031)
        b.setRole(wrapper, kAXGroupRole as String)
        b.setRole(sibling, kAXGroupRole as String)
        b.setAttribute(sibling, kAXDescriptionAttribute as String, "Event")
        b.setChildren(window, b.makeAXRuntime().children(window) + [wrapper])
        // The lossy children accessor returns [] on a failed read.
        b.setChildren(wrapper, fault == "children" ? [] : [sibling])
        let probe = Probe()
        @Sendable func affected(_ element: AXUIElement, _ key: String) -> Bool {
            guard element == sibling else { return false }
            if fault == "role" { return key == kAXRoleAttribute as String }
            return fault != "duplicate" && key == kAXDescriptionAttribute as String
        }
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueHandler: { element, key in
            affected(element, key) ? .some(nil) : nil
        }, attributeValueResultHandler: { element, key in
            guard affected(element, key) else { return nil }
            if fault == "malformed" { return .success(NSNumber(value: 1)) }
            let status: AXError = fault == "unnamed" ? .attributeUnsupported : .cannotComplete
            return .failure(.init(raw: status.rawValue))
        }, childrenResultHandler: { element in
            fault == "children" && element == wrapper ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : nil
        })
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        if fault == "unnamed" {
            let observation = try attempt.result.get()
            #expect(observation.rows.count == 2)
            #expect(probe.writes == 2)
            return
        }
        #expect(throws: EventListReadbackCollectorError.eventTableNotFound) {
            _ = try attempt.result.get()
        }
        #expect(!attempt.rowSelectionWriteAttempted)
        #expect(probe.writes == 0)
    }

    @Test(arguments: ["timeout", "malformed", "absent", "named", "duplicate"])
    func competingEventTabRequiresReadableIdentity(fault: String) throws {
        let f = try Self.arrangeFixture(hollow: true)
        let b = f.builder
        let other = b.element(5030)
        b.setRole(other, kAXRadioButtonRole as String)
        b.setAttribute(other, kAXTitleAttribute as String, fault == "named" ? "Other" : "")
        if fault == "duplicate" { b.setAttribute(other, kAXDescriptionAttribute as String, "Event") }
        b.setChildren(b.element(5015), [f.eventTab, other])
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueResultHandler: { element, key in
            guard element == other, key == kAXDescriptionAttribute as String, fault != "duplicate" else { return nil }
            if fault == "malformed" { return .success(NSNumber(value: 1)) }
            let status: AXError = fault == "absent" ? .noValue : .cannotComplete
            return .failure(.init(raw: status.rawValue))
        })
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        if fault == "absent" || fault == "named" {
            let observation = try attempt.result.get()
            #expect(observation.rows.count == 2)
            #expect(probe.writes == 2)
            return
        }
        let expected: EventListReadbackCollectorError = fault == "duplicate"
            ? .eventTabAmbiguous(count: 2) : .eventTabStateUnavailable
        #expect(throws: expected) { _ = try attempt.result.get() }
        #expect(!attempt.rowSelectionWriteAttempted)
        #expect(probe.writes == 0)
    }

    @Test func unrelatedProjectCannotSupplyTheOnlyEventTable() throws {
        let f = try Self.arrangeFixture()
        let b = f.builder
        let other = b.element(5020)
        b.setRole(other, kAXWindowRole as String)
        b.setAttribute(other, kAXDocumentAttribute as String, "file:///Other.logicx")
        b.setChildren(b.element(2), [b.element(5007), b.element(5015)])
        b.setChildren(other, [b.element(3)])
        b.setChildren(f.app, [b.element(2), other])
        let runtime = b.makeLogicRuntime(appElement: f.app)
        #expect(throws: EventListReadbackCollectorError.eventTableNotFound) {
            _ = try EventListReadbackCollector.observeNoteTable(runtime: runtime)
        }
        #expect(throws: (any Error).self) { _ = try SelectedRegionEventListReader.readProduction(runtime: runtime) }
        #expect(b.setCalls.isEmpty)
    }

    @Test(arguments: [false, true])
    func tabbedWorkspaceWithSameNamedRegionCannotAuthorizeRead(hollow: Bool) throws {
        let f = try Self.arrangeFixture(hollow: hollow)
        let b = f.builder
        let tabs = b.element(5020), content = b.element(5021), lane = b.element(5022), item = b.element(5023)
        b.setRole(tabs, kAXTabGroupRole as String)
        b.setNamedContainer(content, role: kAXGroupRole, description: "Tracks contents",
                            x: 0, y: 200, width: 600, height: 60)
        b.setNamedContainer(lane, role: kAXLayoutAreaRole, description: "Piano",
                            x: 0, y: 200, width: 600, height: 60)
        b.setNamedContainer(item, role: kAXLayoutItemRole, description: "Region 1",
                            x: 10, y: 200, width: 80, height: 40)
        b.setAttribute(item, kAXHelpAttribute as String, "Region starts at 3 bars and ends at 4 bars, MIDI region.")
        b.setAttribute(item, kAXSelectedAttribute as String, false)
        b.setAttribute(lane, kAXSelectedChildrenAttribute as String, [AXUIElement]())
        b.setChildren(lane, [item])
        b.setChildren(content, [lane])
        b.setChildren(tabs, [content])
        let window = b.element(2)
        b.setChildren(window, b.makeAXRuntime().children(window) + [tabs])
        let runtime = b.makeLogicRuntime(appElement: f.app)
        #expect(throws: SelectedRegionEventListReader.Refusal.selectionUnreadable) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        #expect(b.setCalls.isEmpty)
    }

    @Test func emptyFlagsRequireEveryHeaderLane() throws {
        let f = try Self.arrangeFixture(hollow: true)
        let b = f.builder
        b.setAttribute(b.element(5004), kAXSelectedAttribute as String, false)
        b.setAttribute(b.element(5003), kAXSelectedChildrenAttribute as String, [AXUIElement]())
        let runtime = b.makeLogicRuntime(appElement: f.app)
        #expect(throws: SelectedRegionEventListReader.Refusal.noRegionSelected) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        let second = b.element(5020)
        b.setNamedContainer(second, role: kAXLayoutItemRole, description: "Bass",
                            x: 10, y: 180, width: 80, height: 40)
        b.setChildren(b.element(5000), [b.element(5001), second])
        #expect(throws: SelectedRegionEventListReader.Refusal.selectionScopeIncomplete) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        #expect(b.setCalls.isEmpty)
    }

    @Test func offscreenUnselectedRegionDoesNotBlockSelectedItem() throws {
        let f = try Self.arrangeFixture()
        let b = f.builder
        let item = b.element(5020)
        b.setNamedContainer(item, role: kAXLayoutItemRole, description: "Other",
                            x: 1600, y: 100, width: 80, height: 40)
        b.setAttribute(item, kAXHelpAttribute as String, "Region starts at 8 bars and ends at 9 bars, MIDI region.")
        b.setAttribute(item, kAXSelectedAttribute as String, false)
        b.setChildren(b.element(5003), [b.element(5004), item])
        let runtime = b.makeLogicRuntime(appElement: f.app)
        let read = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        #expect(read.selectedRegionObservation.name == "Region 1")
        #expect(read.rawRows.count == 2)
        #expect(b.setCalls.isEmpty)
    }

    @Test(arguments: [false, true])
    func tableCellFailuresDoNotEraseTheArrangeWorkspace(failed: Bool) throws {
        let f = try Self.arrangeFixture()
        let b = f.builder
        let row = b.element(5050), cell = b.element(5051)
        b.setRole(row, kAXRowRole as String)
        b.setRole(cell, kAXCellRole as String)
        b.setChildren(f.table, [row])
        b.setChildren(row, [cell])
        let runtime = b.makeLogicRuntime(appElement: f.app, childrenResultHandler: { element in
            guard CFEqual(element, cell) else { return nil }
            return .failure(.init(raw: (failed ? AXError.failure : .noValue).rawValue))
        }, setAttributeHandler: nil, performActionHandler: nil)
        if failed {
            // Workspace discovery excludes table contents. The independent header census
            // still reports incomplete coverage on a genuine traversal failure.
            #expect(throws: SelectedRegionEventListReader.Refusal.selectionScopeIncomplete) {
                _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            }
        } else {
            let result = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            let body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(result)))
            #expect(try #require(body["event_list_owner_proven"] as? Bool))
        }
        #expect(b.setCalls.isEmpty)
    }

    @Test(arguments: ["offscreen", "visible", "unknown", "foreign", "timeout"])
    func onlyIdentifiedVirtualEventCellsAreOutsideTheHeaderCensus(mode: String) throws {
        let f = try Self.arrangeFixture(hollow: true)
        let b = f.builder
        let row = f.rows[1]
        let cell = AXHelpers.getChildren(row, runtime: b.makeAXRuntime())[2]
        b.setRole(row, kAXRowRole as String)
        b.setRole(cell, kAXCellRole as String)
        b.setChildren(f.table, [row])
        if mode != "unknown" {
            let visible = mode == "foreign" ? [b.element(5099)] : mode == "visible" ? f.rows : [f.rows[0]]
            b.setAttribute(f.table, "AXVisibleRows", visible)
        }
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueHandler: { element, key in
            guard mode == "offscreen", element == f.table, key == "AXVisibleRows", probe.writes == 1 else { return nil }
            return .some(f.rows as NSArray)
        }, childrenResultHandler: { element in
            guard CFEqual(element, cell), probe.writes == 0 else { return nil }
            return .failure(.init(raw: (mode == "timeout" ? AXError.cannotComplete : .failure).rawValue))
        })
        let window = try #require(AXLogicProElements.mainWindow(runtime: runtime))
        if case .read = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime, insideTables: true) {
            Issue.record("The event reader's own header census must retain the cell failure")
        }
        guard case .read = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime) else {
            Issue.record("An ordinary track query does not enter a table, so its cells cannot fail it"); return
        }
        if mode == "offscreen" {
            let result = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            #expect(result.rawRows.count == 2)
            #expect(result.rowSelectionRestored)
            #expect(probe.writes == 2)
        } else {
            #expect(throws: SelectedRegionEventListReader.Refusal.selectionScopeIncomplete) {
                _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            }
            #expect(probe.writes == 0)
        }
    }

    @Test(arguments: ["changed", "unchanged", "unknown"])
    func failedRestoreStillReportsVisibleRows(expected: String) throws {
        let f = try Self.arrangeFixture(hollow: true)
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, failRestore: true, attributeValueHandler: { element, key in
            guard CFEqual(element, f.table), key == "AXVisibleRows" else { return nil }
            if probe.writes == 1 { return .some(f.rows as NSArray) }
            if probe.writes < 2 { return .some([f.rows[0]] as NSArray) }
            if expected == "unknown" { return .some(nil) }
            return .some([f.rows[expected == "changed" ? 1 : 0]] as NSArray)
        })
        let failure = try #require(throws: SelectedRegionEventListReader.ReadAttemptFailure.self) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        let body = try #require(sharedJSONObject(SelectedRegionEventListReader.refusalJSON(failure)))
        #expect(!failure.rowSelectionRestored)
        #expect(probe.writes == 2)
        #expect(body["visible_rows_after_read"] as? String == expected)
    }

    @Test(arguments: ["changed", "unchanged", "unknown"])
    func restoringSelectionDoesNotProveVisibleRowsWereRestored(expected: String) throws {
        let f = try Self.arrangeFixture(hollow: true)
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueHandler: { element, key in
            guard CFEqual(element, f.table), key == "AXVisibleRows" else { return nil }
            if probe.writes == 1 { return .some(f.rows as NSArray) }
            if probe.writes == 0 { return .some([f.rows[0]] as NSArray) }
            if expected == "unknown" { return .some(nil) }
            return .some([f.rows[expected == "changed" ? 1 : 0]] as NSArray)
        })
        let result = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        let body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(result)))
        #expect(result.rowSelectionRestored)
        #expect(body["visible_rows_after_read"] as? String == expected)
    }

    @Test(arguments: [1, 2])
    func driftingPagedReadsReportChangedRowsAndViewport(firstChangedRead: Int) throws {
        let f = try Self.arrangeFixture(hollow: true)
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueHandler: { element, key in
            if CFEqual(element, f.table), key == "AXVisibleRows" {
                if probe.writes == 1 { return .some(f.rows as NSArray) }
                return .some([f.rows[probe.writes == 0 ? 0 : 1]] as NSArray)
            }
            if CFEqual(element, f.rowFields[0].number), key == kAXValueAttribute as String {
                defer { probe.reads += 1 }
                return .some(NSNumber(value: probe.reads < firstChangedRead ? 60 : 61))
            }
            return nil
        })
        let failure = try #require(throws: SelectedRegionEventListReader.ReadAttemptFailure.self) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        let body = try #require(sharedJSONObject(SelectedRegionEventListReader.refusalJSON(failure)))
        #expect(body["reason"] as? String == "event_rows_changed_during_collection")
        #expect(body["visible_rows_after_read"] as? String == "changed")
        #expect(failure.rowSelectionRestored)
        #expect(probe.writes == 2)
        #expect(body["raw_rows"] == nil)
        #expect(body["region_ref"] == nil)
    }

    @Test func childlessStructuralGroupDiffersFromUnreadableWorkspace() throws {
        let f = try Self.arrangeFixture()
        let b = f.builder
        let group = b.element(5020), window = b.element(2)
        b.setRole(group, kAXGroupRole as String)
        b.setChildren(window, b.makeAXRuntime().children(window) + [group])
        func read(_ status: AXError) throws -> SelectedRegionEventListReader.PartialRead {
            let runtime = b.makeLogicRuntime(appElement: f.app, childrenResultHandler: { element in
                guard CFEqual(element, group) else { return nil }
                return .failure(.init(raw: status.rawValue))
            }, setAttributeHandler: nil, performActionHandler: nil)
            return try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        #expect(throws: SelectedRegionEventListReader.Refusal.selectionUnreadable) {
            _ = try read(.cannotComplete)
        }
        for status in [AXError.noValue, .attributeUnsupported] {
            let result = try read(status)
            let body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(result)))
            #expect(try #require(body["event_list_owner_proven"] as? Bool))
        }
        #expect(b.setCalls.isEmpty)
    }

    @Test(arguments: [false, true])
    func failedConfirmationCannotClaimALaterUserSelection(legacy: Bool) throws {
        let f = try Self.arrangeFixture(hollow: true)
        let b = f.builder
        let counter = SelectionCounter()
        let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, key in
            if element == f.table, key == kAXSelectedRowsAttribute as String,
               counter.writes == 1, counter.selectedIndices.isEmpty {
                // The setter did nothing. After this failed confirmation the user selects row 1.
                counter.selectedIndices.append(0)
                b.setAttribute(f.table, key, [f.rows[1]])
                return .some([f.rows[0]] as NSArray)
            }
            return nil
        }, setAttributeHandler: { element, key, value in
            counter.writes += 1
            if counter.writes > 1 { b.setAttribute(element, key, value) }
            return true
        }, performActionHandler: { _, _ in true })
        if legacy {
            #expect(throws: EventListReadbackCollectorError.rowSelectionRestorationFailed(primary: .contextChanged)) {
                _ = try Self.collect(f, runtime: runtime)
            }
        } else {
            let failure = try #require(throws: SelectedRegionEventListReader.ReadAttemptFailure.self) {
                _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            }
            #expect(failure.refusal == .eventListObservationUnavailable)
            #expect(failure.rowSelectionWriteAttempted)
            #expect(!failure.rowSelectionRestored)
        }
        #expect(counter.selectedIndices == [0])
        #expect(counter.writes == 1)
        let selected = try #require(b.attributeValue(f.table, kAXSelectedRowsAttribute as String) as? [AXUIElement])
        #expect(selected == [f.rows[1]])
    }

    @Test func unboundReadCannotQualifyEvenRestoredSelectionWrites() throws {
        let f = try Self.arrangeFixture()
        let b = f.builder
        b.setAttribute(b.element(5010), kAXValueAttribute as String, 0)
        let result = try SelectedRegionEventListReader.readProduction(runtime: b.makeLogicRuntime(appElement: f.app))
        var body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(result)))
        #expect(!(try #require(body["event_list_owner_proven"] as? Bool)))
        #expect(try #require(body["row_selection_restored"] as? Bool))
        let oracle = try #require(SemanticOracleTable.byOperationID[.midiReadSelectedRegionEvents])
        let empty = Data("{}".utf8)
        for attempted in [false, true] {
            body["write_attempted"] = attempted
            body["row_selection_write_attempted"] = attempted
            let data = try JSONSerialization.data(withJSONObject: body)
            let accepted = try #require(oracle.evaluate(responseData: data, readbackData: empty) as Bool?)
            #expect(accepted == !attempted)
        }
    }

    @Test func acknowledgedTabPressIsRestoredAfterTransientConfirmationFailure() throws {
        let f = Self.fixture()
        let b = f.builder
        let counter = SelectionCounter()
        let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueResultHandler: { element, key in
            guard element == f.eventTab, key == kAXValueAttribute as String, counter.writes == 1,
                  counter.selectedIndices.isEmpty else { return nil }
            counter.selectedIndices.append(1)
            return .failure(.init(raw: AXError.cannotComplete.rawValue))
        }, setAttributeHandler: nil, performActionHandler: { element, action in
            guard element == f.eventTab, action == kAXPressAction as String else { return false }
            counter.writes += 1
            b.setAttribute(element, kAXValueAttribute as String, counter.writes % 2)
            return true
        })
        #expect(throws: EventListReadbackCollectorError.eventTabStateUnavailable) {
            _ = try Self.collect(f, runtime: runtime)
        }
        #expect(counter.selectedIndices == [1])
        #expect(counter.writes == 2)
        #expect(b.attributeValue(f.eventTab, kAXValueAttribute as String) as? Int == 0)
        #expect(b.setCalls.isEmpty)
    }

    @Test(arguments: [false, true])
    func competingWorkspaceCannotMintAnOwner(hollow: Bool) throws {
        let f = try Self.arrangeFixture(hollow: hollow)
        let b = f.builder
        let extra = b.element(5020)
        b.setNamedContainer(extra, role: kAXGroupRole, description: "Tracks contents",
                            x: 10, y: 200, width: 80, height: 40)
        let window = b.element(2)
        b.setChildren(window, b.makeAXRuntime().children(window) + [extra])
        let runtime = b.makeLogicRuntime(appElement: f.app)
        #expect(throws: SelectedRegionEventListReader.Refusal.selectionUnreadable) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        #expect(b.setCalls.isEmpty)
    }

    @Test(arguments: [false, true])
    func enabledOrMalformedScrollbarsCannotMintAnOwner(hollow: Bool) throws {
        let faults: [(Int, String, Any)] = [
            (5013, kAXEnabledAttribute, true), (5014, kAXEnabledAttribute, true),
            (5013, kAXEnabledAttribute, 0), (5014, kAXEnabledAttribute, 0),
            (5013, kAXValueAttribute, false), (5014, kAXValueAttribute, true),
        ]
        for (id, key, value) in faults {
            let f = try Self.arrangeFixture(hollow: hollow)
            let b = f.builder
            b.setAttribute(b.element(id), key, value)
            let runtime = b.makeLogicRuntime(appElement: f.app)
            if hollow {
                let failure = try #require(throws: SelectedRegionEventListReader.ReadAttemptFailure.self) {
                    _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
                }
                #expect(failure.refusal == .eventListObservationUnavailable)
                #expect(!failure.rowSelectionWriteAttempted)
                #expect(failure.rowSelectionRestored)
            } else {
                let result = try SelectedRegionEventListReader.readProduction(runtime: runtime)
                let body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(result)))
                #expect((body["raw_rows"] as? [Any])?.count == 2)
                #expect(body["region_ref"] == nil)
                #expect(!(try #require(body["event_list_owner_proven"] as? Bool)))
                #expect(!(try #require(body["row_selection_write_attempted"] as? Bool)))
            }
            #expect(b.setCalls.isEmpty)
        }
    }

    private enum VisibilityChange: CaseIterable, Sendable {
        case detachRail, detachLegend, detachSplit, hideTracks

        func apply(to fixture: Fixture) {
            let b = fixture.builder
            // Detached controls still answer through their stale parent links.
            switch self {
            case .detachRail: b.setChildren(b.element(5005), [])
            case .detachLegend: b.setChildren(b.element(5008), [])
            case .detachSplit: b.setChildren(b.element(5007), [b.element(5006)])
            case .hideTracks: b.setAttribute(b.element(5010), kAXValueAttribute as String, 0)
            }
        }
    }

    @Test(arguments: VisibilityChange.allCases)
    private func changedTrackVisibilityCannotProveAnEmptySelection(change: VisibilityChange) throws {
        let f = try Self.arrangeFixture()
        let b = f.builder
        b.setAttribute(b.element(5004), kAXSelectedAttribute as String, false)
        b.setAttribute(b.element(5003), kAXSelectedChildrenAttribute as String, [AXUIElement]())
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueHandler: { element, key in
            if CFEqual(element, b.element(5013)), key == kAXValueAttribute as String {
                change.apply(to: f)
                probe.armed = true
            }
            return nil
        })
        #expect(throws: SelectedRegionEventListReader.Refusal.selectionUnreadable) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        #expect(probe.armed)
        #expect(probe.writes == 0)
    }

    @Test(arguments: VisibilityChange.allCases)
    private func changedTrackVisibilityCannotAuthorizeRowSelection(change: VisibilityChange) throws {
        for sample in 1...8 {
            let f = try Self.arrangeFixture(hollow: true)
            let b = f.builder
            let probe = Probe()
            let runtime = Self.materializingRuntime(f, probe: probe, violates: { probe.armed },
                                                    attributeValueHandler: { element, key in
                guard CFEqual(element, b.element(5013)), key == kAXValueAttribute as String else { return nil }
                probe.reads += 1
                if probe.reads == sample {
                    change.apply(to: f)
                    probe.armed = true
                }
                return nil
            })
            let result = try? SelectedRegionEventListReader.readProduction(runtime: runtime)
            #expect(probe.violations == 0)
            if probe.armed { #expect(result == nil) }
        }
    }

    @Test func offTreeSelectionCannotMeanAnEmptySelection() throws {
        let f = try Self.arrangeFixture()
        let b = f.builder
        b.setAttribute(b.element(5004), kAXSelectedAttribute as String, false)
        b.setAttribute(b.element(5003), kAXSelectedChildrenAttribute as String, [b.element(5022)])
        let runtime = b.makeLogicRuntime(appElement: f.app)
        #expect(throws: SelectedRegionEventListReader.Refusal.selectionUnreadable) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
    }

    @Test func editableNameCannotOverrideRegionHelp() throws {
        for name in ["Drummer", "Session Player", "세션 플레이어"] {
            let f = try Self.arrangeFixture()
            try Self.rename(f, to: name)
            let runtime = f.builder.makeLogicRuntime(appElement: f.app)
            let result = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            #expect(result.selectedRegionObservation.kind == "midi")
            let body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(result)))
            #expect(try #require(body["event_list_owner_proven"] as? Bool))
        }
    }

    @Test(arguments: [false, true])
    func exactRegionNameMustSurviveRowSampling(hollow: Bool) throws {
        let f = try Self.arrangeFixture(hollow: hollow)
        let b = f.builder
        try Self.rename(f, to: "Caf\u{e9}")
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueHandler: { element, key in
            if CFEqual(element, f.rowFields[0].number), key == kAXValueAttribute as String {
                // Only Arrange changes. The Event List still reports the opening name.
                b.setAttribute(b.element(5004), kAXDescriptionAttribute as String, "Cafe\u{301}")
                probe.armed = true
            }
            return nil
        })
        let failure = try #require(throws: SelectedRegionEventListReader.ReadAttemptFailure.self) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        #expect(failure.refusal == .selectionChanged)
        #expect(!failure.rowSelectionWriteAttempted)
        #expect(probe.armed)
        #expect(probe.writes == 0)
    }

    @Test func aChangedRowSelectionIsNeverOurCleanup() throws {
        for legacy in [false, true] {
            let f = try Self.arrangeFixture()
            let b = f.builder
            let counter = SelectionCounter()
            let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, key in
                if element == f.rowFields[0].number && key == kAXValueAttribute as String {
                    b.setAttribute(f.table, kAXSelectedRowsAttribute as String, [f.rows[1]])
                }
                return nil
            }, setAttributeHandler: { element, key, value in
                counter.writes += 1
                b.setAttribute(element, key, value)
                return true
            }, performActionHandler: { _, _ in true })
            if legacy {
                #expect(throws: (any Error).self) { _ = try Self.collect(f, runtime: runtime) }
            } else {
                #expect(throws: (any Error).self) { _ = try SelectedRegionEventListReader.readProduction(runtime: runtime) }
            }
            #expect(counter.writes == 0)
            let selection = try #require(b.attributeValue(f.table, kAXSelectedRowsAttribute as String) as? [AXUIElement])
            #expect(selection == [f.rows[1]])
        }
    }

    @Test func materializationRenewsEveryLaneAndSerializesActualWrites() throws {
        for fault in ["none", "lane", "row"] {
            let f = try Self.arrangeFixture(hollow: true)
            let b = f.builder
            let extra = b.element(5011)
            b.setRole(extra, kAXLayoutAreaRole as String)
            b.setAttribute(extra, kAXSelectedChildrenAttribute as String, [AXUIElement]())
            b.setChildren(b.element(5002), [b.element(5003), extra])
            let counter = SelectionCounter()
            let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, key in
                if element == f.rowFields[0].number && key == kAXValueAttribute as String {
                    if fault == "lane" {
                        b.setAttribute(extra, kAXSelectedChildrenAttribute as String, [b.element(5044)])
                    } else if fault == "row" && counter.writes == 1 {
                        b.setAttribute(f.table, kAXSelectedRowsAttribute as String, [AXUIElement]())
                    }
                }
                return nil
            }, setAttributeHandler: { element, key, value in
                counter.writes += 1
                b.setAttribute(element, key, value)
                let field = f.rowFields[1]
                b.setAttribute(field.position, kAXDescriptionAttribute as String, "1 1 1 1")
                b.setAttribute(field.number, kAXValueAttribute as String, 60)
                b.setAttribute(field.value, kAXValueDescriptionAttribute as String, "100")
                return true
            }, performActionHandler: { _, _ in true })
            if fault != "none" {
                #expect(throws: (any Error).self) { _ = try SelectedRegionEventListReader.readProduction(runtime: runtime) }
                #expect(counter.writes == (fault == "lane" ? 0 : 1))
                continue
            }
            let result = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            #expect(counter.writes == 2)
            let oracle = try #require(SemanticOracleTable.byOperationID[.midiReadSelectedRegionEvents])
            let data = Data(SelectedRegionEventListReader.responseJSON(result).utf8)
            let empty = Data("{}".utf8)
            let valid = try #require(oracle.evaluate(responseData: data, readbackData: empty) as Bool?)
            #expect(valid)
            var body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            body["write_attempted"] = false
            let inconsistent = try JSONSerialization.data(withJSONObject: body)
            let contradiction = try #require(oracle.evaluate(responseData: inconsistent, readbackData: empty) as Bool?)
            #expect(!contradiction)
            body["row_selection_write_attempted"] = false
            body["row_selection_restored"] = false
            let unconfirmed = try JSONSerialization.data(withJSONObject: body)
            let unrestored = try #require(oracle.evaluate(responseData: unconfirmed, readbackData: empty) as Bool?)
            #expect(!unrestored)
        }
    }

    /// An area beyond the rail with no child and no selection is empty space, whatever its
    /// description read answers. Logic 13 answers -25201 for it; the population proof holds.
    @Test(arguments: [AXError.illegalArgument, .cannotComplete, .failure], [false, true])
    func emptyAreasBeyondTheRailAreEmptySpaceWhateverTheirDescription(error: AXError, hollow: Bool) throws {
        let f = try Self.arrangeFixture(hollow: hollow)
        let b = f.builder
        let tail = b.element(5011)
        b.setChildren(tail, [])
        b.setRole(tail, kAXLayoutAreaRole as String)
        b.setAttribute(tail, kAXSelectedChildrenAttribute as String, [AXUIElement]())
        b.setChildren(b.element(5002), [b.element(5003), tail])
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueResultHandler: { element, key in
            guard CFEqual(element, tail), key == kAXDescriptionAttribute as String else { return nil }
            return .failure(.init(raw: error.rawValue))
        }, childrenResultHandler: { element in
            guard CFEqual(element, tail) else { return nil }
            return .failure(.init(raw: AXError.noValue.rawValue))
        })
        let result = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        let body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(result)))
        #expect((body["raw_rows"] as? [Any])?.count == 2)
        #expect(try #require(body["event_list_owner_proven"] as? Bool))
        _ = try #require(body["region_ref"] as? String)
        #expect(probe.writes == (hollow ? 2 : 0))

        // The same area cannot stand in for a track.
        b.setChildren(b.element(5002), [tail, b.element(5003)])
        #expect(throws: SelectedRegionEventListReader.Refusal.regionBindingUnavailable) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        // An empty selection on this single page is a proven empty selection.
        b.setChildren(b.element(5002), [b.element(5003), tail])
        b.setAttribute(b.element(5004), kAXSelectedAttribute as String, false)
        b.setAttribute(b.element(5003), kAXSelectedChildrenAttribute as String, [AXUIElement]())
        #expect(throws: SelectedRegionEventListReader.Refusal.noRegionSelected) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        // A readable track label beyond the rail is a lane without a header, not empty space.
        b.setAttribute(b.element(5004), kAXSelectedAttribute as String, true)
        b.setAttribute(b.element(5003), kAXSelectedChildrenAttribute as String, [b.element(5004)])
        let labelled = b.makeLogicRuntime(appElement: f.app, attributeValueResultHandler: { element, key in
            guard CFEqual(element, tail), key == kAXDescriptionAttribute as String else { return nil }
            return .success("Bass" as NSString)
        }, childrenResultHandler: { element in
            CFEqual(element, tail) ? .failure(.init(raw: AXError.noValue.rawValue)) : nil
        }, setAttributeHandler: nil, performActionHandler: nil)
        #expect(throws: SelectedRegionEventListReader.Refusal.regionBindingUnavailable) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: labelled)
        }
    }

    @Test(arguments: [false, true])
    func missingLaneValueCannotHideAnUnknownOrPositiveCount(populated: Bool) throws {
        let f = try Self.arrangeFixture(hollow: true)
        let b = f.builder
        let tail = b.element(5011)
        b.setRole(tail, kAXLayoutAreaRole as String)
        b.setAttribute(tail, kAXSelectedChildrenAttribute as String, [AXUIElement]())
        if populated { b.setChildren(tail, [b.element(5099)]) }
        b.setChildren(b.element(5002), [b.element(5003), tail])
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, childrenResultHandler: { element in
            guard CFEqual(element, tail) else { return nil }
            return .failure(.init(raw: AXError.noValue.rawValue))
        })
        #expect(throws: SelectedRegionEventListReader.Refusal.selectionUnreadable) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        #expect(probe.writes == 0)
    }

    @Test func emptyLaneWithoutChildrenDiffersFromAReadFailure() throws {
        let fixture = try Self.arrangeFixture()
        let b = fixture.builder
        let empty = b.element(5011)
        b.setChildren(empty, [])
        b.setRole(empty, kAXLayoutAreaRole as String)
        b.setAttribute(empty, kAXSelectedChildrenAttribute as String, [AXUIElement]())
        b.setChildren(b.element(5002), [b.element(5003), empty])
        func read(_ failure: AXError) throws -> SelectedRegionEventListReader.PartialRead {
            let runtime = b.makeLogicRuntime(
                appElement: fixture.app,
                childrenResultHandler: { element in
                    guard CFEqual(element, b.element(5011)) else { return nil }
                    return .failure(.init(raw: failure.rawValue))
                },
                setAttributeHandler: nil, performActionHandler: nil
            )
            return try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        let result = try read(.noValue)
        let body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(result)))
        let owner = try #require(body["event_list_owner_proven"] as? Bool)
        #expect(owner)
        #expect(throws: (any Error).self) { _ = try read(.cannotComplete) }
        b.setAttribute(empty, kAXSelectedChildrenAttribute as String, [b.element(5004)])
        #expect(throws: (any Error).self) { _ = try read(.noValue) }
    }

    @Test(arguments: ["1 2 1 1 ", "1  2 1 1", "1 2 1 1  ", "1 2 1 1 x", "01:00:00:00.00"])
    func positionKeepsOriginalDisplayAndAcceptsOnlyMeasuredPadding(position: String) throws {
        let f = try Self.arrangeFixture()
        f.builder.setAttribute(f.rowFields[0].position, kAXDescriptionAttribute as String, position)
        let runtime = f.builder.makeLogicRuntime(appElement: f.app)
        let result = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        let body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(result)))
        let rows = try #require(body["raw_rows"] as? [[String: [String: Any]]])
        let cell = try #require(rows[0]["Position"])
        #expect(cell["value_description"] as? String == position)
        if position == "1 2 1 1 " {
            #expect(cell["group_slider_values"] as? [Int] == [1, 2, 1, 1])
        } else {
            #expect(cell["group_slider_values"] == nil)
        }
        #expect(!(try #require(body["canonical_notes_complete"] as? Bool)))
    }

    @Test(arguments: ["9007199254740993", "9223372036854775807", "9223372036854775808"])
    func displayedTimingNeverRoundsIntoAnotherInteger(digits: String) throws {
        let f = try Self.arrangeFixture()
        let b = f.builder
        let runtime = b.makeLogicRuntime(appElement: f.app)
        let cells = AXHelpers.getChildren(f.rows[0], runtime: runtime.ax)
        let length = try #require(AXHelpers.getChildren(cells[7], runtime: runtime.ax).first)
        let positionText = digits + " 1 1 1"
        let lengthText = "0 1 0 " + digits
        b.setAttribute(f.rowFields[0].position, kAXDescriptionAttribute as String, positionText)
        b.setAttribute(length, kAXDescriptionAttribute as String, lengthText)
        let result = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        let body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(result)))
        let rows = try #require(body["raw_rows"] as? [[String: [String: Any]]])
        let probe = MainEntrypoint.eventListProbeCells(result.rawRows[0])
        for (title, text, index) in [("Position", positionText, 0), ("Length/Info", lengthText, 3)] {
            let cell = try #require(rows[0][title])
            let diagnostic = try #require(probe[title] as? [String: Any])
            #expect(cell["value_description"] as? String == text)
            #expect(diagnostic["valueDescription"] as? String == text)
            for values in [cell["group_slider_values"], diagnostic["groupSliderValues"]] {
                if let exact = Int64(digits) {
                    let numbers = try #require(values as? [NSNumber])
                    #expect(numbers[index].stringValue == String(exact))
                } else {
                    #expect(values == nil)
                }
            }
            #expect(result.rawRows[0][AXColumnID(id: title)]?.groupSliderValues == nil)
        }
        #expect(!(try #require(body["canonical_notes_complete"] as? Bool)))
    }

    @Test func unreadProjectRetainsRawRowsAndObservationOnlyReference() async throws {
        let fixture = try Self.arrangeFixture()
        let runtime = fixture.builder.makeLogicRuntime(appElement: fixture.app)
        let read = try await SelectedMIDIRegion.readCurrent(cache: StateCache(), runtime: runtime)
        let body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(read)))
        #expect(try #require(body["success"] as? Bool))
        #expect((body["raw_rows"] as? [Any])?.count == 2)
        #expect(body["region_ref_scope"] as? String == "observation_only")
        #expect(body["canonical_notes_unavailable"] as? String == "project_identity_unread")
        #expect(!read.canonicalNotesComplete)
    }

    @Test func verifiedMoveToEmptyLaneSurvivesPeerHandleRecreationOnly() {
        let old: AXUIElement = AXUIElementCreateApplication(171001)
        let newPeer: AXUIElement = AXUIElementCreateApplication(171002)
        let take: AXUIElement = AXUIElementCreateApplication(171003)
        let peer = RegionInfo(name: "Control", trackIndex: 3, startBar: 3, endBar: 4, kind: "midi")
        let moved = RegionInfo(name: "Take", trackIndex: 2, startBar: 1, endBar: 2, kind: "midi")
        let before = [(old, peer)]
        let after = [(newPeer, peer), (take, moved)]
        #expect(SelectedMIDIRegion.relocatedAddition(before: before, after: after, track: 2) == 1)
        #expect(SelectedMIDIRegion.relocatedAddition(before: before, after: after, track: 3) == nil)
        #expect(SelectedMIDIRegion.relocatedAddition(before: before, after: [(newPeer, peer), (old, moved)], track: 2) == nil)
        #expect(SelectedMIDIRegion.relocatedAddition(before: before, after: [(take, peer), (take, moved)], track: 2) == nil)
        #expect(SelectedMIDIRegion.relocatedAddition(before: before, after: [(old, moved), (take, moved)], track: 2) == nil)
        var changed = peer
        changed.endBar = 5
        #expect(SelectedMIDIRegion.relocatedAddition(before: before, after: [(newPeer, changed), (take, moved)], track: 2) == nil)
    }

    @Test func movedRecordingRequiresOriginalHeaderEvenWithExactItemDelta() throws {
        let f = try Self.arrangeFixture()
        let b = f.builder
        let runtime = b.makeLogicRuntime(appElement: f.app)
        let window = try #require(AXLogicProElements.mainWindow(runtime: runtime))
        let header = b.element(5001)
        let destination = AXTrackBinding.Binding(window: window, header: header,
            document: "file:///Fixture.logicx", runtime: runtime)
        let lane = b.element(5003)
        b.setChildren(lane, [])
        b.setAttribute(lane, kAXSelectedChildrenAttribute as String, [AXUIElement]())
        let before = try #require(SelectedMIDIRegion.recordingBaseline(
            .init(epoch: 1, path: "/Fixture.logicx"), runtime: runtime))
        let note = SMFWriter.NoteEvent(pitch: 60, offsetTicks: 0, durationTicks: 96, velocity: 100, channel: 0)
        let intent = try RecordedMIDIIntent.fixture([note], before: before)
        let region = RegionInfo(name: "Region 1", trackIndex: 0, startBar: 1, endBar: 2, kind: "midi")
        b.setChildren(lane, [b.element(5004)])
        let replacement = b.element(5098)
        b.setNamedContainer(replacement, role: kAXLayoutItemRole, description: "Piano",
                            x: 10, y: 100, width: 80, height: 40)
        let cache = StateCache()
        b.setChildren(b.element(5000), [replacement])
        #expect(SelectedMIDIRegion.bindRecording(intent, cache: cache, region: region,
                                                  movedTo: destination, runtime: runtime) == nil)
        b.setChildren(b.element(5000), [header])
        #expect(SelectedMIDIRegion.bindRecording(intent, cache: cache, region: region,
                                                  movedTo: destination, runtime: runtime) == intent.id)
    }

    static func recordingImportFixture() throws -> (runtime: AXLogicProElements.Runtime, publish: @Sendable () -> Void) {
        let f = try arrangeFixture()
        let b = f.builder
        let lane = b.element(5003)
        b.setChildren(lane, [])
        b.setAttribute(lane, kAXSelectedChildrenAttribute as String, [AXUIElement]())
        return (b.makeLogicRuntime(appElement: f.app), {
            let item = b.element(5004)
            b.setChildren(b.element(5003), [item])
            b.setAttribute(b.element(5003), kAXSelectedChildrenAttribute as String, [item])
        })
    }

    @Test func recordingDeltaRequiresOneNewPhysicalItemAndEveryOriginal() {
        let old: AXUIElement = AXUIElementCreateApplication(171001)
        let added: AXUIElement = AXUIElementCreateApplication(171002)
        let replacement: AXUIElement = AXUIElementCreateApplication(171003)
        #expect(SelectedMIDIRegion.recordingAddition(before: [old], after: [added, old]) == 0)
        #expect(SelectedMIDIRegion.recordingAddition(before: [old], after: [replacement, added]) == nil)
        #expect(SelectedMIDIRegion.recordingAddition(before: [old], after: [old, old]) == nil)
        #expect(SelectedMIDIRegion.recordingAddition(before: [old, old], after: [old, old, added]) == nil)
    }

    @Test func retainedRefRequiresSameCacheProjectBoundsAndPhysicalItem() async throws {
        let fixture = try Self.arrangeFixture()
        let builder = fixture.builder
        let runtime = builder.makeLogicRuntime(appElement: fixture.app)
        let project = ProjectInfo(name: "Fixture", filePath: "/Fixture.logicx")
        let cache = StateCache()
        await cache.updateProject(project)
        let read = try await SelectedMIDIRegion.readCurrent(cache: cache, runtime: runtime)
        #expect(read.reusable)
        let token = try #require(read.binding?.boundRegion.targetRef.rawValue)
        let exact = try await SelectedMIDIRegion.readCurrent(cache: cache, reference: token, runtime: runtime)
        #expect(exact.binding == read.binding)
        #expect(!exact.canonicalNotesComplete)
        func expectStale(_ source: StateCache) async throws {
            do {
                _ = try await SelectedMIDIRegion.readCurrent(cache: source, reference: token, runtime: runtime)
                Issue.record("Reused a stale region")
            } catch {
                let json = SelectedRegionEventListReader.refusalJSON(error)
                #expect(sharedJSONObject(json)?["reason"] as? String == "stale_region_ref")
            }
        }
        let other = StateCache()
        await other.updateProject(project)
        try await expectStale(other)
        builder.setAttribute(builder.element(5004), kAXHelpAttribute as String,
                             "Region starts at 2 bars and ends at 3 bars, MIDI region.")
        try await expectStale(cache)
        let replacement = builder.element(5100)
        builder.setNamedContainer(replacement, role: kAXLayoutItemRole, description: "Region 1",
                                  x: 10, y: 100, width: 80, height: 40)
        builder.setAttribute(replacement, kAXHelpAttribute as String, "Region starts at 1 bars and ends at 2 bars, MIDI region.")
        builder.setAttribute(replacement, kAXSelectedAttribute as String, true)
        builder.setChildren(builder.element(5003), [replacement])
        builder.setAttribute(builder.element(5003), kAXSelectedChildrenAttribute as String, [replacement])
        try await expectStale(cache)
        await cache.updateProject(ProjectInfo(name: "Other", filePath: "/Other.logicx"))
        try await expectStale(cache)
    }

    /// LB-245, Logic 13.0.1, 2026-12-30: for some moments after a zoom the arrangement does not answer whole.
    @Test func aReferenceIsReadOnceTheArrangementHasSettled() async throws {
        let fixture = try Self.arrangeFixture()
        let builder = fixture.builder
        let runtime = builder.makeLogicRuntime(appElement: fixture.app)
        let cache = StateCache()
        await cache.updateProject(ProjectInfo(name: "Fixture", filePath: "/Fixture.logicx"))
        let read = try await SelectedMIDIRegion.readCurrent(cache: cache, runtime: runtime)
        let token = try #require(read.binding?.boundRegion.targetRef.rawValue)
        let lane = builder.element(5003), item = builder.element(5004)
        builder.setAttribute(lane, kAXSelectedChildrenAttribute as String, [AXUIElement]())
        async let settled: Void = {
            try? await Task.sleep(for: .milliseconds(250))
            builder.setAttribute(lane, kAXSelectedChildrenAttribute as String, [item])
        }()
        let late = try await SelectedMIDIRegion.readCurrent(cache: cache, reference: token, runtime: runtime)
        await settled
        #expect(late.binding == read.binding)
    }

    @Test func productionReaderIssuesOnlyObservationScopedReferences() throws {
        let fixture = try Self.arrangeFixture()
        let runtime = fixture.builder.makeLogicRuntime(appElement: fixture.app)
        func read() throws -> [String: Any] {
            let result = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            return try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(result)))
        }
        let first = try read()
        let second = try read()
        let token = try #require(first["region_ref"] as? String)
        let other = try #require(second["region_ref"] as? String)
        #expect(token != other)
        #expect(first["region_ref_scope"] as? String == "observation_only")
        #expect(try #require(first["event_list_owner_proven"] as? Bool))
        #expect(!(try #require(first["canonical_notes_complete"] as? Bool)))
        #expect(!(try #require(first["verified"] as? Bool)))
        #expect(first["state"] as? String == "B")
        #expect((first["raw_rows"] as? [Any])?.count == 2)
        fixture.builder.setAttribute(fixture.builder.element(5010), kAXValueAttribute as String, 0)
        let partial = try read()
        #expect(partial["region_ref"] == nil)
        #expect(!(try #require(partial["event_list_owner_proven"] as? Bool)))
        let oracle = try #require(SemanticOracleTable.byOperationID[.midiReadSelectedRegionEvents])
        let empty = Data("{}".utf8)
        for var response in [first, partial] {
            let data = try JSONSerialization.data(withJSONObject: response)
            let valid = try #require(oracle.evaluate(responseData: data, readbackData: empty) as Bool?)
            #expect(valid)
            let deferred = QualificationSemanticReadbackValidator.validate(
                operationID: OperationID.midiReadSelectedRegionEvents.rawValue, responseData: data, readbackData: empty
            ) == nil
            #expect(deferred)
            response["row_selection_write_attempted"] = true
            let drift = try JSONSerialization.data(withJSONObject: response)
            let inconsistent = try #require(oracle.evaluate(responseData: drift, readbackData: empty) as Bool?)
            #expect(!inconsistent)
        }
        #expect(fixture.builder.setCalls.isEmpty)
    }

    @Test(arguments: ["file:Fixture.logicx", "file://remote.invalid/Fixture.logicx", "file:///", "unreadable"])
    func invalidProjectDocumentCannotAuthorizeEventSelection(document: String) throws {
        for hollow in [false, true] {
            let f = try Self.arrangeFixture(hollow: hollow)
            let b = f.builder
            let window = try #require(AXLogicProElements.mainWindow(runtime: b.makeLogicRuntime(appElement: f.app)))
            if document != "unreadable" {
                b.setAttribute(window, kAXDocumentAttribute as String, document)
            }
            let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueResultHandler: { element, key in
                guard document == "unreadable", element == window, key == kAXDocumentAttribute as String else {
                    return nil
                }
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            }, setAttributeHandler: nil, performActionHandler: nil)
            #expect(throws: SelectedRegionEventListReader.Refusal.regionBindingUnavailable) {
                _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            }
            #expect(b.setCalls.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func nativeLaneParentFailureRequiresCompleteForwardOwnership(hidden: Bool) throws {
        let f = try Self.arrangeFixture(hollow: true)
        let b = f.builder
        let lane = b.element(5003)
        if hidden { b.setAttribute(b.element(5010), kAXValueAttribute as String, 0) }
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueResultHandler: { node, key in
            guard CFEqual(node, lane), key == kAXParentAttribute as String else { return nil }
            return .failure(.init(raw: AXError.failure.rawValue))
        })
        if hidden {
            #expect(throws: SelectedRegionEventListReader.Refusal.regionBindingUnavailable) {
                _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            }
            #expect(probe.writes == 0)
        } else {
            let result = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            #expect(result.rawRows.count == 2)
            #expect(result.rowSelectionRestored)
            #expect(probe.writes == 2)
        }
    }

    @Test(arguments: ["absent", "foreign", "timeout"])
    func laneInContentWithoutReciprocalParentCannotAuthorizePaging(_ fault: String) throws {
        let f = try Self.arrangeFixture(hollow: true)
        let b = f.builder
        let lane = b.element(5003)
        let foreign = b.element(5087)
        let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueResultHandler: { node, key in
            guard CFEqual(node, lane), key == kAXParentAttribute as String else { return nil }
            if fault == "timeout" { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
            if fault == "foreign" { return .success(foreign) }
            return .success(nil)
        }, setAttributeHandler: nil, performActionHandler: nil)
        #expect(throws: SelectedRegionEventListReader.Refusal.regionBindingUnavailable) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        #expect(b.setCalls.isEmpty)
    }

    @Test(arguments: [false, true])
    func productionReaderRejectsForeignOrAmbiguousOwnerBeforeSelectionWrite(hollow: Bool) throws {
        for fault in ["header", "aggregate", "path", "duplicate", "notMIDI"] {
            let fixture = try Self.arrangeFixture(hollow: hollow)
            let b = fixture.builder
            let item = b.element(5004)
            let area = b.element(5003)
            switch fault {
            case "header": b.setAttribute(b.element(5001), kAXDescriptionAttribute as String, "Other")
            case "aggregate": b.setAttribute(area, kAXSelectedChildrenAttribute as String, [item, item])
            case "path": b.setAttribute(item, kAXDescriptionAttribute as String, "Other")
            case "duplicate":
                let copy = b.element(5040)
                b.setNamedContainer(copy, role: kAXLayoutItemRole, description: "Region 1",
                                    x: 150, y: 100, width: 80, height: 40)
                b.setAttribute(copy, kAXHelpAttribute as String, "Region starts at 3 bars and ends at 4 bars, MIDI region.")
                b.setAttribute(copy, kAXSelectedAttribute as String, false)
                b.setChildren(area, [item, copy])
            default:
                b.setAttribute(item, kAXHelpAttribute as String, "Region starts at 1 bars and ends at 2 bars, Audio region.")
                try Self.rename(fixture, to: "MIDI")
            }
            let runtime = b.makeLogicRuntime(appElement: fixture.app)
            if fault == "path" {
                let failure = try #require(throws: SelectedRegionEventListReader.ReadAttemptFailure.self) {
                    _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
                }
                #expect(failure.refusal == .eventListContextChanged)
                #expect(!failure.rowSelectionWriteAttempted)
            } else {
                let expected: SelectedRegionEventListReader.Refusal =
                    fault == "aggregate" ? .selectionUnreadable : .regionBindingUnavailable
                #expect(throws: expected) {
                    _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
                }
            }
            #expect(b.setCalls.isEmpty)
        }
    }

    // MARK: - One rule per class (#302): renewed lists, exact selection, revoked cleanup

    private final class Probe: @unchecked Sendable {
        var reads = 0
        var writes = 0
        var violations = 0
        var armed = false
        var pending = false
    }

    /// Our forward write materializes row 1. `violates` says whether that write would act on a
    /// state the read must have refused.
    private static func materializingRuntime(
        _ f: Fixture, probe: Probe, failRestore: Bool = false, violates: @escaping @Sendable () -> Bool = { false },
        attributeValueHandler: (@Sendable (AXUIElement, String) -> AnyObject??)? = nil,
        attributeValueResultHandler: (@Sendable (AXUIElement, String) -> Result<AnyObject?, AXHelpers.AXStatusError>?)? = nil,
        childrenResultHandler: (@Sendable (AXUIElement) -> Result<[AXUIElement], AXHelpers.AXStatusError>?)? = nil
    ) -> AXLogicProElements.Runtime {
        let b = f.builder
        return b.makeLogicRuntime(appElement: f.app, attributeValueHandler: attributeValueHandler,
                                  attributeValueResultHandler: attributeValueResultHandler,
                                  childrenResultHandler: childrenResultHandler,
                                  setAttributeHandler: { element, key, value in
            probe.writes += 1
            if failRestore && probe.writes == 2 { return false }
            if let rows = value as? [AXUIElement], rows.first.map({ !CFEqual($0, f.rows[0]) }) == true, violates() {
                probe.violations += 1
            }
            b.setAttribute(element, key, value)
            let field = f.rowFields[1]
            b.setAttribute(field.position, kAXDescriptionAttribute as String, "1 1 1 1")
            b.setAttribute(field.number, kAXValueAttribute as String, 60)
            b.setAttribute(field.value, kAXValueDescriptionAttribute as String, "100")
            return true
        }, performActionHandler: { _, _ in true })
    }

    /// MIDI-302-02: a sampled scrollbar list is no proof once its membership changed. The reported
    /// case replaces the vertical bar while the horizontal one is read; the variant replaces the
    /// bar that was already sampled. A detached bar keeps answering disabled with its old parent.
    @Test(arguments: [false, true])
    func replacedScrollbarCannotAuthorizeMaterialization(replaceSampledBar: Bool) throws {
        for k in 1...8 {
            let f = try Self.arrangeFixture(hollow: true)
            let b = f.builder
            let workspace = b.element(5012), content = b.element(5002)
            let vertical = b.element(5013), horizontal = b.element(5014), replacement = b.element(5030)
            let trigger = replaceSampledBar ? vertical : horizontal
            let probe = Probe()
            let runtime = Self.materializingRuntime(f, probe: probe, violates: { probe.armed },
                                                    attributeValueHandler: { element, key in
                guard CFEqual(element, trigger), key == kAXValueAttribute as String else { return nil }
                probe.reads += 1
                guard probe.reads == k else { return nil }
                let orientation = replaceSampledBar ? kAXHorizontalOrientationValue : kAXVerticalOrientationValue
                b.setRole(replacement, kAXScrollBarRole as String)
                b.setAttribute(replacement, kAXOrientationAttribute as String, orientation as String)
                b.setAttribute(replacement, kAXEnabledAttribute as String, true)
                b.setAttribute(replacement, kAXValueAttribute as String, 0)
                b.setAttribute(replacement, kAXWindowAttribute as String, b.element(2))
                b.setChildren(workspace, replaceSampledBar ? [content, replacement, vertical] : [content, horizontal, replacement])
                probe.armed = true
                return nil
            })
            _ = try? SelectedRegionEventListReader.readProduction(runtime: runtime)
            #expect(probe.violations == 0, "replacement at read \(k)")
        }
    }

    /// MIDI-302-02: the list renewal must follow the LAST sample of every member. Here the
    /// vertical bar is replaced by an enabled one during an `AXEnabled` read, including the final
    /// re-read of a bar's deciding state.
    @Test(arguments: [false, true])
    func scrollbarReplacedAtAnyEnabledReadCannotAuthorizeMaterialization(onHorizontal: Bool) throws {
        for k in 1...14 {
            let f = try Self.arrangeFixture(hollow: true)
            let b = f.builder
            let workspace = b.element(5012), content = b.element(5002)
            let vertical = b.element(5013), horizontal = b.element(5014), replacement = b.element(5030)
            let trigger = onHorizontal ? horizontal : vertical
            let probe = Probe()
            let runtime = Self.materializingRuntime(f, probe: probe, violates: { probe.armed },
                                                    attributeValueHandler: { element, key in
                guard CFEqual(element, trigger), key == kAXEnabledAttribute as String else { return nil }
                probe.reads += 1
                guard probe.reads == k else { return nil }
                b.setRole(replacement, kAXScrollBarRole as String)
                b.setAttribute(replacement, kAXOrientationAttribute as String, kAXVerticalOrientationValue as String)
                b.setAttribute(replacement, kAXEnabledAttribute as String, true)
                b.setAttribute(replacement, kAXValueAttribute as String, 0)
                b.setAttribute(replacement, kAXWindowAttribute as String, b.element(2))
                b.setChildren(workspace, [content, horizontal, replacement])
                probe.armed = true
                return nil
            })
            _ = try? SelectedRegionEventListReader.readProduction(runtime: runtime)
            #expect(probe.violations == 0, "replacement at enabled read \(k)")
        }
    }

    /// The strict and visible-window probes sample every row, then renew the row list. A row list
    /// that changed during the last row read is a changed context, never an observation.
    @Test func strictProbesRenewTheRowListAfterTheLastRowRead() throws {
        for visible in [false, true] {
            for k in 1...(visible ? 1 : 2) {
                let f = Self.fixture()
                let b = f.builder
                b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
                let probe = Probe()
                let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, key in
                    guard CFEqual(element, f.rowFields[1].number), key == kAXValueAttribute as String else { return nil }
                    probe.reads += 1
                    if probe.reads == k { b.setAttribute(f.table, "AXRows", [f.rows[1], f.rows[0]]) }
                    return nil
                }, setAttributeHandler: nil, performActionHandler: nil)
                #expect(throws: EventListReadbackCollectorError.contextChanged, "visible \(visible), read \(k)") {
                    if visible {
                        _ = try EventListReadbackCollector.observeVisibleWindow(runtime: runtime)
                    } else {
                        _ = try EventListReadbackCollector.observeNoteTable(runtime: runtime)
                    }
                }
                #expect(probe.reads >= k)
                #expect(b.setCalls.isEmpty)
            }
        }
    }

    private static func addSecondLane(_ f: Fixture) -> (lane: AXUIElement, region: AXUIElement) {
        let b = f.builder
        let header = b.element(5040), lane = b.element(5041), region = b.element(5042)
        b.setNamedContainer(header, role: kAXLayoutItemRole, description: "Bass", x: 10, y: 150, width: 80, height: 40)
        b.setNamedContainer(lane, role: kAXLayoutAreaRole, description: "Bass", x: 10, y: 150, width: 80, height: 40)
        b.setNamedContainer(region, role: kAXLayoutItemRole, description: "Region 2", x: 10, y: 150, width: 80, height: 40)
        b.setAttribute(region, kAXHelpAttribute as String, "Region starts at 3 bars and ends at 4 bars, MIDI region.")
        b.setAttribute(region, kAXSelectedAttribute as String, false)
        b.setAttribute(lane, kAXSelectedChildrenAttribute as String, [AXUIElement]())
        b.setChildren(lane, [region])
        b.setChildren(b.element(5000), [b.element(5001), header])
        b.setChildren(b.element(5002), [b.element(5003), lane])
        return (lane, region)
    }

    @Test(arguments: [false, true])
    func missingEarlierHeaderCannotShiftTheSelectedTrack(hollow: Bool) throws {
        let f = try Self.arrangeFixture(hollow: hollow)
        let b = f.builder
        let (lane, region) = Self.addSecondLane(f)
        b.setAttribute(b.element(5004), kAXSelectedAttribute as String, false)
        b.setAttribute(b.element(5003), kAXSelectedChildrenAttribute as String, [AXUIElement]())
        b.setAttribute(region, kAXSelectedAttribute as String, true)
        b.setAttribute(lane, kAXSelectedChildrenAttribute as String, [region])
        let path = try #require(b.makeAXRuntime().children(b.element(3)).first {
            b.attributeValue($0, kAXHelpAttribute as String) as? String == "Region Path"
        })
        b.setAttribute(path, kAXValueAttribute as String, "Region 2")
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueHandler: { element, key in
            if CFEqual(element, b.element(5001)), key == kAXDescriptionAttribute as String {
                return .some(nil)
            }
            return nil
        })
        #expect(throws: SelectedRegionEventListReader.Refusal.regionBindingUnavailable) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        #expect(probe.writes == 0)

        let complete = try SelectedRegionEventListReader.readProduction(
            runtime: Self.materializingRuntime(f, probe: probe))
        #expect(complete.selectedRegionObservation.trackIndex == 1)
        let body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(complete)))
        #expect(try #require(body["event_list_owner_proven"] as? Bool))
        #expect(probe.writes == (hollow ? 2 : 0))
    }

    @Test(arguments: ["before", "after", "duplicate"])
    func bindingRequiresTheSameLaneChildrenAsCoverage(change: String) throws {
        let f = try Self.arrangeFixture(hollow: true)
        let b = f.builder
        let lane = b.element(5003), item = b.element(5004)
        let other = Self.addSecondLane(f).region
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueHandler: { element, key in
            if CFEqual(element, lane), key == kAXSelectedChildrenAttribute as String {
                probe.reads += 1
                probe.armed = probe.reads == 1
            }
            return nil
        }, childrenResultHandler: { element in
            guard probe.armed, CFEqual(element, lane) else { return nil }
            probe.armed = false
            switch change {
            case "before": return .success([other, item])
            case "after": return .success([item, other])
            default: return .success([item, item])
            }
        })
        #expect(throws: SelectedRegionEventListReader.Refusal.selectionUnreadable) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        #expect(probe.writes == 0)
    }

    @Test(arguments: [true, false])
    func numericRegionSelectionCannotAuthorizeMaterialization(selected: Bool) throws {
        // Inventory and lane coverage read both regions. Binding also reads the selected item.
        for sample in 1...(selected ? 3 : 2) {
            let f = try Self.arrangeFixture(hollow: true)
            let sibling = Self.addSecondLane(f).region
            let item = selected ? f.builder.element(5004) : sibling
            let probe = Probe()
            let runtime = Self.materializingRuntime(f, probe: probe, attributeValueHandler: { element, key in
                guard CFEqual(element, item), key == kAXSelectedAttribute as String else { return nil }
                probe.reads += 1
                return probe.reads == sample ? NSNumber(value: selected ? 1 : 0) : nil
            })
            let refusal: SelectedRegionEventListReader.Refusal = selected && sample == 2
                ? .regionBindingUnavailable : .selectionUnreadable
            #expect(throws: refusal) { _ = try SelectedRegionEventListReader.readProduction(runtime: runtime) }
            #expect(probe.reads >= sample)
            #expect(probe.writes == 0)
        }
    }

    /// MIDI-302-03: equal selection counts are not the same selection. The inventory sees A, the
    /// lane aggregate sees B, then A is reselected while B stays selected. Every read position is
    /// tried, so the swap lands in each observation, including the renewal right before a write.
    @Test func swappedSelectionWithTheSameCountCannotAuthorizeMaterialization() throws {
        do {
            let f = try Self.arrangeFixture(hollow: true)
            _ = Self.addSecondLane(f)
            let probe = Probe()
            let result = try SelectedRegionEventListReader.readProduction(
                runtime: Self.materializingRuntime(f, probe: probe))
            let body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(result)))
            #expect(try #require(body["event_list_owner_proven"] as? Bool))
            #expect(probe.writes == 2)
        }
        for k in 1...12 {
            let f = try Self.arrangeFixture(hollow: true)
            let b = f.builder
            let (laneB, regionB) = Self.addSecondLane(f)
            let laneA = b.element(5003), regionA = b.element(5004)
            let probe = Probe()
            let runtime = Self.materializingRuntime(f, probe: probe, violates: {
                (b.attributeValue(regionB, kAXSelectedAttribute as String) as? Bool) == true
            }, attributeValueHandler: { element, key in
                if CFEqual(element, laneA), key == kAXSelectedChildrenAttribute as String {
                    probe.reads += 1
                    guard probe.reads == k else { return nil }
                    b.setAttribute(regionA, kAXSelectedAttribute as String, false)
                    b.setAttribute(laneA, key, [AXUIElement]())
                    b.setAttribute(regionB, kAXSelectedAttribute as String, true)
                    b.setAttribute(laneB, key, [regionB])
                    probe.pending = true
                } else if probe.pending, CFEqual(element, regionB), key == kAXSelectedAttribute as String {
                    probe.pending = false
                    b.setAttribute(regionA, key, true)
                    b.setAttribute(laneA, kAXSelectedChildrenAttribute as String, [regionA])
                }
                return nil
            })
            _ = try? SelectedRegionEventListReader.readProduction(runtime: runtime)
            #expect(probe.violations == 0, "swap at lane read \(k)")
        }
    }

    @Test func sameNameInAnotherLaneDoesNotHideTheSelectedItemOrProveEventOwnership() throws {
        let f = try Self.arrangeFixture()
        let b = f.builder
        let other = Self.addSecondLane(f)
        b.setAttribute(other.region, "AXDescription", "Region 1")
        let result = try SelectedRegionEventListReader.readProduction(runtime: b.makeLogicRuntime(appElement: f.app))
        #expect(result.selectedRegionObservation.trackIndex == 0)
        #expect(result.rawRows.count == 2)
        let body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(result)))
        #expect(body["region_ref"] == nil)
        #expect(b.setCalls.isEmpty)
    }

    @Test func savedRailStillRequiresCompleteSelectionAndTimeline() throws {
        let f = try Self.arrangeFixture()
        let b = f.builder, runtime = b.makeLogicRuntime(appElement: f.app)
        let window = try #require(AXLogicProElements.mainWindow(runtime: runtime))
        let bundle = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).logicx")
        defer { try? FileManager.default.removeItem(at: bundle) }
        try SavedTrackRailTests.writeBundle(at: bundle)
        _ = Self.addSecondLane(f)
        b.setChildren(b.element(5009), [])
        b.setAttribute(window, kAXDocumentAttribute as String, bundle.absoluteString)
        b.setAttribute(window, kAXCloseButtonAttribute as String, b.element(5050))
        b.setAttribute(b.element(5050), kAXEditedAttribute as String, false)
        b.setAttribute(b.element(5001), kAXTitleAttribute as String, "Track 1")
        b.setAttribute(b.element(5040), kAXTitleAttribute as String, "Track 2")
        b.setAttribute(b.element(5004), kAXSelectedAttribute as String, false)
        b.setAttribute(b.element(5003), kAXSelectedChildrenAttribute as String, [AXUIElement]())
        b.setAttribute(b.element(5013), kAXEnabledAttribute as String, true)
        b.setAttribute(b.element(5013), kAXValueAttribute as String, 0.5)
        for id in [5040, 5041, 5042] {
            b.setFrame(b.element(id), x: 10, y: 520, width: 80, height: 40)
        }
        let path = try #require(b.makeAXRuntime().children(b.element(3)).first {
            b.attributeValue($0, kAXHelpAttribute as String) as? String == "Region Path"
        })
        b.setAttribute(path, kAXValueAttribute as String, "Region 2")
        b.setAttribute(b.element(5042), kAXSelectedAttribute as String, true)
        b.setAttribute(b.element(5041), kAXSelectedChildrenAttribute as String, [b.element(5042)])
        b.setAttribute(b.element(5014), kAXEnabledAttribute as String, true)
        let selected = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        #expect(selected.selectedRegionObservation.trackIndex == 1)
        b.setAttribute(b.element(5014), kAXEnabledAttribute as String, false)
        let body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(selected)))
        do {
            let held = body["event_list_owner_proven"] as? Bool == true
            #expect(held)
        }
        b.setAttribute(b.element(5042), kAXSelectedAttribute as String, false)
        b.setAttribute(b.element(5041), kAXSelectedChildrenAttribute as String, [AXUIElement]())
        #expect(throws: SelectedRegionEventListReader.Refusal.noRegionSelected) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        b.setAttribute(b.element(5014), kAXEnabledAttribute as String, true)
        #expect(throws: SelectedRegionEventListReader.Refusal.selectionGap(.timeline)) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        #expect(b.setCalls.isEmpty)
    }

    /// MIDI-302-03: "no region selected" is a claim about the whole population, so it needs the
    /// same hidden-track and single-page proof as an owner.
    @Test(arguments: ["hiddenTracks", "scrollable", "numericEnabled", "booleanPosition"])
    func emptySelectionNeedsTheWholePopulation(gap: String) throws {
        let f = try Self.arrangeFixture()
        let b = f.builder
        b.setAttribute(b.element(5004), kAXSelectedAttribute as String, false)
        b.setAttribute(b.element(5003), kAXSelectedChildrenAttribute as String, [AXUIElement]())
        let runtime = b.makeLogicRuntime(appElement: f.app)
        #expect(throws: SelectedRegionEventListReader.Refusal.noRegionSelected) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        switch gap {
        case "hiddenTracks": b.setAttribute(b.element(5010), kAXValueAttribute as String, 0)
        case "numericEnabled": b.setAttribute(b.element(5013), kAXEnabledAttribute as String, 0)
        case "booleanPosition": b.setAttribute(b.element(5014), kAXValueAttribute as String, false)
        default:
            b.setAttribute(b.element(5013), kAXEnabledAttribute as String, true)
        }
        let expected: SelectedRegionEventListReader.Refusal = gap == "hiddenTracks" ? .selectionGap(.hidden) : .selectionScopeIncomplete
        #expect(throws: expected) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        #expect(b.setCalls.isEmpty)
    }

    /// MIDI-302-04: a context check that fails after our confirmed write revokes cleanup for good,
    /// even when the original pane returns with that row, now possibly the user's, selected.
    @Test(arguments: [true, false])
    func driftAfterAConfirmedWriteRevokesCleanup(legacy: Bool) throws {
        let f = Self.fixture(hollowRows: [1])
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        let other = b.element(9000)
        b.setRole(other, kAXWindowRole as String)
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueHandler: { element, key in
            if CFEqual(element, f.rowFields[0].number), key == kAXValueAttribute as String {
                probe.reads += 1
                // Pass A reads twice around our write; the third read completes pass B.
                if probe.reads == 3 { probe.armed = true }
            } else if probe.armed, CFEqual(element, f.app), key == kAXWindowsAttribute as String {
                probe.armed = false
                return .some([other] as NSArray)
            }
            return nil
        })
        if legacy {
            #expect(throws: EventListReadbackCollectorError.rowSelectionRestorationFailed(primary: .contextChanged)) {
                _ = try Self.collect(f, runtime: runtime)
            }
        } else {
            let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
            #expect(throws: EventListReadbackCollectorError.rowSelectionRestorationFailed(primary: nil)) {
                _ = try attempt.result.get()
            }
            #expect(attempt.rowSelectionWriteAttempted)
            #expect(!attempt.rowSelectionRestored)
        }
        #expect(probe.reads >= 3)
        #expect(probe.writes == 1)
        let selected = try #require(b.attributeValue(f.table, kAXSelectedRowsAttribute as String) as? [AXUIElement])
        #expect(selected == [f.rows[1]])
    }

    /// MIDI-302-12: the Logic 13 Korean recording (2026-12-12). Four labelled lanes match the
    /// rail; the three empty ones answer -25212 for their children. The trailing area has no
    /// header, answers -25212 for its children, a readable empty selection, and -25201 for its
    /// description. Those structural facts make it empty space; its description is not consulted.
    /// The recording itself had both workspace scrollbars enabled, which alone keeps it unbound.
    @Test(arguments: [true, false])
    func recordedKoreanTrailingAreaIsEmptySpace(scrollable: Bool) throws {
        let f = try Self.arrangeFixture()
        let b = f.builder
        var headers: [AXUIElement] = [], lanes: [AXUIElement] = []
        for (offset, name) in ["드럼", "베이스", "키보드"].enumerated() {
            let header = b.element(5060 + offset), lane = b.element(5070 + offset)
            let y = CGFloat(offset * 30)
            b.setNamedContainer(header, role: kAXLayoutItemRole, description: name, x: 10, y: y, width: 80, height: 20)
            b.setNamedContainer(lane, role: kAXLayoutAreaRole, description: name, x: 10, y: y, width: 80, height: 20)
            b.setAttribute(lane, kAXSelectedChildrenAttribute as String, [AXUIElement]())
            headers.append(header)
            lanes.append(lane)
        }
        let spacer = b.element(5011)
        b.setRole(spacer, kAXLayoutAreaRole as String)
        b.setAttribute(spacer, kAXSelectedChildrenAttribute as String, [AXUIElement]())
        b.setChildren(b.element(5000), headers + [b.element(5001)])
        b.setChildren(b.element(5002), lanes + [b.element(5003), spacer])
        if scrollable {
            for (id, value) in [(5013, 0.41198501872659177), (5014, 0.0)] {
                b.setAttribute(b.element(id), kAXEnabledAttribute as String, true)
                b.setAttribute(b.element(id), kAXValueAttribute as String, value)
            }
        }
        for lane in lanes + [spacer] { b.setChildren(lane, []) }
        let empty = Set((lanes + [spacer]).map { b.elementID($0) })
        let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueResultHandler: { element, key in
            guard CFEqual(element, spacer), key == kAXDescriptionAttribute as String else { return nil }
            return .failure(.init(raw: AXError.illegalArgument.rawValue))
        }, childrenResultHandler: { element in
            empty.contains(b.elementID(element)) ? .failure(.init(raw: AXError.noValue.rawValue)) : nil
        }, setAttributeHandler: nil, performActionHandler: nil)
        let result = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        #expect(result.selectedRegionObservation.trackIndex == 3)
        let body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(result)))
        #expect((body["raw_rows"] as? [Any])?.count == 2)
        let owner = try #require(body["event_list_owner_proven"] as? Bool)
        if scrollable {
            #expect(!owner)
            #expect(body["region_ref"] == nil)
        } else {
            #expect(owner)
            _ = try #require(body["region_ref"] as? String)
        }
        #expect(!(try #require(body["write_attempted"] as? Bool)))
        #expect(try #require(body["row_selection_restored"] as? Bool))

        // With nothing selected the same layout proves an empty selection on a single page.
        b.setAttribute(b.element(5004), kAXSelectedAttribute as String, false)
        b.setAttribute(b.element(5003), kAXSelectedChildrenAttribute as String, [AXUIElement]())
        let expected: SelectedRegionEventListReader.Refusal = scrollable ? .selectionScopeIncomplete : .noRegionSelected
        #expect(throws: expected) { _ = try SelectedRegionEventListReader.readProduction(runtime: runtime) }
        #expect(b.setCalls.isEmpty)
    }

    /// MIDI-302-13: a text field cannot hold an Arrange workspace, and native Logic answers -25200
    /// for its children. The same failure on a structural group still refuses.
    @Test(arguments: [2, 5007])
    func unreadableTextFieldIsNotAWorkspaceFailure(parentID: Int) throws {
        let f = try Self.arrangeFixture()
        let b = f.builder
        let field = b.element(5030), parent = b.element(parentID)
        b.setRole(field, kAXTextFieldRole as String)
        b.setChildren(parent, b.makeAXRuntime().children(parent) + [field])
        let runtime = b.makeLogicRuntime(appElement: f.app, childrenResultHandler: { element in
            CFEqual(element, field) ? .failure(.init(raw: AXError.failure.rawValue)) : nil
        }, setAttributeHandler: nil, performActionHandler: nil)
        let result = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        let body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(result)))
        #expect(try #require(body["event_list_owner_proven"] as? Bool))
        b.setRole(field, kAXGroupRole as String)
        #expect(throws: SelectedRegionEventListReader.Refusal.selectionUnreadable) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        #expect(b.setCalls.isEmpty)
    }

    private static func providerError(
        _ f: Fixture, runtime: AXLogicProElements.Runtime
    ) async -> (any Error)? {
        let region = MIDIRegionReference(targetRef: TargetReference(rawValue: "trk_event_list"), regionIndex: 0)
        let provider = EventListMIDINoteReadbackProvider(
            resolvedIdentity: RegionIdentityRegistrySeam.mint(
                boundRegion: region, identity: ResolvedRegionIdentity(name: "Region 1", ordinal: 0, startTick: 0)
            ),
            projectEpochBefore: 7, projectEpochAfter: 7, ppq: 480, runtime: runtime
        )
        do {
            _ = try await provider.readNotes(target: region, context: ReadbackContext())
            return nil
        } catch {
            return error
        }
    }

    /// MIDI-302-14: an acknowledged press that leaves the tab inactive changed no row. The
    /// provider reports the activation failure itself, not a restoration failure.
    @Test func providerReportsTheFailedTabActivationItself() async throws {
        let f = Self.fixture()
        let runtime = f.builder.makeLogicRuntime(appElement: f.app, setAttributeHandler: nil,
                                                 performActionHandler: { _, _ in true })
        let error = await Self.providerError(f, runtime: runtime)
        #expect(error as? EventListMIDINoteReadbackProviderError == .eventTabActivationFailed)
        #expect(f.builder.setCalls.isEmpty)
    }

    /// MIDI-302-14: a window that is not ours at any single context check is a typed provider
    /// failure, and with no row written it is never reported as a restoration failure.
    @Test func providerTypesEveryContextFailure() async throws {
        for k in 1...9 {
            let f = Self.fixture()
            let b = f.builder
            b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
            let other = b.element(9000)
            b.setRole(other, kAXWindowRole as String)
            let probe = Probe()
            let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, key in
                guard CFEqual(element, f.app), key == kAXWindowsAttribute as String else { return nil }
                probe.reads += 1
                return probe.reads == k ? .some([other] as NSArray) : nil
            }, setAttributeHandler: nil, performActionHandler: { _, _ in true })
            guard let error = await Self.providerError(f, runtime: runtime) else { continue }
            let typed = error as? EventListMIDINoteReadbackProviderError
            #expect(typed != nil, "window drift at read \(k): \(error)")
            if case .rowSelectionRestorationFailed = typed {
                Issue.record("no row was written, yet drift at read \(k) reported a restoration failure")
            }
            // The first read binds the collector to the other window, which has no Event tab.
            #expect(typed == (k == 1 ? .eventTabNotFound : .contextChanged), "window drift at read \(k)")
            #expect(b.setCalls.isEmpty)
        }
    }

    @Test func identicalSelectionAndRowsCannotSurviveDocumentReplacement() throws {
        let fixture = try Self.arrangeFixture(hollow: true)
        let builder = fixture.builder
        let counter = SelectionCounter()
        let reads = SelectionCounter()
        let runtime = builder.makeLogicRuntime(
            appElement: fixture.app,
            attributeValueHandler: { element, attribute in
                if element == fixture.rowFields[0].number, attribute == kAXValueAttribute as String {
                    reads.writes += 1
                }
                if reads.writes > 0, attribute == kAXDocumentAttribute as String {
                    return .some("file:///SecondFixture.logicx" as NSString)
                }
                return nil
            },
            setAttributeHandler: { _, _, _ in counter.writes += 1; return false },
            performActionHandler: { _, _ in true }
        )
        let failure = try #require(throws: SelectedRegionEventListReader.ReadAttemptFailure.self) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        #expect(failure.refusal == .selectionChanged)
        #expect(!failure.rowSelectionWriteAttempted)
        #expect(reads.writes > 0)
        #expect(counter.writes == 0)
    }

    @Test func identicalRowsCannotHideEventListContextDrift() throws {
        for changedAttribute in ["Region Path", "Number of Items", "AXRows"] {
            let fixture = Self.fixture()
            let builder = fixture.builder
            builder.setAttribute(fixture.eventTab, kAXValueAttribute as String, 1)
            let counter = SelectionCounter()
            let runtime = builder.makeLogicRuntime(
                appElement: fixture.app,
                attributeValueHandler: { element, attribute in
                    if element == fixture.rowFields[0].number, attribute == kAXValueAttribute as String {
                        counter.writes += 1
                    }
                    guard counter.writes > 0 else { return nil }
                    if changedAttribute == "AXRows", element == fixture.table, attribute == "AXRows" {
                        return .some(Array(fixture.rows.reversed()) as NSArray)
                    }
                    if attribute == kAXValueAttribute as String,
                       builder.attributeValue(element, kAXHelpAttribute as String) as? String == changedAttribute {
                        return .some("changed" as NSString)
                    }
                    return nil
                },
                setAttributeHandler: { _, _, _ in true },
                performActionHandler: { _, _ in true }
            )
            let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
            #expect(throws: (any Error).self) { try attempt.result.get() }
            #expect(!attempt.rowSelectionWriteAttempted)
        }
    }

    @Test(arguments: [true, false])
    func repeatedRowHandlesRefuseBeforeEitherCollectorActs(inPopulation: Bool) throws {
        let f = Self.fixture(rowCount: 3)
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        if inPopulation {
            // Keep the original selection unique. Only unselected rows alias.
            b.setAttribute(f.table, "AXRows", [f.rows[0], f.rows[1], f.rows[1]])
        } else {
            b.setAttribute(f.table, kAXSelectedRowsAttribute as String, [f.rows[0], f.rows[0]])
        }
        let actions = MenuActionCounter()
        let runtime = b.makeLogicRuntime(appElement: f.app, setAttributeHandler: { _, _, _ in true },
            performActionHandler: { _, action in actions.actions.append(action); return true })
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        #expect(throws: EventListReadbackCollectorError.contextChanged) { try attempt.result.get() }
        #expect(!attempt.rowSelectionWriteAttempted)
        // A rejected baseline cannot certify a restoration.
        #expect(!attempt.rowSelectionRestored)
        #expect(throws: EventListReadbackCollectorError.contextChanged) { try Self.collect(f, runtime: runtime) }
        #expect(b.setCalls.isEmpty)
        #expect(actions.actions.isEmpty)
    }

    @Test(arguments: ["timeout", "unknown", "short", "wrongRole"])
    func visibleFlagExceptionRequiresMeasuredCell(mode: String) throws {
        let f = try Self.arrangeFixture()
        let b = f.builder
        let row = f.rows[0]
        let cells = AXHelpers.getChildren(row, runtime: b.makeAXRuntime())
        let flag = cells[1]
        b.setChildren(f.table, f.rows)
        b.setRole(row, kAXRowRole as String)
        b.setRole(flag, mode == "wrongRole" ? kAXGroupRole as String : kAXCellRole as String)
        if mode != "unknown" { b.setAttribute(f.table, "AXVisibleRows", f.rows) }
        if mode == "short" { b.setChildren(row, Array(cells.dropLast())) }
        let runtime = b.makeLogicRuntime(appElement: f.app, childrenResultHandler: { element in
            guard CFEqual(element, flag) else { return nil }
            return .failure(.init(raw: (mode == "timeout" ? AXError.cannotComplete : .failure).rawValue))
        }, setAttributeHandler: nil, performActionHandler: { _, _ in true })
        #expect(throws: SelectedRegionEventListReader.Refusal.selectionScopeIncomplete) {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        }
        #expect(b.setCalls.isEmpty)
    }

    @Test(arguments: [false, true])
    func nativeFlagFailureOnlyAllowsReadOnlyObservation(hollow: Bool) throws {
        let f = try Self.arrangeFixture(hollow: hollow)
        let b = f.builder
        let flags = f.rows.flatMap { AXHelpers.getChildren($0, runtime: b.makeAXRuntime()).prefix(2) }
        b.setChildren(f.table, f.rows)
        b.setAttribute(f.table, "AXVisibleRows", f.rows)
        for row in f.rows { b.setRole(row, kAXRowRole as String) }
        for cell in flags { b.setRole(cell, kAXCellRole as String) }
        let runtime = b.makeLogicRuntime(appElement: f.app, childrenResultHandler: { element in
            flags.contains(element) ? .failure(.init(raw: AXError.failure.rawValue)) : nil
        }, setAttributeHandler: nil, performActionHandler: { _, _ in true })
        if hollow {
            let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
            #expect(throws: EventListReadbackCollectorError.rowSelectionFailed(index: 1)) { try attempt.result.get() }
        } else {
            let result = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            let json = SelectedRegionEventListReader.responseJSON(result)
            let body = try #require(sharedJSONObject(json))
            let rows = try #require(body["raw_rows"] as? [[String: Any]])
            #expect(rows.count == 2)
            #expect(rows.allSatisfy { $0.count == 6 && $0["L"] == nil && $0["M"] == nil })
            let missing = try #require(body["unavailable_event_flags"] as? [[String: Any]])
            #expect(missing.compactMap { $0["row_index"] as? Int } == [0, 1])
            #expect(missing.allSatisfy { $0["columns"] as? [String] == ["L", "M"] })
            let verified = try #require(body["verified"] as? Bool)
            #expect(!verified)
            let data = Data(json.utf8)
            let violations = QualificationLiveGateValueChecks.midiRowsViolations(
                responseData: data, expectedNoteCount: 2, expectedPitches: [60, 60]
            )
            #expect(violations.isEmpty)
            let oracle = try #require(SemanticOracleTable.byOperationID[.midiReadSelectedRegionEvents])
            let valid = try #require(oracle.evaluate(responseData: data, readbackData: Data("{}".utf8)) as Bool?)
            #expect(valid)
        }
        #expect(throws: EventListReadbackCollectorError.contextChanged) { try Self.collect(f, runtime: runtime) }
        #expect(b.setCalls.isEmpty)
    }

    @Test func transformReadPagesAndReturnsToTheSelectedEvent() async throws {
        let f = try Self.arrangeFixture()
        let b = f.builder
        b.setAttribute(f.table, "AXVisibleRows", [f.rows[0]])
        b.setAttribute(f.table, kAXSelectedRowsAttribute as String, [f.rows[0]])
        let runtime = b.makeLogicRuntime(appElement: f.app, setAttributeHandler: { node, key, value in
            guard node == f.table, key == kAXSelectedRowsAttribute as String else { return false }
            b.setAttribute(node, key, value)
            b.setAttribute(node, "AXVisibleRows", value)
            return true
        }, performActionHandler: nil)
        let cache = StateCache()
        await cache.updateProject(ProjectInfo(name: "Fixture", filePath: "/Fixture.logicx"))
        let read = try await SelectedMIDIRegion.readCurrent(cache: cache, restoringViewport: true, runtime: runtime)
        #expect(read.rawRows.count == 2)
        #expect(read.soleSelectedIndex == 0)
        #expect(read.rowSelectionWriteAttempted)
        #expect(read.rowSelectionRestored)
        #expect(read.visibleRowsAfterRead == .unchanged)
    }

    @Test func editViewRequiresOriginalSelectionFocusAndViewport() {
        let f = Self.fixture(rowCount: 2)
        typealias View = EventListReadbackCollector.EditView
        func view(_ selected: Int, _ focused: Int, _ visible: Int) -> View {
            View(window: f.app, table: f.table, focus: f.rows[focused],
                 selected: [f.rows[selected]], visible: [f.rows[visible]], rows: f.rows)
        }
        let original = view(0, 0, 0)
        #expect(original.matches(view(0, 0, 0)))
        #expect(!original.matches(view(1, 0, 0)))
        #expect(!original.matches(view(0, 1, 0)))
        #expect(!original.matches(view(0, 0, 1)))
        // Drawn anew (13.0.1, 2026-12-28): other elements at the same places are the same view.
        let new = [f.builder.element(91_001), f.builder.element(91_002)]
        func redrawn(_ selected: Int, _ focused: Int, _ visible: Int, rows: [AXUIElement]) -> View {
            View(window: f.app, table: f.table, focus: rows[focused],
                 selected: [rows[selected]], visible: [rows[visible]], rows: rows)
        }
        #expect(original.matches(redrawn(0, 0, 0, rows: new)))
        #expect(!original.matches(redrawn(1, 0, 0, rows: new)))
        #expect(!original.matches(redrawn(0, 1, 0, rows: new)))
        #expect(!original.matches(redrawn(0, 0, 1, rows: new)))
        #expect(!original.matches(redrawn(0, 0, 0, rows: new + [f.builder.element(91_003)])))

        // An undo that selected the edited row gives the first row back; anything else is left alone.
        let firstRow = original.selectionToRestore(in: redrawn(1, 0, 0, rows: new), afterEditing: 1) ?? []
        #expect(firstRow.count == 1 && firstRow.allSatisfy { CFEqual($0, new[0]) })
        #expect(original.selectionToRestore(in: redrawn(1, 0, 0, rows: new), afterEditing: 0) == nil)
        #expect(original.selectionToRestore(in: redrawn(1, 0, 1, rows: new), afterEditing: 1) == nil)
        #expect(original.selectionToRestore(in: redrawn(0, 0, 0, rows: new), afterEditing: 0) == nil)
        let none = View(window: f.app, table: f.table, focus: f.rows[0], selected: [], visible: [f.rows[0]], rows: f.rows)
        #expect(none.selectionToRestore(in: view(1, 0, 0), afterEditing: 1)?.count == 0)
    }

    @Test func boundVirtualNotesCanPageWithoutInferringMissingFlagValues() throws {
        let f = try Self.arrangeFixture(hollow: true)
        let b = f.builder
        let cells = f.rows.map { AXHelpers.getChildren($0, runtime: b.makeAXRuntime()) }
        let flags = cells.flatMap { $0.prefix(2) }
        b.setChildren(f.table, f.rows)
        for row in f.rows { b.setRole(row, kAXRowRole as String) }
        for cell in flags + [cells[1][2]] { b.setRole(cell, kAXCellRole as String) }
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueHandler: { element, key in
            guard element == f.table, key == "AXVisibleRows" else { return nil }
            return .some((probe.writes == 0 ? [f.rows[0]] : f.rows) as NSArray)
        }, childrenResultHandler: { element in
            guard flags.contains(element) || (element == cells[1][2] && probe.writes == 0) else { return nil }
            return .failure(.init(raw: AXError.failure.rawValue))
        })
        let result = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        #expect(result.rowSelectionRestored)
        #expect(probe.writes == 2)
        #expect(result.rawRows.count == 2)
        #expect(result.rawRows.allSatisfy { $0.count == 6 })
    }

    @Test func nativeFlagFailureCannotMaskDriftBetweenPasses() throws {
        let f = try Self.arrangeFixture()
        let b = f.builder
        let mute = AXHelpers.getChildren(f.rows[1], runtime: b.makeAXRuntime())[1]
        let probe = Probe()
        let runtime = b.makeLogicRuntime(appElement: f.app, childrenResultHandler: { element in
            guard element == mute else { return nil }
            probe.reads += 1
            return probe.reads == 2 ? .failure(.init(raw: AXError.failure.rawValue)) : nil
        }, setAttributeHandler: nil, performActionHandler: { _, _ in true })
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        #expect(throws: EventListReadbackCollector.WindowStitchRefusal.passDrift(key: 1)) {
            try attempt.result.get()
        }
        #expect(b.setCalls.isEmpty)
    }

    @Test(arguments: [0, 1])
    func unreadableFlagsCannotLookUnset(column: Int) throws {
        for fault in ["description", "timeout", "unsupported", "noValue"] {
            let missingDescription = fault == "description"
            let f = Self.fixture()
            let b = f.builder
            b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
            let cell = AXHelpers.getChildren(f.rows[1], runtime: b.makeAXRuntime())[column]
            if missingDescription { b.setChildren(cell, [b.element(6060)]) }
            let runtime = b.makeLogicRuntime(appElement: f.app, childrenResultHandler: { element in
                guard !missingDescription, element == cell else { return nil }
                let error: AXError = fault == "unsupported" ? .attributeUnsupported :
                    (fault == "noValue" ? .noValue : .cannotComplete)
                return .failure(.init(raw: error.rawValue))
            }, setAttributeHandler: nil, performActionHandler: { _, _ in true })
            let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
            #expect(throws: EventListReadbackCollectorError.contextChanged) { try attempt.result.get() }
            #expect(throws: EventListReadbackCollectorError.contextChanged) { try Self.collect(f, runtime: runtime) }
            #expect(b.setCalls.isEmpty)
        }
    }

    @Test(arguments: [AXError.failure, .attributeUnsupported, .cannotComplete])
    func unreadableVisibleDataCellCannotAuthorizePaging(status: AXError) {
        let f = Self.fixture(rowCount: 2)
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        b.setAttribute(f.table, "AXVisibleRows", f.rows)
        let cell = AXHelpers.getChildren(f.rows[1], runtime: b.makeAXRuntime())[2]
        let runtime = b.makeLogicRuntime(appElement: f.app, childrenResultHandler: { element in
            element == cell ? .failure(.init(raw: status.rawValue)) : nil
        }, setAttributeHandler: nil, performActionHandler: { _, _ in true })
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        #expect(throws: EventListReadbackCollectorError.contextChanged) { try attempt.result.get() }
        #expect(!attempt.rowSelectionWriteAttempted)
        #expect(b.setCalls.isEmpty)
    }

    @Test(arguments: ["extraCell", "extraChild", "missingThenShared", "shortThenShared"])
    func malformedRowsNeverAuthorizeSelection(fault: String) {
        let f = Self.fixture(rowCount: 2)
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        let ax = b.makeAXRuntime()
        var cells = AXHelpers.getChildren(f.rows[1], runtime: ax)
        switch fault {
        case "extraCell": cells.append(b.element(6001))
        case "extraChild": b.setChildren(cells[4], [b.element(6002), b.element(6003)])
        default:
            if fault == "missingThenShared" { b.setChildren(cells[2], []) }
            else { cells.removeLast() }
            cells[6] = cells[5]
        }
        b.setChildren(f.rows[1], cells)
        let runtime = b.makeLogicRuntime(appElement: f.app, setAttributeHandler: { _, _, _ in true },
            performActionHandler: { _, _ in true })
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        #expect(throws: EventListReadbackCollectorError.self) { try attempt.result.get() }
        #expect(!attempt.rowSelectionWriteAttempted)
        #expect(b.setCalls.isEmpty)
    }

    @Test(arguments: ["flags", "timing", "channel", "peerCell", "peerValue"])
    func sharedEventFieldsRefuseBeforeMaterialization(fault: String) throws {
        let f = Self.fixture(rowCount: 2)
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        let ax = b.makeAXRuntime()
        let first = AXHelpers.getChildren(f.rows[0], runtime: ax)
        var second = AXHelpers.getChildren(f.rows[1], runtime: ax)
        switch fault {
        case "flags": second[1] = second[0]
        case "timing": b.setChildren(second[7], AXHelpers.getChildren(second[2], runtime: ax))
        case "channel": b.setChildren(second[5], AXHelpers.getChildren(second[4], runtime: ax))
        case "peerCell": second[6] = first[6]
        default: b.setChildren(second[5], AXHelpers.getChildren(first[5], runtime: ax))
        }
        b.setChildren(f.rows[1], second)
        let runtime = b.makeLogicRuntime(appElement: f.app, setAttributeHandler: { _, _, _ in true },
            performActionHandler: { _, _ in true })
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        #expect(throws: EventListReadbackCollectorError.contextChanged) { try attempt.result.get() }
        #expect(!attempt.rowSelectionWriteAttempted)
        #expect(throws: EventListReadbackCollectorError.contextChanged) { try Self.collect(f, runtime: runtime) }
        #expect(b.setCalls.isEmpty)
    }

    @Test func sharedFieldAfterSelectionStopsPagingAndRestoresOriginalRow() throws {
        let f = Self.fixture(rowCount: 3, hollowRows: [1, 2])
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        let cells = AXHelpers.getChildren(f.rows[1], runtime: b.makeAXRuntime())
        let counter = SelectionCounter()
        let runtime = b.makeLogicRuntime(appElement: f.app, setAttributeHandler: { element, key, value in
            guard element == f.table, key == kAXSelectedRowsAttribute as String,
                  let selected = (value as? [AXUIElement])?.first,
                  let index = f.rows.firstIndex(of: selected) else { return false }
            counter.selectedIndices.append(index)
            b.setAttribute(element, key, value)
            if index == 1 {
                b.setAttribute(f.rowFields[1].position, kAXDescriptionAttribute as String, "1 1 1 1")
                b.setAttribute(f.rowFields[1].value, kAXValueDescriptionAttribute as String, "100")
                b.setChildren(cells[5], [f.rowFields[0].number])
            }
            return true
        }, performActionHandler: { _, _ in true })
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        #expect(throws: EventListReadbackCollectorError.contextChanged) { try attempt.result.get() }
        #expect(counter.selectedIndices == [1, 0])
        #expect(attempt.rowSelectionRestored)
    }

    @Test(arguments: ["missing", "duplicate", "gap", "boolean", "fraction"])
    func inconsistentEventIndicesRefuseBeforeSelection(fault: String) throws {
        let f = Self.fixture(rowCount: 3, hollowRows: [2])
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        switch fault {
        case "missing": b.removeAttribute(f.rows[1], "AXIndex")
        case "duplicate": b.setAttribute(f.rows[1], "AXIndex", 0)
        case "gap": b.setAttribute(f.rows[1], "AXIndex", 3)
        case "boolean": b.setAttribute(f.rows[1], "AXIndex", true)
        default: b.setAttribute(f.rows[1], "AXIndex", 1.5)
        }
        let runtime = Self.toggleEventTabRuntime(f)
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        #expect(throws: EventListReadbackCollectorError.contextChanged) { try attempt.result.get() }
        #expect(!attempt.rowSelectionWriteAttempted)
        #expect(throws: EventListReadbackCollectorError.contextChanged) { try Self.collect(f, runtime: runtime) }
        #expect(b.setCalls.isEmpty)
    }

    @Test func changedIndexOnSameRowHandleRevokesRestoration() {
        let f = Self.fixture(rowCount: 2, hollowRows: [1])
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        let counter = SelectionCounter()
        let runtime = b.makeLogicRuntime(appElement: f.app, setAttributeHandler: { element, key, value in
            counter.writes += 1
            b.setAttribute(element, key, value)
            b.setAttribute(f.rows[0], "AXIndex", 1)
            return true
        }, performActionHandler: { _, _ in true })
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        #expect(attempt.rowSelectionWriteAttempted)
        #expect(!attempt.rowSelectionRestored)
        #expect(counter.writes == 1)
    }

    @Test func publicPartialObserverDoesNotWriteWhenEveryRowIsAlreadyMaterialized() throws {
        let fixture = Self.fixture(rowCount: 3)
        let counter = SelectionCounter()
        fixture.builder.setAttribute(fixture.eventTab, kAXValueAttribute as String, 1)
        let runtime = fixture.builder.makeLogicRuntime(
            appElement: fixture.app,
            setAttributeHandler: { _, _, _ in
                counter.writes += 1
                return true
            },
            performActionHandler: { _, _ in true }
        )

        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        let observation = try attempt.result.get()

        #expect(observation.rows.count == 3)
        #expect(observation.rows == observation.verificationRows)
        #expect(counter.writes == 0)
        #expect(!attempt.rowSelectionWriteAttempted)
        #expect(attempt.rowSelectionRestored)
    }

    @Test func eventMetadataWithoutHelpUsesItsOwnDescription() throws {
        let f = try Self.arrangeFixture(hollow: true)
        let b = f.builder
        let runtime = Self.materializingRuntime(f, probe: Probe(), attributeValueResultHandler: { element, key in
            guard let help = b.attributeValue(element, kAXHelpAttribute) as? String,
                  help == "Region Path" || help == "Number of Items" else { return nil }
            if key == kAXHelpAttribute { return .failure(.init(raw: AXError.noValue.rawValue)) }
            if key == kAXDescriptionAttribute { return .success(help as NSString) }
            return nil
        })
        let observation = try EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime).result.get()
        #expect(observation.rows.count == 2)
    }

    @Test(arguments: ["timeout", "malformed", "unsupported", "unrelated"])
    func competingMetadataRequiresReadableHelp(fault: String) throws {
        let f = try Self.arrangeFixture(hollow: true)
        let b = f.builder
        let pane = b.element(3), sibling = b.element(5030)
        b.setRole(sibling, kAXStaticTextRole as String)
        b.setChildren(pane, b.makeAXRuntime().children(pane) + [sibling])
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueResultHandler: { element, key in
            guard element == sibling, key == kAXHelpAttribute as String else { return nil }
            if fault == "unrelated" { return .success("Other" as NSString) }
            if fault == "malformed" { return .success(NSNumber(value: 2)) }
            let status: AXError = fault == "timeout" ? .cannotComplete : .attributeUnsupported
            return .failure(.init(raw: status.rawValue))
        })
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        if fault == "unsupported" || fault == "unrelated" {
            let observation = try attempt.result.get()
            #expect(observation.rows.count == 2)
        } else {
            #expect(throws: EventListReadbackCollectorError.regionPathMissing) {
                _ = try attempt.result.get()
            }
            #expect(!attempt.rowSelectionWriteAttempted)
            #expect(probe.writes == 0)
        }
    }

    @Test(arguments: ["Region Path", "Number of Items"], ["timeout", "malformed", "unsupported"])
    func metadataTitleCannotMaskAnUnreadableValue(label: String, fault: String) throws {
        let f = try Self.arrangeFixture(hollow: true)
        let b = f.builder
        let field = try #require(b.makeAXRuntime().children(b.element(3)).first {
            b.attributeValue($0, kAXHelpAttribute as String) as? String == label
        })
        let title = try #require(b.attributeValue(field, kAXValueAttribute as String) as? String)
        b.setAttribute(field, kAXTitleAttribute as String, title)
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueHandler: { element, key in
            guard element == field, key == kAXValueAttribute as String else { return nil }
            return .some(fault == "malformed" ? NSNumber(value: 2) : nil)
        }, attributeValueResultHandler: { element, key in
            guard element == field, key == kAXValueAttribute as String else { return nil }
            if fault == "malformed" { return .success(NSNumber(value: 2)) }
            let status: AXError = fault == "timeout" ? .cannotComplete : .attributeUnsupported
            return .failure(.init(raw: status.rawValue))
        })
        if fault == "unsupported" {
            let read = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            #expect(read.rawRegionPath == "Region 1")
            #expect(read.rawItemCountText == "2 Events")
            #expect(probe.writes == 2)
        } else {
            let failure = try #require(throws: SelectedRegionEventListReader.ReadAttemptFailure.self) {
                _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            }
            #expect(!failure.rowSelectionWriteAttempted)
            #expect(probe.writes == 0)
        }
    }

    @Test(arguments: ["timeout", "malformed", "absent"])
    func eventTabRequiresKnownTitleBeforeSelection(fault: String) throws {
        let f = try Self.arrangeFixture(hollow: true)
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueHandler: { element, key in
            guard element == f.eventTab, key == kAXTitleAttribute as String else { return nil }
            return .some(fault == "malformed" ? NSNumber(value: 1) : nil)
        }, attributeValueResultHandler: { element, key in
            guard element == f.eventTab, key == kAXTitleAttribute as String else { return nil }
            if fault == "malformed" { return .success(NSNumber(value: 1)) }
            let status: AXError = fault == "timeout" ? .cannotComplete : .attributeUnsupported
            return .failure(.init(raw: status.rawValue))
        })
        if fault == "absent" {
            let read = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            #expect(read.rawRegionPath == "Region 1")
            #expect(probe.writes == 2)
        } else {
            let failure = try #require(throws: SelectedRegionEventListReader.ReadAttemptFailure.self) {
                _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            }
            #expect(failure.refusal == .eventListObservationUnavailable)
            #expect(!failure.rowSelectionWriteAttempted)
            #expect(probe.writes == 0)
        }
    }

    @Test func publicPartialObserverReportsUnreadableBaselineBeforeAnyWrite() {
        let fixture = Self.fixture(rowCount: 3, hollowRows: [1, 2])
        let counter = SelectionCounter()
        fixture.builder.setAttribute(fixture.eventTab, kAXValueAttribute as String, 1)
        let runtime = fixture.builder.makeLogicRuntime(
            appElement: fixture.app,
            attributeValueResultHandler: { element, attribute in
                if element == fixture.table,
                   attribute == (kAXSelectedRowsAttribute as String) {
                    return .failure(.init(raw: AXError.cannotComplete.rawValue))
                }
                return nil
            },
            setAttributeHandler: { _, _, _ in
                counter.writes += 1
                return true
            },
            performActionHandler: { _, _ in true }
        )

        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)

        #expect(throws: EventListReadbackCollectorError.rowSelectionBaselineUnavailable(
            status: AXError.cannotComplete.rawValue
        )) {
            _ = try attempt.result.get()
        }
        #expect(counter.writes == 0)
        #expect(!attempt.rowSelectionWriteAttempted)
        #expect(!attempt.rowSelectionRestored)
    }

    @Test func publicPartialObserverReportsMalformedBaselineBeforeAnyWrite() {
        let fixture = Self.fixture(rowCount: 3, hollowRows: [1, 2])
        let counter = SelectionCounter()
        fixture.builder.setAttribute(fixture.eventTab, kAXValueAttribute as String, 1)
        let runtime = fixture.builder.makeLogicRuntime(
            appElement: fixture.app,
            attributeValueResultHandler: { element, attribute in
                if element == fixture.table,
                   attribute == (kAXSelectedRowsAttribute as String) {
                    return .success("not rows" as NSString)
                }
                return nil
            },
            setAttributeHandler: { _, _, _ in
                counter.writes += 1
                return true
            },
            performActionHandler: { _, _ in true }
        )

        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)

        #expect(throws: EventListReadbackCollectorError.rowSelectionBaselineMalformed) {
            _ = try attempt.result.get()
        }
        #expect(counter.writes == 0)
        #expect(!attempt.rowSelectionWriteAttempted)
        #expect(!attempt.rowSelectionRestored)
    }

    @Test(arguments: [false, true])
    func rowOrderChangedDuringSelectionReadBlocksWrite(restoring: Bool) {
        let f = Self.fixture(rowCount: 2, hollowRows: [1])
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        let probe = Probe()
        let runtime = Self.materializingRuntime(f, probe: probe, attributeValueHandler: { element, key in
            // After materialization both passes read row zero. Wait for the
            // second pass so a between-pass selection check cannot fire the fault.
            if element == f.rowFields[0].number, key == kAXValueAttribute as String,
               probe.writes == (restoring ? 1 : 0) {
                probe.reads += 1
                probe.armed = probe.reads == (restoring ? 2 : 1)
            }
            if probe.armed, element == f.table, key == kAXSelectedRowsAttribute as String {
                b.setAttribute(f.table, "AXRows", Array(f.rows.reversed()))
                probe.pending = true
            }
            return nil
        })
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        #expect(probe.pending)
        #expect(probe.writes == (restoring ? 1 : 0))
        if restoring {
            #expect(attempt.rowSelectionWriteAttempted)
            #expect(!attempt.rowSelectionRestored)
            #expect(throws: EventListReadbackCollectorError.rowSelectionRestorationFailed(primary: nil)) {
                _ = try attempt.result.get()
            }
        } else {
            #expect(!attempt.rowSelectionWriteAttempted)
            #expect(throws: EventListReadbackCollectorError.contextChanged) { _ = try attempt.result.get() }
        }
    }

    @Test func publicPartialObserverReportsRestorationReadbackFailure() {
        let fixture = Self.fixture(rowCount: 3, hollowRows: [1, 2])
        let builder = fixture.builder
        let counter = SelectionCounter()
        builder.setAttribute(fixture.eventTab, kAXValueAttribute as String, 1)
        let runtime = builder.makeLogicRuntime(
            appElement: fixture.app,
            setAttributeHandler: { element, attribute, value in
                guard element == fixture.table,
                      attribute == (kAXSelectedRowsAttribute as String) else {
                    builder.setAttribute(element, attribute, value)
                    return true
                }
                counter.writes += 1
                // The first write materializes the table. The restoration write reports success
                // without changing the selection, so exact readback must fail the whole attempt.
                guard counter.writes == 1 else { return true }
                builder.setAttribute(element, attribute, value)
                for field in fixture.rowFields {
                    builder.setAttribute(field.position, kAXDescriptionAttribute as String, "1 1 1 1")
                    builder.setAttribute(field.number, kAXValueAttribute as String, 60)
                    builder.setAttribute(field.value, kAXValueDescriptionAttribute as String, "100")
                }
                return true
            },
            performActionHandler: { _, _ in true }
        )

        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)

        #expect(throws: EventListReadbackCollectorError.rowSelectionRestorationFailed(primary: nil)) {
            _ = try attempt.result.get()
        }
        #expect(attempt.rowSelectionWriteAttempted)
        #expect(!attempt.rowSelectionRestored)
        #expect(counter.writes == 2)
    }

    @Test func publicPartialObserverStopsBeforeForwardSelectionWhenCancellationWasRequested() {
        let fixture = Self.fixture(rowCount: 3, hollowRows: [1, 2])
        let counter = SelectionCounter()
        let access = AccessBoundaryState()
        access.requestCancellation()
        fixture.builder.setAttribute(fixture.eventTab, kAXValueAttribute as String, 1)
        let runtime = fixture.builder.makeLogicRuntime(
            appElement: fixture.app,
            setAttributeHandler: { _, _, _ in
                counter.writes += 1
                return true
            },
            performActionHandler: { _, _ in true }
        )
        let context = OperationTraceContext(
            mutationGateAcquired: true,
            ownsGate: { access.ownsGate },
            cancellationRequested: { access.cancellationRequested }
        )

        let attempt = OperationTraceContext.$current.withValue(context) {
            EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        }

        #expect(throws: EventListReadbackCollectorError.rowSelectionFailed(index: 1)) {
            _ = try attempt.result.get()
        }
        #expect(counter.writes == 0)
        #expect(!attempt.rowSelectionWriteAttempted)
        #expect(attempt.rowSelectionRestored)
    }

    @Test func publicPartialObserverStopsBeforeForwardSelectionWhenGateWasReclaimed() {
        let fixture = Self.fixture(rowCount: 3, hollowRows: [1, 2])
        let counter = SelectionCounter()
        let access = AccessBoundaryState()
        access.reclaimGate()
        fixture.builder.setAttribute(fixture.eventTab, kAXValueAttribute as String, 1)
        let runtime = fixture.builder.makeLogicRuntime(
            appElement: fixture.app,
            setAttributeHandler: { _, _, _ in
                counter.writes += 1
                return true
            },
            performActionHandler: { _, _ in true }
        )
        let context = OperationTraceContext(
            mutationGateAcquired: true,
            ownsGate: { access.ownsGate }
        )

        let attempt = OperationTraceContext.$current.withValue(context) {
            EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        }

        #expect(throws: EventListReadbackCollectorError.rowSelectionFailed(index: 1)) {
            _ = try attempt.result.get()
        }
        #expect(counter.writes == 0)
        #expect(!attempt.rowSelectionWriteAttempted)
        #expect(attempt.rowSelectionRestored)
    }

    @Test func publicPartialObserverSkipsLateRestorationAfterGateReclamation() {
        let fixture = Self.fixture(rowCount: 3, hollowRows: [1, 2])
        let builder = fixture.builder
        let counter = SelectionCounter()
        let access = AccessBoundaryState()
        builder.setAttribute(fixture.eventTab, kAXValueAttribute as String, 1)
        let runtime = builder.makeLogicRuntime(
            appElement: fixture.app,
            setAttributeHandler: { element, attribute, value in
                guard element == fixture.table,
                      attribute == (kAXSelectedRowsAttribute as String) else {
                    builder.setAttribute(element, attribute, value)
                    return true
                }
                counter.writes += 1
                builder.setAttribute(element, attribute, value)
                if counter.writes == 1 {
                    for field in fixture.rowFields {
                        builder.setAttribute(field.position, kAXDescriptionAttribute as String, "1 1 1 1")
                        builder.setAttribute(field.number, kAXValueAttribute as String, 60)
                        builder.setAttribute(field.value, kAXValueDescriptionAttribute as String, "100")
                    }
                    access.reclaimGate()
                }
                return true
            },
            performActionHandler: { _, _ in true }
        )
        let context = OperationTraceContext(
            mutationGateAcquired: true,
            ownsGate: { access.ownsGate }
        )

        let attempt = OperationTraceContext.$current.withValue(context) {
            EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        }

        #expect(throws: EventListReadbackCollectorError.rowSelectionRestorationFailed(primary: nil)) {
            _ = try attempt.result.get()
        }
        #expect(counter.writes == 1)
        #expect(attempt.rowSelectionWriteAttempted)
        #expect(!attempt.rowSelectionRestored)
    }

    @Test func publicPartialObserverRestoresAfterCancellationWhileClaimIsStillOwned() throws {
        let fixture = Self.fixture(rowCount: 3, hollowRows: [1, 2])
        let builder = fixture.builder
        let counter = SelectionCounter()
        let access = AccessBoundaryState()
        builder.setAttribute(fixture.eventTab, kAXValueAttribute as String, 1)
        let runtime = builder.makeLogicRuntime(
            appElement: fixture.app,
            setAttributeHandler: { element, attribute, value in
                guard element == fixture.table,
                      attribute == (kAXSelectedRowsAttribute as String) else {
                    builder.setAttribute(element, attribute, value)
                    return true
                }
                counter.writes += 1
                builder.setAttribute(element, attribute, value)
                if counter.writes == 1 {
                    for field in fixture.rowFields {
                        builder.setAttribute(field.position, kAXDescriptionAttribute as String, "1 1 1 1")
                        builder.setAttribute(field.number, kAXValueAttribute as String, 60)
                        builder.setAttribute(field.value, kAXValueDescriptionAttribute as String, "100")
                    }
                    access.requestCancellation()
                }
                return true
            },
            performActionHandler: { _, _ in true }
        )
        let context = OperationTraceContext(
            mutationGateAcquired: true,
            ownsGate: { access.ownsGate },
            cancellationRequested: { access.cancellationRequested }
        )

        let attempt = OperationTraceContext.$current.withValue(context) {
            EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        }

        _ = try attempt.result.get()
        #expect(counter.writes == 2)
        #expect(attempt.rowSelectionWriteAttempted)
        #expect(attempt.rowSelectionRestored)
        #expect(access.ownsGate)
    }

    @Test func unreadableOriginalRowSelectionRefusesBeforeAnyActuation() throws {
        let fixture = Self.fixture(rowCount: 3, hollowRows: [1, 2])
        let selectionCounter = SelectionCounter()
        let actionCounter = MenuActionCounter()
        let runtime = fixture.builder.makeLogicRuntime(
            appElement: fixture.app,
            attributeValueResultHandler: { element, attribute in
                if element == fixture.table,
                   attribute == (kAXSelectedRowsAttribute as String) {
                    return .failure(.init(raw: AXError.cannotComplete.rawValue))
                }
                return nil
            },
            setAttributeHandler: { _, _, _ in
                selectionCounter.writes += 1
                return true
            },
            performActionHandler: { _, action in
                actionCounter.actions.append(action)
                return true
            }
        )

        #expect(throws: EventListReadbackCollectorError.rowSelectionBaselineUnavailable(
            status: AXError.cannotComplete.rawValue
        )) {
            try Self.collect(fixture, runtime: runtime)
        }
        #expect(selectionCounter.writes == 0)
        #expect(actionCounter.actions.isEmpty)
    }

    @Test func malformedOriginalRowSelectionRefusesBeforeAnyActuation() throws {
        let fixture = Self.fixture(rowCount: 3, hollowRows: [1, 2])
        let selectionCounter = SelectionCounter()
        let actionCounter = MenuActionCounter()
        let runtime = fixture.builder.makeLogicRuntime(
            appElement: fixture.app,
            attributeValueResultHandler: { element, attribute in
                if element == fixture.table,
                   attribute == (kAXSelectedRowsAttribute as String) {
                    return .success("not rows" as NSString)
                }
                return nil
            },
            setAttributeHandler: { _, _, _ in
                selectionCounter.writes += 1
                return true
            },
            performActionHandler: { _, action in
                actionCounter.actions.append(action)
                return true
            }
        )

        #expect(throws: EventListReadbackCollectorError.rowSelectionBaselineMalformed) {
            try Self.collect(fixture, runtime: runtime)
        }
        #expect(selectionCounter.writes == 0)
        #expect(actionCounter.actions.isEmpty)
    }

    @Test(arguments: [true, false])
    func rowIndexMustStillMatchBetweenPasses(legacy: Bool) {
        let f = Self.fixture()
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        let probe = Probe()
        let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, key in
            if key == kAXValueAttribute as String && element == f.rowFields[1].number {
                probe.reads += 1
                b.setAttribute(f.rows[0], "AXIndex", probe.reads == 1 ? 1 : 0)
            }
            return nil
        }, setAttributeHandler: nil, performActionHandler: { _, _ in true })
        if legacy {
            #expect(throws: EventListReadbackCollectorError.contextChanged) { try Self.collect(f, runtime: runtime) }
        } else {
            let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
            #expect(throws: EventListReadbackCollectorError.contextChanged) { try attempt.result.get() }
        }
    }

    @Test(arguments: ["1,000 Events", " 1,000개의 이벤트", "1000 Events", "1000개의 이벤트", "2 Events", "0개의 이벤트"])
    func stableButContradictoryEventCountRefusesBeforeSelection(display: String) {
        let f = Self.fixture(rowCount: 3, hollowRows: [2])
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        let counter = SelectionCounter()
        let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, key in
            guard key == kAXValueAttribute as String,
                  b.attributeValue(element, kAXHelpAttribute as String) as? String == "Number of Items"
            else { return nil }
            return .some(display as NSString)
        }, setAttributeHandler: { _, _, _ in
            counter.writes += 1
            return false
        }, performActionHandler: { _, _ in true })
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        #expect(throws: EventListReadbackCollectorError.contextChanged) { try attempt.result.get() }
        #expect(!attempt.rowSelectionWriteAttempted)
        #expect(throws: EventListReadbackCollectorError.contextChanged) { try Self.collect(f, runtime: runtime) }
        #expect(counter.writes == 0)
    }

    @Test(arguments: ["Region Path", "Number of Items"])
    func reusedTableRefusesBeforeSelectingRows(label: String) throws {
        let f = Self.fixture(rowCount: 3, hollowRows: [1, 2])
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        let probe = Probe()
        let counter = SelectionCounter()
        let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, key in
            guard key == kAXValueAttribute as String,
                  b.attributeValue(element, kAXHelpAttribute as String) as? String == label else { return nil }
            probe.reads += 1
            return probe.reads == 1 ? nil : .some("changed" as NSString)
        }, setAttributeHandler: { _, _, _ in
            counter.writes += 1
            return false
        }, performActionHandler: { _, _ in true })
        #expect(throws: EventListReadbackCollectorError.contextChanged) { try Self.collect(f, runtime: runtime) }
        #expect(counter.writes == 0)
    }

    @Test(arguments: [false, true], ["Num", "값"])
    func changedHeaderRevokesRowSelection(afterWrite: Bool, replacement: String) throws {
        let f = Self.fixture(rowCount: 3, hollowRows: [1, 2])
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        let probe = Probe()
        let counter = SelectionCounter()
        let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, key in
            let title = b.attributeValue(element, kAXTitleAttribute as String) as? String
            // Filters are read after the ordered headers have been bound.
            if key == kAXValueAttribute as String, title == "Notes" { probe.reads += 1 }
            guard key == kAXTitleAttribute as String, title == "Val",
                  afterWrite ? counter.writes > 0 : probe.reads > 0 else { return nil }
            return .some(replacement as NSString)
        }, setAttributeHandler: { element, key, value in
            counter.writes += 1
            b.setAttribute(element, key, value)
            return true
        }, performActionHandler: { _, _ in true })
        let expected: EventListReadbackCollectorError = afterWrite
            ? .rowSelectionRestorationFailed(primary: .contextChanged) : .contextChanged
        #expect(throws: expected) { try Self.collect(f, runtime: runtime) }
        #expect(counter.writes == (afterWrite ? 1 : 0))
    }

    @Test(arguments: [false, true])
    func changedNoteFilterRevokesRowSelection(afterWrite: Bool) throws {
        let f = Self.fixture(rowCount: 3, hollowRows: [1, 2])
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        let probe = Probe()
        let counter = SelectionCounter()
        let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, key in
            guard key == kAXValueAttribute as String,
                  b.attributeValue(element, kAXTitleAttribute as String) as? String == "Notes" else { return nil }
            probe.reads += 1
            let changed = afterWrite ? counter.writes > 0 : probe.reads > 1
            return changed ? .some(NSNumber(value: 0)) : nil
        }, setAttributeHandler: { element, key, value in
            counter.writes += 1
            b.setAttribute(element, key, value)
            return true
        }, performActionHandler: { _, _ in true })
        let expected: EventListReadbackCollectorError = afterWrite
            ? .rowSelectionRestorationFailed(primary: .contextChanged) : .contextChanged
        #expect(throws: expected) { try Self.collect(f, runtime: runtime) }
        #expect(counter.writes == (afterWrite ? 1 : 0))
    }

    @Test func regionSwitchAfterSelectionRevokesFurtherWritesIncludingCleanup() throws {
        let f = Self.fixture(rowCount: 3, hollowRows: [1, 2])
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        let counter = SelectionCounter()
        let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, key in
            guard counter.writes > 0, key == kAXValueAttribute as String,
                  b.attributeValue(element, kAXHelpAttribute as String) as? String == "Region Path" else { return nil }
            return .some("Other" as NSString)
        }, setAttributeHandler: { element, key, value in
            counter.writes += 1
            b.setAttribute(element, key, value)
            return true
        }, performActionHandler: { _, _ in true })
        #expect(throws: EventListReadbackCollectorError.rowSelectionRestorationFailed(primary: .contextChanged)) {
            try Self.collect(f, runtime: runtime)
        }
        #expect(counter.writes == 1)
    }

    @Test func successfulHarvestRefusesWhenOriginalRowSelectionCannotBeRestored() throws {
        let fixture = Self.fixture(rowCount: 3, hollowRows: [1, 2])
        let builder = fixture.builder
        let table = fixture.table
        let rows = fixture.rows
        let fields = fixture.rowFields
        let eventTab = fixture.eventTab
        let counter = SelectionCounter()
        let runtime = builder.makeLogicRuntime(
            appElement: fixture.app,
            setAttributeHandler: { element, attribute, value in
                if element == table, attribute == (kAXSelectedRowsAttribute as String) {
                    counter.writes += 1
                    // The host can report a successful AX write without changing the selection.
                    // The collector must read back the exact original row instead of trusting it.
                    guard counter.writes == 1 else { return true }
                    builder.setAttribute(element, attribute, value)
                    for field in fields {
                        builder.setAttribute(field.position, kAXDescriptionAttribute as String, "1 1 1 1")
                        builder.setAttribute(field.number, kAXValueAttribute as String, 60)
                        builder.setAttribute(field.value, kAXValueDescriptionAttribute as String, "100")
                    }
                    return true
                }
                builder.setAttribute(element, attribute, value)
                return true
            },
            performActionHandler: { element, action in
                guard element == eventTab, action == (kAXPressAction as String) else { return true }
                let old = (builder.attributeValue(eventTab, kAXValueAttribute as String) as? Int) ?? 0
                builder.setAttribute(eventTab, kAXValueAttribute as String, old == 0 ? 1 : 0)
                return true
            }
        )

        #expect(throws: EventListReadbackCollectorError.rowSelectionRestorationFailed(primary: nil)) {
            try Self.collect(fixture, runtime: runtime)
        }
        let selected: [AXUIElement]? = builder.attributeValue(
            table,
            kAXSelectedRowsAttribute as String
        ) as? [AXUIElement]
        #expect(selected?.first == rows[1])
    }

    @Test func rowSelectionRestorationFailurePreservesThePrimaryRefusal() throws {
        let fixture = Self.fixture(
            rowCount: 3,
            hollowRows: [1, 2],
            timeMark: "✓",
            positionText: "01:00:00:00.00"
        )
        let builder = fixture.builder
        let table = fixture.table
        let fields = fixture.rowFields
        let eventTab = fixture.eventTab
        let counter = SelectionCounter()
        let runtime = builder.makeLogicRuntime(
            appElement: fixture.app,
            setAttributeHandler: { element, attribute, value in
                if element == table, attribute == (kAXSelectedRowsAttribute as String) {
                    counter.writes += 1
                    guard counter.writes == 1 else { return false }
                    builder.setAttribute(element, attribute, value)
                    for field in fields {
                        builder.setAttribute(field.position, kAXDescriptionAttribute as String, "01:00:00:00.00")
                        builder.setAttribute(field.number, kAXValueAttribute as String, 60)
                        builder.setAttribute(field.value, kAXValueDescriptionAttribute as String, "100")
                    }
                    return true
                }
                builder.setAttribute(element, attribute, value)
                return true
            },
            performActionHandler: { element, action in
                guard element == eventTab, action == (kAXPressAction as String) else { return true }
                let old = (builder.attributeValue(eventTab, kAXValueAttribute as String) as? Int) ?? 0
                builder.setAttribute(eventTab, kAXValueAttribute as String, old == 0 ? 1 : 0)
                return true
            }
        )

        #expect(throws: EventListReadbackCollectorError.rowSelectionRestorationFailed(primary: .timeDisplayEnabled)) {
            try Self.collect(fixture, runtime: runtime)
        }
    }

    @Test func materializationExhaustionIsIncomplete() throws {
        let fixture = Self.fixture(rowCount: 65, hollowRows: Set(1..<65))
        let counter = SelectionCounter()
        let builder = fixture.builder
        let table = fixture.table
        let eventTab = fixture.eventTab
        let runtime = builder.makeLogicRuntime(
            appElement: fixture.app,
            setAttributeHandler: { element, attribute, value in
                if element == table, attribute == kAXSelectedRowsAttribute as String { counter.writes += 1 }
                builder.setAttribute(element, attribute, value)
                return true
            },
            performActionHandler: { element, action in
                guard element == eventTab, action == (kAXPressAction as String) else { return true }
                let old = (builder.attributeValue(eventTab, kAXValueAttribute as String) as? Int) ?? 0
                builder.setAttribute(eventTab, kAXValueAttribute as String, old == 0 ? 1 : 0)
                return true
            }
        )
        #expect(throws: EventListReadbackCollectorError.harvestIncomplete(populated: 1, total: 65, passes: 1)) {
            try Self.collect(fixture, runtime: runtime)
        }
        #expect(counter.writes == 2) // one selection and its inverse
        let restored = try #require(builder.attributeValue(table, kAXSelectedRowsAttribute as String) as? [AXUIElement])
        #expect(restored == [fixture.rows[0]])
    }

    @Test func timeDisplayIsRefused() throws {
        let fixture = Self.fixture(timeMark: "✓", positionText: "01:00:00:00.00")
        #expect(throws: EventListReadbackCollectorError.timeDisplayEnabled) {
            try Self.collect(fixture, runtime: Self.toggleEventTabRuntime(fixture))
        }
    }

    @Test(arguments: [true, false])
    func driftDuringSecondPassPreventsViewMenu(indexDrift: Bool) {
        let f = Self.fixture(viewMenuInitiallyOpen: false)
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        let probe = Probe()
        let counter = MenuActionCounter()
        let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, key in
            if key == kAXValueAttribute as String && element == f.rowFields[1].number {
                probe.reads += 1
                if probe.reads == 2 {
                    if indexDrift { b.setAttribute(f.rows[0], "AXIndex", 1) }
                    else { b.setAttribute(f.table, kAXSelectedRowsAttribute as String, [f.rows[1]]) }
                }
            }
            return nil
        }, setAttributeHandler: nil, performActionHandler: { element, action in
            if CFEqual(element, f.viewButton) { counter.actions.append(action) }
            return false
        })
        #expect(throws: EventListReadbackCollectorError.contextChanged) { try Self.collect(f, runtime: runtime) }
        #expect(probe.reads == 2)
        #expect(counter.actions.isEmpty)
    }

    @Test func aViewMenuOpenedByTheCollectorIsCancelledAfterSuccess() throws {
        let fixture = Self.fixture(viewMenuInitiallyOpen: false)
        let (runtime, counter) = Self.ownedViewMenuRuntime(fixture)

        _ = try Self.collect(fixture, runtime: runtime)

        #expect(counter.actions == [kAXShowMenuAction as String, kAXCancelAction as String])
        #expect(AXHelpers.getChildren(fixture.viewButton, runtime: runtime.ax).isEmpty)
    }

    @Test func aViewMenuOpenedByTheCollectorIsCancelledAfterRefusal() throws {
        let fixture = Self.fixture(
            timeMark: "✓",
            positionText: "01:00:00:00.00",
            viewMenuInitiallyOpen: false
        )
        let (runtime, counter) = Self.ownedViewMenuRuntime(fixture)

        #expect(throws: EventListReadbackCollectorError.timeDisplayEnabled) {
            try Self.collect(fixture, runtime: runtime)
        }
        #expect(counter.actions == [kAXShowMenuAction as String, kAXCancelAction as String])
        #expect(AXHelpers.getChildren(fixture.viewButton, runtime: runtime.ax).isEmpty)
    }

    @Test(arguments: ["timeout", "malformed", "sibling"], [false, true])
    func unreadableTimeMarkCannotConfirmBeatDisplay(fault: String, alreadyOpen: Bool) throws {
        let fixture = Self.fixture(viewMenuInitiallyOpen: alreadyOpen)
        let (runtime, counter) = Self.ownedViewMenuRuntime(fixture, markFault: fault)
        #expect(throws: EventListReadbackCollectorError.displayModeUnavailable) {
            try Self.collect(fixture, runtime: runtime)
        }
        let expected = alreadyOpen ? [] : [kAXShowMenuAction as String, kAXCancelAction as String]
        #expect(counter.actions == expected)
    }

    @Test func absentTimeMarkStillPermitsBeatDisplay() throws {
        let fixture = Self.fixture(viewMenuInitiallyOpen: false)
        let (runtime, counter) = Self.ownedViewMenuRuntime(fixture, markFault: "absent")
        _ = try Self.collect(fixture, runtime: runtime)
        #expect(counter.actions == [kAXShowMenuAction as String, kAXCancelAction as String])
    }

    @Test func aMissingDisplayItemStillCancelsTheOwnedViewMenu() throws {
        let fixture = Self.fixture(viewMenuInitiallyOpen: false, includeDisplayMode: false)
        let (runtime, counter) = Self.ownedViewMenuRuntime(fixture)

        #expect(throws: EventListReadbackCollectorError.displayModeUnavailable) {
            try Self.collect(fixture, runtime: runtime)
        }
        #expect(counter.actions == [kAXShowMenuAction as String, kAXCancelAction as String])
    }

    @Test func aViewMenuThatWasAlreadyOpenIsNotCancelled() throws {
        let fixture = Self.fixture()
        let (runtime, counter) = Self.ownedViewMenuRuntime(fixture)

        _ = try Self.collect(fixture, runtime: runtime)

        #expect(counter.actions.isEmpty)
        #expect(AXHelpers.getChildren(fixture.viewButton, runtime: runtime.ax).count == 1)
    }

    @Test func anUnreadableBaselineDoesNotAcquireOrCancelTheUsersMenu() throws {
        let fixture = Self.fixture()
        let counter = MenuActionCounter()
        let runtime = fixture.builder.makeLogicRuntime(
            appElement: fixture.app,
            childrenHandler: { element in
                element == fixture.viewButton ? [] : nil
            },
            childrenResultHandler: { element in
                element == fixture.viewButton
                    ? .failure(.init(raw: AXError.cannotComplete.rawValue))
                    : nil
            },
            setAttributeHandler: nil,
            performActionHandler: { element, action in
                if element == fixture.eventTab, action == (kAXPressAction as String) {
                    let old = (fixture.builder.attributeValue(
                        fixture.eventTab,
                        kAXValueAttribute as String
                    ) as? Int) ?? 0
                    fixture.builder.setAttribute(
                        fixture.eventTab,
                        kAXValueAttribute as String,
                        old == 0 ? 1 : 0
                    )
                    return true
                }
                counter.actions.append(action)
                return true
            }
        )

        #expect(throws: EventListReadbackCollectorError.displayModeUnavailable) {
            try Self.collect(fixture, runtime: runtime)
        }
        #expect(counter.actions.isEmpty)
    }

    @Test(arguments: [false, true])
    func cancelledProviderDoesNotActivateTabOrOpenMenu(active: Bool) {
        let f = Self.fixture(viewMenuInitiallyOpen: false)
        f.builder.setAttribute(f.eventTab, kAXValueAttribute as String, active ? 1 : 0)
        let counter = MenuActionCounter()
        let runtime = f.builder.makeLogicRuntime(appElement: f.app, setAttributeHandler: nil,
            performActionHandler: { _, action in
                counter.actions.append(action)
                return false
            })
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { true },
                                            cancellationRequested: { true })
        OperationTraceContext.$current.withValue(context) {
            #expect(throws: EventListReadbackCollectorError.self) { try Self.collect(f, runtime: runtime) }
        }
        #expect(counter.actions.isEmpty)
    }

    @Test func reclaimedGatePreventsMenuAndTabCleanup() {
        let f = Self.fixture(viewMenuInitiallyOpen: false)
        let access = AccessBoundaryState()
        let counter = MenuActionCounter()
        let runtime = f.builder.makeLogicRuntime(appElement: f.app, setAttributeHandler: nil,
            performActionHandler: { element, action in
                counter.actions.append(action)
                if element == f.eventTab {
                    f.builder.setAttribute(element, kAXValueAttribute as String, 1)
                } else if element == f.viewButton {
                    f.builder.setChildren(element, [f.viewMenu])
                    access.reclaimGate()
                }
                return true
            })
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { access.ownsGate })
        OperationTraceContext.$current.withValue(context) {
            #expect(throws: EventListReadbackCollectorError.viewMenuDismissalFailed(primary: nil)) {
                try Self.collect(f, runtime: runtime)
            }
        }
        #expect(counter.actions == [kAXPressAction as String, kAXShowMenuAction as String])
    }

    @Test func aDelayedOwnedViewMenuIsObservedAndCancelled() throws {
        let fixture = Self.fixture(viewMenuInitiallyOpen: false)
        let (runtime, counter) = Self.ownedViewMenuRuntime(
            fixture,
            delayedAppearanceReads: 1
        )

        _ = try Self.collect(fixture, runtime: runtime)

        #expect(counter.actions == [kAXShowMenuAction as String, kAXCancelAction as String])
        #expect(counter.viewButtonReadsAfterShow >= 2)
    }

    @Test func anUnreadablePostCancelStateIsNotAcceptedAsClosed() throws {
        let fixture = Self.fixture(viewMenuInitiallyOpen: false)
        let (runtime, counter) = Self.ownedViewMenuRuntime(
            fixture,
            closureReadFails: true
        )

        do {
            _ = try Self.collect(fixture, runtime: runtime)
            Issue.record("expected View-menu restoration failure")
        } catch let error as EventListReadbackCollectorError {
            #expect(error.description.contains("View menu"))
        }
        #expect(counter.actions == [kAXShowMenuAction as String, kAXCancelAction as String])
    }

    @Test func cancelFailurePreservesThePrimaryRefusalAndReportsRestorationFailure() throws {
        let fixture = Self.fixture(
            timeMark: "✓",
            positionText: "01:00:00:00.00",
            viewMenuInitiallyOpen: false
        )
        let (runtime, counter) = Self.ownedViewMenuRuntime(fixture, cancelSucceeds: false)

        do {
            _ = try Self.collect(fixture, runtime: runtime)
            Issue.record("expected display-mode refusal plus View-menu restoration failure")
        } catch let error as EventListReadbackCollectorError {
            #expect(error == .viewMenuDismissalFailed(primary: .timeDisplayEnabled))
        }
        #expect(counter.actions == [kAXShowMenuAction as String, kAXCancelAction as String])
        #expect(AXHelpers.getChildren(fixture.viewButton, runtime: runtime.ax).count == 1)
    }

    @Test(arguments: [false, true])
    func hiddenNotesCannotAuthorizeRawRowsOrPaging(hollow: Bool) throws {
        let f = try Self.arrangeFixture(hollow: hollow)
        let b = f.builder
        let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, key in
            guard key == kAXValueAttribute as String,
                  b.attributeValue(element, kAXTitleAttribute as String) as? String == "Notes" else { return nil }
            return .some(NSNumber(value: 0))
        }, setAttributeHandler: nil, performActionHandler: { _, _ in true })
        do {
            _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            Issue.record("A filtered table supplied a selected-region observation")
        } catch {
            let body = try #require(sharedJSONObject(SelectedRegionEventListReader.refusalJSON(error)))
            #expect(body["reason"] as? String == "event_list_notes_hidden")
            #expect(!(try #require(body["row_selection_write_attempted"] as? Bool)))
            #expect(body["raw_rows"] == nil)
            #expect(body["region_ref"] == nil)
        }
        #expect(throws: EventListReadbackCollectorError.noteEventsHidden) { try Self.collect(f, runtime: runtime) }
        #expect(b.setCalls.isEmpty)
    }

    @Test func publicReaderDistinguishesUnavailableEventListInputs() throws {
        let cases: [(Fixture, String)] = [
            (try Self.arrangeFixture(omittedFilter: "Controller"), "event_list_filters_incomplete"),
            (try Self.arrangeFixture(headers: Self.headerTitles.filter { $0 != "Val" }), "event_list_columns_unavailable"),
            (try Self.arrangeFixture(headers: ["L", "M", "위치", "이름", "트랙", "길이"]), "event_list_at_region_level"),
            (try Self.arrangeFixture(), "event_list_tab_not_selected"),
        ]
        for (fixture, reason) in cases {
            let b = fixture.builder
            if reason == "event_list_tab_not_selected" {
                b.setAttribute(fixture.eventTab, kAXValueAttribute as String, 0)
            }
            let runtime = b.makeLogicRuntime(appElement: fixture.app)
            let failure = try #require(throws: SelectedRegionEventListReader.ReadAttemptFailure.self) {
                _ = try SelectedRegionEventListReader.readProduction(runtime: runtime)
            }
            let body = try #require(sharedJSONObject(SelectedRegionEventListReader.refusalJSON(failure)))
            #expect(body["reason"] as? String == reason)
            #expect(!failure.rowSelectionWriteAttempted)
            #expect(body["raw_rows"] == nil)
            #expect(body["region_ref"] == nil)
            #expect(b.setCalls.isEmpty)
        }
    }

    @Test func oneChangingCheckboxCannotSupplyTwoRequiredFilters() throws {
        let f = Self.fixture(omittedFilterTitle: "Controller")
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        let ax = b.makeAXRuntime()
        let pane: AXUIElement = try #require(AXHelpers.getAttribute(f.table, kAXParentAttribute, runtime: ax))
        let controls = AXHelpers.getChildren(pane, runtime: ax)
        let notes = try #require(controls.first { AXHelpers.getTitle($0, runtime: ax) == "Notes" })
        b.setChildren(pane, controls + [notes])
        let probe = Probe()
        let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, key in
            guard key == kAXTitleAttribute as String, CFEqual(element, notes) else { return nil }
            probe.reads += 1
            return .some((probe.reads.isMultiple(of: 2) ? "Controller" : "Notes") as NSString)
        }, setAttributeHandler: nil, performActionHandler: { _, _ in true })
        let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
        #expect(throws: EventListReadbackCollectorError.filterEvidenceIncomplete(title: "Controller")) {
            try attempt.result.get()
        }
        #expect(probe.reads >= 2)
        #expect(b.setCalls.isEmpty)
    }

    @Test func incompleteFilterSetIsRefused() throws {
        let fixture = Self.fixture(omittedFilterTitle: "Controller")
        #expect(throws: EventListReadbackCollectorError.filterEvidenceIncomplete(title: "Controller")) {
            try Self.collect(fixture, runtime: Self.toggleEventTabRuntime(fixture))
        }
    }

    @Test func koreanEventTypeFilterTitlesAreCollected() throws {
        let fixture = Self.fixture(
            filterControls: Self.koreanFilterControls,
            uncheckedFilterTitle: "추가 정보",
            extraCheckboxTitles: ["재생헤드 캐치", "MIDI 입력", "MIDI 출력"]
        )

        let evidence = try Self.collect(fixture, runtime: Self.toggleEventTabRuntime(fixture))

        #expect(evidence.filter.checkboxes.map(\.id) == FilterControlID.allCases.map(\.rawValue))
        #expect(evidence.filter.checkboxes.map(\.checked) == [true, true, true, true, true, true, true, false])
    }

    @Test func paneAndRowsAreRestoredAfterAnError() throws {
        let fixture = Self.fixture(headerTitles: ["L", "M", "Position", "Status", "Ch", "Num", "Velocity", "Length/Info"])
        let runtime = Self.toggleEventTabRuntime(fixture)
        #expect(throws: EventListReadbackCollectorError.headerMismatch(expected: "Val", actual: "Velocity")) {
            try Self.collect(fixture, runtime: runtime)
        }
        #expect((fixture.builder.attributeValue(fixture.eventTab, kAXValueAttribute as String) as? Int) == 0)
        let restored: [AXUIElement]? = fixture.builder.attributeValue(fixture.table, kAXSelectedRowsAttribute as String) as? [AXUIElement]
        #expect(restored?.count == 1)
        #expect(restored?.first == fixture.rows.first)
    }

    private static func stitchRow(_ value: Int) -> RawEventRow {
        [AXColumnID(id: "value"): RawCell(sliderValue: Double(value))]
    }

    private static func stitchWindow(
        total: Int,
        keys: [Int],
        value: (Int) -> Int = { $0 }
    ) -> EventListReadbackCollector.VirtualWindowObservation {
        EventListReadbackCollector.VirtualWindowObservation(
            totalRows: total,
            rows: keys.map {
                EventListReadbackCollector.VirtualWindowRow(
                    key: RowKey(index: $0),
                    row: Self.stitchRow(value($0))
                )
            }
        )
    }

    @Test func twoIndependentCompleteWindowPassesStitchWithoutMintingExhaustion() throws {
        let pass = [
            Self.stitchWindow(total: 5, keys: [0, 1, 2]),
            Self.stitchWindow(total: 5, keys: [2, 3, 4]),
        ]

        let harvest = try EventListReadbackCollector.stitchVirtualWindows([pass, pass])

        #expect(harvest.orderedRowKeys.map(\.index) == [0, 1, 2, 3, 4])
        #expect(harvest.passA.count == 5)
        #expect(harvest.passB.count == 5)
        #expect(!harvest.exhaustion.isProven)
    }

    @Test func oneCompleteWindowPassIsStillInsufficient() {
        let pass = [Self.stitchWindow(total: 2, keys: [0, 1])]

        #expect(throws: EventListReadbackCollector.WindowStitchRefusal.passCount(expected: 2, actual: 1)) {
            _ = try EventListReadbackCollector.stitchVirtualWindows([pass])
        }
    }

    @Test func oneVisibleWindowNeverClaimsACompleteFortyRowTable() {
        let visible = [Self.stitchWindow(total: 40, keys: Array(0..<32))]

        #expect(
            throws: EventListReadbackCollector.WindowStitchRefusal.incomplete(
                pass: 0,
                missing: Array(32..<40)
            )
        ) {
            _ = try EventListReadbackCollector.stitchVirtualWindows([visible, visible])
        }
    }

    @Test func overlappingWindowsMustAgreeOnTheSharedRow() {
        let changedOverlap = [
            Self.stitchWindow(total: 4, keys: [0, 1, 2]),
            Self.stitchWindow(total: 4, keys: [2, 3], value: { $0 == 2 ? 99 : $0 }),
        ]

        #expect(throws: EventListReadbackCollector.WindowStitchRefusal.overlapChanged(pass: 0, key: 2)) {
            _ = try EventListReadbackCollector.stitchVirtualWindows([changedOverlap, changedOverlap])
        }
    }

    @Test func duplicateRowKeyInsideOneWindowIsRefused() {
        let duplicate = EventListReadbackCollector.VirtualWindowObservation(
            totalRows: 2,
            rows: [
                .init(key: RowKey(index: 0), row: Self.stitchRow(0)),
                .init(key: RowKey(index: 0), row: Self.stitchRow(0)),
            ]
        )

        #expect(throws: EventListReadbackCollector.WindowStitchRefusal.duplicateKey(pass: 0, window: 0, key: 0)) {
            _ = try EventListReadbackCollector.stitchVirtualWindows([[duplicate], [duplicate]])
        }
    }

    @Test func totalDriftAndDisplacedRowsAreRefused() {
        let totalDrift = [
            Self.stitchWindow(total: 2, keys: [0]),
            Self.stitchWindow(total: 3, keys: [1, 2]),
        ]
        #expect(
            throws: EventListReadbackCollector.WindowStitchRefusal.totalChanged(
                pass: 0,
                window: 1,
                expected: 2,
                actual: 3
            )
        ) {
            _ = try EventListReadbackCollector.stitchVirtualWindows([totalDrift, totalDrift])
        }

        let displaced = [Self.stitchWindow(total: 2, keys: [0, 2])]
        #expect(
            throws: EventListReadbackCollector.WindowStitchRefusal.rowOutOfRange(
                pass: 0,
                window: 0,
                key: 2,
                total: 2
            )
        ) {
            _ = try EventListReadbackCollector.stitchVirtualWindows([displaced, displaced])
        }
    }

    @Test func completePassesMustAgreeOnEveryRow() {
        let first = [Self.stitchWindow(total: 3, keys: [0, 1, 2])]
        let second = [Self.stitchWindow(total: 3, keys: [0, 1, 2], value: { $0 == 1 ? 9 : $0 })]

        #expect(throws: EventListReadbackCollector.WindowStitchRefusal.passDrift(key: 1)) {
            _ = try EventListReadbackCollector.stitchVirtualWindows([first, second])
        }
    }

    @Test func thousandRowsStitchWithoutLossButWrongCardinalityRefuses() throws {
        let complete = stride(from: 0, to: 1_000, by: 125).map { start in
            Self.stitchWindow(total: 1_000, keys: Array(start..<min(start + 125, 1_000)))
        }
        let harvest = try EventListReadbackCollector.stitchVirtualWindows([complete, complete])
        #expect(harvest.orderedRowKeys.count == 1_000)
        #expect(harvest.orderedRowKeys.first?.index == 0)
        #expect(harvest.orderedRowKeys.last?.index == 999)

        let missingLast = [Self.stitchWindow(total: 1_000, keys: Array(0..<999))]
        #expect(throws: EventListReadbackCollector.WindowStitchRefusal.incomplete(pass: 0, missing: [999])) {
            _ = try EventListReadbackCollector.stitchVirtualWindows([missingLast, missingLast])
        }

        let missingFirst = [Self.stitchWindow(total: 1_000, keys: Array(1..<1_000))]
        #expect(throws: EventListReadbackCollector.WindowStitchRefusal.incomplete(pass: 0, missing: [0])) {
            _ = try EventListReadbackCollector.stitchVirtualWindows([missingFirst, missingFirst])
        }

        let extra = [Self.stitchWindow(total: 1_000, keys: Array(0...1_000))]
        #expect(
            throws: EventListReadbackCollector.WindowStitchRefusal.rowOutOfRange(
                pass: 0,
                window: 0,
                key: 1_000,
                total: 1_000
            )
        ) {
            _ = try EventListReadbackCollector.stitchVirtualWindows([extra, extra])
        }
    }

    @Test func identicalPayloadAtDifferentKeysRemainsTwoRows() throws {
        let pass = [Self.stitchWindow(total: 2, keys: [0, 1], value: { _ in 7 })]

        let harvest = try EventListReadbackCollector.stitchVirtualWindows([pass, pass])

        #expect(harvest.orderedRowKeys.map(\.index) == [0, 1])
        #expect(harvest.passA[RowKey(index: 0)] == harvest.passA[RowKey(index: 1)])
    }
}
// THROWAWAY verify-1766
extension EventListReadbackCollectorTests {
    @Test(arguments: [false, true])
    func scrollbarReplacedAtTheEnabledReadCannotAuthorizeMaterialization(onHorizontal: Bool) throws {
        for k in 1...14 {
            let f = try Self.arrangeFixture(hollow: true)
            let b = f.builder
            let workspace = b.element(5012), content = b.element(5002)
            let vertical = b.element(5013), horizontal = b.element(5014), replacement = b.element(5030)
            let trigger = onHorizontal ? horizontal : vertical
            let probe = Probe()
            let runtime = Self.materializingRuntime(f, probe: probe, violates: { probe.armed },
                                                    attributeValueHandler: { element, key in
                guard CFEqual(element, trigger), key == kAXEnabledAttribute as String else { return nil }
                probe.reads += 1
                guard probe.reads == k else { return nil }
                b.setRole(replacement, kAXScrollBarRole as String)
                b.setAttribute(replacement, kAXOrientationAttribute as String, kAXVerticalOrientationValue as String)
                b.setAttribute(replacement, kAXEnabledAttribute as String, true)
                b.setAttribute(replacement, kAXValueAttribute as String, 0)
                b.setAttribute(replacement, kAXWindowAttribute as String, b.element(2))
                b.setChildren(workspace, [content, horizontal, replacement])
                probe.armed = true
                return nil
            })
            _ = try? SelectedRegionEventListReader.readProduction(runtime: runtime)
            #expect(probe.violations == 0, "k \(k)")
        }
    }

    @Test(arguments: [false, true])
    func competingLaneAppendedDuringAnyAggregateReadCannotAuthorizeMaterialization(onLaneList: Bool) throws {
        for k in 1...10 {
            let f = try Self.arrangeFixture(hollow: true)
            let b = f.builder
            let content = b.element(5002), area = b.element(5003), regionA = b.element(5004)
            let lane = b.element(5050), other = b.element(5051)
            let probe = Probe()
            let runtime = Self.materializingRuntime(f, probe: probe, violates: { probe.armed },
                                                    attributeValueHandler: { element, key in
                let hit = onLaneList ? (CFEqual(element, area) && key == kAXSelectedChildrenAttribute as String)
                                     : (CFEqual(element, regionA) && key == kAXSelectedAttribute as String)
                guard hit else { return nil }
                probe.reads += 1
                guard probe.reads == k else { return nil }
                b.setNamedContainer(lane, role: kAXLayoutAreaRole, description: "", x: 10, y: 160, width: 80, height: 40)
                b.setNamedContainer(other, role: kAXLayoutItemRole, description: "Region 1", x: 10, y: 160, width: 80, height: 40)
                b.setAttribute(other, kAXHelpAttribute as String, "Region starts at 1 bars and ends at 2 bars, MIDI region.")
                b.setAttribute(other, kAXSelectedAttribute as String, true)
                b.setAttribute(lane, kAXSelectedChildrenAttribute as String, [other])
                b.setChildren(lane, [other])
                b.setChildren(content, [area, lane])
                probe.armed = true
                return nil
            })
            _ = try? SelectedRegionEventListReader.readProduction(runtime: runtime)
            #expect(probe.violations == 0, "k \(k)")
        }
    }

    @Test func sameLaneSwapToAnotherRegionWithTheSameCountRefuses() throws {
        for k in 1...12 {
            let f = try Self.arrangeFixture(hollow: true)
            let b = f.builder
            let area = b.element(5003), regionA = b.element(5004), a2 = b.element(5052)
            b.setNamedContainer(a2, role: kAXLayoutItemRole, description: "Region 2", x: 150, y: 100, width: 80, height: 40)
            b.setAttribute(a2, kAXHelpAttribute as String, "Region starts at 3 bars and ends at 4 bars, MIDI region.")
            b.setAttribute(a2, kAXSelectedAttribute as String, false)
            b.setChildren(area, [regionA, a2])
            let probe = Probe()
            let runtime = Self.materializingRuntime(f, probe: probe, violates: {
                (b.attributeValue(a2, kAXSelectedAttribute as String) as? Bool) == true
            }, attributeValueHandler: { element, key in
                guard CFEqual(element, area), key == kAXSelectedChildrenAttribute as String else { return nil }
                probe.reads += 1
                guard probe.reads == k else { return nil }
                b.setAttribute(regionA, kAXSelectedAttribute as String, false)
                b.setAttribute(a2, kAXSelectedAttribute as String, true)
                b.setAttribute(area, key, [a2])
                return nil
            })
            let r = try? SelectedRegionEventListReader.readProduction(runtime: runtime)
            #expect(probe.violations == 0, "k \(k)")
            if let r, let body = sharedJSONObject(SelectedRegionEventListReader.responseJSON(r)) {
                let owner = body["event_list_owner_proven"] as? Bool ?? false
                #expect(!owner, "owner after swap k \(k)")
            }
        }
    }

    @Test func selectionAppearingAfterAnEmptyInventoryIsNotNoneSelected() throws {
        for lateLane in [false, true] {
            let f = try Self.arrangeFixture()
            let b = f.builder
            let (laneB, regionB) = Self.addSecondLane(f)
            let laneA = b.element(5003), regionA = b.element(5004)
            b.setAttribute(regionA, kAXSelectedAttribute as String, false)
            b.setAttribute(laneA, kAXSelectedChildrenAttribute as String, [AXUIElement]())
            let watched = lateLane ? laneB : laneA
            let probe = Probe()
            let runtime = b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, key in
                guard !probe.armed, CFEqual(element, watched), key == kAXSelectedChildrenAttribute as String else { return nil }
                probe.armed = true
                b.setAttribute(regionB, kAXSelectedAttribute as String, true)
                b.setAttribute(laneB, kAXSelectedChildrenAttribute as String, [regionB])
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil)
            var got: Error?
            do { _ = try SelectedRegionEventListReader.readProduction(runtime: runtime) } catch { got = error }
            #expect((got as? SelectedRegionEventListReader.Refusal) != .noRegionSelected, "lateLane \(lateLane) \(String(describing: got))")
            #expect(got != nil)
        }
    }

    private static func multiRowRuntime(_ f: Fixture, probe: Probe, driftAfterWrite n: Int) -> AXLogicProElements.Runtime {
        let b = f.builder
        let other = b.element(9000)
        b.setRole(other, kAXWindowRole as String)
        return b.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, key in
            if probe.armed, CFEqual(element, f.app), key == kAXWindowsAttribute as String {
                probe.armed = false
                return .some([other] as NSArray)
            }
            return nil
        }, setAttributeHandler: { element, key, value in
            probe.writes += 1
            b.setAttribute(element, key, value)
            if let rows = value as? [AXUIElement], let row = rows.first, let i = f.rows.firstIndex(where: { CFEqual($0, row) }), i > 0 {
                let field = f.rowFields[i]
                b.setAttribute(field.position, kAXDescriptionAttribute as String, "1 1 1 1")
                b.setAttribute(field.number, kAXValueAttribute as String, 60 + i)
                b.setAttribute(field.value, kAXValueDescriptionAttribute as String, "100")
            }
            if probe.writes == n { probe.armed = true }
            return true
        }, performActionHandler: { _, _ in true })
    }

    @Test(arguments: [(1, false), (1, true), (2, false), (2, true)])
    func contextDriftAfterAnyConfirmedWriteRevokesCleanup(n: Int, legacy: Bool) throws {
        let f = Self.fixture(rowCount: 3, hollowRows: [1, 2])
        let b = f.builder
        b.setAttribute(f.eventTab, kAXValueAttribute as String, 1)
        let probe = Probe()
        let runtime = Self.multiRowRuntime(f, probe: probe, driftAfterWrite: n)
        var got: Error?
        if legacy {
            do { _ = try Self.collect(f, runtime: runtime) } catch { got = error }
        } else {
            let attempt = EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime)
            do { _ = try attempt.result.get() } catch { got = error }
            #expect(attempt.rowSelectionWriteAttempted)
            #expect(!attempt.rowSelectionRestored)
        }
        #expect(probe.writes == n, "no write after drift")
        let selected = try #require(b.attributeValue(f.table, kAXSelectedRowsAttribute as String) as? [AXUIElement])
        #expect(selected.count == 1 && CFEqual(selected[0], f.rows[n]))
        if case .rowSelectionRestorationFailed(let primary)? = got as? EventListReadbackCollectorError {
            #expect(primary == .contextChanged, "primary reported")
        } else { Issue.record("unexpected \(String(describing: got))") }
    }

    @Test(arguments: [false, true])
    func positiveOwnershipSurvivesTheRecordedTrailingSpacer(spacer: Bool) throws {
        let f = try Self.arrangeFixture(hollow: true)
        let b = f.builder
        let sp = b.element(5011)
        if spacer {
            b.setChildren(sp, [])
            b.setRole(sp, kAXLayoutAreaRole as String)
            b.setAttribute(sp, kAXSelectedChildrenAttribute as String, [AXUIElement]())
            b.setChildren(b.element(5002), [b.element(5003), sp])
        }
        let probe = Probe()
        let base = Self.materializingRuntime(f, probe: probe)
        let runtime = spacer ? b.makeLogicRuntime(appElement: f.app, attributeValueResultHandler: { element, key in
            guard CFEqual(element, sp), key == kAXDescriptionAttribute as String else { return nil }
            return .failure(.init(raw: AXError.illegalArgument.rawValue))
        }, childrenResultHandler: { element in
            CFEqual(element, sp) ? .failure(.init(raw: AXError.noValue.rawValue)) : nil
        }, setAttributeHandler: { e, k, v in base.ax.setAttributeValue(e, k, v) }, performActionHandler: { _, _ in true }) : base
        let result = try SelectedRegionEventListReader.readProduction(runtime: runtime)
        let body = try #require(sharedJSONObject(SelectedRegionEventListReader.responseJSON(result)))
        let owner = try #require(body["event_list_owner_proven"] as? Bool)
        #expect(owner)
    }
}
#endif
