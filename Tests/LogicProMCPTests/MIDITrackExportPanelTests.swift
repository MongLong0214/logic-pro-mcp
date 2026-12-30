@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

private let panelSMF = Data([0x4D,0x54,0x68,0x64,0,0,0,6,0,0,0,1,1,0xE0,
    0x4D,0x54,0x72,0x6B,0,0,0,4,0,0xFF,0x2F,0])

@MainActor
private struct MIDIExportPanelFixture {
    let builder = FakeAXRuntimeBuilder()
    let app: AXUIElement
    let window: AXUIElement
    let panel: AXUIElement
    let runtime: AXLogicProElements.Runtime
    /// The folder the panel stands in, where a save puts the file.
    let shown: URL
    let document: String

    init(destination: URL, shown: URL? = nil, fault: String = "") {
        let b = builder
        let splitLayout = fault == "split"
        let shown = shown ?? destination.deletingLastPathComponent()
        self.shown = shown
        lastFolder = ["project_folder", "recorded_on_close"].contains(fault) ? nil : shown
        recordedOnClose = fault == "recorded_on_close"
        document = fault == "project_folder" ? shown.appendingPathComponent("fixture.logicx", isDirectory: true).absoluteString : "file:///fixture.logicx/"
        app = b.element(0); window = b.element(1); panel = b.element(8)
        let app = app, window = window, panel = panel
        let tag = b.element(45)
        b.setRole(tag, "AXHelpTag")
        b.setFrame(tag, x: 550, y: 230, width: 108, height: 18)
        let bar = b.element(2), file = b.element(3), menu = b.element(4)
        let export = b.element(5), submenu = b.element(6), leaf = b.element(7)
        let name = b.element(9), save = b.element(10), cancel = b.element(11)
        let browser = b.element(12), list = b.element(13), group = b.element(14), folder = b.element(15)
        let go = b.element(16), path = b.element(17), popup = b.element(38)
        for (element, role) in [(app, "AXApplication"), (window, "AXWindow"), (bar, "AXMenuBar"),
            (file, "AXMenuBarItem"), (menu, "AXMenu"), (export, "AXMenuItem"), (submenu, "AXMenu"),
            (leaf, "AXMenuItem"), (panel, "AXWindow"), (name, "AXTextField"), (save, "AXButton"),
            (cancel, "AXButton"), (browser, "AXBrowser"), (list, "AXList"), (group, "AXGroup"),
            (folder, "AXTextField"), (go, "AXSheet"), (path, "AXTextField")] { b.setRole(element, role) }
        for (element, id) in [(panel, "save-panel"), (name, "saveAsNameTextField"), (save, "OKButton"),
            (cancel, "CancelButton"), (browser, "ColumnView"), (go, "GoToWindow"), (path, "PathTextField")] {
            b.setAttribute(element, kAXIdentifierAttribute as String, id)
        }
        b.setRole(popup, "AXPopUpButton")
        b.setAttribute(popup, "AXIdentifier", "where popup")
        b.setAttribute(popup, "AXValue", ["wrong_folder", "translated"].contains(fault) ? "another folder" : shown.lastPathComponent)
        b.setAttribute(window, kAXDocumentAttribute as String, document)
        b.setAttribute(window, kAXSubroleAttribute as String, kAXStandardWindowSubrole)
        b.setAttribute(window, kAXModalAttribute as String, kCFBooleanFalse!)
        b.setAttribute(panel, kAXSubroleAttribute as String, kAXDialogSubrole)
        b.setAttribute(panel, kAXModalAttribute as String, kCFBooleanTrue!)
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        b.setAttribute(app, kAXFocusedWindowAttribute as String, window)
        b.setAttribute(app, "AXMenuBar", bar)
        b.setAttribute(app, kAXWindowsAttribute as String, fault == "preexisting" ? [window, panel] : [window])
        if fault == "standing_tag" { b.setAttribute(app, "AXWindows", [tag, window]) }
        let other = b.element(30), selection = b.element(31)
        b.setRole(other, "AXMenuBarItem")
        b.setAttribute(other, "AXTitle", "편집")
        b.setChildren(other, [b.element(32)])
        b.setRole(selection, "AXMenuItem")
        b.setAttribute(selection, "AXTitle", fault == "duplicate" ? "모든 MIDI 트랙을 MIDI 파일로…" : "선택 범위를 MIDI 파일로…")
        for item in [selection, leaf] {
            b.setAttribute(item, "AXIdentifier", "globalMenuItemCall:")
            b.setAttribute(item, "AXEnabled", true)
        }
        b.setChildren(bar, [other, file]); b.setChildren(file, [menu]); b.setChildren(menu, [export])
        b.setChildren(export, [submenu]); b.setChildren(submenu, [selection, leaf])
        b.setAttribute(file, kAXTitleAttribute as String, "파일")
        b.setAttribute(export, kAXTitleAttribute as String, "내보내기")
        b.setAttribute(leaf, kAXTitleAttribute as String, "모든 MIDI 트랙을 MIDI 파일로…")
        for element in [file, export, leaf, save, cancel] { b.setAttribute(element, kAXEnabledAttribute as String, true) }
        b.setChildren(panel, [name, save, cancel, popup, browser]); b.setChildren(browser, [list])
        b.setChildren(list, [group]); b.setChildren(group, [folder]); b.setChildren(go, [path])
        if fault == "unreadable_identifier" || fault == "unreadable_role" {
            let unread = b.element(18)
            b.setRole(unread, "AXButton")
            b.setChildren(panel, [name, save, cancel, popup, browser, unread])
        }
        b.setAttribute(list, kAXSelectedChildrenAttribute as String, [group])
        if splitLayout {
            let split = b.element(37)
            b.setRole(split, "AXSplitGroup"); b.setRole(browser, "AXSplitGroup")
            b.setChildren(split, [name, save, cancel, popup, browser])
            b.setChildren(panel, [split])
        }
        let renewed = b.element(47)
        b.setRole(renewed, "AXMenuItem")
        b.setAttribute(renewed, kAXTitleAttribute as String, "모든 MIDI 트랙을 MIDI 파일로…")
        b.setAttribute(renewed, "AXIdentifier", "globalMenuItemCall:")
        if fault == "stale_mark" || fault == "really_disabled" { b.setAttribute(leaf, "AXEnabled", false) }
        b.setAttribute(name, kAXValueAttribute as String, "initial.mid")
        b.setAttribute(path, kAXValueAttribute as String, "")
        runtime = b.makeLogicRuntime(appElement: app, attributeValueHandler: { element, attribute in
            if fault == "where_delayed", CFEqual(element, b.element(38)), attribute == "AXValue",
               b.attributeValue(app, "folder_ready") == nil {
                b.setAttribute(app, "folder_ready", true)
                return "previous" as NSString
            }
            if fault == "replaced_go", CFEqual(element, path), attribute == kAXValueAttribute as String,
               (b.attributeValue(path, attribute) as? String ?? "") != "" {
                let replacement = b.element(23), replacementPath = b.element(24)
                b.setRole(replacement, "AXSheet"); b.setRole(replacementPath, "AXTextField")
                b.setAttribute(replacement, kAXIdentifierAttribute as String, "GoToWindow")
                b.setAttribute(replacementPath, kAXIdentifierAttribute as String, "PathTextField")
                b.setChildren(replacement, [replacementPath])
                b.setChildren(panel, [name, save, cancel, popup, browser, replacement])
            }
            if fault == "late_panel_replaced", CFEqual(element, save), attribute == kAXEnabledAttribute as String {
                b.setAttribute(app, kAXWindowsAttribute as String, [window, b.element(25)])
            }
            if fault == "late_folder", CFEqual(element, save), attribute == kAXEnabledAttribute as String {
                b.setAttribute(app, "late_destination_changed", true)
                b.setAttribute(popup, "AXValue", "another folder")
            }
            if fault == "late_name", CFEqual(element, save), attribute == kAXEnabledAttribute as String {
                b.setAttribute(app, "late_destination_changed", true)
                b.setAttribute(name, kAXValueAttribute as String, "unowned.mid")
            }
            return nil
        }, attributeValueResultHandler: { element, attribute in
            if (fault == "retiring_go" || fault == "persistent_retiring_go"), CFEqual(element, go), attribute == kAXRoleAttribute as String,
               b.attributeValue(app, "returns") as? Int == 1,
               (fault == "persistent_retiring_go" || b.attributeValue(app, "retired_read") == nil) {
                b.setAttribute(app, "retired_read", true)
                if fault == "retiring_go" { b.setChildren(panel, [name, save, cancel, popup, browser]) }
                return .failure(.init(raw: AXError.invalidUIElement.rawValue))
            }
            if CFEqual(element, b.element(32)), attribute == "AXRole" {
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            }
            if fault == "unreadable_role", CFEqual(element, b.element(18)), attribute == kAXRoleAttribute as String {
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            }
            if fault == "unreadable_identifier", CFEqual(element, b.element(18)), attribute == kAXIdentifierAttribute as String {
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            }
            return nil
        }, setAttributeHandler: { element, attribute, value in
            b.setAttribute(element, attribute, value)
            return true
        }, performActionHandler: { element, action in
            if fault == "stale_mark" || fault == "really_disabled" {
                // Logic brings the marks up to date, with new submenu items, when the File menu opens.
                if CFEqual(element, file), action == kAXPressAction as String {
                    b.setAttribute(file, "AXSelected", true)
                    b.setAttribute(renewed, "AXEnabled", fault == "stale_mark")
                    b.setChildren(submenu, [selection, renewed])
                    return true
                }
                if CFEqual(element, menu), action == kAXCancelAction as String { b.setAttribute(file, "AXSelected", false); return true }
            }
            if CFEqual(element, leaf) || CFEqual(element, renewed), action == kAXPressAction as String {
                if fault == "foreign_window" {
                    let other = b.element(46)
                    b.setRole(other, "AXWindow")
                    b.setAttribute(other, "AXTitle", "User window")
                    b.setAttribute(app, "AXWindows", [window, other])
                    return true
                }
                b.setAttribute(app, "AXWindows", ["standing_tag", "panel_tag"].contains(fault) ? [tag, window, panel] : [window, panel])
                b.setAttribute(app, kAXFocusedWindowAttribute as String, panel)
                if fault == "replaced_panel" { b.setAttribute(app, "AXWindows", [window, b.element(20)]) }
                if fault == "other_focused_window" {
                    b.setAttribute(app, "AXWindows", [window, panel, b.element(22)])
                    b.setAttribute(app, "AXMainWindow", b.element(22))
                }
                if fault == "changed_document" { b.setAttribute(window, kAXDocumentAttribute as String, "file:///other.logicx/") }
            }
            if CFEqual(element, save), fault == "replace" {
                b.setAttribute(save, "presses", 1)
                let alert = b.element(34), back = b.element(35), replace = b.element(36)
                b.setRole(alert, "AXSheet")
                b.setAttribute(alert, "AXTitle", "파일 대치")
                b.setRole(back, "AXButton"); b.setRole(replace, "AXButton")
                b.setAttribute(back, "AXTitle", "취소"); b.setAttribute(replace, "AXTitle", "대치")
                b.setChildren(alert, [back, replace])
                b.setChildren(panel, [name, save, cancel, popup, browser, alert])
                return true
            }
            if CFEqual(element, b.element(33)) || CFEqual(element, b.element(35)) {
                b.setChildren(panel, [name, save, cancel, popup, browser])
            }
            if CFEqual(element, save) || CFEqual(element, cancel) {
                b.setAttribute(element, "presses", (b.attributeValue(element, "presses") as? Int ?? 0) + 1)
                if CFEqual(element, save) {
                    guard let value = b.attributeValue(name, "AXValue") as? String, value.hasPrefix("LPM-") else { return false }
                    let output = shown.appendingPathComponent(value)
                    if fault == "disk" || fault == "saved_alert" {
                        let alert = b.element(42)
                        b.setRole(alert, "AXWindow")
                        b.setAttribute(alert, "AXModal", true)
                        b.setAttribute(alert, "AXTitle", "디스크 공간 부족")
                        let ok = b.element(43)
                        b.setRole(ok, "AXButton")
                        b.setChildren(alert, [ok])
                        if fault == "saved_alert" {
                            try? panelSMF.write(to: output)
                            b.setRole(b.element(44), "AXWindow")
                            b.setAttribute(app, "AXWindows", [window, b.element(44), alert])
                        } else {
                            b.setAttribute(app, "AXWindows", [window, panel, alert])
                        }
                        return true
                    }
                    if fault == "passing_window" || fault == "standing_window" {
                        // The first export after Logic starts: a window without label or button, gone a moment later.
                        let passing = b.element(44)
                        b.setRole(passing, "AXWindow")
                        try? panelSMF.write(to: output)
                        b.setAttribute(app, "AXWindows", [window, passing])
                        // A passing window can own main until the project
                        // returns. The standing passive window never does.
                        if fault == "passing_window" { b.setAttribute(app, "AXMainWindow", passing) }
                        return true
                    }
                    if fault != "missing" {
                        let data = fault == "truncated" || fault == "growing" ? Data(panelSMF.dropLast()) : panelSMF
                        try? data.write(to: output)
                    }
                    if ["slow", "stays", "stuck", "missing"].contains(fault) { return true }
                } else if fault == "stuck" { return true }
                b.setAttribute(app, "AXWindows", ["standing_tag", "saved_tag"].contains(fault) ? [tag, window] : [window])
                b.setAttribute(app, kAXFocusedWindowAttribute as String, window)
            }
            return true
        })
    }

