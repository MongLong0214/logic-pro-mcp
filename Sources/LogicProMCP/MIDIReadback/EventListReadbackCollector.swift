import ApplicationServices
import Foundation

/// Release-side Accessibility collector for the live Event List.
///
/// A table alone cannot prove timing, ownership or exhaustion. The selected
/// reader additionally brackets it with the Arrange and saved project evidence.
enum EventListReadbackCollector {
    /// What `readRow` sees on the live Event List, with no identity and no assessment (#616).
    ///
    /// The strict probe has no selected-region reference and must never acquire one.
    ///
    ///   * it takes no identity, so it is constructible in release;
    ///   * it does NOT call `assessReadback`, so `EventListMIDINoteReadbackProvider` remains the sole
    ///     adapter the call-site lint permits and the dark provider stays dark;
    ///   * it mints no `CompleteProof` and completes no qualification;
    ///   * it goes through the SAME `readHeaders` / `readRows` / `readRow` the collector uses, which
    ///     is the point — the guard under test is on that path.
    ///
    /// It performs NO AX action. `collect` presses the Event tab when the pane is showing something
    /// else; this entry refuses instead, because "it only observes" is the whole reason a release
    /// binary is allowed to reach it. A press is small, but it is still actuation the shipped
    /// artifact could not previously perform on this path, and a claim of observation that quietly
    /// actuates is the defect this collector exists to make impossible. If the exact observation
    /// precondition is absent, the probe terminates without requesting a UI continuation.
    /// What one probe run actually saw. `rows` alone was not enough to prove anything about the
    /// header: `RawEventRow` is keyed by `AXColumnID`s minted from `expectedHeaderTitles`, so a
    /// harness reading those keys compares the canonical English constants against themselves and
    /// gets a check that cannot fail. `liveHeaderTitles` is what Logic rendered. `firstRowCellChildren`
    /// is the count this collector's guard is ABOUT — the empty Lock/Mute cells — measured rather
    /// than inferred from a null slider.
    struct ProbeObservation: Sendable {
        let liveHeaderTitles: [String]
        let rows: [RawEventRow]
        let verificationRows: [RawEventRow]
        let firstRowCellChildren: [String: Int]
        let rawItemCountText: String
        let rawRegionPath: String
        var selectedHarvest: RowHarvest?
        var selectedFilters: FilterEvidence?
        var soleSelectedIndex: Int?
    }

    enum VisibleRowsAfterRead: String, Sendable {
        case changed, unchanged, unknown
    }

    /// The public partial observer may move the Event List row selection only to materialize
    /// virtualized rows. Keep the observation result and the write/restore facts together so a
    /// failure cannot erase evidence that the probe actuated the table before refusing.
    struct PartialProbeAttempt {
        let result: Result<ProbeObservation, Error>
        let rowSelectionWriteAttempted: Bool
        let rowSelectionRestored: Bool
        var visibleRowsAfterRead: VisibleRowsAfterRead = .unknown
    }

    /// Row-selection authority of one attempt. Restoration is owed only for this attempt's own
    /// confirmed write, and every context or selection check that fails revokes it for good: a
    /// later match may be the user's own selection.
    private struct RowSelectionTelemetry {
        let original: [AXUIElement]
        let population: [AXUIElement]
        var isCurrent: () -> Bool
        var permitsMaterialization = true
        var permitsUnavailableFlags = false
        var observedVirtualData = false
        var boundOwner = false
        var writeAttempted = false
        var lastConfirmed: AXUIElement?
        var lostAuthority = false

        init(original: [AXUIElement], population: [AXUIElement], isCurrent: @escaping () -> Bool,
             permitsMaterialization: Bool = true) {
            self.original = original
            self.population = population
            self.isCurrent = isCurrent
            self.permitsMaterialization = permitsMaterialization

            // Harvest keys are row indices. Two indices pointing at one AX row
            // would count the same event twice on both passes. Compare handles,
            // never note content: distinct events may have identical values.
            var rows = AXHelpers.ElementIdentitySet()
            var selected = AXHelpers.ElementIdentitySet()
            lostAuthority = !population.allSatisfy { rows.insert($0) }
                || !original.allSatisfy { rows.contains($0) && selected.insert($0) }
        }

        mutating func contextHolds() -> Bool {
            guard !lostAuthority, isCurrent() else {
                lostAuthority = true
                return false
            }
            return true
        }

        // The same handles can survive a change of row order. AXIndex is a
        // zero-based cross-check on the keys we harvest, not proof of the end.
        private func indicesMatch(runtime: AXHelpers.Runtime) -> Bool {
            population.enumerated().allSatisfy { index, row in
                guard let value: NSNumber = AXHelpers.getAttribute(row, "AXIndex", runtime: runtime),
                      CFGetTypeID(value) == CFNumberGetTypeID() else { return false }
                return Int(exactly: value) == index
            }
        }

        mutating func ownsSelection(
            in table: AXUIElement, runtime: AXHelpers.Runtime, confirming requested: AXUIElement? = nil
        ) -> Bool {
            guard !lostAuthority, indicesMatch(runtime: runtime),
                  let rows: [AXUIElement] = AXHelpers.getAttribute(table, "AXRows", runtime: runtime),
                  rowSelectionsMatch(rows, population),
                  let selection: [AXUIElement] = AXHelpers.getAttribute(table, kAXSelectedRowsAttribute, runtime: runtime),
                  rowSelectionsMatch(selection, (requested ?? lastConfirmed).map { [$0] } ?? original),
                  // Resolving the selection can outlive the row order used to choose its target.
                  let currentRows: [AXUIElement] = AXHelpers.getAttribute(table, "AXRows", runtime: runtime),
                  rowSelectionsMatch(currentRows, population)
            else {
                // A later match may be the user's own selection. Never reacquire it for cleanup.
                lostAuthority = true
                return false
            }
            if let requested { lastConfirmed = requested }
            return true
        }
    }

    static func observeNoteTable(
        runtime: AXLogicProElements.Runtime = .production
    ) throws -> ProbeObservation {
        guard let mainWindow = AXLogicProElements.mainWindow(runtime: runtime) else {
            throw EventListReadbackCollectorError.mainWindowUnavailable
        }
        let eventTab = try findEventTab(in: mainWindow, runtime: runtime.ax)
        guard try checkedState(of: eventTab, runtime: runtime.ax) else {
            throw EventListProbeRefusal.eventTabNotSelected
        }

        let paneAndTable = try findEventPaneAndTable(
            for: eventTab, in: mainWindow, runtime: runtime.ax
        )
        let rawItemCountText = try readStaticText(
            label: AXLocalePolicy.eventListItemCountHelp,
            in: paneAndTable.pane,
            runtime: runtime.ax
        )
        let rawRegionPath = try readStaticText(
            label: AXLocalePolicy.eventListRegionPathHelp,
            in: paneAndTable.pane,
            runtime: runtime.ax
        )
        guard !rawRegionPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw EventListReadbackCollectorError.regionPathMissing
        }

