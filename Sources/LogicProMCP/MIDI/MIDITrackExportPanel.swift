@preconcurrency import ApplicationServices
import Foundation
import Darwin
import CoreGraphics

/// Keep panel evidence across later SMF parsing or temporary-name failures.
@MainActor final class MIDIExportUI {
    nonisolated init() {}
    var panel: String?
    var unfinished: String?
}

enum MIDIExportContext {
    @TaskLocal static var ui: MIDIExportUI?
}

/// Whole-project MIDI route. It changes neither region selection nor Cycle.
/// The caller owns acquisition and supplies the original project window.
@MainActor
final class MIDITrackExportPanel {
    enum Failure: Error, Equatable {
        case unavailable(String)
    }

    private struct AttributeReadError: Error {
        let attribute: String
        let status: Int32
    }

    private let window: AXUIElement
    private let document: String
    private let runtime: AXLogicProElements.Runtime
    private let permittingAction: @MainActor () -> Bool
    private let sleep: @MainActor (UInt64) async throws -> Void
    private let permittingCleanup: @MainActor () -> Bool
    private let now: @MainActor () -> ContinuousClock.Instant
    private let fallbackDeadline: ContinuousClock.Instant
    private let lastFolder: @MainActor () -> URL?
    // Leave three seconds for Cancel, then five for track revalidation,
    // temporary-name restoration, publication and the terminal response.
    private var requestDeadline: ContinuousClock.Instant {
        OperationTraceContext.current?.deadline ?? fallbackDeadline
    }
    private var cutoff: ContinuousClock.Instant {
        requestDeadline.advanced(by: closing ? .seconds(-5) : .seconds(-8))
    }
    private var closing = false
    private var started = false

    init(window: AXUIElement, document: String, runtime: AXLogicProElements.Runtime = .production,
         permittingAction: @escaping @MainActor () -> Bool,
         permittingCleanup: (@MainActor () -> Bool)? = nil,
         now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
         deadline: ContinuousClock.Instant? = nil,
         lastFolder: (@MainActor () -> URL?)? = nil,
         sleep: @escaping @MainActor (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) {
        self.now = now
        self.fallbackDeadline = deadline ?? now().advanced(by: .seconds(DeadlineClass.long.seconds))
        self.window = window; self.document = document; self.runtime = runtime
        self.permittingCleanup = permittingCleanup ?? permittingAction
        self.permittingAction = permittingAction; self.sleep = sleep
        self.lastFolder = lastFolder ?? { Self.lastSaveFolder(of: runtime.logicProPID()) }
    }

    /// The folder macOS opens an application's next save panel with: the one it saved to last.
    private static func lastSaveFolder(of pid: pid_t?) -> URL? {
        guard let bundle = pid.flatMap(ProcessUtils.bundleIDForPID) else { return nil }
        CFPreferencesAppSynchronize(bundle as CFString)
        guard let bookmark = CFPreferencesCopyAppValue("NSOSPLastRootDirectory" as CFString, bundle as CFString) as? Data else { return nil }
        var stale = false
        return try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                        relativeTo: nil, bookmarkDataIsStale: &stale)
    }

    /// The folder the panel stands in. On 13.0.1 it cannot be moved without a key: setting AXURL of its location
    /// answers 0 and does nothing (12-29). It shows only the folder's name, so that name has to be the name of the
    /// folder used last or of the project's own. A folder that macOS translates is taken from the record alone.
    private func shownFolder(in panel: AXUIElement) throws -> URL? {
        guard let popup = try unique(identifier: "where popup", role: "AXPopUpButton", in: panel, optional: true),
              let shown = try string(kAXValueAttribute as String, of: popup), !shown.isEmpty else { return nil }
        let last = lastFolder()?.standardizedFileURL
        let project = URL(string: document)?.deletingLastPathComponent().standardizedFileURL
        let name = shown.precomposedStringWithCanonicalMapping
        if let folder = [last, project].compactMap({ $0 })
            .first(where: { $0.lastPathComponent.precomposedStringWithCanonicalMapping == name }) { return folder }
        guard let last, FileManager.default.fileExists(atPath: last.appendingPathComponent(".localized").path) else { return nil }
        return last
    }

