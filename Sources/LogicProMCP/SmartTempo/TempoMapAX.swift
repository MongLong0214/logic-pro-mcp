import ApplicationServices
import Foundation

/// The measured Logic 12.3 Tempo List surface.
///
/// This is intentionally not a general Smart Tempo driver. It opens and reads the existing Tempo
/// List table, and can adjust the tempo of one existing row. The six disabled region-tempo menu
/// items and `Open Smart Tempo Editor` remain UNMEASURED: they require an audio-region selection
/// that was not available during the 2026-09-02 observation, so this type refuses by never
/// resolving or pressing those labels. Creating or deleting tempo events is likewise out of scope.
enum TempoMapAX {
    /// One measured AXRow. `position` and `smpte` preserve the AXDescription supplied by Logic;
    /// `tempo` is parsed directly from the whole Tempo cell group's AXDescription, not rebuilt from
    /// its seven digit sliders.
    struct Event: Codable, Equatable, Sendable {
        let position: String
        let tempo: Double
        let smpte: String
    }

    /// The stable, non-target portion of one Tempo List inventory. SMPTE is deliberately absent:
    /// it is derived from the tempo map and can legitimately change when the selected event's BPM
    /// changes, so treating it as unrelated state would reject the measured write itself.
    struct UnrelatedEventWitness: Equatable, Sendable {
        let index: Int
        let position: String
        let tempo: Double
    }

    /// A stable Tempo List reading. `reportedEventCount` comes from the AXStaticText that
    /// `AXLocalePolicy.tempoListNumberOfItemsLabel` names in every locale Logic ships, while `events` comes from the table's AXRows. Construction is private
    /// to `read`: it requires those two witnesses to agree in each of two consecutive passes.
    /// That corroborates stable agreement at those instants; it does not prove a globally complete
    /// AX table while Logic is still rendering it.
    struct Snapshot: Codable, Equatable, Sendable {
        let reportedEventCount: Int
        let events: [Event]
    }

    enum ReadRefusal: Error, Equatable, Sendable, CustomStringConvertible {
        case unmeasuredLocale(String)
        case tempoListWindowUnavailable
        case tempoListWindowCustodyLost
        case tempoListMenuUnavailable
        case tempoListMenuDisabled
        case axReadFailed(site: String, status: AXHelpers.AXStatusError)
        case tableMissing
        case tableAmbiguous(count: Int)
        case rowsUnavailable
        case reusedEventElement(row: Int)
        case rowShapeMismatch(row: Int, expectedCells: Int, actualCells: Int)
        case cellGroupMissing(row: Int, cell: Int)
        case cellDescriptionMissing(row: Int, cell: Int)
        case invalidPosition(row: Int)
        case invalidTempo(row: Int, description: String)
        case itemCountMissing
        case invalidItemCount(String)
        case incompleteRead(reportedEventCount: Int, observedRowCount: Int)
        case eventContentChanged
        case inventoryUnstable(
            firstReportedEventCount: Int,
            firstObservedRowCount: Int,
            secondReportedEventCount: Int,
            secondObservedRowCount: Int
        )

        var description: String {
            switch self {
            case let .unmeasuredLocale(locale):
                return "Tempo List is unmeasured for Logic UI locale '\(locale)'; only en-US and ko-KR are allowed."
            case .tempoListWindowUnavailable:
                return "Tempo List window is unavailable."
            case .tempoListWindowCustodyLost:
                return "The chosen Tempo List window, table or project changed."
            case .tempoListMenuUnavailable:
                return "Edit > Tempo > Show Tempo List is unavailable."
            case .tempoListMenuDisabled:
                return "Edit > Tempo > Show Tempo List is disabled."
            case let .axReadFailed(site, status):
                let name = status.symbolicName ?? "AX status"
                return "Tempo List AX read at \(site) failed with \(name) (\(status.diagnosticLabel))."
            case .tableMissing:
                return "Tempo List table is unavailable."
            case let .tableAmbiguous(count):
                return "Tempo List table is ambiguous (\(count) candidates)."
            case .rowsUnavailable:
                return "Tempo List AXRows is unavailable."
            case let .reusedEventElement(row):
                return "Tempo List row \(row) reuses a row, field group or BPM slider."
            case let .rowShapeMismatch(row, expectedCells, actualCells):
                return "Tempo List row \(row) has \(actualCells) cells; expected \(expectedCells)."
            case let .cellGroupMissing(row, cell):
                return "Tempo List row \(row), cell \(cell) does not expose its AXGroup."
            case let .cellDescriptionMissing(row, cell):
                return "Tempo List row \(row), cell \(cell) has no AXGroup description."
            case let .invalidPosition(row):
                return "Tempo List row \(row) lacks a four-field musical position for editing."
            case let .invalidTempo(row, description):
                return "Tempo List row \(row) has an invalid tempo description '\(description)'."
            case .itemCountMissing:
                // The message named two of the ten languages the reader actually searches for.
                // It now names the policy that carries all ten, so the diagnostic cannot drift
                // from the labels while a translation is added.
                return "Tempo List "
                    + AXLocalePolicy.tempoListNumberOfItemsLabel.canonical
                    + " text is unavailable (searched "
                    + "\(AXLocalePolicy.tempoListNumberOfItemsLabel.labels.count) localized labels)."
            case let .invalidItemCount(value):
                return "Tempo List item-count value '\(value)' does not identify a single count."
            case let .incompleteRead(reportedEventCount, observedRowCount):
                return "Tempo List read is incomplete: item-count says \(reportedEventCount), table exposes \(observedRowCount) rows."
            case .eventContentChanged:
                return "Tempo List event values changed between passes."
            case let .inventoryUnstable(firstCount, firstRows, secondCount, secondRows):
                return "Tempo List witnesses changed between passes: (\(firstCount), \(firstRows)) became (\(secondCount), \(secondRows))."
            }
        }

        /// A rebuilding tree invalidates this observation, not the operation. The settle poll
        /// obtains a fresh inventory instead of treating this as a permanent Tempo List failure.
        var isTransientDuringRebuild: Bool {
            // A write can land between two passes. Only the bounded post-write poll
            // retries this observation. A reader or pre-write check refuses it.
            if case .eventContentChanged = self { return true }
            guard case let .axReadFailed(_, status) = self else { return false }
            return status.isTransientDuringRebuild
        }
    }

    enum WriteFailure: Error, Equatable, Sendable, CustomStringConvertible {
        case invalidTarget(Double)
        case eventIndexOutOfRange(index: Int, count: Int)
        case ambiguousPosition(position: String, matches: Int)
        case positionChanged(expected: String, observed: String)
        case selectedEventChanged(expectedTempo: Double, observedTempo: Double)
        case unrelatedEventsChanged(
            expected: [UnrelatedEventWitness],
            observed: [UnrelatedEventWitness]
        )
        case unsupportedStartingTempo(Double)
        case restorationMapChanged
        case tempoControlUnavailable
        case actionUnconfirmed(AXHelpers.AXActionError)
        case axWriteFailed
        case readFailed(ReadRefusal)
        case movedAway(previous: Double, observed: Double, target: Double)
        case crossedTarget(previous: Double, observed: Double, target: Double)
        case unmeasuredStep(previous: Double, observed: Double, target: Double)
        case unattributedChange(previous: Double, observed: Double, target: Double)
        case attemptBudgetExhausted(observed: Double, target: Double, budget: Int)
        case deadlineExceeded(observed: Double, target: Double)
        case cancelled

