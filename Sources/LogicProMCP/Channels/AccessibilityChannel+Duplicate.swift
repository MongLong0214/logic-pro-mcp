import ApplicationServices
import Foundation

/// #1692: `edit.duplicate` on the selection or the entire arrangement, through Edit > Repeat > Once.
///
/// Repeat > Once is addressed by its measured labels (`editRepeatMenuItem`, `editRepeatOnceMenuItem`):
/// its identifier is the shared `localMenuItemAction:` and cannot name it. Every read and the press
/// are bound to the focused Arrange window, and the selection and window are read again with the
/// menu open, right before Once: if either changed, nothing is pressed.
///
/// The result is read back, not assumed: the regions before and after, each from one enumeration.
/// State A only when the arrangement was completely read each time, every earlier region is still
/// there, and each selected source has exactly one copy on its own track where Repeat lands it,
/// and nothing else was added.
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

    struct DuplicateObservation: Sendable {
        let regions: [DuplicateRegionKey]
        let selected: [DuplicateRegionKey]
        /// Full-population evidence: the whole arrangement in view and every layout item read.
        let complete: Bool
        /// The window's visible x range; nil when unread (then nothing counts as wholly in view).
        var visibleX: ClosedRange<Double>? = nil
        /// Set only by the bound, unscrollable Arrange-page read. A successful walk of
        /// visible children alone cannot certify regions that AX omitted altogether.
        var wholePageVerified = false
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
            // An unread frame is a range nothing fits in, so the wholly-in-view check fails closed.
            if let f = result.visibleFrame, !f.isEmpty { visibleX = Double(f.minX)...Double(f.maxX) } else { visibleX = -1 ... -1 }
        }

        /// The same regions and the same selection, as multisets: AX enumeration order is not
        /// identity (#1733 review, DUP-ORDER-REFUSAL).
        func sameScene(as other: DuplicateObservation) -> Bool {
            func sorted(_ keys: [DuplicateRegionKey]) -> [[Double]] {
                keys.map { [Double($0.trackIndex), Double($0.startBar), Double($0.endBar), $0.x, $0.width] }
                    .sorted { $0.lexicographicallyPrecedes($1) }
            }
            return complete == other.complete && sorted(regions) == sorted(other.regions)
                && sorted(selected) == sorted(other.selected)
        }

        /// The requested selection, including multiplicity. This is an expectation, never
        /// evidence of what Logic selected. Compare it to a fresh read before repeating.
        var selectingAll: Self {
            var expected = Self(regions: regions, selected: regions, complete: complete)
            expected.visibleX = visibleX
            expected.wholePageVerified = wholePageVerified
            return expected
        }

        func matchesAllRegions(of original: Self) -> Bool {
            complete && wholePageVerified && original.wholePageVerified && original.complete
                && !regions.isEmpty && visibleX == original.visibleX
                && sameScene(as: original.selectingAll)
        }

        /// Whether `key` lies wholly inside the window's visible x range.
        func whollyInView(_ key: DuplicateRegionKey) -> Bool {
            guard let visibleX else { return false }
            return visibleX.contains(key.x) && visibleX.contains(key.x + key.width)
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
    /// Copies are tied to sources by a one-to-one assignment over all candidates (augmenting paths),
    /// so the answer does not depend on the order AX lists the regions in (#1733 review, DUP-MATCH).
    static func duplicateCopyMismatch(pressedWith: DuplicateObservation, after: DuplicateObservation) -> String? {
        let tolerance = duplicateFrameTolerance
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) <= tolerance }
        guard let left = pressedWith.selected.map(\.x).min(),
              let right = pressedWith.selected.map({ $0.x + $0.width }).max() else { return "nothing_was_selected" }
        let offset = right - left
        // Each expectation: the regions that may satisfy it.
        let sources: [(DuplicateRegionKey) -> Bool] = pressedWith.regions.map { key in
            { $0.bars == key.bars && near($0.x, key.x) && near($0.width, key.width) }
        }
        let copies: [(DuplicateRegionKey) -> Bool] = pressedWith.selected.map { source in
            { $0.trackIndex == source.trackIndex && near($0.x, source.x + offset) && near($0.width, source.width) }
        }
        let expectations = sources + copies
        let candidates = expectations.map { accepts in after.regions.indices.filter { accepts(after.regions[$0]) } }
        var owner = [Int?](repeating: nil, count: after.regions.count)
        func assign(_ e: Int, _ seen: inout [Bool]) -> Bool {
            for r in candidates[e] where !seen[r] {
                seen[r] = true
                if owner[r] == nil || assign(owner[r]!, &seen) { owner[r] = e; return true }
            }
            return false
        }
        var unmatched: [Int] = []
        for e in expectations.indices {
            var seen = [Bool](repeating: false, count: after.regions.count)
            if !assign(e, &seen) { unmatched.append(e) }
        }
        if let first = unmatched.first {
            return first < sources.count ? "source_region_missing_after_repeat" : "copy_not_found_where_repeat_lands"
        }
        return after.regions.count == expectations.count ? nil : "unexpected_region_added"
    }

    /// The verdict, separated from AX so it can be tested on measured numbers.
    static func duplicateVerdict(
        scope: DuplicateScope,
        before: DuplicateObservation,
        pressedWith: DuplicateObservation,
        after: DuplicateObservation,
        pressStatus: String = "pressed"
    ) -> ChannelResult {
        var extras: [String: Any] = [
            "operation": "edit.duplicate",
            "scope": scope.rawValue,
            "regions_before": before.regionCount,
            "selected_when_repeated": pressedWith.selectedCount,
            "regions_after": after.regionCount,
            "verify_source": "arrange_region_tracks_and_spans",
            "write_attempted": true,
            "repeat_attempted": true,
            "press_status": pressStatus,
        ]
        if scope == .allRegions {
            guard pressedWith.matchesAllRegions(of: before), after.wholePageVerified,
                  after.visibleX == before.visibleX else {
                return .success(HonestContract.encodeStateB(
                    reason: .readbackUnavailable,
                    extras: extras.merging(["note": "could not confirm full Arrange coverage and selection"]) { a, _ in a }
                ))
            }
            extras["selected_before"] = before.selectedCount
        }
        guard before.complete, pressedWith.complete, after.complete else {
            return .success(HonestContract.encodeStateB(
                reason: .readbackUnavailable,
                extras: extras.merging(["note": "the arrangement was not completely read, so the regions cannot prove the duplicate"]) { a, _ in a }
            ))
        }
        // #1733 review, DUP-COVERAGE: State A needs every selected source and every copy positively
        // observed, wholly inside the window, before and after.
        if pressedWith.visibleX != nil || after.visibleX != nil {
            let left = pressedWith.selected.map(\.x).min() ?? 0
            let right = pressedWith.selected.map { $0.x + $0.width }.max() ?? 0
            let copies = pressedWith.selected.map { DuplicateRegionKey(trackIndex: $0.trackIndex, startBar: $0.startBar, endBar: $0.endBar, x: $0.x + right - left, width: $0.width) }
            guard pressedWith.selected.allSatisfy(pressedWith.whollyInView), copies.allSatisfy(after.whollyInView) else {
                return .success(HonestContract.encodeStateB(
                    reason: .readbackUnavailable,
                    extras: extras.merging(["note": "a selected region or its copy is not wholly in view, so it cannot be observed"]) { a, _ in a }
                ))
            }
        }
        if let mismatch = duplicateCopyMismatch(pressedWith: pressedWith, after: after) {
            extras["mismatch"] = mismatch
            extras["expected_regions_after"] = pressedWith.regionCount + pressedWith.selectedCount
            return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
        }
        return .success(HonestContract.encodeStateA(extras: extras))
    }

    /// What one native press did. `attempted` is set once the AX call is issued, whatever it
    /// answered: an action can apply after the caller's AX timeout (#1733 review, DUP-PRESS-STATUS).
    struct DuplicatePress: Sendable {
        var attempted = false
        var status = "not_pressed"
    }

    /// The native press, gated on the request still owning the moment: the server's deadline and
    /// this press choose one winner under the same lock (#1728 round 2).
    static func pressIfStillAuthorized(_ item: AXUIElement?, stage: String = "edit_duplicate_press", runtime: AXHelpers.Runtime,
                                       boundary: () -> Bool = { true }) -> DuplicatePress {
        guard let item, !Task.isCancelled else { return DuplicatePress(status: item == nil ? "absent" : "cancelled") }
        let enabled: Bool? = AXHelpers.getAttribute(item, kAXEnabledAttribute as String, runtime: runtime)
        guard enabled == true else { return DuplicatePress(status: "disabled") }
        // The last reads before the action: what the press would act on is still what was verified.
        guard boundary() else { return DuplicatePress(status: "scope_changed") }
        guard !Task.isCancelled,
              OperationTraceContext.claimDeadlineEffect(stage, rejectTaskCancellationWithoutContext: true) else {
            return DuplicatePress(status: "deadline_passed")
        }
        switch AXHelpers.performActionResult(item, kAXPressAction, runtime: runtime) {
        case .success: return DuplicatePress(attempted: true, status: "pressed")
        case .failure(let error): return DuplicatePress(attempted: true, status: error.diagnosticLabel)
        }
    }

    /// Whether `window` is the application's focused window, read live.
    static func isFocusedWindow(_ window: AXUIElement, runtime: AXLogicProElements.Runtime) -> Bool {
        guard let app = AXLogicProElements.appRoot(runtime: runtime),
              let focused: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedWindowAttribute, runtime: runtime.ax) else { return false }
        return CFEqual(focused, window)
    }

    static func defaultDuplicateRegions(
        scope: DuplicateScope,
        runtime: AXLogicProElements.Runtime = .production,
        settle: @Sendable () async -> Void = { try? await Task.sleep(nanoseconds: 300_000_000) }
    ) async -> ChannelResult {
        let all = scope == .allRegions
        var select = DuplicatePress()
        func refuse(_ error: HonestContract.FailureError, _ hint: String, _ more: [String: Any] = [:]) -> ChannelResult {
            var extras: [String: Any] = ["operation": "edit.duplicate", "scope": scope.rawValue,
                                         "write_attempted": select.attempted, "repeat_attempted": false]
            extras.merge(more) { _, b in b }
            if select.attempted {
                // Even an AX error can arrive after the selection changed. Do not retry it.
                extras["select_all_status"] = select.status
                extras["note"] = hint
                return .success(HonestContract.encodeStateB(
                    reason: error == .readbackMismatch ? .readbackMismatch : .readbackUnavailable, extras: extras
                ))
            }
            return .error(HonestContract.encodeStateC(error: error, hint: hint, extras: extras))
        }

        if !all { _ = ProcessUtils.Runtime.production.activateLogicPro() }
        guard let window = AXLogicProElements.mainWindow(runtime: runtime), isFocusedWindow(window, runtime: runtime) else {
            return refuse(.elementNotFound, "edit.duplicate: the Arrange window is not Logic's focused window")
        }
        let projectTitle = AXHelpers.getTitle(window, runtime: runtime.ax)
        let document = all ? (try? AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime).get()) : nil
        func stillBound() -> Bool {
            guard isFocusedWindow(window, runtime: runtime), let projectTitle,
                  AXHelpers.getTitle(window, runtime: runtime.ax) == projectTitle else { return false }
            guard all else { return true }
            guard let app = AXLogicProElements.appRoot(runtime: runtime),
                  AXHelpers.getAttribute(app, kAXFrontmostAttribute as String, runtime: runtime.ax) as Bool? == true,
                  case .success(let current) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime)
            else { return false }
            return current == document
        }
        // Total and selected come from ONE enumeration in the same focused project.
        func observe() -> DuplicateObservation? {
            guard stillBound(), case .success(let result) = enumerateRegionItems(
                runtime: runtime, requiringCompleteTraversal: true, requiringWholePage: all, in: window),
                  let selected = DuplicateObservation.selectedIndices(in: result, runtime: runtime.ax) else { return nil }
            var scene = DuplicateObservation(from: result, selectedIndices: selected, runtime: runtime.ax)
            guard stillBound(), !all || scene.complete else { return nil }
            scene.wholePageVerified = all
            return scene
        }
        guard let before = observe() else {
            return refuse(.readbackUnavailable, all
                ? "Focus the Tracks area, show hidden tracks, expand stacks and fit the entire timeline and all tracks in view"
                : "edit.duplicate could not read the arrangement's regions before writing")
        }
        guard before.regionCount > 0 else {
            return refuse(.elementNotFound, "edit.duplicate: the arrangement has no regions", ["regions_before": 0])
        }
        if all {
            guard let left = before.regions.map(\.x).min(),
                  let right = before.regions.map({ $0.x + $0.width }).max(),
                  before.visibleX?.contains(right + (right - left)) == true else {
                return refuse(.readbackUnavailable, "edit.duplicate needs room in view for every copy")
            }
        } else if before.selectedCount == 0 {
            return refuse(.elementNotFound, "edit.duplicate scope selection: no region is selected",
                          ["regions_before": before.regionCount, "selected_before": 0])
        }

        guard !Task.isCancelled,
              OperationTraceContext.claimDeadlineEffect("edit_duplicate_open_menu", rejectTaskCancellationWithoutContext: true) else {
            return refuse(.cancelled, "edit.duplicate was cancelled before Repeat > Once; nothing was opened or repeated")
        }
        let stillOwned: @Sendable () -> Bool = {
            !Task.isCancelled && OperationTraceContext.claimDeadlineEffect("edit_duplicate_menu", rejectTaskCancellationWithoutContext: true)
        }
        var editItem: AXUIElement?
        func openEdit() async -> AXUIElement? {
            guard stillOwned(), stillBound(), let bar = AXLogicProElements.getMenuBar(runtime: runtime),
                  let edit = AXLocalePolicy.findMenuBarItem(in: bar, matching: AXLocalePolicy.editMenuBar, runtime: runtime.ax),
                  await openMenuAndConfirm(edit, runtime: runtime, stillAuthorized: stillOwned) else { return nil }
            editItem = edit
            return edit
        }
        func closeOwnedMenu() {
            guard let editItem, let pid = runtime.logicProPID() else { return }
            for _ in 0..<2 {
                guard stillBound(), ProcessUtils.focusedApplicationPID() == pid,
                      AXHelpers.getChildren(editItem, runtime: runtime.ax).contains(where: {
                          AXHelpers.getRole($0, runtime: runtime.ax) == kAXMenuRole as String
                      }), !Task.isCancelled,
                      OperationTraceContext.claimDeadlineEffect("edit_duplicate_cleanup", rejectTaskCancellationWithoutContext: true)
                else { return }
                AXMouseHelper.pressEscape()
            }
        }
        if all && before.selectedCount != before.regionCount {
            guard await openEdit() != nil else {
                return refuse(.elementNotFound, "edit.duplicate could not open Edit to select regions")
            }
            let item = AXLogicProElements.menuItem(identifier: "selectAll:", inMenuBar: AXLocalePolicy.editMenuBar, runtime: runtime)
            select = pressIfStillAuthorized(item, stage: "edit_duplicate_select_all", runtime: runtime.ax) {
                guard let now = observe() else { return false }
                return now.visibleX == before.visibleX && now.sameScene(as: before)
            }
            guard select.attempted else {
                closeOwnedMenu()
                return refuse(.readbackUnavailable, "edit.duplicate could not select all regions", ["select_all_status": select.status])
            }
            guard select.status == "pressed" else {
                return refuse(.readbackUnavailable, "Select All was attempted without acknowledgement. Repeat was skipped.")
            }
            await settle()
            guard observe()?.matchesAllRegions(of: before) == true else {
                return refuse(.readbackMismatch, "Select All did not confirm every original region. Repeat was skipped.")
            }
        }
        func openOnce() async -> AXUIElement? {
            guard let edit = await openEdit(),
                  let repeatItem = AXLocalePolicy.findMenuItem(under: edit, matching: AXLocalePolicy.editRepeatMenuItem,
                                                               maxDepth: 2, runtime: runtime.ax),
                  await openMenuAndConfirm(repeatItem, runtime: runtime, stillAuthorized: stillOwned) else { return nil }
            return AXLocalePolicy.findMenuItem(under: repeatItem, matching: AXLocalePolicy.editRepeatOnceMenuItem,
                                               maxDepth: 2, runtime: runtime.ax)
        }
        var once = await openOnce()
        // On an initially empty selection the first menu can still show Once disabled
        // after AX confirms Select All. Refresh the menu once, before issuing any
        // Repeat action. A lost selection or deadline cannot authorize a new menu.
        if select.attempted, let leaf = once,
           AXHelpers.getAttribute(leaf, kAXEnabledAttribute as String, runtime: runtime.ax) as Bool? == false {
            closeOwnedMenu()
            await settle()
            guard stillOwned(), observe()?.matchesAllRegions(of: before) == true else {
                return refuse(.readbackMismatch, "edit.duplicate lost the verified selection before reopening Repeat")
            }
            once = await openOnce()
        }
        guard let once else {
            closeOwnedMenu()
            return refuse(.elementNotFound, "edit.duplicate: Edit > Repeat > Once was not found", ["repeat_once_item": "absent"])
        }
        // Keep the exact observation from the press boundary. Opening either menu can
        // change the selection even after a successful Select All.
        var verified: DuplicateObservation?
        let press = pressIfStillAuthorized(once, stage: "edit_duplicate_repeat_once", runtime: runtime.ax) {
            guard let now = observe(), all ? now.matchesAllRegions(of: before) : now.sameScene(as: before) else { return false }
            verified = now
            return true
        }
        guard press.attempted, let pressedWith = verified else {
            if press.status != "deadline_passed" && press.status != "cancelled" { closeOwnedMenu() }
            if press.status == "scope_changed" {
                return refuse(.readbackMismatch, "edit.duplicate: the project, the Arrange window or its selection changed at Repeat > Once; nothing was repeated")
            }
            return refuse(press.status == "deadline_passed" ? .cancelled : .elementNotFound,
                          "edit.duplicate: Edit > Repeat > Once was not pressed (\(press.status))",
                          ["repeat_once_item": press.status])
        }
        await settle()
        guard let after = observe() else {
            return .success(HonestContract.encodeStateB(
                reason: .readbackUnavailable,
                extras: ["operation": "edit.duplicate", "scope": scope.rawValue, "write_attempted": true, "repeat_attempted": true,
                         "regions_before": before.regionCount, "press_status": press.status]
            ))
        }
        let verdict = duplicateVerdict(scope: scope, before: before, pressedWith: pressedWith, after: after, pressStatus: press.status)
        // A reply the deadline already answered is not this result's to claim (DUP-LATE-UI).
        guard OperationTraceContext.claimDeadlineEffect("edit_duplicate_verdict", rejectTaskCancellationWithoutContext: true) else {
            return .success(HonestContract.encodeStateB(
                reason: .readbackUnavailable,
                extras: ["operation": "edit.duplicate", "scope": scope.rawValue, "write_attempted": true, "repeat_attempted": true,
                         "press_status": press.status, "note": "the request's deadline passed before the readback"]
            ))
        }
        return verdict
    }
}
