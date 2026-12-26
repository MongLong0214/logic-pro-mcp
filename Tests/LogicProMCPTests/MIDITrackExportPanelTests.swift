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
    let keyboard: MIDITrackExportPanel.Keyboard

    init(destination: URL, fault: String = "") {
        let b = builder
        let splitLayout = fault.hasPrefix("where_") || ["split", "marker", "icons", "outline"].contains(fault)
        app = b.element(0); window = b.element(1); panel = b.element(8)
        let app = app, window = window, panel = panel
        let tag = b.element(45)
        b.setRole(tag, "AXHelpTag")
        b.setFrame(tag, x: 550, y: 230, width: 108, height: 18)
        let bar = b.element(2), file = b.element(3), menu = b.element(4)
        let export = b.element(5), submenu = b.element(6), leaf = b.element(7)
        let name = b.element(9), save = b.element(10), cancel = b.element(11)
        let browser = b.element(12), list = b.element(13), group = b.element(14), folder = b.element(15)
        let go = b.element(16), path = b.element(17)
        for (element, role) in [(app, "AXApplication"), (window, "AXWindow"), (bar, "AXMenuBar"),
            (file, "AXMenuBarItem"), (menu, "AXMenu"), (export, "AXMenuItem"), (submenu, "AXMenu"),
            (leaf, "AXMenuItem"), (panel, "AXWindow"), (name, "AXTextField"), (save, "AXButton"),
            (cancel, "AXButton"), (browser, "AXBrowser"), (list, "AXList"), (group, "AXGroup"),
            (folder, "AXTextField"), (go, "AXSheet"), (path, "AXTextField")] { b.setRole(element, role) }
        for (element, id) in [(panel, "save-panel"), (name, "saveAsNameTextField"), (save, "OKButton"),
            (cancel, "CancelButton"), (browser, "ColumnView"), (go, "GoToWindow"), (path, "PathTextField")] {
            b.setAttribute(element, kAXIdentifierAttribute as String, id)
        }
        b.setAttribute(window, kAXDocumentAttribute as String, "file:///fixture.logicx/")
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
        b.setChildren(panel, [name, save, cancel, browser]); b.setChildren(browser, [list])
        b.setChildren(list, [group]); b.setChildren(group, [folder]); b.setChildren(go, [path])
        if fault == "unreadable_identifier" || fault == "unreadable_role" {
            let unread = b.element(18)
            b.setRole(unread, "AXButton")
            b.setChildren(panel, [name, save, cancel, browser, unread])
        }
        if fault == "deeper_selected" {
            let nestedList = b.element(19), nestedGroup = b.element(20), nestedFolder = b.element(21)
            b.setRole(nestedList, "AXList"); b.setRole(nestedGroup, "AXGroup"); b.setRole(nestedFolder, "AXTextField")
            b.setChildren(browser, [list, nestedList]); b.setChildren(nestedList, [nestedGroup]); b.setChildren(nestedGroup, [nestedFolder])
            b.setAttribute(nestedList, kAXSelectedChildrenAttribute as String, [nestedGroup])
            b.setAttribute(nestedFolder, kAXURLAttribute as String, destination.deletingLastPathComponent().appendingPathComponent("child", isDirectory: true) as NSURL)
        }
        b.setAttribute(list, kAXSelectedChildrenAttribute as String, [group])
        b.setAttribute(folder, kAXURLAttribute as String, (fault == "wrong_folder" ? URL(fileURLWithPath: "/other") : destination.deletingLastPathComponent()) as NSURL)
        if splitLayout {
            let split = b.element(37)
            b.setRole(split, "AXSplitGroup"); b.setRole(browser, "AXSplitGroup")
            b.setChildren(split, [name, save, cancel, browser])
            b.setChildren(panel, [split])
            b.setAttribute(list, "AXSelectedChildren", fault == "split" ? [folder] : [])
            b.setChildren(list, [folder])
            if fault == "icons" || fault == "outline" {
                b.setRole(list, fault == "icons" ? "AXGrid" : "AXOutline")
                b.setRole(folder, "AXCell")
            }
        }
        if fault.hasPrefix("where_") {
            let popup = b.element(38), directory = destination.deletingLastPathComponent()
            b.setRole(popup, "AXPopUpButton")
            b.setAttribute(popup, "AXIdentifier", "where popup")
            b.setAttribute(popup, "AXValue", directory.lastPathComponent + (fault == "where_prefix" ? "-other" : ""))
            if fault == "where_url" {
                b.removeAttribute(popup, "AXValue")
                b.setAttribute(popup, "AXURL", directory as NSURL)
            }
            if fault == "where_conflict" {
                b.setAttribute(popup, "AXURL", directory.deletingLastPathComponent() as NSURL)
            }
            if fault == "where_fallback" { b.removeAttribute(popup, "AXValue") }
            else { b.setChildren(list, []) }
            b.setChildren(b.element(37), [name, save, cancel, popup, browser])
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
               b.attributeValue(app, "folder_ready") == nil { return "previous" as NSString }
            if fault == "cold", CFEqual(element, folder), attribute == "AXURL",
               b.attributeValue(app, "folder_ready") == nil {
                b.setAttribute(app, "folder_ready", true)
                return URL(fileURLWithPath: "/previous") as NSURL
            }
            if fault == "replaced_go", CFEqual(element, path), attribute == kAXValueAttribute as String,
               (b.attributeValue(path, attribute) as? String ?? "") != "" {
                let replacement = b.element(23), replacementPath = b.element(24)
                b.setRole(replacement, "AXSheet"); b.setRole(replacementPath, "AXTextField")
                b.setAttribute(replacement, kAXIdentifierAttribute as String, "GoToWindow")
                b.setAttribute(replacementPath, kAXIdentifierAttribute as String, "PathTextField")
                b.setChildren(replacement, [replacementPath])
                b.setChildren(panel, [name, save, cancel, browser, replacement])
            }
            if fault == "late_panel_replaced", CFEqual(element, save), attribute == kAXEnabledAttribute as String {
                b.setAttribute(app, kAXWindowsAttribute as String, [window, b.element(25)])
            }
            if fault == "where_drift", CFEqual(element, save), attribute == "AXEnabled" {
                b.setAttribute(b.element(38), "AXValue", "another folder")
            }
            if fault == "late_folder", CFEqual(element, save), attribute == kAXEnabledAttribute as String {
                b.setAttribute(app, "late_destination_changed", true)
                b.setAttribute(folder, kAXURLAttribute as String, URL(fileURLWithPath: "/tmp", isDirectory: true) as NSURL)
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
                if fault == "retiring_go" { b.setChildren(panel, [name, save, cancel, browser]) }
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
            if fault == "cold", CFEqual(element, name), attribute == "AXValue",
               b.attributeValue(app, "folder_ready") == nil {
                b.setAttribute(save, "AXEnabled", false)
            }
            b.setAttribute(element, attribute, value)
            if CFEqual(element, name), attribute == "AXSelectedText", value as? String == "/" {
                b.setChildren(panel, splitLayout ? [b.element(37), go] : [name, save, cancel, browser, go])
                b.setAttribute(app, "AXFocusedUIElement", fault == "lost_field" ? name : path)
                let close = b.element(33)
                b.setRole(close, "AXButton")
                b.setAttribute(close, "AXIdentifier", "CloseButton")
                b.setChildren(go, [path, close])
            }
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
                b.setChildren(panel, [name, save, cancel, browser, alert])
                return true
            }
            if CFEqual(element, b.element(33)) || CFEqual(element, b.element(35)) {
                b.setChildren(panel, [name, save, cancel, browser])
            }
            if CFEqual(element, save) || CFEqual(element, cancel) {
                b.setAttribute(element, "presses", (b.attributeValue(element, "presses") as? Int ?? 0) + 1)
                if CFEqual(element, save) {
                    if fault == "disk" || fault == "saved_alert" {
                        let alert = b.element(42)
                        b.setRole(alert, "AXWindow")
                        b.setAttribute(alert, "AXModal", true)
                        b.setAttribute(alert, "AXTitle", "디스크 공간 부족")
                        let ok = b.element(43)
                        b.setRole(ok, "AXButton")
                        b.setChildren(alert, [ok])
                        if fault == "saved_alert" {
                            try? panelSMF.write(to: destination)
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
                        try? panelSMF.write(to: destination)
                        b.setAttribute(app, "AXWindows", [window, passing])
                        // A passing window can own main until the project
                        // returns. The standing passive window never does.
                        if fault == "passing_window" { b.setAttribute(app, "AXMainWindow", passing) }
                        return true
                    }
                    if fault != "missing" {
                        let data = fault == "truncated" || fault == "growing" ? Data(panelSMF.dropLast()) : panelSMF
                        try? data.write(to: destination)
                    }
                    if ["slow", "stays", "stuck", "missing"].contains(fault) { return true }
                } else if fault == "stuck" { return true }
                b.setAttribute(app, "AXWindows", ["standing_tag", "saved_tag"].contains(fault) ? [tag, window] : [window])
                b.setAttribute(app, kAXFocusedWindowAttribute as String, window)
            }
            return true
        })
        keyboard = .init(post: { key, _ in
            let extras = fault == "unreadable_identifier" ? [b.element(18)] : []
            guard key == 36, fault != "keyboard_refused" else { return false }
            if splitLayout, fault != "split",
               let files = try? FileManager.default.contentsOfDirectory(at: destination.deletingLastPathComponent(), includingPropertiesForKeys: nil),
               let marker = files.first {
                b.setAttribute(folder, "AXURL", marker as NSURL)
            }
            if key == 36 {
                b.setAttribute(app, "returns", (b.attributeValue(app, "returns") as? Int ?? 0) + 1)
                b.setChildren(panel, splitLayout ? [b.element(37)] : [name, save, cancel, browser] + extras)
                if fault == "retiring_go" || fault == "persistent_retiring_go" { b.setChildren(panel, [name, save, cancel, browser, go]) }
                if fault == "replaced_panel" { b.setAttribute(app, kAXWindowsAttribute as String, [window, b.element(20)]) }
                if fault == "other_focused_window" {
                    b.setAttribute(app, kAXWindowsAttribute as String, [window, panel, b.element(22)])
                    b.setAttribute(app, kAXMainWindowAttribute as String, b.element(22))
                }
            }
            return fault != "keyboard_refused"
        })
    }

    func driver(onPoll: @escaping @MainActor (Int) -> Void = { _ in }) -> MIDITrackExportPanel {
        let start = ContinuousClock.now
        var polls = 0
        return .init(window: window, document: "file:///fixture.logicx/", runtime: runtime,
              keyboard: keyboard, permittingAction: { true },
              now: { start.advanced(by: .milliseconds(polls * 100)) }, deadline: start.advanced(by: .seconds(25)),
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

@MainActor @Test func midiExportPanelWaitsForARetiringGoToSheetWithoutRepeatingActions() async throws {
    let temporary = try ExportTemporaryFiles.temporaryExportFile()
    defer { ExportTemporaryFiles.cleanupTemporaryExportFile(temporary) }
    let f = MIDIExportPanelFixture(destination: temporary.fileURL, fault: "retiring_go")
    try await f.driver().exportAll(to: temporary.fileURL)
    #expect(f.savePresses == 1 && f.cancelPresses == 0)
    #expect(f.builder.attributeValue(f.app, "returns") as? Int == 1)
}

@MainActor @Test(arguments: ["", "split", "marker", "cold", "icons", "outline", "where_name", "where_url", "where_fallback"]) func midiExportPanelUsesFolderThenBasenameAndSavesOnlyOnce(layout: String) async throws {
    let temporary = try ExportTemporaryFiles.temporaryExportFile()
    defer { ExportTemporaryFiles.cleanupTemporaryExportFile(temporary) }
    let f = MIDIExportPanelFixture(destination: temporary.fileURL, fault: layout)
    let driver = f.driver()
    let ui = MIDIExportUI()
    try await MIDIExportContext.$ui.withValue(ui) { try await driver.exportAll(to: temporary.fileURL) }
    #expect(ui.panel == "closed")
    #expect(f.savePresses == 1 && f.cancelPresses == 0)
    #expect(f.builder.attributeValue(f.builder.element(17), kAXValueAttribute as String) as? String == temporary.directoryURL.resolvingSymlinksInPath().path + "/")
    #expect(f.builder.attributeValue(f.builder.element(9), kAXValueAttribute as String) as? String == temporary.fileURL.lastPathComponent)
    do { try await driver.exportAll(to: temporary.fileURL); Issue.record("Repeated export was admitted") } catch { }
    #expect(f.savePresses == 1)
    #expect(f.pressed == [7, 10])
}

@MainActor @Test(arguments: ["lost_field", "preexisting", "wrong_folder", "changed_document", "replaced_panel", "keyboard_refused", "unreadable_identifier", "unreadable_role", "persistent_retiring_go", "deeper_selected", "other_focused_window", "replaced_go", "late_panel_replaced", "late_folder", "late_name", "where_prefix", "where_conflict", "where_drift"])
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
    if fault == "late_folder" || fault == "late_name" {
        let changed = try #require(f.builder.attributeValue(f.app, "late_destination_changed") as? Bool)
        #expect(changed)
    }
    if fault == "replaced_go" || fault == "lost_field" { #expect(f.builder.attributeValue(f.app, "returns") == nil) }
    if fault == "persistent_retiring_go" { #expect(f.builder.attributeValue(f.app, "returns") as? Int == 1) }
    if fault == "preexisting" || fault == "replaced_panel" { #expect(f.cancelPresses == 0) }
}

@MainActor @Test func midiExportPanelResolvesActualFileReferenceDirectoryURLs() async throws {
    let temporary = try ExportTemporaryFiles.temporaryExportFile()
    defer { ExportTemporaryFiles.cleanupTemporaryExportFile(temporary) }
    let reference = try #require((temporary.directoryURL as NSURL).fileReferenceURL())
    let fresh = try #require(NSURL(string: reference.absoluteString))
    let f = MIDIExportPanelFixture(destination: temporary.fileURL)
    f.builder.setAttribute(f.builder.element(15), kAXURLAttribute as String, fresh)
    let ancestorList = f.builder.element(19), ancestorGroup = f.builder.element(20), ancestorField = f.builder.element(21)
    f.builder.setRole(ancestorList, "AXList"); f.builder.setRole(ancestorGroup, "AXGroup"); f.builder.setRole(ancestorField, "AXTextField")
    f.builder.setChildren(f.builder.element(12), [ancestorList, f.builder.element(13)])
    f.builder.setChildren(ancestorList, [ancestorGroup]); f.builder.setChildren(ancestorGroup, [ancestorField])
    f.builder.setAttribute(ancestorList, kAXSelectedChildrenAttribute as String, [ancestorGroup])
    f.builder.setAttribute(ancestorField, kAXURLAttribute as String, URL(fileURLWithPath: "/private", isDirectory: true) as NSURL)
    try await f.driver().exportAll(to: temporary.fileURL)
    #expect(f.savePresses == 1)
}

@MainActor @Test(arguments: ["duplicate", "replace", "lost_field", "keyboard_refused"])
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
        #expect(actions == (fault == "duplicate" ? [] : fault == "replace" ? [7, 10, 35, 11] : [7, 33, 11]))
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

@MainActor @Test func midiDestinationFailureReportsTheContradictoryFolder() async throws {
    let temporary = try ExportTemporaryFiles.temporaryExportFile()
    defer { ExportTemporaryFiles.cleanupTemporaryExportFile(temporary) }
    let f = MIDIExportPanelFixture(destination: temporary.fileURL, fault: "wrong_folder")
    do {
        try await f.driver().exportAll(to: temporary.fileURL)
        Issue.record("Saved to another folder")
    } catch {
        #expect(String(describing: error).contains("selected_directory_conflict"))
        #expect(f.cancelPresses == 1 && f.savePresses == 0)
    }
}

@MainActor @Test(arguments: ["slow", "stays", "stuck", "growing", "missing", "truncated", "disk", "where_delayed", "passing_window"])
func midiSaveObservesBothArtifactAndPanel(fault: String) async throws {
    let temporary = try ExportTemporaryFiles.temporaryExportFile()
    defer { ExportTemporaryFiles.cleanupTemporaryExportFile(temporary) }
    let f = MIDIExportPanelFixture(destination: temporary.fileURL, fault: fault)
    var polls = 0
    let driver = f.driver { tick in
        polls = tick
        if tick == 125 {
            if fault == "where_delayed" { f.builder.setAttribute(f.app, "folder_ready", true) }
            if fault == "slow" || fault == "passing_window" { f.builder.setAttribute(f.app, "AXWindows", [f.window]) }
            if fault == "passing_window" { f.builder.setAttribute(f.app, "AXMainWindow", f.window) }
            if fault == "growing" { try? panelSMF.write(to: temporary.fileURL) }
        }
    }
    let ui = MIDIExportUI()
    do {
        try await MIDIExportContext.$ui.withValue(ui) { try await driver.exportAll(to: temporary.fileURL) }
        #expect(["slow", "stays", "stuck", "growing", "where_delayed", "passing_window"].contains(fault))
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