        var description: String {
            switch self {
            case let .invalidTarget(target):
                return "Tempo target \(target) is not a whole BPM in Logic's supported 5...999 range."
            case let .eventIndexOutOfRange(index, count):
                return "Tempo event index \(index) is out of range for \(count) event(s)."
            case let .ambiguousPosition(position, matches):
                return "Tempo position '\(position)' is ambiguous (\(matches) matching events); refusing to authorize an index write."
            case let .positionChanged(expected, observed):
                return "Tempo row changed position from '\(expected)' to '\(observed)'; refusing to write a different event."
            case let .selectedEventChanged(expectedTempo, observedTempo):
                return "Selected Tempo List event changed from \(expectedTempo) to \(observedTempo) outside the owned write observation."
            case let .unrelatedEventsChanged(expected, observed):
                return "Unrelated Tempo List events changed during the selected-event write: expected \(expected), observed \(observed)."
            case let .unsupportedStartingTempo(tempo):
                return "Whole-BPM actions cannot start at \(tempo) BPM."
            case let .actionUnconfirmed(error):
                return "Tempo action was not confirmed (\(error.diagnosticLabel)). Its effect is uncertain."
            case .restorationMapChanged:
                return "The original BPM returned but the Tempo List did not match the original map."
            case .tempoControlUnavailable:
                return "The Tempo List control could not be resolved for a whole BPM step."
            case .axWriteFailed:
                return "Tempo List control action failed before a new value could be observed."
            case let .readFailed(refusal):
                return "Tempo List read failed: \(refusal.description)"
            case let .movedAway(previous, observed, target):
                return "Tempo write moved away from \(target): \(previous) became \(observed)."
            case let .crossedTarget(previous, observed, target):
                return "Tempo write crossed \(target): \(previous) became \(observed), so the measured integer walk is no longer authorized."
            case let .unmeasuredStep(previous, observed, target):
                return "Tempo write observed an unmeasured transition while targeting \(target): \(previous) became \(observed), not one BPM."
            case let .unattributedChange(previous, observed, target):
                return "Tempo write toward \(target) read \(previous) unchanged twice before \(observed) appeared. That change may be a late render or another edit, so its effect is uncertain."
            case let .attemptBudgetExhausted(observed, target, budget):
                return "Tempo write spent its bounded budget of \(budget) step(s) and stopped at \(observed), not \(target)."
            case let .deadlineExceeded(observed, target):
                return "Tempo write reached its wall-clock deadline before \(target) was confirmed; the last read was \(observed)."
            case .cancelled:
                return "Tempo write was cancelled."
            }
        }

        var disprovesSelectedEventCustody: Bool {
            switch self {
            case .selectedEventChanged, .movedAway, .unmeasuredStep, .ambiguousPosition,
                 .positionChanged, .unrelatedEventsChanged, .eventIndexOutOfRange,
                 .readFailed(.invalidPosition), .readFailed(.reusedEventElement), .readFailed(.tempoListWindowCustodyLost):
                return true
            default:
                return false
            }
        }
    }

    enum RollbackOutcome: Equatable, Sendable {
        /// No forward value differed from the original tempo, so no restore write was needed.
        case notNeeded(writes: Int, finalObserved: Double?)
        /// The same fresh-read, non-crossing walk reached the original tempo.
        case restored(writes: Int, finalObserved: Double)
        /// Restoration is attempted and reported, never guaranteed. No further writes are attempted
        /// after this failure; `writes` and `finalObserved` retain the restore receipt.
        case failed(failure: WriteFailure, writes: Int, finalObserved: Double?)
    }

    /// What the forward convergence walk actually attempted before it stopped. This remains
    /// separate from `RollbackOutcome` so a successful restore cannot erase whether the original
    /// operation crossed the AX write boundary.
    struct ForwardWriteReceipt: Equatable, Sendable {
        let attempts: Int
        let acceptedWrites: Int
        let finalObserved: Double?

        static let none = ForwardWriteReceipt(
            attempts: 0,
            acceptedWrites: 0,
            finalObserved: nil
        )
    }

    enum WriteOutcome: Equatable, Sendable {
        /// A successful no-op. This is deliberately different from `.converged(writes: 0)` so a
        /// caller can tell that no AX mutation was attempted because the event was already correct.
        case alreadyAtTarget(observed: Double)
        case converged(initial: Double, observed: Double, writes: Int)
        case refused(
            failure: WriteFailure,
            forward: ForwardWriteReceipt,
            rollback: RollbackOutcome
        )
        /// An action may have had an effect this request cannot attribute to itself, so no
        /// inverse was attempted. `forward.finalObserved` is only the last diagnostic reading.
        case unresolved(failure: WriteFailure, forward: ForwardWriteReceipt)
    }

    /// Time source for the write deadlines. Production reads the wall clock; a test can count
    /// time in AX reads so a slow host does not decide which bound a test measures.
    struct Clock: @unchecked Sendable {
        let now: () -> Date
        let sleep: (useconds_t) -> Void

        static let system = Clock(now: { Date() }, sleep: { usleep($0) })
    }

    /// The measured writer has only observed whole-BPM steps. Fractional target values therefore
    /// refuse rather than guessing that an unmeasured stepping rule can land on them.
    private static let supportedTempoDecimalPlaces = 0
    /// A practical cap even inside Logic's bounded tempo range; this is a mutation safety limit,
    /// not evidence that all valid distances can be driven in one request.
    private static let maximumConvergenceWrites = 64
    private static let convergenceDeadline: TimeInterval = 3.0
    /// These are limits, not a promise of convergence. The two-event observation in
    /// docs/observations/2026-12-12-tempo-list-control-readback.json includes a slower pair.
    private static let postWriteSettleDeadline: TimeInterval = 0.5
    private static let postWriteSettlePollMicros: useconds_t = 20_000

    /// Opens the only measured Tempo-menu view. The caller can then pass the returned window to
    /// `read(in:localeIdentifier:runtime:)` or `setExistingTempo(...)`.
    @discardableResult
    static func openTempoList(
        runtime: AXLogicProElements.Runtime = .production,
        localeIdentifier: String? = nil
    ) throws -> AXUIElement {
        try requireMeasuredLocale(runtime: runtime, localeIdentifier: localeIdentifier)
        guard let menuItem = AXLogicProElements.menuItem(
            labelPath: AXLocalePolicy.showTempoListMenuPath,
            runtime: runtime
        ) else {
            throw ReadRefusal.tempoListMenuUnavailable
        }
        guard menuItemIsEnabled(menuItem, runtime: runtime.ax) else {
            throw ReadRefusal.tempoListMenuDisabled
        }
        guard AXHelpers.performAction(menuItem, kAXPressAction as String, runtime: runtime.ax) else {
            throw ReadRefusal.tempoListMenuUnavailable
        }
        guard let window = try findTempoListWindow(runtime: runtime) else {
            throw ReadRefusal.tempoListWindowUnavailable
        }
        return window
    }

    /// Reads every existing Tempo List event from the passed window.
    ///
    /// The inventory is resolved from `window` for this call; no AXRow, AXCell, or AXGroup is
    /// retained in the public snapshot. This is essential because Logic re-renders a row after a
    /// value write and a cached AXUIElement can subsequently read nil.
    static func read(
        in window: AXUIElement,
        localeIdentifier: String? = nil,
        runtime: AXLogicProElements.Runtime = .production
    ) throws -> Snapshot {
        try requireMeasuredLocale(runtime: runtime, localeIdentifier: localeIdentifier)
        return try inventory(in: window, runtime: runtime.ax).snapshot
    }

