import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #1917: `save_as` timed out at the server's 303 s deadline and left Logic's Save panel up, and
/// recovering needed an Escape nothing in the product sent. These drive the whole operation against
/// a fake Logic whose panel gets stuck, whose AX answers slowly, or which completes normally.
@Suite(.serialized)
struct Issue1917SaveAsPanelCleanupTests {
    /// A fake Logic: a menu bar with File > Save As…, a document window, and a Save panel that the
    /// menu press opens.
    final class FakeLogic: @unchecked Sendable {
        let b = FakeAXRuntimeBuilder()
        let lock = NSLock()
        var scripts: [String] = []
        var saved = false
        /// What the panel does with each input. Off = the panel ignores it (the stuck panel).
        var cancelCloses = false
        var escapeCloses = true
        var goToFolderOpens = false
        var focusPanel = true
        var axDelayMicros: UInt32 = 0
        /// Window-list reads that fail after Save is pressed, as Logic's did live while writing.
        var windowsUnreadableAfterSave = 0
        let savedPath: String
        var panelKids: [AXUIElement] = []

        func setSheet(_ open: Bool) {
            b.setChildren(panel, open ? panelKids + [sheet] : panelKids)
        }

        var app: AXUIElement { b.element(0) }
        var main: AXUIElement { b.element(10) }
        var panel: AXUIElement { b.element(20) }
        var sheet: AXUIElement { b.element(30) }

        init(savedPath: String) {
            self.savedPath = savedPath
            let bar = b.element(1), fileItem = b.element(2), menu = b.element(3), saveAs = b.element(4)
            b.setAttribute(app, kAXMenuBarAttribute as String, bar)
            b.setChildren(bar, [fileItem])
            b.setAttribute(fileItem, kAXTitleAttribute as String, "File")
            b.setChildren(fileItem, [menu])
            b.setChildren(menu, [saveAs])
            b.setAttribute(saveAs, kAXTitleAttribute as String, "Save As…")
            b.setAttribute(saveAs, kAXEnabledAttribute as String, true)

            b.setAttribute(main, kAXRoleAttribute as String, kAXWindowRole as String)
            b.setAttribute(main, kAXSubroleAttribute as String, kAXStandardWindowSubrole as String)
            b.setAttribute(main, kAXTitleAttribute as String, "Fixture - Tracks")
            b.setChildren(main, [])

            let field = b.element(21), save = b.element(22), cancel = b.element(23)
            let package = b.element(24), folder = b.element(25)
            b.setAttribute(panel, kAXRoleAttribute as String, kAXWindowRole as String)
            b.setAttribute(panel, kAXSubroleAttribute as String, kAXDialogSubrole as String)
            b.setAttribute(panel, kAXTitleAttribute as String, "Save")
            panelKids = [field, save, cancel, package, folder]
            b.setChildren(panel, panelKids)
            b.setAttribute(field, kAXRoleAttribute as String, kAXTextFieldRole as String)
            b.setAttribute(field, kAXFocusedAttribute as String, true)
            b.setAttribute(field, kAXValueAttribute as String, "Untitled")
            for (button, title) in [(save, "Save"), (cancel, "Cancel")] {
                b.setAttribute(button, kAXRoleAttribute as String, kAXButtonRole as String)
                b.setAttribute(button, kAXTitleAttribute as String, title)
                b.setAttribute(button, kAXEnabledAttribute as String, true)
            }
            for (radio, title) in [(package, "Package"), (folder, "Folder")] {
                b.setAttribute(radio, kAXRoleAttribute as String, kAXRadioButtonRole as String)
                b.setAttribute(radio, kAXTitleAttribute as String, title)
            }
            for leaf in [field, save, cancel, package, folder] { b.setChildren(leaf, []) }

            let sheetField = b.element(31)
            b.setAttribute(sheet, kAXRoleAttribute as String, kAXSheetRole as String)
            b.setChildren(sheet, [sheetField])
            b.setAttribute(sheetField, kAXRoleAttribute as String, kAXTextFieldRole as String)
            b.setAttribute(sheetField, kAXFocusedAttribute as String, false)
            b.setChildren(sheetField, [])

            setPanelOpen(false)
        }

