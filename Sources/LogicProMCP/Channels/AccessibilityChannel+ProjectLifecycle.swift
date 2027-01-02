import AppKit
import ApplicationServices
import Foundation

/// `project.save`, `project.close` and `project.quit`: one command each, sent to the document that has
/// the wanted path, whichever project is in front.
///
/// Measured on Logic 13.0 (2026-12-23) with two open projects of the same file name: each project
/// window's `AXDocument` is that project's own path and the string Logic compares `path` with, and
/// `AXEdited` of the window's close button equals Logic's own `modified`. A command that Logic answers
/// too late has still been carried out.
///
/// A new project has a path at once, but Logic deletes that file when the project closes, whether it was
/// saved there or not and also with `saving yes`. Only Save As gives it a file that stays.
extension AccessibilityChannel {
    struct ProjectCommandEnvironment: Sendable {
        var modificationDate: @Sendable (String) -> Date? = {
            (try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate]) as? Date
        }
        /// Whether Logic would delete the project's file on closing.
        var isProvisional: @Sendable (String, pid_t?) -> Bool = {
            ProjectCommandEnvironment.readIsProvisional($0, logicLaunched: $1.flatMap { NSRunningApplication(processIdentifier: $0)?.launchDate })
        }
        var terminate: @Sendable (pid_t) -> Bool = {
            NSRunningApplication(processIdentifier: $0)?.terminate() ?? false
        }
        var pause: @Sendable () async -> Void = { try? await Task.sleep(nanoseconds: 100_000_000) }
        /// Result reads after a command, one `pause` apart.
        var resultReads = 300

