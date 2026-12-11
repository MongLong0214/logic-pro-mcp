import ApplicationServices
import Foundation

/// #1692: `edit.duplicate` with an explicit scope, through Edit > Repeat > Once.
///
/// `selection` repeats the regions already selected; `all_regions` first selects every region with
/// Edit > Select > All (identifier `selectAll:`, locale-free) and then repeats them. Repeat > Once is
/// addressed by its measured labels (`editRepeatMenuItem`, `editRepeatOnceMenuItem`): its identifier
/// is the shared `localMenuItemAction:` and cannot name it.
///
/// The result is read back, not assumed: the regions before and after, each from one enumeration.
/// State A only when the arrangement was completely read (every layout item classified) each time,
/// every earlier region is still there, and each source selected when Once was pressed has exactly
/// one copy on its own track where Repeat lands it, and nothing else was added.
extension AccessibilityChannel {
    enum DuplicateScope: String, CaseIterable, Sendable {
        case selection
        case allRegions = "all_regions"
    }

    /// A region as the duplicate check compares it: its track row, its bar span (whole bars, the
    /// help text's resolution) and its arrange frame (x and width in points). Bars identify a region
    /// across reads; the frame is precise enough to tie a copy to its source below a bar.
    struct DuplicateRegionKey: Hashable, Sendable {
        let trackIndex: Int
        let startBar: Int
        let endBar: Int
        var x: Double = -1
        var width: Double = -1
        var isRead: Bool { trackIndex >= 0 && startBar > 0 && endBar >= startBar && x >= 0 && width > 0 }
        var bars: [Int] { [trackIndex, startBar, endBar] }
    }

    /// Frames from one read agree within this many points.
    static let duplicateFrameTolerance = 2.0

    struct DuplicateObservation: Equatable, Sendable {
        let regions: [DuplicateRegionKey]
        let selected: [DuplicateRegionKey]
        /// Full-population evidence: the whole arrangement in view and every layout item read.
        let complete: Bool
        /// The hidden-track view is read and on: no track is out of the arrangement's view.
        var hiddenTracksShown: Bool = true
        var regionCount: Int { regions.count }
        var selectedCount: Int { selected.count }

        init(regions: [DuplicateRegionKey], selected: [DuplicateRegionKey], complete: Bool) {
            self.regions = regions; self.selected = selected; self.complete = complete
        }

        /// `selectedIndices` are positions in `result.regions`: the selected flag stays on the element
        /// that carried it, never re-attached by name and span to the first matching row.
        init(from result: RegionEnumerationResult, selectedIndices: [Int], runtime: AXHelpers.Runtime) {
            let regions = result.regions.map { entry -> DuplicateRegionKey in
                let position = AXHelpers.getPosition(entry.item, runtime: runtime)
                let size = AXHelpers.getSize(entry.item, runtime: runtime)
                return DuplicateRegionKey(trackIndex: entry.info.trackIndex, startBar: entry.info.startBar,
                                          endBar: entry.info.endBar,
                                          x: position.map { Double($0.x) } ?? -1, width: size.map { Double($0.width) } ?? -1)
            }
            let keys = selectedIndices.filter { regions.indices.contains($0) }.map { regions[$0] }
            self.init(
                regions: regions,
                selected: keys,
                // An unread track (-1), span (-1, -1) or frame is not an identity to compare copies by.
                complete: result.coversWholePopulation && keys.count == selectedIndices.count
                    && (regions + keys).allSatisfy(\.isRead)
            )
            hiddenTracksShown = result.hiddenTracksShown
        }

