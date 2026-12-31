import Foundation
import MCP

struct ProjectDispatcher: OperationTraceDispatching {
    // Keeps dispatcher cases auditable against the registry so fallback cannot bypass strict validation.
    static let handledCommands: Set<String> = OperationRegistry.commands(for: .logicProject)
    /// `plan_session_repair`'s refusal when the cache holds a project with no bound file path.
    /// One spelling shared with the qualification classifier that matches it exactly.
    static let planSessionRepairUnboundProjectHint =
        "planning reads a retained inspection, and the current project has no bound file path, so none of its inspections is retained; save the project and inspect again"
    /// #1688: what `organize_plan` needs from its inspection, shared with the listing text.
    static let organizePlanInspectionHint =
        "organize_plan needs an inspect_session report with allow_ui_navigation true and the tracks, strips and associations domains: a clean, saved flat project can also use tracks and associations alone"
    /// A stem plan may only reuse a recent, complete project/track/region
    /// snapshot. The scanner is deliberately cache-only: dry-run planning
    /// does not open a requested project merely to manufacture subjects.
    private static let stemSubjectInventoryMaximumAge: TimeInterval = 10

    struct LifecycleExecution: Sendable {
        let executionError: String?
        let timedOut: Bool
        let terminationStatus: Int32
        let stderrOutput: String
    }

