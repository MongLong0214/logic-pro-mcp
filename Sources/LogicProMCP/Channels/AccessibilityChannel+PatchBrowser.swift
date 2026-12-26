import ApplicationServices
import Foundation

/// Logic 13's Browser, as far as loading one patch needs it.
///
/// Measured on 13.0 (7801), ko: View > Browser shows an AXTable of every patch. A text written to the search
/// field filters once the field gets AXConfirm; it then stands in the panel as a button described with that
/// text, and pressing the button takes the filter away. About 1000 rows can remain, sorted by Logic's own relevance:
/// the exact name was mostly among the first 14, once at 471, and for a few patches not there at all. AXSelected on the row loads the patch on the selected track while "replace on selection" is on, and
/// the track takes the patch's name, unless the user named it: then the track keeps his name, and only the
/// Setting button of its channel strip shows the patch. A row shows no folder.
struct PatchBrowser {
    let panel: AXUIElement, table: AXUIElement, field: AXUIElement, replaceSwitch: AXUIElement
    private let runtime: AXHelpers.Runtime

    static let replaceIdentifier = "replaceOnSelectionButton"
    static let clearFiltersIdentifier = "xmark.circle.fill"
    private static let lists: Set<String> = [kAXTableRole as String, kAXBrowserRole as String, kAXOutlineRole as String, kAXListRole as String]

    /// Elements below `root`, without entering a list: the Browser's table alone has thousands of rows.
    static func elements(below root: AXUIElement, depth: Int = 12, runtime: AXHelpers.Runtime) -> [AXUIElement] {
        guard depth > 0 else { return [] }
        return AXHelpers.getChildren(root, runtime: runtime).flatMap { child -> [AXUIElement] in
            lists.contains(AXHelpers.getRole(child, runtime: runtime) ?? "") ? [child]
                : [child] + elements(below: child, depth: depth - 1, runtime: runtime)
        }
    }

    static func number(_ element: AXUIElement, runtime: AXHelpers.Runtime) -> Int? {
        (AXHelpers.getAttribute(element, kAXValueAttribute as String, runtime: runtime) as NSNumber?)?.intValue
    }

    /// The open panel: the group that holds the replace switch, with its search field and its table.
    init?(in window: AXUIElement, runtime: AXHelpers.Runtime) {
        guard let toggle = Self.elements(below: window, runtime: runtime).first(where: { AXHelpers.getIdentifier($0, runtime: runtime) == Self.replaceIdentifier }),
              let panel: AXUIElement = AXHelpers.getAttribute(toggle, kAXParentAttribute as String, runtime: runtime),
              let field = AXHelpers.getChildren(panel, runtime: runtime).first(where: { AXHelpers.getRole($0, runtime: runtime) == kAXTextFieldRole as String }),
              let table = Self.elements(below: panel, runtime: runtime).first(where: { AXHelpers.getRole($0, runtime: runtime) == kAXTableRole as String }) else { return nil }
        self.panel = panel; self.table = table; self.field = field; replaceSwitch = toggle; self.runtime = runtime
    }

    var rows: [AXUIElement] { AXHelpers.getAttribute(table, kAXRowsAttribute as String, runtime: runtime) ?? [] }
    var replaces: Bool? { Self.number(replaceSwitch, runtime: runtime).map { $0 == 1 } }
    var searchText: String? { AXHelpers.getAttribute(field, kAXValueAttribute as String, runtime: runtime) }
    /// The button that stands for a confirmed search.
    func filterButtons(_ text: String) -> [AXUIElement] {
        buttons.filter { AXHelpers.getDescription($0, runtime: runtime) == text }
    }
    var isFiltered: Bool { buttons.contains { AXHelpers.getIdentifier($0, runtime: runtime) == Self.clearFiltersIdentifier } }
    private var buttons: [AXUIElement] {
        Self.elements(below: panel, runtime: runtime).filter { AXHelpers.getRole($0, runtime: runtime) == kAXButtonRole as String }
    }

    /// The text Logic shows as the row's name: the static text of one of its cells.
    func name(of row: AXUIElement) -> String? {
        for cell in AXHelpers.getChildren(row, runtime: runtime) {
            for child in AXHelpers.getChildren(cell, runtime: runtime) where AXHelpers.getRole(child, runtime: runtime) == kAXStaticTextRole as String {
                if let text: String = AXHelpers.getAttribute(child, kAXValueAttribute as String, runtime: runtime), !text.isEmpty { return text }
            }
        }
        return nil
    }
}

