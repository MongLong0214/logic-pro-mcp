import Foundation
import MCP

/// Issue #27 Phase 2 — GUARDED EXECUTION of the export plan that Phase 1
/// (#99, `export_plan`) only described as a dry run.
///
/// The executor re-runs `ProjectExportPlanner` to obtain the authoritative
/// manifest (so the contract a caller reviewed in `export_plan` is the contract
/// that executes), then walks each project artifact through a fail-closed state
/// machine:
///
///   1. `confirmed == true` is mandatory — otherwise NOTHING is opened, bounced,
///      or written, and the run reports `confirmation_required` (State-C-shaped:
///      `success:false`).
///   2. While Logic exports, nothing is opened or started (State B).
///   3. Artifacts already at their path and verifiable are SKIPPED, unless the
///      project was saved after them.
///   4. For every other artifact: open the project, find it among Logic's open
///      projects by its path, and make the file through `ProjectBounce` or
///      `StemExport`. Both look at what an earlier call left first and send an
///      export at most once.
///   5. Honest Contract per artifact:
///        State A: the file is complete, has the settings Logic showed, and
///                 `AudioAnalyzer` passes it.
///        State B: sent, or left by an earlier call, and not proved done. Never sent again.
///        State C: nothing was sent.
///   6. An existing file is never overwritten.
///
/// Every live side effect (open / bounce / close) and every readback
/// (open projects, audio analysis) goes through an
/// injectable seam, so the state machine, the resume/idempotency logic, and the
/// fail-closed gates are fully unit-testable with fake channels, an injected
/// `FileManager`, fixture WAV files, and a stub identity provider — no live
/// Logic required to test the logic.
enum ProjectExportExecutor {
    static let schema = "logic_pro_mcp_export_run.v1"
    // MARK: - Injectable seams

    /// The planned project's path as one of Logic's open projects publishes it, or nil.
    typealias IdentityReadback = @Sendable (_ plannedPath: String) async -> String?

    /// Analyze an on-disk artifact. Defaults to `AudioAnalyzer.analyzeFile`; the
    /// `policy` carries the output-root containment + non-silence/duration gates.
    typealias ArtifactAnalyzer = @Sendable (_ path: String, _ policy: AudioAnalyzer.AnalysisPolicy) -> AudioAnalyzer.Result

    typealias Bounce = @Sendable (ProjectBounce.Request) async -> ProjectBounce.Outcome
    typealias Stems = @Sendable (_ project: String, _ destination: String, _ tracks: Int) async -> StemExport.Outcome
    typealias RunResult = ProjectExportRunResult
    typealias RunProject = ProjectExportRunProject
    typealias RunArtifact = ProjectExportRunArtifact
    typealias ArtifactEvidence = ProjectExportArtifactEvidence

    /// `@unchecked Sendable` mirrors `AudioAnalyzer.Runtime`: the only
    /// non-Sendable member is `FileManager`, which Apple documents as safe to
    /// share across threads for the read-only `fileExists` use here.
    struct Options: @unchecked Sendable {
        var identityReadback: IdentityReadback
        var analyze: ArtifactAnalyzer
        var fileManager: FileManager
        var onFirstWrite: @Sendable () async -> Bool = { true }
        /// Minimum sane duration (seconds) for a produced artifact. A bounce that
        /// yields a sub-tick file is treated as not-verified (State B).
        var minimumDurationSeconds: Double
        var bounce: Bounce
        var stems: Stems
        /// Whether Logic shows an export's progress; nil when its windows did not read.
        var isExporting: @Sendable () -> Bool? = { false }
        /// Blocking-dialog preflight for the per-project batch open (audit P2 #18).
        /// Defaults to `{ false }` so hermetic unit tests never trip the preflight;
        /// `.live()` wires it to the real AX dialog probe.
        var dialogPresent: @Sendable () -> Bool = { false }

        static func live() -> Options {
            Options(
                identityReadback: { AccessibilityChannel.readOpenProjects(runtime: .production)?.project($0)?.path },
                analyze: { path, policy in AudioAnalyzer.analyzeFile(path: path, policy: policy) },
                fileManager: .default,
                minimumDurationSeconds: 0.05,
                bounce: { request in await BlockingWork.run { ProjectBounce.perform(request, logic: .live()) } },
                stems: { project, destination, tracks in
                    await BlockingWork.run {
                        StemExport.perform(project: project, destination: destination, tracks: tracks, logic: .live())
                    }
                },
                isExporting: { ExportPanel(runtime: .production).isExporting() },
                dialogPresent: { AXLogicProElements.dialogPresent() }
            )
        }
    }

    // MARK: - Entry point