    /// What macOS keeps as the folder of the last save.
    var lastFolder: URL?
    /// macOS notes the folder a panel stood in when the panel closes.
    let recordedOnClose: Bool

    func driver(onPoll: @escaping @MainActor (Int) -> Void = { _ in }) -> MIDITrackExportPanel {
        let start = ContinuousClock.now
        var polls = 0
        let last = lastFolder, shown = shown, builder = builder, recordedOnClose = recordedOnClose
        return .init(window: window, document: document, runtime: runtime,
              permittingAction: { true },
              now: { start.advanced(by: .milliseconds(polls * 100)) }, deadline: start.advanced(by: .seconds(25)), lastFolder: {
                  recordedOnClose && builder.attributeValue(builder.element(11), "presses") != nil ? shown : last
              },
              sleep: { _ in polls += 1; onPoll(polls) })
    }

    var pressed: [Int] {
        builder.allActionCalls.map { call in
            (0...36).first { builder.elementID(builder.element($0)) == call.elementID } ?? -1
        }
    }

    var savePresses: Int { builder.attributeValue(builder.element(10), "presses") as? Int ?? 0 }
    var cancelPresses: Int { builder.attributeValue(builder.element(11), "presses") as? Int ?? 0 }
}

@MainActor @Test(arguments: ["", "where_delayed", "split", "project_folder", "translated"]) func midiExportPanelUsesUniqueBasenameAndSavesOnlyOnce(layout: String) async throws {
    let temporary = try ExportTemporaryFiles.temporaryExportFile()
    defer { ExportTemporaryFiles.cleanupTemporaryExportFile(temporary) }
    let f = MIDIExportPanelFixture(destination: temporary.fileURL, fault: layout)
    // macOS translates the names of its own folders on the screen, and marks them with this file.
    if layout == "translated" { try Data().write(to: f.shown.appendingPathComponent(".localized")) }
    let driver = f.driver()
    let ui = MIDIExportUI()
    try await MIDIExportContext.$ui.withValue(ui) { try await driver.exportAll(to: temporary.fileURL) }
    #expect(ui.panel == "closed")
    #expect(f.savePresses == 1 && f.cancelPresses == 0)
    let generated = try #require(f.builder.attributeValue(f.builder.element(9), "AXValue") as? String)
    #expect(generated.hasPrefix("LPM-") && generated.hasSuffix(".mid"))
    #expect(f.builder.attributeValue(f.app, "returns") == nil)
    #expect(try Data(contentsOf: temporary.fileURL) == panelSMF)
    do { try await driver.exportAll(to: temporary.fileURL); Issue.record("Repeated export was admitted") } catch { }
    #expect(f.savePresses == 1)
    #expect(f.pressed == [7, 10])
}

