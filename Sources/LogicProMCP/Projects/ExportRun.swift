import Foundation

/// One export of one project, sent at most once: a bounce or a batch of stems.
struct ExportRun {
    /// What an export needs from Logic; tests put a model here.
    struct Logic: @unchecked Sendable {
        struct State: Equatable {
            var exporting: Bool
            /// False too when the project is not open; nil when Logic's mark did not read.
            var unsaved: Bool?
        }

        /// The settings that were read, handed over right before the press. Throwing prevents the press.
        typealias BeforePress = (BounceSettings) throws -> Void

        var state: (_ project: String) -> State?
        /// Brings the project to the front and sets Cycle when a range is named; returns the state to put back.
        var prepare: (_ project: String, _ range: ProjectBounce.Range?) throws -> Bool?
        /// Everything up to and including the one press on Bounce or Export. `marker` is a file of this
        /// request in the folder the panel must show.
        var bounce: (_ request: ProjectBounce.Request, _ file: String, _ marker: String, _ beforePress: BeforePress) throws -> Void
        var exportStems: (_ project: String, _ folder: String, _ marker: String, _ beforePress: BeforePress) throws -> Void
        var restoreCycle: (_ before: Bool, _ project: String) -> Bool
        var metronome: () -> Bool? = { nil }
        var pid: () -> pid_t? = { nil }
        var capture: () -> ExportCapture? = { nil }
        var pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
        var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

        static func live(_ runtime: AXLogicProElements.Runtime = .production) -> Logic { driving(ExportPanel(runtime: runtime)) }

        static func driving(_ panel: ExportPanel) -> Logic {
            let bounce = BouncePanel(panel: panel)
            return Logic(
                state: { panel.state(of: $0) },
                prepare: { project, range in
                    try panel.bringForward(project)
                    guard let range else { return nil }
                    let before = try bounce.setCycle(range == .cycle)
                    return before == (range == .cycle) ? nil : before
                },
                bounce: { try bounce.bounce($0, into: $1, marker: $2, beforePress: $3) },
                exportStems: { try StemPanel(panel: panel).export($0, into: $1, marker: $2, beforePress: $3) },
                restoreCycle: { bounce.restoreCycle(to: $0, of: $1) },
                metronome: { AXLogicProElements.readControlBarCheckboxValue(
                    matching: AXLocalePolicy.transportMetronomeControl, runtime: panel.runtime) },
                pid: { panel.capturePID ?? panel.runtime.logicProPID() }, capture: { panel.capture }, pause: panel.pause, now: panel.now
            )
        }
    }

    /// The answer to a call that comes while Logic exports: an earlier export may still finish.
    static func stillExporting(operation: String) -> String {
        HonestContract.encodeStateB(reason: .modalLeftOpen, extras: [
            "operation": operation, "failure_stage": "still_exporting", "write_attempted": false, "bounce_fired": false,
            "safe_to_retry": false, "hint": "Logic is still exporting. Nothing was started; call again when it is done.",
        ])
    }

    struct Problem: Equatable {
        let stage: String
        let hint: String
    }

    /// Logic's Cycle, where an export changed it.
    struct Cycle: Equatable {
        /// Its state before the export.
        let before: Bool
        let restored: Bool

        var note: String? {
            restored ? nil : "Cycle was \(before ? "on" : "off") before the export and has not been put back."
        }
    }

    enum End: Equatable {
        /// The files are complete. `fired` is false when an earlier call made them.
        case finished(ExportStaging.Intent, files: [String], fired: Bool, cycle: Cycle?)
        /// Not proved done and not proved undone: nothing is sent again.
        case uncertain(Problem, fired: Bool, cycle: Cycle? = nil)
        /// Nothing was sent.
        case refused(Problem, cycle: Cycle? = nil)
    }

    let logic: Logic
    let staging: ExportStaging
    let project: String
    let target: String
    let asked: [String: String]
    var range: ProjectBounce.Range?
    let timeout: TimeInterval
    let press: (_ marker: String, _ beforePress: Logic.BeforePress) throws -> Void
    /// Why the files are not the whole result, or nil.
    var expectedFiles: Int = 1
    let incomplete: (ExportStaging.Intent, [String]) -> String?