    func exportAll(to destination: URL) async throws {
        guard !started else { throw Failure.unavailable("export_already_attempted") }
        started = true
        guard destination.isFileURL, destination.pathExtension == "mid",
              ExportTemporaryFiles.isManagedTemporaryExportFile(destination.path),
              access(destination.deletingLastPathComponent().path, W_OK | X_OK) == 0,
              !FileManager.default.fileExists(atPath: destination.path) else {
            throw Failure.unavailable("destination_not_new_managed_temporary_file")
        }
        let app = try currentApp()
        guard try mainWindow(in: app).map({ CFEqual($0, window) }) == true else {
            throw Failure.unavailable("original_window_not_main")
        }
        guard AXLogicProElements.dialogPresenceReason(runtime: runtime) == .noBlockingWindow else {
            throw Failure.unavailable("preexisting_dialog_or_unreadable_modal_state")
        }
        let originalWindows = try windows(app)
        let directory = destination.deletingLastPathComponent()
        var initial = stat()
        guard lstat(directory.path, &initial) == 0, initial.st_mode & S_IFMT == S_IFDIR,
              initial.st_uid == geteuid(), initial.st_mode & 0o077 == 0 else {
            throw Failure.unavailable("private_directory_unverified")
        }
        let token = "LPM-" + UUID().uuidString
        let basename = token + ".mid"
        var source = directory.appendingPathComponent(basename)
        var delivered = false
        var ownedPanel: AXUIElement?
        var ownedSheet: AXUIElement?
        var pressed = false
        var cleanupAttempted = false
        var stage = "open_save_panel"
        do {
            // A descendant census of AXMenuBar visits unrelated commands and
            // their dynamic submenus. Read only the three sibling lists.
            func exportItem() throws -> AXUIElement {
                switch AXLogicProElements.menuItemRead(labelPath: [AXLocalePolicy.fileMenuBar,
                        AXLocalePolicy.exportMenuItem, AXLocalePolicy.allMIDITracksAsMIDIFileMenuItem], runtime: runtime) {
                case .found(let item): return item
                case .absent: throw Failure.unavailable("file_export_all_midi_missing")
                case .unreadable(let key, let status): throw Failure.unavailable("file_export_all_midi:\(key):\(status)")
                }
            }
            func openPanel() async throws -> (panel: AXUIElement, name: AXUIElement) {
                let listed = try exportItem(), leaf: AXUIElement
                // LB-82: a closed menu can still show the item disabled, as in a project just opened. Opening the menu
                // brings the mark up to date and can replace the submenu's items (LB-149), so the item is looked up again.
                // Two constants: Swift 6.4 refuses one variable that is sent across the await and read by the closure below.
                if AccessibilityChannel.menuItemShownEnabled(listed, runtime: runtime) == false {
                    guard await AccessibilityChannel.refreshMenu(of: listed, runtime) else { throw Failure.unavailable("file_menu_stayed_open") }
                    leaf = try exportItem()
                } else {
                    leaf = listed
                }
                try act(leaf, action: kAXPressAction as String, beforeAction: {
                    guard AXLocalePolicy.allMIDITracksAsMIDIFileMenuItem.matches(
                        try self.string(kAXTitleAttribute as String, of: leaf), mode: .exactStrict),
                        try self.mainWindow(in: app).map({ CFEqual($0, self.window) }) == true,
                        try self.sameWindows(app, originalWindows) else { throw Failure.unavailable("menu_scope_changed") }
                })
                pressed = true
                let panel = try await wait("save_panel") {
                    let candidates = try self.windows(app).filter { candidate in
                        !originalWindows.contains(where: { CFEqual($0, candidate) })
                    }
                    guard candidates.count <= 1 else { throw Failure.unavailable("ambiguous_new_windows:" + candidates.map { self.message($0) }.joined(separator: " | ")) }
                    guard let panel = candidates.first else { return nil }
                    guard AXHelpers.getIdentifier(panel, runtime: self.runtime.ax) == "save-panel",
                          AXHelpers.getRole(panel, runtime: self.runtime.ax) == kAXWindowRole as String else {
                        throw Failure.unavailable("unexpected_new_window:" + self.message(panel))
                    }
                    return panel
                }
                ownedPanel = panel
                MIDIExportContext.ui?.panel = "unconfirmed"
                stage = "save_panel_ready"
                try assertOwned(panel, app: app)
                guard try sheet(in: panel) == nil else { throw Failure.unavailable("unexpected_sheet") }
                let filename = try await wait("filename") {
                    try self.assertOwned(panel, app: app)
                    return try self.unique(identifier: "saveAsNameTextField", role: "AXTextField", in: panel, optional: true)
                }
                return (panel, filename)
            }
            /// The folder the file will be saved in, once it is known; nil when it does not become known.
            func standingFolder(of panel: AXUIElement, within limit: Duration) async throws -> URL? {
                var place: URL?
                do {
                    _ = try await wait("save_folder_unknown", allowingRetiringElement: true, limit: limit) {
                        try self.assertOwned(panel, app: app)
                        place = try self.shownFolder(in: panel)
                        return place == nil ? nil : panel
                    }
                } catch Failure.unavailable("save_folder_unknown") { return nil }
                return place
            }
            // The file is saved where the panel stands, under a name of its own, and moved from there.
            var opened = try await openPanel()
            var found = try await standingFolder(of: opened.panel, within: .seconds(2))
            if found == nil {
                // LB-248: Logic opens this panel in the folder of its last export, and an import has put its own
                // folder in macOS's record since. Closing the panel records the folder it stood in, so the second
                // one can be told. Nothing has been written yet.
                try await close(opened.panel, sheet: nil, app: app, original: originalWindows)
                guard try sameWindows(app, originalWindows) else { throw Failure.unavailable("save_folder_unknown") }
                ownedPanel = nil
                pressed = false
                opened = try await openPanel()
                found = try await standingFolder(of: opened.panel, within: .seconds(4))
            }
            let (panel, name) = opened
            guard let place = found else { throw Failure.unavailable("save_folder_unknown") }
            var standing = stat()
            guard stat(place.path, &standing) == 0, standing.st_mode & S_IFMT == S_IFDIR,
                  access(place.path, W_OK | X_OK) == 0 else { throw Failure.unavailable("save_folder_not_writable") }
            source = place.appendingPathComponent(basename)
            try await setValue(basename, on: name)
            let save = try await wait("save_button_unavailable", allowingRetiringElement: true, limit: .seconds(10)) {
                try self.assertOwned(panel, app: app)
                guard try self.sheet(in: panel) == nil else { throw Failure.unavailable("unexpected_sheet") }
                guard let button = try self.unique(identifier: "OKButton", role: "AXButton", in: panel, optional: true) else { return nil }
                guard AXHelpers.getAttribute(button, kAXEnabledAttribute as String, runtime: self.runtime.ax) == true else { return nil }
                return button
            }
            stage = "save"
            // Renew the exact controls after the final field write.
            try assertOwned(panel, app: app)
            guard try sheet(in: panel) == nil,
                  !FileManager.default.fileExists(atPath: destination.path) else { throw Failure.unavailable("destination_changed") }
            try assertOwned(panel, app: app)
            try act(save, action: kAXPressAction as String, panel: panel, app: app, beforeAction: {
                // The Save capability read can outlive the earlier folder and
                // filename proof. Renew the exact controls and destination
                // after that read, not just the enclosing panel's identity.
                var live = stat()
                guard try self.sameWindows(app, originalWindows + [panel]), try self.sheet(in: panel) == nil,
                      try self.shownFolder(in: panel) == place, stat(place.path, &live) == 0,
                      live.st_dev == standing.st_dev, live.st_ino == standing.st_ino,
                      !FileManager.default.fileExists(atPath: source.path),
                      let currentName = try self.unique(identifier: "saveAsNameTextField", role: kAXTextFieldRole as String, in: panel),
                      let currentSave = try self.unique(identifier: "OKButton", role: kAXButtonRole as String, in: panel),
                      CFEqual(currentName, name), CFEqual(currentSave, save),
                      try self.string(kAXValueAttribute as String, of: currentName)?.utf8.elementsEqual(basename.utf8) == true,
                      !FileManager.default.fileExists(atPath: destination.path) else {
                    throw Failure.unavailable("destination_changed")
                }
                try self.assertOwned(panel, app: app)
            })
            stage = "save_panel_closed"
            var incoming = Artifact()
            var artifact = Artifact()
            var asking: (window: AXUIElement, since: ContinuousClock.Instant)?
            while now() < cutoff {
                try Task.checkCancellation()
                _ = try currentApp()
                if !delivered, let proof = ExportStaging.identity(source.path), try incoming.observe(source) {
                    try ExportCapture.move(source.path, to: destination.path, token: token, revision: proof)
                    delivered = true
                }
                let ready = delivered ? try artifact.observe(destination) : false
                let current = try windows(app)
                let visible = current.contains { CFEqual($0, panel) }
                MIDIExportContext.ui?.panel = visible ? "still_open" : "closed"
                // A stable parsed file, a retired Save panel and the original
                // project back in front prove completion. A passive window
                // cannot veto that evidence or obscure another window's alert.
                let prompt = current.first { candidate in
                    !CFEqual(candidate, panel) && !originalWindows.contains { CFEqual($0, candidate) }
                        && hasButton(candidate)
                }
                if let prompt {
                    if let seen = asking, CFEqual(seen.window, prompt) {
                        if seen.since.duration(to: now()) >= .seconds(2) {
                            throw Failure.unavailable("new_window:" + message(prompt))
                        }
                    } else { asking = (prompt, now()) }
                } else {
                    asking = nil
                    if !visible, ready, let main = try? mainWindow(in: app), CFEqual(main, window) { return }
                }
                if visible {
                    do {
                        if let choice = try sheet(in: panel) {
                            ownedSheet = choice
                            throw Failure.unavailable("save_sheet:" + message(choice))
                        }
                    } catch let error as AttributeReadError where AXHelpers.AXStatusError(raw: error.status).isTransientDuringRebuild {
                        // The sheet or panel retired between AX reads. Recheck
                        // the window set before treating the next read as final.
                        MIDIExportContext.ui?.panel = "unconfirmed"
                    }
                }
                try await pause()
            }
            if let asking, try windows(app).contains(where: { CFEqual($0, asking.window) }) {
                throw Failure.unavailable("new_window:" + message(asking.window))
            }
            // A completed SMF can outlive the UI transition. Only cancel the
            // original panel, then retain the file for the normal binding checks.
            guard artifact.complete else {
                if !FileManager.default.fileExists(atPath: destination.path) {
                    throw Failure.unavailable("destination_file_missing")
                }
                throw MIDITrackFileExport.Failure.unreadableArtifact
            }
            try Task.checkCancellation()
            _ = try currentApp()
            cleanupAttempted = true
            do {
                closing = true
                defer { closing = false }
                try? await close(panel, sheet: nil, app: app, original: originalWindows)
            }
            try Task.checkCancellation()
            _ = try currentApp()
            guard try artifact.observe(destination) else { throw MIDITrackFileExport.Failure.unreadableArtifact }
        } catch {
            if stage == "save_panel_closed", !delivered {
                // The name was made for this export, so the file under it is ours. Logic can still write it later.
                var left = stat()
                if lstat(source.path, &left) != 0 || left.st_mode & S_IFMT != S_IFREG || unlink(source.path) != 0 {
                    MIDIExportContext.ui?.unfinished = source.path
                }
            }
            if pressed && !cleanupAttempted {
                await Task { @MainActor [ownedPanel, ownedSheet, stage] in
                    self.closing = true
                    defer { self.closing = false }
                    guard let owner = try? self.currentApp(), CFEqual(owner, app) else { return }
                    var panel = ownedPanel
                    if panel == nil, let current = try? self.windows(app) {
                        let new = current.filter { row in !originalWindows.contains { CFEqual(row, $0) } }
                        if new.count == 1, let candidate = new.first,
                           AXHelpers.getRole(candidate, runtime: self.runtime.ax) == "AXWindow",
                           AXHelpers.getIdentifier(candidate, runtime: self.runtime.ax) == "save-panel" {
                            panel = candidate
                        }
                    }
                    guard let panel else { return }
                    // Cancellation can arrive between the opening action and
                    // the first read of the surface it created.
                    var sheet = ownedSheet
                    if sheet == nil, let pending = try? self.sheet(in: panel) {
                        if stage == "save_panel_closed" {
                            sheet = pending
                        }
                    }
                    try? await self.close(panel, sheet: sheet, app: app, original: originalWindows)
                }.value
            } else if !pressed, let current = try? currentApp(), CFEqual(current, app),
                      (try? sameWindows(app, originalWindows)) == true {
                MIDIExportContext.ui?.panel = "not_opened"
            }
            if let read = error as? AttributeReadError {
                throw Failure.unavailable("\(stage):panel_attribute_unreadable:\(read.attribute):\(read.status)")
            }
            if case Failure.unavailable(let detail) = error {
                throw Failure.unavailable("\(stage):\(detail)")
            }
            throw error
        }
    }

