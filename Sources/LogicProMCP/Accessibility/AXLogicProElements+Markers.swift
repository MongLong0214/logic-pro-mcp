import ApplicationServices
import Foundation


extension AXLogicProElements {
    struct MarkerListBinding {
        let window: AXUIElement
        let projectDocument: String
    }

    /// A complete Marker List reading, retaining the exact AX elements that supplied its order.
    ///
    /// The marker ordinal is meaningful only relative to `rows`: a destructive caller must select
    /// `rows[ordinal]`, not rediscover an independently ordered structural descendant later.
    struct MarkerListInventory {
        let table: AXUIElement
        let rows: [AXUIElement]
        let markers: [MarkerState]
    }

    /// Stable source of an unreadable Marker List inventory result. The delete path reads the
    /// table bound before its write, so `tableLookup` is used by the window-based reader but is
    /// intentionally not reachable from its post-write readback.
    enum MarkerListReadFailureSite: String, Sendable {
        case tableLookup = "table_lookup"
        case axRows = "ax_rows"
        case structuralChildren = "structural_children"
        case cell = "cell"
        case itemCount = "item_count"
        case settleLoop = "settle_loop"
    }

    /// Whether a marker-list failure came from an AX operation or from this reader's own
    /// corroboration guard. A synthetic `cannotComplete` for disagreeing row collections is not
    /// an AX failure and must not be mistaken for a rebuild-transient response.
    enum MarkerListReadFailureOrigin: Sendable, Equatable {
        case axRead
        case corroboration
    }

    /// Preserves both the exact AX status and the stage that consumed it. Corroboration counts are
    /// present only when both independently read row collections were actually available to
    /// compare; they never stand in for a failed AX read.
    struct MarkerListReadFailure: Error, Sendable, Equatable {
        let site: MarkerListReadFailureSite
        let status: AXHelpers.AXStatusError
        let origin: MarkerListReadFailureOrigin
        let axRowsCount: Int?
        let structuralChildrenCount: Int?
        /// The rows, counted from 0, whose cells did not answer because they are scrolled out of the
        /// list window. Empty for every other failure.
        let unreadRows: [Int]

        init(
            site: MarkerListReadFailureSite,
            status: AXHelpers.AXStatusError,
            origin: MarkerListReadFailureOrigin = .axRead,
            axRowsCount: Int? = nil,
            structuralChildrenCount: Int? = nil,
            unreadRows: [Int] = []
        ) {
            self.site = site
            self.status = status
            self.origin = origin
            self.axRowsCount = axRowsCount
            self.structuralChildrenCount = structuralChildrenCount
            self.unreadRows = unreadRows
        }

        /// What a caller can be told about rows that are out of view; empty for other failures.
        var unreadRowExtras: [String: Any] {
            unreadRows.isEmpty ? [:] : ["marker_unread_rows": unreadRows]
        }
    }

    static func markerListBinding(runtime: Runtime = .production) -> MarkerListBinding? {
        guard let app = appRoot(runtime: runtime),
              let mainWindow: AXUIElement = AXHelpers.getAttribute(
                  app,
                  kAXMainWindowAttribute,
                  runtime: runtime.ax
              ),
        let projectDocument: String = AXHelpers.getAttribute(
            mainWindow,
            kAXDocumentAttribute,
            runtime: runtime.ax
        ),
        !projectDocument.isEmpty else { return nil }

        let matches = titleScopedMarkerListWindows(runtime: runtime).filter { window in
            guard let document: String = AXHelpers.getAttribute(
                      window,
                      kAXDocumentAttribute,
                      runtime: runtime.ax
                  ) else { return false }
            return document == projectDocument
        }
        guard matches.count == 1 else { return nil }
        return MarkerListBinding(window: matches[0], projectDocument: projectDocument)
    }

    static func hasUnverifiedMarkerListWindow(runtime: Runtime = .production) -> Bool {
        !titleScopedMarkerListWindows(runtime: runtime).isEmpty
            && markerListBinding(runtime: runtime) == nil
    }

    /// The project's Marker List windows. Its Marker Text window has the same title and is left out.
    private static func titleScopedMarkerListWindows(runtime: Runtime) -> [AXUIElement] {
        windowsTitledMarkerList(runtime: runtime).filter { !isMarkerTextWindow($0, runtime: runtime) }
    }

    /// The Marker Text windows of the project in front.
    static func markerTextWindows(runtime: Runtime = .production) -> [AXUIElement] {
        windowsTitledMarkerList(runtime: runtime).filter { isMarkerTextWindow($0, runtime: runtime) }
    }

    /// Whether a window titled as a Marker List is Navigate > Open Marker Text's. Measured on Logic
    /// 13.0: both are titled "<project> - Marker List"; the text window has a text area, no table and
    /// no menu buttons. A list whose table is not built yet still has its menu buttons.
    static func isMarkerTextWindow(_ window: AXUIElement, runtime: Runtime) -> Bool {
        func has(_ role: String) -> Bool {
            AXHelpers.findDescendant(of: window, role: role, maxDepth: 4, outsideContentTables: true, runtime: runtime.ax) != nil
        }
        return !has(kAXTableRole) && !has(kAXMenuButtonRole) && has(kAXTextAreaRole)
    }

    private static func windowsTitledMarkerList(
        runtime: Runtime
    ) -> [AXUIElement] {
        guard let app = appRoot(runtime: runtime) else { return [] }
        let windows: [AXUIElement] = AXHelpers.getAttribute(
            app, kAXWindowsAttribute, runtime: runtime.ax
        ) ?? []
        guard let mainWindow: AXUIElement = AXHelpers.getAttribute(
            app,
            kAXMainWindowAttribute,
            runtime: runtime.ax
        ),
        let mainTitle = AXHelpers.getTitle(mainWindow, runtime: runtime.ax),
        let activeProject = markerProjectName(from: mainTitle) else { return [] }
        return windows.filter { window in
            guard let title = AXHelpers.getTitle(window, runtime: runtime.ax),
                  let suffix = AXLocalePolicy.markerListWindowSuffixes.first(where: {
                      title.hasSuffix($0)
                  }) else { return false }
            return title.dropLast(suffix.count)
                .trimmingCharacters(in: .whitespacesAndNewlines) == activeProject
        }
    }

