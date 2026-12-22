import ApplicationServices
import AppKit
import Foundation

/// Library surface (library.*, plugin.scan_presets, track.set_instrument): panel/disk scans, path resolution, and instrument routing.
extension AccessibilityChannel {
    // MARK: - Library operations

    static let libraryListPanelUnavailableHint =
        "An exact open Library panel with readable inventory was not established; library.list terminated without reading another browser."

    static let pluginWindowUnavailableHint =
        "No focused plugin window with a Setting dropdown was available; plugin.scan_presets terminated without scanning."

    static func listLibrary(
        runtime: AXLogicProElements.Runtime = .production,
        activate: @escaping @Sendable () -> Bool = { true }
    ) async -> ChannelResult {
        var panelOpenAttempted = false
        if !LibraryAccessor.isLibraryPanelOpen(runtime: runtime) {
            panelOpenAttempted = true
            await openLibraryPanelViaKeyCommand(runtime: runtime, activate: activate)
            try? await Task.sleep(nanoseconds: 400_000_000)
        }

        let panelOpen = LibraryAccessor.isLibraryPanelOpen(runtime: runtime)
        let inventory = panelOpen
            ? LibraryAccessor.enumerate(
                runtime: runtime,
                requireExplicitLibraryIdentity: true
            )
            : nil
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
            return .success(json)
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

    /// Detects external (non-scanner) mutation of the Library panel during a scan.
    /// Compares column-1 category list against a snapshot taken at scan start.
    /// Scanner's own `selectCategory` clicks change column 2 content only — column 1
    /// category list is invariant under scanner actions.
    private final class MutationDetector: @unchecked Sendable {
        private let runtime: AXLogicProElements.Runtime
        private let initialCategories: [String]
        init(runtime: AXLogicProElements.Runtime) {
            self.runtime = runtime
            self.initialCategories = LibraryAccessor.enumerate(runtime: runtime)?.categories ?? []
        }
        func check() -> Bool {
            let current = LibraryAccessor.enumerate(runtime: runtime)?.categories ?? []
            return current != initialCategories
        }
    }

    /// Build a live TreeProbe for the current flat 2-level Logic Library:
    /// depth 0 → categories; depth 1 → click category + read presets; depth 2+ → leaf.
    ///
    /// v3.0.4 NOTE: The 14× undercount of `scan_library` (345 leaves vs 4,891+
    /// disk `.patch` files) is caused by the `return []` at depth 2+ in this
    /// probe. A correct deep scan requires a non-destructive
    /// folder-vs-leaf discriminator BEFORE clicking, because clicking a
    /// preset-leaf in Logic's Library actually loads it onto the focused
    /// track — you cannot "probe by clicking" without mutating the user's
    /// project. The discriminator exists in the AX tree (column-2 items
    /// have an `AXDisclosureTriangle` sibling or an `AXChildren` attribute
    /// for subfolders; leaves have neither) but live-characterising Logic's
    /// exact AX exposure safely requires an offline probe session which was
    /// not available for v3.0.4.
    ///
    /// v3.0.5 RESOLUTION: This AX probe is no longer the default path —
    /// `library.scan_all` defaults to `{mode:"disk"}` which enumerates the
    /// factory Library bundle on disk (no click, no mutation, full coverage).
    /// This AX probe is preserved for `{mode:"ax"}` (legacy clients and diff
    /// mode) and still carries its 2-level limitation.
    static func buildLiveTreeProbe(
        runtime: AXLogicProElements.Runtime, library: LibraryAccessor.Runtime? = nil
    ) -> TreeProbe {
        // The channel passes production; a direct call (tests) gets the inert mouse runtime.
        let libraryRuntime = library ?? .inert(ax: runtime.ax)
        let logicPID = LogicProTarget.runningApplication()?.processIdentifier
        let detector = MutationDetector(runtime: runtime)
        return TreeProbe(
            childrenAt: { path in
                if path.isEmpty {
                    guard let inv = LibraryAccessor.enumerate(runtime: runtime) else { return nil }
                    return inv.categories
                }
                if path.count == 1 {
                    guard LibraryAccessor.selectCategory(named: path[0], runtime: runtime, library: libraryRuntime) else {
                        return nil
                    }
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    return LibraryAccessor.currentPresets(runtime: runtime)
                }
                return []
            },
            focusOK: {
                guard let pid = logicPID else { return true }
                let sysWide = AXUIElementCreateSystemWide()
                var focusedApp: AnyObject?
                let r = AXUIElementCopyAttributeValue(
                    sysWide, kAXFocusedApplicationAttribute as CFString, &focusedApp
                )
                guard r == .success, let app = focusedApp,
                      CFGetTypeID(app) == AXUIElementGetTypeID() else { return true }
                let focusedElement = app as! AXUIElement
                var appPID: pid_t = 0
                AXUIElementGetPid(focusedElement, &appPID)
                return appPID == pid
            },
            mutationSinceLastCheck: { detector.check() },
            sleep: { ms in
                try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
            },
            visitedHash: { path in
                path.joined(separator: "\u{0001}").hashValue
            }
        )
    }

    /// v3.0.6 — size threshold that triggers a warn-level log on encode. We
    /// do not truncate or paginate (would break schema); just surface the
    /// signal so the next maintenance window can decide whether to chunk.
    private static let inventoryWarnBytes = 1_048_576   // 1 MiB

    /// Tag the encoded JSON with a `source` marker so downstream consumers
    /// can tell whether the file came from an AX scan (Panel-authoritative,
    /// may undercount) or a disk scan (full coverage, Panel-taxonomy mapped).
    /// The v3.0.5 bug was that the disk-mode path silently overwrote the
    /// AX-canonical file with no version tag. v3.0.6 also writes disk scans
    /// to a distinct file (`library-inventory-disk.json`) so the AX snapshot
    /// remains untouched unless explicitly refreshed by an AX scan.
    ///
    /// - Parameters:
    ///   - root: the LibraryRoot payload.
    ///   - source: either `"ax"` or `"disk"`. Controls both the embedded
    ///     `"source"` field and the destination filename.
    /// - Returns: true iff the file was written successfully.
    static func writeInventoryJSON(_ root: LibraryRoot, source: String = "ax") -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard var rootData = try? encoder.encode(root) else { return false }

        // Inject a top-level `"source"` field by rewriting the outermost
        // `{` to `{ "source": "...",`. Cheaper than reflecting the whole
        // LibraryRoot into a dictionary, and avoids perturbing the Codable
        // contract used by clients that deserialize LibraryRoot directly
        // from a `scan_all` MCP response.
        let injection = "\n  \"source\" : \"\(source)\",".data(using: .utf8) ?? Data()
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
        // Disk scans go to a distinct file so an AX snapshot survives a
        // disk scan. AX scans own the canonical filename.
        let filename = source == "disk" ? "library-inventory-disk.json" : "library-inventory.json"
        let path = resDir + "/" + filename
        do {
            try rootData.write(to: URL(fileURLWithPath: path), options: .atomic)
            return true
        } catch {
            Log.warn("Library inventory write failed: \(error)", subsystem: "library")
            return false
        }
    }