    /// Execute (or resume) the guarded export. Both do the same: what an earlier
    /// call left is looked at before anything is sent.
    static func run(
        params: [String: Value],
        router: ChannelRouter,
        resume: Bool,
        options: Options,
        stemSubjects: ProjectExportStemSubjectInventory? = nil
    ) async -> RunResult {
        // (1) Re-run the planner. Caller-facing param errors are surfaced by the
        // dispatcher's planner call BEFORE this executor is reached, so a throw
        // here is unexpected — fail closed with an empty, failed run rather than
        // crash.
        let plan: ProjectExportPlan
        do {
            plan = try ProjectExportPlanner.plan(
                params: params,
                fileManager: options.fileManager,
                stemSubjects: stemSubjects
            )
        } catch {
            return failedRun(
                runID: "export-unplanned",
                mode: resume ? "resume" : "run",
                confirmed: false,
                outputRoot: stringParam(params, "output_root", "outputRoot"),
                collisionPolicy: stringParam(params, "collision_policy", default: "fail_if_exists"),
                reason: "plan_failed: \(error)"
            )
        }

        // (2) confirmed gate — fail closed before ANY mutation.
        let confirmed: Bool
        switch strictBoolParam(params, "confirmed") {
        case .value(let value):
            confirmed = value
        case .missing, .invalid:
            confirmed = false
        }
        guard confirmed else {
            return confirmationRequiredRun(plan: plan, resume: resume)
        }

        // Before any project is opened: Logic is modal while it exports.
        let exporting = options.isExporting()

        let firstWriteNotifier = FirstWriteNotifier(action: options.onFirstWrite)
        var runProjects: [RunProject] = []
        for project in plan.projects {
            let runProject = await execute(
                project: project,
                plan: plan,
                router: router,
                options: options,
                exporting: exporting,
                firstWriteNotifier: firstWriteNotifier
            )
            runProjects.append(runProject)
        }

        return aggregate(plan: plan, resume: resume, projects: runProjects)
    }

    // MARK: - Per-project execution

