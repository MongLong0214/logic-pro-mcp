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
        case windowDiscoveryFailed(candidates: Int, census: [String])
        case headerUnavailable
        case tempoListWindowCustodyLost
        case tempoListMenuUnavailable
        case tempoListMenuDisabled
        case axReadFailed(site: String, status: AXHelpers.AXStatusError)
        /// Logic gave the rows, but every row was gone again when its cells were read, by each way there is.
        case rowsNeverStay(site: String, status: AXHelpers.AXStatusError)
        case tableMissing
        case tableAmbiguous(count: Int)
        case rowsUnavailable
        case rowShapeMismatch(row: Int, expectedCells: Int, actualCells: Int)
        case cellGroupMissing(row: Int, cell: Int)
        case cellDescriptionMissing(row: Int, cell: Int)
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
                return "Tempo List does not support Logic UI locale '\(locale)'."
            case .tempoListWindowUnavailable:
                return "Tempo List window is unavailable."
            case let .windowDiscoveryFailed(candidates, census):
                if candidates > 1 {
                    return "tempo_list_ambiguous candidates=\(candidates). " + census.joined(separator: ", ")
                }
                return "Tempo List window discovery found candidates=\(candidates). " + census.joined(separator: ", ")
            case .headerUnavailable:
                return "Tempo List AXHeader or its ordered column labels could not be verified."
            case .tempoListWindowCustodyLost:
                return "The chosen Tempo List window no longer belongs to the held current project."
            case .tempoListMenuUnavailable:
                return "Edit > Tempo > Show Tempo List is unavailable."
            case .tempoListMenuDisabled:
                return "Edit > Tempo > Show Tempo List is disabled."
            case let .axReadFailed(site, status):
                let name = status.symbolicName ?? "AX status"
                return "Tempo List AX read at \(site) failed with \(name) (\(status.diagnosticLabel))."
            case let .rowsNeverStay(site, status):
                return "Logic replaced the rows of the Tempo List each time they were read, for a whole second "
                    + "(\(site): \(status.symbolicName ?? "AX status") \(status.diagnosticLabel))."
            case .tableMissing:
                return "Tempo List table is unavailable."
            case let .tableAmbiguous(count):
                return "Tempo List table is ambiguous (\(count) candidates)."
            case .rowsUnavailable:
                return "Tempo List AXRows is unavailable."
            case let .rowShapeMismatch(row, expectedCells, actualCells):
                return "Tempo List row \(row) has \(actualCells) cells; expected \(expectedCells)."
            case let .cellGroupMissing(row, cell):
                return "Tempo List row \(row), cell \(cell) does not expose its AXGroup."
            case let .cellDescriptionMissing(row, cell):
                return "Tempo List row \(row), cell \(cell) has no AXGroup description."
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
                return "Tempo List item-count value '\(value)' has no leading count."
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
            if case .rowsNeverStay = self { return true }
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
                return "Tempo target \(target) is not a whole BPM in Logic's supported 5...990 range."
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
            case .tempoControlUnavailable:
                return "The Tempo List control could not be resolved for the requested digit step."
            case .axWriteFailed:
                return "Tempo List control action failed before a new value could be observed."
            case let .readFailed(refusal):
                return "Tempo List read failed: \(refusal.description)"
            case let .movedAway(previous, observed, target):
                return "Tempo write moved away from \(target): \(previous) became \(observed)."
            case let .crossedTarget(previous, observed, target):
                return "Tempo write crossed \(target): \(previous) became \(observed), so the measured walk is no longer authorized."
            case let .unmeasuredStep(previous, observed, target):
                return "Tempo write observed an unmeasured transition while targeting \(target): \(previous) became \(observed), outside the expected step."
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
                 .positionChanged, .unrelatedEventsChanged, .eventIndexOutOfRange:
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

    /// The index-only path retains its whole-BPM restriction.
    private static let supportedTempoDecimalPlaces = 0
    /// A practical cap even inside Logic's bounded tempo range; this is a mutation safety limit,
    /// not evidence that all valid distances can be driven in one request.
    private static let maximumConvergenceWrites = 64
    private static let convergenceDeadline: TimeInterval = 3.0
    /// These are limits, not a promise of convergence. The two-event observation in
    /// docs/observations/2026-12-12-tempo-list-control-readback.json includes a slower pair.
    private static let postWriteSettleDeadline: TimeInterval = 0.5
    private static let postWriteSettlePollMicros: useconds_t = 20_000
    private static let rowReplacementDeadline: TimeInterval = 1.0

    /// Opens the only measured Tempo-menu view. The caller can then pass the returned window to
    /// `read(in:localeIdentifier:runtime:)` or `setExistingTempo(...)`.
    @discardableResult
    static func openTempoList(
        runtime: AXLogicProElements.Runtime = .production,
        localeIdentifier: String? = nil
    ) throws -> AXUIElement {
        try requireSegmentFormat(runtime: runtime, localeIdentifier: localeIdentifier)
        guard let menuItem = AXLogicProElements.menuItem(
            labelPath: AXLocalePolicy.showTempoListMenuPath,
            runtime: runtime
        ) else {
            throw ReadRefusal.tempoListMenuUnavailable
        }
        guard menuItemIsEnabled(menuItem, runtime: runtime.ax) else {
            throw ReadRefusal.tempoListMenuDisabled
        }
        Press.once(menuItem, runtime: runtime.ax) // the window decides (#1991)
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
        try requireSegmentFormat(runtime: runtime, localeIdentifier: localeIdentifier)
        return try stableSnapshot(in: window, runtime: runtime.ax)
    }

    /// One reading, for the write path: its settle loop has the deadline and the retries.
    private static func readOnce(in window: AXUIElement, localeIdentifier: String?,
                                 runtime: AXLogicProElements.Runtime) throws -> Snapshot {
        try requireSegmentFormat(runtime: runtime, localeIdentifier: localeIdentifier)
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
        try requireSegmentFormat(runtime: runtime, localeIdentifier: localeIdentifier)
        guard let window = try findTempoListWindow(runtime: runtime, reportCensus: true) else {
            throw ReadRefusal.tempoListWindowUnavailable
        }
        // Validate the actual unique structural candidate; never hide a foreign
        // or ambiguous candidate by filtering it into another project reading.
        guard permittingWindow(window) else { throw ReadRefusal.tempoListWindowCustodyLost }
        let snapshot = try stableSnapshot(in: window, runtime: runtime.ax)
        guard permittingWindow(window) else { throw ReadRefusal.tempoListWindowCustodyLost }
        return snapshot
    }

    /// The Tempo List of a project with exactly one tempo event, open for this request.
    struct OpenedList {
        /// What moves the event's tempo by 0.1, 0.01 or 0.001 (place 1, 2, 3); rows are rebuilt after each write.
        /// Measured on Logic 13.0: 120 has seven digits and the fifth moves it by 0.1, 97 has six and the fourth does.
        /// With the tempo the same reading showed.
        let decimal: (Int) -> (element: AXUIElement, tempo: Double)?
        /// The event's tempo as the list shows it now: the project's tempo, which the control bar's need not be.
        let tempo: () -> Double?
        /// Puts the List Editors pane back as it was found.
        let restore: () -> Void
    }

    /// Shows the Tempo List of the main window when it is not shown already. Refuses a project with more tempo events:
    /// there the control bar takes a tempo that the map does not (Logic 13.0, 2026-12-23).
    static func openOnlyEvent(runtime: AXLogicProElements.Runtime = .production) throws -> OpenedList {
        var listIsOpen = false
        func only() throws -> (segments: [AXUIElement], tempo: Double)? {
            guard let window = try findTempoListWindow(runtime: runtime) else { return nil }
            listIsOpen = true
            let pass = try inventoryPass(in: window, endingAt: 0, runtime: runtime.ax)
            let count = pass.snapshot.events.count
            guard count < 2 else { throw WriteFailure.eventIndexOutOfRange(index: 0, count: count) }
            guard count == 1, let group = pass.tempoGroup,
                  let segments = tempoSegments(group, runtime: runtime.ax) else { return nil }
            return (segments, pass.snapshot.events[0].tempo)
        }
        /// The list as it is now, read again while a reading of it fails or its digits are gone.
        func current() -> (segments: [AXUIElement], tempo: Double)? {
            var found: (segments: [AXUIElement], tempo: Double)?
            _ = ReadbackPoll.until(bound: 1_000_000, step: 20_000, confirm: false) {
                do { found = try only() } catch { return error is WriteFailure }
                return found != nil
            }
            return found
        }
        func opened(_ restore: @escaping () -> Void) -> OpenedList {
            OpenedList(decimal: { place in ((try? only()) ?? nil).map { ($0.segments[$0.segments.count - 4 + place], $0.tempo) } },
                       tempo: { current()?.tempo }, restore: restore)
        }
        /// One answer from one complete reading; nil while the list is not there or still being built.
        var failure: Error = WriteFailure.tempoControlUnavailable
        func answer() throws -> Bool {
            do { return try only() != nil } catch let several as WriteFailure { throw several }
            catch let refusal as ReadRefusal {
                if case .windowDiscoveryFailed = refusal { throw refusal }
                failure = refusal
                return false
            } catch {
                failure = error
                return false
            }
        }
        if try answer() { return opened({}) }
        if listIsOpen {
            // It was found and one reading of it failed. Showing the tab as well would make two lists, and with
            // two none is read (v3.24.0 refused with candidates=2, S51-langs-ja2074).
            var again: Result<Bool, Error> = .success(false)
            _ = ReadbackPoll.until(bound: 1_000_000, step: 20_000, confirm: false) {
                again = Result { try answer() }
                if case .success(false) = again { return false }
                return true
            }
            guard try again.get() else { throw neverStayed(failure) }
            return opened({})
        }

        guard let restore = AXLogicProElements.showTempoTab(runtime: runtime) else {
            throw WriteFailure.tempoControlUnavailable
        }
        // Logic builds the table after the tab is on; a read in between fails and is repeated.
        var result: Result<Bool, Error> = .success(false)
        _ = ReadbackPoll.until(bound: 1_500_000, step: 30_000, confirm: false) {
            result = Result { try answer() }
            if case .success(false) = result { return false }
            return true
        }
        do {
            guard try result.get() else { throw failure }
        } catch {
            restore()
            throw error
        }
        return opened(restore)
    }

    /// Sets one existing event by row index and verifies the result.
    ///
    /// The original index-only path accepts whole BPM and walks one unit at a time.
    /// A caller holding the expected inventory can use the measured digit controls.
    /// Resolve each row afresh for both the forward and compensating walks.
    /// Task cancellation stops before the next forward write or success return. An already accepted
    /// owned step is still reconciled through the bounded rollback; cancellation never suppresses
    /// compensation for a write this request proved it made.
    ///
    /// `convergenceDeadlineOverride` exists so a test can decide WHICH bound it is measuring in
    /// both the forward walk and any rollback. It replaces the overall convergence interval and
    /// each per-write settle interval together; otherwise the production 0.5 s settle cap remains
    /// a hidden third race even after a test pushes the overall deadline out. With the override
    /// absent, both paths retain the 0.5 s per-write bound.
    static func setExistingTempo(
        at index: Int,
        to target: Double,
        in window: AXUIElement,
        localeIdentifier: String? = nil,
        convergenceDeadlineOverride: TimeInterval? = nil,
        expectedEvents: [Event]? = nil,
        permitsAction: (Snapshot) -> Bool = { _ in true },
        clock: Clock = .system,
        runtime: AXLogicProElements.Runtime = .production
    ) -> WriteOutcome {
        let segmentFormat: String
        do {
            segmentFormat = try requireSegmentFormat(runtime: runtime, localeIdentifier: localeIdentifier)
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

        let digitWalk = expectedEvents != nil
        guard digitWalk ? TransportDispatcher.supportedTempoRange.contains(target) : isSupportedTempoTarget(target) else {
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

        let initial: Event
        let initialPositionMatches: Int
        let unrelatedEvents: [UnrelatedEventWitness]
        do {
            let snapshot = try read(in: window, localeIdentifier: localeIdentifier, runtime: runtime)
            guard snapshot.events.indices.contains(index) else {
                return .refused(
                    failure: .eventIndexOutOfRange(index: index, count: snapshot.events.count),
                    forward: .none,
                    rollback: .notNeeded(writes: 0, finalObserved: nil)
                )
            }
            if let expectedEvents, snapshot.events != expectedEvents {
                throw ReadRefusal.eventContentChanged
            }
            initial = snapshot.events[index]
            initialPositionMatches = positionMatchCount(
                initial.position,
                in: snapshot.events
            )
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

        guard initialPositionMatches == 1 else {
            return .refused(
                failure: .ambiguousPosition(
                    position: initial.position,
                    matches: initialPositionMatches
                ),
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

        guard digitWalk ? reachable(target, from: initial.tempo) : isSupportedTempoTarget(initial.tempo) else {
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
            from: initial,
            to: target,
            expectedUnrelatedEvents: unrelatedEvents,
            in: window,
            localeIdentifier: localeIdentifier,
            segmentFormat: segmentFormat,
            runtime: runtime,
            deadline: clock.now().addingTimeInterval(convergenceDeadlineOverride ?? convergenceDeadline),
            postWriteSettleInterval: convergenceDeadlineOverride ?? postWriteSettleDeadline,
            digitWalk: digitWalk,
            permitsAction: permitsAction,
            observesCancellation: true,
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
                    initial: initial,
                    expectedUnrelatedEvents: unrelatedEvents,
                    in: window,
                    localeIdentifier: localeIdentifier,
                    segmentFormat: segmentFormat,
                    runtime: runtime,
                    convergenceDeadlineOverride: convergenceDeadlineOverride,
                    clock: clock,
                    digitWalk: digitWalk,
                    permitsAction: permitsAction,
                    fallbackObserved: receipt.finalObserved
                )
            }
            return .refused(failure: failure, forward: receipt, rollback: rollback)
        }
    }

    // MARK: - Fresh inventory

    private struct Inventory {
        let snapshot: Snapshot
        /// The tempo of the row asked for, which was read last. It is good for the very next calls only:
        /// any other read can cost it its life (#2074).
        let tempoGroup: AXUIElement?
    }

    /// A row, or something in it, was gone when it was read: Logic replaces the rows after an edit and, once
    /// Project Settings was open, whenever a second program reads the list (LB-240). Nothing about the tempo is known then.
    private static func rowsWereReplaced(_ error: Error) -> Bool {
        guard case ReadRefusal.axReadFailed(let site, let status) = error else { return false }
        return status.raw == AXError.invalidUIElement.rawValue && (site.hasPrefix("row ") || site == "Tempo List AXRows")
    }

    private static func neverStayed(_ error: Error) -> Error {
        guard case ReadRefusal.axReadFailed(let site, let status) = error else { return error }
        return ReadRefusal.rowsNeverStay(site: site, status: status)
    }

    // The list can replace its rows between AXRows and AXCells. Discard
    // both passes together.
    private static func stableSnapshot(in window: AXUIElement, runtime: AXHelpers.Runtime) throws -> Snapshot {
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while true {
            do {
                return try inventory(in: window, runtime: runtime).snapshot
            } catch let failure as ReadRefusal {
                guard rowsWereReplaced(failure), !Task.isCancelled else { throw failure }
                guard ContinuousClock.now < deadline else { throw neverStayed(failure) }
                usleep(40_000)
            }
        }
    }

    private static func inventory(
        in window: AXUIElement,
        endingAt target: Int? = nil,
        runtime: AXHelpers.Runtime
    ) throws -> Inventory {
        let first = try inventoryPass(in: window, runtime: runtime)
        let second = try inventoryPass(in: window, endingAt: target, runtime: runtime)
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
        endingAt target: Int? = nil,
        runtime: AXHelpers.Runtime
    ) throws -> Inventory {
        let table = try tempoListTable(in: window, runtime: runtime)
        // The count walks the whole window, so it comes before the rows: a row is gone as soon as Logic replaces the
        // rows, for a second program that reads the list (LB-240) or, on macOS 27.3.1, without one (#2074).
        let count = try itemCount(in: window, runtime: runtime)
        let rows = try tempoListRows(in: table, runtime: runtime)
        var readings: [Int: RowReading] = [:]
        for index in rows.indices.filter({ $0 != target }) + rows.indices.filter({ $0 == target }) {
            readings[index] = try readRow(index, taken: rows[index], of: table, runtime: runtime)
        }
        let events = rows.indices.compactMap { readings[$0]?.event }
        guard count == events.count else {
            throw ReadRefusal.incompleteRead(
                reportedEventCount: count,
                observedRowCount: events.count
            )
        }
        return Inventory(snapshot: Snapshot(reportedEventCount: count, events: events),
                         tempoGroup: target.flatMap { readings[$0]?.tempoGroup })
    }

    private typealias RowReading = (event: Event, tempoGroup: AXUIElement)

    /// One row, read at once. When it is gone, the row in its place is taken afresh, and when that one has no
    /// cells either, the table is asked for them by column and row, which needs no row element.
    private static func readRow(
        _ index: Int, taken row: AXUIElement, of table: AXUIElement, runtime: AXHelpers.Runtime
    ) throws -> RowReading {
        func fromRow(_ row: AXUIElement) throws -> RowReading {
            let cells = try directChildren(
                of: row, withRole: kAXCellRole as String, site: "row \(index) AXCells", runtime: runtime
            )
            return try readCells(row: index, count: cells.count, runtime: runtime) { cells[$0] }
        }
        do { return try fromRow(row) } catch let refusal where rowGaveNoCells(refusal) {}
        do {
            let rows = try tempoListRows(in: table, runtime: runtime)
            guard rows.indices.contains(index) else {
                throw ReadRefusal.incompleteRead(reportedEventCount: index + 1, observedRowCount: rows.count)
            }
            return try fromRow(rows[index])
        } catch let refusal where rowGaveNoCells(refusal) {
            guard case .success = AXHelpers.cell(ofTable: table, column: 0, row: index, runtime: runtime) else { throw refusal }
            return try readCells(row: index, count: 3, runtime: runtime) { column in
                switch AXHelpers.cell(ofTable: table, column: column, row: index, runtime: runtime) {
                case .success(let cell): return cell
                case .failure(let status):
                    throw axReadFailed(site: "row \(index) cell \(column) by column and row", status: status)
                }
            }
        }
    }

    private static func readCells(
        row index: Int, count: Int, runtime: AXHelpers.Runtime, cell: (Int) throws -> AXUIElement
    ) throws -> RowReading {
        guard count == 3 else {
            throw ReadRefusal.rowShapeMismatch(row: index, expectedCells: 3, actualCells: count)
        }
        let position = try groupDescription(in: cell(0), row: index, cellIndex: 0, runtime: runtime)
        let smpte = try groupDescription(in: cell(2), row: index, cellIndex: 2, runtime: runtime)
        // The tempo comes last: its group is what a write goes on from.
        let tempoGroup = try group(in: cell(1), row: index, cellIndex: 1, runtime: runtime)
        let tempoDescription = try description(of: tempoGroup, row: index, cell: 1, runtime: runtime)
        // French Logic writes a decimal comma here. The supported range stops at 990, so no digits are
        // grouped and a comma can only be the decimal separator; a second separator still fails the parse.
        guard let tempo = Double(tempoDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                  .replacingOccurrences(of: ",", with: ".")),
              tempo.isFinite,
              TransportDispatcher.supportedTempoRange.contains(tempo) else {
            throw ReadRefusal.invalidTempo(row: index, description: tempoDescription)
        }
        return (Event(position: position, tempo: tempo, smpte: smpte), tempoGroup)
    }

    private static func rowGaveNoCells(_ error: Error) -> Bool {
        if case ReadRefusal.rowShapeMismatch(_, _, actualCells: 0) = error { return true }
        return rowsWereReplaced(error)
    }

    // LB-191: the Tracks window's Event List has the same table and count witnesses.
    // Read AXHeader in display order, including on fresh inventories after a row rebuild.
    private static func hasTempoColumns(_ table: AXUIElement, runtime: AXHelpers.Runtime) throws -> Bool {
        guard let header: AXUIElement = try attribute(table, kAXHeaderAttribute as String,
                site: "Tempo List AXHeader", runtime: runtime) else { throw ReadRefusal.headerUnavailable }
        let columns: [AXUIElement]
        switch AXHelpers.childrenResult(header, runtime: runtime) {
        case .success(let children): columns = children
        case .failure(let error): throw axReadFailed(site: "Tempo List AXHeader children", status: error)
        }
        guard !columns.isEmpty else { throw ReadRefusal.headerUnavailable }
        let expected = AXLocalePolicy.tempoListColumns
        guard columns.count == expected.count else { return false }
        var matches = true
        for (column, label) in zip(columns, expected) {
            var text: String? = try attribute(column, kAXTitleAttribute as String,
                site: "Tempo List AXHeader title", runtime: runtime)
            if text?.isEmpty != false {
                text = try attribute(column, kAXDescriptionAttribute as String,
                    site: "Tempo List AXHeader description", runtime: runtime)
            }
            guard let text, !text.isEmpty else { throw ReadRefusal.headerUnavailable }
            if !label.matches(text, mode: .exactStrict) { matches = false }
        }
        return matches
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
            runtime: runtime, leafRoles: AXHelpers.contentTableRoles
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
        guard try hasTempoColumns(table, runtime: runtime) else { throw ReadRefusal.headerUnavailable }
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

    private static func groupDescription(
        in cell: AXUIElement,
        row: Int,
        cellIndex: Int,
        runtime: AXHelpers.Runtime
    ) throws -> String {
        let valueGroup = try group(in: cell, row: row, cellIndex: cellIndex, runtime: runtime)
        return try description(of: valueGroup, row: row, cell: cellIndex, runtime: runtime)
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
        guard let count = leadingASCIIInteger(in: value) else {
            throw ReadRefusal.invalidItemCount(value)
        }
        return count
    }

    /// French Logic writes a decimal comma here. The supported range stops at 990, so no digits are
    /// grouped and a comma can only be the decimal separator; a second separator still fails the parse.
    static func shownTempo(_ description: String) -> Double? {
        #if DEBUG
        LanguageTrace.parses("tempo", description)
        #endif
        return Double(description.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: "."))
    }

    static func leadingASCIIInteger(in value: String) -> Int? {
        #if DEBUG
        LanguageTrace.parses("tempoListItemCount", value)
        #endif
        let digits = value.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return nil }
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
            outsideContentTables: true, runtime: runtime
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
            runtime: runtime, leafRoles: AXHelpers.contentTableRoles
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

    // The last four sliders move units through thousandths. The preceding slider
    // moves ten BPM (2026-12-12-tempo-list-control-readback, LB-132).
    private static func tempoControl(_ group: AXUIElement, step: Int, tempo: Double,
                                     digitWalk: Bool, segmentFormat: String, runtime: AXHelpers.Runtime) -> AXUIElement? {
        guard let segments = tempoSegments(group, format: segmentFormat, runtime: runtime),
              segments.count == (digitWalk ? String(Int(tempo)).count + 4 : 7),
              let offset = [1, 10, 100, 1000, 10000].firstIndex(of: abs(step)) else { return nil }
        return segments[segments.count - 1 - offset]
    }

    static func tempoSegments(_ group: AXUIElement, format: String? = nil,
                              runtime: AXHelpers.Runtime) -> [AXUIElement]? {
        guard case .success(let children) = AXHelpers.childrenResult(group, runtime: runtime),
              (5...7).contains(children.count) else { return nil }
        // The control-bar fallback has no locale argument. Still require one format for every digit.
        var formats = (format.map { [$0] } ?? AXLocalePolicy.tempoListSegment.labels).map(AXLocalePolicy.plain)
        for (index, child) in children.enumerated() {
            guard AXHelpers.getRole(child, runtime: runtime) == kAXSliderRole as String,
                  let label = AXHelpers.getDescription(child, runtime: runtime).map(AXLocalePolicy.plain)
            else { return nil }
            formats.removeAll { $0.replacingOccurrences(of: "%ld", with: String(index)) != label }
            guard !formats.isEmpty else { return nil }
        }
        return children
    }

    private static func converge(
        at index: Int,
        from initial: Event,
        to target: Double,
        expectedUnrelatedEvents: [UnrelatedEventWitness],
        in window: AXUIElement,
        localeIdentifier: String?,
        segmentFormat: String,
        runtime: AXLogicProElements.Runtime,
        deadline: Date,
        postWriteSettleInterval: TimeInterval,
        digitWalk: Bool,
        permitsAction: (Snapshot) -> Bool,
        observesCancellation: Bool,
        clock: Clock
    ) -> Convergence {
        guard let budget = digitWalk ? maximumConvergenceWrites : attemptBudget(from: initial.tempo, to: target) else {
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

        /// Rows replaced before a write cost only a new reading. The time starts again with every write.
        var rowsUntil = clock.now().addingTimeInterval(rowReplacementDeadline)
        func readRowsAgain() -> Bool {
            guard clock.now() < min(deadline, rowsUntil) else { return false }
            clock.sleep(postWriteSettlePollMicros)
            return true
        }

        var steps = 0
        while steps < budget {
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
            do {
                fresh = try inventory(in: window, endingAt: digitWalk ? nil : index, runtime: runtime.ax)
            } catch let refusal as ReadRefusal {
                if rowsWereReplaced(refusal), readRowsAgain() { continue }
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
            let positionMatches = positionMatchCount(
                freshEvent.position,
                in: fresh.snapshot.events
            )
            guard positionMatches == 1 else {
                return .failure(
                    .ambiguousPosition(
                        position: freshEvent.position,
                        matches: positionMatches
                    ),
                    receipt: receipt(finalObserved: freshEvent.tempo)
                )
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
            current = freshEvent
            if current.tempo == target {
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
            let step = digitWalk
                ? AccessibilityChannel.tempoStep(from: ticks(current.tempo) / 10, to: ticks(target) / 10)
                : (target > current.tempo ? 1000 : -1000)
            guard let step else {
                return .failure(.tempoControlUnavailable, receipt: receipt(finalObserved: current.tempo))
            }
            let expected = Double(ticks(current.tempo) + 10 * step) / 10_000
            guard permitsAction(fresh.snapshot) else {
                return .failure(.readFailed(.tempoListWindowCustodyLost), receipt: receipt(finalObserved: current.tempo))
            }
            // The permission of a digit walk reads windows, so the list is read once more after it, the event's row
            // last. It must show the same events, and its slider is the next element that is touched.
            let boundControl: AXUIElement
            do {
                let final = digitWalk ? try inventory(in: window, endingAt: index, runtime: runtime.ax) : fresh
                guard final.snapshot == fresh.snapshot else { throw ReadRefusal.eventContentChanged }
                guard let group = final.tempoGroup,
                      let slider = tempoControl(group, step: step, tempo: current.tempo, digitWalk: digitWalk,
                                                segmentFormat: segmentFormat, runtime: runtime.ax) else {
                    throw WriteFailure.tempoControlUnavailable
                }
                boundControl = slider
            } catch {
                if rowsWereReplaced(error) || error as? WriteFailure == .tempoControlUnavailable, readRowsAgain() { continue }
                return .failure(.tempoControlUnavailable, receipt: receipt(finalObserved: current.tempo))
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
            let action = target > current.tempo ? kAXIncrementAction : kAXDecrementAction
            steps += 1
            rowsUntil = clock.now().addingTimeInterval(rowReplacementDeadline)
            let previousAttempts = attempts
            let acknowledgement = AXHelpers.performActionResult(boundControl, action, runtime: runtime.ax,
                onAdmission: { attempts += 1 })
            guard attempts > previousAttempts else {
                return .failure(.deadlineExceeded(observed: current.tempo, target: target),
                                receipt: receipt(finalObserved: current.tempo))
            }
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
            let settleDeadline = min(deadline, clock.now().addingTimeInterval(postWriteSettleInterval))
            switch settleEvent(
                at: index,
                expectedPosition: initial.position,
                after: current,
                toward: target,
                expectedUnrelatedEvents: expectedUnrelatedEvents,
                in: window,
                localeIdentifier: localeIdentifier,
                runtime: runtime,
                deadline: settleDeadline,
                digitWalk: digitWalk,
                clock: clock
            ) {
            case let .success(observed, late):
                if case .failure(let error) = acknowledgement {
                    return .unresolved(.actionUnconfirmed(error), receipt: receipt(finalObserved: observed.tempo))
                }
                if late {
                    // The old value was corroborated first, so this one can be a late render or
                    // another edit. It may finish the walk but never authorizes another action.
                    guard !digitWalk, observed.tempo == target, observed.tempo == expected,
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
                if lastObserved != current.tempo && lastObserved != expected {
                    return .unresolved(
                        .unmeasuredStep(previous: current.tempo, observed: lastObserved, target: target),
                        receipt: receipt(finalObserved: lastObserved)
                    )
                }
                return .unresolved(failure, receipt: receipt(finalObserved: lastObserved))
            }
            guard digitWalk ? next.tempo == expected : distance(current.tempo, next.tempo) == 1 else {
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
        expectedUnrelatedEvents: [UnrelatedEventWitness],
        in window: AXUIElement,
        localeIdentifier: String?,
        runtime: AXLogicProElements.Runtime,
        deadline: Date,
        digitWalk: Bool,
        clock: Clock
    ) -> SettleOutcome {
        var corroborationCandidate: Event?
        var lastObservedTempo = current.tempo
        var late = false
        var firstPoll = true
        while clock.now() < deadline {
            do {
                let reread = try readOnce(
                    in: window,
                    localeIdentifier: localeIdentifier,
                    runtime: runtime
                )
                guard reread.events.indices.contains(index) else {
                    return .failure(
                        .eventIndexOutOfRange(index: index, count: reread.events.count),
                        lastObserved: lastObservedTempo
                    )
                }
                let observed = reread.events[index]
                lastObservedTempo = observed.tempo
                let positionMatches = positionMatchCount(
                    observed.position,
                    in: reread.events
                )
                guard positionMatches == 1 else {
                    return .failure(
                        .ambiguousPosition(
                            position: observed.position,
                            matches: positionMatches
                        ),
                        lastObserved: observed.tempo
                    )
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
                // Logic can return several identical pre-action snapshots during a rebuild.
                // Only a changed value seen twice can complete this step. Both reads started before
                // the deadline, so a corroborated value counts even if the read itself ended after it.
                if observed.tempo == current.tempo, corroborationCandidate == observed { late = true }
                if observed.tempo != current.tempo, corroborationCandidate == observed {
                    return .success(observed, late: late)
                }
                corroborationCandidate = observed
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
            // LB-132 saw stale or rebuilding rows for up to 89 ms. Pay that delay
            // only if the first read didn't show a change. A changed row still
            // needs a second independent inventory at the normal poll interval.
            let rebuilding = corroborationCandidate == nil || corroborationCandidate?.tempo == current.tempo
            let delay: useconds_t = digitWalk && firstPoll && rebuilding ? 90_000 : postWriteSettlePollMicros
            firstPoll = false
            if clock.now() < deadline { clock.sleep(delay) }
        }
        // An unchanged reading at the deadline can still be a late render, so it never proves no effect.
        return .failure(
            .deadlineExceeded(observed: lastObservedTempo, target: target),
            lastObserved: lastObservedTempo
        )
    }

    private static func rollbackToInitialTempo(
        at index: Int,
        initial: Event,
        expectedUnrelatedEvents: [UnrelatedEventWitness],
        in window: AXUIElement,
        localeIdentifier: String?,
        segmentFormat: String,
        runtime: AXLogicProElements.Runtime,
        convergenceDeadlineOverride: TimeInterval?,
        clock: Clock,
        digitWalk: Bool,
        permitsAction: (Snapshot) -> Bool,
        fallbackObserved: Double?
    ) -> RollbackOutcome {
        let current: Event
        let observedUnrelatedEvents: [UnrelatedEventWitness]
        do {
            let snapshot = try readOnce(
                in: window,
                localeIdentifier: localeIdentifier,
                runtime: runtime
            )
            guard snapshot.events.indices.contains(index) else {
                return .failed(
                    failure: .eventIndexOutOfRange(index: index, count: snapshot.events.count),
                    writes: 0,
                    finalObserved: fallbackObserved
                )
            }
            current = snapshot.events[index]
            let positionMatches = positionMatchCount(
                current.position,
                in: snapshot.events
            )
            guard positionMatches == 1 else {
                return .failed(
                    failure: .ambiguousPosition(
                        position: current.position,
                        matches: positionMatches
                    ),
                    writes: 0,
                    finalObserved: current.tempo
                )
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
            from: current,
            to: initial.tempo,
            expectedUnrelatedEvents: expectedUnrelatedEvents,
            in: window,
            localeIdentifier: localeIdentifier,
            segmentFormat: segmentFormat,
            runtime: runtime,
            deadline: clock.now().addingTimeInterval(convergenceDeadlineOverride ?? convergenceDeadline),
            postWriteSettleInterval: convergenceDeadlineOverride ?? postWriteSettleDeadline,
            // Forward cancellation has already won. Compensation remains bounded by the same
            // deadline/budget and must observe its real result instead of being skipped.
            digitWalk: digitWalk,
            permitsAction: permitsAction,
            observesCancellation: false,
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

    private static func positionMatchCount(_ position: String, in events: [Event]) -> Int {
        events.reduce(into: 0) { count, event in
            if event.position == position { count += 1 }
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

    @discardableResult
    private static func requireSegmentFormat(
        runtime: AXLogicProElements.Runtime,
        localeIdentifier: String?
    ) throws -> String {
        let observed = localeIdentifier ?? AXLogicProElements.logicUILocaleIdentifier(runtime: runtime) ?? "unknown"
        // Generated tables also carry bare language aliases. Only accept a full menu identity.
        guard AXLocalePolicy.topLevelMenuTitlesByLocale.contains(where: { $0.locale == observed }),
              let format = AXLocaleValues.tempoListSegment[observed] else {
            throw ReadRefusal.unmeasuredLocale(observed)
        }
        return format
    }

    private static func menuItemIsEnabled(_ item: AXUIElement, runtime: AXHelpers.Runtime) -> Bool {
        let enabled: Bool? = AXHelpers.getAttribute(item, kAXEnabledAttribute, runtime: runtime)
        return enabled ?? false
    }

    private static func findTempoListWindow(
        runtime: AXLogicProElements.Runtime,
        reportCensus: Bool = false
    ) throws -> AXUIElement? {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else {
            if reportCensus { throw ReadRefusal.windowDiscoveryFailed(candidates: 0, census: ["app root unavailable"]) }
            return nil
        }
        guard let windows: [AXUIElement] = try attribute(
            app,
            kAXWindowsAttribute as String,
            site: "Tempo List window discovery AXWindows",
            runtime: runtime.ax
        ) else {
            if reportCensus { throw ReadRefusal.windowDiscoveryFailed(candidates: 0, census: ["AXWindows unavailable"]) }
            return nil
        }
        var candidates: [AXUIElement] = []
        var census: [String] = []
        for (index, window) in windows.enumerated() {
            if AXHelpers.windowRoleReadsAsHelpTag(window, runtime: runtime.ax) { continue }
            let tables: AXHelpers.Census
            switch AXHelpers.censusDescendantResult(
                of: window,
                role: kAXTableRole as String,
                maxDepth: 12,
                runtime: runtime.ax, leafRoles: AXHelpers.contentTableRoles
            ) {
            case let .success(observed):
                tables = observed
            case let .failure(error):
                throw axReadFailed(site: "Tempo List window table census", status: error)
            }
            if reportCensus { census.append("window[\(index)] tables=\(tables.candidates)") }
            guard tables.candidates == 1 else { continue }

            let counts = try localizedCensus(
                of: window,
                labels: AXLocalePolicy.tempoListNumberOfItemsLabel,
                site: "Tempo List window item-count census",
                runtime: runtime.ax
            )
            if reportCensus { census[census.count - 1] += " countLabels=\(counts.candidates)" }
            guard counts.candidates == 1, let table = tables.element else { continue }
            let isTempo = try hasTempoColumns(table, runtime: runtime.ax)
            if reportCensus { census[census.count - 1] += " tempoColumns=\(isTempo)" }
            if isTempo { candidates.append(window) }
        }
        if candidates.count > 1 || (reportCensus && candidates.isEmpty) {
            throw ReadRefusal.windowDiscoveryFailed(candidates: candidates.count, census: census)
        }
        return candidates.count == 1 ? candidates[0] : nil
    }
}

extension TempoMapAX {
    // List values have four places, but the finest measured action changes ten ticks.
    private static func ticks(_ value: Double) -> Int { Int((value * 10_000).rounded()) }

    private static func reachable(_ value: Double, from initial: Double) -> Bool {
        TransportDispatcher.supportedTempoRange.contains(value) &&
            Double(ticks(value)) / 10_000 == value &&
            Double(ticks(initial)) / 10_000 == initial &&
            ticks(value) % 10 == ticks(initial) % 10
    }

    struct Edit: Codable, Sendable {
        let path: String
        let generation: String
        let position: String
        let events: [Event]
        let bpm: Double
        let confirmed: Bool

        var index: Int? {
            let positions = events.map { event in
                event.position.split(whereSeparator: { $0.isWhitespace }).map({ Int($0) })
            }
            guard confirmed, !generation.isEmpty, path.hasPrefix("/"), path.hasSuffix(".logicx"),
                  positions.allSatisfy({ $0.count == 4 && !$0.contains(nil) }),
                  Set(positions).count == events.count,
                  let index = events.firstIndex(where: { $0.position == position }),
                  bpm.isFinite, TransportDispatcher.supportedTempoRange.contains(events[index].tempo)
            else { return nil }
            return index
        }
    }

    static func apply(_ edit: Edit, runtime: AXLogicProElements.Runtime,
                      holding: (AXUIElement) -> Bool) throws -> ChannelResult {
        try requireSegmentFormat(runtime: runtime, localeIdentifier: nil)
        guard let window = try findTempoListWindow(runtime: runtime), holding(window) else {
            throw ReadRefusal.tempoListWindowUnavailable
        }
        return try apply(edit, in: window, runtime: runtime, clean: {
            guard AccessibilityChannel.observeTempoModal(runtime: runtime).refusalLabel == nil,
                  let current = try? findTempoListWindow(runtime: runtime),
                  CFEqual(current, window) else { return false }
            return holding(window)
        })
    }

    static func apply(_ edit: Edit, in window: AXUIElement, runtime: AXLogicProElements.Runtime,
                      localeIdentifier: String? = nil, clock: Clock = .system,
                      clean: () -> Bool) throws -> ChannelResult {
        guard let index = edit.index else { throw ReadRefusal.eventContentChanged }
        let segmentFormat = try requireSegmentFormat(runtime: runtime, localeIdentifier: localeIdentifier)
        let before = edit.events
        let target = edit.bpm
        let initial = before[index].tempo
        // Only subsequent SMPTE positions are derived from this change.
        func matches(_ rows: [Event], tempo: Double) -> Bool {
            guard rows.count == before.count else { return false }
            return rows.indices.allSatisfy { i in
                rows[i].position == before[i].position &&
                    rows[i].tempo == (i == index ? tempo : before[i].tempo) &&
                    (i > index || rows[i].smpte == before[i].smpte)
            }
        }
        func reread() throws -> [Event] {
            let rows = try read(in: window, localeIdentifier: localeIdentifier, runtime: runtime).events
            guard clean() else { throw ReadRefusal.tempoListWindowCustodyLost }
            return rows
        }
        guard try reread() == before else { throw ReadRefusal.eventContentChanged }
        guard reachable(target, from: initial) else {
            let offset = ticks(initial) % 10
            let first = 50_000 + offset
            let last = first + (9_900_000 - first) / 10 * 10
            let clamped = min(max(target, Double(first) / 10_000), Double(last) / 10_000)
            let lower = first + (Int((clamped * 10_000).rounded(.down)) - first) / 10 * 10
            let neighbours: [Double]
            if target != clamped {
                neighbours = [clamped]
            } else {
                neighbours = [lower, lower + 10].map { Double($0) / 10_000 }
            }
            return .error(HonestContract.encodeStateC(error: .invalidParams,
                hint: "The Tempo List moves by 0.001 BPM at finest within 5–990 BPM. The fourth decimal is preserved.",
                extras: ["requested": target, "initial": initial, "reachable_neighbors": neighbours,
                         "verified": false, "write_attempted": false]))
        }
        // A long request must not start an edit that cannot possibly fit its action budget.
        var value = ticks(initial) / 10
        var required = 0
        while let step = AccessibilityChannel.tempoStep(from: value, to: ticks(target) / 10) {
            required += 1
            value += step
        }
        if required > maximumConvergenceWrites {
            return .error(HonestContract.encodeStateC(error: .unsupportedState,
                hint: "The measured digit path requires \(required) actions. The safety limit is 64 per walk.",
                extras: ["requested": target, "initial": initial, "verified": false, "write_attempted": false]))
        }
        func permits(_ snapshot: Snapshot) -> Bool {
            matches(snapshot.events, tempo: snapshot.events[index].tempo) && clean()
        }
        let outcome = setExistingTempo(at: index, to: target, in: window, localeIdentifier: localeIdentifier,
            expectedEvents: before, permitsAction: permits, clock: clock, runtime: runtime)

        // No thrown error after dispatch may reach the preflight/no-write handler.
        func failure(_ hint: String, attempts: Int, rollback: String) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: .axWriteFailed, hint: hint,
                extras: ["operation": "project.set_tempo_event", "verified": false, "write_attempted": attempts > 0,
                         "attempts": attempts, "safe_to_retry": false, "rollback": rollback]))
        }
        switch outcome {
        case .alreadyAtTarget:
            guard !Task.isCancelled, (try? reread()) == before else {
                return failure("Tempo changed before verification.", attempts: 0, rollback: "not_needed")
            }
            return .success(HonestContract.encodeStateA(extras: ["requested": target, "observed": initial,
                "unchanged": true, "write_attempted": false, "attempts": 0]))
        case let .unresolved(reason, receipt):
            return failure(reason.description, attempts: receipt.attempts, rollback: "unresolved")
        case let .refused(reason, receipt, rollback):
            let status: String
            switch rollback {
            case .notNeeded: status = "not_needed"
            case .failed: status = "failed"
            case .restored: status = (try? reread()) == before ? "restored" : "unverified"
            }
            return failure(reason.description, attempts: receipt.attempts, rollback: status)
        case let .converged(_, _, writes):
            // The write is confirmed by now. Only a reading that failed while Logic rebuilds the list is repeated;
            // other values and a lost window are not.
            var last = Result { try reread() }
            let until = clock.now().addingTimeInterval(1.5)
            while case .failure(let error as ReadRefusal) = last, error.isTransientDuringRebuild,
                  !Task.isCancelled, clock.now() < until {
                clock.sleep(postWriteSettlePollMicros)
                last = Result { try reread() }
            }
            guard let rows = try? last.get(), matches(rows, tempo: target), !Task.isCancelled else {
                var reason = ""
                if case .failure(let error) = last { reason = " (\(error))" }
                // A transient custody failure can clear. Only the original project and
                // exact last owned value may authorize compensation.
                let compensation = rollbackToInitialTempo(at: index, initial: before[index],
                    expectedUnrelatedEvents: unrelatedEventWitnesses(in: before, excluding: index),
                    in: window, localeIdentifier: localeIdentifier, segmentFormat: segmentFormat, runtime: runtime,
                    convergenceDeadlineOverride: nil, clock: clock, digitWalk: true,
                    permitsAction: permits, fallbackObserved: target)
                if case .restored = compensation, (try? reread()) == before {
                    return failure("Final verification failed\(reason). The original map was restored.", attempts: writes,
                                   rollback: "restored")
                }
                return failure("Could not confirm the committed Tempo List.", attempts: writes, rollback: "unresolved")
            }
            let inverse = Edit(path: edit.path, generation: edit.generation, position: edit.position, events: rows, bpm: initial, confirmed: true)
            guard let bytes = try? JSONEncoder().encode(inverse),
                  let params = try? JSONSerialization.jsonObject(with: bytes) else {
                return failure("Could not encode the inverse.", attempts: writes, rollback: "unresolved")
            }
            return .success(HonestContract.encodeStateA(extras: [
                "operation": "project.set_tempo_event", "write_attempted": true, "attempts": writes,
                "initial": initial, "requested": target, "observed": rows[index].tempo,
                "position": edit.position, "coverage": "partial", "inverse": params,
            ]))
        }
    }
}
