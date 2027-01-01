import ApplicationServices
import Foundation
@testable import LogicProMCP

/// A Logic 13.0 with open projects, its Bounce window and its two file panels, as measured on 2026-12-23:
/// a panel opens on the folder that was used last, its pop-up shows only that folder's last name, a press
/// writes into whatever folder it stands on, and Logic is modal while it renders.
final class ExportPanelLogicModel: @unchecked Sendable {
    enum Open { case none, bounce, savePanel, stemPanel, progress }

    let projects: [String]
    var front: Int
    /// The folder the panels open on; a press writes there.
    var rememberedFolder: String
    private(set) var open = Open.none
    private(set) var presses = 0
    private(set) var menuPresses = 0
    private(set) var depth = "24비트", rate = "48kHz", fileType = "AIFF"
    private(set) var addToProject = true, mp3 = true
    /// Whole seconds of the range, shown in the window, and how long the written file really is.
    var seconds = 2, writtenSeconds = 2.0
    /// Start and End in beats from bar 1, and the project's end. With something selected they are the selection's.
    var range = (0.0, 4.0), projectEnd = 4.0
    var rangeIsStuck = false
    private(set) var rangeSteps = 0
    var whenStepped: (() -> Void)?
    var renderTime = 1.0
    var stems = ["Same", "Bass"]
    var unsaved = false

    // What goes wrong.
    private var handles: [FileHandle] = []
    var rejectFolderWrite = false
    private(set) var token = ""
    var offersDepths = ["16비트", "24비트", "32비트 부동소수"]
    var ignoresDepth = false
    var redrawDestinations = false
    var renderWritesNothing = false
    /// A closed menu goes on showing its items off until it was opened once.
    var itemsStale = false
    private var menuIsOpen = false
    /// The panel's confirm button is off for this long after the folder sheet closed.
    var confirmPause = 0.0
    private var confirmOnAt = 0.0
    /// A panel the user has opened: its title and AppKit's identifier. While it stands beside Logic's Bounce
    /// window, a press on it also confirms that window (LB-144).
    var userPanel: (title: String, identifier: String)?
    private(set) var userPanelPresses = 0
    /// An open plug-in window has the subrole of a dialog.
    var plugInIsOpen = false
    /// The next panel does not come.
    var folderPanelStaysAway = false
    /// AXPress on New Folder, and on the sheet's Create, answers kAXErrorActionUnsupported while it does what it
    /// should: measured for New Folder in the panel's first second (13.0.1, 2027-01-01).
    var newFolderAnswersError = false, createAnswersError = false
    /// The stem export also writes Logic-Temp-….tmp into the folder and removes it when it is done (13.0.1).
    var workingFile = false
    private var working: String?
    /// The stem panel shows its files as a list: it goes into a new folder and selects nothing, only the names of
    /// its rows carry their URL, and they are rows of level 1 under one of level 0 without a URL (13.0.1).
    var listView = false
    /// A sheet of the user's on the export panel, with its own Cancel.
    var userSheet = false
    private(set) var userSheetPresses = 0
    /// A pop-up's menu opens this late, and stays open after an item was chosen.
    var menuDelay = 0.0, menuStays = false
    private var menuDue: (at: Double, id: Int)?
    var menuOpen: Bool { openMenu != nil }
    var whenPanelComes: ((ExportPanelLogicModel) -> Void)?
    var beforeProof: ((ExportPanelLogicModel) -> Void)?
    var whenNamed: ((ExportPanelLogicModel) -> Void)?
    var whenPressed: ((ExportPanelLogicModel) -> Void)?

    private(set) var clock = 0.0
    private var sheet: String?
    private var name = ""
    private var renderEnds = 0.0
    private var pendingFiles: [String] = []
    private let builder = FakeAXRuntimeBuilder()

    init(projects: [String], front: Int = 0, rememberedFolder: String) {
        self.projects = projects
        self.front = front
        self.rememberedFolder = rememberedFolder
    }

    func rename(_ text: String) { name = text }

    var exporting: Bool { open == .progress }
    func panelIsOpen() -> Bool { [.bounce, .savePanel, .stemPanel].contains(open) }

