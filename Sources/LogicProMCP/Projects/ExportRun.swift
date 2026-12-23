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
                pause: panel.pause, now: panel.now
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

    enum End: Equatable {
        /// The files are complete. `fired` is false when an earlier call made them.
        case finished(ExportStaging.Intent, files: [String], fired: Bool, cycleRestored: Bool?)
        /// Not proved done and not proved undone: nothing is sent again.
        case uncertain(Problem, fired: Bool)
        /// Nothing was sent.
        case refused(Problem, cycleRestored: Bool? = nil)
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
    let incomplete: (ExportStaging.Intent, [String]) -> String?

    func run() -> End {
        let deadline = logic.now() + timeout
        guard let state = logic.state(project) else {
            return .refused(.init(stage: "logic_unreadable", hint: "Logic's windows could not be read."))
        }
        switch staging.look(asked: asked, state: .read(project, unsaved: state.unsaved), exporting: state.exporting, incomplete: incomplete) {
        case .justSent(let seconds):
            return .uncertain(.init(stage: "sent_moments_ago", hint: "The export was sent moments ago and Logic shows no file yet. "
                + "Nothing was started; call again in \(seconds) s."), fired: false)
        case .running:
            return .uncertain(.init(stage: "still_exporting", hint: "Logic is still exporting. Nothing was started; call again when it is done."), fired: false)
        case .unclear(let reason):
            return .uncertain(.init(stage: "earlier_export_unclear", hint: "In \(staging.folder) \(reason). Nothing was started, renamed or "
                + "overwritten. Remove \(staging.leftovers) to export again."), fired: false)
        case .finished(let intent, let files):
            return .finished(intent, files: files, fired: false, cycleRestored: restoreCycle(intent))
        case .notDone(let intent):
            _ = restoreCycle(intent)
        case .nothing:
            break
        }
        guard !state.exporting else {
            return .refused(.init(stage: "logic_is_exporting", hint: "Logic is exporting something else."))
        }
        var intent = ExportStaging.Intent(project: project, target: target, asked: asked, state: .read(project, unsaved: state.unsaved))
        do {
            intent.cycleBefore = try logic.prepare(project, range)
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
                try staging.write(intent)
            }
        } catch {
            let cycle = restoreCycle(intent)
            staging.close()
            let refusal = error as? ExportPanel.Refusal
            return .refused(.init(stage: refusal?.stage ?? "output_folder_not_writable",
                                  hint: refusal?.hint ?? "\(staging.folder) cannot be written: \(error.localizedDescription)"), cycleRestored: cycle)
        }
        return watch(intent, until: deadline)
    }

    /// Reads Logic and the folder until both say that the export is done. Nothing is cancelled or removed
    /// when the time is up: the next call finds the files.
    private func watch(_ intent: ExportStaging.Intent, until deadline: TimeInterval) -> End {
        var idleSince: TimeInterval?
        var reason = "Logic is still exporting"
        while logic.now() < deadline {
            if logic.state(project)?.exporting == false {
                let since = idleSince ?? logic.now()
                idleSince = since
                let files = staging.files() ?? []
                if files.isEmpty {
                    reason = "no file was written"
                } else if let still = incomplete(intent, files) {
                    reason = still
                } else {
                    return .finished(intent, files: files, fired: true, cycleRestored: restoreCycle(intent))
                }
                if logic.now() - since > 10 {
                    return .uncertain(.init(stage: "result_incomplete", hint: "The export was sent once and Logic no longer exports, but \(reason)."), fired: true)
                }
            } else {
                (idleSince, reason) = (nil, "Logic is still exporting")
            }
            logic.pause(0.25)
        }
        return .uncertain(.init(stage: "timed_out", hint: "The export was sent once; after \(Int(timeout)) s \(reason). "
            + "It was not cancelled. Call again to collect the result."), fired: true)
    }

    private func restoreCycle(_ intent: ExportStaging.Intent) -> Bool? {
        intent.cycleBefore.map { logic.restoreCycle($0, project) }
    }
}
