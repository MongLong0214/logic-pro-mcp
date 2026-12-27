import ApplicationServices
import Foundation

/// Logic's bounce and track export panels, driven on their own elements.
///
/// Measured on Logic 13.0: a panel opens on the folder that was used last, whichever project that
/// belonged to, so an open panel proves nothing about the place. `press` therefore reads project, folder
/// and name back in one step, and only then presses, once. A step that fails ends the run.
struct ExportPanel: @unchecked Sendable {
    struct Refusal: Error, Equatable {
        let stage: String
        let hint: String
    }

    let runtime: AXLogicProElements.Runtime
    /// Sends one key to the open panel of that title, only while that panel is Logic's front window.
    var key: (PanelKey, _ title: String) -> Bool = { PanelKey.send($0, to: $1) }
    var pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// How to tell the windows this run opened from the user's: one rule per press that opens a window.
    private final class Opened {
        var rules: [(AXUIElement) -> Bool] = []
        var folder: (panel: AXUIElement, sheet: AXUIElement, field: AXUIElement, path: String, verifiedBeforeReset: Bool)?
    }
    private let opened = Opened()

    /// AppKit's identifiers, the same in every language.
    enum Identifier {
        static let name = "saveAsNameTextField"
        static let confirm = "OKButton"
        static let cancel = "CancelButton"
        static let folderPath = "PathTextField"
        static let closeSheet = "CloseButton"
    }

    // MARK: Reading Logic

    /// Whether Logic bounces or exports; nil when that did not read. Its progress dialog comes late, so while
    /// no dialog is open File > Open decides.
    func isExporting() -> Bool? {
        let census = AXLogicProElements.dialogCensus(runtime: runtime)
        if census.info?.progressText != nil { return true }
        guard !census.reason.isBlocked else { return census.reason.namesAnActualDialog ? false : nil }
        return AccessibilityChannel.openIsOn(runtime: runtime).map { !$0 }
    }

    func state(of project: String) -> ExportRun.Logic.State? {
        guard runtime.logicProPID() != nil else { return .init(exporting: false, unsaved: false) }
        guard let exporting = isExporting(), let open = AccessibilityChannel.readOpenProjects(runtime: runtime) else { return nil }
        guard let found = open.project(project) else { return .init(exporting: exporting, unsaved: false) }
        return .init(exporting: exporting, unsaved: found.unsaved)
    }

    func windows() -> [AXUIElement]? {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else { return nil }
        switch AXHelpers.getAXUIElementArrayRead(app, kAXWindowsAttribute as String, runtime: runtime.ax) {
        case .success(.elements(let windows)): return windows
        case .success(.absent): return []
        case .success(.malformed), .failure: return nil
        }
    }

    private func isOurs(_ window: AXUIElement) -> Bool { document(window) == nil && opened.rules.contains { $0(window) } }

    /// Asked right before every press that goes on: a press on one of two dialogs also confirms the other (LB-144).
    func requireAlone(_ window: AXUIElement) throws {
        var beside: [AXUIElement]?
        _ = wait(2) {
            beside = AccessibilityChannel.readDialogs(beside: [window], runtime: runtime)?.beside
            return beside != nil
        }
        guard let beside else {
            throw Refusal(stage: "dialogs_unreadable", hint: "Whether another dialog is open in Logic could not be read.")
        }
        guard beside.isEmpty, isOurs(window) else {
            throw Refusal(stage: "dialog_beside", hint: "A dialog that this export did not open is open in Logic.")
        }
    }

    // MARK: Opening