    /// The render goes on whether or not anyone waits for it.
    func advance(_ time: TimeInterval) {
        clock += time

        if let due = menuDue, clock >= due.at { (openMenu, menuDue) = (due.id, nil) }
        if open == .progress, clock >= renderEnds {
            if !renderWritesNothing {
                for file in pendingFiles {
                    Self.writePCM(file, seconds: writtenSeconds, rate: Int(Double(rate.dropLast(3))! * 1000), bits: Int(depth.prefix(2))!)
                }
            }
            handles.removeAll()
            if let working { unlink(working) }
            working = nil
            if rememberedFolder.hasSuffix(token) {
                rememberedFolder = (rememberedFolder as NSString).deletingLastPathComponent
            }
            open = .none
        }
    }

    /// The user closes every dialog and opens no more.
    func closeAll() { (open, userPanel, whenPanelComes) = (.none, nil, nil) }

    /// Someone presses Cancel on Logic's progress window.
    func cancelRender() {
        handles.removeAll()
        for path in pendingFiles { unlink(path) }
        open = .none
        pendingFiles = []
    }

    var logic: ExportRun.Logic {
        .driving(ExportPanel(
            runtime: runtime, capturePID: getpid(), observeCapture: { [self] in token = $0.token },
            pause: { [self] in advance($0) }, now: { [self] in clock }
        ))
    }

    private enum ID {
        static let menuBar = 1, file = 2, bounceMenu = 3, bounceItem = 4, exportMenu = 5, stemItem = 6, openItem = 7, fileMenu = 8
        static let window = 100, close = 150
        static let userPanel = 190, userSplit = 191, userName = 192, userConfirm = 193, userCancel = 194, plugIn = 195, panel = 196
        static let dialog = 200, table = 201, pcm = 202, mp3 = 203, group = 204, add = 205, redrawnMP3 = 206
        static let type = 210, depth = 211, rate = 212, normalize = 213, perTrack = 214, labels = 220
        static let start = 230, end = 231, sliderStart = 232, sliderEnd = 233, text = 234, ok = 235, cancel = 236
        static let split = 300, name = 301, confirm = 302, cancelPanel = 303, browser = 304, list = 305
        static let userSheetCancel = 317, wherePopup = 318, rootRow = 319, rowFields = 1000
        static let newFolder = 316, sheet = 310, path = 311, replacement = 312, cancelSheet = 313, editor = 314, go = 315, progress = 320, items = 400, menus = 600, choices = 2000
    }

    private var ids: [Int: Int] = [:]
    private func e(_ id: Int) -> AXUIElement {
        let element = builder.element(id)
        ids[builder.elementID(element)] = id
        return element
    }
    private func id(_ element: AXUIElement) -> Int { ids[builder.elementID(element)] ?? -1 }

    var runtime: AXLogicProElements.Runtime {
        builder.makeLogicRuntime(
            appElement: e(0),
            attributeValueHandler: { [self] element, attribute in .some(value(id(element), attribute) as AnyObject?) },
            attributeValueResultHandler: { [self] element, attribute in .success(value(id(element), attribute) as AnyObject?) },
            childrenHandler: { [self] in children(id($0)).map(e) },
            childrenResultHandler: { [self] in .success(children(id($0)).map(e)) },
            setAttributeHandler: { [self] element, attribute, value in write(id(element), attribute, value) },
            performActionHandler: { [self] element, action in perform(id(element), action) }
        )
    }

    private var windows: [Int] {
        (userPanel == nil ? [] : [ID.userPanel]) + (plugInIsOpen ? [ID.plugIn] : [])
            + (open == .none ? [] : [filePanelIsOpen ? ID.panel : ID.dialog]) + ([front] + projects.indices.filter { $0 != front }).map { ID.window + $0 }
    }

    private var filePanelIsOpen: Bool { [.savePanel, .stemPanel].contains(open) }