    private func pause() async throws {
        let remaining = now().duration(to: cutoff)
        guard remaining > .zero else { return }
        let interval = min(remaining, .milliseconds(100))
        try await sleep(UInt64(interval.components.attoseconds / 1_000_000_000))
    }

    // Validate once per stable file revision. A writer may pause even in
    // the middle of a declared MTrk. Size alone never authorizes success.
    private struct Artifact {
        private struct Revision: Equatable {
            let inode: ino_t
            let size: off_t
            let seconds: time_t
            let nanoseconds: Int
        }
        private var previous: Revision?
        private var parsed = false
        private(set) var complete = false

        @MainActor mutating func observe(_ url: URL) throws -> Bool {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                self = Artifact()
                return false
            }
            guard info.st_mode & S_IFMT == S_IFREG else { throw MIDITrackFileExport.Failure.unreadableArtifact }
            let current = Revision(inode: info.st_ino, size: info.st_size,
                                   seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
            guard current == previous else {
                previous = current
                parsed = false
                complete = false
                return false
            }
            if !parsed, current.size > 0 {
                let data = try MIDITrackFileExport.readRegularArtifact(url)
                guard data.count == current.size else { return false }
                complete = ((try? SMFReader.parseDocument(data).trackCount) ?? 0) > 0
                parsed = true
            }
            return complete
        }
    }