    /// Reads an already-open Tempo List without relying on an unmeasured window title. A candidate
    /// must structurally contain the measured table and count witness; zero or multiple candidates
    /// refuse rather than choosing by window order.
    static func readOpenTempoList(
        runtime: AXLogicProElements.Runtime = .production,
        localeIdentifier: String? = nil,
        permittingWindow: (AXUIElement) -> Bool = { _ in true }
    ) throws -> Snapshot {
        try requireMeasuredLocale(runtime: runtime, localeIdentifier: localeIdentifier)
        guard let window = try findTempoListWindow(runtime: runtime) else {
            throw ReadRefusal.tempoListWindowUnavailable
        }
        // Validate the actual unique structural candidate; never hide a foreign
        // or ambiguous candidate by filtering it into another project reading.
        guard permittingWindow(window) else { throw ReadRefusal.tempoListWindowCustodyLost }
        let snapshot = try inventory(in: window, runtime: runtime.ax).snapshot
        guard permittingWindow(window) else { throw ReadRefusal.tempoListWindowCustodyLost }
        return snapshot
    }

    /// Sets one existing event by row index and verifies the result.
    ///
    /// The only measured write sequence is integer BPM: `118 → set 120 → 119`, then `119 → set
    /// 120 → 120`. Fractional targets refuse. Every loop observation starts again from `window`; it
    /// never reads a cached row/group after Logic has re-rendered it, and every loop is bounded by
    /// both an iteration cap and a wall-clock deadline.
    /// Task cancellation stops before the next forward write or success return. An already accepted
    /// owned step is still reconciled through the bounded rollback; cancellation never suppresses
    /// compensation for a write this request proved it made.
    ///
    /// `convergenceDeadlineOverride` exists so a test can decide WHICH bound it is measuring in
    /// both the forward walk and any rollback. It replaces the overall convergence interval and
    /// each per-write settle interval together; otherwise the production 0.5 s settle cap remains
    /// a hidden third race even after a test pushes the overall deadline out. With the override
    /// absent, production retains its 3 s overall and 0.5 s per-write bounds.
    static func setExistingTempo(
        at index: Int,
        to target: Double,
        in window: AXUIElement,
        localeIdentifier: String? = nil,
        convergenceDeadlineOverride: TimeInterval? = nil,
        clock: Clock = .system,
        runtime: AXLogicProElements.Runtime = .production
    ) -> WriteOutcome {
        do {
            try requireMeasuredLocale(runtime: runtime, localeIdentifier: localeIdentifier)
        } catch let refusal as ReadRefusal {
            return .refused(
                failure: .readFailed(refusal),
                forward: .none,
                rollback: .notNeeded(writes: 0, finalObserved: nil)
            )
        } catch {
            return .refused(
                failure: .readFailed(.unmeasuredLocale(localeIdentifier ?? "unknown")),
                forward: .none,
                rollback: .notNeeded(writes: 0, finalObserved: nil)
            )
        }

        guard isSupportedTempoTarget(target) else {
            return .refused(
                failure: .invalidTarget(target),
                forward: .none,
                rollback: .notNeeded(writes: 0, finalObserved: nil)
            )
        }

        guard !Task.isCancelled else {
            return .refused(
                failure: .cancelled,
                forward: .none,
                rollback: .notNeeded(writes: 0, finalObserved: nil)
            )
        }

        let scope: WriteWindow
        let original: Snapshot
        let initial: Event
        let unrelatedEvents: [UnrelatedEventWitness]
        do {
            scope = try WriteWindow(window, localeIdentifier: localeIdentifier, runtime: runtime)
            let (inventory, ambiguity) = try scope.inventory(for: index)
            let snapshot = inventory.snapshot
            guard snapshot.events.indices.contains(index) else {
                return .refused(
                    failure: .eventIndexOutOfRange(index: index, count: snapshot.events.count),
                    forward: .none,
                    rollback: .notNeeded(writes: 0, finalObserved: nil)
                )
            }
            original = snapshot
            initial = snapshot.events[index]
            if let ambiguity {
                return .refused(
                    failure: ambiguity, forward: .none,
                    rollback: .notNeeded(writes: 0, finalObserved: nil)
                )
            }
            unrelatedEvents = unrelatedEventWitnesses(in: snapshot.events, excluding: index)
        } catch let refusal as ReadRefusal {
            return .refused(
                failure: .readFailed(refusal),
                forward: .none,
                rollback: .notNeeded(writes: 0, finalObserved: nil)
            )
        } catch {
            return .refused(
                failure: .readFailed(.tempoListWindowUnavailable),
                forward: .none,
                rollback: .notNeeded(writes: 0, finalObserved: nil)
            )
        }

        guard !Task.isCancelled else {
            return .refused(
                failure: .cancelled,
                forward: .none,
                rollback: .notNeeded(writes: 0, finalObserved: nil)
            )
        }

        guard isSupportedTempoTarget(initial.tempo) else {
            return .refused(
                failure: .unsupportedStartingTempo(initial.tempo),
                forward: .none,
                rollback: .notNeeded(writes: 0, finalObserved: initial.tempo)
            )
        }
        guard initial.tempo != target else {
            return .alreadyAtTarget(observed: initial.tempo)
        }

        let forward = converge(
            at: index,
            from: original,
            to: target,
            expectedUnrelatedEvents: unrelatedEvents,
            scope: scope,
            deadline: clock.now().addingTimeInterval(convergenceDeadlineOverride ?? convergenceDeadline),
            postWriteSettleInterval: convergenceDeadlineOverride ?? postWriteSettleDeadline,
            restoring: nil,
            clock: clock
        )
        switch forward {
        case let .success(observed, writes):
            return .converged(initial: initial.tempo, observed: observed, writes: writes)
        case let .unresolved(failure, receipt):
            return .unresolved(failure: failure, forward: receipt)
        case let .failure(failure, receipt):
            let rollback: RollbackOutcome
            if receipt.acceptedWrites == 0 {
                rollback = .notNeeded(writes: 0, finalObserved: receipt.finalObserved)
            } else if failure.disprovesSelectedEventCustody {
                // A fresh pre-write inventory disproved target custody. Its observed value is not
                // ours to restore. The same applies when settle observes a transition outside the
                // only measured one-BPM writer, even if that transition landed on the target.
                rollback = .failed(
                    failure: failure,
                    writes: 0,
                    finalObserved: receipt.finalObserved
                )
            } else {
                rollback = rollbackToInitialTempo(
                    at: index,
                    original: original,
                    expectedUnrelatedEvents: unrelatedEvents,
                    scope: scope,
                    convergenceDeadlineOverride: convergenceDeadlineOverride,
                    clock: clock,
                    fallbackObserved: receipt.finalObserved
                )
            }
            return .refused(failure: failure, forward: receipt, rollback: rollback)
        }
    }

    // The same window can be reused for a different document with identical
    // events. Pin its document and table across the walk, including rollback.
    // This does not establish an external caller's requested project or generation.
    private struct WriteWindow {
        let element: AXUIElement
        let document: String
        let table: AXUIElement
        let localeIdentifier: String?
        let runtime: AXLogicProElements.Runtime

        init(_ element: AXUIElement, localeIdentifier: String?, runtime: AXLogicProElements.Runtime) throws {
            guard case .success(let document?) = AXLogicProElements.projectPickerDocumentRead(element, runtime: runtime),
                  let url = URL(string: document), url.isFileURL,
                  url.host == nil || url.host == "" || url.host == "localhost",
                  url.path.hasPrefix("/"), url.path != "/" else { throw ReadRefusal.tempoListWindowCustodyLost }
            self.element = element
            self.document = document
            self.table = try tempoListTable(in: element, runtime: runtime.ax)
            self.localeIdentifier = localeIdentifier
            self.runtime = runtime
        }

        func isHeld() -> Bool {
            guard let current = try? tempoListTable(in: element, runtime: runtime.ax),
                  CFEqual(current, table) else { return false }
            return documentIsHeld()
        }