    private func children(_ id: Int) -> [Int] {
        switch id {
        case 0: return [ID.menuBar] + windows
        case ID.menuBar: return [ID.file]
        case ID.file: return [ID.fileMenu]
        case ID.fileMenu: return [ID.openItem, ID.bounceMenu, ID.exportMenu]
        case ID.bounceMenu: return [ID.bounceItem]
        case ID.exportMenu: return [ID.stemItem]
        case ID.userPanel: return [ID.userSplit]
        case ID.userSplit: return [ID.userName, ID.userConfirm, ID.userCancel]
        case ID.dialog, ID.panel:
            switch open {
            case .none: return []
            case .bounce: return [ID.table, ID.group, ID.start, ID.end, ID.text, ID.normalize + 10, ID.normalize, ID.ok, ID.cancel]
            case .savePanel, .stemPanel: return [ID.split] + (sheet == nil ? [] : [ID.sheet]) + (userSheet ? [ID.replacement] : [])
            case .progress: return [ID.progress]
            }
        case ID.table: return [ID.pcm, redrawDestinations && !mp3 ? ID.redrawnMP3 : ID.mp3]
        case ID.group: return [ID.type, ID.depth, ID.rate, ID.add]
        case ID.start: return [ID.sliderStart]
        case ID.end: return [ID.sliderEnd]
        case ID.split:
            return [ID.browser, ID.confirm, ID.cancelPanel] + (open == .savePanel ? [ID.name] : [ID.perTrack, ID.newFolder, ID.wherePopup])
        case ID.browser: return [ID.list]
        case ID.list: return (listView ? [ID.rootRow] : []) + listed.indices.map { ID.items + $0 }
        case ID.items..<ID.menus where listView: return [ID.rowFields + id - ID.items]
        case ID.sheet: return [ID.path, ID.go, ID.cancelSheet]
        case ID.replacement: return [ID.userSheetCancel]
        case openMenu.map({ ID.menus + $0 }): return offered.indices.map { ID.choices + $0 }
        case openMenu: return [ID.menus + id]
        default: return []
        }
    }

    private var openMenu: Int?
    private var offered: [String] {
        switch openMenu {
        case ID.type: return ["AIFF", "WAVE", "CAF"]
        case ID.depth: return offersDepths
        case ID.rate: return ["44.1kHz", "48kHz", "96kHz"]
        default: return []
        }
    }
    private var listed: [String] {
        return ((try? FileManager.default.contentsOfDirectory(atPath: rememberedFolder)) ?? []).sorted().map { rememberedFolder + "/" + $0 }
    }

