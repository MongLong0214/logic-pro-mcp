@preconcurrency import ApplicationServices
import Foundation

/// `bounce_in_place` and `normalize`: Logic's own menu item, its own sheet, and the regions read afterwards.
///
/// Measured on Logic 13.0 (7801), ko, 2026-12-23: File > Bounce > Regions in Place opened its sheet 0.36 s after
/// AXPress, with Logic and with Finder in front, and OK gave a new track with the audio region 0.8 s later.
extension AccessibilityChannel {
    /// The sheet of the project window that has exactly one OK and one Cancel button.
    private static func confirmationSheet(_ window: AXUIElement, _ runtime: AXLogicProElements.Runtime) -> (sheet: AXUIElement, ok: AXUIElement, cancel: AXUIElement)? {
        let sheets = AXHelpers.getChildren(window, runtime: runtime.ax).filter { AXHelpers.getRole($0, runtime: runtime.ax) == kAXSheetRole as String }
        guard sheets.count == 1 else { return nil }
        let buttons = AXHelpers.findAllDescendants(of: sheets[0], role: kAXButtonRole as String, maxDepth: 4, runtime: runtime.ax)
        func named(_ label: AXLocalePolicy.LabelSet) -> AXUIElement? {
            let hits = buttons.filter { label.matches(AXHelpers.getTitle($0, runtime: runtime.ax)) }
            return hits.count == 1 ? hits[0] : nil
        }
        guard let ok = named(AXLocalePolicy.okButton), let cancel = named(AXLocalePolicy.cancelButton) else { return nil }
        return (sheets[0], ok, cancel)
    }

