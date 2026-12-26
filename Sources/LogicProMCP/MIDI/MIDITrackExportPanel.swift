@preconcurrency import ApplicationServices
import Foundation
import Darwin
import CoreGraphics

/// Keep panel evidence across later SMF parsing or temporary-name failures.
@MainActor final class MIDIExportUI {
    nonisolated init() {}
    var panel: String?
}

enum MIDIExportContext {
    @TaskLocal static var ui: MIDIExportUI?
}

/// Whole-project MIDI route. It changes neither region selection nor Cycle.
/// The caller owns acquisition and supplies the original project window.
@MainActor
final class MIDITrackExportPanel {
    struct Keyboard {
        var post: @MainActor (CGKeyCode, CGEventFlags) -> Bool

        static let production = Keyboard(post: { key, flags in
            let keys = CGEventChannel.Runtime.production
            guard keys.canPostEvents(), keys.isLogicFrontmost(),
                  let pid = keys.logicProPID(), keys.focusedApplicationPID() == pid else { return false }
            guard key == 36, flags.isEmpty else { return false }
            // This AppKit Save-panel route did not receive postToPid even
            // when that API returned true. Use the foreground event route only
            // after the caller checks the exact owned panel's keyboard focus.
            guard let source = CGEventSource(stateID: .hidSystemState) else { return false }
            var events: [CGEvent] = []
            for spec in CGEventChannel.keyEventSequence(keyCode: key, flags: flags) {
                let event: CGEvent?
                switch spec.kind {
                case .keyDown, .keyUp:
                    event = LayoutKeyResolver.keyEvent(source: source, usKeyCode: spec.keyCode, keyDown: spec.kind == .keyDown)
                case .flagsChanged:
                    event = CGEvent(source: source); event?.type = .flagsChanged
                }
                guard let event else { return false }
                event.flags = spec.flags; events.append(event)
            }
            guard keys.isLogicFrontmost(), keys.focusedApplicationPID() == pid else { return false }
            return InputGuard.production.postingKey {
                guard keys.focusedApplicationPID() == pid, keys.isLogicFrontmost() else { return false }
                for event in events { event.post(tap: .cghidEventTap) }
                return true
            }
        })
    }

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
    private let keyboard: Keyboard
    private let permittingAction: @MainActor () -> Bool
    private let sleep: @MainActor (UInt64) async throws -> Void
    private let permittingCleanup: @MainActor () -> Bool
    private let now: @MainActor () -> ContinuousClock.Instant
    private let fallbackDeadline: ContinuousClock.Instant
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
         keyboard: Keyboard = .production, permittingAction: @escaping @MainActor () -> Bool,
         permittingCleanup: (@MainActor () -> Bool)? = nil,
         now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
         deadline: ContinuousClock.Instant? = nil,
         sleep: @escaping @MainActor (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }) {
        self.now = now
        self.fallbackDeadline = deadline ?? now().advanced(by: .seconds(DeadlineClass.long.seconds))
        self.window = window; self.document = document; self.runtime = runtime
        self.permittingCleanup = permittingCleanup ?? permittingAction
        self.keyboard = keyboard; self.permittingAction = permittingAction; self.sleep = sleep
    }

    func exportAll(to destination: URL) async throws {
        guard !started else { throw Failure.unavailable("export_already_attempted") }
        started = true
        guard destination.isFileURL, destination.pathExtension == "mid",
              ExportTemporaryFiles.isManagedTemporaryExportFile(destination.path),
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
        // The innermost column can have no selected entry. Give that empty
        // private folder a unique subfolder. A MIDI file-type filter may
        // hide text files but must still allow directory navigation.
        let marker = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
        defer { _ = rmdir(marker.path) }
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
            var leaf = try exportItem()
            // LB-82: a closed menu can still show the item disabled, as in a project just opened. Opening the menu
            // brings the mark up to date and can replace the submenu's items (LB-149), so the item is looked up again.
            if AccessibilityChannel.menuItemShownEnabled(leaf, runtime: runtime) == false {
                guard await AccessibilityChannel.refreshMenu(of: leaf, runtime) else { throw Failure.unavailable("file_menu_stayed_open") }
                leaf = try exportItem()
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
            try assertKeyboardFocus(panel, app: app)
            guard try sheet(in: panel) == nil else { throw Failure.unavailable("unexpected_sheet") }
            // Logic 13 Save panels open Go to Folder on a selected-text edit.
            // Never follow an uncertain edit with another opening gesture.
            stage = "go_to_folder"
            _ = AXHelpers.setAttribute(filename, kAXSelectedTextAttribute, "/" as CFString, runtime: runtime.ax)
            let go = try await wait("go_to_folder") {
                try self.assertOwned(panel, app: app)
                guard let candidate = try self.sheet(in: panel),
                      try self.string("AXIdentifier", of: candidate) == "GoToWindow" else { return nil }
                return candidate
            }
            ownedSheet = go
            let path = try await wait("folder_field") {
                try self.unique(identifier: "PathTextField", role: "AXTextField", in: go, optional: true)
            }
            let directory = destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path
            try assertOwned(panel, app: app)
            _ = AXHelpers.setAttribute(path, kAXFocusedAttribute as String, kCFBooleanTrue, runtime: runtime.ax)
            try await setValue(directory + "/", on: path)
            _ = try await wait("folder_focus") {
                try self.assertOwned(panel, app: app)
                guard let current = try self.sheet(in: panel), CFEqual(current, go) else {
                    throw Failure.unavailable("owned_go_to_folder_lost")
                }
                return PanelKey.hasFocus(path, runtime: self.runtime) ? path : nil
            }
            try assertKeyboardFocus(panel, app: app, sheet: go)
            guard let currentGo = try sheet(in: panel), CFEqual(currentGo, go),
                  CFEqual(try required(identifier: "PathTextField", role: "AXTextField", in: go), path),
                  try string("AXValue", of: path)?.utf8.elementsEqual((directory + "/").utf8) == true,
                  PanelKey.hasFocus(path, runtime: runtime) else { throw Failure.unavailable("owned_folder_field_lost") }
            guard now() < cutoff, keyboard.post(36, []) else { throw Failure.unavailable("go_to_folder_return_refused") }
            stage = "directory_navigation"
            _ = try await wait("directory_navigation", allowingRetiringElement: true) { () throws -> AXUIElement? in
                try self.assertOwned(panel, app: app)
                return try self.sheet(in: panel) == nil ? panel : nil
            }
            ownedSheet = nil
            stage = "destination_selection"
            // GoToWindow can retire while the previous listing is still on
            // screen. Let navigation finish before editing the basename.
            let name = try await wait("destination_selection", allowingRetiringElement: true) {
                try self.assertOwned(panel, app: app)
                guard try self.sheet(in: panel) == nil else { throw Failure.unavailable("unexpected_sheet") }
                guard try self.directorySelected(marker, in: panel) else { return nil }
                self.destinationGap = "filename_control_missing"
                return try self.unique(identifier: "saveAsNameTextField", role: "AXTextField", in: panel, optional: true)
            }
            try await setValue(destination.lastPathComponent, on: name)
            let save = try await wait("destination_selection", allowingRetiringElement: true) {
                try self.assertOwned(panel, app: app)
                guard try self.sheet(in: panel) == nil else { throw Failure.unavailable("unexpected_sheet") }
                self.destinationGap = "save_button_missing"
                guard let button = try self.unique(identifier: "OKButton", role: "AXButton", in: panel, optional: true) else { return nil }
                self.destinationGap = "save_button_disabled_or_unreadable"
                guard AXHelpers.getAttribute(button, kAXEnabledAttribute as String, runtime: self.runtime.ax) == true else { return nil }
                return button
            }
            stage = "save"
            // Repeat the scope and folder checks after the final field write.
            try assertOwned(panel, app: app)
            guard try directorySelected(marker, in: panel),
                  !FileManager.default.fileExists(atPath: destination.path) else { throw Failure.unavailable("destination_changed") }
            try assertOwned(panel, app: app)
            try act(save, action: kAXPressAction as String, panel: panel, app: app, beforeAction: {
                // The Save capability read can outlive the earlier folder and
                // filename proof. Renew the exact controls and destination
                // after that read, not just the enclosing panel's identity.
                guard try self.sheet(in: panel) == nil,
                      let currentName = try self.unique(identifier: "saveAsNameTextField", role: kAXTextFieldRole as String, in: panel),
                      let currentSave = try self.unique(identifier: "OKButton", role: kAXButtonRole as String, in: panel),
                      CFEqual(currentName, name), CFEqual(currentSave, save),
                      try self.directorySelected(marker, in: panel),
                      try self.string(kAXValueAttribute as String, of: currentName)?.utf8.elementsEqual(destination.lastPathComponent.utf8) == true,
                      !FileManager.default.fileExists(atPath: destination.path) else {
                    throw Failure.unavailable("destination_changed")
                }
                try self.assertOwned(panel, app: app)
            })
            stage = "save_panel_closed"
            var artifact = Artifact()
            var asking: (window: AXUIElement, since: ContinuousClock.Instant)?
            while now() < cutoff {
                try Task.checkCancellation()
                _ = try currentApp()
                let ready = try artifact.observe(destination)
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
                        if stage == "go_to_folder", AXHelpers.getIdentifier(pending, runtime: self.runtime.ax) == "GoToWindow" {
                            sheet = pending
                        } else if stage == "save_panel_closed" {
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

    private func assertKeyboardFocus(_ panel: AXUIElement, app: AXUIElement, sheet: AXUIElement? = nil) throws {
        let raw: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(app, kAXFocusedWindowAttribute as String, runtime: runtime.ax)
        guard case .success(.some(let value)) = raw, CFGetTypeID(value) == AXUIElementGetTypeID(),
              CFEqual(value, panel) || sheet.map({ CFEqual(value, $0) }) == true else {
            throw Failure.unavailable("owned_save_panel_not_keyboard_focused")
        }
        try assertOwned(panel, app: app)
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
            let go = try string("AXIdentifier", of: choice) == "GoToWindow"
            let cancelRole: AXUIElement? = AXHelpers.getAttribute(choice, kAXCancelButtonAttribute as String, runtime: runtime.ax)
            let buttons = try descendants(choice).filter { node in
                guard try string("AXRole", of: node) == "AXButton" else { return false }
                let id = try string("AXIdentifier", of: node)
                if cancelRole.map({ CFEqual($0, node) }) == true { return true }
                if id == "CancelButton" || (go && id == "CloseButton") { return true }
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

    private func descendants(_ root: AXUIElement, stopAtLists: Bool = false) throws -> [AXUIElement] {
        var nodes: [AXUIElement] = []
        var seen: [CFHashCode: [AXUIElement]] = [:]
        func visit(_ element: AXUIElement, depth: Int) throws {
            try Task.checkCancellation()
            guard depth < 24, nodes.count < 10_000, now() < cutoff else {
                throw Failure.unavailable("panel_tree_limit:\(nodes.count):\(depth)")
            }
            if !CFEqual(element, root) {
                let role = try string(kAXRoleAttribute as String, of: element)
                if stopAtLists, let role, Self.listingRoles.contains(role) { return }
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
        let nodes: [AXUIElement]
        if identifier == "PathTextField" { nodes = try descendants(root) }
        else { nodes = try controls(root) }
        let matches = try nodes.filter {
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

    private static let listingRoles: Set<String> = ["AXList", "AXOutline", "AXTable", "AXGrid", "AXCollection"]
    private var destinationGap = "browser_unavailable"

    // The save panel's "where popup" names the current directory even when
    // its listing is empty. This basename witness is specific to exportAll:
    // the registered mkdtemp directory was just entered by its absolute path.
    // An explicit different location vetoes a stale browser listing.
    private func locationMatches(_ directory: URL, in panel: AXUIElement) throws -> Bool? {
        guard let popup = try unique(identifier: "where popup", role: "AXPopUpButton", in: panel, optional: true)
        else { return nil }
        let name = try string("AXValue", of: popup)
        if let name, !name.isEmpty, !name.utf8.elementsEqual(directory.lastPathComponent.utf8) { return false }

        let read: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            popup, kAXURLAttribute as String, runtime: runtime.ax)
        switch read {
        case .success(.some(let raw)):
            let url = (raw as? URL) ?? (raw as? String).flatMap { URL(string: $0) }
            guard let url, url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost" else { return false }
            var relationship = FileManager.URLRelationship.other
            do {
                try FileManager.default.getRelationship(&relationship, ofDirectoryAt: url, toItemAt: directory)
                return relationship == .same
            } catch { return false }
        case .failure(let error) where !error.isDefinitiveAbsence:
            throw AttributeReadError(attribute: "AXURL", status: error.raw)
        default:
            return name?.isEmpty == false ? true : nil
        }
    }

    private func directorySelected(_ marker: URL, in panel: AXUIElement) throws -> Bool {
        let destination = marker.deletingLastPathComponent()
        if let matches = try locationMatches(destination, in: panel) {
            destinationGap = "destination_location_conflict"
            return matches && FileManager.default.fileExists(atPath: marker.path)
        }
        let direct = try children(panel)
        destinationGap = "browser_unavailable"
        var browsers: [AXUIElement] = []
        for node in direct {
            if try string("AXRole", of: node) == "AXSplitGroup" {
                for child in try children(node) {
                    if try string("AXRole", of: child) == "AXSplitGroup" { browsers.append(child) }
                }
            }
        }
        var lists: [AXUIElement] = []
        if browsers.isEmpty {
            if let column = try unique(identifier: "ColumnView", role: "AXBrowser", in: panel, optional: true) {
                browsers = [column]
            } else {
                // An icon or list view may itself be the split's child.
                // Only its marker can prove the path, never a sidebar selection.
                lists = try controls(panel).filter {
                    guard let role = try string("AXRole", of: $0) else { return false }
                    return Self.listingRoles.contains(role)
                }
                guard !lists.isEmpty else { return false }
            }
        }
        for browser in browsers {
            for node in try descendants(browser, stopAtLists: true) {
                if let role = try string("AXRole", of: node), Self.listingRoles.contains(role) { lists.append(node) }
            }
        }
        guard !lists.isEmpty else { destinationGap = "file_listing_unavailable"; return false }
        var selectedDirectories: [URL] = []
        for list in lists {
            let selected: [AXUIElement]
            switch AXHelpers.getAXUIElementArrayRead(list, kAXSelectedChildrenAttribute as String, runtime: runtime.ax) {
            case .success(.elements(let values)): selected = values
            case .success(.absent): continue
            case .failure(let error) where error.isDefinitiveAbsence: continue
            default: throw Failure.unavailable("directory_selection_unreadable")
            }
            for group in selected {
                for field in try [group] + descendants(group) where try string(kAXRoleAttribute as String, of: field) == kAXTextFieldRole as String {
                    let raw: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(field, kAXURLAttribute as String, runtime: runtime.ax)
                    guard case .success(.some(let value)) = raw, CFGetTypeID(value) == CFURLGetTypeID(),
                          let url = value as? URL, url.isFileURL,
                          url.host == nil || url.host == "" || url.host == "localhost" else {
                        throw Failure.unavailable("selected_directory_url_unreadable")
                    }
                    selectedDirectories.append(url)
                }
            }
        }
        // Path spelling is not directory ancestry: Foundation may standardize
        // /private/var to /var while leaving an ancestor spelled /private.
        // Ask the filesystem about the actual selected directories, including
        // AppKit's file-reference URLs. Every selected column must remain an
        // ancestor or the destination itself; a deeper selection refuses.
        var sawDestination = false
        destinationGap = "selected_directory_conflict"
        for selected in selectedDirectories {
            var relationship = FileManager.URLRelationship.other
            do {
                try FileManager.default.getRelationship(&relationship, ofDirectoryAt: selected, toItemAt: destination)
            } catch { return false }
            switch relationship {
            case .same: sawDestination = true
            case .contains: break
            case .other: return false
            @unknown default: return false
            }
        }
        if sawDestination && !browsers.isEmpty { return true }
        // List and icon views can publish the file URL on the cell
        // itself. A selected directory must never contradict this proof.
        destinationGap = "destination_marker_not_listed"
        for list in lists.reversed() {
            if let count = AXHelpers.getChildCount(list, runtime: runtime.ax), count > 32 { continue }
            let entries = try children(list)
            guard entries.count <= 32 else { continue }
            for entry in entries {
                for field in try [entry] + descendants(entry) {
                    guard let url: NSURL = AXHelpers.getAttribute(field, kAXURLAttribute as String, runtime: runtime.ax),
                          url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost" else { continue }
                    let path = (url.filePathURL ?? url as URL).path
                    if URL(fileURLWithPath: path).resolvingSymlinksInPath().path == marker.resolvingSymlinksInPath().path,
                       FileManager.default.fileExists(atPath: marker.path) { return true }
                }
            }
        }
        return false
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
        guard now() < cutoff else { throw Failure.unavailable("request_deadline_reserve") }
        _ = AXHelpers.performAction(element, action, runtime: runtime.ax)
    }

    private func wait(_ stage: String, allowingRetiringElement: Bool = false,
                      _ read: @MainActor () throws -> AXUIElement?) async throws -> AXUIElement {
        while now() < cutoff {
            try Task.checkCancellation(); _ = try currentApp()
            do {
                if let found = try read() { return found }
            } catch let error as AttributeReadError where allowingRetiringElement && error.status == AXError.invalidUIElement.rawValue {
                if stage == "destination_selection" { destinationGap = "destination_controls_retiring" }
                // A closing surface can remain in one children snapshot while
                // AppKit retires it. Reacquire read-only under the same custody;
                // never repeat Return, Save, or another action.
            }
            try await pause()
        }
        if stage == "destination_selection" { throw Failure.unavailable(destinationGap) }
        throw Failure.unavailable("panel_transition_not_observed:\(stage)")
    }
}