    /// Makes `project` Logic's main window, whichever project was in front.
    func bringForward(_ project: String) throws {
        // Logic's File items are off while it is behind another application.
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else {
            throw Refusal(stage: "logic_not_running", hint: "Logic is not running.")
        }
        func isFrontmost() -> Bool { AXHelpers.getAttribute(app, kAXFrontmostAttribute as String, runtime: runtime.ax) == true }
        if !isFrontmost() { AXHelpers.setAttribute(app, kAXFrontmostAttribute as String, kCFBooleanTrue, runtime: runtime.ax) }
        guard wait(3, isFrontmost) else {
            throw Refusal(stage: "logic_not_frontmost", hint: "Logic did not come to the front.")
        }
        guard let open = AccessibilityChannel.readOpenProjects(runtime: runtime) else {
            throw Refusal(stage: "projects_unreadable", hint: "Logic's open projects could not be read.")
        }
        guard open.project(project) != nil else {
            throw Refusal(stage: "project_not_open", hint: "\(project) is not open in Logic.")
        }
        guard open.dialogs.isEmpty else {
            throw Refusal(stage: "dialog_open", hint: "Logic has a dialog open.")
        }
        if isInFront(project) { return }
        guard let window = windows()?.first(where: {
            AccessibilityChannel.projectPath(of: $0, runtime: runtime).map {
                AppleScriptChannel.projectPathsMatch($0, project)
            } ?? false
        }) else {
            throw Refusal(stage: "project_window_missing", hint: "\(project) has no window that could be read.")
        }
        AXHelpers.performAction(window, kAXRaiseAction as String, runtime: runtime.ax)
        AXHelpers.setAttribute(window, kAXMainAttribute as String, kCFBooleanTrue, runtime: runtime.ax)
        guard wait(3, { isInFront(project) }) else {
            throw Refusal(stage: "project_not_in_front", hint: "\(project) did not come to the front in Logic.")
        }
    }

    func isInFront(_ project: String) -> Bool {
        AccessibilityChannel.readOpenProjects(runtime: runtime)?.front
            .map { AppleScriptChannel.projectPathsMatch($0, project) } ?? false
    }