    func run() -> End {
        defer { logic.capture()?.stop() }
        let deadline = logic.now() + timeout
        guard let state = logic.state(project) else {
            return .refused(.init(stage: "logic_unreadable", hint: "Logic's windows could not be read."))
        }
        // What an earlier call could not put back stays the state to put back.
        var cycleBefore: Bool?
        switch staging.look(asked: asked, state: .read(project, unsaved: state.unsaved), exporting: state.exporting, incomplete: incomplete) {
        case .resume(var intent, let source):
            do {
                guard source.pid == logic.pid(), intent.project == project, intent.target == target else { throw CocoaError(.fileReadUnknown) }
                let capture = try ExportCapture(pid: source.pid, resuming: source)
                defer { capture.stop() }
                guard let files = capture.closedFiles(), incomplete(intent, files) == nil else { throw CocoaError(.fileReadCorruptFile) }
                try collect(files, from: capture, intent: &intent)
                guard let staged = staging.files(), incomplete(intent, staged) == nil else { throw CocoaError(.fileReadCorruptFile) }
                return .finished(intent, files: staged, fired: false, cycle: restoreCycle(intent))
            } catch {
                return .uncertain(.init(stage: "earlier_export_unclear", hint: "Could not collect " + source.files.keys.sorted().joined(separator: ", ")),
                                  fired: false, cycle: restoreCycle(intent))
            }
        case .justSent(let seconds):
            return .uncertain(.init(stage: "sent_moments_ago", hint: "The export was sent moments ago and Logic shows no file yet. "
                + "Nothing was started; call again in \(seconds) s."), fired: false, cycle: staging.readIntent().flatMap(pending))
        case .running:
            return .uncertain(.init(stage: "still_exporting", hint: "Logic is still exporting. Nothing was started; call again when it is done."),
                              fired: false, cycle: staging.readIntent().flatMap(pending))
        case .unclear(let reason):
            return .uncertain(.init(stage: "earlier_export_unclear", hint: "In \(staging.folder) \(reason). Nothing was started, renamed or "
                + "overwritten. Remove \(staging.leftovers) to export again."),
                              fired: false, cycle: staging.readIntent().flatMap { state.exporting ? pending($0) : restoreCycle($0) })
        case .finished(let intent, let files):
            return .finished(intent, files: files, fired: false, cycle: restoreCycle(intent))
        case .notDone(let intent):
            staging.removeSourceRecord(for: intent.outputToken)
            if let cycle = restoreCycle(intent), !cycle.restored { cycleBefore = cycle.before }
        case .nothing:
            break
        }
        guard !state.exporting else {
            return .refused(.init(stage: "logic_is_exporting", hint: "Logic is exporting something else."))
        }
        var intent = ExportStaging.Intent(project: project, target: target, asked: asked, state: .read(project, unsaved: state.unsaved))
        intent.cycleBefore = cycleBefore
        do {
            let changed = try logic.prepare(project, range)
            intent.cycleBefore = cycleBefore ?? changed
            try staging.write(intent)
            try press(staging.record) { settings in
                guard logic.now() < deadline else {
                    throw ExportPanel.Refusal(stage: "timed_out_before_press", hint: "The time was used up before the press.")
                }
                guard let last = logic.state(project) else {
                    throw ExportPanel.Refusal(stage: "logic_unreadable", hint: "Logic's windows could not be read before the press.")
                }
                intent.settings = settings
                intent.state = .read(project, unsaved: last.unsaved)
                intent.sent = Date()
                intent.outputToken = logic.capture()?.token
                try staging.write(intent)
            }
        } catch {
            let cycle = restoreCycle(intent)
            if cycle?.restored == false {
                // The record keeps the old state for the next call; without `sent` it stops no export.
                intent.sent = nil
                try? staging.write(intent)
            } else {
                staging.close()
            }
            let refusal = error as? ExportPanel.Refusal
            return .refused(.init(stage: refusal?.stage ?? "output_folder_not_writable",
                                  hint: refusal?.hint ?? "\(staging.folder) cannot be written: \(error.localizedDescription)"), cycle: cycle)
        }
        return watch(intent, until: deadline)
    }

