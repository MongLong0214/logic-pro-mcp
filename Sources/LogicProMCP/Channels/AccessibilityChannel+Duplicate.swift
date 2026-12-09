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
/// every earlier region is still there, and each track gained exactly as many regions as it had
/// selected when Once was pressed.
extension AccessibilityChannel {
    enum DuplicateScope: String, CaseIterable, Sendable {
        case selection
        case allRegions = "all_regions"
    }

    /// A region as the duplicate check compares it: its track row and its bar span.
    struct DuplicateRegionKey: Hashable, Sendable {
        let trackIndex: Int
        let startBar: Int
        let endBar: Int
    }

    struct DuplicateObservation: Equatable, Sendable {
        let regions: [DuplicateRegionKey]
        let selected: [DuplicateRegionKey]
        /// Full-population evidence: the whole arrangement in view and every layout item read.
        let complete: Bool
        var regionCount: Int { regions.count }
        var selectedCount: Int { selected.count }

        init(regions: [DuplicateRegionKey], selected: [DuplicateRegionKey], complete: Bool) {
            self.regions = regions; self.selected = selected; self.complete = complete
        }

        init(from result: RegionEnumerationResult, selected: [SelectedRegionEventListReader.RegionIdentity]) {
            self.init(
                regions: result.regions.map { DuplicateRegionKey(trackIndex: $0.info.trackIndex, startBar: $0.info.startBar, endBar: $0.info.endBar) },
                selected: selected.map { DuplicateRegionKey(trackIndex: $0.trackIndex, startBar: $0.startBar, endBar: $0.endBar) },
                complete: result.coversWholePopulation
            )
        }
    }

    /// What Repeat > Once must add: per track, one new region for every repeated source on it, and
    /// every region that was there before still there. Nil when the after read matches.
    static func duplicateCopyMismatch(pressedWith: DuplicateObservation, after: DuplicateObservation) -> String? {
        var remaining: [DuplicateRegionKey: Int] = [:]
        for key in after.regions { remaining[key, default: 0] += 1 }
        for key in pressedWith.regions {
            guard let n = remaining[key], n > 0 else { return "source_region_missing_after_repeat" }
            remaining[key] = n - 1
        }
        var addedPerTrack: [Int: Int] = [:]
        for (key, n) in remaining where n > 0 { addedPerTrack[key.trackIndex, default: 0] += n }
        var expectedPerTrack: [Int: Int] = [:]
        for key in pressedWith.selected { expectedPerTrack[key.trackIndex, default: 0] += 1 }
        return addedPerTrack == expectedPerTrack ? nil : "copies_not_on_the_source_tracks"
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
        guard let after = afterSelectAll else { return nil }
        guard after.complete else { return "coverage_incomplete_after_select_all" }
        guard after.selectedCount == after.regionCount else { return "select_all_left_regions_unselected" }
        return nil
    }

    static func defaultDuplicateRegions(
        scope: DuplicateScope,
        runtime: AXLogicProElements.Runtime = .production,
        settle: @Sendable () async -> Void = { try? await Task.sleep(nanoseconds: 300_000_000) }
    ) async -> ChannelResult {
        // Total and selected come from ONE enumeration, so a count of two selected of two visible
        // cannot be paired with a different read that saw three.
        func observe() -> DuplicateObservation? {
            guard case .success(let result) = enumerateRegionItems(runtime: runtime),
                  let selection = selectedRegionObservation(from: result, runtime: runtime.ax) else { return nil }
            return DuplicateObservation(from: result, selected: selection.selected)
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
        func pressEnabled(_ item: AXUIElement?) -> Bool {
            guard let item else { return false }
            let enabled: Bool? = AXHelpers.getAttribute(item, kAXEnabledAttribute as String, runtime: runtime.ax)
            guard enabled == true else { return false }
            return AXHelpers.performAction(item, kAXPressAction, runtime: runtime.ax)
        }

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
            guard allRegionsGateFailure(before: before, afterSelectAll: nil) == nil else {
                return refuse(.readbackUnavailable,
                              "edit.duplicate all_regions: the arrangement is not completely in view, so the full region count cannot be read; nothing was selected or repeated",
                              ["regions_visible": before.regionCount, "coverage_complete": false])
            }
            let opened = await openEditMenu() != nil
            let selectAll = opened ? AXLogicProElements.menuItem(
                identifier: "selectAll:", inMenuBar: AXLocalePolicy.editMenuBar, runtime: runtime
            ) : nil
            guard pressEnabled(selectAll) else {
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

        var once: AXUIElement?
        if let edit = await openEditMenu(),
           let repeatItem = AXLocalePolicy.findMenuItem(under: edit, matching: AXLocalePolicy.editRepeatMenuItem, maxDepth: 2, runtime: runtime.ax),
           await openMenuAndConfirm(repeatItem, runtime: runtime) {
            once = AXLocalePolicy.findMenuItem(under: repeatItem, matching: AXLocalePolicy.editRepeatOnceMenuItem, maxDepth: 2, runtime: runtime.ax)
        }
        guard pressEnabled(once) else {
            AXMouseHelper.pressEscape()
            AXMouseHelper.pressEscape()
            var more: [String: Any] = ["repeat_once_item": once == nil ? "absent" : "disabled_or_press_refused",
                                       "selected_when_repeated": pressedWith.selectedCount]
            if scope == .allRegions { more["selection_changed"] = true }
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