        /// Logic publishes no such state, so it is read from the file. Measured on 13.0: a new project has no
        /// `HasProjectFolder` until Save As writes it. Projects of older versions lack it too, and those stay
        /// on disk, so the file must also have been made since this Logic started.
        static func readIsProvisional(_ path: String, logicLaunched: Date?) -> Bool {
            let file = URL(fileURLWithPath: path).appendingPathComponent("Resources/ProjectInformation.plist")
            guard let data = try? Data(contentsOf: file),
                  let information = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { return false }
            guard information["HasProjectFolder"] == nil else { return false }
            let created = (try? FileManager.default.attributesOfItem(atPath: path)[.creationDate]) as? Date
            guard let created, let logicLaunched else { return true }
            return created >= logicLaunched
        }
    }

    struct OpenProject {
        let path: String
        /// Nil when no window of the project publishes its edited mark.
        var unsaved: Bool?
    }

    struct OpenProjects {
        var projects: [OpenProject] = []
        /// The path of the main window's project.
        var front: String?
        var dialogs: [AXUIElement] = []

        func project(_ path: String) -> OpenProject? {
            projects.first { AppleScriptChannel.projectPathsMatch($0.path, path) }
        }
    }

    static func unsavedChanges(in window: AXUIElement, runtime: AXLogicProElements.Runtime) -> Bool? {
        guard let close: AXUIElement = AXHelpers.getAttribute(
            window, kAXCloseButtonAttribute as String, runtime: runtime.ax
        ) else { return nil }
        return AXHelpers.getAttribute(close, kAXEditedAttribute as String, runtime: runtime.ax)
    }

    /// Every open project from one pass over Logic's windows, or nil when any window did not read.
    static func readOpenProjects(runtime: AXLogicProElements.Runtime) -> OpenProjects? {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else { return nil }
        let windows: [AXUIElement]
        switch AXHelpers.getAXUIElementArrayRead(app, kAXWindowsAttribute as String, runtime: runtime.ax) {
        case .success(.elements(let read)): windows = read
        case .success(.absent): windows = []
        case .success(.malformed), .failure: return nil
        }
        var found = OpenProjects()
        for window in windows {
            guard case .success(let document) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime) else {
                return nil
            }
            guard let document else {
                // A window that does not say what it is may be the dialog of a bounce that starts or ends.
                guard case .success(let role?) = AXHelpers.getAttributeResult(
                    window, kAXRoleAttribute as String, runtime: runtime.ax
                ) as Result<String?, AXHelpers.AXStatusError> else { return nil }
                // Logic lists an open help tag among its windows; it has a role of its own and no subrole.
                guard role == kAXWindowRole as String else { continue }
                guard case .success(.some) = AXHelpers.getAttributeResult(
                    window, kAXSubroleAttribute as String, runtime: runtime.ax
                ) as Result<String?, AXHelpers.AXStatusError> else { return nil }
                // An open plug-in window has the subrole of a dialog too, and is none.
                if AXLogicProElements.isBlockingDialogWindow(window, runtime: runtime.ax) { found.dialogs.append(window) }
                continue
            }
            guard let path = projectPath(document) else { return nil }
            let unsaved = unsavedChanges(in: window, runtime: runtime)
            if let known = found.projects.firstIndex(where: { AppleScriptChannel.projectPathsMatch($0.path, path) }) {
                if unsaved == true || found.projects[known].unsaved == nil { found.projects[known].unsaved = unsaved }
            } else {
                found.projects.append(OpenProject(path: path, unsaved: unsaved))
            }
        }
        if let main: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute as String, runtime: runtime.ax) {
            found.front = projectPath(of: main, runtime: runtime)
        }
        return found
    }

    /// The path of the project in front: the main window's, or the only open one. Nil when that is not known.
    static func frontProjectPath(runtime: AXLogicProElements.Runtime) -> String? {
        guard let open = readOpenProjects(runtime: runtime) else { return nil }
        return open.front ?? (open.projects.count == 1 ? open.projects[0].path : nil)
    }

    /// Whether File > Open is on. Logic switches it off while it bounces or exports, also before its dialog shows.
    static func openIsOn(runtime: AXLogicProElements.Runtime) -> Bool? {
        isOn(AXLogicProElements.menuItem(
            identifier: "openDocument:", inMenuBar: AXLocalePolicy.fileMenuBar, runtime: runtime), runtime: runtime)
    }

    /// Nil when the menu item is not there or does not read.
    private static func isOn(_ item: AXUIElement?, runtime: AXLogicProElements.Runtime) -> Bool? {
        guard let item, case .success(let read) = AXHelpers.getAttributeResult(
            item, kAXEnabledAttribute as String, runtime: runtime.ax
        ) as Result<Bool?, AXHelpers.AXStatusError> else { return nil }
        return read
    }

    struct LogicBusy: Sendable {
        let error: HonestContract.FailureError
        /// What runs, and what to do about it.
        let hint: String
    }

    /// Why no command may go to Logic now; nil means go. Closing a document while a command of Logic is still
    /// running on it, such as a bounce or its panel, crashes Logic 13.0 and takes the unsaved changes of every
    /// open project with it. So this is asked right before each command. What cannot be read counts as running.
    /// Nothing is cancelled here.
    ///
    /// The dialog alone does not tell: measured, a stem export ran 3.5 s before its dialog appeared. Logic
    /// switches File > Open off for that time, and leaves it on in the background, while playing and
    /// in an empty project. File > Bounce comes back 0.7 s after the dialog has gone, so that is waited
    /// for; it stays off in an empty project and therefore refuses nothing by itself.
    static func logicBusy(runtime: AXLogicProElements.Runtime, pause: @Sendable () async -> Void) async -> LogicBusy? {
        var openIsOn: Bool?
        for _ in 0..<20 where !Task.isCancelled {
            let census = AXLogicProElements.dialogCensus(runtime: runtime)
            guard !census.reason.isBlocked else {
                return LogicBusy(error: census.reason.namesAnActualDialog ? .unsupportedState : .readbackUnavailable,
                    hint: census.info?.whatToDo ?? "Whether Logic has a dialog open could not be read (\(census.reason.rawValue)).")
            }
            let open = readOpenProjects(runtime: runtime)
            openIsOn = open == nil ? nil : AccessibilityChannel.openIsOn(runtime: runtime)
            let bounceIsOn = isOn(AXLogicProElements.menuItem(
                labelPath: [AXLocalePolicy.fileMenuBar, AXLocalePolicy.bounceMenuItem, AXLocalePolicy.projectOrSectionMenuItem],
                runtime: runtime), runtime: runtime)
            if openIsOn == true, bounceIsOn == true || open?.projects.isEmpty == true { return nil }
            await pause()
        }
        switch openIsOn {
        case true?: return nil
        case false?: return LogicBusy(error: .unsupportedState, hint: "Logic is busy with a bounce, an export or a dialog: "
            + "it has switched File > Open off. Wait until it has finished, or cancel it in Logic.")
        case nil: return LogicBusy(error: .readbackUnavailable, hint: "Whether Logic is bouncing or has a dialog open could not be read.")
        }
    }

    static func projectPath(of window: AXUIElement, runtime: AXLogicProElements.Runtime) -> String? {
        guard case .success(let document?) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime) else { return nil }
        return projectPath(document)
    }

    private static func projectPath(_ document: String) -> String? {
        guard let url = URL(string: document), url.isFileURL, url.path.hasPrefix("/") else { return nil }
        return url.path
    }

    static func saveProject(
        path: String?, runtime: AXLogicProElements.Runtime, environment: ProjectCommandEnvironment = .init()
    ) async -> ChannelResult {
        let command = ProjectCommand(operation: "project.save", path: path, runtime: runtime, environment: environment)
        return await command.save()
    }

    static func closeProject(
        path: String?, saving: Bool?, runtime: AXLogicProElements.Runtime, environment: ProjectCommandEnvironment = .init()
    ) async -> ChannelResult {
        let command = ProjectCommand(operation: "project.close", path: path, runtime: runtime, environment: environment)
        return await command.close(saving: saving)
    }

    /// Quits only when no open project has unsaved changes, or after closing each one as `saving` says.
    /// Logic itself asks about a project that opens or changes after the last read; it is not discarded.
    static func quitLogic(
        saving: Bool?, runtime: AXLogicProElements.Runtime, environment: ProjectCommandEnvironment = .init()
    ) async -> ChannelResult {
        var quit = ProjectCommand(operation: "project.quit", path: nil, runtime: runtime, environment: environment)
        guard let pid = runtime.logicProPID(), let first = await quit.settledProjects() else {
            return quit.refuse(.readbackUnavailable, "Logic's open projects could not be read.", nil)
        }
        let undecided = first.projects.filter { $0.unsaved != false || environment.isProvisional($0.path, pid) }
        if saving != false, let project = undecided.first(where: { environment.isProvisional($0.path, pid) }) {
            return quit.refuse(.unsupportedState, "\(project.path) " + ProjectCommand.provisionalHint, first)
        }
        for project in undecided {
            guard let saving else {
                return quit.refuse(.unsupportedState, "Open projects have unsaved changes, or their state could not be read. "
                    + "Pass saving yes or no, which applies to all of them, or save and close them first.", first)
            }
            let command = ProjectCommand(
                operation: "project.quit", path: project.path, runtime: runtime, environment: environment, closed: quit.closed
            )
            let result = await command.close(saving: saving)
            guard result.isSuccess, result.message.contains("\"verified\":true") else { return result }
            quit.closed.append(project.path)
        }
        guard let open = readOpenProjects(runtime: runtime) else {
            return quit.refuse(.readbackUnavailable, "Logic's open projects could not be read.", nil)
        }
        guard open.projects.allSatisfy({ $0.unsaved == false && !environment.isProvisional($0.path, pid) }) else {
            return quit.refuse(.unsupportedState, "Logic has unsaved changes; it was not asked to quit.", open)
        }
        guard !Task.isCancelled else { return quit.refuse(.cancelled, "The request was cancelled.", open) }
        if let busy = await quit.refuseWhileBusy(open) { return busy }
        let accepted = environment.terminate(pid)
        // During teardown process discovery can switch to a window owner.
        // Never target the other PID. Wait for stable absence or a persistent
        // replacement, and never repeat the terminate request.
        var absent = false
        var otherReads = 0
        for _ in 0..<environment.resultReads where !Task.isCancelled {
            if let current = runtime.logicProPID() {
                absent = false
                otherReads = current == pid ? 0 : otherReads + 1
                if otherReads >= 10 {
                    return quit.unknown("Another Logic PID is still visible after the quit request.")
                }
            } else if absent {
                return .success(HonestContract.encodeStateA(extras: quit.sent(["process_gone": true, "saving": saving as Any? ?? NSNull()])))
            } else {
                absent = true
                otherReads = 0
            }
            await environment.pause()
        }
        return quit.unknown("Logic was asked to quit (accepted: \(accepted)), but its exit was not confirmed.", readOpenProjects(runtime: runtime))
    }

    /// One command on one project, sent at most once.
    private struct ProjectCommand {
        let operation: String
        let path: String?
        let runtime: AXLogicProElements.Runtime
        let environment: ProjectCommandEnvironment
        /// Projects an earlier step of the same quit has already closed.
        var closed: [String] = []

        func save() async -> ChannelResult {
            let project: OpenProject, open: OpenProjects
            switch await target() {
            case .refused(let result): return result
            case .ready(let named, let all): (project, open) = (named, all)
            }
            guard !environment.isProvisional(project.path, runtime.logicProPID()) else {
                return refuse(.unsupportedState, "This project " + Self.provisionalHint, open)
            }
            let before = environment.modificationDate(project.path)
            if let refused = await send("save \(Self.document(project.path))", open) { return refused }
            var last: OpenProjects?
            for _ in 0..<environment.resultReads where !Task.isCancelled {
                last = readOpenProjects(runtime: runtime)
                if last?.project(project.path)?.unsaved == false,
                   let after = environment.modificationDate(project.path), after > before ?? .distantPast {
                    return .success(HonestContract.encodeStateA(extras: sent([
                        "document_path": project.path, "verify_source": "file_mtime",
                        "observed_mtime": ISO8601DateFormatter.cacheFormatter.string(from: after), "unsaved_changes": false,
                    ])))
                }
                await environment.pause()
            }
            return unknown("Save was sent once, but a new file and a cleared edited mark were not both read.", last)
        }

        func close(saving: Bool?) async -> ChannelResult {
            let project: OpenProject, open: OpenProjects
            switch await target() {
            case .refused(let result): return result
            case .ready(let named, let all): (project, open) = (named, all)
            }
            guard let unsaved = project.unsaved else {
                return refuse(.readbackUnavailable, "Whether the project has unsaved changes could not be read.", open)
            }
            guard !unsaved || saving != nil else {
                return refuse(.unsupportedState, "The project has unsaved changes. Pass saving yes or no.", open)
            }
            guard saving == false || !environment.isProvisional(project.path, runtime.logicProPID()) else {
                return refuse(.unsupportedState, "This project " + Self.provisionalHint, open)
            }
            let before = environment.modificationDate(project.path)
            // Without `saving`, Logic itself decides: an unchanged project closes, and one that changed after
            // the read above stays open behind Logic's own save prompt.
            let choice = saving.map { $0 ? "yes" : "no" } ?? "ask"
            if let refused = await send("close \(Self.document(project.path)) saving \(choice)", open) { return refused }

            var last: OpenProjects?
            for _ in 0..<environment.resultReads where !Task.isCancelled {
                last = readOpenProjects(runtime: runtime)
                if let now = last, now.project(project.path) == nil {
                    let wrote = (environment.modificationDate(project.path) ?? .distantPast) > before ?? .distantPast
                    if !(unsaved && saving == true) || wrote {
                        return .success(HonestContract.encodeStateA(extras: sent([
                            "document_path": project.path, "unsaved_changes_before": unsaved, "saved": wrote,
                            "file_kept": environment.modificationDate(project.path) != nil,
                            "still_open": now.projects.map(\.path),
                        ])))
                    }
                } else if saving == nil, last?.dialogs.isEmpty == false {
                    return unknown("The project changed before Logic closed it. Logic is asking whether to save it, and it is still open. "
                        + "Answer Logic's prompt; nothing was discarded.", last)
                }
                await environment.pause()
            }
            return unknown(last.map { $0.project(project.path) == nil } == true
                ? "The project is closed, but a newer file was not read."
                : "Close was sent once, but the project was not read as closed.", last)
        }

        private enum Target { case ready(OpenProject, OpenProjects), refused(ChannelResult) }

        /// The open projects, read again for up to 2 s: a window that opens or closes does not read for a moment.
        func settledProjects() async -> OpenProjects? {
            for _ in 0..<20 where !Task.isCancelled {
                if let open = readOpenProjects(runtime: runtime) { return open }
                await environment.pause()
            }
            return nil
        }

        private func target() async -> Target {
            guard let open = await settledProjects() else {
                return .refused(refuse(.readbackUnavailable, "Logic's open projects could not be read.", nil))
            }
            guard let path else {
                return .refused(refuse(.projectPathRequired, "No project was named and this session has not opened or read one. "
                    + "Pass path.", open))
            }
            guard let project = open.project(path) else {
                return .refused(refuse(.projectIdentityMismatch, "\(path) is not open in Logic.", open))
            }
            return .ready(project, open)
        }

        static let provisionalHint = "was never saved under a name, and Logic deletes its file when it closes. "
            + "Use save_as first, or close with saving no to discard it."

        private static let notRunning = "not running"

        /// Always written into the command itself: a variable would hold Logic's answer, which names the document by
        /// file name only.
        private static func document(_ path: String) -> String {
            let escaped = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            return "(first document whose path is \"\(escaped)\")"
        }

        func refuseWhileBusy(_ open: OpenProjects) async -> ChannelResult? {
            await AccessibilityChannel.logicBusy(runtime: runtime, pause: environment.pause).map { refuse($0.error, $0.hint, open, busy: true) }
        }

        /// Sends the command, and refuses only on an answer that proves nothing was done. Any other answer,
        /// a time-out included, counts as sent: the caller reads the result from Logic.
        private func send(_ command: String, _ open: OpenProjects) async -> ChannelResult? {
            guard !Task.isCancelled else { return refuse(.cancelled, "The request was cancelled.", open) }
            if let busy = await refuseWhileBusy(open) { return busy }
            let tell = LogicProTarget.appleScriptTarget().tellApplicationByBundleID
            let app = tell.replacingOccurrences(of: "tell application id", with: "application id")
            // `tell` would launch a Logic that has quit since the read.
            let answer = await runtime.executeAppleScript("""
                if not (\(app) is running) then return "\(Self.notRunning)"
                \(tell)
                \(command)
                end tell
                return ""
                """)
            let text = (AppleScriptChannel.appleScriptResultText(from: answer) ?? answer.message)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if answer.isSuccess {
                return text == Self.notRunning ? refuse(.logicNotRunning, "Logic is not running.", nil) : nil
            }
            if text.hasSuffix("(-1719)") {
                return refuse(.projectIdentityMismatch, "The project is no longer open in Logic.", readOpenProjects(runtime: runtime))
            }
            if text.hasSuffix("(-1743)") {
                return refuse(.permissionDenied, "macOS does not allow this app to control Logic Pro (Privacy & Security > Automation).", open)
            }
            return nil
        }

        func sent(_ extras: [String: Any]) -> [String: Any] {
            ["operation": operation, "method": "apple_event", "write_attempted": true, "safe_to_retry": false,
             "closed_projects": closed]
                .merging(extras) { _, new in new }
        }

        /// Nothing of this command reached Logic. After an earlier close of the same quit that is not true of
        /// the operation as a whole, so it is then reported as unknown.
        func refuse(_ error: HonestContract.FailureError, _ hint: String, _ open: OpenProjects?, busy: Bool = false) -> ChannelResult {
            guard closed.isEmpty else {
                return unknown("\(hint) Projects closed before that: \(closed.joined(separator: ", ")).", open)
            }
            return .error(HonestContract.encodeStateC(error: error, hint: hint + " Nothing was sent to Logic.",
                extras: ["operation": operation, "method": "apple_event", "write_attempted": false,
                         "safe_to_retry": !busy && open?.dialogs.isEmpty == true].merging(described(open)) { a, _ in a }))
        }

        func unknown(_ detail: String, _ open: OpenProjects? = nil) -> ChannelResult {
            .success(HonestContract.encodeStateB(reason: .readbackUnavailable,
                extras: sent(["reason_detail": detail, "dialog_open": open.map { !$0.dialogs.isEmpty } as Any? ?? NSNull()]).merging(described(open)) { a, _ in a }))
        }

        private func described(_ open: OpenProjects?) -> [String: Any] {
            [
                "requested_project": path as Any? ?? NSNull(), "front_project": open?.front as Any? ?? NSNull(),
                "open_projects": open?.projects.map { ["path": $0.path, "unsaved_changes": $0.unsaved as Any? ?? NSNull()] } as Any? ?? NSNull(),
            ]
        }
    }
}