    static let tool = commandTool(
        name: "logic_project",
        description: "Project lifecycle + read-only project state in Logic Pro. Commands: new, open, save, save_as, close, bounce, is_running, launch, quit, get_regions, export_plan, export_run, export_resume, audit, cleanup_plan, inspect_session, plan_session_repair, apply_session_repair, cleanup_apply, organize_plan, offline_read, offline_edit, set_tempo_event, tempo_mode. Params: tempo_mode -> {} reads Smart Tempo in Project Settings or { mode: keep|adapt|automatic, confirmed: true } changes it and returns inverse parameters after reopening the page. Requires stopped transport. The command closes settings it opened; set_tempo_event -> { generation: latest logic://tempo/map token (60 seconds), path: project_file_path, events: data.events from logic://tempo/map, position: exact raw row position, bpm: number 5-990 at 0.001 BPM steps, confirmed: true } requires the same open Tempo List and returns inverse parameters; offline_read -> { path: absolute .logicx } reads a closed project file without Logic: in-use mixer channels by label (fader_db, pan -64..63, mute, solo), the constant tempo, the tempo map, markers (name, tick), and MIDI regions with their notes, slot and placements (container, entry_tick, length or null when open-ended, track_object), the time signatures, the Flex Pitch notes of audio regions (detected and edited pitch, gain, vibrato, drift, formant), and the automation of every track (channel, source track or region, and per lane the parameter, slot, plug-in, unit and points with bar, tick, value and raw); with midi_region (a unique region name) and midi_destination (a new absolute .mid path) it instead writes that region's notes as a format-0 SMF, PPQ 960, tick 0 at the region start, and succeeds only when the file reads back note for note; offline_edit -> { source: absolute .logicx saved by the current Logic, destination?: new absolute .logicx the tool creates (the default way), owned?: true (replace source once a copy with the edit is verified, the previous source staying beside it as backup; only for a project an earlier offline_edit created as its destination), edits: [{ field: fader_db|pan|mute|solo, channel: mixer label such as \"Inst 1\", value } | { field: tempo, value: bpm } (a project with one constant tempo) | { field: transpose|velocity, region: unique MIDI region name, value } | { field: marker_tick, marker: unique marker name or \"#N\" (Nth in time order), value: tick (bar 1 = 38400, 960 per quarter; it must stay between its neighbours) } | { field: marker_name, marker, value: new name (printable ASCII, no braces or backslashes) } | { field: marker_delete, marker } | { field: track_name, channel, value } | { field: track_color, channel, value: palette index 0-255 } | { field: output, channel, value: a Bus N, Output N-M or Aux N label } | { field: input, channel, value: an Input N or Input N-M label, a Bus N on an aux, or none } | { field: send_level, channel, slot: 1-3, value: dB or \"-inf\" } | { field: send_destination, channel, slot: 1-3, value: bus number, which must feed an aux } | { field: send_add, channel, value: bus number, level_db?, mode?, bypass? } | { field: send_remove, channel, slot } | { field: send_mode, channel, slot, value: post pan, post fader or pre fader } | { field: track_sort, channel, before | after: channel label } | { field: plugin_insert, channel, slot?, value: plug-in name, donor_project?, donor_channel?, donor_slot? or donor_cst?: absolute .cst Logic saved at the project's version } | { field: plugin_replace, channel, slot, value, donor_*? } | { field: plugin_remove, channel, slot } | { field: track_create, value: audio or instrument, after: channel label, name } | { field: track_duplicate, channel, name? } | { field: track_stack, value: stack name, members: [channel labels], stack?: folder (default) or summing (an Aux fed from a free bus; the members' outputs go to that bus) } | { field: instrument, channel, value: instrument name, donor_*? } | track automation, where a place is bar (bar 1 is the start), tick or marker and a range is from_bar and to_bar (or from_tick/to_tick, from_marker/to_marker), parameter is volume, pan, mute, solo or volume_relative, or with slot (insert 1-15) the plug-in's parameter name or number, and values are in the unit offline_read gives (volume in dB or \"-inf\", pan -64..63, a measured plug-in parameter in its own unit, others 0..1), or the file's own numbers with unit: raw: { field: automation_set, channel, parameter, slot?, points: [{ bar, value }], interpolation?: line|step } replaces the lane (two different volume levels default to a line; step holds each value until the next point) | { field: automation_add|automation_change, channel, parameter, slot?, bar, value } | { field: automation_delete, channel, parameter, slot?, bar } | { field: automation_clear, channel, parameter, slot?, range? } | { field: automation_fade, channel, parameter, slot?, range, from_value?, to_value } | { field: automation_trim, channel or target_ref from offline_read, parameter, slot?, by, range or marker (every matching section), omit both for whole lane } batch one edit per track, trim-only success returns inverse_edits | { field: notes, region: unique name or \"#N\", range?, pitch_from?, pitch_to?, velocity_from?, velocity_to?, midi_channel?, change: { velocity|velocity_by|velocity_scale, pitch|pitch_by, move_ticks, quantize_ticks, length_ticks|length_by|length_scale } or { delete: true } } changes only the notes that start in the range and match | { field: tempo_delete, point: number of a tempo event after the first } | { field: flex_notes, region: audio region name or \"#N\", note?: its number, range?, pitch_from?, pitch_to?, change: { pitch|pitch_by|correction_percent, gain_db, vibrato_percent, drift_in, drift_out, formant } or { reset: true } } on a track whose Flex Pitch analysis Logic has saved | { field: flex_move, region, note, by_ticks } (keeps neighbouring notes in place, requires room between notes) | { field: flex_resize, region, note, start_by_ticks | end_by_ticks } | { field: flex_split, region, note, bar | tick | marker } | { field: flex_merge, region, note } (with the note after it if touching or separated by silence)], confirmed: true } edits bytes Logic itself saved in place and adds only blocks copied from ones Logic wrote, apart from automation points (one fixed 16-byte line each), and refuses while Logic has any document open, for a file format other than the current Logic's, or when the installed Logic is not Logic 13 (version_gate names the file's Logic: format 2513 is 12.3.1, 2514 is 13.0). mode?: edit (default) | save_as { source, destination } copies a closed project | new { source: the template, an absolute .logicx Logic saved or a name in ~/Music/Audio Music Apps/Project Templates, destination } makes a project from a template | session_repair { source, destination, repair_plan: the object plan_session_repair returned } applies the plan's name, bus input, bus send and output steps to a copy, refusing the whole plan when its digest does not match, it has open questions, or any step (Mixer visibility, sort, aux creation, a non-live block) cannot be written offline; with organize_plan too, both go into one copy | organize { source, destination, organize_plan: the apply.organize_plan object organize_plan { path } returned } writes that plan's names, colors, order and folder stacks to a copy; a changed file or other options are refused as stale_snapshot, and organize in the answer lists the steps and the track list read from the file Logic saved; each mode is proven by the same two round trips. It reports State A only after two round trips in which Logic opens the edited project, the live tempo read matches (when tempo was edited), Logic saves and closes it, and the saved file reads back every edited value; otherwise State C readback_mismatch, with an owned project left as it was (project_unchanged true, the edited copy named in copy), State C stale_snapshot when somebody saved the owned project meanwhile (that save stays, nothing is deleted), or State C document_left_open when Logic still holds the copy; open -> { path: String }; save_as -> { path: String }; save -> { path?: absolute .logicx, project_ref?: prj_... } saves the project meant, once, also when another one is in front: the named one, else the one this session last opened or read; one that is not open, or an unreadable list of open projects, is refused with nothing sent and open_projects in the answer; State A when the file is newer and Logic shows no unsaved changes; close -> { path?, project_ref?, saving?: \"yes\"|\"no\" } closes that project once under the same rule and is State A when it is no longer open; with unsaved changes it is refused unless saving is given; a new project never saved under a name is refused by save, close and quit unless saving is no, because Logic deletes its file on closing: use save_as first; quit -> { saving?: \"yes\"|\"no\" } is refused while any open project has unsaved changes unless saving is given, which then applies to all of them; for all three, State B means the outcome is unknown and nothing is sent again; bounce -> { output_dir: absolute existing folder, filename: String, file_type: wav|aiff|caf, bit_depth: 16|24|32f, sample_rate: 44100|48000|88200|96000|176400|192000, range?: project|cycle (default project), overwrite?: refuse|replace|unique (default refuse; refuse answers State C artifact_exists before any dialog; unique names \"<filename> 2\"), timeout_seconds?: 5-270 (default 240) } writes PCM through the Bounce dialog and returns the absolute path with file_type, bit_depth, sample_rate, channel_count, frame_count and duration_seconds read from the written file header (State A only when they match the request, else State B); a timeout answers State C bounce_timed_out, reports whether the dialog cancel was observed, and removes only files this request created. Bounce reports the metronome state because an enabled click is recorded in the file. launch -> {}; get_regions -> {} (returns { regions: [{ name, trackIndex, startBar, endBar, kind, rawHelp }], complete, scope, reason, returned_count }; Logic AX currently reports scope=visible_arrange_area and complete=false); export_plan -> { projects: [absolute .logicx], output_root: String, artifacts?: [bounce|stem|preview|variant], collision_policy?: fail_if_exists|skip_existing } dry-run only. Stem is narrower than the generic projects shape: it refuses unless exactly one currently scanned project has a fresh complete region inventory proving its populated tracks, and output_root is an existing directory; the Export panel must also expose that folder in its browser at execution. Stem filenames and output format are late-bound and unpromised. fail_if_exists examines only top-level non-directory entries with suffix wav|wave|aif|aiff|aifc|m4a|mp3, and it refuses if enumeration fails; skip_existing is refused for stem. export_run -> { ...same as export_plan, confirmed: Bool } GUARDED execution (re-plans, opens, verifies project identity by readback, drives the stem Export panel or bounces as appropriate, analyzes before/after-observed eligible stem outputs without guessing filename-to-track associations, records logic_pro_mcp_export_run.v1 with HC State A/B/C; never overwrites under fail_if_exists); export_resume -> { ...same as export_run } idempotent resume for known-path artifacts; it refuses stem runs because Logic assigns filenames only after export; audit -> read-only project/session audit JSON; cleanup_plan -> read-only serializable cleanup plan JSON; inspect_session -> { scope?: \"whole_project\"|\"selection\", domains?: [tracks|strips|associations|hierarchy|routing|color], allow_ui_navigation?: Bool, project_ref?: String, snapshot_id?: String } read-only logic_pro_mcp_session_population.v1 JSON from a request-owned fresh read of the currently exposed Arrange rail and Mixer, with optional owned Mixer reveal and nested stack exposure/restoration: every requested domain carries coverage complete|partial|unavailable|unstable plus reasons, tracks/strips rows come with witnesses, and unread data is reported as unread rather than absent. A fresh report has an opaque snapshot_id. snapshot_retention reports whether its observed project bundle path permits retention; an unbound project remains readable but retained=false (project_identity_unobserved) and its ID cannot be looked up. Bound reports are retained for 600 seconds, with at most 8 reports of at most 2 MiB each in this process-local cache. snapshot_id alone returns the original report bytes and original capture interval, not a fresh observation; expired, evicted, cross-session or changed-project handles fail stale_snapshot without regenerating. Lookup cannot combine project_ref or override scope/domains/navigation. Failed requested reads never borrow older cached rows. Missing windows yield unavailable without AX acquisition, text editing prevents unsafe AXHelp reads, and unstable live observations cannot serve as current repair baselines. Global hidden/stacked/virtualized population remains incomplete. allow_ui_navigation=true permits project/window-bound Mixer reveal through the existing View menu and temporary exposure through held stack disclosures. When associations are requested and no presentation exposure was needed, held exclusive selection and verified restoration of the original selection/focus can produce partial association pairs with current issued track and Mixer references; names and ordinals never establish a pair. These actions require retained physical-target, project/window, focus and operation ownership, with conditional reverse restoration and no global keys or activation. Acquired membership does not infer parent/depth; native restoration and complete population remain unqualified. UI effects and restoration/conflicts are reported separately; cache-only callers cannot navigate. Hidden/stacked/virtualized traversal remains incomplete; plan_session_repair -> { snapshot_id: String, policy: finite session intent object, names?: [{ target: declared handle, name: String }] } creates a read-only retained canonical draft; { plan_id: String, digest?: String } retrieves original bytes. Unknown intent is refused, unavailable exact-target and preservation adapters block tasks, and planning writes nothing. Plans expire with their baseline and are not write authority; apply_session_repair -> { plan_id: String, digest: String, confirmed: true, idempotency_key: String } revalidates the exact retained canonical plan, digest, project and captured target/footprint authority before scheduling supported work through the existing Saga executor. The canonical preview describes executable tasks, unchanged goals and unsupported scope; it is not current write authority. Known-invalid complete plans refuse before writes; later lost custody or failed final verification stops dependent work and uses only actual owned inverses, reporting residuals. Already-satisfied goals require fresh independent observation and do not manufacture setter effects or inverse permission. saga_status and saga_cancel use the same idempotency key and session journal. Duplicate keys replay a retained historical outcome without a new read or write; detailed-outcome eviction does not permit reexecution, and restart does not recover old plans. Caller-supplied steps, serialized observations and approval claims never supply native authority. Native qualification and complete scenario coverage remain separately scoped; cleanup_apply -> { step_id: String, confirmed: Bool, names?: [String] (exact names aligned to the step's target track indices) | \"newA,newB\" (legacy CSV) | new_name?: String (single target) } executes ONE supported mutating cleanup-plan step (currently rename_* only) through the existing track.rename path so it inherits AX readback + Honest Contract State A/B/C. Fails closed (State C) when confirmed!=true, the step is unknown/unsupported/non-mutating, the audit shows stale/occluded inventory or a track readback gap, or rename names are missing/mismatched. Deletion steps are unsupported by construction and are always refused; organize_plan -> { detail?: \"changes\" to omit unchanged rows, capture_current: true (temporarily selects tracks and restores selection), or snapshot_id: String (from inspect_session with allow_ui_navigation: true and tracks, strips and associations, or tracks and associations for a clean saved project), exclude?: [track references], group_colors?: {group: palette name or 1-96}, group_order?: [groups except other], overrides?: [{ target_ref: trk_..., color?: palette name or 1-96, group?: vocals|drums|bass|guitars|keys|orchestral|synths|fx|other, name?: String }] } previews without writing. Unproven track types are excluded as track_type_unverified. The plan uses group overrides, file evidence and final name keywords in ten languages (each row records its signal; default names stay unclassified and the unclassified ratio is reported), and returns rename, color and move steps with their target_ref. Master/Output, Aux, Bus and stack headers are preserved. The apply request is bound to live_plan. If copy_only contains deferred steps, set confirmed:true only after approving the live subset. Include color in inspect_session to approve palette saves. Explicit names apply even without automatic cleanup. Confirming a color plan approves the saves described in live_plan.save_scope, including the final organized document. Logic can sort by track name and gather members into folder or summing stacks. Arbitrary positions are deferred to #969. Use copy_call only on the unchanged closed source. A stale or unknown snapshot is refused. On a saved, closed project: organize_plan -> { path: absolute .logicx, exclude?: [channel labels], group_colors?, group_order?, overrides?: [{ channel: mixer label such as \"Audio 3\", group?, name?, color?: palette index 0-255 or red|orange|yellow|green|cyan|blue|purple|pink }], order?: [channel labels in the wanted order; under each parent they take the places they hold now], steps?: any of name|color|order|stack (default all), stack_type?: folder (default)|summing } plans everything on the file and writes nothing: steps (with possible and a reason when one cannot be written), result (the whole track list after them), left_alone (tracks it does not know or keeps, with the reason) and apply, the parameters for offline_edit; add a destination and confirmed: true; others -> {}.",
        commandDescription: "Project command to execute"
    )

    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache,
        targetRegistry: TargetRegistry? = nil,
        // Single source of truth — use ProcessUtils.isLogicProRunning everywhere
        // (NSRunningApplication-based with multi-fallback). Removed prior OR with
        // PermissionChecker.checkAutomationState() == .granted because permission
        // grant ≠ Logic actually running, and the OR caused state inconsistency
        // vs `system.health` and `transport.toggle_cycle` which use ProcessUtils only.
        isLogicProRunning: () -> Bool = { ProcessUtils.isLogicProRunning },
        executeLifecycleScript: (String) async -> LifecycleExecution = { script in
            await executeAppleScript(script)
        },
        sleep: (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) },
        dialogPresent: @escaping @Sendable () -> Bool = { false },
        // #427 follow-up: the authoritative blocking-dialog signal the transport
        // preflight fails closed on (`preflight_blocking_dialog`). Threaded into
        // the read-only `audit` so a modal present at audit time surfaces as an
        // export-readiness blocker instead of a false green. Defaults to the same
        // live source the transport path uses; tests inject a fixture.
        blockingDialogInfo: @escaping @Sendable () -> AXLogicProElements.BlockingDialogInfo? = { AXLogicProElements.blockingDialogInfo() },
        /// Where the front project's path and MetaData.plist come from, for every command here. Inert
        /// unless given, so that only a server wired to Logic asks Logic for a path.
        projectFileReader: LogicProjectFileReader.Runtime = .unavailable,
        // #27 Phase 2 — injectable export-execution seams (identity readback,
        // audio analysis, file polling). Defaults to the live wiring; tests
        // inject fakes so the guarded state machine is unit-testable headless.
        exportOptions: ProjectExportExecutor.Options = .live(),
        acquireSessionPopulation: (@Sendable (SessionPopulationObservation.Request) async throws -> SessionPopulationObservation.Capture)? = nil,
        colorReader: SavedTrackColor.Reader = .live,
        applySessionRepair: (@Sendable (ApprovedSessionRepair.ApplyRequest) async -> CallTool.Result)? = nil,
        offlineSession: OfflineProjectEditor.Session? = nil
    ) async -> CallTool.Result {
        // A cancelled fresh inspection must not resolve, issue or retain a replacement
        // capture. Historical lookup remains a lookup of the original immutable bytes.
        if command == "inspect_session", params["snapshot_id"] == nil, Task.isCancelled {
            return toolStateCResult(.cancelled,
                hint: "Session inspection was cancelled before acquisition; no report was generated.",
                extras: ["write_attempted": false, "navigation_performed": false])
        }
        if let projectFailure = await TargetRefResolver.validateProjectReference(
            params,
            targetRegistry: targetRegistry,
            operation: "project.\(command)"
        ) {
            return projectFailure
        }

        func destructiveConfirmation(for command: String) -> (confirmed: Bool, error: CallTool.Result?) {
            switch strictBoolParam(params, "confirmed") {
            case .missing:
                return (false, nil)
            case .value(let confirmed):
                return (confirmed, nil)
            case .invalid(let hint):
                audit(command, phase: .rejected, reason: "invalid confirmed")
                return (
                    false,
                    toolInvalidParamsResult("\(command) \(hint)")
                )
            }
        }

        // H-1 (2026-05-08 enterprise review): pre-fix this dispatcher logged
        // `[AUDIT] project.<command> executed` BEFORE param validation,
        // BEFORE the destructive-confirmation gate, and BEFORE the route
        // actually fired. Enterprise audit trails treated rejected calls
        // (e.g. `project.open` with empty path) as if they had run, which
        // both inflated the audit volume and hid genuine failures behind
        // identical log lines.
        //
        // The fix splits the audit signal into three distinct phases that
        // a SIEM can filter on:
        //   - `rejected` — validation refused the call before any side effect
        //   - `confirmation_required` — destructive policy returned the
        //     confirmation envelope; no route was attempted
        //   - `executed` — the underlying route was invoked (success or
        //     hard failure) and any side effect has either landed or been
        //     reported back from the channel
        //
        // Helpers below are intentionally inlined per-case rather than
        // wrapped in a single function so the log is always paired with
        // the immediately-following return — refactors that move the
        // return without moving the audit call would surface as a diff
        // anomaly during review.

        switch command {
        case "export_plan":
            do {
                let stemSubjects = await stemSubjectInventory(params: params, cache: cache)
                let plan = try ProjectExportPlanner.plan(
                    params: params,
                    stemSubjects: stemSubjects
                )
                // PR99-C5 / C2-nit (HC): use the throwing encoder so an encode
                // failure fails closed (isError=true) via the catch below instead
                // of returning an error-shaped, non-manifest body as a success.
                return toolTextResult(try encodeJSONStrict(plan, compact: true))
            } catch {
                audit(command, phase: .rejected, reason: "invalid export plan")
                return toolInvalidParamsResult(
                    "export_plan invalid_params: \(error)",
                    extras: ["operation": "project.export_plan"]
                )
            }

        case "export_run", "export_resume":
            // #27 Phase 2 — GUARDED EXECUTION. Validate the plan inputs first so
            // a malformed request fails closed with `invalid_params` (rejected,
            // no mutation) exactly like export_plan, instead of reaching the
            // executor. The executor then re-runs the planner itself for the
            // authoritative manifest — the dispatcher's call is purely the
            // caller-input gate.
            // While Logic exports, its tracks do not read and nothing may be started.
            if exportOptions.isExporting() == true {
                audit(command, phase: .rejected, reason: "Logic is exporting")
                return toolTextResult(ExportRun.stillExporting(operation: "project.\(command)"))
            }
            let stemSubjects = await stemSubjectInventory(params: params, cache: cache)
            do {
                _ = try ProjectExportPlanner.plan(
                    params: params,
                    stemSubjects: stemSubjects
                )
            } catch {
                audit(command, phase: .rejected, reason: "invalid export plan")
                return toolInvalidParamsResult(
                    "\(command) invalid_params: \(error)",
                    extras: ["operation": "project.\(command)"]
                )
            }
            let traceID = await startTraceIfEnabled(command: command)
            let gate = DialogGate(dialogPresent)
            if gate.blocked() {
                audit(command, phase: .rejected, reason: "blocking dialog")
                return await finalizeTrace(
                    gate.refusal(operation: "project.\(command)"),
                    traceID: traceID
                )
            }
            let confirmation = strictBoolParam(params, "confirmed")
            if case .invalid(let hint) = confirmation {
                audit(command, phase: .rejected, reason: "invalid confirmed")
                return await finalizeTrace(toolInvalidParamsResult(
                    "\(command) \(hint)",
                    extras: ["operation": "project.\(command)"]
                ), traceID: traceID)
            }
            var tracedExportOptions = exportOptions
            let existingFirstWrite = tracedExportOptions.onFirstWrite
            tracedExportOptions.onFirstWrite = {
                guard await existingFirstWrite() else { return false }
                return await recordWriteBoundary(
                    traceID,
                    deadlineStage: "project_export_first_write"
                )
            }
            let run: ProjectExportExecutor.RunResult
            switch confirmation {
            case .invalid:
                return await finalizeTrace(toolInvalidParamsResult(
                    "\(command) 'confirmed' must be a literal boolean true or false",
                    extras: ["operation": "project.\(command)"]
                ), traceID: traceID)
            case .missing, .value(false):
                audit(command, phase: .confirmationRequired)
                run = await ProjectExportExecutor.run(
                    params: params,
                    router: router,
                    resume: command == "export_resume",
                    options: tracedExportOptions,
                    stemSubjects: stemSubjects
                )
            case .value(true):
                audit(command, phase: .executed)
                run = await ProjectExportExecutor.run(
                    params: params,
                    router: router,
                    resume: command == "export_resume",
                    options: tracedExportOptions,
                    stemSubjects: stemSubjects
                )
            }
            // Lifecycle cache invalidation: a guarded run opens projects, so the
            // cache may now reflect the LAST opened project. Clear it on any run
            // that actually opened something, matching open/close semantics.
            if let opened = run.projects.last(where: { $0.opened }) {
                await cache.setSessionProject(opened.projectPath)
                await invalidateProjectState(cache: cache, targetRegistry: targetRegistry)
            }
            do {
                // HC truthfulness: a run that produced ZERO verified artifacts and
                // had failures (or the confirmation gate) is isError=true on the
                // wire so a client never reads a failed/blocked run as success.
                let body = try encodeJSONStrict(run, compact: true)
                let isError = run.status == "failed" || run.status == "confirmation_required"
                return await finalizeTrace(
                    toolTextResult(body, isError: isError),
                    traceID: traceID
                )
            } catch {
                return await finalizeTrace(toolTextResult(
                    "{\"success\":false,\"error\":\"\(command) encode failed: \(jsonStringEscape(error.localizedDescription))\"}",
                    isError: true
                ), traceID: traceID)
            }

        case "new":
            let traceID = await startTraceIfEnabled(command: command)
            let gate = DialogGate(dialogPresent)
            if gate.blocked() {
                audit(command, phase: .rejected, reason: "blocking dialog")
                return await finalizeTrace(
                    gate.refusal(operation: "project.new"),
                    traceID: traceID
                )
            }
            audit(command, phase: .executed)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "project.new")
            }
            // v3.1.2 (P0-3) — clear cache on lifecycle success so the next
            // resource read / name-based routing decision sees the fresh
            // project's tracks instead of the previous project's stale list.
            // Without this, `cache.getTracks()` returned 38 tracks for over
            // a minute after `project.new` (live-witnessed); the StatePoller
            // takes up to 3s to overwrite, and resource consumers assumed
            // the data was current. clearProjectState() is idempotent and
            // mutation-free on actor state — safe to call on every success
            // even if the poller would have caught up eventually.
            await invalidateOnSuccess(command: command, result: result, cache: cache, targetRegistry: targetRegistry)
            if result.isSuccess { await cache.setSessionProject(envelopeString(result, "document_path")) }
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        case "open":
            let path = stringParam(params, "path")
            guard !path.isEmpty else {
                audit(command, phase: .rejected, reason: "missing path")
                return toolInvalidParamsResult(
                    "open requires 'path' param",
                    extras: ["operation": "project.open"]
                )
            }
            guard AppleScriptSafety.isValidProjectPath(path, requireExisting: true) else {
                audit(command, phase: .rejected, reason: "invalid path")
                return toolInvalidParamsResult(
                    "open requires an existing absolute .logicx project path",
                    extras: ["operation": "project.open"]
                )
            }
            let traceID = await startTraceIfEnabled(command: command)
            let confirmation = destructiveConfirmation(for: command)
            if let error = confirmation.error {
                return await finalizeTrace(error, traceID: traceID)
            }
            if !confirmation.confirmed, let response = DestructivePolicy.confirmationResponse(command: command) {
                audit(command, phase: .confirmationRequired)
                return await finalizeTrace(toolTextResult(response, isError: true), traceID: traceID)
            }
            let gate = DialogGate(dialogPresent)
            if gate.blocked() {
                audit(command, phase: .rejected, reason: "blocking dialog")
                return await finalizeTrace(
                    gate.refusal(operation: "project.open"),
                    traceID: traceID
                )
            }
            audit(command, phase: .executed)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(
                    operation: "project.open",
                    params: ["path": path]
                )
            }
            if result.isSuccess { await cache.setSessionProject(path) }
            // v3.1.2 (P0-3) — same cache stale-after-lifecycle bug as `new`.
            await invalidateOnSuccess(command: command, result: result, cache: cache, targetRegistry: targetRegistry)
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        case "save":
            let project: [String: String]
            switch await meantProject(command, params, cache: cache, targetRegistry: targetRegistry) {
            case .failure(let refusal): return refusal.result
            case .success(let named): project = named
            }
            let traceID = await startTraceIfEnabled(command: command)
            let gate = DialogGate(dialogPresent)
            if gate.blocked() {
                audit(command, phase: .rejected, reason: "blocking dialog")
                return await finalizeTrace(
                    gate.refusal(operation: "project.save"),
                    traceID: traceID
                )
            }
            audit(command, phase: .executed)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "project.save", params: project)
            }
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        case "save_as":
            let path = stringParam(params, "path")
            guard !path.isEmpty else {
                audit(command, phase: .rejected, reason: "missing path")
                return toolInvalidParamsResult(
                    "save_as requires 'path' param",
                    extras: ["operation": "project.save_as"]
                )
            }
            guard AppleScriptSafety.isValidProjectPath(path, requireExisting: false) else {
                audit(command, phase: .rejected, reason: "invalid path")
                return toolInvalidParamsResult(
                    "save_as requires an absolute .logicx project path",
                    extras: ["operation": "project.save_as"]
                )
            }
            let traceID = await startTraceIfEnabled(command: command)
            let confirmation = destructiveConfirmation(for: command)
            if let error = confirmation.error {
                return await finalizeTrace(error, traceID: traceID)
            }
            if !confirmation.confirmed, let response = DestructivePolicy.confirmationResponse(command: command) {
                audit(command, phase: .confirmationRequired)
                return await finalizeTrace(toolTextResult(response, isError: true), traceID: traceID)
            }
            let gate = DialogGate(dialogPresent)
            if gate.blocked() {
                audit(command, phase: .rejected, reason: "blocking dialog")
                return await finalizeTrace(
                    gate.refusal(operation: "project.save_as"),
                    traceID: traceID
                )
            }
            audit(command, phase: .executed)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(
                    operation: "project.save_as",
                    params: ["path": path]
                )
            }
            if result.isSuccess { await cache.setSessionProject(envelopeString(result, "observed") ?? path) }
            if FeatureFlags.adr002TargetRef {
                await invalidateOnSuccess(command: command, result: result, cache: cache, targetRegistry: targetRegistry)
            }
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        case "close":
            var channelParams: [String: String]
            switch await meantProject(command, params, cache: cache, targetRegistry: targetRegistry) {
            case .failure(let refusal): return refusal.result
            case .success(let named): channelParams = named
            }
            if let refusal = addSaving(command, params, to: &channelParams) { return refusal }
            let traceID = await startTraceIfEnabled(command: command)
            let confirmation = destructiveConfirmation(for: command)
            if let error = confirmation.error {
                return await finalizeTrace(error, traceID: traceID)
            }
            if !confirmation.confirmed, let response = DestructivePolicy.confirmationResponse(command: command) {
                audit(command, phase: .confirmationRequired)
                return await finalizeTrace(toolTextResult(response, isError: true), traceID: traceID)
            }
            let gate = DialogGate(dialogPresent)
            if gate.blocked() {
                audit(command, phase: .rejected, reason: "blocking dialog")
                return await finalizeTrace(
                    gate.refusal(operation: "project.close"),
                    traceID: traceID
                )
            }
            audit(command, phase: .executed)
            let closeParams = channelParams
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "project.close", params: closeParams)
            }
            // v3.1.2 (P0-3) — closing the project leaves the cache stuffed
            // with the just-closed tracks/regions/markers. Clear so resource
            // reads honestly reflect "no project" until the next open.
            await invalidateOnSuccess(command: command, result: result, cache: cache, targetRegistry: targetRegistry)
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        case "bounce":
            // #1695: an explicit PCM contract. Parameter and overwrite refusals happen before any
            // dialog opens; the result's PCM properties are read from the file header.
            let project: String
            switch await meantProject(command, params, cache: cache, targetRegistry: targetRegistry) {
            case .failure(let refusal): return refusal.result
            case .success(let named): project = named["path"] ?? ""
            }
            let traceID = await startTraceIfEnabled(command: command)
            if case .success = ProjectBounce.parse(params) {
                if exportOptions.isExporting() == true {
                    audit(command, phase: .rejected, reason: "Logic is exporting")
                    return await finalizeTrace(toolTextResult(ExportRun.stillExporting(operation: "project.bounce")), traceID: traceID)
                }
                if dialogPresent() {
                    audit(command, phase: .rejected, reason: "blocking dialog")
                    return await finalizeTrace(blockingLogicDialogResult(operation: "project.bounce"), traceID: traceID)
                }
            }
            // The one press is behind this boundary, so an outer timeout after it cannot report write_attempted=false.
            let result = await ProjectBounce.run(params: params, project: project) { channelParams in
                await withWriteBoundaryArmed(traceID) { await router.route(operation: "project.bounce", params: channelParams) }
            }
            audit(command, phase: result.isSuccess ? .executed : .rejected, reason: result.isSuccess ? nil : "bounce failed")
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        case "is_running":
            return toolTextResult(isLogicProRunning() ? "true" : "false")

        case "get_regions":
            // Read-only arrange-area inspection. Necessary for programmatic
            // verification of record_sequence region placement — without this
            // the only feedback loop was visual screenshots.
            let observedProject = await cache.currentProjectIdentity()
            let result = await router.route(operation: "region.get_regions")
            await refreshRegionCache(
                from: result,
                cache: cache,
                ifCurrent: observedProject
            )
            return toolTextResult(result)

        case "audit":
            let report = await ProjectSessionAudit.buildAudit(
                cache: cache,
                fileReader: projectFileReader,
                blockingDialogButtons: blockingDialogInfo().map(\.buttonTitles)
            )
            do {
                return toolTextResult(try encodeJSONStrict(report, compact: true))
            } catch {
                // Honest Contract: a serialization failure must NOT be returned
                // as a success-shaped body. Fail loud with isError=true.
                return toolTextResult(
                    "{\"error\":\"audit encode failed: \(jsonStringEscape(error.localizedDescription))\"}",
                    isError: true
                )
            }

        case "inspect_session":
            if let supplied = params["snapshot_id"] {
                guard case .string(let id) = supplied, !id.isEmpty,
                      !["scope", "domains", "allow_ui_navigation", "project_ref"].contains(where: { params[$0] != nil }) else {
                    return toolStateCResult(.invalidParams,
                        hint: "snapshot_id must be a nonempty string and cannot be combined with scope, domains, project_ref or allow_ui_navigation; lookup returns the original report",
                        extras: ["write_attempted": false])
                }
                guard let json = await cache.retainedSessionReport(id: id) else {
                    return toolStateCResult(.staleSnapshot,
                        hint: "snapshot_id is unknown, expired, evicted, or belongs to another project or session; no replacement report was generated",
                        extras: ["write_attempted": false])
                }
                return toolTextResult(json)
            }
            // The registered handler supplies request-owned AX acquisition through the existing
            // poll-cycle arbiter. Direct cache-only callers retain their explicit compatibility
            // seam. Only explicit permission allows the registered producer's temporary Mixer
            // view; neither route claims hidden population completeness.
            let request: SessionPopulationObservation.Request
            switch inspectSessionRequest(params) {
            case .request(var parsed):
                parsed.inspectionReport = true
                request = parsed
            case .rejected(let failure):
                return failure
            }
            if request.allowUINavigation && acquireSessionPopulation == nil {
                return toolStateCResult(
                    .notImplemented,
                    hint: "inspect_session: allow_ui_navigation=true requires the registered request-owned producer; a cache-only inspection cannot navigate.",
                    extras: ["write_attempted": false, "navigation_performed": false]
                )
            }
            let capture: SessionPopulationObservation.Capture
            var capturedUIEffects = SessionPopulationObservation.UIEffects()
            func uiEffectExtras(_ effects: SessionPopulationObservation.UIEffects) -> [String: Any] {
                ["write_attempted": false, "navigation_performed": effects.navigationPerformed,
                 "ui_effects": ["navigation_performed": effects.navigationPerformed,
                                "restoration": effects.restoration, "changed": effects.changed, "attempted": effects.attempted,
                                "reason": effects.reason as Any? ?? NSNull()]]
            }
            let editing = SessionPopulationObservation.EditingFocus()
            func acquisitionFailure(_ error: Error) -> CallTool.Result {
                let navigationFailure = error as? SessionPopulationObservation.NavigationAcquisitionError
                let cause = navigationFailure?.cause ?? error
                let effects = navigationFailure?.effects ?? capturedUIEffects
                let failure: HonestContract.FailureError
                let hint: String
                if let conflict = cause as? StateCache.PopulationConflict {
                    var extras = uiEffectExtras(effects)
                    extras["changed_sections"] = conflict.sections
                    extras["reason"] = "population_changed"
                    return toolStateCResult(.readbackUnavailable,
                        hint: "Session data changed during inspection (\(conflict.sections.joined(separator: ", "))). Inspect again.",
                        extras: extras)
                }
                switch cause {
                case SessionPopulationObservation.AcquisitionError.cancelled:
                    failure = .cancelled
                    hint = "Fresh population acquisition was cancelled; no replacement report was published."
                case SessionPopulationObservation.AcquisitionError.deadline:
                    failure = .operationTimeout
                    hint = "Fresh population acquisition exceeded its owned deadline; no replacement report was published."
                case SessionPopulationObservation.AcquisitionError.ownershipLost:
                    failure = .readbackUnavailable
                    hint = "Fresh population could not retain operation ownership or cache/project custody; no replacement report was published."
                case SessionPopulationObservation.AcquisitionError.pollerStopped:
                    failure = .readbackUnavailable
                    hint = "The registered population producer is stopped; no replacement report was published."
                case SessionPopulationObservation.AcquisitionError.textEditing:
                    failure = .readbackUnavailable
                    hint = editing.hint ?? "The keyboard-focus/observation guard stopped inspection; no replacement report was published."
                default:
                    failure = .readbackUnavailable
                    hint = "Fresh population acquisition could not verify its owned observation; no replacement report was published."
                }
                return toolStateCResult(failure, hint: hint, extras: uiEffectExtras(effects))
            }
            if let acquireSessionPopulation {
                do {
                    capture = try await SessionPopulationObservation.EditingFocus.$current.withValue(editing) {
                        try await acquireSessionPopulation(request)
                    }
                } catch {
                    return acquisitionFailure(error)
                }
            } else {
                // Explicit legacy/headless seam: the registered server handler supplies the real producer.
                capture = await SessionPopulationObservation.capture(
                    cache: cache, targetRegistry: targetRegistry,
                    fileReader: projectFileReader, requestedProjectRef: request.projectRef
                )
            }
            capturedUIEffects = capture.freshPopulation?.uiEffects ?? .init()
            // The registry accepted `project_ref` above, but it can still name the project the
            // cache held before an external switch. Another project's report is not an answer.
            if capture.requestedProjectMatches == false {
                return TargetRefResolver.staleTargetReferenceResult(
                    request.projectRef,
                    operation: "project.inspect_session",
                    referenceKey: "project_ref",
                    hint: "project_ref does not name the project the state cache holds (it changed after the reference was issued); no report was built",
                    extras: uiEffectExtras(capturedUIEffects)
                )
            }
            var report = SessionPopulationObservation.build(request: request, capture: capture,
                colorReader: acquireSessionPopulation == nil ? nil : colorReader)
            let bound = StateCache.sessionReportHasBoundPath(capture.project.filePath)
            if bound { await cache.setSessionProject(capture.project.filePath) }
            report.snapshotRetention = .init(retained: bound,
                reason: bound ? nil : "project_identity_unobserved")
            do {
                let json = try encodeJSONStrict(report, compact: true)
                if acquireSessionPopulation != nil {
                    do { try SessionPopulationObservation.requireOwnedAcquisition() }
                    catch { return acquisitionFailure(error) }
                }
                // Keep incomplete/cold reads available, but do not create a name-bound handle.
                if !bound { return toolTextResult(json) }
                let storage = await cache.storeSessionReport(
                    id: report.snapshotId, json: json,
                    capturedEpoch: capture.projectEpoch, capturedPath: capture.project.filePath,
                    capture: capture, request: request,
                    colors: report.tracks.rows.compactMap { row in
                        guard let ref = row.trackRef, let color = row.color, color.known else { return nil }
                        return (ref, color)
                    },
                    stoppingWhen: {
                        acquireSessionPopulation != nil &&
                            (try? SessionPopulationObservation.requireOwnedAcquisition()) == nil
                    }
                )
                guard storage != .retained else { return toolTextResult(json) }
                if acquireSessionPopulation != nil {
                    do { try SessionPopulationObservation.requireOwnedAcquisition() }
                    catch { return acquisitionFailure(error) }
                }
                var extras = uiEffectExtras(capturedUIEffects)
                extras["retention_failure"] = storage.rawValue
                extras["report_bytes"] = json.utf8.count
                extras["retention_limit_bytes"] = StateCache.sessionCaptureByteLimit
                return toolStateCResult(.staleSnapshot,
                    hint: "capture could not be retained (\(storage.rawValue)). No reusable snapshot was issued.",
                    extras: extras)
            } catch {
                // Honest Contract: a serialization failure must NOT be returned
                // as a success-shaped body. Fail loud with isError=true.
                return toolTextResult(
                    "{\"error\":\"inspect_session encode failed: \(jsonStringEscape(error.localizedDescription))\"}",
                    isError: true
                )
            }

        case "apply_session_repair":
            guard let request = ApprovedSessionRepair.ApplyRequest.parse(params) else {
                return ApprovedSessionRepair.ApplyRequest.refusal()
            }
            guard let applySessionRepair else {
                return toolStateCResult(.unsupportedState, hint: "The retained repair execution provider is unavailable.",
                    extras: ["write_attempted": false])
            }
            return await applySessionRepair(request)

        case "plan_session_repair":
            func refused(_ hint: String, stale: Bool = false) -> CallTool.Result {
                toolStateCResult(stale ? .staleSnapshot : .invalidParams,
                    hint: hint, extras: ["write_attempted": false])
            }
            guard Set(params.keys).isSubset(of: Set(["snapshot_id", "policy", "names", "plan_id", "digest"])
                    .union(ProjectSessionAudit.PlanningOptions.parameterKeys)),
                  let encoded = try? encodeJSONStrict(Value.object(params), compact: true),
                  encoded.utf8.count <= StateCache.sessionCaptureByteLimit else {
                return refused("unknown parameter or input exceeds the 2 MiB draft limit")
            }
            if let value = params["plan_id"] {
                guard case .string(let id) = value, !id.isEmpty,
                      params["snapshot_id"] == nil, params["policy"] == nil, params["names"] == nil,
                      ProjectSessionAudit.PlanningOptions.parameterKeys.isDisjoint(with: params.keys) else {
                    return refused("plan_id lookup cannot reinterpret snapshot, policy, names or planning options")
                }
                var digest: String?
                if let raw = params["digest"] {
                    guard case .string(let supplied) = raw else { return refused("digest must be a string") }
                    digest = supplied
                }
                guard let json = await cache.retainedRepairPlan(id: id, digest: digest) else {
                    return refused("plan is unknown, expired, evicted, from another cache/project, or digest differs; no replacement was generated", stale: true)
                }
                return toolTextResult(json)
            }
            guard params["digest"] == nil,
                  case .string(let snapshot)? = params["snapshot_id"], !snapshot.isEmpty,
                  case .object(let object)? = params["policy"] else {
                return refused("planning requires snapshot_id and an approved policy object")
            }
            guard let inspection = await cache.retainedInspection(id: snapshot) else {
                // Said apart from the other causes because inspecting again cannot help: nothing
                // about an unsaved project is retained, and qualification classifies this exact
                // refusal as a missing prerequisite rather than a product failure.
                if !StateCache.sessionReportHasBoundPath(await cache.getProject().filePath) {
                    return refused(Self.planSessionRepairUnboundProjectHint, stale: true)
                }
                return refused("snapshot is unknown, expired, evicted or unbound; inspect again to obtain a new handle", stale: true)
            }
            let policy: ProjectSessionAudit.IntentPolicy
            switch ProjectSessionAudit.parseIntentPolicy(object) {
            case .accepted(let accepted): policy = accepted
            case .rejected(let reasons):
                return refused("invalid repair policy: " + reasons.map(\.sortKey).joined(separator: "; "))
            }
            guard let names = ProjectSessionAudit.parseApprovedNames(params["names"], policy: policy) else {
                return refused("names must be at most 128 unique declared target/name objects with valid scalar names; no partial plan was created")
            }
            guard let options = ProjectSessionAudit.PlanningOptions.parse(params) else {
                return refused("on_ambiguity must be terminate or report_only (legacy ask is a terminal alias), and allow_create_aux, allow_stack_membership_change and allow_replace_send must be booleans; no plan was created")
            }
            do {
                let plan = try ProjectSessionAudit.buildCanonicalRepairPlan(
                    policy: policy, policyValue: .object(object), names: names,
                    capture: inspection.capture, request: inspection.request,
                    snapshotCurrent: await cache.inspectionIsCurrent(inspection.capture),
                    options: options)
                guard await cache.retainRepairPlan(plan, snapshotID: snapshot) else {
                    return refused("plan source expired or storage limit exceeded; no reusable plan was issued", stale: true)
                }
                return toolTextResult(plan.json)
            } catch {
                return refused("plan serialization failed; no plan was retained")
            }

        case "organize_plan":
            var params = params
            let detail = params.removeValue(forKey: "detail")
            guard detail == nil || detail == .string("changes") else {
                return toolInvalidParamsResult("Use detail: changes or omit detail.", extras: ["write_attempted": false])
            }
            if let capture = params.removeValue(forKey: "capture_current") {
                guard capture == .bool(true), params["snapshot_id"] == nil, params["path"] == nil else {
                    return toolInvalidParamsResult("Use capture_current: true alone instead of snapshot_id or path.",
                                                   extras: ["write_attempted": false])
                }
                let inspection = await handle(command: "inspect_session", params: [
                    "scope": .string("whole_project"), "allow_ui_navigation": .bool(true),
                    "domains": .array(["tracks", "associations", "color"].map(Value.string))
                ], router: router, cache: cache, targetRegistry: targetRegistry,
                   projectFileReader: projectFileReader, acquireSessionPopulation: acquireSessionPopulation,
                   colorReader: colorReader)
                var body = decodedJSONObject(cleanupApplyResultText(inspection)) ?? [:]
                guard inspection.isError != true, let id = body["snapshot_id"] as? String else {
                    body["stage"] = "inspection"
                    return toolTextResult(HonestContract.jsonString(body), isError: true)
                }
                params["snapshot_id"] = .string(id)
            }
            if params["path"] != nil {      // #1688: the plan for a closed project's file
                do {
                    guard case .string(let path)? = params["path"], path.hasPrefix("/"), path.hasSuffix(".logicx"),
                          Set(params.keys).isSubset(of: OfflineOrganize.optionKeys.union(["path"])) else {
                        throw OfflineOrganize.failure("organize_plan on a file takes path (an absolute .logicx) and organize options. snapshot_id is for the open project")
                    }
                    guard FileManager.default.fileExists(atPath: path) else {
                        return toolStateCResult(.elementNotFound, hint: "no project at \(path)", extras: ["write_attempted": false])
                    }
                    return toolTextResult(try encodeJSONStrict(Value.object(try OfflineOrganize.dryRun(path: path, params: params, changesOnly: detail != nil)), compact: true))
                } catch let conflict as SessionOrganizePlanner.DuplicateNames {
                    return toolInvalidParamsResult("The plan would create duplicate names.",
                        extras: ["duplicate_names": conflict.rows, "write_attempted": false])
                } catch {
                    return toolInvalidParamsResult("\(error)", extras: ["operation": "project.organize_plan", "write_attempted": false])
                }
            }
            // #1688: dry run only. Plans over a retained inspect_session capture; writes nothing.
            guard Set(params.keys).isSubset(of: OfflineOrganize.optionKeys.subtracting(["order"]).union(["snapshot_id"])),
                  let options = try? OfflineOrganize.parseOptions(params.filter { $0.key != "overrides" }),
                  case .string(let snapshot)? = params["snapshot_id"], !snapshot.isEmpty,
                  let overrides = SessionOrganizePlanner.parseOverrides(params["overrides"]) else {
                return toolStateCResult(.invalidParams,
                    hint: "organize_plan requires capture_current: true or snapshot_id from inspect_session and accepts unique overrides with target_ref plus group, name or color. For a canonical naming plan request only the name step and omit color.",
                    extras: ["write_attempted": false])
            }
            func staleInspection() async -> CallTool.Result {
                let reason = await cache.organizeSnapshotFailure(snapshot)
                return toolStateCResult(.staleSnapshot,
                    hint: reason == "unbound" ? Self.planSessionRepairUnboundProjectHint :
                        "Snapshot is \(reason.replacingOccurrences(of: "_", with: " ")). Run inspect_session again.",
                    extras: ["write_attempted": false, "snapshot_reason": reason])
            }
            guard let inspection = await cache.retainedInspection(id: snapshot) else { return await staleInspection() }
            let population = inspection.capture.freshPopulation
            let selectionFailure = (population?.uiEffects.reason == "association_selection_unverified"
                && population?.uiEffects.restoration == "restored")
                || population?.uiEffects.reason == "association_wrong_owner"
            let currentInspection = await cache.inspectionIsCurrent(inspection.capture)
            guard currentInspection || selectionFailure else { return await staleInspection() }
            // ORG-04: a selection report or one that did not read tracks cannot plan the session.
            guard inspection.request.scope == .wholeProject, inspection.request.domains.contains(.tracks) else {
                return toolStateCResult(.invalidParams,
                    hint: "organize_plan needs an inspect_session report with scope whole_project and the tracks domain",
                    extras: ["write_attempted": false])
            }
            let capture = inspection.capture
            let report = SessionPopulationObservation.build(request: inspection.request, capture: capture)
            let tracks = report.tracks
            var gaps = report.associations.unresolved ?? []
            var hiddenAgain = Set<Int>()
            // Hide View keeps the expanded report ordinals but renews only the
            // surviving headers. A row hidden again has no target to associate.
            if !gaps.isEmpty, let population, population.stable, population.hasCapturedTrackExposure,
               population.uiEffects.projectStateRestored,
               let restored = population.restoredTracks, !restored.isEmpty,
               report.associations.rows?.count == restored.count {
                let survivors = capture.tracks.compactMap(\.physicalBinding)
                if survivors.elementsEqual(restored, by: { binding, row in
                    row.physicalBinding?.matches(binding) == true
                }) {
                    for gap in gaps where gap.reason == "track_binding_unavailable" {
                        hiddenAgain.insert(gap.row)
                    }
                    gaps.removeAll { hiddenAgain.contains($0.row) }
                }
            }
            // Without navigation, missing pairs do not establish an association failure.
            if selectionFailure || (inspection.request.allowUINavigation && !gaps.isEmpty
                && (inspection.request.domains.contains(.strips) || inspection.request.nameAssociationsOnly)) {
                let missing = selectionFailure ? tracks.rows.map(\.trackIndex) : gaps.map(\.trackIndex)
                return toolStateCResult(.incompleteInventory,
                    hint: "Incomplete Mixer associations for track indices \(missing). Run inspect_session again.",
                    extras: ["write_attempted": false, "reason": "incomplete_associations",
                             "missing_track_indices": missing,
                             "association_reason": population?.uiEffects.reason ?? gaps.first?.reason ?? "unverified"])
            }
            let reasons = tracks.reasons.map(\.rawValue)
            guard tracks.coverage == .complete || tracks.coverage == .partial,
                  !tracks.rows.isEmpty, capture.freshPopulation?.stable == true,
                  SessionPopulationObservation.trackRowReadbackReasons(capture: capture).isEmpty else {
                return toolStateCResult(.staleSnapshot,
                    hint: "A current, readable track population is required. Run inspect_session again.",
                    extras: ["write_attempted": false, "snapshot_reason": "no_longer_current",
                             "track_coverage": tracks.coverage.rawValue,
                             "track_coverage_reasons": reasons])
            }
            // A reduced inspection still requires the physical pair and a proved saved rail.
            guard inspection.request.allowUINavigation,
                  inspection.request.domains.contains(.strips) ||
                    (inspection.request.nameAssociationsOnly && population?.savedArrangeTypes != nil),
                  inspection.request.domains.contains(.associations) else {
                return toolStateCResult(.invalidParams, hint: Self.organizePlanInspectionHint,
                    extras: ["write_attempted": false])
            }
            var projectRef: String?
            if case .issued(let ref)? = capture.projectIssuance { projectRef = ref.rawValue }
            func current() async -> Bool {
                guard !Task.isCancelled, await cache.retainedInspection(id: snapshot) != nil,
                      await cache.inspectionIsCurrent(capture) else { return false }
                guard capture.referencesEnabled else { return true }
                guard let targetRegistry, let expected = capture.targetSnapshot,
                      await targetRegistry.currentSnapshot == expected else { return false }
                return true
            }
            func stalePlan() -> CallTool.Result {
                toolStateCResult(.staleSnapshot, hint: "Track references changed. Run inspect_session again.",
                                 extras: ["write_attempted": false, "snapshot_reason": "no_longer_current"])
            }
            guard await current() else { return await staleInspection() }
            guard options.exclude.isDisjoint(with: overrides.map(\.targetRef)),
                  options.exclude.isSubset(of: tracks.rows.compactMap(\.trackRef)) else {
                return toolInvalidParamsResult("Unknown or overridden exclude reference.", extras: ["write_attempted": false])
            }
            let hasStacks = tracks.rows.contains { $0.isStackHeader == true }
            var inputs: [SessionOrganizePlanner.Input] = []
            // REG-02: a planned track is valid when the rename writer proves its physical binding
            // current, not when it sits at its captured ordinal: Hide View restoration renews a
            // binding at a smaller index. A genuine reorder still changes the planned tracks'
            // relative order, which the moves depend on, so that is refused.
            var bindings: [AXTrackBinding.Binding] = []
            let cachedTracks = await cache.getTracks()
            for row in tracks.rows.sorted(by: { $0.trackIndex < $1.trackIndex }) {
                let type = SessionOrganizePlanner.observedType(row, in: report, savedTypes: population?.savedArrangeTypes)
                let ref = capture.issued?.byTrackIndex[row.trackIndex]
                let binding = if !hiddenAgain.contains(row.row), let ref, ref.rawValue == row.trackRef {
                    await targetRegistry?.resolve(ref)
                } else { nil as TargetBinding? }
                let input = SessionOrganizePlanner.Input(trackIndex: row.trackIndex, name: row.name, type: type,
                    isStackHeader: row.isStackHeader, targetRef: binding?.reference.rawValue,
                    inStack: population?.savedDepths.flatMap { depths in
                        depths.indices.contains(row.trackIndex) ? depths[row.trackIndex] > 0 : nil
                    } ?? hasStacks,
                    evidence: population?.organizeEvidence?[row.trackIndex])
                if !options.exclude.contains(row.trackRef ?? ""),
                   SessionOrganizePlanner.excludedReason(input, overridden: overrides.contains { $0.targetRef == row.trackRef }) == nil {
                    guard let binding, binding.kind == .track, FeatureFlags.adr002TargetRef,
                          binding.observedFingerprint.utf8.elementsEqual(binding.descriptor.fingerprint.utf8),
                          binding.descriptor.trackName.utf8.elementsEqual(row.name.utf8),
                          let physical = binding.physicalTrack, physical.exposure?.isCurrent != false else { return stalePlan() }
                    let matches = cachedTracks.filter { $0.physicalBinding?.matches(physical) == true }
                    guard matches.count == 1, matches[0].name.utf8.elementsEqual(row.name.utf8),
                          case .success(let live?) = AXValueExtractors.extractTrackNameResult(
                            from: physical.header, runtime: physical.runtime.ax),
                          live.utf8.elementsEqual(row.name.utf8) else { return stalePlan() }
                    bindings.append(physical)
                }
                inputs.append(input)
            }
            let indices = AXTrackBinding.Binding.currentIndices(of: bindings).compactMap { $0 }
            guard indices.count == bindings.count, zip(indices, indices.dropFirst()).allSatisfy({ $0 < $1 }),
                  await TargetRefResolver.validateProjectReference(projectRef.map { ["project_ref": .string($0)] } ?? [:],
                      targetRegistry: targetRegistry, operation: "track.rename") == nil else { return stalePlan() }
            guard await current() else { return await staleInspection() }
            var hiddenNames: [Int: String] = [:]
            var savedRail: (rows: [OfflineOrganize.Row], visible: [Int])?
            if tracks.rows.contains(where: { $0.stackCollapsed == true }) || Set(inputs.map(\.name)).count < inputs.count,
               let path = capture.project.filePath,
               let digest = population?.savedArrangeDigest {
                let live = tracks.rows.sorted { $0.trackIndex < $1.trackIndex }.map {
                    SavedTrackRail.Row(name: $0.name, isStackHeader: $0.isStackHeader, collapsed: $0.stackCollapsed)
                }
                savedRail = SessionOrganizePlanner.savedRows(path: path, digest: digest, live: live)
                if let saved = savedRail {
                    let visible = Set(saved.visible)
                    for i in saved.rows.indices where !visible.contains(i) { hiddenNames[i] = saved.rows[i].name }
                }
            }
            var plan = SessionOrganizePlanner.plan(
                snapshotID: snapshot, projectRef: projectRef, inputs: inputs, overrides: overrides,
                coverage: tracks.coverage, coverageReasons: reasons, cleanNames: options.steps.contains(.name), exclude: options.exclude, options: options, hiddenNames: hiddenNames)
            if let duplicates = plan["duplicate_names"] {
                return toolInvalidParamsResult("The plan would create duplicate names.",
                    extras: ["duplicate_names": duplicates, "write_attempted": false])
            }
            if options.steps == [.name] {
                guard overrides.allSatisfy({ $0.color == nil && $0.palette == nil }) else {
                    return toolStateCResult(.invalidParams, hint: "A name-only plan cannot request a color override.",
                                            extras: ["write_attempted": false])
                }
                if let reason = SessionOrganizePlanner.namingFailure(plan) {
                    return toolStateCResult(.invalidParams, hint: reason, extras: ["write_attempted": false])
                }
                plan["steps"] = (plan["steps"] as? [[String: Any]] ?? []).filter { $0["kind"] as? String == "rename" }
                if let intent = SessionOrganizePlanner.namingIntent(plan) {
                    let response = await handle(command: "plan_session_repair", params: intent, router: router,
                                                cache: cache, targetRegistry: targetRegistry)
                    guard response.isError != true, var canonical = decodedJSONObject(cleanupApplyResultText(response))
                    else { return response }
                    SessionOrganizePlanner.preview(&plan, changesOnly: detail != nil, expires: await cache.remainingSeconds(inspection))
                    for key in ["tracks", "summary", "expires_in_seconds", "snapshot_id"] { canonical[key] = plan[key] }
                    return toolTextResult(HonestContract.jsonString(canonical))
                }
                plan["executable"] = false
                plan["hint"] = "No track names would change."
            } else {
                guard options.steps.contains(.color) || overrides.allSatisfy({ $0.color == nil && $0.palette == nil }) else {
                    return toolInvalidParamsResult("A color override needs the color step.", extras: ["write_attempted": false])
                }
                var steps = (plan["steps"] as? [[String: Any]] ?? []).filter { row in
                    switch row["kind"] as? String {
                    case "rename": return true
                    case "move": return options.steps.contains(.order)
                    case "stack": return options.steps.contains(.stack)
                    default: return options.steps.contains(.color)
                    }
                }
                if !options.steps.contains(.order) { plan["planned_order"] = inputs.compactMap(\.targetRef) }
                plan["requested_steps"] = options.steps.map(\.rawValue).sorted()
                plan["stack_type"] = options.summing ? "summing" : "folder"
                for i in steps.indices {
                    if steps[i]["kind"] as? String == "stack" { steps[i]["stack"] = plan["stack_type"] }
                    if steps[i]["kind"] as? String == "move" {
                        steps[i]["reason"] = "move_layout_evidence_unavailable"
                        let ref = steps[i]["target_ref"] as? String
                        steps[i]["name"] = inputs.first { $0.targetRef == ref }?.name
                    }
                }
                var colors: [Value] = []
                if inspection.request.domains.contains(.color), population?.savedArrangeDigest != nil,
                   population?.selectionAssociations.allSatisfy({ $0.source == "held_unique_order_selected_child" }) == true {
                    for i in steps.indices where steps[i]["kind"] as? String == "color" {
                        guard let ref = steps[i]["target_ref"] as? String,
                              let after = (steps[i]["color"] as? Int) ?? (steps[i]["color"] as? String).flatMap({ OfflineOrganize.paletteIndex[$0] }),
                              let binding = await cache.savedColorBinding(ref, snapshotID: snapshot),
                              let before = binding.palette_index, SavedTrackColor.palettePosition(before) != nil else { continue }
                        steps[i]["before"] = before
                        steps[i]["after"] = after
                        steps[i]["executable"] = true
                        steps[i].removeValue(forKey: "reason")
                        colors.append(.object(["kind": .string("color"), "id": .string("color_\(i)"),
                            "target_ref": .string(ref), "before": .object(["color": .int(before)]),
                            "after": .object(["color": .int(after)]), "save": .bool(true)]))
                    }
                }
                let retainedColors = steps.filter(SessionOrganizePlanner.isColorKeep)
                steps.removeAll(where: SessionOrganizePlanner.isColorKeep)
                if steps.isEmpty { colors.removeAll() }
                let twins = SessionOrganizePlanner.twinIDs(inputs, saved: savedRail)
                var layout: [Value] = []
                plan["live_order"] = inputs.compactMap(\.targetRef)
                if twins != nil, population?.savedArrangeDigest != nil, population?.selectionAssociations.count == inputs.count,
                   population?.selectionAssociations.allSatisfy({ $0.source == "held_unique_order_selected_child" }) == true {
                    let other = (plan["tracks"] as? [[String: Any]] ?? []).compactMap { row in
                        row["group"] as? String == "other" ? row["track_ref"] as? String : nil
                    }
                    let native = SessionOrganizePlanner.nativeLayout(steps: &steps, inputs: inputs,
                        desired: plan["planned_order"] as? [String] ?? [], summing: options.summing,
                        inverse: population?.audioOrder == true && population?.presentationBinding?.transport != nil
                            && TrackSortCriterion.audioChannel.menuTitle(for: population?.presentationBinding?.uiLocale) != nil
                            && TrackSortCriterion.trackName.menuTitle(for: population?.presentationBinding?.uiLocale) != nil
                            ? .audioChannel : nil, excluded: options.exclude, unclassified: Set(other))
                    layout = native.actions
                    plan["live_order"] = native.order
                }
                plan["steps"] = steps
                plan["executable_step_count"] = steps.filter { $0["executable"] as? Bool == true }.count
                let deferred = steps.filter { $0["executable"] as? Bool != true }
                plan["copy_only"] = deferred
                if !deferred.isEmpty, let path = capture.project.filePath, let digest = population?.savedArrangeDigest {
                    do {
                        plan["copy_call"] = try SessionOrganizePlanner.copyCall(plan: plan, path: path, digest: digest, retainedColors: retainedColors)
                        plan["copy_requirement"] = "Use offline_edit on the closed, unchanged saved source. After a save, preview the new file again."
                    } catch { plan["copy_requirement"] = String(describing: error) }
                } else if !deferred.isEmpty {
                    plan["copy_requirement"] = "Inspect a clean saved project to bind the copy request."
                }
                var intentPlan = plan
                if !colors.isEmpty || !layout.isEmpty, !steps.contains(where: { $0["kind"] as? String == "rename" }),
                   let ref = colors.first?.objectValue?["target_ref"]?.stringValue ?? inputs.first?.targetRef,
                   let original = inputs.first(where: { $0.targetRef == ref }) {
                    // The existing KEEP goal provides the physical rail and project witness.
                    intentPlan["steps"] = [["kind": "rename", "target_ref": ref, "to": original.name,
                                             "executable": true] as [String: Any]]
                }
                if let reason = SessionOrganizePlanner.namingFailure(plan) {
                    plan["live_blocked"] = reason
                } else if let intent = SessionOrganizePlanner.namingIntent(intentPlan) {
                    let result = await handle(command: "plan_session_repair", params: intent, router: router,
                                              cache: cache, targetRegistry: targetRegistry)
                    var text = Self.cleanupApplyResultText(result)
                    if !colors.isEmpty || !layout.isEmpty, decodedJSONObject(text)?["executable"] as? Bool == true {
                        guard let combined = try? SessionOrganizePlanner.includingColors(colors, layout: layout, twinIDs: layout.isEmpty ? [:] : (twins ?? [:]), in: text),
                              await cache.retainRepairPlan(combined, snapshotID: snapshot) else { return stalePlan() }
                        text = combined.json
                    }
                    guard let live = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
                    else { return result }
                    plan["live_plan"] = live
                    if live["executable"] as? Bool == true, let id = live["plan_id"] as? String,
                       let digest = live["digest"] as? String {
                        plan["execution_mode"] = "apply_session_repair"
                        if !deferred.isEmpty {
                            plan["apply_scope"] = "live_plan_only"
                            plan["hint"] = "The retained live plan excludes copy_only steps. Set confirmed:true only to approve this subset."
                        }
                        plan["apply"] = ["command": "apply_session_repair", "plan_id": id, "digest": digest,
                                         "confirmed": deferred.isEmpty, "idempotency_key": "organize-" + id] as [String: Any]
                    }
                } else { plan["execution_mode"] = "no_live_changes" }
                guard await current() else { return await staleInspection() }
            }
            SessionOrganizePlanner.preview(&plan, changesOnly: detail != nil, expires: await cache.remainingSeconds(inspection))
            guard let data = try? JSONSerialization.data(withJSONObject: plan, options: [.sortedKeys]),
                  let json = String(data: data, encoding: .utf8) else {
                return toolStateCResult(.invalidParams, hint: "organize_plan serialization failed",
                    extras: ["write_attempted": false])
            }
            return toolTextResult(json)

        case "cleanup_plan":
            let report = await ProjectSessionAudit.buildCleanupPlan(cache: cache, fileReader: projectFileReader)
            do {
                return toolTextResult(try encodeJSONStrict(report, compact: true))
            } catch {
                return toolTextResult(
                    "{\"error\":\"cleanup_plan encode failed: \(jsonStringEscape(error.localizedDescription))\"}",
                    isError: true
                )
            }

        case "cleanup_apply":
            let traceID = await startTraceIfEnabled(command: command)
            let gate = DialogGate(dialogPresent)
            if gate.blocked() {
                audit(command, phase: .rejected, reason: "blocking dialog")
                return await finalizeTrace(
                    gate.refusal(operation: "project.cleanup_apply"),
                    traceID: traceID
                )
            }
            let result = await handleCleanupApply(
                params: params,
                router: router,
                cache: cache,
                auditFileReader: projectFileReader,
                traceID: traceID
            )
            return await finalizeTrace(result, traceID: traceID)

        case "offline_read":
            let path = stringParam(params, "path")
            guard path.hasPrefix("/"), path.hasSuffix(".logicx") else {
                return toolInvalidParamsResult("offline_read requires an absolute .logicx project path",
                                               extras: ["operation": "project.offline_read"])
            }
            let midiRegion = stringParam(params, "midi_region"), midiDestination = stringParam(params, "midi_destination")
            if !midiRegion.isEmpty || !midiDestination.isEmpty {
                guard !midiRegion.isEmpty, !midiDestination.isEmpty else {
                    return toolInvalidParamsResult("a MIDI export needs both midi_region and midi_destination",
                                                   extras: ["operation": "project.offline_read"])
                }
            }
            guard FileManager.default.fileExists(atPath: path) else {
                return toolStateCResult(.elementNotFound, hint: "no project at \(path)",
                                        extras: ["operation": "project.offline_read"])
            }
            if !midiRegion.isEmpty {
                let export = OfflineProjectEditor.exportMIDI(source: path, region: midiRegion, destination: midiDestination)
                return toolTextResult(HonestContract.jsonString(export.json), isError: !export.success)
            }
            let outcome = OfflineProjectEditor.readWithVersion(path: path)
            return toolTextResult(HonestContract.jsonString(outcome.json), isError: !outcome.success)

        case "tempo_mode":
            let traceID = await startTraceIfEnabled(command: command)
            var request: [String: String] = [:]
            if !params.isEmpty {
                let extras: [String: Any] = ["operation": "project.tempo_mode", "verified": false, "write_attempted": false]
                guard case .string(let mode)? = params["mode"],
                      ProjectTempoMode.allCases.contains(where: { $0.parameter == mode }) else {
                    return await finalizeTrace(toolInvalidParamsResult("mode must be keep, adapt or automatic.",
                        extras: extras), traceID: traceID)
                }
                guard case .bool(true)? = params["confirmed"], params.count == 2 else {
                    return await finalizeTrace(toolInvalidParamsResult("Pass only mode and confirmed: true.",
                        extras: extras), traceID: traceID)
                }
                request = ["mode": mode, "confirmed": "true"]
            }
            let result = toolTextResult(await router.route(operation: "project.tempo_mode", params: request))
            if result.structuredContent?.objectValue?["write_attempted"]?.boolValue == true {
                await recordClaimedWriteBoundary(traceID)
            }
            return await finalizeTrace(result, traceID: traceID)

        case "set_tempo_event":
            let traceID = await startTraceIfEnabled(command: command)
            guard case .bool(true)? = params["confirmed"],
                  case .string(let path)? = params["path"],
                  case .string(let position)? = params["position"],
                  case .string(let generation)? = params["generation"],
                  let bpm = doubleParamOrNil(params, "bpm"),
                  case .array(let rows)? = params["events"],
                  rows.allSatisfy({ $0.objectValue?.count == 3 }),
                  let data = try? JSONEncoder().encode(rows),
                  let events = try? JSONDecoder().decode([TempoMapAX.Event].self, from: data),
                  case let edit = TempoMapAX.Edit(path: path, generation: generation, position: position, events: events, bpm: bpm, confirmed: true),
                  edit.index != nil, let json = try? encodeJSONStrict(edit, compact: true) else {
                return await finalizeTrace(toolInvalidParamsResult("Pass generation, path, exact position and events from logic://tempo/map, a target bpm (5-990), and confirmed: true.",
                    extras: ["operation": "project.set_tempo_event", "verified": false, "write_attempted": false]), traceID: traceID)
            }
            // AXHelpers admits each slider action, including compensation, at dispatch.
            let result = toolTextResult(await router.route(operation: "project.set_tempo_event", params: ["edit": json]))
            if result.structuredContent?.objectValue?["write_attempted"]?.boolValue == true {
                await recordClaimedWriteBoundary(traceID)
            }
            return await finalizeTrace(result, traceID: traceID)

        case "offline_edit":
            let traceID = await startTraceIfEnabled(command: command)
            guard case .value(true) = strictBoolParam(params, "confirmed") else {
                audit(command, phase: .rejected, reason: "not confirmed")
                return await finalizeTrace(toolStateCResult(.invalidParams,
                    hint: "offline_edit writes a project file and opens, saves and closes it in Logic twice; pass confirmed: true",
                    extras: ["operation": "project.offline_edit", "write_attempted": false]), traceID: traceID)
            }
            // #1906: save_as, new and session_repair are copies proven like an edit (`mode`).
            let offlineMode: OfflineProjectEditor.ProjectMode
            do {
                offlineMode = try OfflineProjectEditor.projectMode(params)
            } catch {
                return await finalizeTrace(
                    toolInvalidParamsResult("\(error)", extras: ["operation": "project.offline_edit"]), traceID: traceID)
            }
            if offlineMode != .edit {
                let copy: OfflineProjectEditor.Request
                do {
                    copy = try OfflineProjectEditor.parseProjectMode(offlineMode, params: params)
                } catch let stale as OfflineOrganize.Stale {
                    return await finalizeTrace(toolStateCResult(.staleSnapshot, hint: "\(stale)",
                        extras: ["operation": "project.offline_edit", "mode": offlineMode.rawValue, "write_attempted": false]), traceID: traceID)
                } catch {
                    return await finalizeTrace(toolInvalidParamsResult("\(error)",
                        extras: ["operation": "project.offline_edit", "mode": offlineMode.rawValue, "write_attempted": false]),
                        traceID: traceID)
                }
                audit(command, phase: .executed)
                let outcome = await withWriteBoundaryArmed(traceID) {
                    await OfflineProjectEditor.runGated(copy, session: offlineSession ?? .live(router: router))
                }
                await invalidateProjectState(cache: cache, targetRegistry: targetRegistry)
                var json = outcome.json
                json["mode"] = offlineMode.rawValue
                return await finalizeTrace(
                    toolTextResult(HonestContract.jsonString(json), isError: !outcome.success), traceID: traceID)
            }
            let request: OfflineProjectEditor.Request
            do {
                request = try OfflineProjectEditor.parse(Self.foundationParams(params))
            } catch let LogicProjectData.Failure.unconfirmed(field, why) {
                return await finalizeTrace(toolStateCResult(.notImplemented, hint: "\(field) is not supported offline: \(why)",
                    extras: ["operation": "project.offline_edit", "field": field, "unconfirmed": true, "verified": false, "write_attempted": false]),
                    traceID: traceID)
            } catch {
                return await finalizeTrace(
                    toolInvalidParamsResult("\(error)", extras: ["operation": "project.offline_edit"]), traceID: traceID)
            }
            audit(command, phase: .executed)
            let outcome = await withWriteBoundaryArmed(traceID) {
                await OfflineProjectEditor.runGated(request, session: offlineSession ?? .live(router: router))
            }
            // The round trips opened and closed documents: no cached project state survives them.
            await invalidateProjectState(cache: cache, targetRegistry: targetRegistry)
            return await finalizeTrace(
                toolTextResult(HonestContract.jsonString(outcome.json), isError: !outcome.success),
                traceID: traceID)

        case "launch":
            let traceID = await startTraceIfEnabled(command: command)
            if isLogicProRunning() {
                audit(command, phase: .rejected, reason: "already running")
                return await finalizeTrace(
                    toolTextResult("Logic Pro is already running"),
                    traceID: traceID
                )
            }
            audit(command, phase: .executed)
            let result = await runLaunchScript(
                execute: executeLifecycleScript, isLogicProRunning: isLogicProRunning, sleep: sleep, traceID: traceID)
            return await finalizeTrace(result, traceID: traceID)

        case "quit":
            var channelParams: [String: String] = [:]
            if let refusal = addSaving(command, params, to: &channelParams) { return refusal }
            let quitParams = channelParams
            let traceID = await startTraceIfEnabled(command: command)
            let confirmation = destructiveConfirmation(for: command)
            if let error = confirmation.error {
                return await finalizeTrace(error, traceID: traceID)
            }
            if !confirmation.confirmed, let response = DestructivePolicy.confirmationResponse(command: command) {
                audit(command, phase: .confirmationRequired)
                return await finalizeTrace(toolTextResult(response, isError: true), traceID: traceID)
            }
            if !isLogicProRunning() {
                audit(command, phase: .rejected, reason: "not running")
                return await finalizeTrace(
                    toolTextResult("Logic Pro is not running"),
                    traceID: traceID
                )
            }
            let gate = DialogGate(dialogPresent)
            if gate.blocked() {
                audit(command, phase: .rejected, reason: "blocking dialog")
                return await finalizeTrace(
                    gate.refusal(operation: "project.quit"),
                    traceID: traceID
                )
            }
            audit(command, phase: .executed)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "project.quit", params: quitParams)
            }
            await invalidateOnSuccess(command: command, result: result, cache: cache, targetRegistry: targetRegistry)
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        default:
            return Self.unhandledCommandResult(command, label: "project")
        }
    }

    // MARK: - cleanup_apply (#28) — guarded execution of a cleanup-plan step

    /// Guarded execution of exactly ONE cleanup-plan step (#28). The read-only
    /// `audit` + `cleanup_plan` surfaces (shipped in #95) propose steps but never
    /// mutate; this command turns a single supported, mutating step into a real
    /// Logic mutation while inheriting every Honest Contract guarantee of the
    /// underlying tool path.
    ///
    /// Contract:
    ///   1. Re-derive the audit + cleanup plan deterministically from the cache
    ///      (the caller cannot smuggle a stale plan — the step is matched against
    ///      a freshly-built plan).
    ///   2. Find the step by `step_id`.
    ///   3. Fail CLOSED (State C, isError) when any of:
    ///        - `confirmed` is not literally `true`
    ///        - the step id is unknown
    ///        - `supported_by_current_tools == false`
    ///        - `mutates_project == false` (nothing to execute)
    ///        - the audit shows stale/occluded inventory or a track readback gap
    ///   4. For a supported mutating step, dispatch through the EXISTING tool
    ///      path (currently only `track.rename`) so it inherits AX readback +
    ///      HC State A/B/C. The dispatcher does NOT re-implement the readback.
    ///   5. NEVER delete. Deletion steps are `supported_by_current_tools:false`
    ///      by construction (see `ProjectSessionAudit.cleanupPlanSteps`), so the
    ///      unsupported gate already refuses them; a redundant explicit refusal
    ///      guards against any future plan that mislabels a delete as supported.
    static func handleCleanupApply(
        command: String = "cleanup_apply",
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache,
        auditFileReader: LogicProjectFileReader.Runtime = .unavailable,
        traceID: TraceID? = nil
    ) async -> CallTool.Result {
        let stepID = stringParam(params, "step_id", "stepId")
        guard !stepID.isEmpty else {
            audit(command, phase: .rejected, reason: "missing step_id")
            return toolInvalidParamsResult(
                "cleanup_apply requires 'step_id' (an id from logic_project cleanup_plan)"
            )
        }

        // Gate 1 — explicit confirmation. A missing or non-literal-boolean
        // `confirmed` must NOT be coerced; this is a mutating op, so an
        // ambiguous confirmation fails closed rather than executing.
        switch strictBoolParam(params, "confirmed") {
        case .invalid(let hint):
            audit(command, phase: .rejected, reason: "invalid confirmed")
            return toolInvalidParamsResult("cleanup_apply \(hint)")
        case .missing:
            audit(command, phase: .rejected, reason: stepID)
            return cleanupApplyStateC(
                .invalidParams,
                stepID: stepID,
                hint: "cleanup_apply terminated before any mutation because write authorization was absent."
            )
        case .value(let confirmed):
            guard confirmed else {
                audit(command, phase: .rejected, reason: stepID)
                return cleanupApplyStateC(
                    .invalidParams,
                    stepID: stepID,
                    hint: "cleanup_apply terminated without mutation because write authorization was denied."
                )
            }
        }

        // Gate 2 — re-derive the plan deterministically and locate the step.
        // The caller cannot pass a step body in; only its id. This guarantees
        // execution is gated on the CURRENT audit, not a snapshot the caller
        // may have cached before the project changed underneath them.
        let auditReport = await ProjectSessionAudit.buildAudit(
            cache: cache,
            fileReader: auditFileReader
        )
        guard let step = auditReport.cleanupPlan.first(where: { $0.id == stepID }) else {
            audit(command, phase: .rejected, reason: "unknown step")
            return cleanupApplyStateC(
                .elementNotFound,
                stepID: stepID,
                hint: "cleanup_apply terminated because step '\(stepID)' is not present in the current audit."
            )
        }

        // Gate 3 — the audit itself must be safe to act on. Stale, occluded, or
        // gap-bearing inventory means the plan's targets may not correspond to
        // the live session, so any rename could hit the wrong track.
        if let blockingHint = cleanupApplyInventoryBlocker(auditReport) {
            audit(command, phase: .rejected, reason: "stale inventory")
            return cleanupApplyStateC(
                .staleSnapshot,
                stepID: stepID,
                hint: blockingHint,
                extras: [
                    "write_attempted": false,
                    "automatic_read_attempts_exhausted": true,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                ]
            )
        }

        // Gate 4 — non-mutating / unsupported steps are refused. A
        // non-mutating step has nothing to execute; an unsupported step
        // (e.g. delete, marker planning gaps) is not safely executable via
        // the current tool surface.
        guard step.mutatesProject else {
            audit(command, phase: .rejected, reason: "non-mutating step")
            return cleanupApplyStateC(
                .invalidParams,
                stepID: stepID,
                hint: "cleanup_apply: step '\(stepID)' does not mutate the project (\(step.proposedOperation)); there is nothing to execute."
            )
        }
        guard step.supportedByCurrentTools else {
            audit(command, phase: .rejected, reason: "unsupported step")
            return cleanupApplyStateC(
                .notImplemented,
                stepID: stepID,
                hint: "cleanup_apply: step '\(stepID)' is not supported by the current tool surface (supported_by_current_tools=false). Resolve its stop condition (\(step.stopCondition)) and re-derive the plan."
            )
        }

        // Gate 5 — deletion is NEVER executed. By construction no plan step
        // proposes a supported delete, but this explicit refusal makes the
        // invariant impossible to regress: even a future mislabelled delete
        // step fails closed here.
        if cleanupApplyIsDeletion(step) {
            audit(command, phase: .rejected, reason: "deletion refused")
            return cleanupApplyStateC(
                .notImplemented,
                stepID: stepID,
                hint: "cleanup_apply refuses deletion: step '\(stepID)' (tool=\(step.tool ?? "nil") command=\(step.command ?? "nil")) is a destructive delete and is never executed by cleanup_apply."
            )
        }

        // Dispatch — currently only the rename family is executable. Every
        // supported mutating step in the plan is `tool:"logic_tracks"`; the
        // rename command renames duplicate/unnamed tracks. solo/arm toggle
        // steps are deferred (see deferred[] / docs): they need an explicit
        // per-track enabled vector that the read-only plan does not yet carry.
        switch (step.tool, step.command) {
        case ("logic_tracks", "rename"):
            return await applyRenameStep(
                step,
                params: params,
                router: router,
                cache: cache,
                traceID: traceID
            )
        default:
            audit(command, phase: .rejected, reason: "no executable path")
            return cleanupApplyStateC(
                .notImplemented,
                stepID: stepID,
                hint: "cleanup_apply: step '\(stepID)' (tool=\(step.tool ?? "nil") command=\(step.command ?? "nil")) has no executable cleanup path yet. Currently only rename_* steps are executable; perform other steps through their named tool directly."
            )
        }
    }

    /// Execute a rename cleanup step through the existing `track.rename` path so
    /// it inherits AX readback + HC State A/B/C. The step's `targetIdentifier`
    /// is `tracks:<i0,i1,...>`; the caller supplies one new name per target via
    /// `names` (a string array or legacy CSV) or, for a single target, `new_name`. Mismatched counts fail
    /// closed before any write so a partial rename can't corrupt the session.
    private static func applyRenameStep(
        _ step: ProjectSessionAudit.CleanupPlanStep,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache,
        traceID: TraceID?
    ) async -> CallTool.Result {
        let targets = cleanupApplyTargetIndices(step.targetIdentifier)
        guard !targets.isEmpty else {
            return cleanupApplyStateC(
                .invalidParams,
                stepID: step.id,
                hint: "cleanup_apply: rename step '\(step.id)' has no parseable target track indices in '\(step.targetIdentifier)'."
            )
        }

        guard let names = cleanupApplyRenameNames(params) else {
            return cleanupApplyStateC(
                .invalidParams,
                stepID: step.id,
                hint: "cleanup_apply: 'names' must be a string array or legacy CSV string; every array entry must be a string.",
                extras: ["write_attempted": false]
            )
        }
        guard names.count == targets.count else {
            return cleanupApplyStateC(
                .invalidParams,
                stepID: step.id,
                hint: "cleanup_apply: rename step '\(step.id)' targets \(targets.count) track(s) \(targets); supply exactly that many names via 'names' (CSV) — or 'new_name' for a single target. Got \(names.count)."
            )
        }
        // Reject blank names up-front: track.rename refuses an empty name, but
        // catching it here keeps a multi-target rename all-or-nothing instead of
        // failing partway after some tracks were already renamed.
        if let blankIdx = names.firstIndex(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return cleanupApplyStateC(
                .invalidParams,
                stepID: step.id,
                hint: "cleanup_apply: rename name #\(blankIdx + 1) for step '\(step.id)' is blank; every target needs a non-empty name."
            )
        }

        // Validate the whole input before the first child rename. Otherwise a
        // known-invalid later name could leave earlier tracks already changed.
        for (position, name) in names.enumerated() {
            if let failure = TrackDispatcher.renameNameFailure(name) {
                return cleanupApplyStateC(
                    .invalidParams,
                    stepID: step.id,
                    hint: "cleanup_apply: rename name #\(position + 1) is invalid; no rename was attempted.",
                    extras: [
                        "write_attempted": false,
                        "underlying": cleanupApplyResultText(failure),
                    ]
                )
            }
        }

        var renamed: [[String: Any]] = []
        var anyRenameWriteAttempted = false
        var allRenameWriteAttemptsKnown = true
        // #389: cleanup_apply reaches the router only through nested
        // TrackDispatcher.handle calls, each of which arms and commits its OWN
        // child boundary — the parent trace would otherwise show none. Keep the
        // explicit parent emit here; propagating a child's committed boundary up
        // to its parent trace (so this becomes observation, not intent, like the
        // routed ops) is future work.
        guard await recordWriteBoundary(
            traceID,
            deadlineStage: "cleanup_apply_first_write"
        ) else {
            return cleanupApplyStateC(
                .cancelled,
                stepID: step.id,
                hint: "cleanup_apply deadline won before the first rename began.",
                extras: ["write_attempted": false]
            )
        }
        for (target, newName) in zip(targets, names) {
            let result = await TrackDispatcher.handle(
                command: "rename",
                params: ["index": .int(target), "name": .string(newName)],
                router: router,
                cache: cache
            )
            let body = cleanupApplyResultText(result)
            let proof = cleanupApplyResultJSONObject(body)
            let childWriteAttempted: Bool?
            if let explicit = proof?["write_attempted"] as? Bool {
                childWriteAttempted = explicit
            } else if proof?["state"] as? String == "B" {
                // Honest Contract State B means the child write landed but its
                // readback could not establish a verified outcome.
                childWriteAttempted = true
            } else if proof?["state"] as? String == "A", proof?["via"] as? String == "no-op" {
                childWriteAttempted = false
            } else {
                childWriteAttempted = nil
            }
            if childWriteAttempted == true {
                anyRenameWriteAttempted = true
            }
            if childWriteAttempted == nil { allRenameWriteAttemptsKnown = false }
            renamed.append([
                "track_index": target,
                "new_name": newName,
                "result": body,
            ])
            // TrackDispatcher.rename already maps State B/C to isError. If any
            // target failed (or came back unverified), stop and surface the
            // underlying HC envelope as State C — do NOT report State A for a
            // batch where a later track could not be confirmed.
            if result.isError == true {
                var failureExtras: [String: Any] = [
                    "tool": "logic_tracks",
                    "command": "rename",
                    "failed_track_index": target,
                    "applied": renamed,
                    "underlying": body,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                ]
                if anyRenameWriteAttempted {
                    failureExtras["write_attempted"] = true
                } else if allRenameWriteAttemptsKnown {
                    failureExtras["write_attempted"] = anyRenameWriteAttempted
                } else {
                    failureExtras["write_attempted_known"] = false
                }
                return cleanupApplyStateC(
                    .readbackMismatch,
                    stepID: step.id,
                    hint: "cleanup_apply: rename step '\(step.id)' terminated at track \(target) because "
                        + "the track.rename path did not confirm a verified rename (State B/C).",
                    extras: failureExtras
                )
            }
        }

        // Every target reached verified State A from the underlying rename path.
        return toolTextResult(
            HonestContract.encodeStateA(extras: [
                "op": "project.cleanup_apply",
                "step_id": step.id,
                "tool": "logic_tracks",
                "command": "rename",
                "target_track_indices": targets,
                "applied": renamed,
                "verify_source": "track.rename ax_readback",
            ])
        )
    }

    // MARK: - cleanup_apply helpers

    /// Returns a blocking hint when the audit's inventory is unsafe to act on
    /// (no document, AX occluded, stale track inventory, or a file-vs-AX track
    /// readback gap), else nil. Keeps the stale/occluded/gap gate in one place.
    private static func cleanupApplyInventoryBlocker(_ report: ProjectSessionAudit.AuditReport) -> String? {
        if !report.evidence.hasDocument {
            return "cleanup_apply terminated before mutation: the current automatic audit did not "
                + "confirm an open Logic document."
        }
        if report.evidence.axOccluded {
            return "cleanup_apply terminated before mutation: the bounded automatic audit found "
                + "occluded Accessibility readback, so the plan's targets cannot be trusted."
        }
        let tracksFreshness = report.evidence.tracks.freshness
        if !tracksFreshness.available || tracksFreshness.stale {
            return "cleanup_apply terminated before mutation: the bounded automatic track inventory "
                + "read was unavailable or stale (available=\(tracksFreshness.available), "
                + "stale=\(tracksFreshness.stale))."
        }
        if report.findings.contains(where: { $0.id == "track_readback_gap" }) {
            return "cleanup_apply terminated before mutation: the automatic audit found a "
                + "track_readback_gap, so plan target indices cannot be bound to the live arrange."
        }
        return nil
    }

    /// True when the step is a destructive delete, regardless of how it is
    /// labelled. Belt-and-braces against a future plan that mislabels a delete.
    /// Internal (not private) so the deletion-refusal invariant can be asserted
    /// directly in tests against a synthetic mislabelled delete step.
    static func cleanupApplyIsDeletion(_ step: ProjectSessionAudit.CleanupPlanStep) -> Bool {
        let command = (step.command ?? "").lowercased()
        if command.contains("delete") || command.contains("remove") { return true }
        return step.proposedOperation.lowercased().contains("delete ")
    }

    /// Parse `tracks:0,1,2` (the plan's `target_identifier` form) into sorted,
    /// de-duplicated non-negative indices. Returns [] for any unparseable shape
    /// so the caller fails closed instead of guessing a target.
    static func cleanupApplyTargetIndices(_ identifier: String) -> [Int] {
        let parts = identifier.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == "tracks" else { return [] }
        let csv = parts[1]
        var indices: [Int] = []
        for token in csv.split(separator: ",") {
            guard let value = Int(token.trimmingCharacters(in: .whitespaces)), value >= 0 else {
                return []
            }
            indices.append(value)
        }
        return Array(Set(indices)).sorted()
    }

    enum InspectSessionParse {
        case request(SessionPopulationObservation.Request)
        case rejected(CallTool.Result)
    }

    /// #965: `inspect_session` parameters. A missing key takes the Request
    /// default; a wrong type, an unknown member, or an empty `domains` list is
    /// State C `invalid_params` with nothing captured. `project_ref` has already
    /// been validated against the registry at the top of `handle`; the capture
    /// then compares it with the project the cache actually holds.
    static func inspectSessionRequest(_ params: [String: Value]) -> InspectSessionParse {
        typealias Observation = SessionPopulationObservation
        func reject(_ hint: String) -> InspectSessionParse {
            .rejected(toolInvalidParamsResult(hint, extras: ["write_attempted": false]))
        }

        var scope: Observation.Scope = .wholeProject
        if let raw = params["scope"] {
            let allowed = Observation.Scope.allCases.map(\.rawValue).joined(separator: "|")
            guard let text = raw.stringValue else {
                return reject("'scope' must be a string: \(allowed)")
            }
            guard let parsed = Observation.Scope(rawValue: text) else {
                return reject("'scope' must be one of \(allowed); got '\(text)'")
            }
            scope = parsed
        }

        var domains = Observation.Request.defaultDomains
        if let raw = params["domains"] {
            let allowed = Observation.Domain.allCases.map(\.rawValue).joined(separator: "|")
            guard let array = raw.arrayValue else {
                return reject("'domains' must be an array of \(allowed)")
            }
            var parsed: [Observation.Domain] = []
            for element in array {
                guard let text = element.stringValue else {
                    return reject("'domains' must contain only strings: \(allowed)")
                }
                guard let domain = Observation.Domain(rawValue: text) else {
                    return reject("'domains' member '\(text)' is not one of \(allowed)")
                }
                if !parsed.contains(domain) { parsed.append(domain) }
            }
            guard !parsed.isEmpty else {
                return reject("'domains' must name at least one of \(allowed)")
            }
            domains = parsed
        }

        var allowUINavigation = false
        switch strictBoolParam(params, "allow_ui_navigation") {
        case .missing:
            break
        case .value(let value):
            allowUINavigation = value
        case .invalid(let hint):
            return reject(hint)
        }

        return .request(Observation.Request(
            scope: scope,
            domains: domains,
            allowUINavigation: allowUINavigation,
            projectRef: params["project_ref"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        ))
    }

    /// Resolve the new names for a rename step. `names` (array or CSV) takes precedence;
    /// `new_name` is a single-target convenience. Returns the parsed list as-is
    /// (count is validated against the target count by the caller). A malformed
    /// array rejects the whole input rather than dropping an entry.
    private static func cleanupApplyRenameNames(_ params: [String: Value]) -> [String]? {
        if let raw = params["names"] {
            if let array = raw.arrayValue {
                var names: [String] = []
                for value in array {
                    guard let name = value.stringValue else { return nil }
                    names.append(name)
                }
                return names
            }
            guard let csv = raw.stringValue else { return nil }
            if !csv.isEmpty {
                return csv.split(separator: ",", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
            }
        }
        let single = stringParam(params, "new_name", "name")
        if !single.isEmpty {
            return [single]
        }
        return []
    }

    /// Extract the text body from a CallTool.Result so cleanup_apply can fold
    /// the underlying `track.rename` HC envelope into its own response.
    private static func cleanupApplyResultText(_ result: CallTool.Result) -> String {
        guard let first = result.content.first else { return "" }
        if case .text(let text, _, _) = first { return text }
        return ""
    }

    private static func cleanupApplyResultJSONObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// Build a State C (hard-failure) Honest Contract envelope for cleanup_apply
    /// with the step id always attached for diagnosis.
    private static func cleanupApplyStateC(
        _ error: HonestContract.FailureError,
        stepID: String,
        hint: String,
        extras: [String: Any] = [:]
    ) -> CallTool.Result {
        var merged: [String: Any] = [
            "op": "project.cleanup_apply",
            "step_id": stepID,
        ]
        for (k, v) in extras { merged[k] = v }
        merged["terminal"] = true
        merged["terminal_scope"] = "mcp_request_only"
        merged["safe_to_retry"] = false
        merged["human_intervention_required"] = false
        merged["human_intervention_requests"] = 0
        merged["human_dependent_transitions"] = 0
        return toolTextResult(
            HonestContract.encodeStateC(error: error, hint: hint, extras: merged),
            isError: true
        )
    }

    /// v3.1.2 (P0-3) — invalidate cache on successful project lifecycle
    /// transition. Defensive: only fires when the underlying channel reports
    /// success, so a failed AppleScript leaves the cache untouched (preserves
    /// whatever truth the poller had).
    ///
    /// ADR-003: WHICH commands dirty the cache comes from the registry's
    /// `dirtySections` (currently `new` / `open` / `save_as` / `close` declare
    /// the full section set) — a call site cannot invalidate unless the
    /// registry entry declares impact, so no dispatcher-local list can drift.
    private struct Refusal: Error { let result: CallTool.Result }

    /// The project `save` or `close` means: the one named by `path` or `project_ref`, else the one this
    /// session last opened or read. Empty when there is none; the channel then refuses and names the front one.
    private static func meantProject(
        _ command: String, _ params: [String: Value], cache: StateCache, targetRegistry: TargetRegistry?
    ) async -> Result<[String: String], Refusal> {
        func refused(_ hint: String) -> Result<[String: String], Refusal> {
            audit(command, phase: .rejected, reason: "invalid project")
            return .failure(Refusal(result: toolInvalidParamsResult(hint, extras: ["operation": "project.\(command)"])))
        }
        var path: String?
        if params["path"] != nil {
            let named = stringParam(params, "path")
            guard AppleScriptSafety.isValidProjectPath(named, requireExisting: false) else {
                return refused("\(command) 'path' must be an absolute .logicx project path")
            }
            path = named
        }
        // `handle` has already refused a stale reference.
        if let reference = params["project_ref"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) {
            guard let referenced = await targetRegistry?.resolve(TargetReference(rawValue: reference))?.descriptor.projectFilePath,
                  path.map({ AppleScriptChannel.projectPathsMatch($0, referenced) }) ?? true else {
                return refused("\(command) 'path' and 'project_ref' name different projects")
            }
            path = referenced
        }
        if path == nil { path = await cache.sessionProject }
        return .success(path.map { ["path": $0] } ?? [:])
    }

    /// Copies an explicit `saving` of yes or no; without one, unsaved changes are refused by the channel.
    private static func addSaving(
        _ command: String, _ params: [String: Value], to channelParams: inout [String: String]
    ) -> CallTool.Result? {
        guard params["saving"] != nil else { return nil }
        let saving = stringParam(params, "saving")
        guard ["yes", "no"].contains(saving) else {
            audit(command, phase: .rejected, reason: "invalid saving value")
            return toolInvalidParamsResult(
                "\(command) 'saving' must be one of: yes, no; interactive save prompts are unsupported (got: \(saving))",
                extras: ["operation": "project.\(command)"])
        }
        channelParams["saving"] = saving
        return nil
    }

    private static func envelopeString(_ result: ChannelResult, _ key: String) -> String? {
        ((try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any])?[key] as? String
    }

    private static func invalidateOnSuccess(
        command: String,
        result: ChannelResult,
        cache: StateCache,
        targetRegistry: TargetRegistry?
    ) async {
        guard result.isSuccess,
              let spec = OperationRegistry.spec(
                  tool: ToolID.logicProject.rawValue,
                  command: command
              ),
              !spec.dirtySections.isEmpty else { return }
        await invalidateProjectState(cache: cache, targetRegistry: targetRegistry)
    }

    private static func invalidateProjectState(
        cache: StateCache,
        targetRegistry: TargetRegistry?
    ) async {
        await cache.clearProjectState()
        // ADR-006 coupling fix: the versioned-cache envelope publishes
        // `project_epoch` as ITS cross-project discriminator, so the epoch
        // must advance on lifecycle transitions whenever EITHER consumer is
        // active. Gating on adr002 alone froze the envelope's epoch at 0
        // when only adr006 was enabled (a constant discriminator across
        // project switches). With both flags off the bump has no observable
        // surface, so the either-flag condition is behavior-preserving for
        // the default configuration.
        if FeatureFlags.adr002TargetRef || FeatureFlags.adr006VersionedCache {
            await targetRegistry?.bumpProjectEpoch()
        }
    }

    private static func refreshRegionCache(
        from result: ChannelResult,
        cache: StateCache,
        ifCurrent observedProject: StateCache.ProjectIdentity?
    ) async {
        guard result.isSuccess,
              let payload = try? RegionInfo.decodeInventoryPayload(result.message) else {
            return
        }
        _ = await cache.updateRegions(
            payload.regions.map { $0.asRegionState() },
            complete: payload.isComplete,
            ifCurrent: observedProject
        )
    }

    /// Capture the exact identity-backed, populated-track scan that a stem dry
    /// run publishes. Placeholder/project-file rows are intentionally rejected:
    /// a count is not the index-and-name subject list the plan promises. A
    /// track is a stem subject only when a fresh, complete region inventory
    /// proves that the track contains at least one region.
    private static func stemSubjectInventory(
        params: [String: Value],
        cache: StateCache
    ) async -> ProjectExportStemSubjectInventory? {
        guard let kinds = try? ProjectExportPlanner.artifactKinds(from: params),
              kinds.contains("stem") else {
            return nil
        }
        guard let projects = try? ProjectExportPlanner.projectPaths(from: params),
              projects.count == 1 else {
            return .unavailable(
                reason: "stem export plans one currently scanned project at a time; a batch has no per-project live subject scan"
            )
        }

        let snapshot = await cache.auditSnapshot()
        let now = Date()
        guard !snapshot.axOccluded else {
            return .unavailable(reason: "the live track scan is occluded by a Logic panel or dialog")
        }
        guard snapshot.projectFetchedAt > .distantPast,
              now.timeIntervalSince(snapshot.projectFetchedAt) <= stemSubjectInventoryMaximumAge else {
            return .unavailable(reason: "the observed project identity is stale or has not been read within \(Int(stemSubjectInventoryMaximumAge)) seconds")
        }
        guard snapshot.tracksFetchedAt > .distantPast,
              now.timeIntervalSince(snapshot.tracksFetchedAt) <= stemSubjectInventoryMaximumAge else {
            return .unavailable(reason: "the live track scan is stale or has not completed within \(Int(stemSubjectInventoryMaximumAge)) seconds")
        }
        guard snapshot.regionsFetchedAt > .distantPast,
              now.timeIntervalSince(snapshot.regionsFetchedAt) <= stemSubjectInventoryMaximumAge,
              snapshot.regionsComplete else {
            return .unavailable(reason: "a fresh complete region inventory is required to prove which tracks are populated; call logic_project get_regions right before this")
        }
        let project = snapshot.project
        guard let observedPath = project.filePath, !observedPath.isEmpty else {
            return .unavailable(reason: "the live scan has no observed project identity")
        }
        let expectedPath = URL(fileURLWithPath: projects[0]).standardizedFileURL.path
        let scannedPath = URL(fileURLWithPath: observedPath).standardizedFileURL.path
        guard expectedPath == scannedPath else {
            return .unavailable(
                reason: "the live scan belongs to \(scannedPath), not planned project \(expectedPath)"
            )
        }

        guard snapshot.tracksProjectIdentity?.epoch == snapshot.projectEpoch,
              snapshot.tracksProjectIdentity?.path == scannedPath else {
            return .unavailable(
                reason: "the live track scan is not coherently associated with the observed project identity"
            )
        }
        guard snapshot.regionsProjectIdentity?.epoch == snapshot.projectEpoch,
              snapshot.regionsProjectIdentity?.path == scannedPath else {
            return .unavailable(
                reason: "the complete region inventory is not coherently associated with the observed project identity"
            )
        }

        let tracks = snapshot.tracks
        guard tracks.allSatisfy({ $0.liveIdentityBacked && $0.placeholder != true }) else {
            return .unavailable(
                reason: "the live track scan contains placeholder or identity-unbacked rows"
            )
        }
        let populatedTrackIDs = Set(snapshot.regions.map(\.trackIndex))
        let knownTrackIDs = Set(tracks.map(\.id))
        guard populatedTrackIDs.isSubset(of: knownTrackIDs) else {
            return .unavailable(reason: "the complete region inventory refers to a track absent from the live track scan")
        }
        return .scanned(
            projectPath: scannedPath,
            subjects: tracks
                .filter { populatedTrackIDs.contains($0.id) }
                .map { ProjectExportStemSubject(index: $0.id, name: $0.name) }
        )
    }

    /// H-1 (2026-05-08 enterprise review): audit phases for L1+ project
    /// commands. Splits the prior single `executed` line into three signals
    /// a SIEM can filter on.
    ///
    /// **Contract — v3.4.1:** `executed` is emitted
    /// **immediately before** `router.route(...)` fires, not after. This
    /// records *invocation intent* rather than *outcome*. The reasons:
    ///   - Outcome lives in the channel response (success / hard error).
    ///   - A post-route audit line would be lost if the AppleScript hung
    ///     or the actor died, exactly when audit visibility matters most.
    ///   - SIEM consumers that want the outcome can correlate the
    ///     `executed` line with the channel response by timestamp +
    ///     command name; the contract gives them both signals.
    /// Concretely: an L1 command that passes validation but fails at the
    /// channel level (Logic not running, AppleScript denied) will still
    /// show `[AUDIT] project.<command> executed` followed by an error
    /// envelope on the wire. That is the intended behaviour.
    enum AuditPhase: String, Sendable {
        /// Validation refused the call before any side effect.
        case rejected
        /// Destructive policy returned the confirmation envelope; no route
        /// was attempted, the caller is expected to retry with `confirmed:true`.
        case confirmationRequired = "confirmation_required"
        /// The underlying route was invoked. Success or hard failure is then
        /// captured in the channel response, not the audit line.
        case executed
    }

    /// Emit an audit line for L1+ commands. No-op for L0 (`is_running`,
    /// `get_regions`, etc.) so read-only ops don't pollute the audit log.
    static func audit(_ command: String, phase: AuditPhase, reason: String? = nil) {
        guard DestructivePolicy.needsAuditLog(for: command) else { return }
        if let reason {
            Log.info("[AUDIT] project.\(command) \(phase.rawValue) — \(reason)", subsystem: "project")
        } else {
            Log.info("[AUDIT] project.\(command) \(phase.rawValue)", subsystem: "project")
        }
    }

    private static func runLaunchScript(
        execute: (String) async -> LifecycleExecution,
        isLogicProRunning: () -> Bool,
        sleep: (UInt64) async -> Void,
        traceID: TraceID?
    ) async -> CallTool.Result {
        // #389: no router involved — the launch script IS the external effect, and it is about to
        // run unconditionally, so the immediate emit is an honest observation of the first write.
        guard await recordWriteBoundary(traceID, deadlineStage: "project_launch") else {
            return toolStateCResult(
                .cancelled,
                hint: "The request deadline won before the Logic Pro launch effect began.",
                extras: ["operation": "project.launch", "write_attempted": false]
            )
        }
        let execution = await execute(LogicProTarget.appleScriptTarget().activateByBundleID)
        if let executionError = execution.executionError {
            return toolTextResult("Failed to launch Logic Pro: \(executionError)", isError: true)
        }
        if !execution.timedOut && execution.terminationStatus != 0 {
            let message = execution.stderrOutput.isEmpty
                ? "osascript exited with status \(execution.terminationStatus)"
                : execution.stderrOutput
            return toolTextResult("Failed to launch Logic Pro: \(message)", isError: true)
        }
        let timeout = "timed out after \(Int(ServerConfig.appleScriptTimeout))s"
        for _ in 0..<Int(max(1, ServerConfig.appleScriptTimeout * 10)) {
            if isLogicProRunning() {
                return toolTextResult(execution.timedOut
                    ? "Logic Pro is running after launch; AppleScript activation \(timeout)"
                    : "Logic Pro launched")
            }
            await sleep(100_000_000)
        }
        return toolTextResult(
            execution.timedOut
                ? "Failed to launch Logic Pro: \(timeout)"
                : "Lifecycle command completed but Logic Pro did not reach expected running state",
            isError: true
        )
    }

    /// MCP values as Foundation objects, for parsers written against JSON.
    static func foundationParams(_ params: [String: Value]) -> [String: Any] {
        guard let data = try? JSONEncoder().encode(params),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }

    static func executeAppleScript(
        _ script: String,
        executableURL: URL = URL(fileURLWithPath: "/usr/bin/osascript")
    ) async -> LifecycleExecution {
        let result = BoundedProcessRunner.run(
            executable: executableURL.path,
            arguments: ["-e", script],
            timeout: ServerConfig.appleScriptTimeout,
            outputLimitBytes: 32 * 1024
        )

        switch result {
        case let .spawnFailed(message):
            return LifecycleExecution(
                executionError: message,
                timedOut: false,
                terminationStatus: -1,
                stderrOutput: ""
            )
        case .timedOut:
            return LifecycleExecution(
                executionError: nil,
                timedOut: true,
                terminationStatus: -1,
                stderrOutput: ""
            )
        case let .completed(output):
            return LifecycleExecution(
                executionError: nil,
                timedOut: false,
                terminationStatus: output.exitCode,
                stderrOutput: output.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }
}
