import ApplicationServices
import Foundation
@testable import LogicProMCP
import Testing

/// A Logic with open projects, as measured on 13.0: each window publishes its own `AXDocument`, a command
/// goes to the document it names whichever is in front, and quitting closes unchanged projects and then
/// asks about the first changed one.
final class ProjectLogicModel: @unchecked Sendable {
    struct Project { let path: String; var unsaved: Bool; var pathReads = true; var windows = 1; var provisional = false }

    private(set) var projects: [Project]
    var front: Int
    /// Runs once, after the product's last read and before Logic takes the command or the quit.
    var beforeCommand: ((ProjectLogicModel) -> Void)?
    /// Runs once, right before Logic takes a close, after every other event of the same script.
    var beforeClose: ((ProjectLogicModel) -> Void)?
    /// Logic answers too late; by default it has done what was asked.
    var answerTimesOut = false
    var commandDoesNothing = false
    var windowsFailAfterCommand = false
    var pid: pid_t? = 4242
    var exitReads: [pid_t?] = []
    private(set) var saved: [String] = [], closed: [String] = [], discarded: [String] = [], deleted: [String] = []
    private(set) var commands = 0, quits = 0
    private(set) var prompt = false
    /// Logic's bounce panel, its progress window, or an open plug-in window.
    enum Window { case panel, progress, plugin }
    var window: Window? { didSet { showWindow() } }
    /// A tooltip, which Logic lists among its windows.
    var helpTag = false
    /// What does not read: the window list, what kind of window the dialog is, or the menu.
    enum Unread { case windows, dialogKind, menu }
    var unread: Unread?
    /// Reads for which File > Open, or File > Bounce, is still off without any dialog: an export starts, or has just ended.
    var openOffReads = 0, bounceOffReads = 0
    /// Runs once, when the product has read the window list for the first time.
    var afterFirstRead: ((ProjectLogicModel) -> Void)?
    private var written: [String: Date] = [:]
    private var clock = 1_000.0
    private let builder = FakeAXRuntimeBuilder()
    private let app: AXUIElement

    init(_ projects: [Project], front: Int = 0) {
        self.projects = projects
        self.front = front
        app = builder.element(1)
        builder.setAttribute(builder.element(300), kAXSubroleAttribute as String, kAXDialogSubrole as String)
        // File > Bounce > Project or Section…
        builder.setAttribute(app, kAXMenuBarAttribute as String, builder.element(40))
        for (parent, child, title) in [(40, 41, "File"), (41, 42, nil), (42, 43, "Bounce"), (43, 45, nil), (45, 44, "Project or Section…")] {
            builder.setChildren(builder.element(parent), [builder.element(child)])
            if let title { builder.setAttribute(builder.element(child), kAXTitleAttribute as String, title) }
        }
        builder.setChildren(builder.element(42), [builder.element(46), builder.element(43)])
        builder.setAttribute(builder.element(300), kAXRoleAttribute as String, kAXWindowRole as String)
        builder.setAttribute(builder.element(310), kAXRoleAttribute as String, "AXHelpTag")
        builder.setAttribute(builder.element(46), kAXRoleAttribute as String, kAXMenuItemRole as String)
        builder.setAttribute(builder.element(46), kAXTitleAttribute as String, "Open…")
        builder.setAttribute(builder.element(46), kAXIdentifierAttribute as String, "openDocument:")
    }

    var open: [Int] { projects.indices.filter { !closed.contains(projects[$0].path) } }

    func save(_ index: Int) {
        saved.append(projects[index].path)
        projects[index].unsaved = false
        clock += 1
        written[projects[index].path] = Date(timeIntervalSince1970: clock)
    }

    func close(_ index: Int, saving: Bool) {
        if projects[index].unsaved { if saving { save(index) } else { discarded.append(projects[index].path) } }
        closed.append(projects[index].path)
        if projects[index].provisional { deleted.append(projects[index].path) }
        if front == index { front = open.first ?? 0 }
    }