    private func value(_ id: Int, _ attribute: String) -> Any? {
        let project = id - ID.window
        switch attribute {
        case kAXMenuBarAttribute as String where id == 0: return e(ID.menuBar)
        case kAXWindowsAttribute as String where id == 0: return windows.map(e) as NSArray
        case kAXMainWindowAttribute as String where id == 0: return e(userPanel != nil ? ID.userPanel : filePanelIsOpen ? ID.panel : ID.window + front)
        case kAXDocumentAttribute as String where projects.indices.contains(project):
            return URL(fileURLWithPath: projects[project], isDirectory: true).absoluteString
        case kAXCancelButtonAttribute as String where id == ID.sheet: return e(ID.cancelSheet)
        case kAXCancelButtonAttribute as String where id == ID.replacement: return e(ID.userSheetCancel)
        case kAXDefaultButtonAttribute as String where id == ID.sheet: return e(ID.go)
        case kAXSelectedChildrenAttribute as String where id == ID.list: return (listView ? [] : [e(ID.items)]) as NSArray
        case kAXDisclosureLevelAttribute as String where listView && id >= ID.items && id < ID.menus: return 1
        case kAXDisclosureLevelAttribute as String where id == ID.rootRow: return 0
        case kAXCloseButtonAttribute as String where projects.indices.contains(project): return e(ID.close + project)
        case kAXEditedAttribute as String: return unsaved
        case kAXEnabledAttribute as String where id == ID.openItem: return open == .none
        case kAXEnabledAttribute as String where id == ID.bounceItem || id == ID.stemItem: return open == .none && !itemsStale
        case kAXEnabledAttribute as String where id == ID.confirm:
            beforeProof?(self)
            beforeProof = nil
            return clock >= confirmOnAt
        case kAXSelectedAttribute as String where id == ID.file: return menuIsOpen
        case kAXFocusedAttribute as String where id == ID.path: return true
        case kAXEnabledAttribute as String, kAXFrontmostAttribute as String: return true
        case kAXSubroleAttribute as String: 
            return [ID.dialog, ID.panel, ID.userPanel, ID.plugIn].contains(id) ? kAXDialogSubrole : nil
        case kAXModalAttribute as String: return id != ID.plugIn
        case kAXIdentifierAttribute as String:
            return [ID.openItem: "openDocument:", ID.name: "saveAsNameTextField", ID.confirm: "OKButton", ID.cancelPanel: "CancelButton", ID.path: "PathTextField", ID.editor: "PathTextField", ID.newFolder: "NewFolderButton", ID.sheet: "NewFolder", ID.replacement: "GoToWindow",
                    ID.userName: "saveAsNameTextField", ID.userConfirm: "OKButton", ID.userCancel: "CancelButton",
                    ID.userPanel: userPanel?.identifier ?? "", ID.panel: open == .savePanel ? "save-panel" : "open-panel",
                    ID.wherePopup: "where popup", ID.list: listView ? "ListView" : ""][id]
        case kAXRoleAttribute as String: return role(id)
        case kAXTitleAttribute as String:
            if id >= ID.choices { return offered.indices.contains(id - ID.choices) ? offered[id - ID.choices] : nil }
            return [ID.dialog: "‘Same’ 바운스", ID.panel: open == .stemPanel ? "열기" : "‘Same’ 바운스",
                    ID.userPanel: userPanel?.title ?? "", ID.plugIn: "Studio Grand", ID.file: "파일", ID.bounceMenu: "바운스", ID.bounceItem: "프로젝트 또는 섹션…", ID.exportMenu: "내보내기",
                    ID.stemItem: "모든 트랙을 오디오 파일로…", ID.ok: "확인", ID.cancel: "취소", ID.add: "프로젝트에 추가"][id]
        case kAXMinValueAttribute as String where id == ID.sliderStart || id == ID.sliderEnd: return 0.0
        case kAXMaxValueAttribute as String where id == ID.sliderStart || id == ID.sliderEnd: return projectEnd
        case kAXValueAttribute as String where id == ID.sliderStart: return range.0
        case kAXValueAttribute as String where id == ID.sliderEnd: return range.1
        case kAXDescriptionAttribute as String:
            func shown(_ beats: Double) -> String { "\t\(Int(beats) / 4 + 1)\t\(Int(beats) % 4 + 1)\t1\t1" }
            return [ID.pcm: "비압축", ID.mp3: "MP3", ID.redrawnMP3: "MP3", ID.start: shown(range.0), ID.end: shown(range.1)][id]
        case kAXTitleUIElementAttribute as String:
            return [ID.type, ID.depth, ID.rate].contains(id) ? e(id + 10) : nil
        case kAXPositionAttribute as String:
            return [ID.normalize: axPoint(100, 50), ID.normalize + 10: axPoint(20, 52), ID.text: axPoint(20, 90)][id]
        case kAXSizeAttribute as String: return axSize(60, 16)
        case kAXURLAttribute as String where id >= ID.rowFields && id < ID.choices:
            let files = listed
            return files.indices.contains(id - ID.rowFields) ? NSURL(fileURLWithPath: files[id - ID.rowFields]) : nil
        case kAXURLAttribute as String where listView && id >= ID.items && id < ID.menus: return nil
        case kAXURLAttribute as String where id == ID.items: return NSURL(fileURLWithPath: rememberedFolder)
        case kAXURLAttribute as String where id >= ID.items && id < ID.menus:
            let files = listed
            return files.indices.contains(id - ID.items) ? NSURL(fileURLWithPath: files[id - ID.items]) : nil
        case kAXValueAttribute as String where id == ID.mp3 && redrawDestinations && !mp3: return nil
        case kAXValueAttribute as String where id == ID.redrawnMP3: return 0
        case kAXValueAttribute as String:
            return [ID.type: fileType, ID.depth: depth, ID.rate: rate, ID.normalize: "끔", ID.perTrack: "트랙당 하나의 파일",
                    ID.type + 10: "파일 유형:", ID.depth + 10: "비트 심도:", ID.rate + 10: "샘플률:", ID.normalize + 10: "노멀라이즈:",
                    ID.text: "582KB의 여유 디스크 공간 필요(재생 시간 0:0\(seconds))", ID.name: name, ID.path: sheet as Any, ID.editor: sheet as Any,
                    ID.pcm: 1, ID.mp3: mp3 ? 1 : 0, ID.add: addToProject ? 1 : 0,
                    ID.wherePopup: (rememberedFolder as NSString).lastPathComponent][id]
        default: return nil
        }
    }