    private func hasButton(_ surface: AXUIElement) -> Bool {
        AXHelpers.findDescendant(of: surface, role: kAXButtonRole, maxDepth: 5, runtime: runtime.ax) != nil
    }

    private func message(_ surface: AXUIElement) -> String {
        var parts: [String] = []
        func collect(_ node: AXUIElement, _ depth: Int) {
            guard depth < 5, parts.count < 6, now() < cutoff else { return }
            let role = AXHelpers.getRole(node, runtime: runtime.ax)
            if let title = AXHelpers.getTitle(node, runtime: runtime.ax), !title.isEmpty { parts.append(title) }
            if role == "AXStaticText", let value: String = AXHelpers.getAttribute(node, "AXValue", runtime: runtime.ax) {
                parts.append(value)
            }
            if depth == 0 || role == "AXGroup" || role == "AXScrollArea" {
                for child in ((try? children(node)) ?? []).prefix(16) { collect(child, depth + 1) }
            }
        }
        collect(surface, 0)
        if parts.isEmpty { return AXHelpers.getIdentifier(surface, runtime: runtime.ax) ?? "unlabelled_alert" }
        return String(parts.joined(separator: " | ").prefix(400))
    }

    private func currentApp() throws -> AXUIElement {
        let permitted = closing ? permittingCleanup : permittingAction
        guard now() < requestDeadline, permitted(), let app = AXLogicProElements.appRoot(runtime: runtime),
              try windows(app).filter({ CFEqual($0, window) }).count == 1,
              case .success(.some(let current)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime),
              document.utf8.elementsEqual(current.utf8), permitted() else {
            throw Failure.unavailable("project_custody_lost")
        }
        return app
    }