        let headers = try readHeaders(of: paneAndTable.table, runtime: runtime.ax)
        let rowElements: [AXUIElement] = AXHelpers.getAttribute(
            paneAndTable.table, "AXRows", runtime: runtime.ax
        ) ?? []
        let rows = try readRows(rowElements, headers: headers, runtime: runtime.ax)
        let verification = try readRows(rowElements, headers: headers, runtime: runtime.ax)
        let liveHeaderTitles = sortButtonTitles(of: paneAndTable.table, runtime: runtime.ax)
        let firstRowCellChildren = rowElements.first.map {
            cellChildCounts(of: $0, headers: headers, runtime: runtime.ax)
        } ?? [:]
        // Renew the pane, the tab and the row list only after the last row sample.
        guard paneMatches(window: mainWindow, tab: eventTab, pair: paneAndTable, runtime: runtime),
              try checkedState(of: eventTab, runtime: runtime.ax),
              rowList(of: paneAndTable.table, equals: rowElements, runtime: runtime.ax)
        else { throw EventListReadbackCollectorError.contextChanged }
        return ProbeObservation(
            liveHeaderTitles: liveHeaderTitles,
            rows: rows,
            verificationRows: verification,
            firstRowCellChildren: firstRowCellChildren,
            rawItemCountText: rawItemCountText,
            rawRegionPath: rawRegionPath
        )
    }

    /// Performs the bounded two-pass virtual-row harvest for the public State-B observer.
    ///
    /// This still mints no owner, timing, exhaustion, or completeness proof. Unlike the strict
    /// read-only probe above, it may temporarily select rows to materialize their cells, so the
    /// exact baseline is required before the first write and is restored and read back on every
    /// exit after that baseline is known.
    static func observeHarvestedNoteTable(
        runtime: AXLogicProElements.Runtime = .production,
        target: SelectedMIDIRegion? = nil
    ) -> PartialProbeAttempt {
        func refusal(_ error: Error) -> PartialProbeAttempt {
            PartialProbeAttempt(
                result: .failure(error),
                rowSelectionWriteAttempted: false,
                rowSelectionRestored: false
            )
        }

        let mainWindow: AXUIElement
        guard let observedMainWindow = AXLogicProElements.mainWindow(runtime: runtime) else {
            return refusal(EventListReadbackCollectorError.mainWindowUnavailable)
        }
        mainWindow = observedMainWindow

        let eventTab: AXUIElement
        let paneAndTable: (pane: AXUIElement, table: AXUIElement)
        do {
            eventTab = try findEventTab(in: mainWindow, runtime: runtime.ax)
            guard try checkedState(of: eventTab, runtime: runtime.ax) else {
                return refusal(EventListProbeRefusal.eventTabNotSelected)
            }
            paneAndTable = try findEventPaneAndTable(
                for: eventTab,
                in: mainWindow,
                runtime: runtime.ax
            )
        } catch {
            return refusal(error)
        }

        let originalRows: [AXUIElement]
        let originalSelectionRead: Result<AnyObject?, AXHelpers.AXStatusError> =
            AXHelpers.getAttributeResult(
                paneAndTable.table,
                kAXSelectedRowsAttribute,
                runtime: runtime.ax
            )
        switch originalSelectionRead {
        case .success(nil):
            originalRows = []
        case .success(let value):
            guard let rows = value as? [AXUIElement] else {
                return refusal(EventListReadbackCollectorError.rowSelectionBaselineMalformed)
            }
            originalRows = rows
        case .failure(let error):
            return refusal(
                EventListReadbackCollectorError.rowSelectionBaselineUnavailable(status: error.raw)
            )
        }

        let pane = paneAndTable.pane
        let table = paneAndTable.table
        let baseline: HarvestContext
        do {
            baseline = try harvestContext(pane: pane, table: table, runtime: runtime.ax)
        } catch {
            return refusal(error)
        }

        guard !countContradictsRows(baseline.count, total: baseline.rows.count) else {
            return refusal(EventListReadbackCollectorError.contextChanged)
        }
        if let target, !target.matches(window: mainWindow, path: baseline.path, runtime: runtime) {
            return refusal(EventListReadbackCollectorError.contextChanged)
        }

        // The table can be reused for a different region, even one with identical notes.
        // Never materialize or restore a row on a pane whose original context has been lost.
        func stillCurrent() -> Bool {
            guard let window = AXLogicProElements.mainWindow(runtime: runtime),
                  CFEqual(window, mainWindow),
                  let tab = try? findEventTab(in: window, runtime: runtime.ax),
                  CFEqual(tab, eventTab),
                  (try? checkedState(of: tab, runtime: runtime.ax)) == true,
                  let current = try? findEventPaneAndTable(for: tab, in: window, runtime: runtime.ax),
                  CFEqual(current.pane, pane), CFEqual(current.table, table),
                  let fresh = try? harvestContext(pane: pane, table: table, runtime: runtime.ax)
            else { return false }
            if let target, !target.matches(window: window, path: fresh.path, runtime: runtime) { return false }
            return fresh.path.utf8.elementsEqual(baseline.path.utf8) && fresh.count == baseline.count
                && fresh.titles == baseline.titles && fresh.filters == baseline.filters
                && rowSelectionsMatch(fresh.rows, baseline.rows)
        }

        // Restoring AXSelectedRows can leave the table at a different page.
        // Compare row membership only, without claiming a pixel scroll offset.
        let initialVisible = visibleRows(of: table, in: baseline.rows, runtime: runtime.ax)
        var telemetry = RowSelectionTelemetry(original: originalRows, population: baseline.rows,
                                              isCurrent: stillCurrent,
                                              permitsMaterialization: target?.permitsMaterialization ?? true)
        telemetry.permitsUnavailableFlags = true
        telemetry.boundOwner = target?.permitsMaterialization == true
        guard telemetry.ownsSelection(in: table, runtime: runtime.ax) else {
            return refusal(EventListReadbackCollectorError.contextChanged)
        }
        let result = Result<ProbeObservation, Error> {
            let firstRowCellChildren = baseline.rows.first.flatMap { row -> [String: Int]? in
                guard initialVisible?.members.contains(row) != false else { return nil }
                return cellChildCounts(of: row, headers: baseline.headers, runtime: runtime.ax)
            } ?? [:]
            let harvest = try harvestRows(
                from: table, headers: baseline.headers, runtime: runtime.ax, telemetry: &telemetry
            )
            return ProbeObservation(
                liveHeaderTitles: baseline.titles,
                rows: harvest.orderedRowKeys.compactMap { harvest.passA[$0] },
                verificationRows: harvest.orderedRowKeys.compactMap { harvest.passB[$0] },
                firstRowCellChildren: firstRowCellChildren,
                rawItemCountText: baseline.count,
                rawRegionPath: baseline.path,
                selectedHarvest: harvest, selectedFilters: baseline.filterEvidence,
                soleSelectedIndex: originalRows.count == 1
                    ? baseline.rows.firstIndex(where: { CFEqual($0, originalRows[0]) }) : nil
            )
        }

        if telemetry.writeAttempted, target?.restoringViewport == true, let initialVisible,
           let first = initialVisible.rows.first, let last = initialVisible.rows.last {
            // Minimal scrolling puts the requested row at the near edge.
            // Re-expose the two original edges under the same selection claim.
            for edge in [first, last] {
                guard let shown = visibleRows(of: table, in: baseline.rows, runtime: runtime.ax) else { break }
                if shown.members.contains(edge) { continue }
                guard telemetry.contextHolds(), telemetry.ownsSelection(in: table, runtime: runtime.ax),
                      restorationActionPermitted(),
                      AXHelpers.setAttribute(table, kAXSelectedRowsAttribute, [edge] as CFArray, runtime: runtime.ax),
                      telemetry.ownsSelection(in: table, runtime: runtime.ax, confirming: edge) else { break }
            }
        }
        let restored = !telemetry.writeAttempted || restoreRowSelection(
            originalRows, table: table, runtime: runtime.ax, telemetry: &telemetry
        )
        let visibility: VisibleRowsAfterRead
        if let initialVisible, let finalVisible = visibleRows(of: table, in: baseline.rows, runtime: runtime.ax) {
            visibility = rowSelectionsMatch(initialVisible.rows, finalVisible.rows) ? .unchanged : .changed
        } else {
            visibility = .unknown
        }
        guard restored else {
            let primary: EventListReadbackCollectorError?
            if case let .failure(error as EventListReadbackCollectorError) = result {
                primary = error
            } else {
                primary = nil
            }
            return PartialProbeAttempt(
                result: .failure(
                    EventListReadbackCollectorError.rowSelectionRestorationFailed(primary: primary)
                ),
                rowSelectionWriteAttempted: telemetry.writeAttempted,
                rowSelectionRestored: false,
                visibleRowsAfterRead: telemetry.contextHolds() ? visibility : .unknown
            )
        }
        // Selection unchanged before and after. A primary failure stays the reported one.
        let preserved = telemetry.contextHolds() && telemetry.ownsSelection(in: table, runtime: runtime.ax)
        let outcome: Result<ProbeObservation, Error> = preserved
            ? result : result.flatMap { _ in .failure(EventListReadbackCollectorError.contextChanged) }
        return PartialProbeAttempt(
            result: outcome,
            rowSelectionWriteAttempted: telemetry.writeAttempted,
            rowSelectionRestored: preserved,
            visibleRowsAfterRead: preserved ? visibility : .unknown
        )
    }

    // A stable AXRows prefix can still omit events. A single leading number
    // can contradict the population even when the localized unit is attached.
    // Only accept regular three-digit comma groups. Agreement never
    // proves what the count includes or that traversal reached the end.
    private static func countContradictsRows(_ text: String, total: Int) -> Bool {
        let trimmed = text.drop(while: { $0.isWhitespace })
        let token = trimmed.prefix { ($0.isASCII && $0.isNumber) || $0 == "," }
        guard !token.isEmpty, !trimmed.dropFirst(token.count).contains(where: \.isNumber) else { return false }
        let groups = token.split(separator: ",", omittingEmptySubsequences: false)
        if groups.count > 1 {
            guard (1...3).contains(groups[0].count),
                  groups.dropFirst().allSatisfy({ $0.count == 3 }) else { return false }
        }
        return Int(groups.joined()) != total
    }

    private struct HarvestContext {
        let path: String
        let count: String
        let titles: [String]
        let headers: HeaderBinding
        let filterEvidence: FilterEvidence
        var filters: [Bool] { filterEvidence.checkboxes.map(\.checked) }
        let rows: [AXUIElement]
    }

    private static func harvestContext(
        pane: AXUIElement, table: AXUIElement, runtime: AXHelpers.Runtime
    ) throws -> HarvestContext {
        let path = try readStaticText(label: AXLocalePolicy.eventListRegionPathHelp, in: pane, runtime: runtime)
        guard !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw EventListReadbackCollectorError.regionPathMissing
        }
        let count = try readStaticText(label: AXLocalePolicy.eventListItemCountHelp, in: pane, runtime: runtime)
        let headers = try readHeaders(of: table, runtime: runtime)
        let titles = sortButtonTitles(of: table, runtime: runtime)
        guard titlesMatch(titles, expectedHeaderColumns) else {
            throw EventListReadbackCollectorError.headerSortButtonsUnavailable
        }
        // readFilters returns the semantic controls in a fixed order, independent of tree order.
        let filters = try readFilters(in: pane, runtime: runtime)
        guard let rows: [AXUIElement] = AXHelpers.getAttribute(table, "AXRows", runtime: runtime) else {
            throw EventListReadbackCollectorError.rowsUnavailable
        }
        return HarvestContext(path: path, count: count, titles: titles, headers: headers,
                              filterEvidence: filters, rows: rows)
    }

    /// What a SINGLE read can see, row by row, without failing on the first row it cannot read.
    ///
    /// `observeNoteTable` is strict on purpose — a manifest that silently skipped a row it could
    /// not read would be a manifest of the rows that happened to be on screen. That strictness is
    /// also what stops anyone MEASURING the boundary: a forty-note region throws at row 32 and the
    /// caller learns nothing about rows 33 onward.
    ///
    /// This reports each row as readable or not, with the reason. It is observation only, on the
    /// same footing as `observeNoteTable`: no identity, no assessment, no MCP surface. Its purpose
    /// is to answer whether the table can be harvested by scrolling and stitching, which is the
    /// `contiguous harvest with stable cell content` question this readback is blocked on.
    ///
    /// Measured 2026-09-13: the table is VIEWPORT-MATERIALISED. A forty-note region reads rows
    /// 0...31 and fails from 32; after scrolling, the readable window moves and the earlier rows
    /// report zero cell children. So "how many rows are there" and "how many can I read right now"
    /// are different numbers, and only a function shaped like this one can say both.
    struct WindowObservation: Sendable {
        let totalRows: Int
        let readable: [Int]
        let rows: [Int: RawEventRow]
        let unreadable: [Int: String]
        let liveHeaderTitles: [String]
    }

    /// One row captured from a viewport-materialized Event List window. The key is the table row
    /// ordinal, not a persistent note identity.
    struct VirtualWindowRow: Sendable {
        let key: RowKey
        let row: RawEventRow
    }

    /// A pure input to the window-stitching boundary. `totalRows` is only the count reported by the
    /// same observed table; accepting all of its rows does not prove count semantics or exhaustion.
    struct VirtualWindowObservation: Sendable {
        let totalRows: Int
        let rows: [VirtualWindowRow]
    }

    enum WindowStitchRefusal: Error, Equatable, Sendable {
        case passCount(expected: Int, actual: Int)
        case emptyPass(pass: Int)
        case invalidTotal(pass: Int, window: Int, total: Int)
        case totalChanged(pass: Int, window: Int, expected: Int, actual: Int)
        case passTotalChanged(expected: Int, actual: Int)
        case duplicateKey(pass: Int, window: Int, key: Int)
        case rowOutOfRange(pass: Int, window: Int, key: Int, total: Int)
        case overlapChanged(pass: Int, key: Int)
        case incomplete(pass: Int, missing: [Int])
        case passDrift(key: Int)
    }

    /// Reconciles two independently captured sequences of virtualized windows.
    ///
    /// This is deliberately a pure, preparatory boundary. It rejects gaps, duplicate rows, changed
    /// overlaps, total drift and cross-pass content drift, but it always returns `.unproven`
    /// exhaustion. A live adapter still has to establish how windows were traversed and stopped;
    /// this helper cannot qualify the provider or mint a release-constructible proof.
    static func stitchVirtualWindows(
        _ passes: [[VirtualWindowObservation]]
    ) throws -> RowHarvest {
        guard passes.count == 2 else {
            throw WindowStitchRefusal.passCount(expected: 2, actual: passes.count)
        }

        let first = try stitchVirtualWindowPass(passes[0], passIndex: 0)
        let second = try stitchVirtualWindowPass(passes[1], passIndex: 1)
        guard first.totalRows == second.totalRows else {
            throw WindowStitchRefusal.passTotalChanged(
                expected: first.totalRows,
                actual: second.totalRows
            )
        }

        let orderedKeys = (0..<first.totalRows).map(RowKey.init(index:))
        for key in orderedKeys where first.rows[key] != second.rows[key] {
            throw WindowStitchRefusal.passDrift(key: key.index)
        }

        return RowHarvest(
            orderedRowKeys: orderedKeys,
            passA: first.rows,
            passB: second.rows,
            exhaustion: .unproven
        )
    }

    private static func stitchVirtualWindowPass(
        _ windows: [VirtualWindowObservation],
        passIndex: Int
    ) throws -> (totalRows: Int, rows: [RowKey: RawEventRow]) {
        guard let firstWindow = windows.first else {
            throw WindowStitchRefusal.emptyPass(pass: passIndex)
        }
        guard firstWindow.totalRows >= 0 else {
            throw WindowStitchRefusal.invalidTotal(
                pass: passIndex,
                window: 0,
                total: firstWindow.totalRows
            )
        }

        let expectedTotal = firstWindow.totalRows
        var stitched: [RowKey: RawEventRow] = [:]
        for (windowIndex, window) in windows.enumerated() {
            guard window.totalRows >= 0 else {
                throw WindowStitchRefusal.invalidTotal(
                    pass: passIndex,
                    window: windowIndex,
                    total: window.totalRows
                )
            }
            guard window.totalRows == expectedTotal else {
                throw WindowStitchRefusal.totalChanged(
                    pass: passIndex,
                    window: windowIndex,
                    expected: expectedTotal,
                    actual: window.totalRows
                )
            }

            var keysInWindow: Set<RowKey> = []
            for observation in window.rows {
                guard keysInWindow.insert(observation.key).inserted else {
                    throw WindowStitchRefusal.duplicateKey(
                        pass: passIndex,
                        window: windowIndex,
                        key: observation.key.index
                    )
                }
                guard (0..<expectedTotal).contains(observation.key.index) else {
                    throw WindowStitchRefusal.rowOutOfRange(
                        pass: passIndex,
                        window: windowIndex,
                        key: observation.key.index,
                        total: expectedTotal
                    )
                }
                if let existing = stitched[observation.key] {
                    guard existing == observation.row else {
                        throw WindowStitchRefusal.overlapChanged(
                            pass: passIndex,
                            key: observation.key.index
                        )
                    }
                } else {
                    stitched[observation.key] = observation.row
                }
            }
        }

        let missing = (0..<expectedTotal).filter { stitched[RowKey(index: $0)] == nil }
        guard missing.isEmpty else {
            throw WindowStitchRefusal.incomplete(pass: passIndex, missing: missing)
        }
        return (expectedTotal, stitched)
    }

    static func observeVisibleWindow(
        runtime: AXLogicProElements.Runtime = .production
    ) throws -> WindowObservation {
        guard let mainWindow = AXLogicProElements.mainWindow(runtime: runtime) else {
            throw EventListReadbackCollectorError.mainWindowUnavailable
        }
        let eventTab = try findEventTab(in: mainWindow, runtime: runtime.ax)
        guard try checkedState(of: eventTab, runtime: runtime.ax) else {
            throw EventListProbeRefusal.eventTabNotSelected
        }
        let paneAndTable = try findEventPaneAndTable(
            for: eventTab, in: mainWindow, runtime: runtime.ax
        )
        let headers = try readHeaders(of: paneAndTable.table, runtime: runtime.ax)
        let rowElements: [AXUIElement] = AXHelpers.getAttribute(
            paneAndTable.table, "AXRows", runtime: runtime.ax
        ) ?? []

        var readable: [Int] = []
        var rows: [Int: RawEventRow] = [:]
        var unreadable: [Int: String] = [:]
        var fields = AXHelpers.ElementIdentitySet()
        for (index, element) in rowElements.enumerated() {
            do {
                rows[index] = try readRow(element, index: index, headers: headers, fields: &fields, runtime: runtime.ax)
                readable.append(index)
            } catch {
                // The reason is kept per row rather than collapsed to a count: "this row is off
                // screen" and "this row is on screen and malformed" are different findings, and a
                // bare count cannot tell them apart.
                unreadable[index] = "\(error)"
            }
        }
        let liveHeaderTitles = sortButtonTitles(of: paneAndTable.table, runtime: runtime.ax)
        // Renew the pane, the tab and the row list only after the last row sample.
        guard paneMatches(window: mainWindow, tab: eventTab, pair: paneAndTable, runtime: runtime),
              try checkedState(of: eventTab, runtime: runtime.ax),
              rowList(of: paneAndTable.table, equals: rowElements, runtime: runtime.ax)
        else { throw EventListReadbackCollectorError.contextChanged }
        return WindowObservation(
            totalRows: rowElements.count,
            readable: readable,
            rows: rows,
            unreadable: unreadable,
            liveHeaderTitles: liveHeaderTitles
        )
    }

    /// The header's sort-button titles, verbatim. A separate read from `readHeaders`, on purpose:
    /// that function CONSUMES the titles to decide whether they match and then reports canonical
    /// names either way, so it cannot witness what was rendered.
    private static func sortButtonTitles(
        of table: AXUIElement, runtime: AXHelpers.Runtime
    ) -> [String] {
        guard let header: AXUIElement = AXHelpers.getAttribute(
            table, kAXHeaderAttribute, runtime: runtime
        ) else { return [] }
        return AXHelpers.getChildren(header, runtime: runtime)
            .filter { (AXHelpers.getAttribute($0, kAXSubroleAttribute, runtime: runtime) as String?) == "AXSortButton" }
            .compactMap { AXHelpers.getTitle($0, runtime: runtime) }
    }

    /// How many children each cell of one row has. This is the observable the `readRow` guard is
    /// about: Logic gives an unset Lock or Mute flag a cell with ZERO children, and demanding one
    /// child everywhere is what made every real note row throw.
    private static func cellChildCounts(
        of row: AXUIElement, headers: HeaderBinding, runtime: AXHelpers.Runtime
    ) -> [String: Int] {
        let cells = AXHelpers.getChildren(row, runtime: runtime)
        var counts: [String: Int] = [:]
        for (index, id) in headers.orderedIDs.enumerated() where cells.indices.contains(index) {
            if case .success(let children) = AXHelpers.childrenResult(cells[index], runtime: runtime) {
                counts[id.id] = children.count
            }
        }
        return counts
    }

    static func collect(
        requestedRegion: MIDIRegionReference,
        resolvedIdentity: RegistryResolvedIdentityProof,
        projectEpochBefore: UInt64,
        projectEpochAfter: UInt64,
        ppq: Int,
        runtime: AXLogicProElements.Runtime = .production
    ) throws -> EventListReadbackEvidence {
        guard let mainWindow = AXLogicProElements.mainWindow(runtime: runtime) else {
            throw EventListReadbackCollectorError.mainWindowUnavailable
        }

        let eventTab = try findEventTab(in: mainWindow, runtime: runtime.ax)
        let eventTabWasSelected = try checkedState(of: eventTab, runtime: runtime.ax)

        let paneAndTable = try findEventPaneAndTable(
            for: eventTab,
            in: mainWindow,
            runtime: runtime.ax
        )
        let originalRows: [AXUIElement]
        let originalSelectionRead: Result<AnyObject?, AXHelpers.AXStatusError> =
            AXHelpers.getAttributeResult(
                paneAndTable.table,
                kAXSelectedRowsAttribute,
                runtime: runtime.ax
            )
        switch originalSelectionRead {
        case .success(nil):
            originalRows = []
        case .success(let value):
            guard let rows = value as? [AXUIElement] else {
                throw EventListReadbackCollectorError.rowSelectionBaselineMalformed
            }
            originalRows = rows
        case .failure(let error):
            throw EventListReadbackCollectorError.rowSelectionBaselineUnavailable(status: error.raw)
        }
        let table = paneAndTable.table
        guard let population: [AXUIElement] = AXHelpers.getAttribute(table, "AXRows", runtime: runtime.ax) else {
            throw EventListReadbackCollectorError.rowsUnavailable
        }
        func stillCurrent() -> Bool {
            paneMatches(window: mainWindow, tab: eventTab, pair: paneAndTable, runtime: runtime)
        }
        // From the confirmed Event tab on, the context is this pane with that tab selected.
        var rowSelectionTelemetry = RowSelectionTelemetry(original: originalRows, population: population, isCurrent: {
            stillCurrent() && (try? checkedState(of: eventTab, runtime: runtime.ax)) == true
        })
        guard stillCurrent(), rowSelectionTelemetry.ownsSelection(in: table, runtime: runtime.ax) else {
            throw EventListReadbackCollectorError.contextChanged
        }
        var activatedTab = false
        defer {
            if activatedTab && stillCurrent() {
                restoreEventTab(eventTab, wasSelected: eventTabWasSelected, runtime: runtime.ax)
            }
        }
        let result = Result<EventListReadbackEvidence, Error> {
            guard try checkedState(of: eventTab, runtime: runtime.ax) == eventTabWasSelected else {
                throw EventListReadbackCollectorError.contextChanged
            }
            if !eventTabWasSelected {
                guard forwardActionPermitted(),
                      AXHelpers.performAction(eventTab, kAXPressAction, runtime: runtime.ax) else {
                    throw EventListReadbackCollectorError.eventTabActivationFailed
                }
                // A transient read failure must not erase an acknowledged press. The deferred
                // cleanup checks the pane, tab identity and current state again before pressing.
                activatedTab = true
                guard try checkedState(of: eventTab, runtime: runtime.ax) else {
                    throw EventListReadbackCollectorError.eventTabActivationFailed
                }
            }
            guard rowSelectionTelemetry.contextHolds() else { throw EventListReadbackCollectorError.contextChanged }

            let headers = try readHeaders(of: paneAndTable.table, runtime: runtime.ax)
            let filter = try readFilters(in: paneAndTable.pane, runtime: runtime.ax)
            let itemCount = try readStaticText(
                label: AXLocalePolicy.eventListItemCountHelp,
                in: paneAndTable.pane,
                runtime: runtime.ax
            )
            guard !countContradictsRows(itemCount, total: population.count) else {
                throw EventListReadbackCollectorError.contextChanged
            }
            // `ObservedRegionIdentityProof` intentionally exposes no release
            // constructible observed value. Still require the independent AX value
            // to be present, rather than silently treating a missing Region Path as
            // an observation.
            let regionPath = try readStaticText(
                label: AXLocalePolicy.eventListRegionPathHelp,
                in: paneAndTable.pane,
                runtime: runtime.ax
            )
            guard !regionPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw EventListReadbackCollectorError.regionPathMissing
            }

            // The pane and row handles can survive a region switch. Once the tab is
            // active, require stable text, ordered headers and filters before selection or cleanup.
            // Agreement alone does not establish ownership of the requested region.
            let paneIsCurrent = rowSelectionTelemetry.isCurrent
            rowSelectionTelemetry.isCurrent = {
                guard paneIsCurrent(),
                      let currentHeaders = try? readHeaders(of: table, runtime: runtime.ax),
                      currentHeaders.liveTitles == headers.liveTitles,
                      let path = try? readStaticText(
                          label: AXLocalePolicy.eventListRegionPathHelp, in: paneAndTable.pane, runtime: runtime.ax
                      ), path.utf8.elementsEqual(regionPath.utf8),
                      let count = try? readStaticText(
                          label: AXLocalePolicy.eventListItemCountHelp, in: paneAndTable.pane, runtime: runtime.ax
                      ), count == itemCount,
                      let currentFilter = try? readFilters(in: paneAndTable.pane, runtime: runtime.ax)
                else { return false }
                return currentFilter.checkboxes.map(\.checked) == filter.checkboxes.map(\.checked)
            }

            let harvest = try harvestRows(
                from: paneAndTable.table,
                headers: headers,
                runtime: runtime.ax,
                telemetry: &rowSelectionTelemetry
            )
            guard rowSelectionTelemetry.contextHolds(),
                  rowSelectionTelemetry.ownsSelection(in: paneAndTable.table, runtime: runtime.ax)
            else { throw EventListReadbackCollectorError.contextChanged }
            try refuseTimeDisplayIfNeeded(
                pane: paneAndTable.pane,
                runtime: runtime,
                rows: harvest.passA,
                positionColumn: headers.positionID
            )

            return EventListReadbackEvidence(
            // Resolved from the process actually being read, not from a build-time assumption. On an
            // unrecognised bundle identifier this is `.unknown`, which is the honest answer and keeps
            // the reading off a coverage axis it did not earn.
            variant: LogicProTarget.current.variant,
            // Read from the bundle actually running, beside the variant and for the same reason.
            logicBuild: {
                // An EMPTY string is not a reading. `Info.plist` keys can be present and blank, and
                // `isObserved` only asks whether the case is `.observed` — so a blank version would
                // otherwise satisfy the identity guard while naming no build at all, which is the
                // absence-as-success shape this guard exists to refuse.
                guard let version = ProcessUtils.logicProVersion(), !version.isEmpty,
                      let build = ProcessUtils.logicProBuild(), !build.isEmpty else {
                    return .unreadable
                }
                return .observed(version: version, build: build)
            }(),
            requestedRegion: requestedRegion,
            resolvedIdentity: resolvedIdentity,
            observedRegion: .unproven,
            projectEpochBefore: projectEpochBefore,
            projectEpochAfter: projectEpochAfter,
            ppq: ppq,
            columnBinding: .headerIdentity(.unproven),
            filter: filter,
            itemCount: ItemCountEvidence(rawCountText: itemCount, semanticsProof: .unproven),
            harvest: harvest,
            timing: .unproven,
                calibration: nil
            )
        }

        if rowSelectionTelemetry.writeAttempted, !restoreRowSelection(
            originalRows, table: table, runtime: runtime.ax, telemetry: &rowSelectionTelemetry
        ) {
            let primary: EventListReadbackCollectorError?
            if case let .failure(error as EventListReadbackCollectorError) = result {
                primary = error
            } else {
                primary = nil
            }
            throw EventListReadbackCollectorError.rowSelectionRestorationFailed(primary: primary)
        }
        // Selection unchanged before and after. A primary failure stays the reported one.
        let evidence = try result.get()
        guard rowSelectionTelemetry.contextHolds(), rowSelectionTelemetry.ownsSelection(in: table, runtime: runtime.ax) else {
            throw EventListReadbackCollectorError.contextChanged
        }
        return evidence
    }

    // MARK: - Event pane identity

    /// Column identity is the CANONICAL English form; the locale variants only widen what the live
    /// header is allowed to say. Measured on a Korean Logic 12.3 the same columns read
    /// `["L","M","위치","상태","채널","번호","값","길이/정보"]`, and comparing those against English
    /// literals threw `headerMismatch` — the readback could not run at all outside English.
    private static let expectedHeaderColumns: [AXLocalePolicy.LabelSet] = [
        AXLocalePolicy.eventListColumnL, AXLocalePolicy.eventListColumnM,
        AXLocalePolicy.eventListColumnPosition, AXLocalePolicy.eventListColumnStatus,
        AXLocalePolicy.eventListColumnChannel, AXLocalePolicy.eventListColumnNumber,
        AXLocalePolicy.eventListColumnValue, AXLocalePolicy.eventListColumnLengthInfo,
    ]
    private static let expectedHeaderTitles = expectedHeaderColumns.map(\.canonical)
    /// The two columns whose cell may legitimately be EMPTY: an unset Lock or Mute flag.
    private static let flagColumnTitles: Set<String> = [
        AXLocalePolicy.eventListColumnL.canonical,
        AXLocalePolicy.eventListColumnM.canonical,
    ]
    /// Logic uses this distinct schema while the Event List is showing regions
    /// instead of the selected region's events. It is a recoverable navigation
    /// failure, not a column-layout drift.
    /// Measured in Korean as `["L","M","위치","이름","트랙","길이"]`.
    private static let regionLevelHeaderColumns: [AXLocalePolicy.LabelSet] = [
        AXLocalePolicy.eventListColumnL, AXLocalePolicy.eventListColumnM,
        AXLocalePolicy.eventListColumnPosition, AXLocalePolicy.eventListColumnName,
        AXLocalePolicy.eventListColumnTrack, AXLocalePolicy.eventListColumnLength,
    ]
    private static let regionLevelHeaderTitles = regionLevelHeaderColumns.map(\.canonical)
    static func matchesNoteHeaders(_ titles: [String]) -> Bool {
        Set(titles).count == expectedHeaderColumns.count && titlesMatch(titles, expectedHeaderColumns)
    }

    private struct HeaderBinding {
        let liveTitles: [String]
        let orderedIDs: [AXColumnID]
        let positionID: AXColumnID
        let numberID: AXColumnID
        let valueID: AXColumnID
    }

    private static func findEventTab(
        in mainWindow: AXUIElement,
        runtime: AXHelpers.Runtime
    ) throws -> AXUIElement {
        let tabs = try AXHelpers.findAllDescendants(
            of: mainWindow,
            role: kAXRadioButtonRole as String,
            maxDepth: 20,
            outsideContentTables: true,
            runtime: runtime
        ).filter { tab in
            // Through the policy, not against the literal `"Event"`. That comparison meant the
            // tab could only be found on an English Logic; everywhere else the collector threw
            // `eventTabNotFound` before reading anything. Measured 2026-08-29 on a Korean Logic:
            // the four list tabs describe themselves `이벤트`, `마커`, `템포`, `조표 및 박자표`.
            let description: Result<AnyObject?, AXHelpers.AXStatusError> =
                AXHelpers.getAttributeResult(tab, kAXDescriptionAttribute, runtime: runtime)
            let descriptionKnown: Bool
            switch description {
            case .success(let value as String):
                guard AXLocalePolicy.eventListTab.matches(value, mode: .exactStrict) else { return false }
                descriptionKnown = true
            case .success(nil): return false
            case .failure(let error) where error.isDefinitiveAbsence: return false
            default: descriptionKnown = false
            }

            // A named radio cannot be the Event tab. An untitled sibling
            // with an unreadable description still competes for that role.
            let title: Result<AnyObject?, AXHelpers.AXStatusError> =
                AXHelpers.getAttributeResult(tab, kAXTitleAttribute, runtime: runtime)
            switch title {
            case .success(nil): break
            case .success(let value as String):
                if !value.isEmpty { return false }
            case .failure(let error) where error.isDefinitiveAbsence: break
            default: throw EventListReadbackCollectorError.eventTabStateUnavailable
            }
            guard descriptionKnown else { throw EventListReadbackCollectorError.eventTabStateUnavailable }
            return true
        }
        guard tabs.count == 1, let tab = tabs.first else {
            if tabs.isEmpty {
                throw EventListReadbackCollectorError.eventTabNotFound
            }
            throw EventListReadbackCollectorError.eventTabAmbiguous(count: tabs.count)
        }
        return tab
    }

    /// A sibling can be excluded by a different schema, but a transport failure
    /// leaves its identity unresolved. Keep that distinction until selection.
    private static func headerBinds(_ table: AXUIElement, runtime: AXHelpers.Runtime) throws -> Bool {
        let read: Result<AnyObject?, AXHelpers.AXStatusError> =
            AXHelpers.getAttributeResult(table, kAXHeaderAttribute, runtime: runtime)
        if case .failure(let error) = read, error.isDefinitiveAbsence { return false }
        guard let raw = try read.get() else { return false }
        guard CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            throw EventListReadbackCollectorError.headerUnavailable
        }
        let header = unsafeDowncast(raw, to: AXUIElement.self)
        let buttons = try AXHelpers.childrenResult(header, runtime: runtime).get()
        guard buttons.count == expectedHeaderColumns.count || buttons.count == regionLevelHeaderColumns.count
        else { return false }
        var titles: [String] = []
        for button in buttons {
            let subrole: String? = try AXHelpers.getAttributeResult(button, kAXSubroleAttribute, runtime: runtime).get()
            let title: String? = try AXHelpers.getAttributeResult(button, kAXTitleAttribute, runtime: runtime).get()
            guard let subrole, let title else {
                throw EventListReadbackCollectorError.headerSortButtonsUnavailable
            }
            guard subrole == "AXSortButton" else { return false }
            titles.append(title)
        }
        return titlesMatch(titles, expectedHeaderColumns)
            || titlesMatch(titles, regionLevelHeaderColumns)
    }

    /// Positional locale-aware comparison against a column schema, shared by `headerBinds` (which
    /// decides WHICH table is the Event pane's) and `readHeaders` (which decides whether that
    /// table is at region level). They had separate definitions of the same question and drifted
    /// apart — one counted, the other compared — which is exactly the defect below.
    ///
    /// Counting the columns was the
    /// earlier form and it was arity-only matching under a comment that claimed identity — the very
    /// thing `HeaderIdentityProof` refuses to represent. Any other pane whose header happens to carry
    /// six or eight sort buttons satisfied a count; it does not satisfy these labels.
    // [String?] rather than [String]: readHeaders keeps the nil for a title AX would not give,
    // and `matches` refuses nil. Compacting them away here would silently shorten the list and let
    // a header with a missing title match a shorter schema.
    private static func titlesMatch(_ titles: [String?], _ columns: [AXLocalePolicy.LabelSet]) -> Bool {
        guard titles.count == columns.count else { return false }
        return zip(titles, columns).allSatisfy { title, column in column.matches(title) }
    }

    private static func visibleRows(
        of table: AXUIElement, in rows: [AXUIElement], runtime: AXHelpers.Runtime
    ) -> (rows: [AXUIElement], members: AXHelpers.ElementIdentitySet)? {
        guard let visible: [AXUIElement] = AXHelpers.getAttribute(table, "AXVisibleRows", runtime: runtime),
              !visible.isEmpty, visible.count <= rows.count else { return nil }
        var all = AXHelpers.ElementIdentitySet()
        var shown = AXHelpers.ElementIdentitySet()
        guard rows.allSatisfy({ all.insert($0) }),
              visible.allSatisfy({ all.contains($0) && shown.insert($0) }) else { return nil }
        return (visible, shown)
    }

    /// Only the selected-region reader supplies this scope to the track census.
    struct CensusRows {
        let visible: AXHelpers.ElementIdentitySet
        let offscreen: AXHelpers.ElementIdentitySet

        func permitsFailure(in row: AXUIElement, column: Int, cellCount: Int) -> Bool {
            if offscreen.contains(row) { return true }
            return visible.contains(row) && cellCount == expectedHeaderTitles.count
                && expectedHeaderTitles.indices.contains(column) && flagColumnTitles.contains(expectedHeaderTitles[column])
        }
    }

    static func censusRows(in window: AXUIElement, runtime: AXHelpers.Runtime) -> CensusRows? {
        guard let tab = try? findEventTab(in: window, runtime: runtime),
              (try? checkedState(of: tab, runtime: runtime)) == true,
              let table = try? findEventPaneAndTable(for: tab, in: window, runtime: runtime).table,
              let rows: [AXUIElement] = AXHelpers.getAttribute(table, "AXRows", runtime: runtime),
              let visible = visibleRows(of: table, in: rows, runtime: runtime),
              (try? readHeaders(of: table, runtime: runtime)) != nil else { return nil }
        var offscreen = AXHelpers.ElementIdentitySet()
        for row in rows where !visible.members.contains(row) { offscreen.insert(row) }
        return CensusRows(visible: visible.members, offscreen: offscreen)
    }

    private static func findEventPaneAndTable(
        for eventTab: AXUIElement,
        in mainWindow: AXUIElement,
        runtime: AXHelpers.Runtime
    ) throws -> (pane: AXUIElement, table: AXUIElement) {
        // Start at the retained window. The tab can be a sibling of the Event
        // group, so climbing until a table appears can cross a document boundary.
        var panes: [AXUIElement] = []
        var tabs = 0
        func visit(_ node: AXUIElement, depth: Int, inPane: Bool) throws {
            guard depth <= 20 else { throw EventListReadbackCollectorError.eventTableNotFound }
            // A missing subtree can hide another Event pane. Only a definitive
            // absence of children establishes a leaf during this walk.
            let children: [AXUIElement]
            switch AXHelpers.childrenResult(node, runtime: runtime) {
            case .success(let values): children = values
            case .failure(let error) where error.isDefinitiveAbsence: return
            case .failure: throw EventListReadbackCollectorError.eventTableNotFound
            }
            for child in children {
                if CFEqual(child, eventTab) { tabs += 1 }
                guard let role = AXHelpers.getRole(child, runtime: runtime) else {
                    throw EventListReadbackCollectorError.eventTableNotFound
                }
                guard [kAXGroupRole, kAXScrollAreaRole, kAXSplitGroupRole, kAXRadioGroupRole,
                       kAXListRole, kAXTabGroupRole].contains(where: { $0 as String == role }) else { continue }
                var isPane = false
                if !inPane, role == kAXGroupRole as String {
                    let description: Result<AnyObject?, AXHelpers.AXStatusError> =
                        AXHelpers.getAttributeResult(child, kAXDescriptionAttribute, runtime: runtime)
                    switch description {
                    case .success(let text as String):
                        isPane = AXLocalePolicy.eventListTab.matches(text, mode: .exactStrict)
                    case .success(nil): break
                    case .failure(let error) where error.isDefinitiveAbsence: break
                    default: throw EventListReadbackCollectorError.eventTableNotFound
                    }
                    if isPane { panes.append(child) }
                }
                try visit(child, depth: depth + 1, inPane: inPane || isPane)
            }
        }
        try visit(mainWindow, depth: 0, inPane: false)
        guard tabs == 1, panes.count == 1, let pane = panes.first else {
            throw EventListReadbackCollectorError.eventTableNotFound
        }
        // Event rows are data, never pane controls. Descending into each cell
        // here repeated a full table scan on every selection renewal.
        let tables = AXHelpers.findAllDescendants(
            of: pane, role: kAXTableRole as String, maxDepth: 12, outsideContentTables: true, runtime: runtime
        )
        guard !tables.isEmpty else { throw EventListReadbackCollectorError.eventTableNotFound }
        let matching: [AXUIElement]
        do {
            matching = tables.count == 1 ? tables : try tables.filter { try headerBinds($0, runtime: runtime) }
        } catch {
            throw EventListReadbackCollectorError.eventTableAmbiguous(count: tables.count)
        }
        // A sole malformed table reaches readHeaders for its specific schema error.
        let candidates = matching.isEmpty ? tables : matching
        guard candidates.count == 1, let table = candidates.first else {
            throw EventListReadbackCollectorError.eventTableAmbiguous(count: candidates.count)
        }
        for element in [eventTab, pane, table] {
            let read: Result<AXUIElement?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                element, kAXWindowAttribute, runtime: runtime
            )
            switch read {
            case .success(.some(let owner)) where CFEqual(owner, mainWindow): continue
            case .success(nil): continue // already rooted by the structural walk
            case .failure(let error) where error.isDefinitiveAbsence: continue
            default: throw EventListReadbackCollectorError.eventTableNotFound
            }
        }
        return (pane, table)
    }

    private static func rowList(
        of table: AXUIElement, equals sampled: [AXUIElement], runtime: AXHelpers.Runtime
    ) -> Bool {
        let current: [AXUIElement] = AXHelpers.getAttribute(table, "AXRows", runtime: runtime) ?? []
        return rowSelectionsMatch(current, sampled)
    }

    private static func paneMatches(
        window: AXUIElement, tab: AXUIElement, pair: (pane: AXUIElement, table: AXUIElement),
        runtime: AXLogicProElements.Runtime
    ) -> Bool {
        guard let active = AXLogicProElements.mainWindow(runtime: runtime), CFEqual(active, window),
              let currentTab = try? findEventTab(in: window, runtime: runtime.ax), CFEqual(currentTab, tab),
              let current = try? findEventPaneAndTable(for: tab, in: window, runtime: runtime.ax)
        else { return false }
        return CFEqual(current.pane, pair.pane) && CFEqual(current.table, pair.table)
    }

    private static func checkedState(
        of element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) throws -> Bool {
        guard let value = AXValueExtractors.extractButtonState(element, runtime: runtime) else {
            throw EventListReadbackCollectorError.eventTabStateUnavailable
        }
        return value
    }

    private static func restoreEventTab(
        _ tab: AXUIElement,
        wasSelected: Bool,
        runtime: AXHelpers.Runtime
    ) {
        guard let selected = try? checkedState(of: tab, runtime: runtime), selected != wasSelected,
              restorationActionPermitted() else {
            return
        }
        _ = AXHelpers.performAction(tab, kAXPressAction, runtime: runtime)
    }

    private static func restoreRowSelection(
        _ originalRows: [AXUIElement],
        table: AXUIElement,
        runtime: AXHelpers.Runtime,
        telemetry: inout RowSelectionTelemetry
    ) -> Bool {
        guard telemetry.contextHolds(), telemetry.ownsSelection(in: table, runtime: runtime) else { return false }
        guard let last = telemetry.lastConfirmed else { return !telemetry.writeAttempted }
        if rowSelectionsMatch([last], originalRows) { return true }
        guard restorationActionPermitted() else { return false }
        guard AXHelpers.setAttribute(
            table,
            kAXSelectedRowsAttribute,
            originalRows as CFArray,
            runtime: runtime
        ) else { return false }
        guard let restoredRows: [AXUIElement] = AXHelpers.getAttribute(
            table,
            kAXSelectedRowsAttribute,
            runtime: runtime
        ) else { return false }
        guard rowSelectionsMatch(restoredRows, originalRows) else { return false }
        telemetry.lastConfirmed = nil
        return true
    }

    private static func rowSelectionsMatch(
        _ lhs: [AXUIElement],
        _ rhs: [AXUIElement]
    ) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { CFEqual($0, $1) }
    }

    private static func forwardActionPermitted() -> Bool {
        guard !Task.isCancelled else { return false }
        guard let context = OperationTraceContext.current else { return true }
        guard !context.cancellationRequested(),
              context.deadline.map({ ContinuousClock.now < $0 }) ?? true
        else { return false }
        return !context.mutationGateAcquired || context.ownsGate()
    }

    /// Cancellation still permits the owned inverse, but a reclaimed claim never does. A late
    /// restoration write could otherwise disturb the successor that acquired the gate.
    private static func restorationActionPermitted() -> Bool {
        guard let context = OperationTraceContext.current else { return true }
        return !context.mutationGateAcquired || context.ownsGate()
    }

    // MARK: - Header and metadata

    private static func readHeaders(
        of table: AXUIElement,
        runtime: AXHelpers.Runtime
    ) throws -> HeaderBinding {
        guard let header: AXUIElement = AXHelpers.getAttribute(table, kAXHeaderAttribute, runtime: runtime) else {
            throw EventListReadbackCollectorError.headerUnavailable
        }
        let children = AXHelpers.getChildren(header, runtime: runtime)
        let sortButtons = children.filter {
            AXHelpers.getRole($0, runtime: runtime) == (kAXButtonRole as String)
                && (AXHelpers.getAttribute($0, kAXSubroleAttribute, runtime: runtime) as String?) == "AXSortButton"
        }
        guard sortButtons.count == children.count else {
            throw EventListReadbackCollectorError.headerSortButtonsUnavailable
        }
        let titles = sortButtons.map { AXHelpers.getTitle($0, runtime: runtime) }

        if titlesMatch(titles, regionLevelHeaderColumns) {
            throw EventListReadbackCollectorError.paneAtRegionLevel
        }

        for index in expectedHeaderColumns.indices {
            let column = expectedHeaderColumns[index]
            let actual = titles.indices.contains(index) ? titles[index] : nil
            guard column.matches(actual) else {
                // The reported `expected` stays canonical so the error names one thing across
                // locales, while `actual` carries whatever Logic really rendered.
                throw EventListReadbackCollectorError.headerMismatch(
                    expected: column.canonical, actual: actual
                )
            }
        }
        guard titles.count == expectedHeaderTitles.count else {
            throw EventListReadbackCollectorError.headerMismatch(
                expected: "<end of header>",
                actual: titles[expectedHeaderTitles.count] ?? ""
            )
        }

        let ids = expectedHeaderTitles.map(AXColumnID.init(id:))
        return HeaderBinding(
            liveTitles: titles.compactMap { $0 },
            orderedIDs: ids,
            positionID: ids[2],
            numberID: ids[5],
            valueID: ids[6]
        )
    }

    private static let filterTitles: [(labels: AXLocalePolicy.LabelSet, id: FilterControlID)] = [
        (AXLocalePolicy.eventListFilterNotes, .noteEvents),
        (AXLocalePolicy.eventListFilterProgramChange, .programChange),
        (AXLocalePolicy.eventListFilterPitchBend, .pitchBend),
        (AXLocalePolicy.eventListFilterController, .controller),
        (AXLocalePolicy.eventListFilterAftertouch, .aftertouch),
        (AXLocalePolicy.eventListFilterPolyAftertouch, .polyAftertouch),
        (AXLocalePolicy.eventListFilterSystemExclusive, .systemExclusive),
        (AXLocalePolicy.eventListFilterAdditionalInfo, .additionalInfo),
    ]

    private static func readFilters(
        in pane: AXUIElement,
        runtime: AXHelpers.Runtime
    ) throws -> FilterEvidence {
        let controls = AXHelpers.findAllDescendants(
            of: pane,
            role: kAXCheckBoxRole as String,
            maxDepth: 16,
            outsideContentTables: true,
            runtime: runtime
        )
        // Resolve all roles from one title sample per control. Re-reading a
        // changing title per role can make one checkbox stand in for two.
        let labeled = controls.map { (element: $0, title: AXHelpers.getTitle($0, runtime: runtime)) }
        var bound = AXHelpers.ElementIdentitySet()
        var evidence: [FilterEvidence.Checkbox] = []
        for filter in filterTitles {
            let matches = labeled.filter { filter.labels.matches($0.title) }
            guard matches.count == 1, let control = matches.first?.element, bound.insert(control),
                  let checked = AXValueExtractors.extractButtonState(control, runtime: runtime)
            else {
                throw EventListReadbackCollectorError.filterEvidenceIncomplete(
                    title: filter.labels.canonical
                )
            }
            // A stable table can still exclude every note. Stop before paging
            // instead of selecting rows from the remaining event classes.
            if filter.id == .noteEvents && !checked {
                throw EventListReadbackCollectorError.noteEventsHidden
            }
            evidence.append(.init(id: filter.id.rawValue, checked: checked))
        }
        return FilterEvidence(checkboxes: evidence)
    }

    private static func readStaticText(
        label: AXLocalePolicy.LabelSet,
        in pane: AXUIElement,
        runtime: AXHelpers.Runtime
    ) throws -> String {
        let missing: EventListReadbackCollectorError = label == AXLocalePolicy.eventListRegionPathHelp
            ? .regionPathMissing : .itemCountMissing
        // An unreadable sibling can hide a second path or count.
        let matches = try AXHelpers.findAllDescendants(
            of: pane,
            role: kAXStaticTextRole as String,
            maxDepth: 16,
            outsideContentTables: true,
            runtime: runtime
        ).filter { text in
            guard case .success(let help) = AXLogicProElements.slotDecidingString(text, kAXHelpAttribute, runtime: runtime)
            else { throw missing }
            if let help { return label.matches(help) }
            // The Event pane publishes the same field labels in AXDescription
            // (2026-12-12 en-US census). AXValue holds the path or count itself.
            guard case .success(let description) = AXLogicProElements.slotDecidingString(
                text, kAXDescriptionAttribute, runtime: runtime) else { throw missing }
            return label.matches(description)
        }
        // A title can remain readable after a failed value read. Only use
        // it when the static text has no value attribute or reports no value.
        func metadataValue(_ text: AXUIElement) -> String? {
            let read: Result<AnyObject?, AXHelpers.AXStatusError> =
                AXHelpers.getAttributeResult(text, kAXValueAttribute, runtime: runtime)
            switch read {
            case .success(let value?): return value as? String
            case .failure(let error) where !error.isDefinitiveAbsence: return nil
            default: return AXHelpers.getTitle(text, runtime: runtime)
            }
        }
        guard matches.count == 1, let text = matches.first, let value = metadataValue(text)
        else { throw missing }
        return value
    }

    // MARK: - Row harvesting

    private static func harvestRows(
        from table: AXUIElement,
        headers: HeaderBinding,
        runtime: AXHelpers.Runtime,
        telemetry: inout RowSelectionTelemetry
    ) throws -> RowHarvest {
        let rows = telemetry.population
        let started = ContinuousClock.now
        let passA = try harvestVirtualWindowPass(
            pass: "A", rows: rows,
            table: table,
            headers: headers,
            runtime: runtime,
            telemetry: &telemetry
        )
        // A second pass can put a reused row back at its original index.
        // Check the row keys and selection while the first pass still stands.
        guard telemetry.contextHolds(), telemetry.ownsSelection(in: table, runtime: runtime) else {
            throw EventListReadbackCollectorError.contextChanged
        }
        let passB = try harvestVirtualWindowPass(
            pass: "B", rows: rows,
            table: table,
            headers: headers,
            runtime: runtime,
            telemetry: &telemetry
        )
        let harvest = try stitchVirtualWindows([passA, passB])
        if rows.count >= 1_000 {
            Log.info("Event List both passes: \(rows.count) rows in \(started.duration(to: .now))", subsystem: "midi")
        }
        return harvest
    }

    private static func harvestVirtualWindowPass(
        pass: String, rows: [AXUIElement],
        table: AXUIElement,
        headers: HeaderBinding,
        runtime: AXHelpers.Runtime,
        telemetry: inout RowSelectionTelemetry
    ) throws -> [VirtualWindowObservation] {
        var windows: [VirtualWindowObservation] = []
        var observedKeys: Set<RowKey> = []
        var selections = 0
        var lastRequested: Int?
        var pendingRow: AXUIElement?
        var jump: ClosedRange<Int>?
        var backwards = false
        var windowsRead = 0
        let started = ContinuousClock.now
        defer {
            let elapsed = started.duration(to: .now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            Log.info("Event List pass=\(pass) windows_read=\(windowsRead) discarded=\(windowsRead - windows.count) "
                     + "seconds=\(seconds) rows=\(observedKeys.count)/\(rows.count) selections=\(selections)", subsystem: "midi")
        }
        var coverageAtSelection = -1
        var retriedRead = false

        while true {
            let (window, shown) = try readVirtualWindow(
                rows, table: table, headers: headers, runtime: runtime, telemetry: &telemetry,
                pendingRow: pendingRow, windowsRead: &windowsRead
            )
            windows.append(window)
            observedKeys.formUnion(window.rows.map(\.key))
            if observedKeys.count == rows.count { return windows }

            func missing(_ index: Int) -> Bool { !observedKeys.contains(RowKey(index: index)) }
            // Start the independent verification pass at the end we just reached.
            // Without an observed viewport keep the original first-gap traversal.
            if windows.count == 1 {
                backwards = pass == "B" && shown != nil && !missing(rows.count - 1)
            }
            let gap = backwards ? rows.indices.last(where: missing) : rows.indices.first(where: missing)
            guard let firstMissing = gap else {
                throw EventListReadbackCollectorError.harvestIncomplete(
                    populated: observedKeys.count,
                    total: rows.count,
                    passes: selections
                )
            }
            guard telemetry.contextHolds(), telemetry.ownsSelection(in: table, runtime: runtime) else {
                throw EventListReadbackCollectorError.contextChanged
            }
            // Selection can be acknowledged before the row's cells arrive.
            // Allow one more observation, but never reselect a stalled row.
            if lastRequested == firstMissing {
                guard !retriedRead else {
                    throw EventListReadbackCollectorError.harvestIncomplete(
                        populated: observedKeys.count, total: rows.count, passes: selections
                    )
                }
                retriedRead = true
                continue
            }
            // No further selection until the preceding write increased coverage.
            // Every successful step consumes at least one of the initial AXRows.
            guard observedKeys.count > coverageAtSelection, selections < rows.count else {
                throw EventListReadbackCollectorError.harvestIncomplete(
                    populated: observedKeys.count,
                    total: rows.count,
                    passes: selections
                )
            }
            // Logic normally draws the requested row at the near edge. Aim at
            // the far end of one unseen page. If the last jump skipped a gap,
            // target that gap directly for this step, then resume page jumps.
            var nextIndex = firstMissing
            if let shown, jump?.contains(firstMissing) != true {
                let direction = backwards ? -1 : 1
                for _ in 1..<shown {
                    let candidate = nextIndex + direction
                    guard rows.indices.contains(candidate), missing(candidate) else { break }
                    nextIndex = candidate
                }
            }
            jump = nextIndex == firstMissing ? nil : min(firstMissing, nextIndex)...max(firstMissing, nextIndex)
            guard telemetry.permitsMaterialization, forwardActionPermitted() else {
                throw EventListReadbackCollectorError.rowSelectionFailed(index: nextIndex)
            }
            telemetry.writeAttempted = true
            guard AXHelpers.setAttribute(
                table,
                kAXSelectedRowsAttribute,
                [rows[nextIndex]] as CFArray,
                runtime: runtime
            ) else {
                throw EventListReadbackCollectorError.rowSelectionFailed(index: nextIndex)
            }
            guard telemetry.ownsSelection(in: table, runtime: runtime, confirming: rows[nextIndex]) else {
                throw EventListReadbackCollectorError.contextChanged
            }
            coverageAtSelection = observedKeys.count
            lastRequested = nextIndex
            pendingRow = shown == nil ? nil : rows[nextIndex]
            retriedRead = false
            selections += 1
        }
    }

    private enum WindowRedraw: Error {
        case sharedControl, moved
        case incomplete(EventListReadbackCollectorError)
    }

    private static func readVirtualWindow(
        _ rows: [AXUIElement],
        table: AXUIElement,
        headers: HeaderBinding,
        runtime: AXHelpers.Runtime,
        telemetry: inout RowSelectionTelemetry,
        pendingRow: AXUIElement?,
        windowsRead: inout Int
    ) throws -> (VirtualWindowObservation, Int?) {
        // The caller checked the initial context and selection. A redraw must
        // renew both after the wait, without another selection write.
        var retriedIncomplete = false
        for attempt in 0..<5 {
            if attempt > 0 {
                guard forwardActionPermitted() else { throw EventListReadbackCollectorError.contextChanged }
                Thread.sleep(forTimeInterval: 0.025)
                guard forwardActionPermitted(), telemetry.contextHolds(),
                      telemetry.ownsSelection(in: table, runtime: runtime)
                else { throw EventListReadbackCollectorError.contextChanged }
            }
            windowsRead += 1
            do {
                let visible = visibleRows(of: table, in: rows, runtime: runtime)
                guard attempt == 0 || visible != nil else { throw EventListReadbackCollectorError.contextChanged }
                // AXSelectedRows can acknowledge the write while AXVisibleRows
                // still describes the previous page. Do not sample its controls.
                if let pendingRow, visible?.members.contains(pendingRow) != true { continue }
                let window = try sampleWindow(rows, table: table, headers: headers, runtime: runtime,
                                              telemetry: &telemetry, visible: visible)
                return (window, visible?.rows.count)
            } catch WindowRedraw.incomplete(let refusal) {
                guard !retriedIncomplete, attempt < 4 else { throw refusal }
                retriedIncomplete = true
            } catch WindowRedraw.sharedControl, WindowRedraw.moved {
                continue
            }
        }
        throw EventListReadbackCollectorError.contextChanged
    }

    private static func sampleWindow(
        _ rows: [AXUIElement], table: AXUIElement, headers: HeaderBinding, runtime: AXHelpers.Runtime,
        telemetry: inout RowSelectionTelemetry,
        visible: (rows: [AXUIElement], members: AXHelpers.ElementIdentitySet)?
    ) throws -> VirtualWindowObservation {
        let paged = (visible?.rows.count ?? rows.count) < rows.count
        var fields = AXHelpers.ElementIdentitySet()
        var unavailableFlags = false
        let observations = try rows.indices.compactMap { index -> VirtualWindowRow? in
            if paged, visible?.members.contains(rows[index]) != true { return nil }
            let row: RawEventRow
            do {
                row = try readRow(
                    rows[index], index: index, headers: headers, fields: &fields, runtime: runtime, drawn: visible != nil,
                    onContextFailure: { reason in
                        let viewport = visible.map { "visible=\($0.members.contains(rows[index])) shown=\($0.rows.count)" }
                            ?? "visibility=unread"
                        Log.info("Event List row=\(index) total=\(rows.count) \(viewport) \(reason)", subsystem: "midi")
                    },
                    unavailableFlag: {
                        guard telemetry.permitsUnavailableFlags else {
                            throw EventListReadbackCollectorError.contextChanged
                        }
                        unavailableFlags = true
                    }
                )
            } catch let EventListReadbackCollectorError.rowCellCountMismatch(_, expected, actual) where actual < expected {
                if visible != nil { throw WindowRedraw.incomplete(.contextChanged) }
                return nil
            } catch EventListReadbackCollectorError.cellChildCountMismatch(_, _, 0) {
                if visible != nil { throw WindowRedraw.incomplete(.contextChanged) }
                return nil
            }
            guard isPopulated(row, headers: headers) else {
                if visible != nil { throw WindowRedraw.incomplete(.rowSelectionFailed(index: index)) }
                return nil
            }
            return VirtualWindowRow(key: RowKey(index: index), row: row)
        }
        if let visible {
            guard let end = visibleRows(of: table, in: rows, runtime: runtime) else {
                throw EventListReadbackCollectorError.contextChanged
            }
            guard rowSelectionsMatch(visible.rows, end.rows) else { throw WindowRedraw.moved }
        }
        if paged { telemetry.observedVirtualData = true }
        // Missing flags alone never authorize a selection.
        if unavailableFlags && !(telemetry.boundOwner && telemetry.observedVirtualData) {
            guard !telemetry.writeAttempted else { throw EventListReadbackCollectorError.contextChanged }
            telemetry.permitsMaterialization = false
        }
        return VirtualWindowObservation(totalRows: rows.count, rows: observations)
    }

    private static func readRows(
        _ rows: [AXUIElement],
        headers: HeaderBinding,
        runtime: AXHelpers.Runtime
    ) throws -> [RawEventRow] {
        var fields = AXHelpers.ElementIdentitySet()
        return try rows.enumerated().map { index, row in
            try readRow(row, index: index, headers: headers, fields: &fields, runtime: runtime)
        }
    }

    private static func readRow(
        _ row: AXUIElement,
        index: Int,
        headers: HeaderBinding,
        fields: inout AXHelpers.ElementIdentitySet,
        runtime: AXHelpers.Runtime,
        drawn: Bool = false,
        observeControl: (Int, AXUIElement) -> Void = { _, _ in },
        onContextFailure: (String) -> Void = { _ in },
        unavailableFlag: () throws -> Void = { throw EventListReadbackCollectorError.contextChanged }
    ) throws -> RawEventRow {
        let cells: [AXUIElement]
        switch AXHelpers.childrenResult(row, runtime: runtime) {
        case .success(let items): cells = items
        case .failure(let error):
            onContextFailure("row_children status=\(error.diagnosticLabel)")
            throw EventListReadbackCollectorError.contextChanged
        }
        let expected = headers.orderedIDs.count
        guard cells.count <= expected else {
            throw EventListReadbackCollectorError.rowCellCountMismatch(row: index, expected: expected, actual: cells.count)
        }

        // Inspect every present field before treating a gap as virtualization.
        // An early gap must not mask a later alias or a multi-value cell.
        var missingColumn: String?
        var result: RawEventRow = [:]
        for (columnIndex, cell) in cells.enumerated() {
            guard fields.insert(cell) else {
                onContextFailure("reused_cell column=\(columnIndex)")
                if drawn { throw WindowRedraw.sharedControl }
                throw EventListReadbackCollectorError.contextChanged
            }
            let title = expectedHeaderTitles[columnIndex]
            let isFlag = flagColumnTitles.contains(title)
            let children: [AXUIElement]
            switch AXHelpers.childrenResult(cell, runtime: runtime) {
            case .success(let items): children = items
            case .failure(let error) where isFlag && error.raw == AXError.failure.rawValue:
                // Visible Lock and Mute cells can fail AXChildren even with all note data present.
                // Omit the key in a read-only observation. Only a successful empty read means off.
                try unavailableFlag()
                continue
            case .failure(let error):
                onContextFailure("cell_children column=\(columnIndex) status=\(error.diagnosticLabel)")
                throw EventListReadbackCollectorError.contextChanged
            }
            // #293: L and M are the Lock and Mute FLAGS, and an unset flag is an EMPTY cell — measured
            // live on a three-note region, every row reads cell child counts [0, 0, 1, 1, 1, 1, 1, 1].
            // Requiring exactly one child everywhere therefore threw
            // `cellChildCountMismatch(row: 0, column: "L", actual: 0)` on the first cell of the first
            // row of any ordinary note, so this collector could not read a single real row.
            //
            // The absence is not ambiguous: those two cells expose no value-bearing attribute at all
            // (19 attribute names, all structural, `AXDescription` nil, no `AXValue`), so there is
            // nowhere else for a set flag to live and an empty cell means "off".
            //
            // Deliberately narrow: only the two flag columns may be empty. A missing child in a DATA
            // column is still a mismatch, because there the absence would be a datum that failed to
            // read rather than a state.
            if isFlag, children.isEmpty {
                result[headers.orderedIDs[columnIndex]] = RawCell()
                continue
            }
            if children.isEmpty {
                missingColumn = missingColumn ?? title
                continue
            }
            guard children.count == 1, let child = children.first else {
                throw EventListReadbackCollectorError.cellChildCountMismatch(
                    row: index,
                    column: title,
                    actual: children.count
                )
            }
            guard fields.insert(child) else {
                onContextFailure("reused_child column=\(columnIndex)")
                if drawn { throw WindowRedraw.sharedControl }
                throw EventListReadbackCollectorError.contextChanged
            }
            observeControl(columnIndex, child)
            let value = rawCell(title: title, child: child, runtime: runtime)
            if isFlag, (value.valueDescription ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                onContextFailure("empty_flag_description column=\(columnIndex)")
                if drawn { throw WindowRedraw.incomplete(.contextChanged) }
                throw EventListReadbackCollectorError.contextChanged
            }
            result[headers.orderedIDs[columnIndex]] = value
        }
        guard cells.count == expected else {
            throw EventListReadbackCollectorError.rowCellCountMismatch(row: index, expected: expected, actual: cells.count)
        }
        if let missingColumn {
            throw EventListReadbackCollectorError.cellChildCountMismatch(row: index, column: missingColumn, actual: 0)
        }
        return result
    }

    // Boolean AX values bridge to NSNumber. Check the type before reading
    // digits, and reject fractional text before Double can round it to a note.
    private static func midiSliderValue(_ child: AXUIElement, runtime: AXHelpers.Runtime) -> Double? {
        guard let raw = AXHelpers.getValue(child, runtime: runtime),
              CFGetTypeID(raw) != CFBooleanGetTypeID(),
              let text = (raw as? NSNumber)?.stringValue ?? (raw as? String) else { return nil }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 1 || (parts.count == 2 && !parts[1].isEmpty && parts[1].allSatisfy({ $0 == "0" })),
              let integer = Int(parts[0]) else { return nil }
        return Double(exactly: integer)
    }

    private static func rawCell(
        title: String,
        child: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> RawCell {
        switch title {
        case AXLocalePolicy.eventListColumnPosition.canonical, AXLocalePolicy.eventListColumnLengthInfo.canonical:
            let description = AXHelpers.getDescription(child, runtime: runtime)
            return RawCell(valueDescription: description, displayedGroup: bbtValues(description))
        case "Ch", "Num":
            return RawCell(sliderValue: midiSliderValue(child, runtime: runtime))
        case "Val":
            return RawCell(valueDescription: AXValueExtractors.extractValueDescription(child, runtime: runtime))
        default:
            return RawCell(
                valueDescription: AXHelpers.getDescription(child, runtime: runtime)
                    ?? AXValueExtractors.extractValueDescription(child, runtime: runtime)
            )
        }
    }

    private static func isPopulated(_ row: RawEventRow, headers: HeaderBinding) -> Bool {
        guard let position = row[headers.positionID]?.valueDescription,
              let number = row[headers.numberID]?.sliderValue,
              let value = row[headers.valueID]?.valueDescription,
              !position.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return false
        }
        return number.isFinite
    }

    /// Event-list BBT cells are exactly four ASCII integer groups separated by
    /// single spaces. Time display (`01:00:00:00.00`) cannot satisfy this.
    static func bbtValues(_ text: String?) -> [Int64]? {
        #if DEBUG
        LanguageTrace.parses("eventListPosition", text ?? "")
        #endif
        guard let text else { return nil }
        // Position can include one trailing ASCII space. Keep the
        // original description unchanged for comparison and reporting.
        let fields = text.last == " " ? text.dropLast() : text[...]
        let groups = fields.split(separator: " ", omittingEmptySubsequences: false)
        guard groups.count == 4,
              groups.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } })
        else {
            return nil
        }
        let values = groups.compactMap { Int64($0) }
        return values.count == 4 ? values : nil
    }

    // MARK: - Display mode

    private struct PaneViewMenuAcquisition {
        let opener: AXUIElement
        let menu: AXUIElement
        let openedByCollector: Bool
    }

    private enum PaneViewMenuAcquisitionResult {
        case acquired(PaneViewMenuAcquisition)
        case unavailable
        case unsettled
    }

    private static let viewMenuAppearanceTimeout = ControlBarDisplayMode.menuAppearanceTimeout
    private static let viewMenuPollInterval = ControlBarDisplayMode.menuAppearancePollInterval
    private static let viewMenuClosureTimeout = ControlBarDisplayMode.modeConfirmationTimeout

    /// The Event pane's own View menu, opened so its items are readable.
    ///
    /// The menu has to be shown before its entries materialise; the mark character that says whether
    /// the Time display is active is only meaningful once they have. Ownership is explicit so only
    /// a menu opened by this acquisition is cancelled; a menu the user already had open is retained.
    private static func paneViewMenu(
        in pane: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> PaneViewMenuAcquisitionResult {
        let buttons = AXHelpers.findAllDescendants(
            of: pane, role: kAXMenuButtonRole as String, maxDepth: 8, runtime: runtime
        ).filter {
            AXLocalePolicy.elementMatches($0, AXLocalePolicy.viewMenuBar, runtime: runtime)
        }
        guard buttons.count == 1, let button = buttons.first,
              let baseline = paneViewMenus(under: button, runtime: runtime),
              baseline.count <= 1 else { return .unavailable }
        if let existing = baseline.first {
            return .acquired(PaneViewMenuAcquisition(
                opener: button,
                menu: existing,
                openedByCollector: false
            ))
        }
        guard forwardActionPermitted() else { return .unavailable }
        _ = AXHelpers.performAction(button, kAXShowMenuAction as String, runtime: runtime)
        let deadline = Date().addingTimeInterval(viewMenuAppearanceTimeout)
        repeat {
            if let menus = paneViewMenus(under: button, runtime: runtime) {
                if menus.count == 1, let menu = menus.first {
                    return .acquired(PaneViewMenuAcquisition(
                        opener: button,
                        menu: menu,
                        openedByCollector: true
                    ))
                }
                if menus.count > 1 { return .unsettled }
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            Thread.sleep(forTimeInterval: min(viewMenuPollInterval, remaining))
        } while Date() < deadline
        return .unsettled
    }

    private static func paneViewMenus(
        under opener: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> [AXUIElement]? {
        guard case .success(let children) = AXHelpers.childrenResult(opener, runtime: runtime) else {
            return nil
        }
        var menus: [AXUIElement] = []
        for child in children {
            let role: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                child,
                kAXRoleAttribute as String,
                runtime: runtime
            )
            guard case .success(.some(let value)) = role else { return nil }
            if value == (kAXMenuRole as String) { menus.append(child) }
        }
        return menus
    }

    private static func cancelOwnedPaneViewMenu(
        _ acquisition: PaneViewMenuAcquisition,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        guard acquisition.openedByCollector,
              case .success(let actions) = AXHelpers.getActionNamesResult(
                  acquisition.menu,
                  runtime: runtime
              ),
              actions.contains(kAXCancelAction as String),
              restorationActionPermitted(),
              AXHelpers.performAction(
                  acquisition.menu,
                  kAXCancelAction as String,
                  runtime: runtime
              ) else {
            return !acquisition.openedByCollector
        }

        let deadline = Date().addingTimeInterval(viewMenuClosureTimeout)
        repeat {
            if let menus = paneViewMenus(under: acquisition.opener, runtime: runtime),
               menus.isEmpty {
                return true
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            Thread.sleep(forTimeInterval: min(viewMenuPollInterval, remaining))
        } while Date() < deadline
        return paneViewMenus(under: acquisition.opener, runtime: runtime)?.isEmpty == true
    }

    /// Only an observed absence means unchecked. A missing subtree or
    /// unreadable sibling can hide a second matching menu item.
    private static func timeDisplayMark(in menu: AXUIElement, runtime: AXHelpers.Runtime) -> Bool? {
        guard case .success(let census) = AXHelpers.censusDescendantResult(
            of: menu, role: kAXMenuItemRole as String, maxDepth: 8,
            runtime: runtime, requiresCompleteTraversal: true
        ) else { return nil }

        var match: AXUIElement?
        for item in census.matches {
            guard case .success(let matches) = AXLocalePolicy.elementMatchesResult(
                item, AXLocalePolicy.eventPositionAsTimeMenuItem, runtime: runtime
            ) else { return nil }
            if matches {
                guard match == nil else { return nil }
                match = item
            }
        }
        guard let match else { return nil }
        let read: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            match, kAXMenuItemMarkCharAttribute as String, runtime: runtime
        )
        switch read {
        case .success(nil): return false
        case .success(let value?):
            guard let mark = value as? String else { return nil }
            return !mark.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .failure(let error) where error.isDefinitiveAbsence: return false
        case .failure: return nil
        }
    }

    private static func refuseTimeDisplayIfNeeded(
        pane: AXUIElement,
        runtime: AXLogicProElements.Runtime,
        rows: [RowKey: RawEventRow],
        positionColumn: AXColumnID
    ) throws {
        // The setting lives in the EVENT PANE's own View menu, together with the column toggles —
        // not in the application menu bar. Measured on Logic 12.3: the app View menu holds sixteen
        // entries (Library, Inspector, Mixer, … Enter Full Screen) and none of them is this one, so
        // searching there found zero matches and every collect() threw displayModeUnavailable before
        // it could return evidence. Nothing caught it because the collector is reachable from no
        // dispatcher, and the unit tests supply the mode through a seam rather than a live menu.
        let acquisition: PaneViewMenuAcquisition
        switch paneViewMenu(in: pane, runtime: runtime.ax) {
        case .acquired(let acquired):
            acquisition = acquired
        case .unavailable:
            throw EventListReadbackCollectorError.displayModeUnavailable
        case .unsettled:
            throw EventListReadbackCollectorError.viewMenuDismissalFailed(
                primary: .displayModeUnavailable
            )
        }
        let primaryFailure: EventListReadbackCollectorError?
        if let markedAsTime = timeDisplayMark(in: acquisition.menu, runtime: runtime.ax) {
            let allPositionsAreBBT = rows.values.allSatisfy {
                $0[positionColumn]?.displayedGroup?.count == 4
            }

            switch (markedAsTime, allPositionsAreBBT) {
            case (false, true):
                primaryFailure = nil
            case (true, false):
                primaryFailure = .timeDisplayEnabled
            default:
                primaryFailure = .displayModeDisagreement(
                    markedAsTime: markedAsTime,
                    positionsAreBBT: allPositionsAreBBT
                )
            }
        } else {
            primaryFailure = .displayModeUnavailable
        }

        if acquisition.openedByCollector,
           !cancelOwnedPaneViewMenu(acquisition, runtime: runtime.ax) {
            throw EventListReadbackCollectorError.viewMenuDismissalFailed(
                primary: primaryFailure
            )
        }
        if let primaryFailure {
            throw primaryFailure
        }
    }
}

/// The probe's own refusal, deliberately NOT a case of `EventListReadbackCollectorError`. That
/// enum is mirrored case-for-case by the provider's public error, and `collect` can never fail
/// this way — a case there would be an absence dressed as a possibility.
enum EventListProbeRefusal: Error, Equatable, Sendable, CustomStringConvertible {
    case eventTabNotSelected

    var description: String {
        switch self {
        case .eventTabNotSelected:
            return "Event List tab is not selected. This read-only probe terminated without changing the Event List; no observation was produced."
        }
    }
}

enum EventListReadbackCollectorError: Error, Equatable, Sendable, CustomStringConvertible {
    case mainWindowUnavailable
    case contextChanged
    case eventTabNotFound
    case eventTabAmbiguous(count: Int)
    case eventTabStateUnavailable
    case eventTabActivationFailed
    case eventTableNotFound
    case eventTableAmbiguous(count: Int)
    case headerUnavailable
    case headerSortButtonsUnavailable
    case paneAtRegionLevel
    case headerMismatch(expected: String, actual: String?)
    case filterEvidenceIncomplete(title: String)
    case noteEventsHidden
    case itemCountMissing
    case regionPathMissing
    case rowsUnavailable
    case rowSelectionBaselineUnavailable(status: Int32)
    case rowSelectionBaselineMalformed
    case rowSelectionFailed(index: Int)
    indirect case rowSelectionRestorationFailed(primary: EventListReadbackCollectorError?)
    case rowCellCountMismatch(row: Int, expected: Int, actual: Int)
    case cellChildCountMismatch(row: Int, column: String, actual: Int)
    case harvestIncomplete(populated: Int, total: Int, passes: Int)
    case displayModeUnavailable
    case timeDisplayEnabled
    case displayModeDisagreement(markedAsTime: Bool, positionsAreBBT: Bool)
    indirect case viewMenuDismissalFailed(primary: EventListReadbackCollectorError?)

    var description: String {
        switch self {
        case .mainWindowUnavailable: return "Logic Pro main window is unavailable."
        case .contextChanged: return "Event List context changed during collection."
        case .eventTabNotFound:
            // The labels the lookup ACTUALLY used, not a literal it stopped using. The message said
            // `AXDescription Event`, which on a Korean Logic names a description that does not
            // exist — the tab there describes itself `이벤트`, and the lookup has gone through
            // `AXLocalePolicy.eventListTab` since 2026-08-29. A reader following the old text would
            // hunt for the wrong string, and the likeliest real cause is not a missing tab at all
            // but a List Editors pane that is closed.
            return "Event List tab was not found (looked for an AXRadioButton described "
                + AXLocalePolicy.eventListTab.labels.map { "`\($0)`" }.joined(separator: " or ")
                + "). The List Editors pane may be closed."
        case let .eventTabAmbiguous(count): return "Event List tab is ambiguous (\(count) matches)."
        case .eventTabStateUnavailable: return "Event List tab selection state is unavailable."
        case .eventTabActivationFailed: return "Could not activate the Event List tab."
        case .eventTableNotFound: return "Event List table was not found in the Event pane."
        case let .eventTableAmbiguous(count): return "Event List table is ambiguous (\(count) matches)."
        case .headerUnavailable: return "Event List table has no AXHeader."
        case .headerSortButtonsUnavailable: return "Event List header does not expose only sort-button columns."
        case .paneAtRegionLevel: return "Event List is at region level; event-level rows are unavailable."
        case let .headerMismatch(expected, actual):
            return "Event List column mismatch at \(expected): found \(actual ?? "<missing>")."
        case .noteEventsHidden: return "The Event List Notes filter is off."
        case let .filterEvidenceIncomplete(title): return "Event List filter evidence is incomplete: \(title)."
        case .itemCountMissing: return "Event List Number of Items text is unavailable."
        case .regionPathMissing: return "Event List Region Path text is unavailable."
        case .rowsUnavailable: return "Event List AXRows is unavailable."
        case let .rowSelectionBaselineUnavailable(status):
            return "The original Event List row selection is unreadable (AX status \(status))."
        case .rowSelectionBaselineMalformed:
            return "The original Event List row selection has an unexpected value shape."
        case let .rowSelectionFailed(index): return "Could not select Event List row \(index) to materialize it."
        case let .rowSelectionRestorationFailed(primary):
            return [primary?.description, "The original Event List row selection could not be restored and verified."]
                .compactMap { $0 }
                .joined(separator: " ")
        case let .rowCellCountMismatch(row, expected, actual):
            return "Event List row \(row) has \(actual) cells; expected \(expected)."
        case let .cellChildCountMismatch(row, column, actual):
            return "Event List row \(row), column \(column) has \(actual) cell children; expected 1."
        case let .harvestIncomplete(populated, total, passes):
            return "Event List materialization incomplete: \(populated)/\(total) rows after \(passes) passes."
        case .displayModeUnavailable: return "Event Position and Length as Time menu state is unavailable."
        case .timeDisplayEnabled: return "Event List is displaying position and length as time."
        case let .displayModeDisagreement(markedAsTime, positionsAreBBT):
            return "Event List display mode disagrees with Position format (mark=\(markedAsTime), BBT=\(positionsAreBBT))."
        case let .viewMenuDismissalFailed(primary):
            return [primary?.description, "The Event List View menu opened by this read could not be dismissed."]
                .compactMap { $0 }
                .joined(separator: " ")
        }
    }
}

extension EventListReadbackCollector {
    /// The control value Logic arrives at when `value` becomes `desired`. A velocity is a MIDI 2.0 number in the high
    /// 16 bits and its step is one MIDI 1.0 unit, 1 << 25; Logic keeps the lower bits (13.0.1: 100 is 0xC924, and 91
    /// reached from it 0xB724). nil when the control does not show `value` in these units.
    static func controlValue(from original: NSNumber, value: UInt8, to desired: UInt8, pitch: Bool) -> NSNumber? {
        let unit: Int64 = pitch ? 1 : 1 << 25
        guard let raw = Int64(exactly: original.doubleValue), raw >= 0, raw / unit == Int64(value),
              !pitch || raw == Int64(value) else { return nil }
        return NSNumber(value: raw + (Int64(desired) - Int64(value)) * unit)
    }

    struct EditView: @unchecked Sendable {
        let window: AXUIElement
        let table: AXUIElement
        let focus: AXUIElement
        let selected: [AXUIElement]
        let visible: [AXUIElement]
        let rows: [AXUIElement]

        static func capture() -> Self? {
            let runtime = AXLogicProElements.Runtime.production
            guard let pid = runtime.logicProPID(),
                  let window = AXLogicProElements.mainWindow(runtime: runtime),
                  let tab = try? findEventTab(in: window, runtime: runtime.ax),
                  (try? checkedState(of: tab, runtime: runtime.ax)) == true,
                  let pair = try? findEventPaneAndTable(for: tab, in: window, runtime: runtime.ax),
                  let focus: AXUIElement = AXHelpers.getAttribute(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute),
                  let selected: [AXUIElement] = AXHelpers.getAttribute(pair.table, kAXSelectedRowsAttribute),
                  let visible: [AXUIElement] = AXHelpers.getAttribute(pair.table, "AXVisibleRows"), !visible.isEmpty,
                  let rows: [AXUIElement] = AXHelpers.getAttribute(pair.table, kAXRowsAttribute)
            else { return nil }
            return Self(window: window, table: pair.table, focus: focus, selected: selected, visible: visible, rows: rows)
        }

        func preserved() -> Bool {
            guard let current = Self.capture() else { return false }
            let changed = changes(to: current)
            if !changed.isEmpty { Log.info("Event List view changed: \(changed.joined(separator: " "))", subsystem: "midi") }
            return changed.isEmpty
        }

        func matches(_ current: Self) -> Bool { changes(to: current).isEmpty }

        /// Writing a number selects its row (13.0.1). The rows to select again after such an edit: nil when anything
        /// else changed too, or when something other than the edited row is selected now, which is not ours to undo.
        func selectionToRestore(in current: Self, afterEditing index: Int) -> [AXUIElement]? {
            guard changes(to: current) == ["selection"], current.rows.count == rows.count,
                  current.rows.indices.contains(index),
                  rowSelectionsMatch(current.selected, [current.rows[index]]) else { return nil }
            let places = selected.map { row in rows.firstIndex { CFEqual($0, row) } }
            return places.contains(nil) ? nil : places.compactMap { $0 }.map { current.rows[$0] }
        }

        func restoreSelection(afterEditing index: Int) {
            guard let current = Self.capture(), let wanted = selectionToRestore(in: current, afterEditing: index),
                  restorationActionPermitted() else { return }
            _ = AXHelpers.setAttribute(table, kAXSelectedRowsAttribute, wanted as CFArray)
            for _ in 0..<20 {
                if let now = Self.capture(), matches(now) { return }
                Thread.sleep(forTimeInterval: 0.025)
            }
        }

        /// Logic can draw all rows anew after an edit (13.0.1). The view is the same when the same places of a list
        /// of the same length are selected, focused and visible.
        private func changes(to current: Self) -> [String] {
            func place(_ element: AXUIElement, _ view: Self) -> Int? { view.rows.firstIndex { CFEqual($0, element) } }
            func same(_ old: [AXUIElement], _ new: [AXUIElement]) -> Bool {
                if rowSelectionsMatch(old, new) { return true }
                let before = old.map { place($0, self) }, after = new.map { place($0, current) }
                return rows.count == current.rows.count && !before.contains(nil) && before == after
            }
            return [("window", CFEqual(window, current.window)), ("table", CFEqual(table, current.table)),
                    ("focus", same([focus], [current.focus])), ("selection", same(selected, current.selected)),
                    ("visible_rows", same(visible, current.visible))].filter { !$0.1 }.map(\.0)
        }
    }

    /// One write moves a number of the Event List one step towards the written value, not onto it (13.0.1: 100 to 99
    /// for 91). So the same write is repeated while every step comes nearer; the first one that does not ends it, and
    /// the caller's readback says where the value stands. True when the first write was taken.
    static func stepToward(_ wanted: Int64, read: () -> Int64?, write: () -> Bool,
                           pause: () -> Void, stopped: () -> Bool = { false }) -> Bool {
        guard var held = read(), write() else { return false }
        for _ in 0..<127 {
            var now = read()
            for _ in 0..<30 where now == nil || now == held { pause(); now = read() }
            guard let now, now != wanted, abs(now - wanted) < abs(held - wanted), !stopped(), write() else { return true }
            held = now
        }
        return true
    }

    // The AX handles are retained only for CFEqual checks. Each write resolves
    // the numeric control again under the server's mutation claim.
    struct EditCell: @unchecked Sendable {
        let table: AXUIElement
        let row: AXUIElement
        /// Every row of the table when this cell was read.
        let rows: [AXUIElement]
        let index: Int
        let original: NSNumber
        let desired: NSNumber
        fileprivate let control: AXUIElement

        func sameSelection(_ other: Self) -> Bool {
            index == other.index && CFEqual(table, other.table) && CFEqual(row, other.row)
                && original == other.original && desired == other.desired
        }

        func sameEvent(_ other: Self) -> Bool {
            CFEqual(table, other.table) && Self.sameRow(row, among: rows, as: other.row, among: other.rows)
        }

        /// Selecting the region again makes Logic draw every row anew (13.0.1), so no row held before is left. Then the
        /// notes themselves have to prove the event, which `NoteEdit.inverse` does. A row that went while others stayed
        /// was replaced.
        static func sameRow(_ held: AXUIElement, among before: [AXUIElement],
                            as now: AXUIElement, among after: [AXUIElement]) -> Bool {
            CFEqual(held, now) || !before.contains { old in after.contains { CFEqual(old, $0) } }
        }

        func submit() -> Bool {
            EventListReadbackCollector.stepToward(desired.int64Value, read: {
                (AXHelpers.getValue(control) as? NSNumber)?.int64Value
            }, write: {
                AXHelpers.setAttribute(control, kAXValueAttribute, desired)
            }, pause: { Thread.sleep(forTimeInterval: 0.01) }, stopped: { Task.isCancelled })
        }

        func witnessed(_ edit: NoteEdit) -> Bool {
            guard let rows: [AXUIElement] = AXHelpers.getAttribute(table, "AXRows"),
                  rows.indices.contains(index), CFEqual(rows[index], row),
                  case let .success(cells) = AXHelpers.childrenResult(row, runtime: .production),
                  cells.count == 8,
                  case let .success(children) = AXHelpers.childrenResult(cells[edit.pitchEdit ? 5 : 6], runtime: .production),
                  children.count == 1, CFEqual(children[0], control),
                  AXHelpers.getValue(control) as? NSNumber == desired else { return false }
            if edit.pitchEdit { return desired.intValue == Int(edit.change.after.pitch) }
            let description: String? = AXHelpers.getAttribute(control, kAXValueDescriptionAttribute)
            return description == String(edit.change.after.velocity)
        }

        func selectedAfterRead(at index: Int) -> Bool {
            guard let rows: [AXUIElement] = AXHelpers.getAttribute(table, "AXRows"),
                  rows.indices.contains(index), CFEqual(rows[index], row),
                  let selected: [AXUIElement] = AXHelpers.getAttribute(table, kAXSelectedRowsAttribute) else { return false }
            return rowSelectionsMatch(selected, [row])
        }
    }

    static func editCell(read: SelectedRegionEventListReader.PartialRead, target: SelectedMIDIRegion,
                         request: NoteEdit.Request?, inverse: NoteEdit? = nil,
                         restoreValue: NSNumber? = nil) throws -> (NoteEdit, EditCell) {
        let runtime = AXLogicProElements.Runtime.production
        let ax = runtime.ax
        let stale = EventListReadbackCollectorError.contextChanged
        guard read.canonicalNotesComplete, let snapshot = read.canonical?.snapshot,
              let window = AXLogicProElements.mainWindow(runtime: runtime) else { throw stale }
        let tab = try findEventTab(in: window, runtime: ax)
        guard try checkedState(of: tab, runtime: ax) else { throw stale }
        let (pane, table) = try findEventPaneAndTable(for: tab, in: window, runtime: ax)
        let context = try harvestContext(pane: pane, table: table, runtime: ax)
        let rows = context.rows
        guard context.path.utf8.elementsEqual(read.rawRegionPath.utf8),
              context.count == read.rawItemCountText, context.titles == read.liveHeaderTitles,
              rows.count == read.rawRows.count, let visible = visibleRows(of: table, in: rows, runtime: ax)
        else { throw stale }
        let edit: NoteEdit
        if let inverse {
            edit = inverse
        } else {
            guard let request, let selected: [AXUIElement] = AXHelpers.getAttribute(table, kAXSelectedRowsAttribute),
                  selected.count == 1, let i = rows.firstIndex(where: { CFEqual($0, selected[0]) }),
                  read.soleSelectedIndex == i, let planned = NoteEdit(snapshot: snapshot, index: i, request: request) else { throw stale }
            edit = planned
        }
        let index = edit.change.occurrenceIndex
        let column = edit.pitchEdit ? 5 : 6
        let desired = edit.pitchEdit ? edit.change.after.pitch : edit.change.after.velocity
        var fields = AXHelpers.ElementIdentitySet()
        guard rows.indices.contains(index), visible.members.contains(rows[index]),
              SavedEventTiming.canCalibrate(read.rawRows, index: index, after: edit.change.after) else { throw stale }
        var selectedControl: (AXUIElement, NSNumber)?
        for (i, row) in rows.enumerated() where visible.members.contains(row) {
            var field: AXUIElement?
            guard try readRow(row, index: i, headers: context.headers, fields: &fields, runtime: ax,
                              observeControl: { if $0 == column { field = $1 } },
                              unavailableFlag: {}) == read.rawRows[i], let child = field,
                  let raw = AXHelpers.getValue(child, runtime: ax) as? NSNumber,
                  CFGetTypeID(raw) != CFBooleanGetTypeID(), raw.doubleValue.isFinite else { throw stale }
            let value = edit.pitchEdit ? snapshot.notes[i].pitch : snapshot.notes[i].velocity
            // Never extrapolate an encoding contradicted by any row in this observation.
            guard controlValue(from: raw, value: value, to: value, pitch: edit.pitchEdit) != nil else { throw stale }
            if i == index { selectedControl = (child, raw) }
        }
        guard let (control, original) = selectedControl else { throw stale }
        guard let new = restoreValue ?? controlValue(from: original,
                  value: edit.pitchEdit ? snapshot.notes[index].pitch : snapshot.notes[index].velocity,
                  to: desired, pitch: edit.pitchEdit),
              new != original, target.currentForEdit(clean: true), forwardActionPermitted(),
              let currentTab = try? findEventTab(in: window, runtime: ax), CFEqual(tab, currentTab),
              (try? checkedState(of: currentTab, runtime: ax)) == true,
              let renewed = try? findEventPaneAndTable(for: currentTab, in: window, runtime: ax),
              CFEqual(renewed.pane, pane), CFEqual(renewed.table, table),
              let current: [AXUIElement] = AXHelpers.getAttribute(table, "AXRows"),
              rowSelectionsMatch(rows, current),
              case let .success(cells) = AXHelpers.childrenResult(rows[index], runtime: ax),
              cells.indices.contains(column),
              case let .success(children) = AXHelpers.childrenResult(cells[column], runtime: ax),
              children.count == 1, CFEqual(children[0], control),
              AXHelpers.getValue(control) as? NSNumber == original
        else { throw stale }
        if inverse == nil {
            guard let selection: [AXUIElement] = AXHelpers.getAttribute(table, kAXSelectedRowsAttribute),
                  selection.count == 1, CFEqual(selection[0], rows[index]) else { throw stale }
        }
        return (edit, EditCell(table: table, row: rows[index], rows: rows, index: index, original: original,
                               desired: new, control: control))
    }
}