    func change(_ index: Int) { projects[index].unsaved = true }
    func add(_ project: Project) { projects.append(project); front = projects.count - 1 }
    func modificationDate(_ path: String) -> Date? { deleted.contains(path) ? nil : written[path] ?? Date(timeIntervalSince1970: 1_000) }
    func isProvisional(_ path: String) -> Bool { projects.contains { $0.path == path && $0.provisional } }

    func takeCommand() {
        beforeCommand?(self)
        beforeCommand = nil
    }

    func requestQuit() {
        takeCommand()
        quits += 1
        for index in open where !projects[index].unsaved { close(index, saving: false) }
        if open.isEmpty { pid = nil } else { prompt = true }
    }

    /// Logic's answer to a script that addresses documents by path.
    func answer(_ source: String) -> ChannelResult {
        takeCommand()
        commands += 1
        for line in source.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            guard let specifier = line.range(of: "(first document whose path is \""),
                  let end = line.range(of: "\")", options: .backwards) else { continue }
            let path = String(line[specifier.upperBound..<end.lowerBound])
                .replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
            guard let index = open.first(where: { projects[$0].path == path }) else {
                return .error("AppleScript error: 1:9: execution error: document 1 whose path = \"\(path)\". (-1719)")
            }
            if line.hasPrefix("close ") {
                beforeClose?(self)
                beforeClose = nil
            }
            if line.hasPrefix("if modified of") {
                if projects[index].unsaved { return .success("{\"result\":\"unsaved changes\"}") }
            } else if commandDoesNothing {
                continue
            } else if line.hasPrefix("save ") {
                save(index)
            } else if line.hasSuffix("saving ask"), projects[index].unsaved {
                prompt = true
                return .error("AppleScript error: timedOut")
            } else if line.hasPrefix("close ") {
                close(index, saving: line.hasSuffix("saving yes"))
            }
        }
        return answerTimesOut ? .error("AppleScript error: timedOut") : .success("{\"result\":\"\"}")
    }

    var runtime: AXLogicProElements.Runtime {
        let base = builder.makeLogicRuntime(
            appElement: app,
            attributeValueResultHandler: { [self] element, attribute in read(element, attribute) },
            setAttributeHandler: nil,
            performActionHandler: { _, _ in false }
        )
        return AXLogicProElements.Runtime(
            logicProPID: { [self] in
                quits > 0 && !exitReads.isEmpty ? exitReads.removeFirst() : pid
            }, ax: base.ax, executeAppleScript: { [self] in answer($0) })
    }

    private func read(_ element: AXUIElement, _ attribute: String) -> Result<AnyObject?, AXHelpers.AXStatusError>? {
        let failed = Result<AnyObject?, AXHelpers.AXStatusError>.failure(.init(raw: AXError.cannotComplete.rawValue))
        if CFEqual(element, app), attribute == kAXWindowsAttribute as String {
            if windowsFailAfterCommand, commands > 0 { return failed }
            if unread == .windows { return failed }
            defer { afterFirstRead?(self); afterFirstRead = nil }
            if !open.isEmpty { builder.setAttribute(app, kAXMainWindowAttribute as String, builder.element(100 + 10 * front)) }
            var windows = prompt || window != nil ? [builder.element(300)] : []
            if helpTag { windows.append(builder.element(310)) }
            for index in open {
                for window in 0..<projects[index].windows {
                    // Only the first window shows the edited mark.
                    let element = builder.element(100 + 10 * index + window), button = builder.element(500 + 10 * index + window)
                    builder.setAttribute(element, kAXCloseButtonAttribute as String, button)
                    builder.setAttribute(button, kAXEditedAttribute as String, window == 0 && projects[index].unsaved)
                    windows.append(element)
                }
            }
            return .success(windows as NSArray)
        }
        if unread == .dialogKind, CFEqual(element, builder.element(300)), attribute == kAXSubroleAttribute as String { return failed }
        for (item, reads) in [(44, \ProjectLogicModel.bounceOffReads), (46, \.openOffReads)]
        where CFEqual(element, builder.element(item)) && attribute == kAXEnabledAttribute as String {
            if unread == .menu { return failed }
            defer { self[keyPath: reads] = max(0, self[keyPath: reads] - 1) }
            return .success((window != .panel && window != .progress && self[keyPath: reads] == 0) as NSNumber)
        }
        guard attribute == kAXDocumentAttribute as String else { return nil }
        for index in projects.indices {
            for window in 0..<projects[index].windows where CFEqual(element, builder.element(100 + 10 * index + window)) {
                guard projects[index].pathReads else { return failed }
                return .success(URL(fileURLWithPath: projects[index].path, isDirectory: true).absoluteString as NSString)
            }
        }
        return nil
    }

    /// As read on Logic 13.0: every one is an `AXDialog`; the progress window has a bar, texts and no button.
    private func showWindow() {
        let dialog = builder.element(300), first = builder.element(301), second = builder.element(302)
        builder.setAttribute(dialog, kAXModalAttribute as String, window != .plugin)
        builder.setAttribute(dialog, kAXTitleAttribute as String, window == .panel ? "‘Same’ Bounce" : "Logic Pro")
        builder.setChildren(dialog, [first, second])
        switch window {
        case .progress:
            builder.setAttribute(first, kAXRoleAttribute as String, kAXProgressIndicatorRole as String)
            builder.setAttribute(second, kAXRoleAttribute as String, kAXStaticTextRole as String)
            builder.setAttribute(second, kAXValueAttribute as String, "Bouncing (Realtime)")
        case .panel, .plugin, nil:
            for (button, title) in [(first, "Cancel"), (second, "OK")] {
                builder.setAttribute(button, kAXRoleAttribute as String, kAXButtonRole as String)
                builder.setAttribute(button, kAXTitleAttribute as String, title)
            }
        }
    }

    /// Runs one operation the way the router does, on every route the table gives it.
    func run(_ operation: String, path: String? = nil, saving: String? = nil) async -> [String: Any] {
        let router = ChannelRouter()
        for id in [ChannelID.accessibility, .appleScript, .midiKeyCommands, .cgEvent] {
            await router.register(ProjectLogicModelChannel(id: id, logic: self))
        }
        var params: [String: String] = [:]
        params["path"] = path; params["saving"] = saving
        let result = await router.route(operation: operation, params: params)
        return ((try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any]) ?? ["text": result.message]
    }
}