    private func assertOwned(_ panel: AXUIElement, app: AXUIElement) throws {
        try Task.checkCancellation()
        guard CFEqual(try currentApp(), app),
              try windows(app).filter({ CFEqual($0, panel) }).count == 1,
              try string(kAXIdentifierAttribute as String, of: panel) == "save-panel",
              try mainWindow(in: app).map({ CFEqual($0, window) || CFEqual($0, panel) }) == true else {
            throw Failure.unavailable("owned_save_panel_lost")
        }
    }

    private func windows(_ app: AXUIElement) throws -> [AXUIElement] {
        guard case .success(.elements(let values)) = AXHelpers.getAXUIElementArrayRead(app, kAXWindowsAttribute as String, runtime: runtime.ax) else {
            throw Failure.unavailable("windows_unreadable")
        }
        return values
    }

    private func sameWindows(_ app: AXUIElement, _ expected: [AXUIElement]) throws -> Bool {
        let current = try windows(app)
        return current.count == expected.count && expected.allSatisfy { old in
            current.filter { CFEqual(old, $0) }.count == 1
        }
    }

    private func sheet(in panel: AXUIElement) throws -> AXUIElement? {
        let sheets = try children(panel).filter { try string("AXRole", of: $0) == "AXSheet" }
        guard sheets.count <= 1 else { throw Failure.unavailable("ambiguous_panel_sheets") }
        return sheets.first
    }