    private func role(_ id: Int) -> String {
        switch id {
        case ID.menuBar: return kAXMenuBarRole
        case ID.file: return kAXMenuBarItemRole
        case ID.fileMenu: return kAXMenuRole
        case ID.openItem, ID.bounceMenu, ID.bounceItem, ID.exportMenu, ID.stemItem: return kAXMenuItemRole
        case ID.table: return kAXScrollAreaRole
        case ID.group, ID.start, ID.end: return kAXGroupRole
        case ID.pcm, ID.mp3, ID.redrawnMP3, ID.add: return kAXCheckBoxRole
        case ID.type, ID.depth, ID.rate, ID.normalize, ID.perTrack, ID.wherePopup: return kAXPopUpButtonRole
        case ID.sliderStart, ID.sliderEnd: return kAXSliderRole
        case ID.newFolder, ID.userSheetCancel, ID.go, ID.ok, ID.cancel, ID.cancelSheet, ID.confirm, ID.cancelPanel, ID.userConfirm, ID.userCancel: return kAXButtonRole
        case ID.split, ID.browser, ID.userSplit: return kAXSplitGroupRole
        case ID.list: return listView ? kAXOutlineRole : kAXListRole
        case ID.sheet, ID.replacement: return kAXSheetRole
        case ID.name, ID.path, ID.editor, ID.userName: return kAXTextFieldRole
        case ID.progress: return kAXProgressIndicatorRole
        case ID.dialog, ID.panel, ID.userPanel, ID.plugIn, ID.window..<ID.close: return kAXWindowRole
        case ID.items..<ID.menus: return listView ? kAXRowRole : kAXTextFieldRole
        case ID.rootRow: return kAXRowRole
        case ID.rowFields..<ID.choices: return kAXTextFieldRole
        case openMenu.map({ ID.menus + $0 }): return kAXMenuRole
        default: return id >= ID.menus ? kAXMenuItemRole : kAXStaticTextRole
        }
    }

    private func write(_ id: Int, _ attribute: String, _ value: CFTypeRef) -> Bool {
        switch id {
        case ID.name:
            name = value as? String ?? ""
            confirmOnAt = clock + confirmPause
            whenNamed?(self)
        case ID.path: if rejectFolderWrite { return false }; if attribute == kAXValueAttribute as String { sheet = value as? String }
        case ID.userName: userPanelPresses += 1
        // A written value moves the field one bar towards it.
        case ID.sliderStart, ID.sliderEnd:
            guard let wanted = (value as? NSNumber)?.doubleValue else { return false }
            stepRange(id, wanted < (id == ID.sliderStart ? range.0 : range.1) ? -4 : 4)
        case ID.window..<ID.close where attribute == kAXMainAttribute as String: front = id - ID.window
        default: return false
        }
        return true
    }

    /// A step that would pass the project's start or end changes nothing.
    private func stepRange(_ id: Int, _ beats: Double) {
        let next = (id == ID.sliderStart ? range.0 : range.1) + beats
        guard !rangeIsStuck, next >= 0, next <= projectEnd else { return }
        rangeSteps += 1
        whenStepped?()
        if id == ID.sliderStart { range.0 = next } else { range.1 = next }
    }

