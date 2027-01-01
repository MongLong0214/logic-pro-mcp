import ApplicationServices
import Foundation

/// Logic's bounce and track export panels, driven on their own elements.
///
/// LB-195: Save in the remembered folder under an unpredictable basename.
/// Only the issuing process's matching open files can be delivered.
struct ExportPanel: @unchecked Sendable {
    struct Refusal: Error, Equatable {
        let stage: String
        let hint: String
    }

    let runtime: AXLogicProElements.Runtime
    var capturePID: pid_t?
    var observeCapture: ((ExportCapture) -> Void)?
    var pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// How to tell the windows this run opened from the user's: one rule per press that opens a window.
    private final class Opened {
        var rules: [(AXUIElement) -> Bool] = []
        var capture: ExportCapture?
        var stemFolder: String?
        /// The New Folder sheet this run's press opened on its own panel, while it is open.
        var sheet: AXUIElement?
        /// The folder a list view showed before New Folder, where the new folder is made.
        var parent: String?
    }
    private let opened = Opened()

    /// AppKit's identifiers, the same in every language.
    enum Identifier {
        static let name = "saveAsNameTextField"
        static let confirm = "OKButton"
        static let cancel = "CancelButton"
        static let folderPath = "PathTextField"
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
        opened.capture = nil
        opened.stemFolder = nil
        opened.sheet = nil
        opened.parent = nil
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
        guard !AXHelpers.controlLookupStopped else { throw Refusal(stage: "cancelled", hint: "Cancelled before opening the panel.") }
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

    var capture: ExportCapture? { opened.capture }

    func reserve(_ target: String, stems: Bool = false) throws -> String {
        guard let pid = capturePID ?? runtime.logicProPID() else {
            throw Refusal(stage: "logic_unreadable", hint: "Logic’s process could not be identified.")
        }
        let capture = try ExportCapture(pid: pid)
        opened.capture = capture
        observeCapture?(capture)
        return capture.token
    }

    func setName(_ name: String, in panel: AXUIElement) throws {
        try requireAlone(panel)
        guard sheets(in: panel)?.isEmpty == true else {
            throw Refusal(stage: "unexpected_sheet", hint: "A sheet is attached to Save. It was left open.")
        }
        guard let field = element(Identifier.name, in: panel) else {
            throw Refusal(stage: "name_field_missing", hint: "The panel has no name field.")
        }
        AXHelpers.setAttribute(field, kAXValueAttribute as String, name as CFString, runtime: runtime.ax)
        guard wait(2, { text(field) == name }) else {
            throw Refusal(stage: "name_not_written", hint: "The name field did not take \(name).")
        }
    }

    func press(
        _ panel: AXUIElement, project: String, name: String?, folder: String? = nil, beforePress: () throws -> Void
    ) throws {
        func confirmIsOn() -> Bool {
            element(Identifier.confirm, in: panel).flatMap {
                AXHelpers.getAttribute($0, kAXEnabledAttribute as String, runtime: runtime.ax)
            } == true
        }
        _ = wait(5) { confirmIsOn() && owns(project, panel) }
        try requireAlone(panel)
        guard owns(project, panel) else {
            throw Refusal(stage: "project_changed", hint: "Another project came to the front.")
        }
        if let name {
            guard element(Identifier.name, in: panel).flatMap(text) == name else {
                throw Refusal(stage: "name_changed", hint: "The name field no longer reads \(name).")
            }
        }
        guard confirmIsOn(), let confirm = element(Identifier.confirm, in: panel) else {
            throw Refusal(stage: "confirm_button_off", hint: "The panel's confirm button is missing or off.")
        }
        guard sheets(in: panel)?.isEmpty == true else {
            throw Refusal(stage: "unexpected_sheet", hint: "A sheet is attached to Save. It was left open.")
        }
        try beforePress()
        try requireAlone(panel)
        guard !AXHelpers.controlLookupStopped else {
            throw Refusal(stage: "cancelled", hint: "Cancelled before Save.")
        }
        guard sheets(in: panel)?.isEmpty == true else {
            throw Refusal(stage: "unexpected_sheet", hint: "A sheet is attached to Save. It was left open.")
        }
        guard owns(project, panel), confirmIsOn(),
              let live = element(Identifier.confirm, in: panel), CFEqual(live, confirm),
              (name.map({ element(Identifier.name, in: panel).flatMap(text) == $0 }) ?? false)
                || folder.map({ folderShown($0, in: panel) == opened.stemFolder && opened.stemFolder != nil }) == true else {
            throw Refusal(stage: "destination_changed", hint: "The panel, destination or project changed before Save.")
        }
        guard !AXHelpers.controlLookupStopped else { throw Refusal(stage: "cancelled", hint: "Cancelled before Save.") }
        if let folder = opened.stemFolder, capture?.ownsFolder(folder) != true {
            throw Refusal(stage: "destination_changed", hint: "The selected stem folder was replaced.")
        }
        AXHelpers.performAction(confirm, kAXPressAction as String, runtime: runtime.ax)
    }