private let songA = "/Volumes/lpm/a/Same.logicx", songB = "/Volumes/lpm/b/Same.logicx"

@Suite("save, close and quit act on the project the caller means, once")
struct ProjectLifecycleBindingTests {
    @Test("a project behind another one of the same name is served, the one in front is left alone",
          arguments: ["project.save", "project.close"])
    func otherProjectInFront(operation: String) async {
        let logic = ProjectLogicModel([.init(path: songA, unsaved: true), .init(path: songB, unsaved: true)], front: 1)
        let result = await logic.run(operation, path: songA, saving: "yes")
        #expect(logic.saved == [songA] && logic.discarded.isEmpty)
        #expect(logic.closed == (operation == "project.close" ? [songA] : []))
        #expect(result["state"] as? String == "A")
        #expect(result["document_path"] as? String == songA)
    }

    @Test("another project comes to the front after the last read", arguments: ["project.save", "project.close"])
    func frontChangesBeforeCommand(operation: String) async {
        let logic = ProjectLogicModel([.init(path: songA, unsaved: true), .init(path: songB, unsaved: true)])
        logic.beforeCommand = { $0.front = 1 }
        let result = await logic.run(operation, path: songA, saving: "yes")
        #expect(logic.saved == [songA] && logic.discarded.isEmpty)
        #expect(logic.closed == (operation == "project.close" ? [songA] : []))
        #expect(result["state"] as? String == "A")
    }

    @Test("an answer that timed out counts as sent: the result is read, nothing is sent again")
    func timedOutAnswerIsNotRepeated() async {
        let close = ProjectLogicModel([.init(path: songA, unsaved: false), .init(path: songB, unsaved: false)])
        close.answerTimesOut = true
        let closed = await close.run("project.close", path: songA, saving: "no")
        #expect(close.closed == [songA])
        #expect(closed["state"] as? String == "A")

        let save = ProjectLogicModel([.init(path: songA, unsaved: true)])
        save.answerTimesOut = true
        let saved = await save.run("project.save", path: songA)
        #expect(save.saved == [songA])
        #expect(saved["state"] as? String == "A")
    }