    // MARK: - Markers

    /// Defensive upper bound on AX marker enumeration. Logic projects in the
    /// wild rarely exceed a few dozen markers; this cap keeps the AX traversal
    /// cost predictable even for pathological 10k-marker compositions.
    private static let markerLimit = 512

    /// Enumerate user markers from the project. Strategy order reflects
    /// Logic AX surface drift across major versions:
    ///
    /// **v3.1.9 (Issue #8) — Logic 12.2+ primary**: scrape the dedicated
    /// **Marker List** window's `AXTable`. Logic 12.2 removed user markers
    /// from the main arrange window's AX subtree entirely (the `AXRuler`
    /// strategy that v3.1.8 introduced returns empty on 12.2 because there
    /// are zero `AXRuler` elements in the arrange window). The dedicated
    /// Marker List window — opened via `탐색 → 마커 목록 열기` /
    /// `Navigate → Open Marker List` — exposes markers as
    /// `AXRow → AXCell` rows with name in cell column 2 and position in
    /// cell column 1.
    ///
    /// The `AXRuler` fallback for Logic 11.x and the `AXGroup` keyword scan below it were REMOVED
    /// on 2026-09-16. Both were dead on every Logic this repository can read: Apple took markers
    /// out of the arrange-window AX subtree in 12.2, which is the paragraph above, so the arrange
    /// area has no marker ruler and the keyword scan had nothing to find either. They could not be
    /// tested, could not be cited, and could not be widened past the two languages the keyword bag
    /// carried -- and a path that returns nothing is worse than no path, because its empty answer
    /// is indistinguishable from "this project has no markers". Removed in #907.
    ///
    /// #908 asked whether Logic 11 is supported at all. Decided 2026-09-18: it is NOT. The answer
    /// was already in the code and nobody had connected it -- `LogicProSupport
    /// .minimumSupportedLogicVersion` is `12.0.1` and the `logic.version_support` doctor check
    /// FAILS below it, so a Logic 11 install has been refused at setup this whole time while this
    /// comment called the question open. Nothing comes back here.
    ///
    /// This legacy passive enumerator reads only a Marker List that is already
    /// open. Callers that need first-class markers without one use the bounded
    /// `nav.capture_markers` path, which owns automatic open/read/restore.
    static func enumerateMarkers(
        in arrangementArea: AXUIElement,
        runtime: Runtime = .production
    ) -> [MarkerState] {
        // Strategy 1 — Logic 12.2+: scrape the Marker List window's AXTable.
        if let listWindow = findMarkerListWindow(runtime: runtime) {
            switch enumerateMarkersFromListWindow(listWindow, runtime: runtime.ax) {
            case .success(let listMarkers):
                return listMarkers
            case .failure:
                // An open Marker List is authoritative. Its failed read cannot be replaced with
                // stale marker-ruler data and then presented as an independent marker answer.
                // This list-returning legacy API cannot surface the AX error itself; callers that
                // need that distinction use enumerateMarkersFromListWindow directly.
                return []
            }
        }

        // No arrange-window fallback. See the note above the doc comment: Logic 12.2 removed
        // markers from that subtree, so anything looking there answers empty on every build this
        // repository pins -- and an empty answer here reads as "no markers", not as "not found".
        return []
    }

    /// Locate the open Marker List window (Logic 12.2+ surface). Title
    /// suffix matches:
    ///   - `*- 마커 목록` (Korean localisation)
    ///   - `*- Marker List` (English)
    ///
    /// Returns nil if no such window is open. Window enumeration uses the
    /// `kAXWindowsAttribute` array on the application root; test doubles
    /// that don't implement that attribute correctly fall through to nil.
    /// Matches by suffix because the window title is
    /// `"<project name> - <localized 'Marker List'>"`; the localized suffix
    /// table lives in `AXLocalePolicy.markerListWindowSuffixes` (round-1 #7).
    static func findMarkerListWindow(runtime: Runtime = .production) -> AXUIElement? {
        markerListBinding(runtime: runtime)?.window
    }