    /// Reads Logic and the folder until both say that the export is done. Nothing is cancelled or removed
    /// when the time is up: the next call finds the files.
    private func watch(_ intent: ExportStaging.Intent, until deadline: TimeInterval) -> End {
        var intent = intent
        var idleSince: TimeInterval?
        var reason = "Logic is still exporting"
        let capture = logic.capture()
        var delivered = capture == nil
        _ = capture?.snapshot()
        defer {
            if !delivered, let source = capture?.snapshot() {
                try? JSONEncoder().encode(source).write(to: URL(fileURLWithPath: staging.sourceRecord), options: .withoutOverwriting)
            }
        }
        var deliveryFailure: String?
        func pendingOutput() -> String {
            guard !delivered, let capture else { return "" }
            return " Logic output: " + capture.description
        }
        while logic.now() < deadline {
            if logic.state(project)?.exporting == false {
                let since = idleSince ?? logic.now()
                idleSince = since
                if let capture, !delivered, let files = capture.closedFiles() {
                    do {
                        try collect(files, from: capture, intent: &intent)
                        delivered = true
                    } catch {
                        deliveryFailure = "delivery to \(staging.folder) failed: \(error.localizedDescription)"
                    }
                }
                let files = staging.files() ?? []
                if !delivered {
                    reason = deliveryFailure ?? "the complete, closed output could not be identified"
                } else if files.isEmpty {
                    reason = "no file was written"
                } else if let still = incomplete(intent, files) {
                    reason = still
                } else {
                    return .finished(intent, files: files, fired: true, cycle: restoreCycle(intent))
                }
                if logic.now() - since > 10 {
                    return .uncertain(.init(stage: "result_incomplete", hint: "The export was sent once and Logic no longer exports, but \(reason)." + pendingOutput()),
                                      fired: true, cycle: restoreCycle(intent))
                }
            } else {
                (idleSince, reason) = (nil, "Logic is still exporting")
            }
            logic.pause(0.25)
        }
        return .uncertain(.init(stage: "timed_out", hint: "The export was sent once; after \(Int(timeout)) s \(reason). "
            + "It was not cancelled. Call again to collect the result." + pendingOutput()), fired: true, cycle: idleSince == nil ? pending(intent) : restoreCycle(intent))
    }

    private func collect(_ files: [String], from capture: ExportCapture, intent: inout ExportStaging.Intent) throws {
        let urls = files.map { URL(fileURLWithPath: $0) }
        guard !urls.isEmpty, urls.count == expectedFiles,
              let parent = urls.first?.deletingLastPathComponent(),
              urls.allSatisfy({ url in
                  if staging.file != nil { return url.deletingPathExtension().lastPathComponent == capture.token }
                  return url.deletingLastPathComponent() == parent && capture.ownsFolder(parent.path)
              }) else { throw CocoaError(.fileReadUnknown) }
        let revisions = files.compactMap(ExportStaging.identity)
        guard revisions.count == files.count else { throw CocoaError(.fileReadUnknown) }
        logic.pause(0.5)
        for (path, revision) in zip(files, revisions) {
            guard ExportStaging.identity(path) == revision, case .success = PCMFileHeader.read(path: path) else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        guard capture.closedFiles() == files else { throw CocoaError(.fileReadUnknown) }
        var proof: [String: [Int64]] = [:]
        for (path, revision) in zip(files, revisions) {
            let target = staging.file ?? staging.folder + "/" + (path as NSString).lastPathComponent
            try capture.deliver(path, to: target, revision: revision)
            guard let identity = ExportStaging.identity(target) else { throw CocoaError(.fileReadUnknown) }
            proof[target] = identity
        }
        intent.delivered = proof
        try staging.write(intent)
        staging.removeSourceRecord(for: intent.outputToken)
        if staging.file == nil, capture.ownsFolder(parent.path) { rmdir(parent.path) }
    }

    private func pending(_ intent: ExportStaging.Intent) -> Cycle? { intent.cycleBefore.map { Cycle(before: $0, restored: false) } }

    /// Once put back it leaves the record: a later call would otherwise undo what the user set since.
    private func restoreCycle(_ intent: ExportStaging.Intent) -> Cycle? {
        guard let before = intent.cycleBefore, logic.restoreCycle(before, project) else { return pending(intent) }
        if FileManager.default.fileExists(atPath: staging.record) {
            var done = intent
            done.cycleBefore = nil
            try? staging.write(done)
        }
        return Cycle(before: before, restored: true)
    }
}