/// LB-248, native of 3.24.0, 2026-12-30: an export into folder A, then in another project an import, then an export. The
/// panel stands in A, and the folder macOS remembers is the import's, which is gone.
@MainActor @Test func midiExportPanelIsOpenedAgainWhenOnlyItsClosingRecordsTheFolder() async throws {
    let temporary = try ExportTemporaryFiles.temporaryExportFile(), earlier = try ExportTemporaryFiles.temporaryExportFile()
    defer { ExportTemporaryFiles.cleanupTemporaryExportFile(temporary); ExportTemporaryFiles.cleanupTemporaryExportFile(earlier) }
    let folder = earlier.fileURL.deletingLastPathComponent()
    try Data("one".utf8).write(to: folder.appendingPathComponent("one.mid"))
    let before = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    let f = MIDIExportPanelFixture(destination: temporary.fileURL, shown: folder, fault: "recorded_on_close")
    let ui = MIDIExportUI()
    try await MIDIExportContext.$ui.withValue(ui) { try await f.driver().exportAll(to: temporary.fileURL) }
    #expect(ui.panel == "closed")
    #expect(f.pressed == [7, 11, 7, 10])
    #expect(try Data(contentsOf: temporary.fileURL) == panelSMF)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == before)
    #expect(try Data(contentsOf: folder.appendingPathComponent("one.mid")) == Data("one".utf8))
}