        /// Which of `result.regions` are selected, by index. Nil when a selected flag could not be read.
        static func selectedIndices(in result: RegionEnumerationResult, runtime: AXHelpers.Runtime) -> [Int]? {
            var indices: [Int] = []
            for (index, entry) in result.regions.enumerated() {
                let read: Result<NSNumber?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                    entry.item, kAXSelectedAttribute, runtime: runtime)
                switch read {
                case .success(.some(let flag)) where flag.boolValue: indices.append(index)
                case .success: continue
                case .failure(let error) where error.isDefinitiveAbsence: continue
                case .failure: return nil
                }
            }
            return indices
        }
    }

    /// What Repeat > Once must add, judged on frames: every region that was there before is still
    /// there (same track, bars and frame), and exactly one new region per repeated source, on the
    /// source's track, with the source's width, at the source's x moved by the selection's width
    /// (its first left edge to its last right edge: measured 2026-12-11, ko, 13.0, bars 1-2 and
    /// 2-3 repeated to 3-4 and 4-5). Nothing else may be added. Nil when the after read matches.
    static func duplicateCopyMismatch(pressedWith: DuplicateObservation, after: DuplicateObservation) -> String? {
        let tolerance = duplicateFrameTolerance
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) <= tolerance }
        var remaining = after.regions
        func take(_ matches: (DuplicateRegionKey) -> Bool) -> Bool {
            guard let i = remaining.firstIndex(where: matches) else { return false }
            remaining.remove(at: i); return true
        }
        for key in pressedWith.regions {
            guard take({ $0.bars == key.bars && near($0.x, key.x) && near($0.width, key.width) }) else {
                return "source_region_missing_after_repeat"
            }
        }
        guard let left = pressedWith.selected.map(\.x).min(),
              let right = pressedWith.selected.map({ $0.x + $0.width }).max() else { return "nothing_was_selected" }
        let offset = right - left
        for source in pressedWith.selected {
            guard take({ $0.trackIndex == source.trackIndex && near($0.x, source.x + offset) && near($0.width, source.width) }) else {
                return "copy_not_found_where_repeat_lands"
            }
        }
        return remaining.isEmpty ? nil : "unexpected_region_added"
    }

    /// The verdict, separated from AX so it can be tested on measured numbers.
    static func duplicateVerdict(
        scope: DuplicateScope,
        before: DuplicateObservation,
        pressedWith: DuplicateObservation,
        after: DuplicateObservation
    ) -> ChannelResult {
        var extras: [String: Any] = [
            "operation": "edit.duplicate",
            "scope": scope.rawValue,
            "regions_before": before.regionCount,
            "selected_when_repeated": pressedWith.selectedCount,
            "regions_after": after.regionCount,
            "verify_source": "arrange_region_tracks_and_spans",
            "write_attempted": true,
        ]
        guard before.complete, pressedWith.complete, after.complete else {
            return .success(HonestContract.encodeStateB(
                reason: .readbackUnavailable,
                extras: extras.merging(["note": "the arrangement was not completely read, so the regions cannot prove the duplicate"]) { a, _ in a }
            ))
        }
        if let mismatch = duplicateCopyMismatch(pressedWith: pressedWith, after: after) {
            extras["mismatch"] = mismatch
            extras["expected_regions_after"] = pressedWith.regionCount + pressedWith.selectedCount
            return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
        }
        return .success(HonestContract.encodeStateA(extras: extras))
    }

    /// The all_regions gates, kept pure so they can be tested on measured numbers: before Select All
    /// the arrangement must be completely read; after it, completely read again with every region
    /// selected. Nil means proceed.
    static func allRegionsGateFailure(before: DuplicateObservation, afterSelectAll: DuplicateObservation?) -> String? {
        guard before.complete else { return "coverage_incomplete_before_select_all" }
        // All regions means every track's: with hidden tracks not shown, a hidden track's regions are
        // outside both the count and Select All (#1728 round 2).
        guard before.hiddenTracksShown else { return "hidden_tracks_not_shown" }
        guard let after = afterSelectAll else { return nil }
        guard after.complete else { return "coverage_incomplete_after_select_all" }
        // Select All changes the selection only: the same regions must be read on both sides of it,
        // and every one of them selected. Two reads that each claim completeness but disagree on
        // the population prove neither.
        guard after.regions.map(\.bars).sorted(by: Self.barsOrder) == before.regions.map(\.bars).sorted(by: Self.barsOrder) else {
            return "population_changed_across_select_all"
        }
        guard after.selected.map(\.bars).sorted(by: Self.barsOrder) == after.regions.map(\.bars).sorted(by: Self.barsOrder) else {
            return "select_all_left_regions_unselected"
        }
        return nil
    }

    private static func barsOrder(_ a: [Int], _ b: [Int]) -> Bool { a.lexicographicallyPrecedes(b) }

    /// The native press, gated on the request still being live at the moment of the press: the
    /// server's deadline cancels this task, and a menu open that swallowed the cancellation must
    /// not be followed by a press (#1728 review, DUP-LATE-PRESS).
    static func pressIfStillAuthorized(_ item: AXUIElement?, stage: String = "edit_duplicate_press", runtime: AXHelpers.Runtime) -> Bool {
        guard let item, !Task.isCancelled else { return false }
        let enabled: Bool? = AXHelpers.getAttribute(item, kAXEnabledAttribute as String, runtime: runtime)
        // The server's deadline and this press choose one winner under the same lock; the task's
        // cancellation flag alone can still read false after the timeout reply (#1728 round 2).
        guard enabled == true, !Task.isCancelled,
              OperationTraceContext.claimDeadlineEffect(stage, rejectTaskCancellationWithoutContext: true) else { return false }
        return AXHelpers.performAction(item, kAXPressAction, runtime: runtime)
    }

    static func defaultDuplicateRegions(
        scope: DuplicateScope,
        runtime: AXLogicProElements.Runtime = .production,
        settle: @Sendable () async -> Void = { try? await Task.sleep(nanoseconds: 300_000_000) }
    ) async -> ChannelResult {
        // Total and selected come from ONE enumeration, so a count of two selected of two visible
        // cannot be paired with a different read that saw three.
        func observe() -> DuplicateObservation? {
            guard case .success(let result) = enumerateRegionItems(runtime: runtime, requiringCompleteTraversal: true),
                  let selected = DuplicateObservation.selectedIndices(in: result, runtime: runtime.ax) else { return nil }
            return DuplicateObservation(from: result, selectedIndices: selected, runtime: runtime.ax)
        }
        func refuse(_ error: HonestContract.FailureError, _ hint: String, _ more: [String: Any] = [:]) -> ChannelResult {
            .error(HonestContract.encodeStateC(
                error: error,
                hint: hint,
                extras: ["operation": "edit.duplicate", "scope": scope.rawValue, "write_attempted": false]
                    .merging(more) { _, b in b }
            ))
        }
        // Logic builds a menu's AXMenu child only once the menu has been opened (see
        // `defaultUndoOrRedo`), so the Edit menu is opened before anything in it is looked up. Until
        // then a lookup finds nothing, which the first live runs read as "not found" in ko and de.
        func openEditMenu() async -> AXUIElement? {
            guard let bar = AXLogicProElements.getMenuBar(runtime: runtime),
                  let edit = AXLocalePolicy.findMenuBarItem(in: bar, matching: AXLocalePolicy.editMenuBar, runtime: runtime.ax),
                  await openMenuAndConfirm(edit, runtime: runtime) else { return nil }
            return edit
        }
        func pressEnabled(_ item: AXUIElement?, _ stage: String) -> Bool { pressIfStillAuthorized(item, stage: stage, runtime: runtime.ax) }

        _ = ProcessUtils.Runtime.production.activateLogicPro()
        guard let before = observe() else {
            return refuse(.readbackUnavailable, "edit.duplicate could not read the arrangement's regions before writing")
        }
        guard before.regionCount > 0 else {
            return refuse(.elementNotFound, "edit.duplicate: the arrangement has no regions", ["regions_before": 0])
        }

        var pressedWith = before
        if scope == .allRegions {
            // "All regions" is a claim about the whole arrangement. When the read cannot cover it
            // (a header or region outside the window, a collapsed stack), nothing is pressed: the
            // count that would verify the copies would be a visible subset.
            if let gate = allRegionsGateFailure(before: before, afterSelectAll: nil) {
                return refuse(.readbackUnavailable,
                              gate == "hidden_tracks_not_shown"
                                  ? "edit.duplicate all_regions: hidden tracks are not shown, so their regions cannot be counted; show hidden tracks (H in the track header legend) and retry; nothing was selected or repeated"
                                  : "edit.duplicate all_regions: the arrangement is not completely in view, so the full region count cannot be read; nothing was selected or repeated",
                              ["regions_visible": before.regionCount, "coverage_complete": false, "gate": gate])
            }
            // The request may have expired while it read (the server's deadline cancels this task).
            guard !Task.isCancelled else {
                return refuse(.cancelled, "edit.duplicate was cancelled before Select All; nothing was selected or repeated")
            }
            let opened = await openEditMenu() != nil
            let selectAll = opened ? AXLogicProElements.menuItem(
                identifier: "selectAll:", inMenuBar: AXLocalePolicy.editMenuBar, runtime: runtime
            ) : nil
            guard pressEnabled(selectAll, "edit_duplicate_select_all") else {
                AXMouseHelper.pressEscape()
                return refuse(.elementNotFound, "edit.duplicate: Edit > Select > All was not found or not enabled")
            }
            await settle()
            guard let selected = observe() else {
                return refuse(.readbackUnavailable, "edit.duplicate could not read the selection after Select All",
                              ["write_attempted": true, "selection_changed": true])
            }
            guard allRegionsGateFailure(before: before, afterSelectAll: selected) == nil else {
                return .error(HonestContract.encodeStateC(
                    error: .readbackMismatch,
                    hint: "Select All left \(selected.selectedCount) of \(selected.regionCount) regions selected; nothing was repeated",
                    extras: ["operation": "edit.duplicate", "scope": scope.rawValue, "write_attempted": true,
                             "selection_changed": true, "repeat_attempted": false]
                ))
            }
            pressedWith = selected
        }
        guard pressedWith.selectedCount > 0 else {
            return refuse(.elementNotFound, "edit.duplicate scope selection: no region is selected",
                          ["regions_before": before.regionCount, "selected_before": 0])
        }

        // Select All may already have changed the selection; a refusal from here on says so.
        let selectionMore: [String: Any] = scope == .allRegions
            ? ["write_attempted": true, "selection_changed": true, "repeat_attempted": false] : [:]
        guard !Task.isCancelled else {
            return refuse(.cancelled, "edit.duplicate was cancelled before Repeat > Once; nothing was repeated", selectionMore)
        }
        var once: AXUIElement?
        if let edit = await openEditMenu(),
           let repeatItem = AXLocalePolicy.findMenuItem(under: edit, matching: AXLocalePolicy.editRepeatMenuItem, maxDepth: 2, runtime: runtime.ax),
           await openMenuAndConfirm(repeatItem, runtime: runtime) {
            once = AXLocalePolicy.findMenuItem(under: repeatItem, matching: AXLocalePolicy.editRepeatOnceMenuItem, maxDepth: 2, runtime: runtime.ax)
        }
        guard pressEnabled(once, "edit_duplicate_repeat_once") else {
            AXMouseHelper.pressEscape()
            AXMouseHelper.pressEscape()
            let more: [String: Any] = ["repeat_once_item": once == nil ? "absent" : "disabled_or_press_refused",
                                       "selected_when_repeated": pressedWith.selectedCount]
                .merging(selectionMore) { _, b in b }
            return refuse(.elementNotFound, "edit.duplicate: Edit > Repeat > Once was not found or not enabled", more)
        }
        await settle()
        guard let after = observe() else {
            return .success(HonestContract.encodeStateB(
                reason: .readbackUnavailable,
                extras: ["operation": "edit.duplicate", "scope": scope.rawValue, "write_attempted": true,
                         "regions_before": before.regionCount]
            ))
        }
        return duplicateVerdict(scope: scope, before: before, pressedWith: pressedWith, after: after)
    }
}