    /// Whether an open window of the export is `project`'s. It can be Logic's main window itself; the project it
    /// belongs to is then the topmost one.
    func owns(_ project: String, _ panel: AXUIElement) -> Bool {
        guard let app = AXLogicProElements.appRoot(runtime: runtime),
              let main: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute as String, runtime: runtime.ax) else { return false }
        let window = CFEqual(main, panel) ? windows()?.first { document($0) != nil } : main
        return window.flatMap { AccessibilityChannel.projectPath(of: $0, runtime: runtime) }
            .map { AppleScriptChannel.projectPathsMatch($0, project) } ?? false
    }

    /// Presses a File menu item once and returns the window `isWanted` recognises.
    func open(_ path: [AXLocalePolicy.LabelSet], isWanted: @escaping (AXUIElement) -> Bool) throws -> AXUIElement {
        opened.rules = []
        opened.folder = nil
        guard let item = AXLogicProElements.menuItem(labelPath: path, runtime: runtime) else {
            throw Refusal(stage: "menu_item_missing", hint: "\(path.last?.canonical ?? "") was not found in Logic's File menu.")
        }
        func isOn() -> Bool { AXHelpers.getAttribute(item, kAXEnabledAttribute as String, runtime: runtime.ax) == true }
        if !wait(2, isOn) {
            // A closed menu can keep showing an item off after another project came to the front. Opening the
            // menu makes Logic decide again. It is closed before the press: a panel opened out of an open menu
            // takes neither its folder nor Cancel.
            guard let bar = AXLogicProElements.getMenuBar(runtime: runtime), let menu = AXLocalePolicy.findMenuBarItem(
                in: bar, matching: AXLocalePolicy.fileMenuBar, runtime: runtime.ax
            ) else { throw Refusal(stage: "menu_item_missing", hint: "Logic's File menu was not found.") }
            func isOpen() -> Bool { AXHelpers.getAttribute(menu, kAXSelectedAttribute as String, runtime: runtime.ax) == true }
            let watch = AccessibilityChannel.PopupWatch(runtime)
            defer { if let watch { _ = watch.finishing(.success("{}"), runtime: runtime) } }
            AXHelpers.performAction(menu, kAXPressAction as String, runtime: runtime.ax)
            _ = wait(3) { isOpen() && isOn() }
            if let list = children(menu).first(where: { role($0) == kAXMenuRole as String }) {
                AXHelpers.performAction(list, kAXCancelAction as String, runtime: runtime.ax)
            }
            guard wait(3, { !isOpen() }) else {
                throw Refusal(stage: "menu_stays_open", hint: "Logic's File menu did not close.")
            }
            guard isOn() else {
                throw Refusal(stage: "menu_item_off", hint: "Logic has \(path.last?.canonical ?? "") switched off.")
            }
        }
        return try press(item, opens: isWanted, stage: "panel_missing", hint: "Logic did not open the panel.")
    }

    /// Presses `control` once and returns the window it opened: one that `isWanted` recognises and that was not
    /// there before.
    func press(
        _ control: AXUIElement, opens isWanted: @escaping (AXUIElement) -> Bool, stage: String, hint: String
    ) throws -> AXUIElement {
        guard let before = windows() else {
            throw Refusal(stage: "dialogs_unreadable", hint: "Logic's windows could not be read.")
        }
        let isNew: (AXUIElement) -> Bool = { window in !before.contains { CFEqual($0, window) } && isWanted(window) }
        AXHelpers.performAction(control, kAXPressAction as String, runtime: runtime.ax)
        var found: AXUIElement?
        _ = wait(10) {
            found = windows()?.first { document($0) == nil && isNew($0) }
            return found != nil
        }
        guard let found else { throw Refusal(stage: stage, hint: hint) }
        // A later user panel can have the very same kind and title. Only the
        // exact panel identified during this press can be ours on cleanup.
        opened.rules.append { CFEqual($0, found) && isWanted($0) }
        return found
    }

    // MARK: Folder, name, press

    /// Takes the panel to `folder` through its own Go to Folder sheet. No attribute of the panel sets the
    /// folder, and a path written into the name field becomes the file's name.
    func go(to folder: String, in panel: AXUIElement) throws {
        try requireAlone(panel)
        guard sheets(in: panel)?.isEmpty == true else {
            throw Refusal(stage: "dialog_beside", hint: "A sheet was already open on the panel.")
        }
        let name = title(panel)
        // Save panels accept the same AX edit as save_as. The stem folder
        // chooser has no filename field. Never follow an uncertain edit with a key.
        func logicInFront() -> Bool {
            guard let app = AXLogicProElements.appRoot(runtime: runtime) else { return false }
            return AXHelpers.getAttribute(app, kAXFrontmostAttribute as String, runtime: runtime.ax) == true
        }
        // Focus can move away as soon as the sheet appears, before
        // AppKit echoes the path. Record foreground ownership before opening.
        let beganInFront = logicInFront()
        let requested: Bool
        if let filename = element(Identifier.name, in: panel) {
            requested = AXHelpers.setAttribute(filename, kAXSelectedTextAttribute, "/" as CFString, runtime: runtime.ax)
        } else {
            guard identifier(panel) == "open-panel", key(.goToFolder, name) else {
                throw Refusal(stage: "folder_key_withheld", hint: "Could not open Go to Folder on the front panel.")
            }
            requested = true
        }
        guard wait(4, { folderField(in: panel) != nil }), let sheets = sheets(in: panel), sheets.count == 1,
              let field = descendants(of: sheets[0], depth: 4).first(where: { identifier($0) == Identifier.folderPath }) else {
            throw Refusal(stage: "folder_sheet_missing", hint: "The panel did not open its Go to Folder sheet.")
        }
        try requireAlone(panel)
        let wanted = folder.hasSuffix("/") ? folder : folder + "/"
        guard requested else {
            throw Refusal(stage: "folder_sheet_unconfirmed", hint: "Could not confirm opening the folder sheet.")
        }
        opened.folder = (panel, sheets[0], field, wanted, false)
        AXHelpers.setAttribute(field, kAXFocusedAttribute as String, kCFBooleanTrue, runtime: runtime.ax)
        AXHelpers.setAttribute(field, kAXValueAttribute as String, wanted as CFString, runtime: runtime.ax)
        guard wait(2, { text(field) == wanted }) else {
            throw Refusal(stage: "folder_not_written", hint: "The Go to Folder sheet did not take \(folder).")
        }
        // AppKit can clear the original editor on deactivation. Stop waiting
        // immediately so cleanup can still verify the exact path we wrote.
        opened.folder?.verifiedBeforeReset = beganInFront &&
            AXHelpers.getAttribute(field, kAXFocusedAttribute as String, runtime: runtime.ax) == true
        try requireAlone(panel)
        var lostFront = false
        guard wait(1, {
            lostFront = !logicInFront()
            return lostFront || PanelKey.hasFocus(field, runtime: runtime)
        }), !lostFront,
              let current = folderField(in: panel), CFEqual(current, field), text(current) == wanted,
              logicInFront(), PanelKey.hasFocus(current, runtime: runtime) else {
            throw Refusal(stage: "folder_key_withheld", hint: "The Go to Folder sheet did not have the focus.")
        }
        let sheet = sheets[0]
        let read: Result<AXUIElement?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            sheet, kAXDefaultButtonAttribute as String, runtime: runtime.ax)
        if case .failure(let error) = read, !error.isDefinitiveAbsence {
            throw Refusal(stage: "folder_button_unavailable", hint: "Go to Folder’s default button could not be read.")
        }
        let button = try? read.get()
        if let button {
            guard role(button) == kAXButtonRole as String,
                  descendants(of: sheet, depth: 4).contains(where: { CFEqual($0, button) }),
                  AXHelpers.getAttribute(button, kAXEnabledAttribute as String, runtime: runtime.ax) == true else {
                throw Refusal(stage: "folder_button_unavailable", hint: "Go to Folder has no pressable default button in its sheet.")
            }
        }
        try requireAlone(panel)
        guard let live = self.sheets(in: panel), live.count == 1, CFEqual(live[0], sheet),
              let editor = folderField(in: panel), CFEqual(editor, field), text(editor) == wanted,
              logicInFront(), PanelKey.hasFocus(editor, runtime: runtime) else {
            throw Refusal(stage: "folder_key_withheld", hint: "The Go to Folder sheet or its focus changed.")
        }
        if let button {
            guard let current: AXUIElement = AXHelpers.getAttribute(sheet, kAXDefaultButtonAttribute, runtime: runtime.ax),
                  CFEqual(current, button), text(editor) == wanted,
                  AXHelpers.performAction(button, kAXPressAction as String, runtime: runtime.ax) else {
                throw Refusal(stage: "folder_button_unavailable", hint: "Go to Folder’s default button changed or refused the press.")
            }
        } else if !key(.confirm, name) {
            // LB-111/131: the buttonless GoToWindow acknowledges AXConfirm but stays open.
            throw Refusal(stage: "folder_key_withheld", hint: "Go to Folder has no default button. Return was withheld because the front panel or focus could not be confirmed.")
        }
        if button == nil && !logicInFront() {
            throw Refusal(stage: "folder_delivery_uncertain", hint: "Logic lost focus during Go to Folder submission. Delivery of Return is uncertain.")
        }
        guard wait(4, { self.sheets(in: panel)?.isEmpty == true }) else {
            throw Refusal(stage: "folder_sheet_stays", hint: "The Go to Folder sheet did not close.")
        }
    }

    func setName(_ name: String, in panel: AXUIElement) throws {
        try requireAlone(panel)
        guard let field = element(Identifier.name, in: panel) else {
            throw Refusal(stage: "name_field_missing", hint: "The panel has no name field.")
        }
        AXHelpers.setAttribute(field, kAXValueAttribute as String, name as CFString, runtime: runtime.ax)
        guard wait(2, { text(field) == name }) else {
            throw Refusal(stage: "name_not_written", hint: "The name field did not take \(name).")
        }
    }

    /// The one press. The panel must show the folder of `marker` by its full path: the path pop-up shows only
    /// the last name, which can exist elsewhere. Either the folder is the innermost one selected in the
    /// browser, or the browser lists `marker`, a file this request wrote there.
    func press(
        _ panel: AXUIElement, project: String, marker: String, name: String?, beforePress: () throws -> Void
    ) throws {
        func confirmIsOn() -> Bool {
            element(Identifier.confirm, in: panel).flatMap {
                AXHelpers.getAttribute($0, kAXEnabledAttribute as String, runtime: runtime.ax)
            } == true
        }
        // The panel takes a moment after its folder sheet. The checks that count follow, once each.
        _ = wait(5) { confirmIsOn() && owns(project, panel) && shows(marker, in: panel) }
        try requireAlone(panel)
        guard owns(project, panel) else {
            throw Refusal(stage: "project_changed", hint: "Another project came to the front.")
        }
        guard shows(marker, in: panel) else {
            throw Refusal(stage: "folder_not_proved", hint: "The panel does not show the folder that was set.")
        }
        if let name {
            guard element(Identifier.name, in: panel).flatMap(text) == name else {
                throw Refusal(stage: "name_changed", hint: "The name field no longer reads \(name).")
            }
        }
        guard confirmIsOn(), let confirm = element(Identifier.confirm, in: panel) else {
            throw Refusal(stage: "confirm_button_off", hint: "The panel's confirm button is missing or off.")
        }
        try beforePress()
        try requireAlone(panel)
        AXHelpers.performAction(confirm, kAXPressAction as String, runtime: runtime.ax)
    }

    private func shows(_ marker: String, in panel: AXUIElement) -> Bool {
        let folder = (marker as NSString).deletingLastPathComponent
        let browser = splitGroups(in: panel).flatMap { children($0) }.filter { role($0) == kAXSplitGroupRole as String }
        let lists = browser.flatMap { AXHelpers.findOutsideFileLists(in: $0, maxDepth: 5, runtime: runtime.ax) }.filter {
            [kAXListRole as String, kAXOutlineRole as String].contains(role($0))
        }
        let selected = lists.compactMap { list -> [String]? in
            let chosen: [AXUIElement]? = AXHelpers.getAttribute(list, kAXSelectedChildrenAttribute as String, runtime: runtime.ax)
            return chosen.flatMap { $0.isEmpty ? nil : $0.flatMap(paths) }
        }.last
        if let selected, selected.count == 1, Self.isSame(selected[0], folder) { return true }
        // A folder of many files answers slowly; its innermost column comes last.
        let end = now() + 10
        return lists.reversed().contains { list in
            children(list).contains { now() < end && paths(of: $0).contains { Self.isSame($0, marker) } }
        }
    }

    /// The full paths a browser entry stands for. AppKit gives them as file references.
    private func paths(of entry: AXUIElement) -> [String] {
        ([entry] + descendants(of: entry, depth: 2)).filter { role($0) == kAXTextFieldRole as String }.compactMap {
            let url: NSURL? = AXHelpers.getAttribute($0, kAXURLAttribute as String, runtime: runtime.ax)
            return url.map { ($0.filePathURL ?? $0 as URL).path }
        }
    }

    private static func isSame(_ one: String, _ other: String) -> Bool {
        URL(fileURLWithPath: one).resolvingSymlinksInPath().path == URL(fileURLWithPath: other).resolvingSymlinksInPath().path
    }

    // MARK: Closing

    /// Cancels what this run opened, and nothing while another dialog is open. The refusal says what stays.
    func closing(_ refusal: Refusal) -> Refusal {
        closeOpened().map { Refusal(stage: refusal.stage, hint: refusal.hint + " " + $0) } ?? refusal
    }

    private func openDialogs() -> [AXUIElement]? { AccessibilityChannel.readDialogs(beside: [], runtime: runtime)?.open }

    private func sheets(in panel: AXUIElement) -> [AXUIElement]? {
        guard case .success(let children) = AXHelpers.childrenResult(panel, runtime: runtime.ax) else { return nil }
        var result: [AXUIElement] = []
        for child in children {
            guard let kind = role(child) else { return nil }
            if kind == kAXSheetRole as String { result.append(child) }
        }
        return result
    }

    /// Nil once no dialog is left, else what is still open.
    private func closeOpened() -> String? {
        var triedSheet = false
        for _ in 0..<4 {
            guard let open = openDialogs() else {
                pause(0.5)
                continue
            }
            if open.isEmpty { return nil }
            let ours = open.filter(isOurs)
            let names = AccessibilityChannel.titles(open, runtime: runtime)
            guard ours.count == open.count else {
                return ours.isEmpty ? "Logic's dialog \(names.joined(separator: ", ")) is not of this export and was left open."
                    : AccessibilityChannel.leftSideBySide(names)
            }
            for window in ours {
                guard let sheets = sheets(in: window) else { return "The panel’s sheets could not be read. It was left open." }
                let sheet = sheets.first
                if let sheet {
                    func leftOpen(_ why: String) -> String {
                        let label = title(sheet).isEmpty ? (identifier(sheet) ?? "unidentified sheet") : title(sheet)
                        return "Logic’s \(label) was left open on the export panel. \(why)"
                    }
                    guard sheets.count == 1 else { return leftOpen("Multiple sheets were present.") }
                    guard let folder = opened.folder else { return leftOpen("No folder sheet was recorded.") }
                    guard CFEqual(window, folder.panel) else { return leftOpen("The panel changed.") }
                    guard CFEqual(sheet, folder.sheet) else { return leftOpen("The sheet changed.") }
                    guard let editor = folderField(in: window) else { return leftOpen("No path field was found.") }
                    let sameEditor = CFEqual(editor, folder.field)
                    guard let value = text(editor) else {
                        return leftOpen(sameEditor ? "The path was unreadable." : "The replacement path was unreadable.")
                    }
                    if sameEditor {
                        // Logic 13 clears its focused GoToWindow editor on deactivation.
                        // Only the observed foreground-to-background transition qualifies.
                        func resetOnBlur() -> Bool {
                            guard value.isEmpty, folder.verifiedBeforeReset, identifier(sheet) == "GoToWindow",
                                  let app = AXLogicProElements.appRoot(runtime: runtime),
                                  AXHelpers.getAttribute(editor, kAXFocusedAttribute as String, runtime: runtime.ax) == true,
                                  AXHelpers.getAttribute(app, kAXFrontmostAttribute as String, runtime: runtime.ax) == false
                            else { return false }
                            return text(editor) == ""
                        }
                        guard value == folder.path || resetOnBlur() else {
                            return leftOpen(value.isEmpty ? "The original path was cleared." : "The original path changed.")
                        }
                    } else {
                        guard identifier(sheet) == "GoToWindow" else { return leftOpen("The replacement editor’s sheet was not identified.") }
                        guard value.isEmpty || value == folder.path else { return leftOpen("The replacement path changed.") }
                    }
                }
                if let sheet, !triedSheet, let button = closeButton(of: sheet) {
                    triedSheet = true
                    AXHelpers.performAction(button, kAXPressAction as String, runtime: runtime.ax)
                    _ = wait(1) { self.sheets(in: window)?.isEmpty == true }
                    continue
                }
                // Recheck ownership on each pass before falling back to the panel's Cancel.
                if let button = cancelButton(in: window) {
                    AXHelpers.performAction(button, kAXPressAction as String, runtime: runtime.ax)
                }
            }
            _ = wait(3) { openDialogs()?.isEmpty == true }
        }
        return "A Logic panel may still be open."
    }

    private func closeButton(of sheet: AXUIElement) -> AXUIElement? {
        cancelButton(in: sheet) ?? descendants(of: sheet, depth: 4).first { identifier($0) == Identifier.closeSheet }
    }

    private func cancelButton(in window: AXUIElement) -> AXUIElement? {
        let cancel: AXUIElement? = AXHelpers.getAttribute(window, kAXCancelButtonAttribute, runtime: runtime.ax)
        if let cancel, role(cancel) == kAXButtonRole as String { return cancel }
        return element(Identifier.cancel, in: window) ?? descendants(of: window, depth: 2).first {
            role($0) == kAXButtonRole as String && AXLocalePolicy.elementMatches($0, AXLocalePolicy.cancelButton, runtime: runtime.ax)
        }
    }

    // MARK: Elements

    func document(_ window: AXUIElement) -> String? {
        AXHelpers.getAttribute(window, kAXDocumentAttribute as String, runtime: runtime.ax)
    }
    func role(_ element: AXUIElement) -> String? { AXHelpers.getRole(element, runtime: runtime.ax) }
    func identifier(_ element: AXUIElement) -> String? { AXHelpers.getIdentifier(element, runtime: runtime.ax) }
    func title(_ window: AXUIElement) -> String { AXHelpers.getTitle(window, runtime: runtime.ax) ?? "" }
    func text(_ element: AXUIElement) -> String? { AXHelpers.getValue(element, runtime: runtime.ax) as? String }
    /// Logic's label for a control: its title, its title element, or else the text to its left in the same row.
    /// The Mode and Normalize pop-ups have neither of the first two.
    func label(of control: AXUIElement, among siblings: [AXUIElement]) -> String {
        let linked: AXUIElement? = AXHelpers.getAttribute(control, kAXTitleUIElementAttribute as String, runtime: runtime.ax)
        if let label = linked.flatMap(text) ?? AXHelpers.getTitle(control, runtime: runtime.ax), !label.isEmpty { return label }
        guard let frame = frame(control) else { return "" }
        return siblings.filter { role($0) == kAXStaticTextRole as String }
            .compactMap { sibling in self.frame(sibling).map { (sibling, $0) } }
            .filter { abs($0.1.midY - frame.midY) < 8 && $0.1.maxX <= frame.minX + 8 }
            .max { $0.1.maxX < $1.1.maxX }.flatMap { text($0.0) } ?? ""
    }
    private func frame(_ element: AXUIElement) -> CGRect? {
        guard let origin = AXHelpers.getPosition(element, runtime: runtime.ax),
              let size = AXHelpers.getSize(element, runtime: runtime.ax) else { return nil }
        return CGRect(origin: origin, size: size)
    }
    func isOn(_ box: AXUIElement) -> Bool? { (AXHelpers.getValue(box, runtime: runtime.ax) as? NSNumber)?.boolValue }
    func children(_ element: AXUIElement) -> [AXUIElement] { AXHelpers.getChildren(element, runtime: runtime.ax) }

    func descendants(of element: AXUIElement, depth: Int) -> [AXUIElement] {
        guard depth > 0 else { return [] }
        return children(element).flatMap { [$0] + descendants(of: $0, depth: depth - 1) }
    }

    private func splitGroups(in panel: AXUIElement) -> [AXUIElement] {
        children(panel).filter { role($0) == kAXSplitGroupRole as String }
    }

    /// A control of a file panel: a direct child of the panel's split view, never something in its browser.
    func element(_ wanted: String, in panel: AXUIElement) -> AXUIElement? {
        (children(panel) + splitGroups(in: panel).flatMap { children($0) }).first { identifier($0) == wanted }
    }

    /// Every control of a file panel outside its browser and sidebar.
    func controls(of panel: AXUIElement) -> [AXUIElement] { splitGroups(in: panel).flatMap { children($0) } }

    private func folderField(in panel: AXUIElement) -> AXUIElement? {
        children(panel).filter { role($0) == kAXSheetRole as String }
            .flatMap { descendants(of: $0, depth: 4) }.first { identifier($0) == Identifier.folderPath }
    }

    func wait(_ seconds: TimeInterval, _ isDone: () -> Bool) -> Bool {
        let end = now() + seconds
        while true {
            if isDone() { return true }
            guard now() < end else { return false }
            pause(0.05)
        }
    }
}

