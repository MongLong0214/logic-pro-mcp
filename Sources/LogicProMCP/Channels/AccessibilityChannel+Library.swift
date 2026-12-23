import ApplicationServices
import AppKit
import Foundation

/// Library surface (library.*, plugin.scan_presets): disk scan, path resolution, and the open Library's columns.
extension AccessibilityChannel {
    // MARK: - Library operations

    static let libraryListPanelUnavailableHint =
        "An exact open Library panel with readable inventory was not established; library.list terminated without reading another browser."

    static let libraryListLimit = 200

    static let pluginWindowUnavailableHint =
        "No focused plugin window with a Setting dropdown was available; plugin.scan_presets terminated without scanning."

    /// A list only reads: a pane it opened is closed again, and the keyboard focus Logic gives the patch table goes back.
    static func listLibrary(
        runtime: AXLogicProElements.Runtime = .production,
        activate: @escaping @Sendable () -> Bool = { true }
    ) async -> ChannelResult {
        let origin = markerListOrigin(runtime: runtime, listWasOpen: true)
        let closedBox = paneBox(.library, runtime: runtime).flatMap { isOn($0, runtime: runtime) == false ? $0 : nil }
        let result = await readLibraryList(runtime: runtime, activate: activate)
        return AXHelpers.$cleanupDeadline.withValue(AXHelpers.cleanupLimit()) {
            var facts: [String: Any] = [:]
            if let closedBox, isOn(closedBox, runtime: runtime) == true,
               reachPane(closedBox, to: false, runtime: runtime)?.reached != true {
                facts["panel_left_open"] = true
            }
            if let origin, let before = origin.focusedElement, !restoreFocus(origin, runtime: runtime) {
                facts["focus_restored"] = false
                if isInTracksArea(before, runtime), focusTracksArea(runtime) != nil { facts["focus_returned_to"] = "tracks_area" }
            }
            return facts.isEmpty ? result : annotate(result, with: facts)
        }
    }

    private static func readLibraryList(
        runtime: AXLogicProElements.Runtime,
        activate: @escaping @Sendable () -> Bool
    ) async -> ChannelResult {
        func patchBrowser() -> PatchBrowser? {
            AXLogicProElements.mainWindow(runtime: runtime).flatMap { PatchBrowser(in: $0, runtime: runtime.ax) }
        }
        var browser = patchBrowser()
        let panelOpenAttempted = browser == nil && !LibraryAccessor.isLibraryPanelOpen(runtime: runtime)
        func interrupted() -> ChannelResult {
            .error(HonestContract.encodeStateC(error: .readbackUnavailable,
                hint: "The Browser inventory was interrupted.", extras: ["operation": "library.list"]))
        }
        guard !AXHelpers.walkStopped else { return interrupted() }
        if panelOpenAttempted {
            await openLibraryPanelViaKeyCommand(runtime: runtime, activate: activate)
        }
        // The pane can be visible before Logic publishes its patch rows.
        if panelOpenAttempted || browser != nil {
            _ = await waitForEffect(5) {
                browser = patchBrowser()
                if let browser { return !browser.rows.isEmpty }
                return LibraryAccessor.isLibraryPanelOpen(runtime: runtime)
            }
        }

        let panelOpen = browser != nil || LibraryAccessor.isLibraryPanelOpen(runtime: runtime)
        let inventory: LibraryAccessor.Inventory?
        var missing: [String: Any] = [:]
        if let browser {
            // Logic 13 exposes a flat results table without folder names. Never select a row to list it.
            // It fills after the pane opens (49 rows, a moment later 5831): read it once its size has held.
            let hold: Duration = panelOpenAttempted ? .milliseconds(600) : .milliseconds(200)
            let end = ContinuousClock.now + .seconds(5)
            var rows = browser.rows, since = ContinuousClock.now, held = false
            while !held, ContinuousClock.now < end, !AXHelpers.walkStopped {
                try? await Task.sleep(for: .milliseconds(100))
                let now = browser.rows
                if now.count != rows.count { since = ContinuousClock.now }
                rows = now
                held = !rows.isEmpty && ContinuousClock.now - since >= hold
            }
            // A name costs Logic 8 ms: all 5831 took 48 s.
            let names = rows.prefix(libraryListLimit).compactMap { browser.name(of: $0) }
            if !held || names.count < rows.count {
                missing = ["complete": false, "rows_shown": rows.count, "names_read": names.count,
                           "hint": "These are the first rows of Logic's Browser. scan_library lists every patch file."]
            }
            let group = AXLocalePolicy.browserMenuItem.canonical
            inventory = names.isEmpty ? nil : LibraryAccessor.Inventory(
                categories: [group], presetsByCategory: [group: names], currentCategory: nil, currentPreset: nil)
        } else {
            inventory = panelOpen ? LibraryAccessor.enumerate(runtime: runtime, requireExplicitLibraryIdentity: true) : nil
        }
        guard !AXHelpers.walkStopped else { return interrupted() }
        guard let inventory else {
            return .error(HonestContract.encodeStateC(
                error: .libraryPanelUnavailable,
                hint: libraryListPanelUnavailableHint,
                extras: [
                    "operation": "library.list",
                    "precondition": panelOpen
                        ? "exact_library_inventory_unreadable"
                        : (panelOpenAttempted
                            ? "panel_closed_after_automatic_open"
                            : "panel_closed_without_automatic_open"),
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                    "automatic_precondition_attempts_exhausted": panelOpenAttempted,
                    "safe_to_retry": false,
                    "panel_open_attempted": panelOpenAttempted,
                    "panel_open_observed": panelOpen,
                ]
            ))
        }
        do {
            let data = try JSONEncoder().encode(inventory)
            guard let json = String(data: data, encoding: .utf8) else {
                return .error("Failed to serialize library inventory")
            }
            return missing.isEmpty ? .success(json) : annotate(.success(json), with: missing)
        } catch {
            return .error("JSON encode failed: \(error)")
        }
    }


