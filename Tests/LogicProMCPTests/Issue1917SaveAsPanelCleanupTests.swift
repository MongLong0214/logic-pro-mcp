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
        /// File > Open reads off without any dialog: an export has just started.
        var exporting = false
        /// Set when any menu item is pressed or any text is written.
        var acted = false
        var goToFolderOpens = false
        /// A bounce command given at the same moment: its dialog comes up beside the panel.
        var bounceOpensToo = false
        /// A button of the panel was pressed with the bounce dialog beside it, which confirms the bounce.
        var bounceConfirmed = false
        var focusPanel = true
        /// The Go to Folder sheet opens without the keyboard focus.
        var focusStaysAway = false
        /// Files in a column of the panel's browser, and how many of them were read.
        var filesInView = 0
        private(set) var fileReads = 0
        /// How long each AX read takes, on the virtual clock (no real sleep, so load cannot change it).
        var axDelayMicros: UInt32 = 0
        /// Virtual time since the fake was made; AX reads and save_as's pauses advance it.
        private var elapsedNanos: UInt64 = 0
        func advance(_ nanos: UInt64) { lock.withLock { elapsedNanos += nanos } }
        var time: AccessibilityChannel.SaveAsTime {
            AccessibilityChannel.SaveAsTime(
                now: { [self] in .nanoseconds(Int64(lock.withLock { elapsedNanos })) },
                sleep: { [self] in advance($0) }
            )
        }
        /// Window-list reads that fail after Save is pressed, as Logic's did live while writing.
        var windowsUnreadableAfterSave = 0
        /// AX reports the panel focused, but by the time the keystroke script looks, a document
        /// window is in front (the check-to-keystroke gap).
        var frontStolenBeforeKeystroke = false
        /// Cancel presses the panel ignores before one closes it.
        var cancelIgnoredPresses = 0
        /// A project is already at the target path (the open document's own path).
        var preexisting = false
        /// The only path on disk; nil = whichever path is asked about.
        var onDisk: String?
        var keystrokesDelivered: [String] = []
        /// Off = Save closes the panel but writes nothing.
        var saveWrites = true
        var savePressAnswered = true
        let savedPath: String
        var panelKids: [AXUIElement] = []

        func setSheet(_ open: Bool) {
            b.setChildren(panel, open ? panelKids + [sheet] : panelKids)
            b.setAttribute(app, kAXFocusedUIElementAttribute as String, b.element(open && !focusStaysAway ? 31 : 21))
        }

        var app: AXUIElement { b.element(0) }
        var main: AXUIElement { b.element(10) }
        var panel: AXUIElement { b.element(20) }
        var sheet: AXUIElement { b.element(30) }
        var bounce: AXUIElement { b.element(40) }

        init(savedPath: String) {
            self.savedPath = savedPath
            let bar = b.element(1), fileItem = b.element(2), menu = b.element(3), saveAs = b.element(4)
            b.setAttribute(app, kAXMenuBarAttribute as String, bar)
            b.setChildren(bar, [fileItem])
            b.setAttribute(fileItem, kAXTitleAttribute as String, "File")
            b.setChildren(fileItem, [menu])
            let open = b.element(5)
            b.setChildren(menu, [saveAs, open])
            b.setAttribute(open, kAXRoleAttribute as String, kAXMenuItemRole as String)
            b.setAttribute(open, kAXTitleAttribute as String, "Open…")
            b.setAttribute(open, kAXIdentifierAttribute as String, "openDocument:")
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

            b.setAttribute(bounce, kAXRoleAttribute as String, kAXWindowRole as String)
            b.setAttribute(bounce, kAXSubroleAttribute as String, kAXDialogSubrole as String)
            b.setAttribute(bounce, kAXTitleAttribute as String, "Bounce “Fixture”")
            b.setChildren(bounce, [])

            let sheetField = b.element(31)
            b.setAttribute(sheet, kAXRoleAttribute as String, kAXSheetRole as String)
            let close = b.element(32)
            b.setChildren(sheet, [sheetField, close])
            b.setAttribute(close, kAXRoleAttribute as String, kAXButtonRole as String)
            b.setAttribute(close, kAXIdentifierAttribute as String, "CloseButton")
            b.setChildren(close, [])
            b.setAttribute(sheetField, kAXRoleAttribute as String, kAXTextFieldRole as String)
            b.setAttribute(sheetField, kAXFocusedAttribute as String, false)
            b.setAttribute(sheetField, kAXIdentifierAttribute as String, "PathTextField")
            b.setChildren(sheetField, [])

            setPanelOpen(false)
        }

        var panelOpen: Bool {
            let windows = b.attributeValue(app, kAXWindowsAttribute as String) as? NSArray
            return windows?.contains(panel) ?? false
        }

        func setPanelOpen(_ open: Bool) {
            b.setAttribute(app, kAXWindowsAttribute as String, ((open ? [main, panel] : [main]) + (bounceOpensToo ? [bounce] : [])) as NSArray)
            b.setAttribute(app, kAXFocusedWindowAttribute as String, open && focusPanel ? panel : main)
            if !open { setSheet(false) }
        }

        func runtime() -> AXLogicProElements.Runtime {
            if filesInView > 0 {
                let split = b.element(60), browser = b.element(61), list = b.element(62), files = (0..<filesInView).map { b.element(50_000 + $0) }
                for (element, role, kids) in [(split, kAXSplitGroupRole, [browser]), (browser, kAXBrowserRole, [list]), (list, kAXListRole, files)] {
                    b.setAttribute(element, kAXRoleAttribute as String, role as String)
                    b.setChildren(element, kids)
                }
                panelKids.append(split)
            }
            // By identity: an element's ID is its address, which has no order.
            let fileIDs = Set((0..<filesInView).map { b.elementID(b.element(50_000 + $0)) })
            return b.makeLogicRuntime(
                appElement: app,
                attributeValueHandler: { [self] element, _ in
                    if fileIDs.contains(b.elementID(element)) { lock.withLock { fileReads += 1 } }
                    if axDelayMicros > 0 { advance(UInt64(axDelayMicros) * 1_000) }
                    return nil
                },
                attributeValueResultHandler: { [self] element, attribute in
                    if attribute == kAXEnabledAttribute as String, CFEqual(element, b.element(5)) {
                        return .success((!exporting && !panelOpen) as NSNumber)
                    }
                    guard attribute == kAXWindowsAttribute as String, CFEqual(element, app) else { return nil }
                    let fail: Bool = lock.withLock {
                        guard saved, windowsUnreadableAfterSave > 0 else { return false }
                        windowsUnreadableAfterSave -= 1
                        return true
                    }
                    return fail ? .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)) : nil
                },
                setAttributeHandler: { [self] element, attribute, value in
                    lock.withLock { acted = true }
                    if attribute == kAXSelectedTextAttribute as String, CFEqual(element, b.element(21)),
                       value as? String == "/", goToFolderOpens, panelOpen { setSheet(true) }
                    return true
                },
                performActionHandler: { [self] element, action in
                    guard action == kAXPressAction as String else { return true }
                    lock.withLock { acted = true }
                    let id = b.elementID(element)
                    if bounceOpensToo, panelOpen, [22, 23].contains(where: { id == b.elementID(b.element($0)) }) {
                        lock.withLock { bounceConfirmed = true }
                    }
                    if id == b.elementID(b.element(4)) { setPanelOpen(true); return savePressAnswered }
                    if id == b.elementID(b.element(22)) {
                        lock.withLock { if saveWrites { saved = true } }
                        setPanelOpen(false)
                        return savePressAnswered
                    }
                    if id == b.elementID(b.element(32)) { setSheet(false) }
                    if id == b.elementID(b.element(23)), cancelCloses {
                        let ignore: Bool = lock.withLock {
                            guard cancelIgnoredPresses > 0 else { return false }
                            cancelIgnoredPresses -= 1
                            return true
                        }
                        if !ignore { setPanelOpen(false) }
                    }
                    return true
                },
                executeAppleScript: { [self] script in
                    lock.withLock { scripts.append(script) }
                    if script.contains("key code 36") {
                        // The script's own front-window check, as Logic would answer it.
                        guard panelOpen, focusPanel, !frontStolenBeforeKeystroke else { return .success("withheld") }
                        lock.withLock { keystrokesDelivered.append(script) }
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
    }

    private func run(
        _ fake: FakeLogic,
        path: String,
        drive: Duration,
        cleanup: Duration
    ) async throws -> (envelope: [String: Any], success: Bool, seconds: Double) {
        let time = fake.time
        let start = time.now()
        let result = await AccessibilityChannel.saveAsViaAXDialog(
            path: path,
            runtime: fake.runtime(),
            isFrontmost: { true },
            activateLogic: { true },
            sleepMicros: { _ in },
            driveBudget: drive,
            cleanupBudget: cleanup,
            time: time,
            fileExists: { [fake] path in
                fake.lock.withLock { (fake.saved || fake.preexisting) && (fake.onDisk ?? path) == path }
            },
            modificationDate: { [fake] _ in
                fake.lock.withLock { fake.saved ? Date(timeIntervalSince1970: 2_000) : Date(timeIntervalSince1970: 1_000) }
            }
        )
        let elapsed = time.now() - start
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let envelope = try #require(sharedJSONObject(result.message))
        return (envelope, result.isSuccess, seconds)
    }

    @Test("a stuck panel (Go to Folder never opens, Cancel answered late) is closed by its own Cancel within budget")
    func stuckPanelIsClosedWithinBudget() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fake.goToFolderOpens = false
        fake.savePressAnswered = false
        fake.cancelCloses = true
        fake.cancelIgnoredPresses = 1
        let (envelope, success, seconds) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(2), cleanup: .seconds(3)
        )

        #expect(!success)
        #expect(envelope["state"] as? String == "C")
        #expect(envelope["error"] as? String == "operation_timeout")
        #expect(try #require(envelope["panel_closed_confirmed"] as? Bool))
        #expect(envelope["panels_after_dismissal"] as? Int == 0)
        #expect(!fake.panelOpen)
        #expect(fake.keystrokesDelivered.isEmpty)
        #expect(seconds < 2 + 3 + 1)
        let steps = try #require(envelope["step_timings"] as? [[String: Any]])
        #expect(steps.contains { $0["step"] as? String == "menu_pressed" })
        #expect(steps.contains { $0["step"] as? String == "panels_confirmed" })
    }

    @Test("slow AX calls cannot stretch the operation past its budget, and the panel still closes")
    func slowAXHoldsTheBudget() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fake.axDelayMicros = 30_000
        fake.cancelCloses = true
        let (envelope, success, seconds) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(3), cleanup: .seconds(3)
        )

        #expect(!success)
        #expect(envelope["state"] as? String == "C")
        #expect(try #require(envelope["panel_closed_confirmed"] as? Bool))
        #expect(!fake.panelOpen)
        // Drive budget + cleanup budget + the unbudgeted confirming reads.
        #expect(seconds < 3 + 3 + 0.3)
    }

    @Test func expiredRequestStillClosesItsMenuAndSavePanel() async {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fake.cancelCloses = true
        fake.setPanelOpen(true)
        fake.setSheet(true)
        let b = fake.b
        nonisolated(unsafe) let item = b.element(80), menu = b.element(81)
        b.setAttribute(item, kAXSelectedAttribute, true)
        b.setChildren(item, [menu])
        b.setAttribute(menu, kAXRoleAttribute, kAXMenuRole)
        let runtime = b.makeLogicRuntime(appElement: fake.app, setAttributeHandler: nil, performActionHandler: { node, action in
            guard CFEqual(node, menu), action == kAXCancelAction as String else { return false }
            b.setAttribute(item, kAXSelectedAttribute, false)
            b.setChildren(item, [])
            return true
        })
        await OperationTraceContext.$current.withValue(OperationTraceContext(deadline: .now)) {
            #expect(!AXHelpers.walkStopped)
            let closed = await AccessibilityChannel.closeMenu(of: item, runtime: runtime)
            #expect(closed && AXHelpers.getChildren(item, runtime: runtime.ax).isEmpty)
            let dismissal = await AccessibilityChannel.closeSavePanels(runtime: fake.runtime(),
                clock: .init(phase: "cleanup", budget: .seconds(4)))
            #expect(dismissal.confirmedGone && !fake.panelOpen)
            #expect(!AXHelpers.walkStopped)
            #expect(AXHelpers.requestDeadlineReached)
        }
    }

    @Test("the panel's own Cancel closes it without focus")
    func cancelAloneClosesThePanel() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fake.cancelCloses = true
        fake.focusPanel = false
        let (envelope, _, _) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(1), cleanup: .seconds(3)
        )
        #expect(try #require(envelope["panel_closed_confirmed"] as? Bool))
        #expect(!fake.panelOpen)
    }

    @Test("a completed save reads the path back from Logic and returns State A", arguments: [true, false])
    func completedSaveReadsBackThePath(answered: Bool) async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fake.savePressAnswered = answered
        fake.goToFolderOpens = true
        let (envelope, success, _) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(20), cleanup: .seconds(3)
        )

        #expect(success)
        #expect(envelope["state"] as? String == "A")
        #expect(envelope["document_path_readback"] as? String == "/tmp/lpm-1917/out.logicx")
        #expect(try #require(envelope["panel_closed_confirmed"] as? Bool))
    }

    @Test("a completed save sends one key, Return")
    func onlyReturnIsSent() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fake.goToFolderOpens = true
        _ = try await run(fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(20), cleanup: .seconds(3))
        #expect(fake.keystrokesDelivered.count == 1)
        #expect(fake.keystrokesDelivered.allSatisfy { $0.contains("key code 36") && $0.contains("\"Save\"") })
        // System Events needs 11 s for the focus beside 2000 files; the server reads it itself.
        #expect(fake.keystrokesDelivered.allSatisfy { !$0.contains("AXFocusedUIElement") })
        #expect(!fake.scripts.contains { $0.contains("keystroke") || $0.contains("key code 53") })
    }

    @Test("no Return goes out while the folder sheet's field has not the focus")
    func returnNeedsTheFocus() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        (fake.goToFolderOpens, fake.focusStaysAway, fake.cancelCloses) = (true, true, true)
        let (envelope, success, _) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(20), cleanup: .seconds(3))
        #expect(!success)
        #expect(fake.keystrokesDelivered.isEmpty)
        let hint = try #require(envelope["hint"] as? String)
        #expect(hint.contains("did not have the focus"))
        #expect(!fake.saved)
    }

    @Test("a large folder in the panel is not read file by file")
    func largeFolderInView() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        (fake.goToFolderOpens, fake.filesInView) = (true, 2_000)
        let (envelope, _, _) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(20), cleanup: .seconds(3))
        #expect(envelope["state"] as? String == "A")
        #expect(fake.fileReads == 0)
    }

    @Test("an export that started after the request is refused with nothing pressed or typed")
    func bounceBeforeTheMenuPress() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fake.exporting = true
        let (envelope, success, _) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(20), cleanup: .seconds(3)
        )
        #expect(!success)
        #expect(envelope["state"] as? String == "C")
        #expect(!(try #require(envelope["write_attempted"] as? Bool)))
        #expect(try #require(envelope["hint"] as? String).contains("bounce"))
        #expect(!fake.acted && fake.scripts.isEmpty && !fake.panelOpen)
    }

    @Test("project.open asks for a running bounce right before it opens anything")
    func projectOpenDuringABounce() async throws {
        let channel = AppleScriptChannel(runtime: .init(
            isLogicProRunning: { true },
            openFile: { _ in Issue.record("must not open during a bounce"); return true },
            runScript: { _ in Issue.record("must not run a script during a bounce"); return .success("") },
            executeTransportAction: { _ in .success("") },
            busy: { .init(error: .unsupportedState, hint: "Logic is working (\"Bouncing\").") }
        ))
        let result = await channel.execute(operation: "project.open", params: ["path": "/tmp/lpm-1917/a.logicx"])
        #expect(!result.isSuccess)
        let envelope = try #require(sharedJSONObject(result.message))
        #expect(!(try #require(envelope["open_request_attempted"] as? Bool)))
        #expect(try #require(envelope["hint"] as? String).contains("Bouncing"))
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

    @Test("a calls-are-slow Logic (0.4 s per AX read) still ends inside drive + cleanup")
    func verySlowReadsStayInsideTheTotal() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fake.axDelayMicros = 400_000
        let (_, success, seconds) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(2), cleanup: .seconds(4)
        )
        #expect(!success)
        #expect(seconds < 2 + 4 + 0.3)
    }

    @Test("Return is withheld when the panel is not in front, and the panel is closed")
    func returnIsGuarded() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fake.goToFolderOpens = true
        fake.frontStolenBeforeKeystroke = true
        fake.cancelCloses = true
        let (envelope, success, _) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(5), cleanup: .seconds(3)
        )
        #expect(!success)
        #expect(envelope["error"] as? String == "ax_write_failed")
        #expect(!fake.saved)
        #expect(fake.keystrokesDelivered.isEmpty)
        #expect(!fake.panelOpen)
    }

    @Test("a bounce dialog that comes up beside the panel: nothing is pressed, both stay open and are named")
    func bounceBesideThePanel() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fake.goToFolderOpens = true
        fake.cancelCloses = true
        fake.bounceOpensToo = true
        let (envelope, success, _) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(5), cleanup: .seconds(3)
        )
        #expect(!success)
        #expect(envelope["error"] as? String == "unsupported_state")
        let attempted = try #require(envelope["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(!fake.saved)
        #expect(fake.keystrokesDelivered.isEmpty)
        #expect(!fake.bounceConfirmed)
        #expect(fake.panelOpen)
        #expect(envelope["cancel_presses"] as? Int == 0)
        let closed = try #require(envelope["panel_closed_confirmed"] as? Bool)
        #expect(!closed)
        let hint = try #require(envelope["hint"] as? String)
        #expect(hint.contains("\"Save\"") && hint.contains("Bounce “Fixture”"))
        #expect(hint.contains("cancel the other dialog first"))
    }

    @Test("without focus on the panel, its Cancel is pressed every round until it closes")
    func cancelIsRetriedEveryRound() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fake.focusPanel = false
        fake.cancelCloses = true
        fake.cancelIgnoredPresses = 2
        let (envelope, _, _) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(1), cleanup: .seconds(4)
        )
        #expect(try #require(envelope["panel_closed_confirmed"] as? Bool))
        #expect((envelope["cancel_presses"] as? Int ?? 0) >= 3)
        #expect(!fake.panelOpen)
    }

    @Test("a project already at the path counts as saved only once it is newer")
    func preexistingProjectMustBeRewritten() async throws {
        let stale = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        stale.preexisting = true
        stale.goToFolderOpens = true
        // Save is pressed but writes nothing: the file stays as it was, and existence alone must
        // not pass for a save.
        stale.saveWrites = false
        let (staleEnvelope, staleSuccess, _) = try await run(
            stale, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(20), cleanup: .seconds(3)
        )
        #expect(!staleSuccess)
        let safeToRetry = try #require(staleEnvelope["safe_to_retry"] as? Bool)
        #expect(!safeToRetry)
        #expect(staleEnvelope["error"] as? String == "ax_write_failed")

        let fresh = FakeLogic(savedPath: "/tmp/lpm-1917/out.logicx")
        fresh.preexisting = true
        fresh.goToFolderOpens = true
        let (freshEnvelope, freshSuccess, _) = try await run(
            fresh, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(20), cleanup: .seconds(3)
        )
        #expect(freshSuccess)
        #expect(freshEnvelope["state"] as? String == "A")
    }

    @Test("a project Logic saved into a folder of its own is found there", arguments: [true, false])
    func projectSavedIntoItsOwnFolder(preexisting: Bool) async throws {
        let inFolder = "/tmp/lpm-1917/out/out.logicx"
        let fake = FakeLogic(savedPath: inFolder)
        fake.onDisk = inFolder
        fake.preexisting = preexisting
        fake.goToFolderOpens = true
        let (envelope, success, _) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(20), cleanup: .seconds(3)
        )
        #expect(success)
        #expect(envelope["state"] as? String == "A")
        #expect(envelope["requested"] as? String == "/tmp/lpm-1917/out.logicx")
        #expect(envelope["observed"] as? String == inFolder)
        #expect(envelope["document_path_readback"] as? String == inFolder)
        #expect(envelope["via"] as? String == "save-dialog-in-folder")
    }

    @Test("an older project in a folder of that name does not pass for the save")
    func olderProjectInTheFolderIsNotTheSave() async throws {
        let inFolder = "/tmp/lpm-1917/out/out.logicx"
        let fake = FakeLogic(savedPath: inFolder)
        fake.onDisk = inFolder
        fake.preexisting = true
        fake.saveWrites = false
        fake.goToFolderOpens = true
        let (envelope, success, _) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(20), cleanup: .seconds(3)
        )
        #expect(!success)
        #expect(envelope["error"] as? String == "ax_write_failed")
        let safeToRetry = try #require(envelope["safe_to_retry"] as? Bool)
        #expect(!safeToRetry)
    }

    @Test("a project in the folder that is not Logic's front document is not confirmed")
    func projectInTheFolderMustBeTheFrontDocument() async throws {
        let fake = FakeLogic(savedPath: "/tmp/lpm-1917/other.logicx")
        fake.onDisk = "/tmp/lpm-1917/out/out.logicx"
        fake.goToFolderOpens = true
        let (envelope, success, _) = try await run(
            fake, path: "/tmp/lpm-1917/out.logicx", drive: .seconds(20), cleanup: .seconds(3)
        )
        #expect(!success)
        #expect(envelope["error"] as? String == "readback_mismatch")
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