    @Test("a command without a visible effect is unknown and sent once", arguments: ["project.save", "project.close"])
    func noEffect(operation: String) async throws {
        let logic = ProjectLogicModel([.init(path: songA, unsaved: true)])
        logic.commandDoesNothing = true
        logic.answerTimesOut = true
        let result = await logic.run(operation, path: songA, saving: "no")
        #expect(logic.commands == 1)
        #expect(result["state"] as? String == "B")
        let safeToRetry = try #require(result["safe_to_retry"] as? Bool)
        #expect(!safeToRetry)
    }

    @Test("a result that cannot be read is unknown and nothing is sent again", arguments: ["project.save", "project.close"])
    func unreadableResult(operation: String) async throws {
        let logic = ProjectLogicModel([.init(path: songA, unsaved: false), .init(path: songB, unsaved: false)])
        logic.windowsFailAfterCommand = true
        let result = await logic.run(operation, path: songA, saving: "no")
        #expect(logic.commands == 1 && logic.saved.count + logic.closed.count == 1)
        #expect(result["state"] as? String == "B")
        let safeToRetry = try #require(result["safe_to_retry"] as? Bool)
        #expect(!safeToRetry)
    }

    @Test("the caller's spelling of a path finds the project, and Logic gets its own",
          arguments: ["가나 é 'q", "b \"q\" c\\d", "back\\", "x (-1719)"])
    func pathSpelling(folder: String) async throws {
        let root = URL(fileURLWithPath: "/private/tmp/lpm-\(UUID().uuidString)")
        let own = root.path + "/real/\(folder)/노래 é.logicx"
        try FileManager.default.createDirectory(atPath: own, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: root.appendingPathComponent("real"))
        let spellings = [own.precomposedStringWithCanonicalMapping, own.decomposedStringWithCanonicalMapping,
                         String(own.dropFirst("/private".count)), own.replacingOccurrences(of: "/real/", with: "/link/")]
        for given in spellings {
            let logic = ProjectLogicModel([.init(path: own, unsaved: true), .init(path: songB, unsaved: true)], front: 1)
            let saved = await logic.run("project.save", path: given)
            #expect(logic.saved == [own] && saved["state"] as? String == "A")
            let closed = await logic.run("project.close", path: given, saving: "no")
            #expect(logic.closed == [own] && closed["state"] as? String == "A")
        }
    }

    @Test("while Logic bounces nothing is closed, saved or quit, and the answer says what is running",
          arguments: ["project.close", "project.save", "project.quit"], [ProjectLogicModel.Window.panel, .progress])
    func bounceRuns(operation: String, window: ProjectLogicModel.Window) async throws {
        let logic = ProjectLogicModel([.init(path: songA, unsaved: false), .init(path: songB, unsaved: false)], front: 1)
        logic.window = window
        let refused = await logic.run(operation, path: songA, saving: "no")
        #expect(logic.commands == 0 && logic.quits == 0 && logic.closed.isEmpty && logic.saved.isEmpty)
        #expect(refused["state"] as? String == "C")
        let hint = try #require(refused["hint"] as? String)
        #expect(hint.contains(window == .panel ? "‘Same’ Bounce" : "Bouncing (Realtime)"))
        #expect(hint.contains("cancel it in Logic"))
        do {
            let held = refused["safe_to_retry"] as? Bool == false
            #expect(held)
        }

        logic.window = nil
        let done = await logic.run(operation, path: songA, saving: "no")
        #expect(done["state"] as? String == "A")
    }

    @Test("a bounce that starts after the project was found, or a state that does not read, sends nothing",
          arguments: ["project.close", "project.save", "project.quit"], [nil, .windows, .dialogKind, .menu] as [ProjectLogicModel.Unread?])
    func bounceStartsOrUnread(operation: String, unread: ProjectLogicModel.Unread?) async throws {
        let logic = ProjectLogicModel([.init(path: songA, unsaved: false), .init(path: songB, unsaved: false)])
        logic.afterFirstRead = {
            $0.unread = unread
            if unread == nil || unread == .dialogKind { $0.window = .progress }
        }
        let result = await logic.run(operation, path: songA, saving: "no")
        #expect(logic.commands == 0 && logic.quits == 0 && logic.closed.isEmpty && logic.saved.isEmpty)
        #expect(result["state"] as? String == "C")
        let writeAttempted = try #require(result["write_attempted"] as? Bool)
        #expect(!writeAttempted)
    }