    private func perform(_ id: Int, _ action: String) -> Bool {
        if action == kAXRaiseAction as String { return true }
        switch id {
        case ID.file where action == kAXPressAction as String: (menuIsOpen, itemsStale) = (true, false)
        case ID.fileMenu where action == kAXCancelAction as String: menuIsOpen = false
        // Out of an open menu the panel comes, but takes neither its folder nor Cancel.
        case ID.bounceItem where menuIsOpen, ID.stemItem where menuIsOpen: return false
        case ID.bounceItem where open == .none:
            (open, menuPresses) = (.bounce, menuPresses + 1)
            panelComes()
        case ID.stemItem where open == .none:
            (open, menuPresses) = (folderPanelStaysAway ? .none : .stemPanel, menuPresses + 1)
            panelComes()
        case ID.ok:
            (open, name) = (folderPanelStaysAway ? .none : .savePanel, "Same")
            panelComes()
        case ID.cancelSheet: sheet = nil
        case ID.userSheetCancel: (userSheet, userSheetPresses) = (false, userSheetPresses + 1)
        case ID.cancel, ID.cancelPanel: (open, sheet) = (.none, nil)
        case ID.userConfirm, ID.userCancel:
            (userPanel, userPanelPresses) = (nil, userPanelPresses + 1)
            if open == .bounce { (open, name) = (.savePanel, "Same") }
        case ID.sliderStart, ID.sliderEnd: stepRange(id, action == kAXIncrementAction as String ? 40 : -40)
        case ID.mp3: mp3.toggle()
        case ID.add: addToProject.toggle()
        case ID.type, ID.depth, ID.rate:
            if menuDelay > 0 { menuDue = (clock + menuDelay, id) } else { openMenu = id }
        case ID.path where action == kAXConfirmAction as String: return true // no effect (LB-131)
        case ID.newFolder:
            sheet = ""
            return !newFolderAnswersError
        case ID.go where action == kAXPressAction as String:
            guard let sheet, sheet == token else { return false }
            rememberedFolder += "/" + sheet
            try? FileManager.default.createDirectory(atPath: rememberedFolder, withIntermediateDirectories: false)
            self.sheet = nil
            return !createAnswersError
        case ID.confirm:
            presses += 1
            whenPressed?(self)
            // A stem export marks the project as changed, a bounce does not.
            if open == .stemPanel { unsaved = true }
            pendingFiles = open == .savePanel
                ? [rememberedFolder + "/" + name + "." + ["WAVE": "wav", "AIFF": "aif", "CAF": "caf"][fileType]!]
                : stems.map { rememberedFolder + "/" + $0 + ".wav" }
            if !renderWritesNothing {
                working = workingFile && open == .stemPanel ? rememberedFolder + "/Logic-Temp-131A77FE98.tmp" : nil
                handles = (pendingFiles + [working].compactMap { $0 }).compactMap { path in
                    guard FileManager.default.createFile(atPath: path, contents: Data([0])) else { return nil }
                    return FileHandle(forWritingAtPath: path)
                }
            }
            (open, renderEnds) = (.progress, clock + renderTime)
        case (ID.choices)...:
            let item = offered[id - ID.choices]
            switch openMenu {
            case ID.type: fileType = item
            case ID.depth: if !ignoresDepth { depth = item }
            case ID.rate: rate = item
            default: break
            }
            if !menuStays { openMenu = nil }
        default:
            if action == kAXCancelAction as String { openMenu = nil }
        }
        return true
    }

    private func panelComes() {
        whenPanelComes?(self)
    }

    /// A stereo WAVE file with a tone, the size its header says.
    static func writePCM(_ path: String, seconds: Double, rate: Int, bits: Int, declared: Double? = nil) {
        let frame = bits / 8 * 2, bytes = Int(seconds * Double(rate)) * frame, said = Int((declared ?? seconds) * Double(rate)) * frame
        func le(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(value >> (8 * $0) & 255) } }
        var data = Data("RIFF".utf8)
        data.append(contentsOf: le(36 + said, 4))
        data.append(Data("WAVEfmt ".utf8))
        for (value, count) in [(16, 4), (1, 2), (2, 2), (rate, 4), (rate * frame, 4), (frame, 2), (bits, 2)] {
            data.append(contentsOf: le(value, count))
        }
        data.append(Data("data".utf8))
        data.append(contentsOf: le(said, 4))
        let sample = bits / 8
        data.append(contentsOf: (0..<bytes).map { byte -> UInt8 in
            guard byte % sample == sample - 1 else { return 0 }
            return (byte / frame) % 100 < 50 ? 32 : 224
        })
        if let handle = FileHandle(forWritingAtPath: path) {
            defer { try? handle.close() }
            try? handle.truncate(atOffset: 0)
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }
}