        private func documentIsHeld() -> Bool {
            guard case .success(let current?) = AXLogicProElements.projectPickerDocumentRead(element, runtime: runtime)
            else { return false }
            return current.utf8.elementsEqual(document.utf8)
        }

        func inventory(for index: Int) throws -> (Inventory, WriteFailure?) {
            try requireMeasuredLocale(runtime: runtime, localeIdentifier: localeIdentifier)
            let result = try TempoMapAX.inventory(
                in: element, runtime: runtime.ax, expectedTable: table, permittingRead: documentIsHeld
            )
            // Raw reads preserve unrecognized displays. A write needs every
            // row to be comparable, since a malformed peer may hide a duplicate.
            let events = result.snapshot.events
            var positions: [[Int64]] = []
            var counts: [[Int64]: Int] = [:]
            for (row, event) in events.enumerated() {
                let fields = event.position.split(whereSeparator: \.isWhitespace)
                let position = fields.compactMap { field -> Int64? in
                    guard field.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
                    return Int64(field)
                }
                guard fields.count == 4, position.count == 4 else { throw ReadRefusal.invalidPosition(row: row) }
                positions.append(position)
                counts[position, default: 0] += 1
            }
            guard isHeld() else { throw ReadRefusal.tempoListWindowCustodyLost }
            // Prefer the requested row's raw display when it is ambiguous.
            // Peers also need unique positions to verify unrelated events.
            func repeated(_ row: Int) -> Bool { counts[positions[row], default: 0] > 1 }
            let duplicate = positions.indices.contains(index) && repeated(index)
                ? index : positions.indices.first(where: repeated)
            let failure = duplicate.map { row in
                WriteFailure.ambiguousPosition(
                    position: events[row].position, matches: counts[positions[row], default: 0]
                )
            }
            return (result, failure)
        }
    }

    // MARK: - Fresh inventory

    private struct Inventory {
        let snapshot: Snapshot
        /// Keep the row, cell and group together for one immediate action. A later
        /// observation must resolve all three again after a possible row render.
        let tempoFields: [(row: AXUIElement, cell: AXUIElement, group: AXUIElement)]
    }

    private static func inventory(
        in window: AXUIElement,
        runtime: AXHelpers.Runtime,
        expectedTable: AXUIElement? = nil,
        permittingRead: () -> Bool = { true }
    ) throws -> Inventory {
        guard permittingRead() else { throw ReadRefusal.tempoListWindowCustodyLost }
        let first = try inventoryPass(in: window, runtime: runtime, expectedTable: expectedTable)
        guard permittingRead() else { throw ReadRefusal.tempoListWindowCustodyLost }
        let second = try inventoryPass(in: window, runtime: runtime, expectedTable: expectedTable)
        guard permittingRead() else { throw ReadRefusal.tempoListWindowCustodyLost }
        let firstWitness = InventoryWitness(
            reportedEventCount: first.snapshot.reportedEventCount,
            observedRowCount: first.snapshot.events.count
        )
        let secondWitness = InventoryWitness(
            reportedEventCount: second.snapshot.reportedEventCount,
            observedRowCount: second.snapshot.events.count
        )
        guard firstWitness == secondWitness else {
            throw ReadRefusal.inventoryUnstable(
                firstReportedEventCount: firstWitness.reportedEventCount,
                firstObservedRowCount: firstWitness.observedRowCount,
                secondReportedEventCount: secondWitness.reportedEventCount,
                secondObservedRowCount: secondWitness.observedRowCount
            )
        }
        // Positions, BPM and displayed SMPTE must agree within one observation.
        // Across an edit SMPTE can legitimately move and remains outside peer custody.
        guard first.snapshot.events == second.snapshot.events else {
            throw ReadRefusal.eventContentChanged
        }
        return second
    }

    private struct InventoryWitness: Equatable {
        let reportedEventCount: Int
        let observedRowCount: Int
    }

    private static func inventoryPass(
        in window: AXUIElement,
        runtime: AXHelpers.Runtime,
        expectedTable: AXUIElement?
    ) throws -> Inventory {
        let table = try tempoListTable(in: window, runtime: runtime)
        if let expectedTable, !CFEqual(table, expectedTable) {
            throw ReadRefusal.tempoListWindowCustodyLost
        }
        let rows = try tempoListRows(in: table, runtime: runtime)
        let count = try itemCount(in: window, runtime: runtime)

        var events: [Event] = []
        var tempoFields: [(row: AXUIElement, cell: AXUIElement, group: AXUIElement)] = []
        events.reserveCapacity(rows.count)
        tempoFields.reserveCapacity(rows.count)

        // Two agreeing passes can repeat a row or expose one group as two
        // different fields. Handles need only be unique within a pass.
        var seenRows = AXHelpers.ElementIdentitySet()
        var seenGroups = AXHelpers.ElementIdentitySet()
        for (rowIndex, row) in rows.enumerated() {
            guard seenRows.insert(row) else {
                throw ReadRefusal.reusedEventElement(row: rowIndex)
            }
            let cells = try directChildren(
                of: row,
                withRole: kAXCellRole as String,
                site: "row \(rowIndex) AXCells",
                runtime: runtime
            )
            guard cells.count == 3 else {
                throw ReadRefusal.rowShapeMismatch(
                    row: rowIndex,
                    expectedCells: 3,
                    actualCells: cells.count
                )
            }

            func distinctGroup(_ column: Int) throws -> AXUIElement {
                let element = try group(in: cells[column], row: rowIndex, cellIndex: column, runtime: runtime)
                guard seenGroups.insert(element) else {
                    throw ReadRefusal.reusedEventElement(row: rowIndex)
                }
                return element
            }
            let position = try description(of: distinctGroup(0), row: rowIndex, cell: 0, runtime: runtime)
            let tempoGroup = try distinctGroup(1)
            let tempo = try readTempo(tempoGroup, row: rowIndex, runtime: runtime)
            let smpte = try description(of: distinctGroup(2), row: rowIndex, cell: 2, runtime: runtime)

            events.append(Event(position: position, tempo: tempo, smpte: smpte))
            tempoFields.append((row, cells[1], tempoGroup))
        }

        guard count == events.count else {
            throw ReadRefusal.incompleteRead(
                reportedEventCount: count,
                observedRowCount: events.count
            )
        }
        return Inventory(
            snapshot: Snapshot(reportedEventCount: count, events: events),
            tempoFields: tempoFields
        )
    }

    private static func tempoListTable(
        in window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) throws -> AXUIElement {
        let census: AXHelpers.Census
        switch AXHelpers.censusDescendantResult(
            of: window,
            role: kAXTableRole as String,
            maxDepth: 12,
            runtime: runtime
        ) {
        case let .success(observed):
            census = observed
        case let .failure(error):
            throw axReadFailed(site: "Tempo List table census", status: error)
        }
        guard census.candidates > 0 else { throw ReadRefusal.tableMissing }
        guard census.candidates == 1, let table = census.element else {
            throw ReadRefusal.tableAmbiguous(count: census.candidates)
        }
        return table
    }

    private static func tempoListRows(
        in table: AXUIElement,
        runtime: AXHelpers.Runtime
    ) throws -> [AXUIElement] {
        guard let rows: [AXUIElement] = try attribute(
            table,
            "AXRows",
            site: "Tempo List AXRows",
            runtime: runtime
        ) else {
            throw ReadRefusal.rowsUnavailable
        }
        return rows
    }