    /// Shared JSON encoder path used by disk / ax scan success branches so
    /// both modes emit identical formatting (sorted keys, no pretty-print).
    /// v3.1.0 (T6) — callers pass a `sourceTag` (panel|disk|both) that gets
    /// merged into the response envelope so clients can tell which scanner
    /// produced the tree without needing `scan_library` params echoed back.
    static func encodeLibraryRoot(
        _ root: LibraryRoot, sourceTag: String = "panel"
    ) -> ChannelResult {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(root)
            guard let s = String(data: data, encoding: .utf8) else {
                return .error("Failed to encode library inventory JSON")
            }
            // Wrap the raw LibraryRoot JSON in an envelope that names the
            // source scanner. Additive: legacy consumers that parsed the
            // raw root now must read `.root`, but the field is present
            // regardless of source so the schema is stable.
            let wrapped = "{\"source\":\"\(sourceTag)\",\"root\":\(s)}"
            return .success(wrapped)
        } catch {
            return .error("JSON encode failed: \(error)")
        }
    }

    // MARK: - F2 plugin.scan_presets minimal handler (T0 verdict MIXED)

    /// Production `plugin.scan_presets` path — relies on currently-focused plugin
    /// window. Opens the Setting popup via the AXShowMenu→AXPress ladder (ADR-001:
    /// no CGEvent last-resort), then walks via AXPress on AXMenuItems (T0 v0.6
    /// empirical — popup AXPress unreliable, menu item AXPress 100% reliable).
    /// Returns serialized PluginPresetNode tree. Full T6 (cache, persistence,
    /// identity gate) is follow-up.
    static func runLivePluginPresetScan(
        runtime: AXLogicProElements.Runtime,
        settleMs: Int = 250
    ) async -> ChannelResult {
        // 1. Resolve Logic app root
        guard let appRoot = AXLogicProElements.appRoot(runtime: runtime) else {
            return .error("Logic Pro is not running")
        }
        guard let target = PluginInspector.focusedSettingPopup(in: appRoot, runtime: runtime.ax) else {
            return .error(HonestContract.encodeStateC(
                error: .pluginWindowUnavailable,
                hint: pluginWindowUnavailableHint,
                extras: [
                    "operation": "plugin.scan_presets",
                    "precondition": "focused_plugin_window_unavailable",
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                    "safe_to_retry": false,
                ]
            ))
        }
        // 4. Open the menu — AX-only ladder (ADR-001: no CGEvent last-resort).
        //    AXShowMenu is the canonical popup action per NSAccessibility; AXPress
        //    is the secondary. T0 verdict (v0.6) said raw AXPress was unreliable,
        //    so AXShowMenu leads; if neither surfaces the AXMenu within the settle
        //    window the scan fails closed rather than reaching a coordinate click.
        let app = AXUIElementSendable(appRoot)
        let window = AXUIElementSendable(target.window)
        let popup = AXUIElementSendable(target.popup)
        let ax = runtime.ax
        @Sendable func currentMenus() -> [AXUIElement]? {
            guard let current = PluginInspector.focusedSettingPopup(in: app.element, runtime: ax),
                  CFEqual(current.window, window.element), CFEqual(current.popup, popup.element) else { return nil }
            return PluginInspector.settingMenus(in: app.element, popup: popup.element, runtime: ax)
        }
        var menu: AXUIElement?
        let axOpenActions = [kAXShowMenuAction, kAXPressAction]
        for action in axOpenActions {
            guard currentMenus()?.isEmpty == true else {
                return .error("The focused plug-in or its Setting popup changed before the menu opened.")
            }
            // Fire the action but IGNORE its return code, then poll the AX tree
            // for the actually-open AXMenu. On real Logic 12.3 the Setting
            // AXPopUpButton returns a NON-ZERO AX status even when the action
            // succeeds (AXShowMenu → -25206 actionUnsupported; AXPress → -25204
            // cannotComplete WHILE the menu still opens). Gating the poll on the
            // performAction return therefore fails closed on a menu that is in
            // fact open. Honest-contract: trust the OBSERVED state, not the
            // unreliable return code — fire, settle, then observe.
            _ = AXHelpers.performAction(target.popup, action, runtime: runtime.ax)
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let observed = currentMenus(), observed.count <= 1 else {
                return .error("Setting menu ownership changed while opening.")
            }
            if let found = observed.first {
                menu = found
                break
            }
        }
        // ADR-001 coordinate ban: the Setting popup is opened via the AXShowMenu →
        // AXPress ladder only (AXShowMenu is the canonical NSAccessibility popup
        // action and is the primary here). The former element-derived CGEvent
        // click last-resort is removed; if neither AX action surfaces the menu,
        // fail closed rather than reaching a coordinate primitive.
        guard let menu = menu else {
            return .error("Setting menu did not appear after AXShowMenu/AXPress (or already dismissed)")
        }
        // 6. Build live probe + walk
        let rootMenu = AXUIElementSendable(menu)
        @Sendable func ownsMenu() -> Bool {
            guard let menus = currentMenus(), menus.count == 1, let only = menus.first else { return false }
            return CFEqual(only, rootMenu.element)
        }
        defer {
            if ownsMenu() { _ = AXHelpers.performAction(menu, kAXCancelAction as String, runtime: ax) }
        }
        guard AXHelpers.getChildren(menu, runtime: ax).count >= 5 else {
            return .error("Setting menu did not expose enough entries.")
        }
        let probe = PluginInspector.liveMenuProbe(
            rootMenu: menu, ownsMenu: ownsMenu, settleMs: settleMs, runtime: ax)
        let scanStart = Date()
        do {
            let (root, cycleCount) = try await PluginInspector.enumerateMenuTree(
                probe: probe, maxDepth: maxPluginMenuDepth, settleMs: settleMs
            )
            let durationMs = Int(Date().timeIntervalSince(scanStart) * 1000)
            guard ownsMenu() else { throw PluginError.focusLost }
            // 8. Compute counts
            let counts = AccessibilityChannel.countNodes(root)
            // 9. Build minimal cache (no persistence in this minimal handler)
            let cache = PluginPresetCache(
                schemaVersion: 1,
                pluginName: "(focused-plugin)",
                pluginIdentifier: "(unknown — T6 will resolve via AU registry)",
                pluginVersion: nil,
                contentHash: "(deferred)",
                generatedAt: ISO8601DateFormatter().string(from: Date()),
                scanDurationMs: durationMs,
                measuredSubmenuOpenDelayMs: settleMs,
                truncatedBranches: counts.truncated,
                probeTimeouts: counts.probeTimeout,
                cycleCount: cycleCount,
                nodeCount: counts.total,
                leafCount: counts.leaf,
                folderCount: counts.folder,
                root: root
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(cache)
            guard let s = String(data: data, encoding: .utf8) else {
                return .error("Failed to encode plugin preset cache JSON")
            }
            return .success(s)
        } catch PluginError.menuMutated {
            return .error("Plugin menu mutated mid-scan; aborted")
        } catch PluginError.focusLost {
            return .error("Logic Pro lost focus mid-scan")
        } catch {
            return .error("Plugin scan failed: \(error)")
        }
    }

    /// Walk a `PluginPresetNode` tree and tally counts by kind.
    private static func countNodes(_ node: PluginPresetNode) -> (total: Int, leaf: Int, folder: Int, truncated: Int, probeTimeout: Int) {
        var total = 1
        var leaf = node.kind == .leaf ? 1 : 0
        var folder = node.kind == .folder ? 1 : 0
        var truncated = node.kind == .truncated ? 1 : 0
        var probeTimeout = node.kind == .probeTimeout ? 1 : 0
        for c in node.children {
            let s = countNodes(c)
            total += s.total
            leaf += s.leaf
            folder += s.folder
            truncated += s.truncated
            probeTimeout += s.probeTimeout
        }
        return (total, leaf, folder, truncated, probeTimeout)
    }

    /// v3.0.6 — size threshold that triggers a warn-level log on encode. We
    /// do not truncate or paginate (would break schema); just surface the
    /// signal so the next maintenance window can decide whether to chunk.
    private static let inventoryWarnBytes = 1_048_576   // 1 MiB

    /// Writes the disk scan, with its `source`, to `library-inventory-disk.json`. The older
    /// `library-inventory.json` came from the removed walk through the Library panel and is left alone.
    static func writeInventoryJSON(_ root: LibraryRoot) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard var rootData = try? encoder.encode(root) else { return false }

        // Inject a top-level `"source"` field by rewriting the outermost
        // `{` to `{ "source": "...",`. Cheaper than reflecting the whole
        // LibraryRoot into a dictionary, and avoids perturbing the Codable
        // contract used by clients that deserialize LibraryRoot directly
        // from a `scan_all` MCP response.
        let injection = "\n  \"source\" : \"disk\",".data(using: .utf8) ?? Data()
        // Find the first `{` byte and splice after it.
        if let firstBraceIdx = rootData.firstIndex(of: UInt8(ascii: "{")) {
            rootData.insert(contentsOf: injection, at: rootData.index(after: firstBraceIdx))
        }

        if rootData.count > inventoryWarnBytes {
            Log.warn(
                "Library inventory JSON is \(rootData.count) bytes (>1MiB); consider paginating library.scan_all in a future release",
                subsystem: "library"
            )
        }

        let fm = FileManager.default
        let resDir = fm.currentDirectoryPath + "/Resources"
        if !fm.fileExists(atPath: resDir) {
            try? fm.createDirectory(atPath: resDir, withIntermediateDirectories: true)
        }
        let path = resDir + "/library-inventory-disk.json"
        do {
            try rootData.write(to: URL(fileURLWithPath: path), options: .atomic)
            return true
        } catch {
            Log.warn("Library inventory write failed: \(error)", subsystem: "library")
            return false
        }
    }

    /// The scan trees `library.resolve_path` and the `track.set_instrument`
    /// pre-resolver read. Lock-protected rather than actor-isolated so the
    /// cache-only resolver never waits for synchronous AX work on the channel.
    final class LibraryScanCache: @unchecked Sendable {
        struct Snapshot: Sendable {
            var lastScan: LibraryRoot?
            var lastPanelScan: LibraryRoot?
            var lastDiskScan: LibraryRoot?
            var lastScanSource: String?
        }

        private let lock = NSLock()
        private var state = Snapshot()

        var snapshot: Snapshot { lock.withLock { state } }

        func record(_ root: LibraryRoot, source: String) {
            lock.withLock {
                state.lastScan = root
                state.lastScanSource = source
                switch source {
                case "panel":
                    state.lastPanelScan = root
                case "disk":
                    state.lastDiskScan = root
                default:
                    break
                }
            }
        }

        /// `mode:both` seeds the Panel cache from its inline AX scan without
        /// replacing `lastScan`, which holds the disk tree.
        func recordPanel(_ root: LibraryRoot) {
            lock.withLock { state.lastPanelScan = root }
        }
    }

    private struct ResolvePathResponse: Encodable {
        let exists: Bool
        let kind: String?
        let matchedPath: String?
        let children: [String]?
        let reason: String?
        // v3.1.0 (T6) — when a panel cache is present and the match comes from
        // disk only, `source` is `"disk-only"` and `loadable` is false so
        // clients know not to attempt `set_instrument` on a panel-missing path.
        // Without a panel cache, disk leaf paths are loadable candidates; the
        // actual apply still has to be verified by `set_instrument`.
        // When the match exists in the panel scan (or we only have a panel
        // scan), `source` is `"panel"` and `loadable` is true.
        let source: String?
        let loadable: Bool?
        let warning: String?
    }

    static func resolveLibraryPath(
        params: [String: String],
        lastPanelScan: LibraryRoot?,
        lastDiskScan: LibraryRoot?,
        lastScan: LibraryRoot?,
        lastScanSource: String?,
        resolveCachedPath: (String, LibraryRoot) -> LibraryAccessor.PathResolution = { path, root in
            LibraryAccessor.resolvePath(path, in: root)
        }
    ) -> ChannelResult {
        guard let path = params["path"], !path.isEmpty else {
            return .error("Missing 'path' parameter for library.resolve_path")
        }
        // v3.1.0 (T6) + #222 — resolution ladder:
        //  1. If panel cache has the path, return source:"panel"; loadable is
        //     true only for leaf nodes. Folder/category rows are browse rows,
        //     not set_instrument targets.
        //  2. Else if disk cache has it and no panel cache exists, return
        //     source:"disk"; leaf paths are loadable candidates, folders are
        //     non-loadable browse rows.
        //  3. Else if disk cache has it but panel cache missed it, return
        //     source:"disk-only", loadable:false + warning.
        //  4. Else fall back to the legacy `lastScan` (whatever was written
        //     most recently) so callers that only ran one scan still work.
        //  5. Else return exists:false.
        // Panel cache: take the hit only if the path exists there. A
        // `PathResolution(exists:false)` means the path was malformed or was
        // not found in the panel tree — fall through to the disk cache before
        // declaring the entry unloadable.
        if let root = lastPanelScan {
            let res = resolveCachedPath(path, root)
            if res.exists {
                let diskOverride = lastDiskScan
                    .map { resolveCachedPath(path, $0) }
                    .flatMap { diskRes in
                        diskRes.exists && diskRes.kind != .leaf ? diskRes : nil
                    }
                let effectiveKind = diskOverride?.kind ?? res.kind
                let effectiveMatchedPath = diskOverride?.matchedPath ?? res.matchedPath
                let effectiveChildren = diskOverride?.children ?? res.children
                let loadable = effectiveKind == .leaf
                return encodeResult(ResolvePathResponse(
                    exists: true, kind: effectiveKind?.rawValue,
                    matchedPath: effectiveMatchedPath, children: effectiveChildren,
                    reason: loadable ? nil : Self.nonLoadableReason(for: effectiveKind),
                    source: "panel",
                    loadable: loadable,
                    warning: loadable ? nil : Self.nonLoadableWarning(path: path, kind: effectiveKind)
                ))
            }
        }
        if let root = lastDiskScan {
            let res = resolveCachedPath(path, root)
            if res.exists {
                let hasPanelCache = lastPanelScan != nil
                let isLoadableDiskCandidate = !hasPanelCache && res.kind == .leaf
                let source = hasPanelCache ? "disk-only" : "disk"
                let warning: String?
                if isLoadableDiskCandidate {
                    warning = nil
                } else if hasPanelCache {
                    warning = "Path exists on disk but isn't exposed via Logic's Library Panel. set_instrument will fail for this entry."
                } else {
                    warning = Self.nonLoadableWarning(path: path, kind: res.kind)
                }
                return encodeResult(ResolvePathResponse(
                    exists: true, kind: res.kind?.rawValue,
                    matchedPath: res.matchedPath, children: res.children,
                    reason: isLoadableDiskCandidate ? nil : Self.nonLoadableReason(for: res.kind),
                    source: source,
                    loadable: isLoadableDiskCandidate,
                    warning: warning
                ))
            }
        }
        // Legacy fallback — use whatever cache was last populated.
        guard let root = lastScan else {
            return encodeResult(ResolvePathResponse(
                exists: false, kind: nil, matchedPath: nil, children: nil,
                reason: "No cached library scan; call scan_library first",
                source: nil, loadable: nil, warning: nil
            ))
        }
        let res = resolveCachedPath(path, root)
        // The only reachable `exists:false` shapes in this handler are cold
        // cache, malformed path, and segment not found. Every other encoded
        // ResolvePathResponse is a hit.
        guard res.exists else {
            switch res.miss {
            case .malformedPath:
                return encodeResult(ResolvePathResponse(
                    exists: false, kind: nil, matchedPath: nil, children: nil,
                    reason: "Malformed library path; after trimming surrounding spaces and tabs and removing one unescaped trailing '/', it must not be empty or contain an empty segment. Use non-empty slash-separated segments such as 'Bass/Sub Bass'; escape literal '/' in a segment as '\\/'.",
                    source: lastScanSource, loadable: nil, warning: nil
                ))
            case let .segmentNotFound(segment, under):
                let location = under.isEmpty ? "at the library root" : "under '\(under)'"
                return encodeResult(ResolvePathResponse(
                    exists: false, kind: nil, matchedPath: nil, children: nil,
                    reason: "Library path segment '\(segment)' was not found \(location) in the scanned library cache.",
                    source: lastScanSource, loadable: nil, warning: nil
                ))
            case nil:
                return .error(HonestContract.encodeStateC(
                    error: .internalInconsistency,
                    hint: "Library path resolution terminated because an internal miss had no category; "
                        + "no absence was observed and no further action was attempted.",
                    extras: [
                        "operation": "library.resolve_path",
                        "terminal": true,
                        "terminal_scope": "mcp_request_only",
                        "safe_to_retry": false,
                        "automatic_precondition_attempts_exhausted": true,
                        "human_intervention_required": false,
                        "human_intervention_requests": 0,
                        "human_dependent_transitions": 0,
                    ]
                ))
            }
        }
        // If lastScanSource is "disk" or "both" and we didn't find the path
        // in lastPanelScan above, treat as disk-only.
        let isPanelLoadable = lastScanSource == "panel" && res.exists && res.kind == .leaf
        let warning: String?
        if isPanelLoadable {
            warning = nil
        } else if lastScanSource == "panel", res.exists {
            warning = Self.nonLoadableWarning(path: path, kind: res.kind)
        } else {
            warning = "Path resolved from \(lastScanSource ?? "unknown") cache; may not be loadable via Library Panel."
        }
        return encodeResult(ResolvePathResponse(
            exists: res.exists,
            kind: res.kind?.rawValue,
            matchedPath: res.matchedPath,
            children: res.children,
            reason: isPanelLoadable ? nil : Self.nonLoadableReason(for: res.kind),
            source: lastScanSource,
            loadable: isPanelLoadable,
            warning: warning
        ))
    }

    private static func nonLoadableReason(for kind: LibraryNodeKind?) -> String? {
        guard let kind, kind != .leaf else { return nil }
        return kind == .folder ? "folder_path" : "not_loadable_path"
    }

    private static func nonLoadableWarning(path: String, kind: LibraryNodeKind?) -> String {
        let kindLabel = kind?.rawValue ?? "unknown"
        return "Library path '\(path)' resolves to \(kindLabel); set_instrument accepts only leaf preset paths."
    }

    /// Use toggle_view's control with an explicit target. Never follow a press with another route.
    static func openLibraryPanelViaKeyCommand(
        runtime: AXLogicProElements.Runtime = .production,
        // Production passes the real activation; a direct call (tests) activates nothing.
        activate: @Sendable () -> Bool = { true }
    ) async {
        guard let boxes = paneBoxes(.library, runtime: runtime) else { return }
        if !boxes.isEmpty {
            if boxes.count == 1 { _ = reachPane(boxes[0], to: true, runtime: runtime) }
            return
        }
        _ = activate()
        try? await Task.sleep(nanoseconds: 150_000_000)
        guard let menuBar = AXLogicProElements.getMenuBar(runtime: runtime),
              let viewMenu = AXLocalePolicy.findMenuBarItem(
                in: menuBar,
                matching: AXLocalePolicy.viewMenuBar,
                runtime: runtime.ax
              ) else {
            return
        }

        // Logic may report a failed press after opening View or showing the Library.
        // The caller reads the panel. Only dismiss a View menu still observed open.
        if !menuIsShown(of: viewMenu, runtime: runtime) {
            Press.once(viewMenu, runtime: runtime.ax)
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        for label in [AXLocalePolicy.showLibraryMenuItem, AXLocalePolicy.showBrowserMenuItem, AXLocalePolicy.browserMenuItem] {
            guard let item = AXLocalePolicy.findMenuItem(under: viewMenu, matching: label, mode: .exactStrict,
                                                        runtime: runtime.ax) else { continue }
            if AXHelpers.getAttribute(item, kAXEnabledAttribute, runtime: runtime.ax) as Bool? != false {
                Press.once(item, runtime: runtime.ax)
            }
            break
        }
        if menuIsShown(of: viewMenu, runtime: runtime) {
            _ = await closeMenu(of: viewMenu, runtime: runtime)
        }
    }
}