    static func bounceRegionsInPlace(runtime: AXLogicProElements.Runtime, seconds: Double = 20) async -> ChannelResult {
        let operation = "edit.bounce_in_place"
        func refuse(_ error: HonestContract.FailureError, _ hint: String, _ extras: [String: Any] = [:]) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: "\(operation) sent nothing: \(hint)",
                extras: ["operation": operation, "write_attempted": false].merging(extras) { _, new in new }))
        }
        guard !AXLogicProElements.dialogPresent(runtime: runtime) else { return refuse(.unsupportedState, "a dialog is open in Logic") }
        guard let window = AXLogicProElements.mainWindow(runtime: runtime) else { return refuse(.elementNotFound, "Logic's project window was not found") }
        guard let before = RegionScene(runtime) else {
            return refuse(.readbackUnavailable, "the regions and their selection could not be read completely. "
                + "A folded track stack hides its regions: expand it")
        }
        guard !before.selected.isEmpty else {
            return refuse(.elementNotFound, "no region is selected", ["regions_before": before.regions.count, "selected_before": 0])
        }
        guard case .found(let item) = AXLogicProElements.menuItemRead(labelPath: [
            AXLocalePolicy.fileMenuBar, AXLocalePolicy.bounceMenuItem, AXLocalePolicy.bounceRegionsInPlaceMenuItem,
        ], runtime: runtime) else { return refuse(.elementNotFound, "File > Bounce > Regions in Place was not found") }
        // A mark from before the region was selected makes the first press do nothing but refresh it. That happened with
        // Finder in front although the item read enabled, so the menu is always brought up to date first.
        guard await refreshMenu(of: item, runtime) else { return refuse(.unsupportedState, "Logic's File menu stayed open") }
        guard OperationTraceContext.claimDeadlineEffect("bounce_in_place", rejectTaskCancellationWithoutContext: true) else {
            return refuse(.cancelled, "the request ended before the menu item was pressed")
        }
        let answer = Press.once(item, runtime: runtime.ax)
        var extras: [String: Any] = ["operation": operation, "via": "file_menu_item", "write_attempted": true,
                                     "selected_before": before.selected.count, "regions_before": before.regions.count,
                                     "verify_source": "arrange_regions"]
        if let answer { extras["press_answer"] = answer }
        guard await waitForEffect(3, { confirmationSheet(window, runtime) != nil }), let opened = confirmationSheet(window, runtime) else {
            return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras.merging([
                "stage": "sheet", "dialog_open": AXLogicProElements.dialogPresent(runtime: runtime), "safe_to_retry": false,
            ]) { _, new in new }))
        }
        // The sheet keeps the settings of its last use; they are Logic's, and OK takes them as they stand.
        Press.once(opened.ok, runtime: runtime.ax)
        /// Regions that were not there. Logic mutes, leaves or deletes the source, as its sheet says, and a muted
        /// region reads under another name with the same bars on the same track: that one is not the bounce.
        func rendered(_ scene: RegionScene) -> [RegionScene.Region] {
            let gone = RegionScene.subtract(scene.regions, from: before.regions)
            return RegionScene.subtract(before.regions, from: scene.regions)
                .filter { new in !gone.contains { $0.track == new.track && $0.help == new.help } }
        }
        var after: RegionScene?
        let landed = await waitForEffect(seconds) {
            guard confirmationSheet(window, runtime) == nil, !AXLogicProElements.dialogPresent(runtime: runtime) else { return false }
            after = RegionScene(runtime)
            return after.map { !rendered($0).isEmpty } == true
        }
        extras["regions_after"] = after?.regions.count ?? NSNull()
        extras["new_regions"] = (after.map(rendered) ?? []).map { ["name": $0.name, "track": $0.track] as [String: Any] }
        if landed { return .success(HonestContract.encodeStateA(extras: extras)) }
        return .success(HonestContract.encodeStateB(reason: after == nil ? .readbackUnavailable : .readbackMismatch, extras: extras.merging([
            "dialog_open": AXLogicProElements.dialogPresent(runtime: runtime), "safe_to_retry": false,
        ]) { _, new in new }))
    }

    // MARK: - Normalize

    /// Functions > Normalize Region Gain in the Tracks area, applied with the settings its panel shows.
    ///
    /// Measured on Logic 13.0 (7801), ko, 2026-12-23: the menu's items exist once the menu was opened; the item then takes
    /// AXPress with the menu closed and opens a floating panel with Cancel and Apply, which closed 0.07 s after Apply. It is
    /// enabled only with an audio region selected. Logic shows the new gain nowhere the server reads, so the name of the
    /// step that Edit > Undo offers afterwards is the evidence.
    static func normalizeRegions(runtime: AXLogicProElements.Runtime, processRuntime: ProcessUtils.Runtime = .production) async -> ChannelResult {
        let operation = "edit.normalize"
        func refuse(_ error: HonestContract.FailureError, _ hint: String) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: "\(operation) sent nothing: \(hint)",
                extras: ["operation": operation, "write_attempted": false]))
        }
        guard !AXLogicProElements.dialogPresent(runtime: runtime) else { return refuse(.unsupportedState, "a dialog is open in Logic") }
        guard let scene = RegionScene(runtime), !scene.selected.isEmpty else {
            return refuse(.elementNotFound, "no region is selected, or the selection could not be read")
        }
        guard await acquireLogicFrontmost(processRuntime: processRuntime), focusTracksArea(runtime) != nil else {
            return refuse(.logicNotFrontmost, "Logic could not be brought to the front with the Tracks area focused")
        }
        guard let window = AXLogicProElements.mainWindow(runtime: runtime), let app = AXLogicProElements.appRoot(runtime: runtime),
              let button = functionsMenuButton(window, runtime) else {
            return refuse(.elementNotFound, "the Functions menu of the Tracks area was not found")
        }
        func menu() -> AXUIElement? {
            AXHelpers.getChildren(button, runtime: runtime.ax).first { AXHelpers.getRole($0, runtime: runtime.ax) == kAXMenuRole as String }
        }
        func item() -> AXUIElement? {
            let hits = menu().map { AXHelpers.getChildren($0, runtime: runtime.ax) }?.filter {
                AXLocalePolicy.normalizeRegionGainMenuItem.matches(AXHelpers.getTitle($0, runtime: runtime.ax))
            } ?? []
            return hits.count == 1 ? hits[0] : nil
        }
        // Opening the menu makes its items and brings their marks up to date; nothing is chosen in it.
        Press.once(button, runtime: runtime.ax)
        _ = await waitForEffect(2) { item() != nil }
        // Held from now on: a closed menu is no longer below its button, and the item still takes the press.
        let command = item()
        let enabled = command.flatMap { menuItemShownEnabled($0, runtime: runtime) }
        AXHelpers.$cleanupDeadline.withValue(AXHelpers.cleanupLimit()) {
            if let menu = menu() { _ = AXHelpers.performAction(menu, kAXCancelAction as String, runtime: runtime.ax) }
        }
        guard !AXHelpers.walkStopped else { return refuse(.readbackUnavailable, "Functions menu lookup interrupted") }
        guard let command else { return refuse(.elementNotFound, "Normalize Region Gain was not found in the Functions menu") }
        guard enabled == true else { return refuse(.unsupportedState, "Logic offers Normalize Region Gain only for audio regions, and none is selected") }
        func undoName() async -> String? {
            guard let undo = AXLogicProElements.menuItem(identifier: "undo:", inMenuBar: AXLocalePolicy.editMenuBar, runtime: runtime),
                  await refreshMenu(of: undo, runtime) else { return nil }
            return AXHelpers.getTitle(undo, runtime: runtime.ax)
        }
        func windows() -> [AXUIElement] { AXHelpers.getAttribute(app, kAXWindowsAttribute as String, runtime: runtime.ax) ?? [] }
        let undoBefore = await undoName(), known = windows()
        guard OperationTraceContext.claimDeadlineEffect("normalize", rejectTaskCancellationWithoutContext: true) else {
            return refuse(.cancelled, "the request ended before the menu item was pressed")
        }
        /// The new window with two buttons, one of them Cancel; the other one applies.
        func panel() -> (window: AXUIElement, apply: AXUIElement, settings: [String])? {
            for candidate in windows() where !known.contains(where: { CFEqual($0, candidate) }) {
                let buttons = AXHelpers.findAllDescendants(of: candidate, role: kAXButtonRole as String, maxDepth: 3, runtime: runtime.ax)
                    .filter { AXHelpers.getTitle($0, runtime: runtime.ax)?.isEmpty == false }
                let others = buttons.filter { !AXLocalePolicy.cancelButton.matches(AXHelpers.getTitle($0, runtime: runtime.ax)) }
                guard buttons.count == 2, others.count == 1 else { continue }
                let shown = [kAXPopUpButtonRole, kAXGroupRole].flatMap {
                    AXHelpers.findAllDescendants(of: candidate, role: $0 as String, maxDepth: 2, runtime: runtime.ax)
                }.compactMap { AXHelpers.getAttribute($0, kAXValueAttribute as String, runtime: runtime.ax) as String? }
                guard !AXHelpers.walkStopped else { return nil }
                return (candidate, others[0], shown)
            }
            return nil
        }
        Press.once(command, runtime: runtime.ax)
        _ = await waitForEffect(3) { panel() != nil }
        var extras: [String: Any] = ["operation": operation, "via": "functions_menu_item", "write_attempted": true,
                                     "selected_before": scene.selected.count, "verify_source": "undo_step_name"]
        guard let opened = panel(), !AXHelpers.walkStopped else {
            return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras.merging(["stage": "panel", "safe_to_retry": false]) { _, new in new }))
        }
        extras["panel_settings"] = opened.settings
        Press.once(opened.apply, runtime: runtime.ax)
        let closed = await waitForEffect(15) { !windows().contains { CFEqual($0, opened.window) } }
        let undoAfter = closed ? await undoName() : nil
        extras.merge(["panel_closed": closed, "undo_before": undoBefore ?? NSNull(), "undo_after": undoAfter ?? NSNull()]) { _, new in new }
        if closed, let undoBefore, let undoAfter, undoBefore != undoAfter { return .success(HonestContract.encodeStateA(extras: extras)) }
        return .success(HonestContract.encodeStateB(
            reason: .readbackUnavailable, extras: extras.merging(["safe_to_retry": false]) { _, new in new }))
    }

    /// The Tracks area's Functions menu. Open editors and lists have menus of the same name in their own areas, so the
    /// way goes up from the regions.
    private static func functionsMenuButton(_ window: AXUIElement, _ runtime: AXLogicProElements.Runtime) -> AXUIElement? {
        guard case .success(let content) = trackContent(in: window, runtime: runtime) else { return nil }
        var above: AXUIElement? = AXHelpers.getAttribute(content, kAXParentAttribute as String, runtime: runtime.ax)
        for _ in 0..<8 {
            guard let area = above, AXHelpers.getRole(area, runtime: runtime.ax) != kAXWindowRole as String else { return nil }
            let hits = AXHelpers.getChildren(area, runtime: runtime.ax)
                .filter { AXHelpers.getRole($0, runtime: runtime.ax) == kAXGroupRole as String }
                .flatMap { AXHelpers.findAllDescendants(of: $0, role: kAXMenuButtonRole as String, maxDepth: 2, runtime: runtime.ax) }
                .filter {
                    AXLocalePolicy.elementMatches($0, AXLocalePolicy.tracksFunctionsControl, runtime: runtime.ax)
                        || AXLocalePolicy.elementMatches($0, AXLocalePolicy.tracksFunctionsControlFullName, runtime: runtime.ax)
                }
            if hits.count == 1 { return hits[0] }
            above = AXHelpers.getAttribute(area, kAXParentAttribute as String, runtime: runtime.ax)
        }
        return nil
    }
}