    private static func group(
        in cell: AXUIElement,
        row: Int,
        cellIndex: Int,
        runtime: AXHelpers.Runtime
    ) throws -> AXUIElement {
        let groups = try directChildren(
            of: cell,
            withRole: kAXGroupRole as String,
            site: "row \(row) cell \(cellIndex) AXGroup",
            runtime: runtime
        )
        guard groups.count == 1, let group = groups.first else {
            throw ReadRefusal.cellGroupMissing(row: row, cell: cellIndex)
        }
        return group
    }

    private static func readTempo(_ group: AXUIElement, row: Int, runtime: AXHelpers.Runtime) throws -> Double {
        let text = try description(of: group, row: row, cell: 1, runtime: runtime)
        // The Tempo List displays at most four fractional digits. A general
        // Double parser accepts other notations and can round a longer
        // fraction onto the exact whole BPM used to confirm a write.
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.wholeMatch(of: /[0-9]+(?:\.[0-9]{1,4})?/) != nil,
              let tempo = Double(value),
              tempo.isFinite, TransportDispatcher.supportedTempoRange.contains(tempo) else {
            throw ReadRefusal.invalidTempo(row: row, description: text)
        }
        return tempo
    }

    private static func description(
        of group: AXUIElement,
        row: Int,
        cell: Int,
        runtime: AXHelpers.Runtime
    ) throws -> String {
        guard let description: String = try attribute(
            group,
            kAXDescriptionAttribute,
            site: "row \(row) cell \(cell) AXDescription",
            runtime: runtime
        ), !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ReadRefusal.cellDescriptionMissing(row: row, cell: cell)
        }
        return description
    }

    private static func itemCount(
        in window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) throws -> Int {
        let census = try localizedCensus(
            of: window,
            labels: AXLocalePolicy.tempoListNumberOfItemsLabel,
            site: "Tempo List item-count census",
            runtime: runtime
        )
        guard census.candidates == 1,
              let text = census.element else {
            throw ReadRefusal.itemCountMissing
        }
        guard let value: String = try attribute(
            text,
            kAXValueAttribute,
            site: "Tempo List item-count AXValue",
            runtime: runtime
        ) else {
            throw ReadRefusal.itemCountMissing
        }
        guard let count = singleItemCount(in: value) else {
            throw ReadRefusal.invalidItemCount(value)
        }
        return count
    }

    private static func singleItemCount(in value: String) -> Int? {
        let digits = value.prefix { $0.isASCII && $0.isNumber }
        // A unit may follow the digits without a space. A second numeric
        // run could be a grouped count or a selection out of a larger total.
        guard !digits.isEmpty, !value[digits.endIndex...].contains(where: \.isNumber) else { return nil }
        return Int(digits)
    }

    /// `noValue` and `attributeUnsupported` are an observed absence; every other AX status is a
    /// failed observation and must remain visible to the authority decision.
    private static func attribute<T>(
        _ element: AXUIElement,
        _ name: String,
        site: String,
        runtime: AXHelpers.Runtime
    ) throws -> T? {
        switch AXHelpers.getAttributeResult(element, name, runtime: runtime) as Result<T?, AXHelpers.AXStatusError> {
        case let .success(value):
            return value
        case let .failure(error) where error.isDefinitiveAbsence:
            return nil
        case let .failure(error):
            throw axReadFailed(site: site, status: error)
        }
    }

    private static func directChildren(
        of element: AXUIElement,
        withRole role: String,
        site: String,
        runtime: AXHelpers.Runtime
    ) throws -> [AXUIElement] {
        let children: [AXUIElement]
        switch AXHelpers.childrenResult(element, runtime: runtime) {
        case let .success(observed):
            children = observed
        case let .failure(error) where error.isDefinitiveAbsence:
            children = []
        case let .failure(error):
            throw axReadFailed(site: site, status: error)
        }
        return try children.filter { child in
            let childRole: String? = try attribute(
                child,
                kAXRoleAttribute as String,
                site: "\(site) role",
                runtime: runtime
            )
            return childRole == role
        }
    }

    /// `AXLocalePolicy.censusDescendantResult` preserves a failed lookup when no label matches,
    /// but Tempo List write authority needs the stricter fact: every competing static-text label
    /// must be readable even when another one happens to match. Validate each title/description
    /// after the policy census so an unreadable competing count witness cannot disappear.
    private static func localizedCensus(
        of element: AXUIElement,
        labels: AXLocalePolicy.LabelSet,
        site: String,
        runtime: AXHelpers.Runtime
    ) throws -> AXLocalePolicy.Census {
        let policyCensus: AXLocalePolicy.Census
        switch AXLocalePolicy.censusDescendantResult(
            of: element,
            role: kAXStaticTextRole as String,
            matching: labels,
            mode: .exactStrict,
            maxDepth: 12,
            runtime: runtime
        ) {
        case let .success(observed):
            policyCensus = observed
        case let .failure(error):
            throw axReadFailed(site: site, status: error)
        }

        let staticTexts: AXHelpers.Census
        switch AXHelpers.censusDescendantResult(
            of: element,
            role: kAXStaticTextRole as String,
            maxDepth: 12,
            runtime: runtime
        ) {
        case let .success(observed):
            staticTexts = observed
        case let .failure(error):
            throw axReadFailed(site: site, status: error)
        }
        for staticText in staticTexts.matches {
            let _: String? = try attribute(
                staticText,
                kAXTitleAttribute as String,
                site: "\(site) AXTitle",
                runtime: runtime
            )
            let _: String? = try attribute(
                staticText,
                kAXDescriptionAttribute as String,
                site: "\(site) AXDescription",
                runtime: runtime
            )
        }
        return policyCensus
    }

    private static func axReadFailed(
        site: String,
        status: AXHelpers.AXStatusError
    ) -> ReadRefusal {
        .axReadFailed(site: site, status: status)
    }

    // MARK: - Convergence and rollback

    private enum Convergence {
        case success(observed: Double, writes: Int)
        case failure(WriteFailure, receipt: ForwardWriteReceipt)
        /// The last dispatch may have taken effect. Diagnostic readback cannot authorize an inverse.
        case unresolved(WriteFailure, receipt: ForwardWriteReceipt)
    }

    private static func isTempoSegment(
        _ element: AXUIElement, at index: Int, runtime: AXHelpers.Runtime
    ) -> Bool {
        AXHelpers.getRole(element, runtime: runtime) == kAXSliderRole as String
            && AXHelpers.getDescription(element, runtime: runtime) == "Segment \(index)"
    }

    /// A segmented group can acknowledge AXValue while its tempo stays put. The measured
    /// whole-BPM control is the fourth slider. Bind all seven ordered segments afresh on
    /// each forward and inverse step. A malformed row must never fall back to another write.
    private static func tempoSegments(_ group: AXUIElement, runtime: AXHelpers.Runtime) -> [AXUIElement]? {
        guard case .success(let children) = AXHelpers.childrenResult(group, runtime: runtime) else { return nil }
        guard children.count == 7 else { return nil }
        for (index, child) in children.enumerated() {
            guard isTempoSegment(child, at: index, runtime: runtime) else { return nil }
        }
        return children
    }

    // Detached groups and cells can still answer queries. Follow the original
    // row back to both fields before relying on a position or a tempo value.
    private static func renewedPosition(
        in inventory: Inventory, at index: Int, runtime: AXHelpers.Runtime
    ) -> String? {
        let field = inventory.tempoFields[index]
        guard let cells = try? directChildren(
            of: field.row, withRole: kAXCellRole as String,
            site: "row \(index) AXCells", runtime: runtime
        ), cells.count == 3, CFEqual(cells[1], field.cell),
           let attached = try? group(in: field.cell, row: index, cellIndex: 1, runtime: runtime),
           CFEqual(attached, field.group),
           let position = try? group(in: cells[0], row: index, cellIndex: 0, runtime: runtime)
        else { return nil }
        return try? description(of: position, row: index, cell: 0, runtime: runtime)
    }

    private static func converge(
        at index: Int,
        from baseline: Snapshot,
        to target: Double,
        expectedUnrelatedEvents: [UnrelatedEventWitness],
        scope: WriteWindow,
        deadline: Date,
        postWriteSettleInterval: TimeInterval,
        restoring original: Snapshot?,
        clock: Clock
    ) -> Convergence {
        let initial = baseline.events[index]
        let observesCancellation = original == nil
        let runtime = scope.runtime
        guard let budget = attemptBudget(from: initial.tempo, to: target) else {
            return .failure(
                .invalidTarget(target),
                receipt: ForwardWriteReceipt(
                    attempts: 0,
                    acceptedWrites: 0,
                    finalObserved: initial.tempo
                )
            )
        }
        var current = initial
        var attempts = 0
        var acceptedWrites = 0

        func receipt(finalObserved: Double?) -> ForwardWriteReceipt {
            ForwardWriteReceipt(
                attempts: attempts,
                acceptedWrites: acceptedWrites,
                finalObserved: finalObserved
            )
        }

        for _ in 0..<budget {
            guard !observesCancellation || !Task.isCancelled else {
                return .failure(
                    .cancelled,
                    receipt: receipt(finalObserved: current.tempo)
                )
            }
            guard clock.now() < deadline else {
                return .failure(
                    .deadlineExceeded(observed: current.tempo, target: target),
                    receipt: receipt(finalObserved: current.tempo)
                )
            }
            // Resolve the table, row, and value group anew immediately before every write. This is
            // not an optimization opportunity: the prior group's AXDescription can become nil when
            // Logic re-renders the row, and nil is not an observation that the value changed.
            let fresh: Inventory
            let ambiguity: WriteFailure?
            do {
                (fresh, ambiguity) = try scope.inventory(for: index)
            } catch let refusal as ReadRefusal {
                return .failure(
                    .readFailed(refusal),
                    receipt: receipt(finalObserved: current.tempo)
                )
            } catch {
                return .failure(
                    .readFailed(.tempoListWindowUnavailable),
                    receipt: receipt(finalObserved: current.tempo)
                )
            }
            guard fresh.snapshot.events.indices.contains(index) else {
                return .failure(
                    .eventIndexOutOfRange(index: index, count: fresh.snapshot.events.count),
                    receipt: receipt(finalObserved: current.tempo)
                )
            }
            let freshEvent = fresh.snapshot.events[index]
            if let ambiguity {
                return .failure(ambiguity, receipt: receipt(finalObserved: freshEvent.tempo))
            }
            guard freshEvent.position == initial.position else {
                return .failure(
                    .positionChanged(expected: initial.position, observed: freshEvent.position),
                    receipt: receipt(finalObserved: freshEvent.tempo)
                )
            }
            guard freshEvent.tempo == current.tempo else {
                return .failure(
                    .selectedEventChanged(
                        expectedTempo: current.tempo,
                        observedTempo: freshEvent.tempo
                    ),
                    receipt: receipt(finalObserved: freshEvent.tempo)
                )
            }
            let observedUnrelatedEvents = unrelatedEventWitnesses(
                in: fresh.snapshot.events,
                excluding: index
            )
            guard observedUnrelatedEvents == expectedUnrelatedEvents else {
                return .failure(
                    .unrelatedEventsChanged(
                        expected: expectedUnrelatedEvents,
                        observed: observedUnrelatedEvents
                    ),
                    receipt: receipt(finalObserved: freshEvent.tempo)
                )
            }
            // Derived timecodes can move after a tempo step. Before the first
            // action of either walk, no step can explain a different map.
            if attempts == 0, fresh.snapshot != baseline {
                return .failure(.readFailed(.eventContentChanged), receipt: receipt(finalObserved: freshEvent.tempo))
            }
            current = freshEvent
            if current.tempo == target {
                if let original, fresh.snapshot != original {
                    return .failure(.restorationMapChanged, receipt: receipt(finalObserved: current.tempo))
                }
                guard !observesCancellation || !Task.isCancelled else {
                    return .failure(
                        .cancelled,
                        receipt: receipt(finalObserved: current.tempo)
                    )
                }
                return .success(observed: current.tempo, writes: acceptedWrites)
            }

            guard !observesCancellation || !Task.isCancelled else {
                return .failure(
                    .cancelled,
                    receipt: receipt(finalObserved: current.tempo)
                )
            }
            let field = fresh.tempoFields[index]
            guard let segments = tempoSegments(field.group, runtime: runtime.ax) else {
                return .failure(.tempoControlUnavailable, receipt: receipt(finalObserved: current.tempo))
            }
            let unitsIndex = 3
            let control = segments[unitsIndex]
            // Distinct groups can still expose the same actionable slider.
            // Verify the control itself on every forward and inverse step.
            var renewedPeers: [UnrelatedEventWitness] = []
            for (peer, other) in fresh.tempoFields.enumerated() where peer != index {
                guard case .success(let children) = AXHelpers.childrenResult(other.group, runtime: runtime.ax) else {
                    return .failure(.tempoControlUnavailable, receipt: receipt(finalObserved: current.tempo))
                }
                guard !children.contains(where: { CFEqual($0, control) }) else {
                    return .failure(
                        .readFailed(.reusedEventElement(row: peer)),
                        receipt: receipt(finalObserved: current.tempo)
                    )
                }
                // A peer can move onto the target while the slider is being
                // resolved, even when the table preserves every row handle.
                guard let tempo = try? readTempo(other.group, row: peer, runtime: runtime.ax),
                      let position = renewedPosition(in: fresh, at: peer, runtime: runtime.ax) else {
                    return .failure(.tempoControlUnavailable, receipt: receipt(finalObserved: current.tempo))
                }
                renewedPeers.append(.init(index: peer, position: position, tempo: tempo))
            }
            guard renewedPeers == expectedUnrelatedEvents else {
                return .failure(
                    .unrelatedEventsChanged(expected: expectedUnrelatedEvents, observed: renewedPeers),
                    receipt: receipt(finalObserved: current.tempo)
                )
            }
            // A retained handle can change meaning while the other segments
            // and peers are sampled. Renew its role and label before dispatch.
            guard isTempoSegment(control, at: unitsIndex, runtime: runtime.ax),
                  let tempo = try? readTempo(field.group, row: index, runtime: runtime.ax),
                  case .success(let renewed) = AXHelpers.childrenResult(field.group, runtime: runtime.ax),
                  renewed.elementsEqual(segments, by: { CFEqual($0, $1) }),
                  let position = renewedPosition(in: fresh, at: index, runtime: runtime.ax) else {
                return .failure(.tempoControlUnavailable, receipt: receipt(finalObserved: current.tempo))
            }
            guard position == initial.position else {
                return .failure(
                    .positionChanged(expected: initial.position, observed: position),
                    receipt: receipt(finalObserved: current.tempo)
                )
            }
            guard tempo == current.tempo else {
                return .failure(
                    .selectedEventChanged(expectedTempo: current.tempo, observedTempo: tempo),
                    receipt: receipt(finalObserved: tempo)
                )
            }
            // The reported total can change before the table replaces its rows.
            // Renew both witnesses after sampling the controls and peers.
            do {
                let count = try itemCount(in: scope.element, runtime: runtime.ax)
                guard count == fresh.tempoFields.count else {
                    throw ReadRefusal.incompleteRead(
                        reportedEventCount: count, observedRowCount: fresh.tempoFields.count
                    )
                }
            } catch let refusal as ReadRefusal {
                return .failure(.readFailed(refusal), receipt: receipt(finalObserved: current.tempo))
            } catch {
                return .failure(.tempoControlUnavailable, receipt: receipt(finalObserved: current.tempo))
            }
            guard let rows = try? tempoListRows(in: scope.table, runtime: runtime.ax),
                  rows.elementsEqual(fresh.tempoFields, by: { CFEqual($0, $1.row) }) else {
                return .failure(.tempoControlUnavailable, receipt: receipt(finalObserved: current.tempo))
            }
            guard scope.isHeld() else {
                return .failure(.readFailed(.tempoListWindowCustodyLost), receipt: receipt(finalObserved: current.tempo))
            }
            guard clock.now() < deadline else {
                return .failure(
                    .deadlineExceeded(observed: current.tempo, target: target),
                    receipt: receipt(finalObserved: current.tempo)
                )
            }
            guard !observesCancellation || !Task.isCancelled else {
                return .failure(.cancelled, receipt: receipt(finalObserved: current.tempo))
            }
            attempts += 1
            let action = target > current.tempo ? kAXIncrementAction : kAXDecrementAction
            let acknowledgement = AXHelpers.performActionResult(control, action, runtime: runtime.ax)
            switch acknowledgement {
            case .success:
                acceptedWrites += 1
            case .failure(.status(let status)) where status.raw == AXError.actionUnsupported.rawValue
                || status.raw == AXError.invalidUIElement.rawValue:
                // Definite rejection. Only earlier corroborated steps are eligible for recovery.
                return .failure(.axWriteFailed, receipt: receipt(finalObserved: current.tempo))
            case .failure:
                // The action may already have landed. Reconcile on the normal bounded read path.
                break
            }
            let next: Event
            switch settleEvent(
                at: index,
                expectedPosition: initial.position,
                after: current,
                toward: target,
                restoring: original,
                expectedUnrelatedEvents: expectedUnrelatedEvents,
                scope: scope,
                deadline: min(deadline, clock.now().addingTimeInterval(postWriteSettleInterval)),
                clock: clock
            ) {
            case let .success(observed, late):
                if case .failure(let error) = acknowledgement {
                    return .unresolved(.actionUnconfirmed(error), receipt: receipt(finalObserved: observed.tempo))
                }
                if late {
                    // The old value was corroborated first, so this one can be a late render or
                    // another edit. It may finish the walk but never authorizes another action.
                    guard observed.tempo == target, distance(current.tempo, observed.tempo) == 1,
                          !observesCancellation || !Task.isCancelled else {
                        return .unresolved(
                            .unattributedChange(previous: current.tempo, observed: observed.tempo, target: target),
                            receipt: receipt(finalObserved: observed.tempo)
                        )
                    }
                    return .success(observed: observed.tempo, writes: acceptedWrites)
                }
                next = observed
            case let .failure(failure, lastObserved):
                if case .failure(let error) = acknowledgement {
                    return .unresolved(.actionUnconfirmed(error), receipt: receipt(finalObserved: nil))
                }
                // Even the expected one-BPM value can belong to an external edit.
                let expected = current.tempo + (target > current.tempo ? 1 : -1)
                if lastObserved != current.tempo && lastObserved != expected {
                    return .unresolved(
                        .unmeasuredStep(previous: current.tempo, observed: lastObserved, target: target),
                        receipt: receipt(finalObserved: lastObserved)
                    )
                }
                return .unresolved(failure, receipt: receipt(finalObserved: lastObserved))
            }
            guard distance(current.tempo, next.tempo) == 1 else {
                return .failure(
                    .unmeasuredStep(
                        previous: current.tempo,
                        observed: next.tempo,
                        target: target
                    ),
                    receipt: receipt(finalObserved: next.tempo)
                )
            }
            if crossedTarget(from: current.tempo, to: next.tempo, target: target) {
                return .failure(
                    .crossedTarget(previous: current.tempo, observed: next.tempo, target: target),
                    receipt: receipt(finalObserved: next.tempo)
                )
            }
            guard movesTowardTarget(from: current.tempo, to: next.tempo, target: target) else {
                return .failure(
                    .movedAway(previous: current.tempo, observed: next.tempo, target: target),
                    receipt: receipt(finalObserved: next.tempo)
                )
            }
            if next.tempo == target {
                guard !observesCancellation || !Task.isCancelled else {
                    return .failure(
                        .cancelled,
                        receipt: receipt(finalObserved: next.tempo)
                    )
                }
                return .success(observed: next.tempo, writes: acceptedWrites)
            }
            current = next
        }

        guard !observesCancellation || !Task.isCancelled else {
            return .failure(
                .cancelled,
                receipt: receipt(finalObserved: current.tempo)
            )
        }

        return .failure(
            .attemptBudgetExhausted(observed: current.tempo, target: target, budget: budget),
            receipt: receipt(finalObserved: current.tempo)
        )
    }

    private enum SettleOutcome {
        /// `late` means two reads agreed on the old value before this one appeared.
        case success(Event, late: Bool)
        case failure(WriteFailure, lastObserved: Double)
    }

    private static func settleEvent(
        at index: Int,
        expectedPosition: String,
        after current: Event,
        toward target: Double,
        restoring original: Snapshot?,
        expectedUnrelatedEvents: [UnrelatedEventWitness],
        scope: WriteWindow,
        deadline: Date,
        clock: Clock
    ) -> SettleOutcome {
        var corroborationCandidate: Event?
        var lastObservedTempo = current.tempo
        var late = false
        var mapMismatch = false
        while clock.now() < deadline {
            do {
                let (inventory, ambiguity) = try scope.inventory(for: index)
                let reread = inventory.snapshot
                guard reread.events.indices.contains(index) else {
                    return .failure(
                        .eventIndexOutOfRange(index: index, count: reread.events.count),
                        lastObserved: lastObservedTempo
                    )
                }
                let observed = reread.events[index]
                let previousTempo = lastObservedTempo
                lastObservedTempo = observed.tempo
                if let ambiguity {
                    return .failure(ambiguity, lastObserved: observed.tempo)
                }
                guard observed.position == expectedPosition else {
                    return .failure(
                        .positionChanged(expected: expectedPosition, observed: observed.position),
                        lastObserved: observed.tempo
                    )
                }
                let observedUnrelatedEvents = unrelatedEventWitnesses(
                    in: reread.events,
                    excluding: index
                )
                guard observedUnrelatedEvents == expectedUnrelatedEvents else {
                    return .failure(
                        .unrelatedEventsChanged(
                            expected: expectedUnrelatedEvents,
                            observed: observedUnrelatedEvents
                        ),
                        lastObserved: observed.tempo
                    )
                }
                // One action can explain only one transition. A second change
                // before confirmation revokes both forward and inverse authority,
                // even if the latest reading is the expected one-BPM step.
                if previousTempo != current.tempo, observed.tempo != previousTempo {
                    return .failure(
                        .selectedEventChanged(expectedTempo: previousTempo, observedTempo: observed.tempo),
                        lastObserved: observed.tempo
                    )
                }
                // Logic can return several identical pre-action snapshots during a rebuild.
                // Only a changed value seen twice can complete this step. Both reads started before
                // the deadline, so a corroborated value counts even if the read itself ended after it.
                if observed.tempo == current.tempo, corroborationCandidate == observed { late = true }
                // Derived timecodes may move along the way. At the original BPM
                // both confirming inventories must also recover the original map.
                mapMismatch = observed.tempo == target && original.map { reread != $0 } == true
                if mapMismatch {
                    corroborationCandidate = nil
                } else {
                    if observed.tempo != current.tempo, corroborationCandidate == observed {
                        return .success(observed, late: late)
                    }
                    corroborationCandidate = observed
                }
            } catch let refusal as ReadRefusal where refusal.isTransientDuringRebuild {
                // A rebuild invalidates the pair; the next observation must be fresh again.
                corroborationCandidate = nil
            } catch let refusal as ReadRefusal {
                return .failure(
                    .readFailed(refusal),
                    lastObserved: lastObservedTempo
                )
            } catch {
                return .failure(
                    .readFailed(.tempoListWindowUnavailable),
                    lastObserved: lastObservedTempo
                )
            }
            if clock.now() < deadline { clock.sleep(postWriteSettlePollMicros) }
        }
        if mapMismatch {
            return .failure(.restorationMapChanged, lastObserved: lastObservedTempo)
        }
        // An unchanged reading at the deadline can still be a late render, so it never proves no effect.
        return .failure(
            .deadlineExceeded(observed: lastObservedTempo, target: target),
            lastObserved: lastObservedTempo
        )
    }

    private static func rollbackToInitialTempo(
        at index: Int,
        original: Snapshot,
        expectedUnrelatedEvents: [UnrelatedEventWitness],
        scope: WriteWindow,
        convergenceDeadlineOverride: TimeInterval?,
        clock: Clock,
        fallbackObserved: Double?
    ) -> RollbackOutcome {
        let initial = original.events[index]
        let snapshot: Snapshot
        let current: Event
        let observedUnrelatedEvents: [UnrelatedEventWitness]
        do {
            let (inventory, ambiguity) = try scope.inventory(for: index)
            snapshot = inventory.snapshot
            guard snapshot.events.indices.contains(index) else {
                return .failed(
                    failure: .eventIndexOutOfRange(index: index, count: snapshot.events.count),
                    writes: 0,
                    finalObserved: fallbackObserved
                )
            }
            current = snapshot.events[index]
            if let ambiguity {
                return .failed(failure: ambiguity, writes: 0, finalObserved: current.tempo)
            }
            observedUnrelatedEvents = unrelatedEventWitnesses(
                in: snapshot.events,
                excluding: index
            )
        } catch let refusal as ReadRefusal {
            return .failed(failure: .readFailed(refusal), writes: 0, finalObserved: fallbackObserved)
        } catch {
            return .failed(
                failure: .readFailed(.tempoListWindowUnavailable),
                writes: 0,
                finalObserved: fallbackObserved
            )
        }

        guard current.position == initial.position else {
            return .failed(
                failure: .positionChanged(expected: initial.position, observed: current.position),
                writes: 0,
                finalObserved: current.tempo
            )
        }
        if let fallbackObserved, current.tempo != fallbackObserved {
            return .failed(
                failure: .selectedEventChanged(
                    expectedTempo: fallbackObserved,
                    observedTempo: current.tempo
                ),
                writes: 0,
                finalObserved: current.tempo
            )
        }
        guard observedUnrelatedEvents == expectedUnrelatedEvents else {
            return .failed(
                failure: .unrelatedEventsChanged(
                    expected: expectedUnrelatedEvents,
                    observed: observedUnrelatedEvents
                ),
                writes: 0,
                finalObserved: current.tempo
            )
        }
        guard current.tempo != initial.tempo else {
            return .notNeeded(writes: 0, finalObserved: current.tempo)
        }

        switch converge(
            at: index,
            from: snapshot,
            to: initial.tempo,
            expectedUnrelatedEvents: expectedUnrelatedEvents,
            scope: scope,
            deadline: clock.now().addingTimeInterval(convergenceDeadlineOverride ?? convergenceDeadline),
            postWriteSettleInterval: convergenceDeadlineOverride ?? postWriteSettleDeadline,
            // Forward cancellation has already won. Compensation remains bounded by the same
            // deadline/budget and must observe its real result instead of being skipped.
            restoring: original,
            clock: clock
        ) {
        case let .success(observed, writes):
            return .restored(writes: writes, finalObserved: observed)
        case let .failure(failure, receipt), let .unresolved(failure, receipt):
            return .failed(
                failure: failure,
                writes: receipt.acceptedWrites,
                finalObserved: receipt.finalObserved
            )
        }
    }

    private static func unrelatedEventWitnesses(
        in events: [Event],
        excluding targetIndex: Int
    ) -> [UnrelatedEventWitness] {
        events.enumerated().compactMap { index, event in
            guard index != targetIndex else { return nil }
            return UnrelatedEventWitness(
                index: index,
                position: event.position,
                tempo: event.tempo
            )
        }
    }

    /// The measured one-BPM walk informs this bound, but a separate practical cap prevents a valid
    /// target from authorizing arbitrary AX work. `Int(exactly:)` cannot trap on a rounded value.
    private static func attemptBudget(from current: Double, to target: Double) -> Int? {
        let requiredDistance = distance(current, target)
        guard requiredDistance.isFinite, requiredDistance > 0 else { return nil }
        let roundedDistance = requiredDistance.rounded(.up)
        guard let exactDistance = Int(exactly: roundedDistance) else { return nil }
        return min(exactDistance, maximumConvergenceWrites)
    }

    private static func distance(_ lhs: Double, _ rhs: Double) -> Double {
        abs(lhs - rhs)
    }

    private static func isSupportedTempoTarget(_ target: Double) -> Bool {
        guard target.isFinite, TransportDispatcher.supportedTempoRange.contains(target) else { return false }
        let multiplier = pow(10, Double(supportedTempoDecimalPlaces))
        let scaled = target * multiplier
        return scaled.isFinite && scaled.rounded(.toNearestOrAwayFromZero) == scaled
    }

    private static func crossedTarget(from current: Double, to next: Double, target: Double) -> Bool {
        (current < target && next > target) || (current > target && next < target)
    }

    private static func movesTowardTarget(from current: Double, to next: Double, target: Double) -> Bool {
        (current < target && next > current) || (current > target && next < current)
    }

    // MARK: - Locale and window resolution

    private static func requireMeasuredLocale(
        runtime: AXLogicProElements.Runtime,
        localeIdentifier: String?
    ) throws {
        let observed = localeIdentifier ?? AXLogicProElements.logicUILocaleIdentifier(runtime: runtime) ?? "unknown"
        guard MeasuredLocale.isMeasured(observed) else {
            throw ReadRefusal.unmeasuredLocale(observed)
        }
    }

    private static func menuItemIsEnabled(_ item: AXUIElement, runtime: AXHelpers.Runtime) -> Bool {
        let enabled: Bool? = AXHelpers.getAttribute(item, kAXEnabledAttribute, runtime: runtime)
        return enabled ?? false
    }

    private static func findTempoListWindow(
        runtime: AXLogicProElements.Runtime
    ) throws -> AXUIElement? {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else { return nil }
        guard let windows: [AXUIElement] = try attribute(
            app,
            kAXWindowsAttribute as String,
            site: "Tempo List window discovery AXWindows",
            runtime: runtime.ax
        ) else {
            return nil
        }
        var candidates: [AXUIElement] = []
        for window in windows {
            let tables: AXHelpers.Census
            switch AXHelpers.censusDescendantResult(
                of: window,
                role: kAXTableRole as String,
                maxDepth: 12,
                runtime: runtime.ax
            ) {
            case let .success(observed):
                tables = observed
            case let .failure(error):
                throw axReadFailed(site: "Tempo List window table census", status: error)
            }
            guard tables.candidates == 1 else { continue }

            let counts = try localizedCensus(
                of: window,
                labels: AXLocalePolicy.tempoListNumberOfItemsLabel,
                site: "Tempo List window item-count census",
                runtime: runtime.ax
            )
            guard counts.candidates == 1 else { continue }
            candidates.append(window)
        }
        return candidates.count == 1 ? candidates[0] : nil
    }
}