    @Test("an export without its dialog, at its start, is refused; its end is waited for",
          arguments: ["project.close", "project.save", "project.quit"])
    func exportWithoutDialog(operation: String) async throws {
        let running = ProjectLogicModel([.init(path: songA, unsaved: false)])
        running.openOffReads = 10_000
        let refused = await running.run(operation, path: songA, saving: "no")
        #expect(running.commands == 0 && running.quits == 0)
        #expect(refused["state"] as? String == "C")
        #expect(try #require(refused["hint"] as? String).contains("bounce"))
        do {
            let held = refused["safe_to_retry"] as? Bool == false
            #expect(held)
        }

        let ending = ProjectLogicModel([.init(path: songA, unsaved: false)])
        ending.openOffReads = 3
        ending.bounceOffReads = 5
        let done = await ending.run(operation, path: songA, saving: "no")
        #expect(done["state"] as? String == "A")
    }

    @Test("an empty project, where Logic keeps File > Bounce off, is served", arguments: ["project.close", "project.save", "project.quit"])
    func emptyProject(operation: String) async {
        let logic = ProjectLogicModel([.init(path: songA, unsaved: false)])
        logic.bounceOffReads = 10_000
        let result = await logic.run(operation, path: songA, saving: "no")
        #expect(result["state"] as? String == "A")
    }

    @Test("while A bounces neither A nor B is closed; B keeps its unsaved changes, and A closes afterwards")
    func otherProjectSurvivesTheBounce() async {
        let logic = ProjectLogicModel([.init(path: songA, unsaved: false), .init(path: songB, unsaved: true)])
        logic.window = .progress
        for path in [songA, songB] {
            let refused = await logic.run("project.close", path: path, saving: "no")
            #expect(refused["state"] as? String == "C")
        }
        #expect(logic.closed.isEmpty && logic.discarded.isEmpty && logic.projects[1].unsaved)
        logic.window = nil
        let closed = await logic.run("project.close", path: songA)
        #expect(closed["state"] as? String == "A" && logic.closed == [songA])
        #expect(logic.projects[1].unsaved)
    }

    @Test("quit stops when a bounce starts after it has closed a project")
    func bounceStartsDuringQuit() async {
        let logic = ProjectLogicModel([.init(path: songA, unsaved: true), .init(path: songB, unsaved: true)])
        logic.beforeClose = { $0.window = .progress }
        let result = await logic.run("project.quit", saving: "yes")
        #expect(logic.closed == [songA] && logic.quits == 0)
        #expect(result["state"] as? String == "B")
    }

    @Test("an open plug-in window and a help tag are not in the way", arguments: ["project.close", "project.save", "project.quit"])
    func pluginWindow(operation: String) async {
        let logic = ProjectLogicModel([.init(path: songA, unsaved: false)])
        logic.window = .plugin
        logic.helpTag = true
        let result = await logic.run(operation, path: songA, saving: "no")
        #expect(result["state"] as? String == "A")
    }

    @Test("a project that is not open is refused with nothing sent", arguments: ["project.save", "project.close"])
    func notOpen(operation: String) async {
        let logic = ProjectLogicModel([.init(path: songB, unsaved: true)])
        let result = await logic.run(operation, path: songA, saving: "no")
        #expect(logic.commands == 0 && logic.saved.isEmpty && logic.closed.isEmpty)
        #expect(result["state"] as? String == "C")
        #expect(result["front_project"] as? String == songB)
    }

    @Test("a project that closes before the command arrives is refused", arguments: ["project.save", "project.close"])
    func closesBeforeCommand(operation: String) async {
        let logic = ProjectLogicModel([.init(path: songA, unsaved: false), .init(path: songB, unsaved: true)])
        logic.beforeCommand = { $0.close(0, saving: false) }
        let result = await logic.run(operation, path: songA, saving: "no")
        #expect(logic.saved.isEmpty && logic.closed == [songA])
        #expect(result["state"] as? String == "C")
    }