    private static func markerProjectName(from windowTitle: String) -> String? {
        if let suffix = AXLocalePolicy.markerListWindowSuffixes.first(where: {
            windowTitle.hasSuffix($0)
        }) {
            let project = windowTitle.dropLast(suffix.count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return project.isEmpty ? nil : project
        }
        guard let separator = windowTitle.range(of: " - ", options: .backwards) else {
            return nil
        }
        let project = windowTitle[..<separator.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return project.isEmpty ? nil : project
    }

    /// Read `MarkerState[]` from the Marker List window's `AXTable`.
    ///
    /// Observed structure on Logic Pro 12.2 (verified 2026-05-07 against
    /// `무제 15.logicx` with 3 user markers):
    /// ```
    /// AXTable
    ///   AXRow
    ///     AXCell  (Lock column — empty)
    ///     AXCell ─ AXGroup(desc="1 1 1 1 ")  ← position, space-separated B B D T
    ///     AXCell ─ AXCell(desc="마커 1")     ← marker name
    ///     AXCell ─ AXGroup(desc="∞")          ← length, ∞ for trailing marker
    /// ```
    /// We extract name from cell index 2's first child description, position
    /// from cell index 1's first child description (parsed via
    /// `parseMarkerListPosition` to the canonical `"bar.beat.div.tick"` form).
    static func enumerateMarkersFromListWindow(
        _ window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<[MarkerState], AXHelpers.AXStatusError> {
        switch markerListInventoryFromListWindow(window, runtime: runtime) {
        case .success(let inventory):
            return .success(inventory.markers)
        case .failure(let error):
            return .failure(error)
        }
    }

    /// Resolves the Marker List table once and retains the rows whose order defines marker IDs.
    static func markerListInventoryFromListWindow(
        _ window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<MarkerListInventory, AXHelpers.AXStatusError> {
        switch settledMarkerListInventory(from: window, runtime: runtime) {
        case .success(let inventory):
            return .success(inventory)
        case .failure(let failure):
            return .failure(failure.status)
        }
    }

    /// How often, and how many times, a Marker List read that did not complete is repeated.
    static let markerListReadAttempts = 10
    static let markerListReadIntervalMicros: UInt32 = 50_000

    /// The rows of an open Marker List, re-read while Logic is still building the table.
    ///
    /// The table can be readable at one instant and not at the next: measured 2026-12-22 on Logic
    /// 13.0, a read right after a completed one failed in 1 of 8 openings. Each attempt starts from
    /// the window again and stands or falls whole, so nothing is pieced together from two readings.
    /// A read changes nothing in Logic, so repeating it is safe; when the attempts run out the last
    /// failure is returned with the element it came from.
    static func settledMarkerListInventory(
        from window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<MarkerListInventory, MarkerListReadFailure> {
        var attempt = 1
        while true {
            switch markerListInventoryFromListWindowWithReadFailure(window, runtime: runtime) {
            case .success(let inventory):
                return .success(inventory)
            case .failure(let failure):
                Log.info("marker_list_read attempt=\(attempt) site=\(failure.site.rawValue) "
                    + "status=\(failure.status.diagnosticLabel) origin=\(failure.origin)", subsystem: "ax")
                guard attempt < markerListReadAttempts else { return .failure(failure) }
                attempt += 1
                usleep(markerListReadIntervalMicros)
            }
        }
    }

    /// The Marker List bound to the project in front. A list that is on screen but not bound yet
    /// (its project or the main window did not read at that instant) is looked for again, within the
    /// same bound; with no list on screen the answer is immediate.
    static func settledMarkerListWindow(runtime: Runtime = .production) -> AXUIElement? {
        for attempt in 1...markerListReadAttempts {
            if let window = findMarkerListWindow(runtime: runtime) { return window }
            guard attempt < markerListReadAttempts, markerListIsOnScreen(runtime: runtime) else { return nil }
            Log.info("marker_list_read attempt=\(attempt) site=window_binding", subsystem: "ax")
            usleep(markerListReadIntervalMicros)
        }
        return nil
    }

    private static func markerListIsOnScreen(runtime: Runtime) -> Bool {
        guard let app = appRoot(runtime: runtime) else { return false }
        let windows: [AXUIElement] = AXHelpers.getAttribute(app, kAXWindowsAttribute, runtime: runtime.ax) ?? []
        return windows.contains { window in
            guard let title = AXHelpers.getTitle(window, runtime: runtime.ax) else { return false }
            return AXLocalePolicy.markerListWindowSuffixes.contains { title.hasSuffix($0) }
                && !isMarkerTextWindow(window, runtime: runtime)
        }
    }

    /// Window-based inventory variant that retains a table-discovery failure. The destructive
    /// delete flow uses the already-bound-table variant below after its write, but keeping this
    /// source explicit prevents the diagnostic vocabulary from silently conflating discovery
    /// with row enumeration elsewhere.
    static func markerListInventoryFromListWindowWithReadFailure(
        _ window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<MarkerListInventory, MarkerListReadFailure> {
        let table: AXUIElement
        switch markerListTable(in: window, runtime: runtime) {
        case .success(let foundTable?):
            table = foundTable
        case .success(nil):
            // An open Marker List without its table is not an empty Marker List. The caller
            // asked to enumerate the table's rows; with no table exposed it cannot establish that
            // every row was read (and a destructive caller must treat the readback as unavailable).
            return .failure(MarkerListReadFailure(
                site: .tableLookup,
                status: AXHelpers.AXStatusError(raw: AXError.noValue.rawValue)
            ))
        case .failure(let error):
            return .failure(MarkerListReadFailure(site: .tableLookup, status: error))
        }

        // The witness must be read from the window the CALLER bound, not from whatever the table's
        // `AXWindow` answers. Resolving it again would make an empty list depend on an attribute
        // this path never needed, and a mis-bound `AXWindow` pointing at some other window whose
        // own count reads zero is the one wrong-window direction that is not safe.
        return markerListInventoryWithReadFailure(from: table, ownerWindow: window, runtime: runtime)
    }

    /// Re-reads the exact table element a caller already bound, without resolving another table
    /// from the window. This is the only valid post-write marker read for a destructive caller.
    static func enumerateMarkersFromListTable(
        _ table: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<[MarkerState], AXHelpers.AXStatusError> {
        switch markerListInventory(from: table, runtime: runtime) {
        case .success(let inventory):
            return .success(inventory.markers)
        case .failure(let error):
            return .failure(error)
        }
    }

    /// As `enumerateMarkersFromListTable`, but retains the exact post-write read site for the
    /// destructive marker-delete receipt. The table is supplied by the pre-write inventory, so
    /// this method never re-discovers a table from the window.
    static func enumerateMarkersFromListTableWithReadFailure(
        _ table: AXUIElement,
        ownerWindow: AXUIElement? = nil,
        runtime: AXHelpers.Runtime
    ) -> Result<[MarkerState], MarkerListReadFailure> {
        switch markerListInventoryWithReadFailure(
            from: table, ownerWindow: ownerWindow, runtime: runtime
        ) {
        case .success(let inventory):
            return .success(inventory.markers)
        case .failure(let failure):
            return .failure(failure)
        }
    }

    private static func markerListInventory(
        from table: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<MarkerListInventory, AXHelpers.AXStatusError> {
        switch markerListInventoryWithReadFailure(from: table, runtime: runtime) {
        case .success(let inventory):
            return .success(inventory)
        case .failure(let failure):
            return .failure(failure.status)
        }
    }

    /// Mirrors the inventory reader's existing read/guard flow exactly, retaining where its
    /// existing `AXStatusError` arose instead of flattening it before the delete receipt can
    /// expose the result.
    /// `ownerWindow` is the Marker List window a caller already resolved. It is nil only on the
    /// post-write table-only path, which deliberately holds no window; there the owner is recovered
    /// from the table's own `AXWindow`.
    private static func markerListInventoryWithReadFailure(
        from table: AXUIElement,
        ownerWindow: AXUIElement? = nil,
        runtime: AXHelpers.Runtime
    ) -> Result<MarkerListInventory, MarkerListReadFailure> {
        enum RowSource {
            case axRows
            case structuralChildren

            var failureSite: MarkerListReadFailureSite {
                switch self {
                case .axRows: return .axRows
                case .structuralChildren: return .structuralChildren
                }
            }
        }

        let rows: [AXUIElement]
        let rowSource: RowSource
        switch AXHelpers.getAttributeResult(table, "AXRows", runtime: runtime) as Result<[AXUIElement]?, AXHelpers.AXStatusError> {
        case .success(let observedRows?):
            // `AXRows` is never evidence that it is the complete row list. Logic can answer
            // success while the table rebuild still leaves rows in its structural children, both
            // as an empty array and as a truncated non-empty array. Treat a disagreement as an
            // unreadable list, not as a survivor set. The direct-child order is deliberately not
            // compared: AXRows defines marker indices, while the structural traversal can reorder
            // otherwise identical row elements.
            switch markerListStructuralRows(from: table, ownerWindow: ownerWindow, runtime: runtime) {
            case .success(let structuralRows):
                guard sameElementMultiset(observedRows, structuralRows) else {
                    return .failure(MarkerListReadFailure(
                        site: .structuralChildren,
                        status: AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue),
                        origin: .corroboration,
                        axRowsCount: observedRows.count,
                        structuralChildrenCount: structuralRows.count
                    ))
                }
                rows = observedRows
                rowSource = .axRows
            case .failure(let failure):
                return .failure(failure)
            }
        case .failure(let error) where error.isDefinitiveAbsence:
            // `AXRows` unavailable is an answer about that attribute, not evidence that a
            // role-filtered structural `[]` is a complete Marker List. Use the same structural
            // reader as the AXRows-corrobation path: present children that temporarily cease to
            // report AXRow make this poll unreadable rather than a false empty survivor set.
            switch markerListStructuralRows(from: table, ownerWindow: ownerWindow, runtime: runtime) {
            case .success(let structuralRows):
                rows = structuralRows
                rowSource = .structuralChildren
            case .failure(let failure):
                return .failure(failure)
            }
        case .success(nil):
            // A successful nil carries the same attribute-absence answer as a definitive
            // AXRows failure, so it must take the same guarded structural route.
            switch markerListStructuralRows(from: table, ownerWindow: ownerWindow, runtime: runtime) {
            case .success(let structuralRows):
                rows = structuralRows
                rowSource = .structuralChildren
            case .failure(let failure):
                return .failure(failure)
            }
        case .failure(let error):
            return .failure(MarkerListReadFailure(site: .axRows, status: error))
        }

        // The cap prevents unbounded AX work, but it must not turn a partial traversal into a
        // complete marker list. A caller that needs a complete list has to receive an unavailable
        // result rather than an apparently valid prefix.
        guard rows.count <= markerLimit else {
            return .failure(MarkerListReadFailure(
                site: rowSource.failureSite,
                status: AXHelpers.AXStatusError(raw: AXError.noValue.rawValue)
            ))
        }

        var markers: [Int: MarkerState] = [:]
        var unread: MarkerListReadFailure?
        for (index, row) in rows.enumerated() {
            switch markerListRow(row, at: index, runtime: runtime) {
            case .success(let marker):
                markers[index] = marker
            case .failure(let failure):
                // Logic keeps the cells of the rows in view only. A row in view that does not answer
                // means the table is being rebuilt, and this reading ends here.
                guard let visible = visibleMarkerRows(of: table, runtime: runtime),
                      !visible.contains(where: { CFEqual($0, row) }) else { return .failure(failure) }
                unread = unread ?? failure
            }
        }
        if let unread, let failure = scrollForUnreadRows(
            of: table, rows: rows, markers: &markers, failure: unread, runtime: runtime
        ) { return .failure(failure) }
        return .success(MarkerListInventory(
            table: table, rows: rows, markers: rows.indices.compactMap { markers[$0] }))
    }

    /// Whether a reading may scroll the Marker List to reach the rows out of view. The poller turns it
    /// off: a background refresh must not move a list somebody is looking at.
    @TaskLocal static var markerListMayScroll = true

    private static func visibleMarkerRows(
        of table: AXUIElement, runtime: AXHelpers.Runtime
    ) -> [AXUIElement]? {
        let rows: [AXUIElement]? = AXHelpers.getAttribute(table, "AXVisibleRows", runtime: runtime)
        return rows?.isEmpty == false ? rows : nil
    }

    /// Reads the rows missing from `markers` by scrolling them into view, and puts the list back where
    /// it was. Nil when every row was read; otherwise the failure with the rows still missing.
    ///
    /// Measured on Logic 13.0 with 26 markers and Finder in front: every row in AXVisibleRows answers,
    /// a row outside it may answer -25200, and after the scroll bar's value is set the cells answer
    /// within 45 ms. AXScrollToVisible is refused there (-25206 on the row).
    ///
    /// The windows are one list only if nothing changed in between: the rows must be the same elements
    /// in the same order at the end, and a row seen in two windows must read the same in both.
    private static func scrollForUnreadRows(
        of table: AXUIElement,
        rows: [AXUIElement],
        markers: inout [Int: MarkerState],
        failure: MarkerListReadFailure,
        runtime: AXHelpers.Runtime
    ) -> MarkerListReadFailure? {
        let changed = MarkerListReadFailure(
            site: .axRows, status: AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue), origin: .corroboration)
        func stillUnread(_ markers: [Int: MarkerState]) -> MarkerListReadFailure {
            MarkerListReadFailure(site: failure.site, status: failure.status, origin: failure.origin,
                                  unreadRows: rows.indices.filter { markers[$0] == nil })
        }
        guard markerListMayScroll,
              let area: AXUIElement = AXHelpers.getAttribute(table, kAXParentAttribute, runtime: runtime),
              let bar = AXHelpers.getChildren(area, runtime: runtime).first(where: {
                  AXHelpers.getRole($0, runtime: runtime) == (kAXScrollBarRole as String)
                      && (AXHelpers.getAttribute($0, kAXOrientationAttribute, runtime: runtime) as String?)
                          == (kAXVerticalOrientationValue as String)
              }),
              let original: NSNumber = AXHelpers.getAttribute(bar, kAXValueAttribute, runtime: runtime)
        else { return stillUnread(markers) }
        defer {
            if !AXHelpers.setAttribute(bar, kAXValueAttribute, original, runtime: runtime) {
                Log.info("marker_list_read scroll position not restored", subsystem: "ax")
            }
        }

        while let next = rows.indices.first(where: { markers[$0] == nil }) {
            guard let inView = visibleMarkerRows(of: table, runtime: runtime)?.count else { return stillUnread(markers) }
            // The bar runs from 0, the first row on top, to 1, the last row at the bottom. The row before
            // the wanted one goes on top, so the wanted one is not the partly covered one.
            let hidden = max(1, rows.count - inView)
            let value = min(1, Double(max(0, next - 1)) / Double(hidden))
            guard AXHelpers.setAttribute(bar, kAXValueAttribute, NSNumber(value: value), runtime: runtime) else {
                return stillUnread(markers)
            }
            for _ in 1...markerListReadAttempts where markers[next] == nil {
                usleep(markerListReadIntervalMicros)
                for row in visibleMarkerRows(of: table, runtime: runtime) ?? [] {
                    guard let index = rows.firstIndex(where: { CFEqual($0, row) }) else { return changed }
                    guard case .success(let marker) = markerListRow(row, at: index, runtime: runtime) else { continue }
                    if let known = markers[index],
                       known.name != marker.name || known.position != marker.position { return changed }
                    markers[index] = marker
                }
            }
            if markers[next] == nil { return stillUnread(markers) }
        }

        let now: [AXUIElement] = AXHelpers.getAttribute(table, "AXRows", runtime: runtime) ?? []
        guard now.count == rows.count, zip(now, rows).allSatisfy({ CFEqual($0, $1) }) else { return changed }
        return nil
    }

    private static func markerListRow(
        _ row: AXUIElement, at index: Int, runtime: AXHelpers.Runtime
    ) -> Result<MarkerState, MarkerListReadFailure> {
        let cells: [AXUIElement]
        switch directChildren(
            of: row, withRole: kAXCellRole as String,
            absenceIsEmpty: true, runtime: runtime
        ) {
        case .success(let children):
            cells = children
        case .failure(let error):
            return .failure(MarkerListReadFailure(site: .cell, status: error))
        }
        // Need at least 3 cells: [Lock, Position, Name, ...].
        // A present row whose required cells are absent is an incomplete row read, not proof
        // that the row does not represent a marker.
        guard cells.count >= 3 else {
            return .failure(MarkerListReadFailure(
                site: .cell,
                status: AXHelpers.AXStatusError(raw: AXError.noValue.rawValue)
            ))
        }
        let positionRaw: String
        switch firstChildDescription(of: cells[1], runtime: runtime) {
        case .success(let value?):
            positionRaw = value
        case .success(nil):
            return .failure(MarkerListReadFailure(
                site: .cell,
                status: AXHelpers.AXStatusError(raw: AXError.noValue.rawValue)
            ))
        case .failure(let error):
            return .failure(MarkerListReadFailure(site: .cell, status: error))
        }
        let nameRaw: String
        switch firstChildDescription(of: cells[2], runtime: runtime) {
        case .success(let value?):
            nameRaw = value
        case .success(nil):
            return .failure(MarkerListReadFailure(
                site: .cell,
                status: AXHelpers.AXStatusError(raw: AXError.noValue.rawValue)
            ))
        case .failure(let error):
            return .failure(MarkerListReadFailure(site: .cell, status: error))
        }
        let name = nameRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            return .failure(MarkerListReadFailure(
                site: .cell,
                status: AXHelpers.AXStatusError(raw: AXError.noValue.rawValue)
            ))
        }
        let parsed = parseMarkerListPosition(positionRaw)
        return .success(.fromParsed(parsed, ordinal: index, name: name))
    }

    /// The table's direct structure corroborates an `AXRows` answer. A non-empty child list
    /// whose children no longer identify as rows is not evidence of an empty Marker List: the
    /// table is rebuilding and no complete row list is observable yet.
    ///
    /// That rule stands, but "the child list is empty" cannot be the escape hatch for a genuinely
    /// empty list. Measured on Logic 12.3, the Marker List table ALWAYS vends four `AXColumn`
    /// children plus one `AXGroup`, whatever the row count — so on the live tree the child list is
    /// never empty and the old `children.isEmpty || !rows.isEmpty` guard reduced to *an empty row
    /// set is always unreadable*. In a project with no markers that refused every marker
    /// operation, including `create_marker`, which is the only way to obtain the first one. The
    /// suite missed it because its empty fixture gave the table zero children, a shape Logic does
    /// not present.
    ///
    /// The honest discriminator is Logic's own "Number of Items" rendering, which is not a
    /// projection of this table: an empty row set is published only when that independent witness
    /// parses to zero. A witness that reports a non-zero count, or that will not answer, keeps the
    /// read unreadable — so a rebuilding table still cannot be mistaken for an empty marker list.
    static func markerListStructuralRows(
        from table: AXUIElement,
        ownerWindow: AXUIElement?,
        runtime: AXHelpers.Runtime
    ) -> Result<[AXUIElement], MarkerListReadFailure> {
        let children: [AXUIElement]
        switch AXHelpers.childrenResult(table, runtime: runtime) {
        case .success(let observedChildren):
            children = observedChildren
        case .failure(let error):
            return .failure(MarkerListReadFailure(site: .structuralChildren, status: error))
        }
        var rows: [AXUIElement] = []
        for child in children {
            switch AXHelpers.getAttributeResult(
                child, kAXRoleAttribute as String, runtime: runtime
            ) as Result<String?, AXHelpers.AXStatusError> {
            case .success(let role):
                if role == (kAXRowRole as String) { rows.append(child) }
            case .failure(let error):
                return .failure(MarkerListReadFailure(site: .structuralChildren, status: error))
            }
        }
        guard rows.isEmpty else { return .success(rows) }
        // Every empty row set goes through the witness, including a table that vends NO children at
        // all. That case used to be published as an empty list with no corroboration, on the
        // reasoning that a childless table is obviously empty — but "the table answered with
        // nothing" is exactly the answer a rebuild gives, and it is the original unguarded path
        // that once certified the delete of a marker that was still present. Logic's live table
        // always carries its columns, so this branch is not a shape the application presents; the
        // only thing keeping it separate was a test fixture that built it.
        switch markerListZeroItemsWitness(forTableOf: table, ownerWindow: ownerWindow, runtime: runtime) {
        case .zero:
            return .success([])
        case .nonZero:
            // The corroboration counts on `MarkerListReadFailure` describe the two ROW collections
            // this reader compares; the witness count is a third, differently-sourced number and
            // must not be published in a field that names row collections.
            return .failure(MarkerListReadFailure(
                site: .itemCount,
                status: AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue),
                origin: .corroboration
            ))
        case .unreadable(let error):
            return .failure(MarkerListReadFailure(site: .itemCount, status: error))
        }
    }

    /// What Logic's own Number of Items text says about a Marker List that exposed no rows.
    enum MarkerListZeroItemsWitness: Equatable {
        case zero
        case nonZero(Int)
        case unreadable(AXHelpers.AXStatusError)
    }

    /// Reads the Number of Items witness for the window that owns `table`.
    ///
    /// The window is resolved through the table's own `AXWindow` attribute (present on the live
    /// element, measured 2026-08-17) so the post-write reader — which is deliberately handed the
    /// already-bound table and must never re-discover one from a window — can corroborate an
    /// empty survivor set without gaining a second table-discovery path.
    ///
    /// Anything short of a parsed count is `unreadable`. A missing, ambiguous, or unparseable
    /// witness is not a zero.
    static func markerListZeroItemsWitness(
        forTableOf table: AXUIElement,
        ownerWindow: AXUIElement? = nil,
        runtime: AXHelpers.Runtime
    ) -> MarkerListZeroItemsWitness {
        let window: AXUIElement
        if let ownerWindow {
            window = ownerWindow
        } else {
            switch AXHelpers.getAttributeResult(
                table, kAXWindowAttribute as String, runtime: runtime
            ) as Result<AXUIElement?, AXHelpers.AXStatusError> {
            case .success(let owner?):
                window = owner
            case .success(nil):
                return .unreadable(AXHelpers.AXStatusError(raw: AXError.noValue.rawValue))
            case .failure(let error):
                return .unreadable(error)
            }
        }
        switch markerListNumberOfItemsNodes(in: window, runtime: runtime) {
        case .failure(let error):
            return .unreadable(error)
        case .success(let nodes) where nodes.count != 1:
            // Zero matches is a missing witness and more than one is an ambiguous witness; neither
            // establishes a count, so both leave the empty row set uncorroborated.
            return .unreadable(AXHelpers.AXStatusError(raw: AXError.noValue.rawValue))
        case .success(let nodes):
            switch AXHelpers.getAttributeResult(
                nodes[0], kAXValueAttribute as String, runtime: runtime
            ) as Result<AnyObject?, AXHelpers.AXStatusError> {
            case .failure(let error):
                return .unreadable(error)
            case .success(let value):
                let raw: String
                if let string = value as? String {
                    raw = string
                } else if let number = value as? NSNumber {
                    raw = number.stringValue
                } else {
                    return .unreadable(AXHelpers.AXStatusError(raw: AXError.noValue.rawValue))
                }
                guard let parsed = parseMarkerListItemCount(raw) else {
                    return .unreadable(AXHelpers.AXStatusError(raw: AXError.noValue.rawValue))
                }
                return parsed == 0 ? .zero : .nonZero(parsed)
            }
        }
    }

    /// Walks the already-bound Marker List window for AXStaticText nodes matching
    /// `AXLocalePolicy.markerListNumberOfItemsLabel`, by AXDescription OR AXHelp — the same
    /// two-attribute precedent `EventListReadbackCollector.readStaticText(help:)` uses for its
    /// own "Number of Items" node. The table, button, and menu-button subtrees are skipped:
    /// none of them can contain this witness (it sits under an AXGroup), and descending into
    /// AXRows/AXChildren or the Edit control's own menu-negotiation subtree would couple this
    /// witness to failure modes it exists to outvote, or to the unrelated menu route's own
    /// read/retry discipline.
    ///
    /// Uniqueness can only be trusted when the entire searched subtree answered. A node that
    /// will not answer might have been hiding a second "Number of Items" node — one whose
    /// parent alone refuses to vend AXChildren, for instance — so finding exactly one match
    /// elsewhere does NOT prove that match is unique. Any unreadable node anywhere in the
    /// SEARCHED subtree therefore makes the whole search unreadable, regardless of how many
    /// matches were already collected; only a walk that saw every candidate in scope can call
    /// a single match unique.
    static func markerListNumberOfItemsNodes(
        in window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<[AXUIElement], AXHelpers.AXStatusError> {
        var matches: [AXUIElement] = []
        var parents = [window]
        var unreadable: AXHelpers.AXStatusError?
        for _ in 0..<12 {
            var next: [AXUIElement] = []
            for parent in parents {
                let children: [AXUIElement]
                switch AXHelpers.childrenResult(parent, runtime: runtime) {
                case .success(let observedChildren):
                    children = observedChildren
                case .failure(let error) where error.isDefinitiveAbsence:
                    children = []
                case .failure(let error):
                    unreadable = unreadable ?? error
                    children = []
                }
                for child in children {
                    var childRole: String?
                    switch AXHelpers.getAttributeResult(
                        child, kAXRoleAttribute as String, runtime: runtime
                    ) as Result<String?, AXHelpers.AXStatusError> {
                    case .success(let role):
                        childRole = role
                        if role == (kAXStaticTextRole as String) {
                            var matched = false
                            switch AXHelpers.getAttributeResult(
                                child, kAXDescriptionAttribute as String, runtime: runtime
                            ) as Result<String?, AXHelpers.AXStatusError> {
                            case .success(let description):
                                matched = AXLocalePolicy.markerListNumberOfItemsLabel.matches(
                                    description, mode: .exactStrict
                                )
                            case .failure(let error) where error.isDefinitiveAbsence:
                                break
                            case .failure(let error):
                                unreadable = unreadable ?? error
                            }
                            if !matched {
                                switch AXHelpers.getAttributeResult(
                                    child, kAXHelpAttribute as String, runtime: runtime
                                ) as Result<String?, AXHelpers.AXStatusError> {
                                case .success(let help):
                                    matched = AXLocalePolicy.markerListNumberOfItemsLabel.matches(
                                        help, mode: .exactStrict
                                    )
                                case .failure(let error) where error.isDefinitiveAbsence:
                                    break
                                case .failure(let error):
                                    unreadable = unreadable ?? error
                                }
                            }
                            if matched {
                                matches.append(child)
                            }
                        }
                    case .failure(let error) where error.isDefinitiveAbsence:
                        break
                    case .failure(let error):
                        unreadable = unreadable ?? error
                    }
                    // The independent count is not inside the Marker Table, and not inside a
                    // button or menu button — Logic's own "Number of Items" text sits under an
                    // AXGroup, never under a control. Do not descend into a projection we
                    // already know can omit rows, or into the Edit control's OWN subtree: that
                    // subtree's read health is coupled to the unrelated menu-route negotiation
                    // (`AXShowMenu`/`AXCancel` observation), which has its own retry discipline
                    // and must not be able to poison this witness by proxy.
                    if childRole != (kAXTableRole as String),
                       childRole != (kAXMenuButtonRole as String),
                       childRole != (kAXButtonRole as String) {
                        next.append(child)
                    }
                }
            }
            parents = next
        }
        // An unreadable node anywhere in this walk means uniqueness was never established,
        // even when exactly one match was found: the part of the tree that would not answer
        // could have been hiding a second candidate. Check this BEFORE looking at `matches`.
        if let unreadable {
            return .failure(unreadable)
        }
        return .success(matches)
    }

    /// Defensive parse of Logic's Number of Items value, following the same leading-token rule
    /// as the Event List reader's `parseCount`: the value must OPEN with an ASCII digit run,
    /// immediately followed by end-of-string or whitespace, with no further digits anywhere
    /// after. `runs.count == 1` alone is not that rule — it accepts a single digit run
    /// ANYWHERE in the string, so a value like `"Marker 2"` (a decoy or a differently-labelled
    /// sibling) parses as `2` even though its single ASCII run is not the item count. That
    /// manufactured number can look exactly like a genuine drop while the selection merely
    /// moved. A failed parse is never published as zero.
    static func parseMarkerListItemCount(_ text: String) -> Int? {
        #if DEBUG
        LanguageTrace.parses("markerListItemCount", text)
        #endif
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, first.isASCII, first.isNumber else { return nil }
        let leadingDigits = trimmed.prefix { $0.isASCII && $0.isNumber }
        let rest = trimmed[leadingDigits.endIndex...]
        // English separates the count from its noun with a space (`"15 Markers"`), but Korean and
        // Japanese do not: measured on a live Logic 12.3 on 2026-08-17, the same node renders
        // `2개의 마커` and `0個のマーカー`, where the counter word abuts the digits. Requiring
        // whitespace there made the witness unparseable in both locales, which is not a locale
        // detail — this count is what the delete receipt needs for State A, so `nav.delete_marker`
        // could not certify on a Korean or Japanese Logic at all.
        //
        // The relaxation is narrow on purpose: the character after the digits may be whitespace or
        // NON-ASCII (a CJK counter word). An ASCII letter is still a refusal, so `"1st"` or `"0x1F"`
        // cannot become a count, and the two original rules stand — the value must OPEN with the
        // digit run, so a decoy like `"Marker 2"` never parses, and no digit may appear after it.
        guard rest.isEmpty
                || (rest.first?.isWhitespace ?? false)
                || !(rest.first?.isASCII ?? true) else { return nil }
        guard !rest.contains(where: { $0.isASCII && $0.isNumber }) else { return nil }
        return Int(leadingDigits)
    }

    private static func sameElementMultiset(_ lhs: [AXUIElement], _ rhs: [AXUIElement]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var unmatched = rhs
        for element in lhs {
            guard let index = unmatched.firstIndex(where: { CFEqual($0, element) }) else {
                return false
            }
            unmatched.remove(at: index)
        }
        return unmatched.isEmpty
    }

    /// Finds the first Marker List table without turning a failed `AXChildren` read into an
    /// empty tree. An empty successful traversal means no table was exposed; a failed traversal
    /// remains unreadable for callers deciding whether a destructive write is verified.
    static func markerListTable(
        in window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<AXUIElement?, AXHelpers.AXStatusError> {
        var unreadable: AXHelpers.AXStatusError?
        var parents = [window]
        for _ in 0..<8 {
            var next: [AXUIElement] = []
            for parent in parents {
                let children: [AXUIElement]
                switch AXHelpers.childrenResult(parent, runtime: runtime) {
                case .success(let observedChildren):
                    children = observedChildren
                case .failure(let error) where error.isDefinitiveAbsence:
                    // A node that vends no children is an answer: nothing here, keep walking.
                    children = []
                case .failure(let error):
                    // A sibling group can refuse an AXChildren read while the real table remains
                    // reachable through another sibling. Skip it, remember the gap, and return the
                    // gap only if no table is found anywhere else in the bounded search.
                    unreadable = unreadable ?? error
                    children = []
                }
                for child in children {
                    switch AXHelpers.getAttributeResult(
                        child, kAXRoleAttribute as String, runtime: runtime
                    ) as Result<String?, AXHelpers.AXStatusError> {
                    case .success(let role):
                        if role == (kAXTableRole as String) { return .success(child) }
                    case .failure(let error) where error.isDefinitiveAbsence:
                        break
                    case .failure(let error):
                        // A node that will not answer is not a candidate. Measured on Logic 12.3,
                        // nodes answer -25200 mid-walk while enumeration in the same call succeeds,
                        // so aborting the SEARCH here refused every marker operation intermittently.
                        // Remember it instead, so "no table" stays distinct from "not found and part
                        // of the tree was unreadable".
                        unreadable = unreadable ?? error
                    }
                    next.append(child)
                }
            }
            parents = next
        }
        if let unreadable { return .failure(unreadable) }
        return .success(nil)
    }

    /// Reads direct children with a role match while preserving child-read failures. Role
    /// attributes are part of the structural reading too: treating an unreadable role as a
    /// non-match could manufacture an empty Marker List.
    /// `absenceIsEmpty` decides which QUESTION this read is answering, and the two are not
    /// interchangeable. Asking a cell whether it has child elements that might carry a label, an
    /// absent child list is an answer: the cell simply has none, and the caller falls back to the
    /// cell's own description. Asking a TABLE for its rows, it is not: a container that must hold
    /// the rows and will not vend them has not told us there are none, it has told us it cannot be
    /// seen. Laundering that into `[]` produced a settled empty survivor set and certified State A
    /// for a delete that may never have happened.
    private static func directChildren(
        of element: AXUIElement,
        withRole role: String,
        absenceIsEmpty: Bool,
        runtime: AXHelpers.Runtime
    ) -> Result<[AXUIElement], AXHelpers.AXStatusError> {
        let children: [AXUIElement]
        switch AXHelpers.childrenResult(element, runtime: runtime) {
        case .success(let observedChildren):
            children = observedChildren
        case .failure(let error) where absenceIsEmpty && error.isDefinitiveAbsence:
            children = []
        case .failure(let error):
            return .failure(error)
        }
        var matches: [AXUIElement] = []
        for child in children {
            switch AXHelpers.getAttributeResult(
                child, kAXRoleAttribute as String, runtime: runtime
            ) as Result<String?, AXHelpers.AXStatusError> {
            case .success(let observedRole):
                if observedRole == role { matches.append(child) }
            case .failure(let error):
                return .failure(error)
            }
        }
        return .success(matches)
    }

    /// First non-empty `AXDescription` in `cell`'s direct children, skipping
    /// the localized placeholder ("셀" / "Cell" / "セル" / etc.) that
    /// `AXCell`s carry by default (table in `AXLocalePolicy.markerCellPlaceholders`,
    /// round-1 #7). Falls through to the cell's own description / value if no
    /// child carries a meaningful one.
    private static func firstChildDescription(
        of cell: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<String?, AXHelpers.AXStatusError> {
        let placeholder = AXLocalePolicy.markerCellPlaceholders
        let children: [AXUIElement]
        switch AXHelpers.childrenResult(cell, runtime: runtime) {
        case .success(let observedChildren):
            children = observedChildren
        case .failure(let error) where error.isDefinitiveAbsence:
            children = []
        case .failure(let error):
            return .failure(error)
        }
        for child in children {
            switch AXHelpers.getAttributeResult(
                child, kAXDescriptionAttribute as String, runtime: runtime
            ) as Result<String?, AXHelpers.AXStatusError> {
            case .success(let description):
                if let description, !description.isEmpty, !placeholder.contains(description) {
                    return .success(description)
                }
            case .failure(let error) where error.isDefinitiveAbsence:
                // A child without AXDescription may still carry its label in AXValue.
                break
            case .failure(let error):
                return .failure(error)
            }
            switch AXHelpers.getAttributeResult(
                child, kAXValueAttribute as String, runtime: runtime
            ) as Result<AnyObject?, AXHelpers.AXStatusError> {
            case .success(let value):
                if let value = value as? String, !value.isEmpty {
                    return .success(value)
                }
            case .failure(let error) where error.isDefinitiveAbsence:
                // This child vends neither label attribute; keep looking.
                break
            case .failure(let error):
                return .failure(error)
            }
        }
        switch AXHelpers.getAttributeResult(
            cell, kAXDescriptionAttribute as String, runtime: runtime
        ) as Result<String?, AXHelpers.AXStatusError> {
        case .success(let description):
            if let description, !description.isEmpty, !placeholder.contains(description) {
                return .success(description)
            }
        case .failure(let error) where error.isDefinitiveAbsence:
            // The cell itself may still expose AXValue.
            break
        case .failure(let error):
            return .failure(error)
        }
        switch AXHelpers.getAttributeResult(
            cell, kAXValueAttribute as String, runtime: runtime
        ) as Result<AnyObject?, AXHelpers.AXStatusError> {
        case .success(let value):
            if let value = value as? String, !value.isEmpty {
                return .success(value)
            }
        case .failure(let error) where error.isDefinitiveAbsence:
            return .success(nil)
        case .failure(let error):
            return .failure(error)
        }
        return .success(nil)
    }

    /// Logic Marker List 셀의 위치 문자열을 표준 "bar.beat.div.tick" 형태로 변환한다.
    ///
    /// 관찰된 입력 변형:
    /// - 한글 12.2: `"1 1 1 1"` (공백 구분, whole-bar)
    /// - 영문 12.2: `"146 4 4 240."` (공백 구분 + UI 끝 마침표)
    ///
    /// 정확히 4 컴포넌트, 각 ASCII 정수 1 이상이어야 한다. Logic UI는 항상 4
    /// 컴포넌트를 노출하므로 1-3 컴포넌트는 비-position 셀(예: tempo)일 가능성으로
    /// nil 반환한다. 호출자는 `\(index+1).1.1.1` fallback을 사용한다.
    static func parseMarkerListPosition(_ raw: String) -> String? {
        #if DEBUG
        LanguageTrace.parses("markerListPosition", raw)
        #endif
        // 끝의 마침표/콤마는 Logic UI rendering artifact — 반복 strip.
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = trimmed.last, last == "." || last == "," {
            trimmed.removeLast()
        }
        // 공백/탭만 separator (Logic은 공백만 사용; 점은 끝에서만 의미).
        let parts = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        // 정확히 4 컴포넌트 + ASCII 0-9만 (부호 prefix·Arabic-Indic 거부) + 1-based.
        guard parts.count == 4,
              parts.allSatisfy({ part in
                  part.allSatisfy { $0.isASCII && $0.isNumber }
                      && (Int(part) ?? 0) >= 1
              }) else {
            return nil
        }
        return parts.joined(separator: ".")
    }

    private static func axValueAsName(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> String? {
        guard let v = AXValueExtractors.extractTextValue(element, runtime: runtime),
              !v.isEmpty, !looksLikeBarPosition(v) else { return nil }
        return v
    }

    private static func extractMarkerPosition(
        _ element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> String? {
        let candidates = [
            AXValueExtractors.extractTextValue(element, runtime: runtime),
            AXHelpers.getHelp(element, runtime: runtime),
            AXHelpers.getDescription(element, runtime: runtime),
        ]
        for candidate in candidates {
            guard let raw = candidate, !raw.isEmpty else { continue }
            if looksLikeBarPosition(raw) { return raw }
        }
        return nil
    }

    private static func looksLikeBarPosition(_ s: String) -> Bool {
        let parts = s.split(separator: ".")
        guard parts.count >= 1, parts.count <= 4 else { return false }
        return parts.allSatisfy { $0.allSatisfy(\.isNumber) }
    }

}