extension AccessibilityChannel {
    /// Loads one patch on one software instrument track by selecting its row in Logic's Browser. No click.
    ///
    /// The proof is read on the track, never in the Browser: its name became the patch's, or the Setting button of
    /// its strip now names the patch and did not before. A search the user typed, his filters, and whether the
    /// Browser was open are left as they were found.
    static func setTrackInstrument(
        params: [String: String],
        library: () throws -> LibraryRoot,
        runtime: AXLogicProElements.Runtime = .production,
        instrument: (String) -> Bool? = { name in
            switch AXLogicProElements.inspectorStripReading(expectedName: name) {
            case .type(.softwareInstrument), .instrumentFamily: true
            case .type: false
            case .undetermined: nil
            }
        },
        stripButtons: (String) -> [String]? = { AXLogicProElements.inspectorStripButtons(expectedName: $0) },
        seconds: Double = 10
    ) async -> ChannelResult {
        let operation = "track.set_instrument"
        let started = ProcessInfo.processInfo.systemUptime
        func mark(_ phase: String) {
            let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            Log.info("patch_browser ms=\(ms) \(phase)", subsystem: "ax")
        }
        var path = params["path"] ?? ""
        if path.isEmpty {
            guard let category = params["category"], !category.isEmpty, let preset = params["preset"], !preset.isEmpty else {
                return .error("Missing path or (category+preset) for track.set_instrument")
            }
            path = category + "/" + preset
        }
        guard let parts = LibraryAccessor.parsePath(path), parts.count >= 2, let patch = parts.last else {
            return .error("Invalid 'path': must have at least 2 segments (e.g. 'Bass/Sub Bass' or 'Synthesizer/Bass/Acid Etched Bass')")
        }
        var extras: [String: Any] = ["operation": operation, "requested_path": path, "requested_patch_name": patch, "write_attempted": false]
        func refuse(_ error: HonestContract.FailureError, _ hint: String, _ more: [String: Any] = [:]) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: "\(operation): \(hint)", extras: extras.merging(more) { _, new in new }))
        }
        guard let index = params["index"].flatMap(Int.init), index >= 0, let track = params["name"], !track.isEmpty else {
            return refuse(.invalidParams, "needs 'index' and the track's name")
        }
        extras["track"] = index; extras["track_name"] = track

        // Which patch is meant is settled on disk, before Logic is touched.
        let root: LibraryRoot
        do { root = try library() } catch { return refuse(.readbackUnavailable, "Logic's patch folders could not be read, so the path could not be checked: \(error)") }
        let found = LibraryAccessor.resolvePath(path, in: root)
        guard found.exists else { return refuse(.pathNotInLibrary, "'\(path)' is not in Logic's patch folders", ["next_machine_action": "logic_tracks.scan_library"]) }
        guard found.kind == .leaf else { return refuse(.folderNotPreset, "'\(path)' is a folder, not a patch", ["next_machine_action": "logic_tracks.resolve_path"]) }
        var twins: [String] = []
        func collect(_ node: LibraryNode) { if node.kind == .leaf, node.name == patch { twins.append(node.path) }; node.children.forEach(collect) }
        collect(root.root)
        guard twins.count == 1 else {
            return refuse(.ambiguousTargetName, "\(twins.count) patches are named \"\(patch)\", and Logic's Browser does not show which folder a row is from",
                          ["patches_with_this_name": twins.count, "paths": Array(twins.prefix(10))])
        }

        if let refusal = textEditorFocusedRefusal(runtime: runtime, operation: operation, sendsNoKey: true) {
            return refuse(refusal.error, refusal.hint, refusal.extras)
        }
        guard !AXLogicProElements.dialogPresent(runtime: runtime) else { return refuse(.unsupportedState, "a dialog is open in Logic") }
        guard case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime) else { return refuse(.elementNotFound, "Logic's main window was not found") }
        guard let before = TrackRows(in: window, runtime: runtime) else { return refuse(.readbackUnavailable, "the track names and the selection could not be read") }
        if let (error, hint) = before.refusal(for: track, at: index) { return refuse(error, hint) }
        switch instrument(track) {
        case true?: break
        case false?: return refuse(.unsupportedTrackType, "\"\(track)\" is not a software instrument track")
        case nil: return refuse(.readbackUnavailable, "\"\(track)\" could not be read as a software instrument track in the inspector")
        }

        mark("target_verified")
        // The Browser, opened if it was closed.
        // Its item is looked up for every press: once its menu was opened, Logic changes the title with each press.
        func menuItem() -> AXUIElement? {
            for label in [AXLocalePolicy.browserMenuItem, AXLocalePolicy.showBrowserMenuItem, AXLocalePolicy.hideBrowserMenuItem] {
                if case .found(let item) = AXLogicProElements.menuItemRead(labelPath: [AXLocalePolicy.viewMenuBar, label], runtime: runtime) { return item }
            }
            return nil
        }
        // A press on an item that still reads disabled only refreshes its menu, so it is repeated once, and only
        // while the panel still reads as it did.
        func toggle(open: Bool) async -> Bool {
            for _ in 0..<2 {
                guard let item = menuItem() else { return false }
                _ = AXHelpers.performAction(item, kAXPressAction as String, runtime: runtime.ax)
                if await waitForEffect(2, { (PatchBrowser(in: window, runtime: runtime.ax) != nil) == open }) { return true }
            }
            return false
        }
        guard menuItem() != nil else { return refuse(.libraryPanelUnavailable, "View > Browser was not found") }
        let opened = PatchBrowser(in: window, runtime: runtime.ax) == nil
        if opened { _ = await toggle(open: true) }
        var opening: PatchBrowser?
        _ = await waitForEffect(5) {
            opening = PatchBrowser(in: window, runtime: runtime.ax)
            return opening.map { !$0.rows.isEmpty } == true
        }
        func close() async -> Bool {
            guard opened, PatchBrowser(in: window, runtime: runtime.ax) != nil else { return true }
            return await toggle(open: false)
        }
        guard let browser = opening, !browser.rows.isEmpty else {
            let closed = await close()
            return refuse(.libraryPanelUnavailable, "Logic's Browser did not show its list", ["browser_restored": closed])
        }
        guard browser.replaces == true else {
            let closed = await close()
            // Not switched here: it is the user's setting for the whole Browser, and off means that selecting a
            // patch must not replace his sound.
            return refuse(.unsupportedState, "the Browser's \"replace on selection\" is off or could not be read, and Logic then loads nothing when a patch is selected. Switch it on in the Browser", ["browser_restored": closed])
        }
        let typed = browser.searchText ?? ""
        guard browser.filterButtons(patch).isEmpty else {
            let closed = await close()
            return refuse(.unsupportedState, "the Browser is already filtered by \"\(patch)\"; remove that filter", ["browser_restored": closed])
        }
        let foreignFilter = browser.isFiltered

        mark("confirm_filter")
        // Search, exact row, last look at the track, one write.
        _ = AXHelpers.setAttribute(browser.field, kAXValueAttribute as String, patch as CFString, runtime: runtime.ax)
        _ = AXHelpers.performAction(browser.field, kAXConfirmAction as String, runtime: runtime.ax)
        func restore() async -> Bool {
            mark("restore_start")
            for filter in browser.filterButtons(patch) { _ = AXHelpers.performAction(filter, kAXPressAction as String, runtime: runtime.ax) }
            let removed = await waitForEffect(2) { browser.filterButtons(patch).isEmpty }
            if (browser.searchText ?? "") != typed { _ = AXHelpers.setAttribute(browser.field, kAXValueAttribute as String, typed as CFString, runtime: runtime.ax) }
            let text = (browser.searchText ?? "") == typed
            let closed = await close()
            mark("restore_end")
            return removed && text && closed
        }
        // A filter chip can appear before Logic replaces the previous results.
        // Both attempts share one budget. Never confirm the chip or select twice.
        let limit = ContinuousClock.now + .seconds(2)
        func searching() -> Bool {
            !Task.isCancelled && !AXHelpers.requestDeadlineReached && ContinuousClock.now < limit
        }
        let old = before.names[index]
        var shownBefore: Bool?
        var candidate: AXUIElement?
        var hitCount = 0
        var completeMiss = false
        for attempt in 1...2 {
            var rows: [AXUIElement] = []
            var previous = 0
            var hits: [Int] = []
            var scanned = 0
            let ready = await waitForEffect(2) {
                guard searching() else { return true }
                guard browser.filterButtons(patch).count == 1 else { previous = 0; return false }
                rows = browser.rows
                defer { previous = rows.count }
                // An active chip can briefly leave a short list with no
                // exact match. Wait for the hit before spending the retry.
                guard !rows.isEmpty, rows.count == previous else { return false }
                for position in rows.indices {
                    if position == 100 && !hits.isEmpty { break }
                    guard searching() else { return true }
                    if browser.name(of: rows[position]) == patch { hits.append(position) }
                    scanned += 1
                }
                completeMiss = hits.isEmpty
                return !hits.isEmpty || rows.count > 100
            }
            hitCount = hits.count
            mark("attempt=\(attempt) rows=\(rows.count) scanned=\(scanned) hits=\(hitCount) first=\(hits.first ?? -1)")
            guard ready, searching(), hitCount <= 1 else { break }
            guard let position = hits.first else { continue }
            func currentRow() -> AXUIElement? {
                guard searching(), browser.filterButtons(patch).count == 1, browser.replaces == true else { return nil }
                let current = browser.rows
                let name = current.indices.contains(position) ? browser.name(of: current[position]) : nil
                mark("rows=\(current.count) index=\(position) name=\(name ?? "<missing>")")
                guard current.count == rows.count, name == patch,
                      AXHelpers.getRole(current[position], runtime: runtime.ax) == kAXRowRole as String else { return nil }
                return current[position]
            }
            try? await Task.sleep(for: .milliseconds(50))
            guard currentRow() != nil else { continue }
            guard let last = TrackRows(in: window, runtime: runtime), last.names == before.names,
                  last.refusal(for: track, at: index) == nil else {
                let restored = await restore()
                return refuse(.targetIdentityMismatch, "the tracks or the selection changed while the Browser was read", ["browser_restored": restored])
            }
            shownBefore = stripButtons(old)?.contains(patch)
            mark("strip_read")
            if let fresh = currentRow(), searching() {
                candidate = fresh
                break
            }
        }
        guard let row = candidate else {
            let interrupted = Task.isCancelled || AXHelpers.requestDeadlineReached
            let expired = ContinuousClock.now >= limit
            mark("search_end interrupted=\(interrupted) limit=\(expired) complete_miss=\(completeMiss)")
            let restored = await restore()
            if interrupted || (expired && !completeMiss) {
                return refuse(.readbackUnavailable, "Patch search was interrupted", ["browser_restored": restored])
            }
            if hitCount == 1 {
                return refuse(.elementNotFound, "the row named \"\(patch)\" was gone before it could be selected", ["browser_restored": restored])
            }
            return refuse(hitCount == 0 ? .elementNotFound : .ambiguousTargetName,
                          hitCount == 0 ? "the Browser's search for \"\(patch)\" shows no row with exactly that name; Logic cuts its hits off at about 1000" + (foreignFilter ? "; a filter of yours is active in it" : "")
                              : "the Browser shows \(hitCount) rows named \"\(patch)\", and not which folder they are from",
                          ["browser_restored": restored, "patches_with_this_name": hitCount])
        }
        // Selection belongs to the Browser, not the track. Reselecting can acknowledge
        // without loading. A detour would add an undo step and could strand the wrong patch.
        if AXHelpers.getAttribute(row, kAXSelectedAttribute as String, runtime: runtime.ax) as Bool? == true {
            let restored = await restore()
            return refuse(.unsupportedState, "The Browser already selects this row, even across track changes. No patch load was attempted.",
                          ["browser_restored": restored, "row_already_selected": true, "safe_to_retry": false])
        }
        guard OperationTraceContext.claimDeadlineEffect("set_instrument", rejectTaskCancellationWithoutContext: true) else {
            let restored = await restore()
            return refuse(.cancelled, "the request ended before the patch was selected", ["browser_restored": restored])
        }
        let answered = AXHelpers.setAttribute(row, kAXSelectedAttribute as String, kCFBooleanTrue, runtime: runtime.ax)
        var after: TrackRows?, proof: String?
        let landed = await waitForEffect(seconds) {
            after = TrackRows(in: window, runtime: runtime)
            guard let names = after?.names, names.count == before.names.count, after?.selected == before.selected,
                  names.indices.allSatisfy({ $0 == index || names[$0] == before.names[$0] }), [old, patch].contains(names[index]) else { return false }
            if names[index] == patch, old != patch { proof = "track_name" }
            else if shownBefore == false, stripButtons(names[index])?.contains(patch) == true { proof = "channel_strip_setting" }
            return proof != nil
        }
        let restored = await restore()
        extras.merge(["write_attempted": true, "select_returned": answered, "via": "browser_row", "verify_source": proof ?? NSNull(),
                      "observed_patch_name": landed ? patch : NSNull(),
                      "observed_track_name": after.flatMap { $0.names.indices.contains(index) ? $0.names[index] : nil } ?? NSNull(),
                      "browser_restored": restored]) { _, new in new }
        if landed { return .success(HonestContract.encodeStateA(extras: extras)) }
        extras["safe_to_retry"] = false
        // The patch was on the strip before, so nothing on the track shows whether it was loaded again.
        if shownBefore == true { extras["note"] = "this patch was already loaded on the track, so nothing shows whether it was loaded again" }
        return .success(HonestContract.encodeStateB(reason: after == nil || shownBefore == nil ? .readbackUnavailable : shownBefore == true ? .noopUnobservable : .readbackMismatch, extras: extras))
    }
}