    private func children(_ element: AXUIElement) throws -> [AXUIElement] {
        switch AXHelpers.childrenResult(element, runtime: runtime.ax) {
        case .success(let values): return values
        case .failure(let error) where error.isDefinitiveAbsence: return []
        case .failure(let error): throw AttributeReadError(attribute: "AXChildren", status: error.raw)
        }
    }

    private func close(_ panel: AXUIElement, sheet owned: AXUIElement?, app: AXUIElement,
                       original: [AXUIElement]) async throws {
        defer {
            if let current = try? windows(app) {
                if current.contains(where: { CFEqual($0, panel) }) {
                    MIDIExportContext.ui?.panel = "still_open"
                } else if current.count == original.count && original.allSatisfy({ old in
                    current.contains { CFEqual($0, old) }
                }) {
                    MIDIExportContext.ui?.panel = "closed"
                } else {
                    MIDIExportContext.ui?.panel = "unconfirmed"
                }
            } else {
                MIDIExportContext.ui?.panel = "unconfirmed"
            }
        }
        @MainActor func check() throws {
            guard now() < cutoff else { throw Failure.unavailable("cleanup_deadline") }
            try assertOwned(panel, app: app)
            guard try sameWindows(app, original + [panel]) else { throw Failure.unavailable("windows_changed") }
        }
        if try sameWindows(app, original),
           try mainWindow(in: app).map({ CFEqual($0, window) }) == true {
            return
        }
        try check()
        if let choice = try sheet(in: panel) {
            guard let owned, CFEqual(choice, owned) else { return }
            let cancelRole: AXUIElement? = AXHelpers.getAttribute(choice, kAXCancelButtonAttribute as String, runtime: runtime.ax)
            let buttons = try descendants(choice).filter { node in
                guard try string("AXRole", of: node) == "AXButton" else { return false }
                let id = try string("AXIdentifier", of: node)
                if cancelRole.map({ CFEqual($0, node) }) == true { return true }
                if id == "CancelButton" { return true }
                return AXLocalePolicy.cancelButton.matches(try string("AXTitle", of: node), mode: .exactStrict)
            }
            guard buttons.count == 1, let button = buttons.first else { return }
            try check()
            guard let current = try sheet(in: panel), CFEqual(current, choice) else { return }
            _ = AXHelpers.performAction(button, kAXPressAction as String, runtime: runtime.ax)
            _ = try await wait("sheet_closed", allowingRetiringElement: true) {
                try check()
                return try self.sheet(in: panel) == nil ? panel : nil
            }
        }
        let cancel = try required(identifier: "CancelButton", role: "AXButton", in: panel)
        try check()
        guard try sheet(in: panel) == nil else { return }
        _ = AXHelpers.performAction(cancel, kAXPressAction as String, runtime: runtime.ax)
        _ = try await wait("cancel_closed") {
            guard try self.sameWindows(app, original),
                  try self.mainWindow(in: app).map({ CFEqual($0, self.window) }) == true else { return nil }
            return self.window
        }
    }

    private func descendants(_ root: AXUIElement) throws -> [AXUIElement] {
        var nodes: [AXUIElement] = []
        var seen: [CFHashCode: [AXUIElement]] = [:]
        func visit(_ element: AXUIElement, depth: Int) throws {
            try Task.checkCancellation()
            guard depth < 24, nodes.count < 10_000, now() < cutoff else {
                throw Failure.unavailable("panel_tree_limit:\(nodes.count):\(depth)")
            }
            for child in try children(element) {
                let hash = CFHash(child)
                guard !(seen[hash] ?? []).contains(where: { CFEqual($0, child) }) else { throw Failure.unavailable("panel_tree_repeated_object") }
                seen[hash, default: []].append(child)
                nodes.append(child); try visit(child, depth: depth + 1)
            }
        }
        try visit(root, depth: 0)
        return nodes
    }