    private static func execute(
        project: ProjectExportPlanProject,
        plan: ProjectExportPlan,
        router: ChannelRouter,
        options: Options,
        exporting: Bool?,
        firstWriteNotifier: FirstWriteNotifier
    ) async -> RunProject {
        // A degraded/invalid project (bad path, intra-plan collision, would-
        // overwrite under fail_if_exists) never gets opened — every artifact
        // fails closed with the plan's own reason.
        guard project.validationStatus == "valid" else {
            let arts = project.expectedArtifacts.flatMap { artifact in
                subjectScopedArtifacts(
                    failedArtifact(artifact, error: "project_invalid: \(project.validationIssues.joined(separator: ","))"),
                    for: artifact
                )
            }
            return RunProject(
                index: project.index,
                projectPath: project.projectPath,
                displayName: project.displayName,
                observedProjectPath: nil,
                identityVerified: false,
                opened: false,
                artifacts: arts
            )
        }

        let preflightArtifacts = project.expectedArtifacts.map {
            preflightArtifactOutcome($0, project: project, plan: plan, options: options)
        }
        let needsOpen = preflightArtifacts.contains { $0 == nil }

        guard needsOpen else {
            let preflightResults = zip(project.expectedArtifacts, preflightArtifacts).reduce(into: [RunArtifact]()) { results, pair in
                let (artifact, preflight) = pair
                guard let preflight else { return }
                results.append(contentsOf: subjectScopedArtifacts(preflight, for: artifact))
            }
            return RunProject(
                index: project.index,
                projectPath: project.projectPath,
                displayName: project.displayName,
                observedProjectPath: nil,
                identityVerified: false,
                opened: false,
                artifacts: preflightResults
            )
        }

        if exporting != false {
            let arts = zip(project.expectedArtifacts, preflightArtifacts).flatMap { artifact, preflight in
                subjectScopedArtifacts(preflight ?? RunArtifact(
                    kind: artifact.kind, path: artifact.path, state: "B", verified: false, bounceFired: false,
                    writeAttempted: false, error: nil,
                    reason: exporting == nil
                        ? "logic_unreadable: whether Logic still exports could not be read. Nothing was started."
                        : "still_exporting: Logic is still exporting. Nothing was started; call again when it is done.",
                    evidence: nil
                ), for: artifact)
            }
            return RunProject(
                index: project.index, projectPath: project.projectPath, displayName: project.displayName,
                observedProjectPath: nil, identityVerified: false, opened: false, artifacts: arts
            )
        }

        // (3a-pre) audit P2 #18 — dialog preflight for the per-project batch open.
        // The dispatcher checks once before the batch, but a modal (a prior
        // project's save/bounce sheet, a crash dialog) can appear mid-batch;
        // driving `project.open` through it is unsafe. Fail closed for every
        // pending artifact instead — mirrors the project_invalid / open_failed
        // fail-closed shape below.
        if options.dialogPresent() {
            let arts = zip(project.expectedArtifacts, preflightArtifacts).flatMap { pair -> [RunArtifact] in
                let (artifact, preflight) = pair
                if let preflight { return subjectScopedArtifacts(preflight, for: artifact) }
                return subjectScopedArtifacts(
                    failedArtifact(
                        artifact,
                        error: "blocking_dialog_present: refused project.open while a modal Logic dialog/sheet is present"
                    ),
                    for: artifact
                )
            }
            return RunProject(
                index: project.index,
                projectPath: project.projectPath,
                displayName: project.displayName,
                observedProjectPath: nil,
                identityVerified: false,
                opened: false,
                artifacts: arts
            )
        }

        // (3a) Open the project, unless it is open already: it need not be in front.
        // #389 known residual (accepted, not fixed): this notify fires BEFORE the
        // open route, so an export boundary is still intent — not observation —
        // if that route dispatches no channel. The arm/commit seam covers routed
        // dispatcher writes, not this injected callback.
        guard await firstWriteNotifier.notify() else {
            let arts = zip(project.expectedArtifacts, preflightArtifacts).flatMap { pair -> [RunArtifact] in
                let (artifact, preflight) = pair
                if let preflight { return subjectScopedArtifacts(preflight, for: artifact) }
                return subjectScopedArtifacts(
                    failedArtifact(artifact, error: "deadline_won_before_project_open"),
                    for: artifact
                )
            }
            return RunProject(
                index: project.index,
                projectPath: project.projectPath,
                displayName: project.displayName,
                observedProjectPath: nil,
                identityVerified: false,
                opened: false,
                artifacts: arts
            )
        }
        func planned(_ observed: String?) -> Bool {
            observed.map { AppleScriptChannel.projectPathsMatch(project.projectPath, $0) } ?? false
        }
        var observedPath = await options.identityReadback(project.projectPath)
        let openResult = planned(observedPath)
            ? nil : await router.route(operation: "project.open", params: ["path": project.projectPath])
        if let openResult, !openResult.isSuccess {
            let arts = zip(project.expectedArtifacts, preflightArtifacts).flatMap { pair -> [RunArtifact] in
                let (artifact, preflight) = pair
                if let preflight { return subjectScopedArtifacts(preflight, for: artifact) }
                return subjectScopedArtifacts(
                    failedArtifact(artifact, error: "open_failed: \(openResult.message)"),
                    for: artifact
                )
            }
            return RunProject(
                index: project.index,
                projectPath: project.projectPath,
                displayName: project.displayName,
                observedProjectPath: nil,
                identityVerified: false,
                opened: false,
                artifacts: arts
            )
        }

        // (3b) The planned project must be among Logic's open projects, by its
        // path; which one is in front does not matter here.
        if openResult != nil { observedPath = await options.identityReadback(project.projectPath) }
        guard planned(observedPath) else {
            let arts = zip(project.expectedArtifacts, preflightArtifacts).flatMap { pair -> [RunArtifact] in
                let (artifact, preflight) = pair
                if let preflight { return subjectScopedArtifacts(preflight, for: artifact) }
                return subjectScopedArtifacts(
                    failedArtifact(
                        artifact,
                        error: observedPath == nil
                            ? "project_identity_mismatch: Logic does not show the planned project as open"
                            : "project_identity_mismatch: observed=\(observedPath ?? "")"
                    ),
                    for: artifact
                )
            }
            return RunProject(
                index: project.index,
                projectPath: project.projectPath,
                displayName: project.displayName,
                observedProjectPath: observedPath,
                identityVerified: false,
                opened: true,
                artifacts: arts
            )
        }

        // (3c) Per-artifact production.
        var arts: [RunArtifact] = []
        for (artifact, preflight) in zip(project.expectedArtifacts, preflightArtifacts) {
            if let preflight {
                arts.append(contentsOf: subjectScopedArtifacts(preflight, for: artifact))
                continue
            }
            let produced = await produceArtifacts(
                artifact: artifact,
                project: project,
                plan: plan,
                options: options
            )
            arts.append(contentsOf: produced)
        }

        return RunProject(
            index: project.index,
            projectPath: project.projectPath,
            displayName: project.displayName,
            observedProjectPath: observedPath,
            identityVerified: true,
            opened: true,
            artifacts: arts
        )
    }

    private actor FirstWriteNotifier {
        private let action: @Sendable () async -> Bool
        private var authorization: Bool?

        init(action: @escaping @Sendable () async -> Bool) {
            self.action = action
        }

        func notify() async -> Bool {
            if let authorization { return authorization }
            let result = await action()
            authorization = result
            return result
        }
    }
}