    @Test("a path that does not read is refused", arguments: ["project.save", "project.close"])
    func unreadablePath(operation: String) async {
        let logic = ProjectLogicModel([.init(path: songA, unsaved: true, pathReads: false)])
        let result = await logic.run(operation, path: songA, saving: "no")
        #expect(logic.saved.isEmpty && logic.closed.isEmpty && logic.discarded.isEmpty)
        #expect(result["state"] as? String == "C")
    }

    @Test("no project named and none opened or read by this session")
    func noProjectMeant() async {
        let logic = ProjectLogicModel([.init(path: songA, unsaved: true)])
        let result = await logic.run("project.close", saving: "no")
        #expect(logic.closed.isEmpty)
        #expect(result["error"] as? String == "project_path_required")
        #expect(result["front_project"] as? String == songA)
    }

    @Test("unsaved changes need an explicit saving value, whichever window shows them")
    func savingIsExplicit() async throws {
        let logic = ProjectLogicModel([.init(path: songA, unsaved: true, windows: 2)])
        let refused = await logic.run("project.close", path: songA)
        #expect(refused["state"] as? String == "C")
        #expect(logic.commands == 0 && logic.closed.isEmpty)

        let kept = await logic.run("project.close", path: songA, saving: "yes")
        #expect(logic.saved == [songA] && logic.closed == [songA])
        #expect(kept["state"] as? String == "A")
        let written = try #require(kept["saved"] as? Bool)
        #expect(written)

        let dropped = ProjectLogicModel([.init(path: songA, unsaved: true)])
        _ = await dropped.run("project.close", path: songA, saving: "no")
        #expect(dropped.saved.isEmpty && dropped.discarded == [songA])
    }

    @Test("a project that changes after the last read is not closed without a saving value")
    func changesBeforeClose() async throws {
        let logic = ProjectLogicModel([.init(path: songA, unsaved: false)])
        logic.beforeClose = { $0.change(0) }
        let result = await logic.run("project.close", path: songA)
        #expect(logic.saved.isEmpty && logic.closed.isEmpty && logic.discarded.isEmpty)
        #expect(logic.commands == 1 && logic.prompt)
        #expect(result["state"] as? String == "B")
        let dialogOpen = try #require(result["dialog_open"] as? Bool)
        #expect(dialogOpen)
        let safeToRetry = try #require(result["safe_to_retry"] as? Bool)
        #expect(!safeToRetry)

        let unchanged = ProjectLogicModel([.init(path: songA, unsaved: false), .init(path: songB, unsaved: true)], front: 1)
        let closed = await unchanged.run("project.close", path: songA)
        #expect(unchanged.closed == [songA] && closed["state"] as? String == "A")
    }

    @Test("a project never saved under a name is not lost: Logic deletes its file on closing", arguments: [true, false])
    func provisionalProject(unsaved: Bool) async throws {
        let logic = ProjectLogicModel([.init(path: songA, unsaved: unsaved, provisional: true)])
        for (operation, saving) in [("project.save", nil), ("project.close", nil), ("project.close", "yes"),
                                    ("project.quit", nil), ("project.quit", "yes")] {
            let result = await logic.run(operation, path: songA, saving: saving)
            #expect(result["state"] as? String == "C", "\(operation) \(saving ?? "-")")
            #expect(logic.commands == 0 && logic.quits == 0 && logic.deleted.isEmpty)
        }
        let discarded = await logic.run("project.close", path: songA, saving: "no")
        #expect(discarded["state"] as? String == "A")
        let fileKept = try #require(discarded["file_kept"] as? Bool)
        #expect(!fileKept)
    }