    /// T6: compute the vertical viewport of the track list (Y min/max on screen).
    /// Returns nil if the scroll area isn't resolvable — callers fall through
    /// to click anyway (fail-open, documented in T6 EC-1).
    private static func trackViewport(runtime: AXLogicProElements.Runtime) -> (minY: CGFloat, maxY: CGFloat)? {
        guard let headers = AXLogicProElements.getTrackHeaders(runtime: runtime) else { return nil }
        var posValue: AnyObject?
        var sizeValue: AnyObject?
        _ = AXUIElementCopyAttributeValue(headers, kAXPositionAttribute as CFString, &posValue)
        _ = AXUIElementCopyAttributeValue(headers, kAXSizeAttribute as CFString, &sizeValue)
        // H2 (P2-5): fail-closed on non-AXValue / wrong-subtype rather than
        // deriving a (0,0)-based viewport.
        guard let p = AXHelpers.point(fromRawAttribute: posValue),
              let s = AXHelpers.size(fromRawAttribute: sizeValue) else { return nil }
        return (p.y, p.y + s.height)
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

    private struct SetInstrumentResponse: Encodable {
        let category: String
        let preset: String
        let path: String
    }

    /// v3.1.0 (T2) — read back the Library Panel's currently-selected preset
    /// and compare against the just-requested leaf. Used by `setTrackInstrument`
    /// to produce an Honest Contract 3-state response. Returns the observed
    /// preset name (or nil when the panel doesn't expose a current-selection
    /// attribute, which we treat as `readback_unavailable`).
    static func readBackLibraryPreset(
        runtime: AXLogicProElements.Runtime = .production
    ) -> String? {
        let inv = LibraryAccessor.enumerate(runtime: runtime)
        return inv?.currentPreset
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
                    warning = "Path exists on disk but isn't exposed via Logic's Library Panel. set_instrument will fail for this entry; run scan_library with mode=ax to see Panel-loadable paths."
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

    /// Injectable staging seam for `setTrackInstrument`'s Library-panel
    /// precondition + path pre-resolution. Production wires live AX reads + a
    /// View-menu auto-open; tests inject deterministic outcomes (panel closed/open,
    /// path present/absent) without driving real Logic UI. #131/#135/#141.
    struct LibraryPanelStaging: Sendable {
        /// Read-only: is the Library panel currently open?
        let isPanelOpen: @Sendable (AXLogicProElements.Runtime) -> Bool
        /// Attempt to open the Library panel (View > Show Library). Best
        /// effort; the caller re-checks `isPanelOpen` afterwards.
        let openPanel: @Sendable (AXLogicProElements.Runtime) async -> Void
        let resolvePathKind: @Sendable (String) -> LibraryNodeKind?
        /// Pre-resolve the requested path against the cached inventory WITHOUT
        /// touching live AX. Returns:
        ///   .some(true)  → path is known to EXIST in the cache (attempt nav)
        ///   .some(false) → path is known to be ABSENT (fail closed, do not nav)
        ///   nil          → no cache available / cannot decide (attempt nav)
        let resolvePath: @Sendable (String) -> Bool?

        init(
            isPanelOpen: @Sendable @escaping (AXLogicProElements.Runtime) -> Bool,
            openPanel: @Sendable @escaping (AXLogicProElements.Runtime) async -> Void,
            resolvePathKind: @Sendable @escaping (String) -> LibraryNodeKind? = { _ in nil },
            resolvePath: @Sendable @escaping (String) -> Bool?
        ) {
            self.isPanelOpen = isPanelOpen
            self.openPanel = openPanel
            self.resolvePathKind = resolvePathKind
            self.resolvePath = resolvePath
        }

        static let production = LibraryPanelStaging(
            isPanelOpen: { rt in LibraryAccessor.isLibraryPanelOpen(runtime: rt) },
            openPanel: { rt in
                await AccessibilityChannel.openLibraryPanelViaKeyCommand(
                    runtime: rt, activate: { ProcessUtils.activateLogicPro() })
            },
            // Static call site has no instance cache; the channel wires a
            // cache-backed resolver at the dispatch site. Default = undecided.
            resolvePath: { _ in nil }
        )
    }

    /// Best-effort Library-panel open via the View menu. Avoid user key-command
    /// mappings here because live #222 testing showed shortcut drift can open
    /// Controller Assignments instead of the Library panel.
    /// No verification here — the caller re-checks `isLibraryPanelOpen` after
    /// a settle. v3.6.x (#131/#135/#141), hardened for #222.
    static func openLibraryPanelViaKeyCommand(
        runtime: AXLogicProElements.Runtime = .production,
        // Production passes the real activation; a direct call (tests) activates nothing.
        activate: @Sendable () -> Bool = { true }
    ) async {
        _ = activate()
        try? await Task.sleep(nanoseconds: 150_000_000)
        _ = await clickLibraryMenuItem(runtime: runtime)
    }

    private static func clickLibraryMenuItem(runtime: AXLogicProElements.Runtime) async -> Bool {
        guard let menuBar = AXLogicProElements.getMenuBar(runtime: runtime),
              let viewMenu = AXLocalePolicy.findMenuBarItem(
                in: menuBar,
                matching: AXLocalePolicy.viewMenuBar,
                runtime: runtime.ax
              ) else {
            return false
        }

        // ADR-001 coordinate ban: open the View menu via AXPress only (menu-bar
        // items respond to AXPress); no element-derived click fallback.
        if !AXHelpers.performAction(viewMenu, kAXPressAction as String, runtime: runtime.ax) {
            return false
        }
        try? await Task.sleep(nanoseconds: 120_000_000)

        guard let item = AXLocalePolicy.findMenuItem(
            under: viewMenu,
            matching: AXLocalePolicy.showLibraryMenuItem,
            mode: .exact,
            runtime: runtime.ax
        ) else {
            AXMouseHelper.pressEscape()
            return false
        }

        if let enabled: Bool = AXHelpers.getAttribute(item, kAXEnabledAttribute, runtime: runtime.ax),
           !enabled {
            AXMouseHelper.pressEscape()
            return false
        }

        // ADR-001 coordinate ban: activate the Show Library menu item via AXPress
        // only; fail closed (Escape) if it does not respond.
        if AXHelpers.performAction(item, kAXPressAction as String, runtime: runtime.ax) {
            return true
        }
        AXMouseHelper.pressEscape()
        return false
    }

    /// One-shot, thread-safe latch so a deadline race resumes its continuation
    /// exactly once. #131 robustness.
    private final class DeadlineLatch: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }

    static let setInstrumentLibraryNavigationDeadlineSeconds: Double = 30

    static var setInstrumentLibraryNavigationTimeoutHint: String {
        "set_instrument Library navigation exceeded "
            + "\(Int(Self.setInstrumentLibraryNavigationDeadlineSeconds))s and terminated. "
            + "Bounded panel restaging was attempted and its observed result is reported in "
            + "panel_open_after_failure and panel_restaged_after_failure; no further navigation "
            + "was issued. A later request can use scan_library so an unknown path terminates as "
            + "path_not_in_library before live navigation."
    }

    /// Run a blocking Library-navigation closure under a hard wall-clock
    /// deadline. Returns the closure's result, or `nil` if the deadline elapsed
    /// first. The closure runs on a global queue (never the cooperative pool) so
    /// a wedged AX surface can't stall the stdio loop; if it overruns it is
    /// abandoned (the operation still returns bounded) rather than hanging
    /// indefinitely. #131 — set_instrument must never hang on an unresponsive
    /// Library panel.
    private static func runWithDeadline(
        seconds: Double,
        _ work: @escaping @Sendable () -> Bool
    ) async -> Bool? {
        let work = InputCutOff.carried(work)
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool?, Never>) in
            let latch = DeadlineLatch()
            DispatchQueue.global(qos: .userInitiated).async {
                let result = work()
                if latch.claim() { cont.resume(returning: result) }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) {
                if latch.claim() { cont.resume(returning: nil) }
            }
        }
    }

    static func setTrackInstrument(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production,
        staging: LibraryPanelStaging = .production,
        canPostEvents: @escaping @Sendable () -> Bool = { CGPreflightPostEventAccess() },
        // The channel passes its runtime's activation; the default serves direct test calls only,
        // which must never activate the real app.
        activateLogicPro: @escaping @Sendable () -> Bool = { true },
        // Likewise the Library's mouse runtime: the channel passes production, a direct call
        // gets the inert one.
        library: LibraryAccessor.Runtime? = nil
    ) async -> ChannelResult {
        let libraryRuntime = library ?? .inert(ax: runtime.ax)
        // Resolve path-OR-legacy. Path wins when both provided.
        let pathParam = params["path"].flatMap { $0.isEmpty ? nil : $0 }
        let catParam = params["category"].flatMap { $0.isEmpty ? nil : $0 }
        let presetParam = params["preset"].flatMap { $0.isEmpty ? nil : $0 }

        // v3.0.4 — N-segment navigation. Logic's Library is a 2-column sliding
        // "finder column" view: top-level Bass has 4 presets, top-level
        // Synthesizer has 14 subfolders (Arpeggiated, Bass, Lead, Pad, …) and
        // each of those subfolders holds the actual preset leaves. Pre-3.0.4
        // logic took `parts[0]` + `parts[last]` which dropped all middle
        // segments — so `Synthesizer/Bass/Acid Etched Bass` resolved to
        // category=Synthesizer, preset=Acid Etched Bass, and failed because
        // column 2 at that point only held Synthesizer's subfolders.
        let pathSegments: [String]
        let resolvedPath: String
        if let p = pathParam {
            guard let parts = LibraryAccessor.parsePath(p), parts.count >= 2 else {
                return .error("Invalid 'path': must have at least 2 segments (e.g. 'Bass/Sub Bass' or 'Synthesizer/Bass/Acid Etched Bass')")
            }
            pathSegments = parts
            resolvedPath = p
        } else if let c = catParam, let pr = presetParam {
            pathSegments = [c, pr]
            resolvedPath = "\(c)/\(pr)"
        } else {
            return .error("Missing path or (category+preset) for track.set_instrument")
        }
        let category = pathSegments[0]
        let preset = pathSegments[pathSegments.count - 1]
        let requestedTrackIndex: Int?
        if let indexStr = params["index"] {
            guard let index = Int(indexStr), index >= 0 else {
                return .error(HonestContract.encodeStateC(
                    error: .invalidParams,
                    hint: "track.set_instrument 'index' must be a non-negative integer",
                    extras: setInstrumentBaseExtras(
                        requestedPath: resolvedPath,
                        category: category,
                        preset: preset,
                        targetTrackIndex: NSNull(),
                        targetTrackName: NSNull()
                    )
                ))
            }
            requestedTrackIndex = index
        } else {
            requestedTrackIndex = nil
        }

        var targetTrackIndex = requestedTrackIndex
        var targetTrackName: Any = NSNull()

        if let index = requestedTrackIndex {
            guard AXLogicProElements.findTrackHeader(at: index, runtime: runtime) != nil else {
                return .error(HonestContract.encodeStateC(
                    error: .elementNotFound,
                    hint: "Track at index \(index) not found",
                    extras: setInstrumentBaseExtras(
                        requestedPath: resolvedPath,
                        category: category,
                        preset: preset,
                        targetTrackIndex: index,
                        targetTrackName: NSNull()
                    )
                ))
            }
            if let name = AXLogicProElements.trackName(at: index, runtime: runtime) {
                targetTrackName = name
            }
            guard canPostEvents() else {
                return .error(HonestContract.encodeStateC(
                    error: .permissionDenied,
                    hint: "The bounded track-selection ladder may require a keyboard event, but this process "
                        + "is not authorized to post one. set_instrument terminated before application activation, "
                        + "track selection, or Library navigation.",
                    extras: setInstrumentBaseExtras(
                        requestedPath: resolvedPath,
                        category: category,
                        preset: preset,
                        targetTrackIndex: index,
                        targetTrackName: targetTrackName
                    ).merging([
                        "operation": "track.set_instrument",
                        "precondition": "event_post_permission_unavailable",
                        "events_posted": 0,
                        "write_attempted": false,
                        "safe_to_retry": false,
                        "automatic_permission_attempts_exhausted": true,
                        "terminal": true,
                        "terminal_scope": "mcp_request_only",
                        "human_intervention_required": false,
                        "human_intervention_requests": 0,
                        "human_dependent_transitions": 0,
                    ]) { _, new in new }
                ))
            }
        }

        // v3.0.3+ — select target track via the Apple-public AX-first
        // selection ladder (AXPress → AXSelected → child AXPress → coord
        // click fallback). Permission is resolved above before activating
        // Logic, so an unavailable event-post capability has no UI effect.
        _ = activateLogicPro()
        try? await Task.sleep(nanoseconds: 150_000_000)   // window raise settle

        if let index = requestedTrackIndex {
            guard AXLogicProElements.selectTrackViaAX(at: index, runtime: runtime) else {
                return .error(HonestContract.encodeStateC(
                    error: .axWriteFailed,
                    hint: "Failed to select track \(index) before instrument load",
                    extras: setInstrumentBaseExtras(
                        requestedPath: resolvedPath,
                        category: category,
                        preset: preset,
                        targetTrackIndex: index,
                        targetTrackName: targetTrackName
                    )
                ))
            }

            let selectionVerification = await verifyTrackSelection(index: index, runtime: runtime)
            if let refreshedName = AXLogicProElements.trackName(at: index, runtime: runtime) {
                targetTrackName = refreshedName
            }
            let selectionBase = setInstrumentBaseExtras(
                requestedPath: resolvedPath,
                category: category,
                preset: preset,
                targetTrackIndex: index,
                targetTrackName: targetTrackName
            )
            switch selectionVerification {
            case .verified:
                break
            case .selectionMetadataUnavailable:
                return .error(HonestContract.encodeStateC(
                    error: .trackSelectionFailed,
                    hint: "Track \(index) selection could not be verified before instrument load",
                    extras: selectionBase.merging([
                        "observed": NSNull(),
                        "observed_patch_name": NSNull(),
                        "target_track_selection_verified": false,
                        "target_track_selection_reason": HonestContract.UncertainReason.retryExhausted.rawValue,
                        "target_track_selection_observed_index": NSNull(),
                        "target_track_selection_verify_source": "ax_selected"
                    ]) { _, new in new }
                ))
            case .mismatch(let selectedIndex):
                return .error(HonestContract.encodeStateC(
                    error: .trackSelectionFailed,
                    hint: "Track \(index) selection settled on a different track before instrument load",
                    extras: selectionBase.merging([
                        "observed": NSNull(),
                        "observed_patch_name": NSNull(),
                        "target_track_selection_verified": false,
                        "target_track_selection_reason": HonestContract.UncertainReason.readbackMismatch.rawValue,
                        "target_track_selection_observed_index": selectedIndex as Any? ?? NSNull(),
                        "target_track_selection_verify_source": "ax_selected"
                    ]) { _, new in new }
                ))
            case .notExclusive(let alsoSelected, let unreadable):
                // #1097: a patch loaded with other tracks selected is not bound to this track alone.
                return .error(HonestContract.encodeStateC(
                    error: .trackSelectionFailed,
                    hint: "Track \(index) was not the only selected track before instrument load "
                        + "(also selected: \(alsoSelected); selection unreadable: \(unreadable))",
                    extras: selectionBase.merging([
                        "observed": NSNull(),
                        "observed_patch_name": NSNull(),
                        "target_track_selection_verified": false,
                        "target_track_selection_reason": HonestContract.UncertainReason.readbackMismatch.rawValue,
                        "target_track_selection_observed_index": index,
                        "target_track_selection_also_selected": alsoSelected,
                        "target_track_selection_unreadable": unreadable,
                        "target_track_selection_verify_source": "ax_selected"
                    ]) { _, new in new }
                ))
            case .trackDisappeared:
                return .error(HonestContract.encodeStateC(
                    error: .elementNotFound,
                    hint: "Track at index \(index) disappeared during selection verification",
                    extras: selectionBase.merging([
                        "observed": NSNull(),
                        "observed_patch_name": NSNull(),
                        "target_track_selection_verified": false,
                        "target_track_selection_reason": HonestContract.UncertainReason.readbackUnavailable.rawValue,
                        "target_track_selection_observed_index": NSNull(),
                        "target_track_selection_verify_source": "ax_selected"
                    ]) { _, new in new }
                ))
            }

            try? await Task.sleep(nanoseconds: 300_000_000)   // Library rebind to new track
        } else if let selectedTrack = selectedTrackIdentity(runtime: runtime) {
            targetTrackIndex = selectedTrack.index
            targetTrackName = selectedTrack.name ?? NSNull()
        }

        // #131 — TRACK-TYPE awareness. Loading a software-instrument Library
        // patch onto a GM Device / External MIDI strip is not a supported
        // operation: those lanes route to a General-MIDI device and bounce
        // silent (root cause of #128). Detect the unsupported target up front
        // and fail closed with a TYPED `unsupported_track_type` error instead
        // of letting selectPath produce the misleading "Library path not fully
        // resolvable". Only enforced when we have a concrete target index whose
        // header we can read; an indeterminate target falls through unchanged.
        if let idx = targetTrackIndex,
           let header = AXLogicProElements.findTrackHeader(at: idx, runtime: runtime) {
            let observedType = AXValueExtractors.extractTrackState(
                from: header, index: idx, runtime: runtime.ax
            ).type
            if observedType == .externalMIDI {
                return .error(HonestContract.encodeStateC(
                    error: .unsupportedTrackType,
                    hint: "Target track \(idx) is a GM Device / External MIDI strip; software-instrument Library patches cannot be loaded onto it. Target a Software Instrument track instead.",
                    extras: setInstrumentBaseExtras(
                        requestedPath: resolvedPath,
                        category: category,
                        preset: preset,
                        targetTrackIndex: idx,
                        targetTrackName: targetTrackName
                    ).merging([
                        "observed_track_type": observedType.rawValue,
                        "precondition": "wrong_target_type"
                    ]) { _, new in new }
                ))
            }
        }

        // #135/#141 — Library-panel PRECONDITION. selectPath walks AXStaticText
        // rows in the VISIBLE Library browser; if the panel is closed those
        // rows do not exist and selectPath fails with the misleading
        // "Library path not fully resolvable" even when the path is valid.
        // Mirror scan_all's guard: if the panel is closed, try to auto-open it
        // (Y), settle, and re-check; if it still cannot be staged, fail closed
        // with a TYPED `library_panel_unavailable` error and an actionable hint
        // — NOT ax_write_failed.
        if !staging.isPanelOpen(runtime) {
            await staging.openPanel(runtime)
            try? await Task.sleep(nanoseconds: 400_000_000)   // panel slide-in settle
            if !staging.isPanelOpen(runtime) {
                return .error(HonestContract.encodeStateC(
                    error: .libraryPanelUnavailable,
                    hint: "Library panel remained unavailable after the bounded automatic open attempt; set_instrument terminated before target selection.",
                    extras: setInstrumentBaseExtras(
                        requestedPath: resolvedPath,
                        category: category,
                        preset: preset,
                        targetTrackIndex: targetTrackIndex as Any? ?? NSNull(),
                        targetTrackName: targetTrackName
                    ).merging([
                        "precondition": "panel_closed",
                        "recovery_attempted": "open_panel",
                        "human_intervention_required": false,
                        "human_intervention_requests": 0,
                        "human_dependent_transitions": 0,
                        "terminal": true,
                        "terminal_scope": "mcp_request_only",
                    ]) { _, new in new }
                ))
            }
        }

        // #135/#141 — PRE-RESOLVE the requested path against the cached
        // inventory (read-only, no live AX). This distinguishes a genuine
        // "path does not exist" (terminal precondition — do NOT attempt nav)
        // from "path exists but live AX nav failed" (still surfaces below as
        // ax_write_failed, a retry/timing signal). `resolvePath` returns nil
        // when no cache is available, in which case we attempt nav as before.
        if let pathKind = staging.resolvePathKind(resolvedPath), pathKind != .leaf {
            return .error(HonestContract.encodeStateC(
                error: .folderNotPreset,
                hint: "Library path '\(resolvedPath)' resolves to a \(pathKind.rawValue), not a loadable preset leaf; set_instrument terminated before Library navigation.",
                extras: setInstrumentBaseExtras(
                    requestedPath: resolvedPath,
                    category: category,
                    preset: preset,
                    targetTrackIndex: targetTrackIndex as Any? ?? NSNull(),
                    targetTrackName: targetTrackName
                ).merging([
                    "precondition": "folder_path",
                    "path_kind": pathKind.rawValue,
                    "next_machine_action": "logic_tracks.scan_library",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                ]) { _, new in new }
            ))
        }
        if staging.resolvePath(resolvedPath) == false {
            return .error(HonestContract.encodeStateC(
                error: .pathNotInLibrary,
                hint: "Library path '\(resolvedPath)' was not found in the scanned inventory; set_instrument terminated before Library navigation.",
                extras: setInstrumentBaseExtras(
                    requestedPath: resolvedPath,
                    category: category,
                    preset: preset,
                    targetTrackIndex: targetTrackIndex as Any? ?? NSNull(),
                    targetTrackName: targetTrackName
                ).merging([
                    "precondition": "missing_path",
                    "next_machine_action": "logic_tracks.scan_library",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                ]) { _, new in new }
            ))
        }

        // v3.0.4 — walk every segment in order. For 2-segment paths this
        // behaves exactly like the prior selectCategory + selectPreset pair.
        // For 3+ segment paths (Synthesizer/Bass/Acid Etched Bass), each
        // intermediate segment slides the Library view so the next segment's
        // column-2 lookup resolves against the correct subfolder.
        // #131 robustness — bound the live Library navigation with a hard
        // deadline. An invalid path (or a panel left in a bad state by a prior
        // invalid attempt) can make the AX traversal stall far past any client
        // timeout, hanging the stdio loop. Fail closed with a typed State C
        // instead of hanging. The happy path resolves in a few seconds, well
        // under this ceiling.
        let navOutcome = await AccessibilityChannel.runWithDeadline(
            seconds: Self.setInstrumentLibraryNavigationDeadlineSeconds
        ) {
            LibraryAccessor.selectPath(segments: pathSegments, runtime: runtime, library: libraryRuntime)
        }
        guard let didSelect = navOutcome else {
            // #222 — leave the Library panel in a known-open baseline before
            // returning, so a subsequent set_instrument is not poisoned by a
            // panel the abandoned navigation left closed/wedged (the reported
            // cascade: later attempts saw `library_panel_unavailable` even after
            // re-opening). See `restageLibraryPanelAfterFailure`.
            let restaged = await Self.restageLibraryPanelAfterFailure(staging: staging, runtime: runtime)
            return .error(HonestContract.encodeStateC(
                error: .readbackUnavailable,
                hint: Self.setInstrumentLibraryNavigationTimeoutHint,
                extras: setInstrumentBaseExtras(
                    requestedPath: resolvedPath,
                    category: category,
                    preset: preset,
                    targetTrackIndex: targetTrackIndex as Any? ?? NSNull(),
                    targetTrackName: targetTrackName
                ).merging([
                    "precondition": "library_nav_timeout",
                    "panel_open_after_failure": restaged.panelOpen,
                    "panel_restaged_after_failure": restaged.reopened,
                ]) { _, new in new }
            ))
        }
        guard didSelect else {
            // v3.1.0 (T2) — `selectPath` returns false when any segment's AX
            // write failed OR the segment's AXStaticText was not found in the
            // currently-visible browser. Both are hard failures — the patch
            // never loaded.
            //
            // v3.1.0 (Ralph-2 / M-1) — State C returns via `.error(...)` to
            // match `track.select`'s State C envelope. Previously this was
            // `.success(...)` which masked isError:false on the MCP wire and
            // broke clients switching on envelope-level error state.
            // #222 — a failed finder-column navigation can leave the panel
            // closed/drilled, so before returning we re-stage it to a
            // known-open baseline. This makes the failure NON-CASCADING: the
            // next set_instrument starts from an open panel instead of a
            // `library_panel_unavailable` inherited from this attempt. The
            // returned error stays the deterministic `ax_write_failed` (the
            // path genuinely did not resolve); the side effect is the no-drift
            // guarantee, surfaced via `panel_open_after_failure`.
            let restaged = await Self.restageLibraryPanelAfterFailure(staging: staging, runtime: runtime)
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "Library path not fully resolvable: \(resolvedPath)",
                extras: setInstrumentBaseExtras(
                    requestedPath: resolvedPath,
                    category: category,
                    preset: preset,
                    targetTrackIndex: targetTrackIndex as Any? ?? NSNull(),
                    targetTrackName: targetTrackName
                ).merging([
                    "precondition": "library_nav_failed",
                    "panel_open_after_failure": restaged.panelOpen,
                    "panel_restaged_after_failure": restaged.reopened,
                ]) { _, new in new }
            ))
        }
        try? await Task.sleep(nanoseconds: 800_000_000) // let Logic load the instrument

        // v3.1.0 (T2) — Honest Contract read-back. The Library Panel's
        // AXList reports the currently-selected preset via its
        // `AXSelectedChildren` attribute. When present and matching, we
        // return State A (verified:true). When present but different, State
        // B with `readback_mismatch`. When not exposed at all (Logic build
        // dependent), State B with `readback_unavailable`.
        let observed = AccessibilityChannel.readBackLibraryPreset(runtime: runtime)
        var base = setInstrumentBaseExtras(
            requestedPath: resolvedPath,
            category: category,
            preset: preset,
            targetTrackIndex: targetTrackIndex as Any? ?? NSNull(),
            targetTrackName: targetTrackName
        )
        base["observed"] = observed ?? NSNull()
        base["observed_patch_name"] = observed ?? NSNull()
        base["verify_source"] = "library_selected_children"
        if requestedTrackIndex != nil {
            base["target_track_selection_verified"] = true
            base["target_track_selection_reason"] = "verified"
            base["target_track_selection_observed_index"] = targetTrackIndex as Any? ?? NSNull()
            base["target_track_selection_verify_source"] = "ax_selected"
        }
        if let observed {
            if observed == preset {
                return .success(HonestContract.encodeStateA(
                    extras: base.merging(["readback_state": "verified"]) { _, new in new }
                ))
            }
            return .success(HonestContract.encodeStateB(
                reason: .readbackMismatch,
                extras: base.merging([
                    "readback_state": HonestContract.UncertainReason.readbackMismatch.rawValue
                ]) { _, new in new }
            ))
        }
        return .success(HonestContract.encodeStateB(
            reason: .readbackUnavailable,
            extras: base.merging([
                "readback_state": HonestContract.UncertainReason.readbackUnavailable.rawValue
            ]) { _, new in new }
        ))
    }

    /// #222 — after a failed `set_instrument` navigation, leave the Library
    /// panel in a known-open baseline so the failure does not cascade into the
    /// next attempt (the reported symptom: a later `set_instrument` reported
    /// `library_panel_unavailable` because a prior failed nav left the panel
    /// closed/wedged). The Library key command is a TOGGLE, so we re-open ONLY when the panel is
    /// actually closed — never re-toggle an already-open panel shut. Returns
    /// the observed post-failure panel state for the response diagnostics.
    private static func restageLibraryPanelAfterFailure(
        staging: LibraryPanelStaging,
        runtime: AXLogicProElements.Runtime
    ) async -> (panelOpen: Bool, reopened: Bool) {
        if staging.isPanelOpen(runtime) {
            return (panelOpen: true, reopened: false)
        }
        await staging.openPanel(runtime)
        try? await Task.sleep(nanoseconds: 400_000_000) // panel slide-in settle
        return (panelOpen: staging.isPanelOpen(runtime), reopened: true)
    }

    private static func setInstrumentBaseExtras(
        requestedPath: String,
        category: String,
        preset: String,
        targetTrackIndex: Any,
        targetTrackName: Any
    ) -> [String: Any] {
        [
            "requested": preset,
            "requested_patch_name": preset,
            "requested_category": category,
            "requested_path": requestedPath,
            "category": category,
            "preset": preset,
            "path": requestedPath,
            "target_track_index": targetTrackIndex,
            "target_track_name": targetTrackName
        ]
    }

    private static func selectedTrackIdentity(
        runtime: AXLogicProElements.Runtime
    ) -> (index: Int, name: String?)? {
        let headers = AXLogicProElements.allTrackHeaders(runtime: runtime)
        for (index, header) in headers.enumerated() {
            guard AXValueExtractors.extractSelectedState(header, runtime: runtime.ax) == true else {
                continue
            }
            let state = AXValueExtractors.extractTrackState(from: header, index: index, runtime: runtime.ax)
            let trimmed = state.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return (index, trimmed.isEmpty ? nil : trimmed)
        }
        return nil
    }

}