    private func unique(identifier: String, role: String, in root: AXUIElement, optional: Bool = false) throws -> AXUIElement? {
        let matches = try controls(root).filter {
            guard try string(kAXRoleAttribute as String, of: $0) == role else { return false }
            return try string(kAXIdentifierAttribute as String, of: $0) == identifier
        }
        guard matches.count <= 1, optional || matches.count == 1 else { throw Failure.unavailable("panel_control_unavailable_or_ambiguous:\(identifier)") }
        return matches.first
    }

    private func required(identifier: String, role: String, in root: AXUIElement) throws -> AXUIElement {
        guard let result = try unique(identifier: identifier, role: role, in: root) else { throw Failure.unavailable("panel_control_missing:\(identifier)") }
        return result
    }

    // As in ExportPanel, the controls live on the panel or one split
    // deeper. Never search the contents of a file listing for a button.
    private func controls(_ panel: AXUIElement) throws -> [AXUIElement] {
        let direct = try children(panel)
        let splits = try direct.filter { try string("AXRole", of: $0) == "AXSplitGroup" }
        return try direct + splits.flatMap { try children($0) }
    }

    private func string(_ attribute: String, of element: AXUIElement) throws -> String? {
        let raw: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(element, attribute, runtime: runtime.ax)
        switch raw {
        case .success(.none): return nil
        case .failure(let error) where error.isDefinitiveAbsence: return nil
        case .success(.some(let value)):
            guard CFGetTypeID(value) == CFStringGetTypeID(), let result = value as? String else {
                throw Failure.unavailable("malformed_panel_attribute:\(attribute)")
            }
            return result
        case .failure(let error): throw AttributeReadError(attribute: attribute, status: error.raw)
        }
    }

    private func mainWindow(in app: AXUIElement) throws -> AXUIElement? {
        let raw: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(app, kAXMainWindowAttribute as String, runtime: runtime.ax)
        guard case .success(.some(let value)) = raw, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            throw Failure.unavailable("main_window_unreadable")
        }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private func setValue(_ value: String, on element: AXUIElement) async throws {
        try Task.checkCancellation(); _ = try currentApp()
        _ = AXHelpers.setAttribute(element, kAXValueAttribute as String, value as CFString, runtime: runtime.ax)
        _ = try await wait("field_value") {
            try self.string("AXValue", of: element)?.utf8.elementsEqual(value.utf8) == true ? element : nil
        }
    }

    private func act(_ element: AXUIElement, action: String, panel: AXUIElement? = nil, app: AXUIElement? = nil,
                     beforeAction: (@MainActor () throws -> Void)? = nil) throws {
        try Task.checkCancellation(); _ = try currentApp()
        let raw: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(element, kAXEnabledAttribute as String, runtime: runtime.ax)
        guard case .success(.some(let value)) = raw, CFGetTypeID(value) == CFBooleanGetTypeID(),
              (value as? Bool) == true else { throw Failure.unavailable("control_disabled_or_unreadable") }
        if let panel, let app { try assertOwned(panel, app: app) }
        else { _ = try currentApp() }
        try beforeAction?()
        if AXHelpers.controlLookupStopped { throw CancellationError() }
        guard now() < cutoff else { throw Failure.unavailable("request_deadline_reserve") }
        _ = AXHelpers.performAction(element, action, runtime: runtime.ax)
    }

    private func wait(_ stage: String, allowingRetiringElement: Bool = false, limit: Duration? = nil,
                      _ read: @MainActor () throws -> AXUIElement?) async throws -> AXUIElement {
        let end = limit.map { min(cutoff, now().advanced(by: $0)) }
        while now() < end ?? cutoff {
            try Task.checkCancellation(); _ = try currentApp()
            do {
                if let found = try read() { return found }
            } catch let error as AttributeReadError where allowingRetiringElement && error.status == AXError.invalidUIElement.rawValue {
                // A closing surface can remain in one children snapshot while
                // AppKit retires it. Reacquire read-only under the same custody;
                // never repeat Return, Save, or another action.
            }
            try await pause()
        }
        if limit != nil { throw Failure.unavailable(stage) }
        throw Failure.unavailable("panel_transition_not_observed:\(stage)")
    }
}