    private func selectedFolder(_ token: String, in panel: AXUIElement) -> String? {
        let lists = splitGroups(in: panel).flatMap { AXHelpers.findOutsideFileLists(in: $0, maxDepth: 6, runtime: runtime.ax) }
            .filter { [kAXListRole as String, kAXOutlineRole as String].contains(role($0)) }
        let selected = lists.compactMap { list -> [String]? in
            let chosen: [AXUIElement]? = AXHelpers.getAttribute(list, kAXSelectedChildrenAttribute as String, runtime: runtime.ax)
            return chosen.flatMap { $0.isEmpty ? nil : $0.flatMap(paths) }
        }.last
        guard let selected, selected.count == 1, let path = selected.first,
              (path as NSString).lastPathComponent == token else { return nil }
        return path
    }

    /// The stem folder the panel is on. A browser in columns goes into it and selects it in its parent's column;
    /// one shown as a list goes into it and selects nothing (13.0.1, 2027-01-01). There the pop-up has to name it,
    /// and it has to be in the folder that the list showed before New Folder.
    private func folderShown(_ token: String, in panel: AXUIElement) -> String? {
        if let folder = selectedFolder(token, in: panel) { return folder }
        guard let parent = opened.parent, let popup = element("where popup", in: panel), text(popup) == token else { return nil }
        let folder = parent + "/" + token
        var info = stat()
        guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        return folder
    }

    /// The panel's browser when it shows its files as a list: AppKit's identifier, the same in every language.
    private func listView(in panel: AXUIElement) -> AXUIElement? {
        let outlines = splitGroups(in: panel).flatMap { AXHelpers.findOutsideFileLists(in: $0, maxDepth: 6, runtime: runtime.ax) }
            .filter { identifier($0) == "ListView" }
        return outlines.count == 1 ? outlines[0] : nil
    }

    /// The folder a list view shows: the one parent of its top-level rows, whose names carry their URL. Nil for
    /// an empty folder, for rows of more than one folder, and for a browser in columns. The top level is that of
    /// the first row with a URL: it is 1, under a row of level 0 that has none (13.0.1, 2027-01-01), and an opened
    /// subfolder's rows come after their folder's.
    private func listedFolder(in panel: AXUIElement) -> String? {
        guard let outline = listView(in: panel) else { return nil }
        let rows = children(outline).filter { role($0) == kAXRowRole as String }.prefix(24).compactMap { row -> (level: Int?, paths: [String])? in
            let found = paths(of: row)
            let level = (AXHelpers.getAttribute(row, kAXDisclosureLevelAttribute as String, runtime: runtime.ax) as NSNumber?)?.intValue
            return found.isEmpty ? nil : (level, found)
        }
        guard let top = rows.first.map({ $0.level }) else { return nil }
        let parents = Set(rows.filter { $0.level == top }.flatMap(\.paths).map { ($0 as NSString).deletingLastPathComponent })
        return parents.count == 1 ? parents.first : nil
    }

    /// New Folder and Create say nothing about what they did: AXPress on NewFolderButton answers
    /// kAXErrorActionUnsupported (-25205) in the panel's first second, and the sheet opens 0.3 s later all the same
    /// (13.0.1, 2027-01-01). So the sheet decides, and Create is judged by the new folder the panel is on. The sheet that
    /// came on this run's panel after this press is the run's own: `closeOpened` cancels it before the panel.
    func createFolder(_ token: String, in panel: AXUIElement) throws {
        try requireAlone(panel)
        guard !AXHelpers.controlLookupStopped, sheets(in: panel)?.isEmpty == true, let create = element("NewFolderButton", in: panel) else {
            throw Refusal(stage: "new_folder_unavailable", hint: "The stem chooser did not open New Folder.")
        }
        opened.parent = listedFolder(in: panel)
        AXHelpers.performAction(create, kAXPressAction as String, runtime: runtime.ax)
        var shown: [AXUIElement]?
        _ = wait(3) {
            shown = sheets(in: panel)
            return shown?.count == 1
        }
        guard let shown, shown.count == 1 else {
            throw Refusal(stage: "new_folder_unavailable", hint: "The stem chooser did not open New Folder.")
        }
        let sheet = shown[0]
        opened.sheet = sheet
        let fields = descendants(of: sheet, depth: 4).filter { role($0) == kAXTextFieldRole as String }
        guard fields.count == 1, let field = fields.first,
              let button: AXUIElement = AXHelpers.getAttribute(sheet, kAXDefaultButtonAttribute, runtime: runtime.ax),
              descendants(of: sheet, depth: 4).contains(where: { CFEqual($0, button) }),
              AXHelpers.setAttribute(field, kAXValueAttribute as String, token as CFString, runtime: runtime.ax),
              wait(2, { text(field) == token }) else {
            throw Refusal(stage: "new_folder_unreadable", hint: "The new folder controls could not be verified.")
        }
        try requireAlone(panel)
        guard let current = sheets(in: panel), current.count == 1, CFEqual(current[0], sheet),
              text(field) == token, !AXHelpers.controlLookupStopped else {
            throw Refusal(stage: "new_folder_unverified", hint: "Could not confirm the new stem folder " + token)
        }
        AXHelpers.performAction(button, kAXPressAction as String, runtime: runtime.ax)
        guard wait(4, { sheets(in: panel)?.isEmpty == true && folderShown(token, in: panel) != nil }),
              let folder = folderShown(token, in: panel) else {
            throw Refusal(stage: "new_folder_unverified", hint: "Could not confirm the new stem folder " + token
                + (opened.parent == nil && listView(in: panel) != nil
                    ? ". The panel shows its files as a list, and the one folder they were in could not be read before New Folder." : ""))
        }
        opened.sheet = nil
        try capture?.bindFolder(folder)
        opened.stemFolder = folder
    }