    @Test("only a file without a saved-as record that this Logic made counts as provisional")
    func provisionalFile() throws {
        typealias Environment = AccessibilityChannel.ProjectCommandEnvironment
        let project = FileManager.default.temporaryDirectory.appendingPathComponent("lpm-\(UUID().uuidString).logicx")
        try FileManager.default.createDirectory(at: project.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: project) }
        func write(_ information: [String: Any]) throws {
            try PropertyListSerialization.data(fromPropertyList: information, format: .binary, options: 0)
                .write(to: project.appendingPathComponent("Resources/ProjectInformation.plist"))
        }
        let before = Date().addingTimeInterval(-60), after = Date().addingTimeInterval(60)
        #expect(!Environment.readIsProvisional(project.path, logicLaunched: before))
        try write(["LastSavedFrom": "Logic Pro 13.0 (7801)"])
        #expect(Environment.readIsProvisional(project.path, logicLaunched: before))
        #expect(Environment.readIsProvisional(project.path, logicLaunched: nil))
        #expect(!Environment.readIsProvisional(project.path, logicLaunched: after))
        try write(["LastSavedFrom": "Logic Pro 13.0 (7801)", "HasProjectFolder": false])
        #expect(!Environment.readIsProvisional(project.path, logicLaunched: before))
    }

    @Test("quit refuses unsaved changes unless told, then closes each changed project once")
    func quit() async {
        let projects: [ProjectLogicModel.Project] = [.init(path: songA, unsaved: false), .init(path: songB, unsaved: true)]
        let refusing = ProjectLogicModel(projects)
        let refused = await refusing.run("project.quit")
        #expect(refused["state"] as? String == "C")
        #expect(refusing.quits == 0 && refusing.closed.isEmpty)

        let told = ProjectLogicModel(projects)
        let done = await told.run("project.quit", saving: "yes")
        #expect(told.saved == [songB] && told.discarded.isEmpty && told.quits == 1)
        #expect(done["state"] as? String == "A")
    }

    @Test("Quit waits for stable absence, never terminating a second PID")
    func transientQuitPID() async {
        for persistent in [false, true] {
            let logic = ProjectLogicModel([.init(path: songA, unsaved: false)])
            logic.exitReads = persistent ? Array(repeating: 9999, count: 40) : [9999, nil, 9999, nil, nil]
            let result = await logic.run("project.quit", saving: "no")
            #expect(result["state"] as? String == (persistent ? "B" : "A"))
            #expect(logic.quits == 1)
            if !persistent { #expect(logic.exitReads.isEmpty) }
        }
    }

    @Test("a changed project that opens after the check is not discarded by quit")
    func projectOpensBeforeQuit() async throws {
        let logic = ProjectLogicModel([.init(path: songA, unsaved: false)])
        logic.beforeCommand = { $0.add(.init(path: songB, unsaved: true)) }
        let result = await logic.run("project.quit", saving: "no")
        #expect(logic.quits == 1 && logic.discarded.isEmpty && logic.saved.isEmpty)
        #expect(logic.open.count == 1)
        #expect(result["state"] as? String == "B")
        let safeToRetry = try #require(result["safe_to_retry"] as? Bool)
        #expect(!safeToRetry)
    }
}

@Test func projectEditedMarkBelongsToItsWindow() throws {
    let builder = FakeAXRuntimeBuilder()
    let first = builder.element(1), second = builder.element(2)
    let edited = builder.element(3), clean = builder.element(4)
    builder.setAttribute(first, kAXCloseButtonAttribute as String, edited)
    builder.setAttribute(second, kAXCloseButtonAttribute as String, clean)
    builder.setAttribute(edited, kAXEditedAttribute as String, true)
    builder.setAttribute(clean, kAXEditedAttribute as String, false)
    let runtime = builder.makeLogicRuntime(appElement: builder.element(5))
    let a = try #require(AccessibilityChannel.unsavedChanges(in: first, runtime: runtime))
    let b = try #require(AccessibilityChannel.unsavedChanges(in: second, runtime: runtime))
    #expect(a)
    #expect(!b)
    #expect(AccessibilityChannel.unsavedChanges(in: builder.element(6), runtime: runtime) == nil)
    let model = ProjectLogicModel([.init(path: songA, unsaved: true, windows: 2), .init(path: songB, unsaved: false)])
    let projects = try #require(AccessibilityChannel.readOpenProjects(runtime: model.runtime))
    let dirty = try #require(projects.project(songA)?.unsaved)
    let saved = try #require(projects.project(songB)?.unsaved)
    #expect(dirty)
    #expect(!saved)
}