        var panelOpen: Bool {
            let windows = b.attributeValue(app, kAXWindowsAttribute as String) as? NSArray
            return (windows?.count ?? 0) > 1
        }

        func setPanelOpen(_ open: Bool) {
            b.setAttribute(app, kAXWindowsAttribute as String, (open ? [main, panel] : [main]) as NSArray)
            b.setAttribute(app, kAXFocusedWindowAttribute as String, open && focusPanel ? panel : main)
            if !open { setSheet(false) }
        }

        func runtime() -> AXLogicProElements.Runtime {
            b.makeLogicRuntime(
                appElement: app,
                attributeValueHandler: { [self] _, _ in
                    if axDelayMicros > 0 { usleep(axDelayMicros) }
                    return nil
                },
                attributeValueResultHandler: { [self] element, attribute in
                    guard attribute == kAXWindowsAttribute as String, CFEqual(element, app) else { return nil }
                    let fail: Bool = lock.withLock {
                        guard saved, windowsUnreadableAfterSave > 0 else { return false }
                        windowsUnreadableAfterSave -= 1
                        return true
                    }
                    return fail ? .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)) : nil
                },
                setAttributeHandler: { _, _, _ in true },
                performActionHandler: { [self] element, action in
                    guard action == kAXPressAction as String else { return true }
                    let id = b.elementID(element)
                    if id == b.elementID(b.element(4)) { setPanelOpen(true) }
                    if id == b.elementID(b.element(22)) { lock.withLock { saved = true }; setPanelOpen(false) }
                    if id == b.elementID(b.element(23)), cancelCloses { setPanelOpen(false) }
                    return true
                },
                executeAppleScript: { [self] script in
                    lock.withLock { scripts.append(script) }
                    if script.contains("key code 53"), escapeCloses { setPanelOpen(false) }
                    if script.contains("keystroke \"/\""), goToFolderOpens, panelOpen {
                        setSheet(true)
                    }
                    if script.contains("key code 36") {
                        setSheet(false)
                    }
                    if script.contains("path of front document") {
                        return .success(saved ? savedPath : "")
                    }
                    return .success("sent")
                }
            )
        }

        var escapesSent: Int { lock.withLock { scripts.filter { $0.contains("key code 53") }.count } }
    }

    private func run(
        _ fake: FakeLogic,
        path: String,
        drive: Duration,
        cleanup: Duration
    ) async throws -> (envelope: [String: Any], success: Bool, seconds: Double) {
        let start = ContinuousClock.now
        let result = await AccessibilityChannel.saveAsViaAXDialog(
            path: path,
            runtime: fake.runtime(),
            isFrontmost: { true },
            activateLogic: { true },
            sleepMicros: { _ in },
            driveBudget: drive,
            cleanupBudget: cleanup,
            fileExists: { [fake] _ in fake.lock.withLock { fake.saved } }
        )
        let elapsed = ContinuousClock.now - start
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let envelope = try #require(sharedJSONObject(result.message))
        return (envelope, result.isSuccess, seconds)
    }

    @Test("a stuck panel (Go to Folder never opens, Cancel unreachable) is closed by Escape within budget")
    func stuckPanelIsClosedWithinBudget() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fake.goToFolderOpens = false
        fake.cancelCloses = false
        let (envelope, success, seconds) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(2), cleanup: .seconds(3)
        )

        #expect(!success)
        #expect(envelope["state"] as? String == "C")
        #expect(envelope["error"] as? String == "operation_timeout")
        #expect(try #require(envelope["panel_closed_confirmed"] as? Bool))
        #expect(envelope["panels_after_dismissal"] as? Int == 0)
        #expect(!fake.panelOpen)
        #expect(fake.escapesSent >= 1)
        #expect(seconds < 2 + 3 + 1)
        let steps = try #require(envelope["step_timings"] as? [[String: Any]])
        #expect(steps.contains { $0["step"] as? String == "menu_pressed" })
        #expect(steps.contains { $0["step"] as? String == "panels_confirmed" })
    }

    @Test("slow AX calls cannot stretch the operation past its budget, and the panel still closes")
    func slowAXHoldsTheBudget() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fake.axDelayMicros = 30_000
        let (envelope, success, seconds) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(1), cleanup: .seconds(3)
        )

        #expect(!success)
        #expect(envelope["state"] as? String == "C")
        #expect(try #require(envelope["panel_closed_confirmed"] as? Bool))
        #expect(!fake.panelOpen)
        // Drive budget + cleanup budget + the unbudgeted confirming reads.
        #expect(seconds < 1 + 3 + 2)
    }

    @Test("Escape is never sent while a document window, not the panel, has focus")
    func escapeIsWithheldFromDocumentWindows() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fake.focusPanel = false
        fake.cancelCloses = false
        let (envelope, success, _) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(1), cleanup: .seconds(2)
        )

        #expect(!success)
        #expect(fake.escapesSent == 0)
        #expect(try #require(envelope["escape_withheld"] as? Bool))
        // Reported as still up, never claimed closed.
        #expect(envelope["panels_after_dismissal"] as? Int == 1)
        #expect(!(try #require(envelope["panel_closed_confirmed"] as? Bool)))
    }

    @Test("the panel's own Cancel closes it when Escape is withheld")
    func cancelAloneClosesThePanel() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fake.cancelCloses = true
        fake.escapeCloses = false
        // With focus elsewhere Escape is withheld, so only the panel's own Cancel can close it.
        fake.focusPanel = false
        let (envelope, _, _) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(1), cleanup: .seconds(3)
        )
        #expect(try #require(envelope["panel_closed_confirmed"] as? Bool))
        #expect(fake.escapesSent == 0)
        #expect(!fake.panelOpen)
    }

    @Test("a completed save reads the path back from Logic and returns State A")
    func completedSaveReadsBackThePath() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fake.goToFolderOpens = true
        let (envelope, success, _) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(20), cleanup: .seconds(3)
        )

        #expect(success)
        #expect(envelope["state"] as? String == "A")
        #expect(envelope["document_path_readback"] as? String == "/tmp/lpm-1917/out.logicx")
        #expect(try #require(envelope["panel_closed_confirmed"] as? Bool))
        #expect(fake.escapesSent == 0)
    }

    @Test("a window list that is unreadable right after Save is read again, not reported as a stuck panel")
    func unreadableWindowListAfterSaveIsRetried() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fake.goToFolderOpens = true
        fake.windowsUnreadableAfterSave = 3
        let (envelope, success, _) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(20), cleanup: .seconds(5)
        )
        #expect(success)
        #expect(envelope["state"] as? String == "A")
        #expect(envelope["panels_after_dismissal"] as? Int == 0)
    }

    @Test("project.open names a leftover modal panel instead of reporting 0 documents")
    func projectOpenNamesTheLeftoverPanel() async throws {
        let channel = AppleScriptChannel(runtime: .init(
            isLogicProRunning: { true },
            openFile: { _ in Issue.record("must not open while a panel is up"); return true },
            runScript: { _ in .success("") },
            executeTransportAction: { _ in .success("") },
            leftoverModal: { ("Save", "AXDialog") }
        ))
        let result = await channel.execute(operation: "project.open", params: ["path": "/tmp/lpm-1917/a.logicx"])
        #expect(!result.isSuccess)
        let envelope = try #require(sharedJSONObject(result.message))
        #expect(envelope["leftover_modal_name"] as? String == "Save")
        #expect(envelope["leftover_modal_kind"] as? String == "AXDialog")
        #expect(!(try #require(envelope["open_request_attempted"] as? Bool)))
    }
}