    private func paths(of entry: AXUIElement) -> [String] {
        ([entry] + descendants(of: entry, depth: 2)).filter { role($0) == kAXTextFieldRole as String }.compactMap {
            let url: NSURL? = AXHelpers.getAttribute($0, kAXURLAttribute as String, runtime: runtime.ax)
            return url.map { ($0.filePathURL ?? $0 as URL).path }
        }
    }

    // MARK: Closing

    /// Cancels what this run opened, and nothing while another dialog is open. The refusal says what stays.
    func closing(_ refusal: Refusal) -> Refusal {
        let problem = closeOpened()
        var hint = refusal.hint
        if let problem { hint += " " + problem }
        if let folder = opened.stemFolder, problem != nil || capture?.ownsFolder(folder) != true || rmdir(folder) != 0 {
            hint += " Check the new stem folder " + folder + "."
        }
        return Refusal(stage: refusal.stage, hint: hint)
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
        for _ in 0..<4 {
            guard let open = openDialogs() else {
                pause(0.5)
                continue
            }
            if open.isEmpty { return nil }
            let ours = open.filter(isOurs)
            let names = AccessibilityChannel.titles(open, runtime: runtime)
            guard ours.count == 1, open.count == 1 else {
                return ours.isEmpty ? "Logic's dialog \(names.joined(separator: ", ")) is not of this export and was left open."
                    : AccessibilityChannel.leftSideBySide(names)
            }
            for window in ours {
                guard let sheets = sheets(in: window) else { return "The panel’s sheets could not be read. It was left open." }
                if !sheets.isEmpty {
                    // Only this run's New Folder sheet, alone on its panel, is cancelled, and before the panel.
                    // Any other sheet stays, and the panel with it.
                    guard sheets.count == 1, let own = opened.sheet, CFEqual(sheets[0], own), let cancel = cancelButton(in: own) else {
                        return "A sheet was left open on the export panel."
                    }
                    if let live = openDialogs(), live.count == 1, CFEqual(live[0], window), isOurs(window),
                       self.sheets(in: window).map({ $0.count == 1 && CFEqual($0[0], own) }) == true {
                        AXHelpers.performAction(cancel, kAXPressAction as String, runtime: runtime.ax)
                    }
                    guard wait(3, { self.sheets(in: window)?.isEmpty == true }) else {
                        return "The New Folder sheet of this export did not close. It and the export panel were left open."
                    }
                    opened.sheet = nil
                }
                if let button = cancelButton(in: window), let live = openDialogs(), live.count == 1,
                   CFEqual(live[0], window), self.sheets(in: window)?.isEmpty == true, isOurs(window) {
                    AXHelpers.performAction(button, kAXPressAction as String, runtime: runtime.ax)
                }
            }
            _ = wait(3) { openDialogs()?.isEmpty == true }
        }
        return "A Logic panel may still be open."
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
        let matches = (children(panel) + splitGroups(in: panel).flatMap { children($0) }).filter { identifier($0) == wanted }
        return matches.count == 1 ? matches.first : nil
    }

    /// Every control of a file panel outside its browser and sidebar.
    func controls(of panel: AXUIElement) -> [AXUIElement] { splitGroups(in: panel).flatMap { children($0) } }

    func wait(_ seconds: TimeInterval, _ isDone: () -> Bool) -> Bool {
        let end = now() + seconds
        while true {
            if isDone() { return true }
            guard now() < end else { return false }
            pause(0.05)
        }
    }
}

/// Used only by project Save As, outside the export paths.
enum PanelKey: String {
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

}