@MainActor @Test(arguments: ["wrong_folder", "late_folder", "preexisting", "changed_document", "replaced_panel", "unreadable_identifier", "unreadable_role", "other_focused_window", "late_panel_replaced", "late_name"])
func midiExportPanelRefusesWrongOwnershipAndDestination(fault: String) async throws {
    let temporary = try ExportTemporaryFiles.temporaryExportFile()
    defer { ExportTemporaryFiles.cleanupTemporaryExportFile(temporary) }
    let f = MIDIExportPanelFixture(destination: temporary.fileURL, fault: fault)
    do {
        try await f.driver().exportAll(to: temporary.fileURL)
        Issue.record("An unqualified panel or folder was saved")
    } catch {
        if fault == "unreadable_role" {
            #expect(error as? MIDITrackExportPanel.Failure == .unavailable("save_panel_ready:panel_attribute_unreadable:AXRole:\(AXError.cannotComplete.rawValue)"))
        }
    }
    #expect(f.savePresses == 0)
    if fault == "late_name" {
        let changed = try #require(f.builder.attributeValue(f.app, "late_destination_changed") as? Bool)
        #expect(changed)
    }
    if fault == "preexisting" || fault == "replaced_panel" { #expect(f.cancelPresses == 0) }
    // Looked at twice, and still not known: both panels are cancelled and nothing is written.
    if fault == "wrong_folder" { #expect(f.pressed == [7, 11, 7, 11]) }
}

/// 13.0.1, 12-29: the panel opens in the folder of the last save and does not leave it. Until then every export waited
/// there until its deadline and left the panel open.
@MainActor @Test(arguments: ["", "truncated"])
func midiExportSavesWhereThePanelStandsAndMovesTheFile(fault: String) async throws {
    let temporary = try ExportTemporaryFiles.temporaryExportFile()
    defer { ExportTemporaryFiles.cleanupTemporaryExportFile(temporary) }
    let elsewhere = FileManager.default.temporaryDirectory.appendingPathComponent("Songs é " + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: elsewhere) }
    let f = MIDIExportPanelFixture(destination: temporary.fileURL, shown: elsewhere, fault: fault)
    let ui = MIDIExportUI()
    let result = await Task { try await MIDIExportContext.$ui.withValue(ui) { try await f.driver().exportAll(to: temporary.fileURL) } }.result
    #expect(f.savePresses == 1)
    if fault.isEmpty {
        try result.get()
        #expect(try Data(contentsOf: temporary.fileURL) == panelSMF)
    } else {
        #expect(throws: (any Error).self) { try result.get() }
    }
    #expect(ui.unfinished == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
}

@MainActor @Test(arguments: ["duplicate", "replace"])
func midiExportCancelsOnlyOwnedSurfaces(fault: String) async throws {
    let temporary = try ExportTemporaryFiles.temporaryExportFile()
    defer { ExportTemporaryFiles.cleanupTemporaryExportFile(temporary) }
    let f = MIDIExportPanelFixture(destination: temporary.fileURL, fault: fault)
    let ui = MIDIExportUI()
    do {
        try await MIDIExportContext.$ui.withValue(ui) { try await f.driver().exportAll(to: temporary.fileURL) }
        Issue.record("Unexpected save")
    } catch {
        if fault == "replace" { #expect(String(describing: error).contains("파일 대치")) }
        #expect(ui.panel == (fault == "duplicate" ? "not_opened" : "closed"))
        let actions = f.pressed
        #expect(actions == (fault == "duplicate" ? [] : [7, 10, 35, 11]))
    }
}

// Live 12-27: the first export after a project opened was refused, because the closed File menu still showed the item disabled.
@MainActor @Test(arguments: ["stale_mark", "really_disabled"])
func midiExportRefreshesAStaleDisabledMenuItem(fault: String) async throws {
    let temporary = try ExportTemporaryFiles.temporaryExportFile()
    defer { ExportTemporaryFiles.cleanupTemporaryExportFile(temporary) }
    let f = MIDIExportPanelFixture(destination: temporary.fileURL, fault: fault)
    if fault == "stale_mark" {
        try await f.driver().exportAll(to: temporary.fileURL)
        #expect(f.savePresses == 1 && f.cancelPresses == 0)
    } else {
        do {
            try await f.driver().exportAll(to: temporary.fileURL)
            Issue.record("A disabled command was pressed")
        } catch { #expect(String(describing: error).contains("control_disabled_or_unreadable")) }
        #expect(f.savePresses == 0)
    }
}

@MainActor @Test(arguments: ["slow", "stays", "stuck", "growing", "missing", "truncated", "disk", "passing_window"])
func midiSaveObservesBothArtifactAndPanel(fault: String) async throws {
    let temporary = try ExportTemporaryFiles.temporaryExportFile()
    defer { ExportTemporaryFiles.cleanupTemporaryExportFile(temporary) }
    let f = MIDIExportPanelFixture(destination: temporary.fileURL, fault: fault)
    var polls = 0
    let driver = f.driver { tick in
        polls = tick
        if tick == 125 {
            if fault == "slow" || fault == "passing_window" { f.builder.setAttribute(f.app, "AXWindows", [f.window]) }
            if fault == "passing_window" { f.builder.setAttribute(f.app, "AXMainWindow", f.window) }
            if fault == "growing", let name = f.builder.attributeValue(f.builder.element(9), "AXValue") as? String {
                try? panelSMF.write(to: temporary.directoryURL.appendingPathComponent(name))
            }
        }
    }
    let ui = MIDIExportUI()
    do {
        try await MIDIExportContext.$ui.withValue(ui) { try await driver.exportAll(to: temporary.fileURL) }
        #expect(["slow", "stays", "stuck", "growing", "passing_window"].contains(fault))
        #expect(polls >= 125 && polls < 250)
        #expect(ui.panel == (fault == "stuck" ? "still_open" : "closed"))
    } catch {
        #expect(["missing", "truncated", "disk"].contains(fault))
        if fault == "disk" { #expect(String(describing: error).contains("디스크 공간 부족")) }
        if fault == "truncated" { #expect(ui.panel == "closed") }
    }
    #expect(f.savePresses == 1)
    #expect(f.cancelPresses == (["missing", "stays", "stuck"].contains(fault) ? 1 : 0))
}

@MainActor @Test(arguments: ["standing_tag", "panel_tag", "saved_tag", "standing_window", "foreign_window", "saved_alert"])
func midiExportDistinguishesTagsFromWindows(fault: String) async throws {
    let temporary = try ExportTemporaryFiles.temporaryExportFile()
    defer { ExportTemporaryFiles.cleanupTemporaryExportFile(temporary) }
    let f = MIDIExportPanelFixture(destination: temporary.fileURL, fault: fault)
    var polls = 0
    let driver = f.driver { polls = $0 }
    let ui = MIDIExportUI()
    do {
        try await MIDIExportContext.$ui.withValue(ui) { try await driver.exportAll(to: temporary.fileURL) }
        #expect(fault != "foreign_window" && fault != "saved_alert")
        #expect(f.savePresses == 1)
        #expect(ui.panel == "closed")
        #expect(try Data(contentsOf: temporary.fileURL) == panelSMF)
    } catch {
        if fault == "saved_alert" {
            #expect(String(describing: error).contains("디스크 공간 부족"))
            #expect(f.savePresses == 1)
        } else {
            #expect(fault == "foreign_window")
            #expect(String(describing: error).contains("User window"))
            #expect(f.savePresses == 0)
        }
    }
    #expect(f.cancelPresses == 0)
    #expect(polls < 125)
}