/// The two keys the file panels need. The script asks only what System Events answers at once. Asking it for
/// the focus took 11 s beside 2000 files, so `hasFocus` reads that itself, right before Return.
enum PanelKey: String {
    case goToFolder = "keystroke \"g\" using {command down, shift down}"
    case confirm = "key code 36"

    /// Whether Logic's keyboard focus is on the path field of the open Go to Folder sheet.
    static func hasFocus(_ field: AXUIElement, runtime: AXLogicProElements.Runtime) -> Bool {
        guard AXHelpers.getIdentifier(field, runtime: runtime.ax) == ExportPanel.Identifier.folderPath,
              let app = AXLogicProElements.appRoot(runtime: runtime),
              let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: runtime.ax)
        else { return false }
        return CFEqual(focus, field)
    }

    /// Sends the key only while Logic is in front and its front window has this title.
    func script(to title: String) -> String {
        let name = title.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return """
        tell application "System Events"
            tell \(LogicProTarget.appleScriptTarget().systemEventsProcessTarget)
                if frontmost is false then return "withheld"
                if (value of attribute "AXTitle" of window 1) is not "\(name)" then return "withheld"
                if frontmost is false then return "withheld"
                \(rawValue)
            end tell
        end tell
        return "sent"
        """
    }

    static func send(_ key: PanelKey, to title: String) -> Bool {
        guard case .completed(let output) = BoundedProcessRunner.run(
            executable: "/usr/bin/osascript", arguments: ["-e", key.script(to: title)], timeout: 8
        ) else { return false }
        return output.exitCode == 0 && output.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "sent"
    }
}
