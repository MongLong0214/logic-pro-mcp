import Foundation
import MCP

struct MixerDispatcher: OperationTraceDispatching {
    /// The bank directions `bank` takes; the operation registry's parameter contract reads the same
    /// list (#957).
    static let bankDirections = ["left", "right"]

    // Keeps dispatcher cases auditable against the registry so fallback cannot bypass strict validation.
    static let handledCommands: Set<String> = OperationRegistry.commands(for: .logicMixer)
    static let notExposedCommands: Set<String> = [
        "set_send", "set_output", "set_input", "toggle_eq", "reset_strip", "bypass_plugin", "set_plugin_param",
    ]

    private static func verifiedOpInProgressResult(_ operation: String) -> CallTool.Result {
        toolTextResult(.error(HonestContract.encodeStateC(
            error: .verifiedOpInProgress,
            hint: "Another verified UI acquisition is in progress; this MCP request terminated before writing.",
            extras: [
                "operation": operation,
                "verified": false,
                "write_attempted": false,
                "safe_to_retry": true,
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
            ]
        )))
    }

    static let tool = commandTool(
        name: "logic_mixer",
        description: "ensure_aux_bus_verified -> {track or target_ref, project_ref?, via?: send|output, bus?: 1..256, name?, level_db?, output?}. Preview the exact connection and bus first. An existing connection needs no write. To execute, repeat the same params with the returned idempotency_key and confirmed_plan_hash, confirmed:true and, for a new Aux, allow_create_aux:true. Retry that exact request after a lost answer. remove_aux_bus_verified -> {receipt, confirmed:true} checks the original session journal and current source, Aux, tracks and consumers before cleanup. get_side_chain_verified -> {track or target_ref, project_ref?, slot, plugin_name} reads the plug-in's Side Chain source. set_side_chain_verified takes the same selectors plus source and optional expected_current, each {kind: none} | {kind: bus, number} | {kind: input, ports} | {kind: track, name}. Both close the plug-in window if they opened it. " +
        "set_send_mode_verified -> {target_ref: mix_..., project_ref?: prj_..., ordinal: Int >= 0, mode: post_pan|post_fader|pre_fader, expected_current: same}. Requires the complete checked native mode menu and exact occupied control/source under stopped transport. One owned mode leaf preserves destination/raw level/bypass/Independent Pan/population, then independently verifies the new mode; no-op sends no mode leaf. Missing/ambiguous/unreadable evidence refuses, unknown after is State B with no guessed inverse. No physical screen-slot, canonical, Saga or general mode claim. set_send_level_verified -> {target_ref: mix_..., project_ref?: prj_..., ordinal: Int >= 0, level_db: String, expected_current: String}. level_db and expected_current in dB as Logic writes them (\"-6.0\", \"-∞\"). Moves that send's own level knob until Logic shows the level; a level between two of its steps is refused with both of them (neighbouring_levels) and nothing moved. Nothing is clicked, typed or focused, and the transport may run. An already matching level moves nothing. get_send_bypass_verified -> {target_ref: mix_..., project_ref?: prj_..., ordinal: Int >= 0} independently reads the exact occupied send checkbox, checked route, raw level and checked non-routing titles; it reports the actual checkbox action names/status. set_send_bypass_verified -> same target/ordinal plus bypassed: literal Bool and expected_current: literal Bool. A changing call requires stopped transport and one supported exact-checkbox AXPress with independent strict Boolean after-read and protected control/source/population. Already equal is a verified zero-press no-op. Unknown or changed after-state is State B, with no guessed inverse; no track/index selectors or physical screen-slot inference. set_send_output_verified -> {target_ref: mix_..., project_ref?: prj_..., ordinal: Int >= 0, destination: {kind: physical, ports: [a,b]} | {kind: stereo_output} | {kind: bus, number: 1..256} | {kind: no_send}, expected_current: physical/stereo/bus shape, replace_existing: true} addresses an occupied send at its exact source-census ordinal. Explicit fresh sole-empty creation instead requires expected_current:{kind:no_send}, replace_existing:false and destination:{kind:stereo_output}; ambiguous empty slots refuse. A bus requires an existing receiver and a clear observed loop path before popup acquisition and again at the final press; unreadable dependencies refuse. A bus no strip reads as its input is refused (bus_has_no_receiver) unless allow_create_aux:true is given with replace_existing:true and a bus destination: Logic then creates the Aux strip itself, and State A additionally requires exactly one added strip that reads that Bus as its input, the renewed original source and every other strip's description, Sends and input unchanged, with no inverse published (the Aux stays). After any send write the strip reference is stale: call inspect_session with allow_ui_navigation:true for a fresh one, and a removal without it is refused before writing. no_send removes only a completely observed singleton occupied send: State A requires original-header source renewal, one independently observed empty anchor and preserved physical population. No Send is distinct from No Output. Fresh creation requires a retained original-header association, exact current empty control/path, checked No Send before and independent occupied Stereo after; the returned send_ordinal_after is observed, not reused from the empty slot. No public removed-send inverse is accepted. Replacement State A requires fresh checked after evidence and preserved unique slot/level/bypass/raw non-routing checkmarks. Retired source renewal requires its original retained header and a complete singleton correspondence; fresh references are required for explicit occupied-route inverse. Source/focus loss or unknown after-state is unverified; no automatic inverse or ordinal/name adoption after retirement. Other Send levels, Aux creation other than through allow_create_aux and format conversion are not supported. " +
        "set_input_bus_verified -> {target_ref: mix_..., project_ref?: prj_..., destination: {kind: bus, number: 1..256}, expected_current: same shape, replace_existing: true} replaces only a checked bus input on an exact physical-output sink with every send observed empty and stopped transport. No track/index fallback, general partial-graph write, physical input, aux creation or format conversion. State A requires agreeing checked before/after input menus, checked physical output and unchanged population; popup and typed renewal custody are checked separately. After source retirement, fresh references are required for any explicit inverse; no automatic undo. " +
        "get_input_bus_verified -> {target_ref: mix_..., project_ref?: prj_...} is bus_only: reads a checked Bus 1..256 input from the exact retained physical Mixer source. No track/index selectors, input setter, values, destinations or physical-input classification. Two agreeing owned menu-checkmark reads and original source custody after cleanup are required; owned popup cleanup is attempted and reported separately; no destination leaf is pressed. Popup/focus restoration is reported separately; lost source custody after Cancel refuses. No receiver identity, graph completeness, atomic snapshot or native qualification claim. get_send_destination_verified -> {target_ref: mix_..., project_ref?: prj_..., ordinal: Int >= 0} reads the checked destination of the retained occupied send at the source census ordinal in logic://mixer send_slots, not its screen slot number. Empty/unsupported/unreadable sends refuse before navigation. Bus, stereo output and physical pairs only; no destination leaf, level or bypass write, endpoint/receiver edge or graph completeness claim. Popup/focus restoration is reported separately. get_output_verified -> {target_ref: mix_..., project_ref?: prj_...} reads the current checked output of the exact physical Mixer source by opening and cancelling its popup. No indices, values or destinations. State A is two agreeing host checkmark reads under preserved source/menu custody, not a routing graph or atomic snapshot. No audio write; popup/focus restoration is reported separately and may be not_restored. Mixer actions in Logic Pro. Commands: set_send_mode_verified, set_send_level_verified, get_send_bypass_verified, set_send_bypass_verified, set_send_output_verified, set_input_bus_verified, get_input_bus_verified, get_send_destination_verified, get_output_verified, set_volume, set_pan, set_master_volume, insert_plugin, remove_plugin, bank, set_output_verified, ensure_aux_bus_verified, remove_aux_bus_verified, get_side_chain_verified, set_side_chain_verified. BREAKING since v3.3.0: commands that address a track by index require explicit `track` (Int ≥ 0) — pre-v3.3.0 missing `track` defaulted to 0 and silently mutated the first track; this now returns an error. Params: set_volume -> { track: Int (required, ≥ 0), level_db: String in dB as Logic writes it, \"-6.0\" or \"-∞\" } moves that track's own fader until Logic shows the level (level_db in the reply). A level between two of Logic's steps is refused with both of them (neighbouring_levels) and nothing moved; the 0 to 1 value of earlier versions is refused; set_pan -> { track: Int (required, ≥ 0), value: Float (-1.0..1.0) } moves that track's own pan knob to the nearest of Logic's 128 steps; set_master_volume -> { level_db: as for set_volume } moves the fader of Logic's Master strip; the reply carries its name (strip). Refused with nothing moved unless exactly one Master strip is shown in the Mixer: not with the Master/VCA filter off, or in a project without one. Already at the level: State A, nothing moved; bank -> { direction: \"left\"|\"right\" (required), count?: Int (1..31, default 1) } moves the MCU fader-bank window by eight strips per step and is MCU-only; each step is one press followed by its own readback, the MCU LCD upper row that names the eight visible strips, and the walk stops at the first step that did not move (banks_moved/banks_requested/bank_presses_sent/step_windows): State A (verify_source:mcu_lcd_upper_row, window_before/window_after/strips) only when every step got a fresh upper-row write that differs from that step's snapshot, State B noop_unobservable when the first step redraws unchanged (identical six-character names cannot confirm a move) or echo_timeout when no redraw arrives, State B readback_mismatch when some steps moved and the next redrew unchanged (the end of the mixer in that direction), and State C readback_unavailable with write_attempted:false BEFORE any press when the upper row has never been received on this server; insert_plugin -> { track: Int or target_ref: String (trk_/mix_), slot?: Int (default: the first empty Audio FX slot; an occupied slot is refused, never replaced), plugin_name: any stock Audio FX in the measured menu canon, e.g. Gain, Compressor, Channel EQ, DeEsser 2, Pitch Correction, ChromaVerb, Space Designer, Tape Delay, confirmed: true, configuration?: String, expected_input_bus?: Int } via AX mixer slot. track is the index of the TRACK in logic://tracks, never a Mixer position: its strip is the one that carries the track's name, and the call is refused with nothing pressed when that name is not unique among the tracks and among the visible strips. A strip without a track (an Aux, Stereo Out) is named by its mix_ target_ref. For a send effect use the receiving strip's mix_ target_ref and its bus number (1..256) as expected_input_bus. The receiver must be unique among visible strips; the new plug-in and the existing ones are read back. The last segment of Logic's plug-in menu is the CHANNEL CONFIGURATION (Stereo, Mono, Mono->Stereo, Dual Mono), which belongs to the strip and not to the request, so it is read off the menu this call opens: the spec's preference wins when the strip offers it, a menu with exactly one entry has no choice to make, and several entries with none preferred are REFUSED rather than picking a channel layout on the operator's behalf. Supply `configuration` to choose in that case — it is honoured only when the strip actually offers it, and a value the strip lacks fails closed instead of silently falling back. The refusal lists what the strip offered, so the legal values come back from the failure. State A of insert_plugin carries `inverse`, the remove_plugin call that undoes it. remove_plugin -> { track: Int or target_ref: String (as insert_plugin), slot: Int, plugin_name: String (the plug-in expected in that slot; a stock name such as Pitch Correction also matches its slot name PitchCor), confirmed: true } empties that one occupied Audio FX slot by pressing No Plug-in in the slot's own plug-in menu; refused before any press when the slot is empty, unreadable or holds another plug-in. State A only when the whole chain reads back with that slot empty and every other slot unchanged; it carries `inverse`, the insert_plugin call that puts the plug-in back (null for a plug-in insert_plugin cannot name). set_output_verified -> { track: Int (>= 0, the TRACK as for insert_plugin) or target_ref: String (trk_/mix_), destination: {kind:\"bus\", number:1..256} | {kind:\"physical\", ports:[a,b]} | {kind:\"stereo_output\"}, expected_current?: same shape or {kind:\"no_output\"} } also accepts destination no_output only for a current held physical source in the Stereo Output/No Output pair, with mandatory matching expected_current. It sets one visible Mixer strip's output through its output popup and reads the SAME strip's output slot back: State A (verify_source ax_output_slot, before, after, changed, strip_count_before/after, menu_path, popup_menu_state) only when the slot reads the destination and the strip count did not move; other already-in-place destinations are State A changed:false with nothing pressed; No Output no-op remains unsupported. Refused with nothing pressed (State C): No Output changes outside that bounded pair or without the retained output-only approval in canonical execution (unsupported_state; legacy No Output destination is invalid_params), current output unreadable or unclassifiable (readback_unavailable) or No Output outside that bounded pair (unsupported_state), expected_current differs (stale_snapshot), transport playing/recording (unsupported_state) or unreadable (transport_state_unknown), a bus assignment that would close a loop (routing_cycle) or whose loop check meets a strip that does not say where its signal goes (routing_dependency_unknown), a bus no other strip reads as its input (bus_has_no_receiver: Logic would create an aux, and this command has no creation authority). Refused with the popup closed and nothing selected: a destination the popup does not offer as exactly one entry under its own submenu (element_not_found destination_not_offered, ambiguous_target_name when a title repeats, or menu_not_read when an entry on the way did not read); for a bus, the loop and receiver checks made again with the popup open, right before the press (read_with_popup_open). After the press: slot unreadable is State B readback_unavailable, a different destination State B readback_mismatch, and a strip count that moved State C unexpected_side_effect (strip_created) with nothing cleaned up. There is no undo. To restore, call again with the reply's before as destination and its after as expected_current; that call is checked like any other, so it can be refused (the old bus with no other strip reading it any more is bus_has_no_receiver) or end in State C when the strip count moves (a physical pair no strip used before). ADR-002 (on by default; disable with LOGIC_MCP_ADR002_TARGET_REF=0): set_volume, set_pan, insert_plugin and remove_plugin ALSO accept a session-stable { target_ref: String } from logic://tracks (trk_…) or logic://mixer (mix_…) that resolves to the addressed mixer strip in place of explicit track/index; a trk_ reference combined with track/index must agree or the op fails closed (stale_target_reference); a physical mix_ reference must not be combined with track/index because its Arrange association is not established; when the kill-switch is set, any supplied target_ref fails closed with target_ref_unavailable; omit target_ref to use the explicit track/index path.",
        commandDescription: "Mixer command to execute"
    )

    /// What every refusal of a Send write that says "stale" must also say: earlier Send calls in the same sequence may
    /// already have changed the project, so the caller re-checks the same target and repeats only the step still
    /// needed instead of replaying the sequence. The channel's own refusals carry the same advice.
    static let sendStaleGuidance =
        " Earlier Send calls may have changed the project. Read the current strip and Send state, confirm the same "
        + "target, then repeat only the step still needed. Do not replay the whole sequence."

    /// One place for the registered command: the dispatcher's early refusals (missing retained association, expired
    /// reference) return before the channel is reached and used to carry neither the guidance nor a consistent
    /// `safe_to_retry`.
    static func withSendStaleGuidance(_ result: CallTool.Result) -> CallTool.Result {
        guard case .text(let raw, _, _)? = result.content.first,
              let data = raw.data(using: .utf8),
              var body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              body["state"] as? String == "C",
              ["stale_snapshot", "stale_target_reference"].contains(body["error"] as? String ?? ""),
              body["write_attempted"] as? Bool == false else { return result }
        body["safe_to_retry"] = false
        let hint = body["hint"] as? String ?? ""
        if !hint.contains("repeat only the step still needed"), !hint.contains("retry only the step still needed") {
            body["hint"] = hint + sendStaleGuidance
        }
        guard let rewritten = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]),
              let text = String(data: rewritten, encoding: .utf8) else { return result }
        return toolTextResult(text, isError: result.isError ?? false)
    }

    struct LevelRefusal: Error { let result: CallTool.Result }

    private static let sendLevelExample = #"{"target_ref":"mix_…","ordinal":0,"level_db":"-6.0","expected_current":"-∞"}"#
    private static let levelExamples = [
        "set_volume": #"{"track":0,"level_db":"-6.0"}"#,
        "set_master_volume": #"{"level_db":"-6.0"}"#,
        "set_send_level_verified": sendLevelExample,
        "ensure_aux_bus_verified": #"{"track":0,"via":"send","level_db":"-6.0"}"#,
    ]

    private static func levelRefusal(_ command: String, _ hint: String) -> CallTool.Result {
        toolInvalidParamsResult(
            "\(command) \(hint) Nothing was moved. Use dB as Logic displays it, for example \(levelExamples[command] ?? ""). \"-∞\" is silence.",
            extras: ["operation": "mixer.\(command)", "write_attempted": false])
    }

    private static func levelParam(_ params: [String: Value], command: String) -> Result<String, LevelRefusal> {
        let level: Double?
        switch params["level_db"] {
        case .string(let text)?: level = AccessibilityChannel.level(text)
        case .int(let number)?: level = Double(number)
        case .double(let number)? where number.isFinite: level = number
        default: level = nil
        }
        guard let level else { return .failure(.init(result: levelRefusal(command, "needs 'level_db'."))) }
        return .success(level == -.infinity ? "-∞" : String(level))
    }

    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache,
        sagaJournal: SagaJournal? = nil,
        targetRegistry: TargetRegistry? = nil,
        liveTrackName: (@Sendable (Int) -> String?)? = nil,
        liveTrackNames: (@Sendable () -> [Int: String]?)? = nil,
        verifiedGate: VerifiedOpGate = .shared
    ) async -> CallTool.Result {
        if ["set_output_verified", "set_send_output_verified", "set_input_bus_verified", "set_side_chain_verified"].contains(command),
           let receipt = params["inverse_id"], receipt.stringValue?.isEmpty != false {
            return toolInvalidParamsResult("inverse_id must be a nonempty string")
        }
        // Refuse before target resolution or Aux journal replay, even alongside a valid level_db.
        if levelExamples[command] != nil,
           let key = ["value", "volume", "level"].first(where: { params[$0] != nil }) {
            return levelRefusal(command, "refuses the 0 to 1 '\(key)'.")
        }
        func dispatch() async -> CallTool.Result {
            await handleCommand(command: command, params: params, router: router, cache: cache,
                targetRegistry: targetRegistry, liveTrackName: liveTrackName, liveTrackNames: liveTrackNames,
                verifiedGate: verifiedGate)
        }
        // Check wire types before approval. The journal helper also accepts normalized channel tokens.
        if command == "ensure_aux_bus_verified" {
            for field in ["track", "bus"] where params[field] != nil && intParamOrNil(params, field) == nil {
                return toolInvalidParamsResult("\(command) '\(field)' must be an integer.")
            }
            if let output = params["output"], output.objectValue == nil {
                return toolInvalidParamsResult("\(command) 'output' must be an object.")
            }
            if params["level_db"] != nil, case .failure(let refusal) = levelParam(params, command: command) {
                return refusal.result
            }
        }
        if command == "ensure_aux_bus_verified" || command == "remove_aux_bus_verified" {
            let lifetime = await targetRegistry?.projectLifetime
            return await auxRequest(command, params, sagaJournal, projectEpoch: lifetime?.epoch ?? 0,
                                    epochReason: lifetime?.reason, dispatch)
        }
        let result = await dispatch()
        return command == "set_send_output_verified" ? withSendStaleGuidance(result) : result
    }

    // Replay precedes target resolution: the write itself may have invalidated the original mix_ ref.
    static func auxRequest(_ command: String, _ params: [String: Value], _ journal: SagaJournal?,
                           projectEpoch: UInt64 = 0, epochReason: String? = nil,
                           _ dispatch: () async -> CallTool.Result) async -> CallTool.Result {
        let session = await journal?.auxSession(for: projectEpoch)
        if journal != nil && session == nil {
            return toolStateCResult(.staleSnapshot, hint: "The project changed. Preview again.", extras: ["write_attempted": false])
        }
        let removing = command == "remove_aux_bus_verified"
        let stringFields = removing ? ["receipt"] : ["idempotency_key", "confirmed_plan_hash", "name", "via"]
        for field in stringFields where params[field] != nil && params[field]?.stringValue == nil {
            return toolInvalidParamsResult("\(command) '\(field)' must be a string.")
        }
        if case .invalid(let hint) = strictBoolParam(params, "confirmed") { return toolInvalidParamsResult(hint) }
        if case .invalid(let hint) = strictBoolParam(params, "allow_create_aux") { return toolInvalidParamsResult(hint) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let intent = params.filter { !["confirmed", "confirmed_plan_hash", "idempotency_key", "allow_create_aux"].contains($0.key) }
        guard let intentData = try? encoder.encode(intent) else { return toolInvalidParamsResult("Invalid Aux request.") }
        let request = AuxBus.digest(intentData)
        guard case .value(true) = strictBoolParam(params, "confirmed") else {
            if removing { return await dispatch() } // existing L2 prompt
            guard params["confirmed_plan_hash"] == nil, params["idempotency_key"] == nil else {
                return toolInvalidParamsResult("Approval requires confirmed:true.")
            }
            return await AuxBus.$execution.withValue(.init(session: session, request: request, journal: journal)) { await dispatch() }
        }
        guard let journal else { return toolInvalidParamsResult("Aux writes require the session saga journal.") }
        let receipt = params["receipt"]?.stringValue ?? ""
        let key = removing ? "remove_" + receipt : params["idempotency_key"]?.stringValue ?? ""
        let hash = params["confirmed_plan_hash"]?.stringValue
        guard key.utf8.count <= SagaWire.maxIdempotencyKeyBytes,
              removing ? receipt.hasPrefix("auxbus_") : (key.hasPrefix("auxbus_") && hash?.count == 64) else {
            return toolInvalidParamsResult("Use the receipt or the exact idempotency_key and confirmed_plan_hash from preview.")
        }
        if removing, case .completed(let creation)? = await journal.record(for: receipt),
           let original = creation.auxReceipt, original.session != session {
            return toolStateCResult(.staleSnapshot, hint: "This receipt belongs to an earlier project.",
                                    extras: ["write_attempted": false, "project_epoch": projectEpoch,
                                             "project_epoch_reason": epochReason ?? "unavailable"])
        }
        guard let data = try? encoder.encode(params) else { return toolInvalidParamsResult("Invalid Aux request.") }
        let plan = SagaPlan(steps: [], idempotencyKey: key, canonicalPlanID: command,
                            canonicalDigest: AuxBus.digest(Data(String(projectEpoch).utf8) + data))
        let claim: SagaJournal.Claim
        switch await journal.begin(plan) {
        case .started(let started): claim = started
        case .completed(let outcome):
            // A replay has its own request trace, but never crosses another write boundary.
            let traceID = await startTraceIfEnabled(command: command)
            return await finalizeTrace(toolTextResult(outcome.body, isError: outcome.isError), traceID: traceID)
        case .outcomeEvicted(let terminal): return SagaWire.outcomeUnavailable(key, terminal: terminal)
        case .conflict:
            return SagaWire.scopedStateC(.idempotencyKeyConflict, hint: "This key belongs to another request or project.",
                extras: ["idempotency_key": key, "write_attempted": false])
        case .capacityExceeded: return SagaWire.journalCapacityExceeded(key)
        case .cancelled: return SagaWire.scopedStateC(.staleSnapshot, hint: "Cancelled. Inspect the bus before further writes.", extras: ["idempotency_key": key])
        case .inProgress, .cancellationRequested: return verifiedOpInProgressResult("mixer." + command)
        }
        let execution = AuxBus.Execution(session: session, request: request, journal: journal, claim: claim,
                                         key: key, hash: hash, create: params["allow_create_aux"] == .bool(true))
        let result = await AuxBus.$execution.withValue(execution) { await dispatch() }
        guard case .text(let body, _, _)? = result.content.first else {
            _ = await journal.finalizeReturningWinner(claim, proposed: .init(body: "Unknown Aux outcome. Inspect the Mixer.", isError: true))
            return result
        }
        let outcome = SagaJournal.StoredOutcome(body: body, isError: result.isError ?? false)
        if let fields = SagaWire.jsonObject(body) as? [String: Any],
           removing || fields["aux_selection_refused"] as? Bool == true,
           fields["state"] as? String == "C", fields["write_attempted"] as? Bool == false {
            await journal.finishGateRefusal(claim, cancellationOutcome: outcome)
            return result
        }
        let winner = await journal.finalizeReturningWinner(claim, proposed: outcome).body
        return toolTextResult(winner.body, isError: winner.isError)
    }

    private static func handleCommand(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache,
        targetRegistry: TargetRegistry? = nil,
        // ADR-002 F5 — live AX track-header reader for the mutation-boundary
        // identity cross-check. Deliberately nil by default so the deterministic
        // test suite never reaches into live AX; production wires the real reader
        // at the single dispatch chokepoint (server + saga). When nil the guard
        // is a no-op — but the target_ref path is only reachable behind the
        // off-by-default flag, and every production entry point supplies it.
        liveTrackName: (@Sendable (Int) -> String?)? = nil,
        liveTrackNames: (@Sendable () -> [Int: String]?)? = nil,
        verifiedGate: VerifiedOpGate = .shared
    ) async -> CallTool.Result {
        if let projectFailure = await TargetRefResolver.validateProjectReference(
            params,
            targetRegistry: targetRegistry,
            operation: "mixer.\(command)"
        ) {
            return projectFailure
        }

        // insert_plugin and remove_plugin: a `mix_` reference names the strip itself; a `trk_` reference or
        // an index names a track, whose strip the channel proves by name.
        func insertTarget(_ command: String, _ indexKeys: [String]) async -> TargetRefResolver.Outcome {
            await TargetRefResolver.resolveMutationIndex(
                params, targetRegistry: targetRegistry, cache: cache, operation: "mixer.\(command)", indexKeys: indexKeys,
                invalidIndexResult: toolInvalidParamsResult(
                    "\(command) requires a 'target_ref' or an explicit non-conflicting "
                        + indexKeys.map { "'\($0)'" }.joined(separator: ", ") + " (Int >= 0)"),
                acceptedKinds: [.track, .mixerStrip], liveTrackName: liveTrackName, liveTrackNames: liveTrackNames)
        }
        func withInsertTarget(
            _ target: TargetRefResolver.Resolved, _ traceID: TraceID?, _ route: @Sendable ([String: String]) async -> ChannelResult
        ) async -> ChannelResult {
            let physical = target.binding?.physicalMixerStrip
            return await withWriteBoundaryArmed(traceID) {
                await AXMixerStripBinding.$current.withValue(physical) {
                    await route(physical == nil ? ["track": String(target.index)] : [:])
                }
            }
        }

        switch command {
        case "set_send_level_verified":
            let operation = "mixer.set_send_level_verified"
            guard params.keys.allSatisfy({ ["target_ref", "project_ref", "ordinal", "level_db", "expected_current"].contains($0) }),
                  params["target_ref"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                  let ordinal = intParamOrNil(params, "ordinal"), ordinal >= 0,
                  let desired = params["level_db"]?.stringValue, AccessibilityChannel.sendLevelToken(desired) != nil,
                  let expected = params["expected_current"]?.stringValue, AccessibilityChannel.sendLevelToken(expected) != nil else {
                return levelRefusal(command, "needs a physical Mixer target_ref, occupied ordinal and string levels.")
            }
            guard verifiedGate.tryAcquire() else {
                return verifiedOpInProgressResult(operation)
            }
            defer { verifiedGate.release() }
            switch await TargetRefResolver.resolveMutationIndex(params, targetRegistry: targetRegistry, cache: cache,
                operation: operation, invalidIndexResult: toolInvalidParamsResult("A physical Mixer target_ref is required"),
                acceptedKinds: [.mixerStrip]) {
            case .failure(let result): return result
            case .success(let resolved):
                guard let physical = resolved.binding?.physicalMixerStrip, let reference = resolved.reference else {
                    return TargetRefResolver.staleTargetReferenceResult(params["target_ref"]?.stringValue, operation: operation)
                }
                let pair: AccessibilityChannel.HeldSelectionAssociation.Pair?
                if let targetRegistry {
                    pair = await cache.retainedMixerAssociation(reference: reference, source: physical,
                        snapshot: await targetRegistry.currentSnapshot)
                } else { pair = nil }
                let traceID = await startTraceIfEnabled(command: command)
                let result = await withWriteBoundaryArmed(traceID) {
                    await AXMixerStripBinding.$current.withValue(physical) {
                        await AXMixerStripBinding.$outputAssociation.withValue(pair) {
                            await routedTextResult(router, operation: operation, params: ["ordinal": String(ordinal),
                                "level_db": desired, "expected_current": expected])
                        }
                    }
                }
                return await finalizeTrace(TargetRefResolver.addEvidence(reference,
                    fingerprint: resolved.binding?.observedFingerprint, to: result), traceID: traceID)
            }
        case "get_send_bypass_verified", "set_send_bypass_verified":
            let writing = command == "set_send_bypass_verified", operation = "mixer.\(command)"
            let allowed = writing ? ["target_ref", "project_ref", "ordinal", "bypassed", "expected_current"]
                : ["target_ref", "project_ref", "ordinal"]
            guard params.keys.allSatisfy({ allowed.contains($0) }),
                  params["target_ref"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                  let ordinal = intParamOrNil(params, "ordinal"), ordinal >= 0 else {
                return toolInvalidParamsResult("An exact physical Mixer target_ref and occupied source-census ordinal are required", extras: ["write_attempted": false])
            }
            var channelParams = ["ordinal": String(ordinal)]
            if writing {
                guard case .value(let desired) = strictBoolParam(params, "bypassed"),
                      case .value(let expected) = strictBoolParam(params, "expected_current") else {
                    return toolInvalidParamsResult("bypassed and expected_current must be literal Booleans")
                }
                channelParams["bypassed"] = desired ? "true" : "false"
                channelParams["expected_current"] = expected ? "true" : "false"
            }
            guard verifiedGate.tryAcquire() else {
                return verifiedOpInProgressResult(operation)
            }
            defer { verifiedGate.release() }
            switch await TargetRefResolver.resolveMutationIndex(params, targetRegistry: targetRegistry,
                cache: cache, operation: operation, invalidIndexResult: toolInvalidParamsResult("A physical Mixer target_ref is required"),
                acceptedKinds: [.mixerStrip]) {
            case .failure(let result): return result
            case .success(let resolved):
                guard let physical = resolved.binding?.physicalMixerStrip, let reference = resolved.reference,
                      let targetRegistry else {
                    return TargetRefResolver.staleTargetReferenceResult(params["target_ref"]?.stringValue, operation: operation)
                }
                let traceID = writing ? await startTraceIfEnabled(command: command) : nil
                let routedParams = channelParams
                let work: @Sendable () async -> CallTool.Result = {
                    await AXMixerStripBinding.$current.withValue(physical) {
                        await routedTextResult(router, operation: operation, params: routedParams)
                    }
                }
                let result = writing ? await withWriteBoundaryArmed(traceID) { await work() } : await work()
                return await finalizeTrace(TargetRefResolver.addEvidence(reference,
                    fingerprint: resolved.binding?.observedFingerprint, to: result), traceID: traceID)
            }
        case "set_send_mode_verified":
            let operation = "mixer.set_send_mode_verified"
            guard params.keys.allSatisfy({ ["target_ref", "project_ref", "ordinal", "mode", "expected_current"].contains($0) }),
                  params["target_ref"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                  let ordinal = intParamOrNil(params, "ordinal"), ordinal >= 0,
                  let desired = params["mode"]?.stringValue, AccessibilityChannel.SendMode(rawValue: desired) != nil,
                  let expected = params["expected_current"]?.stringValue, AccessibilityChannel.SendMode(rawValue: expected) != nil else {
                return toolInvalidParamsResult("set_send_mode_verified requires an exact physical Mixer target_ref, source-census ordinal and explicit post_pan/post_fader/pre_fader mode and expected_current")
            }
            guard verifiedGate.tryAcquire() else {
                return verifiedOpInProgressResult(operation)
            }
            defer { verifiedGate.release() }
            switch await TargetRefResolver.resolveMutationIndex(params, targetRegistry: targetRegistry,
                cache: cache, operation: operation, invalidIndexResult: toolInvalidParamsResult("An exact physical Mixer target_ref is required"),
                acceptedKinds: [.mixerStrip]) {
            case .failure(let result): return result
            case .success(let resolved):
                guard let physical = resolved.binding?.physicalMixerStrip, let reference = resolved.reference,
                      let targetRegistry,
                      let pair = await cache.retainedMixerAssociation(reference: reference, source: physical,
                        snapshot: await targetRegistry.currentSnapshot) else {
                    return toolTextResult(.error(HonestContract.encodeStateC(error: .staleSnapshot,
                        hint: "The exact occupied Send's retained original-header association was unavailable; "
                            + "this MCP request terminated before writing.",
                        extras: [
                            "operation": operation,
                            "write_attempted": false,
                            "terminal": true,
                            "terminal_scope": "mcp_request_only",
                            "safe_to_retry": false,
                            "automatic_precondition_attempts_exhausted": true,
                            "human_intervention_required": false,
                            "human_intervention_requests": 0,
                            "human_dependent_transitions": 0,
                        ])))
                }
                let traceID = await startTraceIfEnabled(command: command)
                let result = await withWriteBoundaryArmed(traceID) {
                    await AXMixerStripBinding.$current.withValue(physical) {
                        await AXMixerStripBinding.$outputAssociation.withValue(pair) {
                            await routedTextResult(router, operation: operation, params: ["ordinal": String(ordinal),
                                "mode": desired, "expected_current": expected])
                        }
                    }
                }
                return await finalizeTrace(TargetRefResolver.addEvidence(reference,
                    fingerprint: resolved.binding?.observedFingerprint, to: result), traceID: traceID)
            }
        case "set_send_output_verified":
            let operation = "mixer.set_send_output_verified"
            let inverse = params["inverse_id"].map { ["inverse_id": $0.stringValue ?? ""] } ?? [:]
            let allowed = ["inverse_id", "target_ref", "project_ref", "ordinal", "destination", "expected_current", "replace_existing", "allow_create_aux"]
            func isOutputSink(_ assignment: OutputAssignment) -> Bool {
                switch assignment { case .stereoOutput, .physical, .bus: true; default: false }
            }
            let removing = params["destination"] == .object(["kind": .string("no_send")])
            let destination = params["destination"].flatMap { Self.outputAssignmentParam($0, field: "destination").assignment }
            let creating = params["expected_current"] == .object(["kind": .string("no_send")])
                && params["replace_existing"] == .bool(false) && destination == .stereoOutput
            let expected = params["expected_current"].flatMap { Self.outputAssignmentParam($0, field: "expected_current").assignment }
            // Creating an Aux strip is a side effect of choosing an unused Bus; it needs its own literal opt-in.
            let createAux: Bool
            switch strictBoolParam(params, "allow_create_aux") {
            case .missing: createAux = false
            case .value(let value): createAux = value
            case .invalid: return toolInvalidParamsResult("allow_create_aux, when given, must be a literal boolean; true applies only to replacing an occupied send with {kind:bus}")
            }
            if createAux {
                guard !creating, !removing, case .bus? = destination else {
                    return toolInvalidParamsResult("allow_create_aux:true applies only to replacing an occupied send with {kind:bus, number:N}, replace_existing:true")
                }
            }
            guard params.keys.allSatisfy({ allowed.contains($0) }),
                  params["target_ref"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                  let ordinal = intParamOrNil(params, "ordinal"), ordinal >= 0,
                  creating || { if case .value(true) = strictBoolParam(params, "replace_existing") { return true }; return false }(),
                  params["destination"] != nil,
                  removing || destination.map(isOutputSink) == true,
                  creating || expected.map(isOutputSink) == true else {
                return toolInvalidParamsResult("set_send_output_verified requires an exact physical Mixer target_ref and source-census ordinal: occupied physical/stereo/existing-bus replacement requires replace_existing:true; fresh sole-empty Stereo creation requires expected_current:no_send and replace_existing:false. "
                    + Self.busCreationHint)
            }
            guard verifiedGate.tryAcquire() else {
                return verifiedOpInProgressResult(operation)
            }
            defer { verifiedGate.release() }
            switch await TargetRefResolver.resolveMutationIndex(params, targetRegistry: targetRegistry,
                cache: cache, operation: operation,
                invalidIndexResult: toolInvalidParamsResult("An exact physical Mixer target_ref is required"),
                acceptedKinds: [.mixerStrip]) {
            case .failure(let result): return result
            case .success(let resolved):
                guard let physical = resolved.binding?.physicalMixerStrip, let reference = resolved.reference,
                      let targetRegistry else {
                    return TargetRefResolver.staleTargetReferenceResult(params["target_ref"]?.stringValue, operation: operation)
                }
                let cachedPair = await cache.retainedMixerAssociation(reference: reference, source: physical,
                    snapshot: await targetRegistry.currentSnapshot)
                let pair: AccessibilityChannel.HeldSelectionAssociation.Pair?
                let currentPhysical: AXMixerStripBinding.Binding
                if let checked = SendRemovalSagaAdapter.checkedSourcePair {
                    if let renewal = SendRemovalSagaAdapter.checkedReadRenewal {
                        let direct = renewal.original.matches(physical)
                            && renewal.originalTrack.matches(checked.track)
                        let chained = SendRemovalSagaAdapter.checkedOutputHandoff.map { output in
                            output.registered.strip.matches(physical)
                                && output.current.strip.matches(renewal.original)
                                && output.current.track.matches(renewal.originalTrack)
                        } ?? false
                        let registeredTrack = SendRemovalSagaAdapter.checkedOutputHandoff?.registered.track
                            ?? checked.track
                        guard (direct || chained),
                              renewal.pair.track.matches(checked.track), renewal.pair.strip.matches(checked.strip),
                              cachedPair.map({ $0.strip.matches(physical) && $0.track.matches(registeredTrack) }) ?? true,
                              renewal.permits(runtime: checked.track.runtime) else {
                            return TargetRefResolver.staleTargetReferenceResult(reference.rawValue, operation: operation)
                        }
                        // A genuine owned input-read receipt carries this request
                        // to its original header's current physical source only.
                        // Resolution, cache, TTL and the original ref stay untouched.
                        currentPhysical = renewal.pair.strip
                    } else if let output = SendRemovalSagaAdapter.checkedOutputHandoff {
                        guard output.registered.strip.matches(physical),
                              output.current.track.matches(checked.track), output.current.strip.matches(checked.strip),
                              cachedPair.map({ $0.strip.matches(physical)
                                  && $0.track.matches(output.registered.track) }) ?? true,
                              checked.track.currentIndex() != nil,
                              checked.strip.currentIndex(runtime: checked.track.runtime) != nil,
                              (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else {
                            return TargetRefResolver.staleTargetReferenceResult(reference.rawValue, operation: operation)
                        }
                        currentPhysical = output.current.strip
                    } else {
                        guard checked.strip.matches(physical),
                          cachedPair.map({ $0.strip.matches(checked.strip) && $0.track.matches(checked.track) }) ?? true,
                          checked.track.currentIndex() != nil,
                          physical.currentIndex(runtime: checked.track.runtime) != nil,
                          (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else {
                        return TargetRefResolver.staleTargetReferenceResult(reference.rawValue, operation: operation)
                        }
                        currentPhysical = physical
                    }
                    // Request-local history only. The native writer still proves
                    // the source/control and independently renews its own effect.
                    // No cache entry, TTL, reference or unstarted plan is renewed.
                    pair = checked
                } else { pair = cachedPair; currentPhysical = physical }
                if creating, pair == nil {
                    return toolTextResult(.error(HonestContract.encodeStateC(error: .staleSnapshot,
                        hint: Self.freshCreationAssociationHint,
                        extras: [
                            "operation": operation,
                            "write_attempted": false,
                            "terminal": true,
                            "terminal_scope": "mcp_request_only",
                            "safe_to_retry": false,
                            "automatic_precondition_attempts_exhausted": true,
                            "human_intervention_required": false,
                            "human_intervention_requests": 0,
                            "human_dependent_transitions": 0,
                        ])))
                }
                if removing, pair == nil {
                    return toolTextResult(.error(HonestContract.encodeStateC(error: .staleSnapshot,
                        hint: Self.sendRemovalAssociationHint,
                        extras: [
                            "operation": operation,
                            "write_attempted": false,
                            "terminal": true,
                            "terminal_scope": "mcp_request_only",
                            "safe_to_retry": true,
                            "automatic_precondition_attempts_exhausted": true,
                            "human_intervention_required": false,
                            "human_intervention_requests": 0,
                            "human_dependent_transitions": 0,
                        ])))
                }
                // Logic 13 answers the choice by drawing the strip anew, and only this pair finds it again.
                if destination != expected, pair == nil {
                    return toolTextResult(.error(HonestContract.encodeStateC(error: .staleSnapshot,
                        hint: "The changed Send's retained original-header association was unavailable; "
                            + "this MCP request terminated before writing.",
                        extras: [
                            "operation": operation,
                            "write_attempted": false,
                            "terminal": true,
                            "terminal_scope": "mcp_request_only",
                            "safe_to_retry": false,
                            "automatic_precondition_attempts_exhausted": true,
                            "human_intervention_required": false,
                            "human_intervention_requests": 0,
                            "human_dependent_transitions": 0,
                        ])))
                }
                let traceID = await startTraceIfEnabled(command: command)
                let routed = await withWriteBoundaryArmed(traceID) {
                    await AXMixerStripBinding.$current.withValue(currentPhysical) {
                        await AXMixerStripBinding.$outputAssociation.withValue(pair) {
                            await routedTextResult(router, operation: operation, params: ["send_ordinal": String(ordinal),
                                "destination": removing ? "no_send" : destination?.token ?? "",
                                "expected_current": creating ? "no_send" : expected?.token ?? "",
                                "replace_existing": creating ? "false" : "true"]
                                .merging(inverse) { first, _ in first }
                                .merging(createAux ? ["allow_create_aux": "true"] : [:]) { first, _ in first })
                        }
                    }
                }
                return await finalizeTrace(TargetRefResolver.addEvidence(reference,
                    fingerprint: resolved.binding?.observedFingerprint, to: routed), traceID: traceID)
            }
        case "set_input_bus_verified":
            let operation = "mixer.set_input_bus_verified"
            let inverse = params["inverse_id"].map { ["inverse_id": $0.stringValue ?? ""] } ?? [:]
            let allowed = ["inverse_id", "target_ref", "project_ref", "destination", "expected_current", "replace_existing"]
            guard params.keys.allSatisfy({ allowed.contains($0) }),
                  params["target_ref"]?.stringValue?.isEmpty == false,
                  case .value(true) = strictBoolParam(params, "replace_existing"),
                  let rawDestination = params["destination"], let rawExpected = params["expected_current"],
                  case .bus(let destination)? = Self.outputAssignmentParam(rawDestination, field: "destination").assignment,
                  case .bus(let expected)? = Self.outputAssignmentParam(rawExpected, field: "expected_current").assignment else {
                return toolInvalidParamsResult("set_input_bus_verified requires only a physical Mixer target_ref, Bus 1..256 destination and expected_current, and replace_existing:true")
            }
            guard verifiedGate.tryAcquire() else {
                return verifiedOpInProgressResult(operation)
            }
            defer { verifiedGate.release() }
            switch await TargetRefResolver.resolveMutationIndex(params, targetRegistry: targetRegistry,
                cache: cache, operation: operation,
                invalidIndexResult: toolInvalidParamsResult("A physical Mixer target_ref is required"),
                acceptedKinds: [.mixerStrip]) {
            case .failure(let result): return result
            case .success(let resolved):
                guard let physical = resolved.binding?.physicalMixerStrip, let reference = resolved.reference,
                      let targetRegistry else {
                    return TargetRefResolver.staleTargetReferenceResult(params["target_ref"]?.stringValue, operation: operation)
                }
                let pair = await cache.retainedMixerAssociation(reference: reference, source: physical,
                    snapshot: await targetRegistry.currentSnapshot)
                let traceID = await startTraceIfEnabled(command: command)
                let routed = await withWriteBoundaryArmed(traceID) {
                    await AXMixerStripBinding.$current.withValue(physical) {
                        await AXMixerStripBinding.$outputAssociation.withValue(pair) {
                            await routedTextResult(router, operation: operation, params: [
                                "destination": OutputAssignment.bus(destination).token,
                                "expected_current": OutputAssignment.bus(expected).token, "replace_existing": "true"].merging(inverse) { first, _ in first })
                        }
                    }
                }
                return await finalizeTrace(TargetRefResolver.addEvidence(reference,
                    fingerprint: resolved.binding?.observedFingerprint, to: routed), traceID: traceID)
            }
        case "get_output_verified", "get_input_bus_verified", "get_send_destination_verified":
            let operation = "mixer.\(command)"
            let isSend = command == "get_send_destination_verified"
            let allowed = isSend ? ["target_ref", "project_ref", "ordinal"] : ["target_ref", "project_ref"]
            guard params.keys.allSatisfy({ allowed.contains($0) }),
                  params["target_ref"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
                return toolInvalidParamsResult("\(command) requires a current physical Mixer target_ref; no track/index selectors or write inputs are accepted", extras: ["write_attempted": false])
            }
            let ordinal = isSend ? intParamOrNil(params,"ordinal") : nil
            guard !isSend || ordinal.map({ $0 >= 0 }) == true else {
                return toolInvalidParamsResult("get_send_destination_verified requires a nonnegative integer ordinal from send_slots")
            }
            guard verifiedGate.tryAcquire() else {
                return verifiedOpInProgressResult(operation)
            }
            defer { verifiedGate.release() }
            switch await TargetRefResolver.resolveMutationIndex(params, targetRegistry: targetRegistry,
                cache: cache, operation: operation,
                invalidIndexResult: toolInvalidParamsResult("\(command) requires a physical Mixer target_ref"),
                acceptedKinds: [.mixerStrip]) {
            case .failure(let result): return result
            case .success(let resolved):
                guard let physical = resolved.binding?.physicalMixerStrip, let targetRegistry,
                      let reference = resolved.reference else {
                    return TargetRefResolver.staleTargetReferenceResult(params["target_ref"]?.stringValue, operation: operation)
                }
                let inputAssociation = command == "get_input_bus_verified"
                    ? await cache.retainedMixerAssociation(reference: reference, source: physical,
                        snapshot: await targetRegistry.currentSnapshot) : nil
                let read = await AXMixerStripBinding.$current.withValue(physical) {
                    await AXMixerStripBinding.$outputAssociation.withValue(
                        command == "get_input_bus_verified" ? inputAssociation : AXMixerStripBinding.outputAssociation) {
                        await router.route(operation: operation, params: ordinal.map { ["ordinal":String($0)] } ?? [:])
                    }
                }
                guard !Task.isCancelled, await targetRegistry.resolve(reference) != nil,
                      await TargetRefResolver.validateProjectReference(params, targetRegistry: targetRegistry, operation: operation) == nil else {
                    return toolTextResult(AccessibilityChannel.outputReadContextFailure(read, operation: operation))
                }
                return TargetRefResolver.addEvidence(reference, fingerprint: resolved.binding?.observedFingerprint,
                    to: toolTextResult(read))
            }
        case "set_volume":
            let level: String
            switch Self.levelParam(params, command: command) {
            case .success(let text): level = text
            case .failure(let refusal): return refusal.result
            }
            // RB-1.a (2026-05-08 enterprise review): pre-fix this defaulted
            // missing `track` to 0, so a malformed caller silently mutated
            // the first track's fader. Mixer writes are not undoable from
            // the operator's seat — missing/invalid target now fails closed.
            let index: Int
            let resolvedReference: TargetReference?
            let resolvedFingerprint: String?
            let physical: AXMixerStripBinding.Binding?
            switch await TargetRefResolver.resolveMutationIndex(
                params,
                targetRegistry: targetRegistry,
                cache: cache,
                operation: "mixer.set_volume",
                indexKeys: ["track", "index"],
                invalidIndexResult: toolInvalidParamsResult(
                    "set_volume requires explicit 'track' or non-conflicting 'index' (Int >= 0)"
                ),
                acceptedKinds: [.track, .mixerStrip],
                liveTrackName: liveTrackName,
                liveTrackNames: liveTrackNames
            ) {
            case .success(let resolved):
                index = resolved.index
                resolvedReference = resolved.reference
                resolvedFingerprint = resolved.binding?.observedFingerprint
                physical = resolved.binding?.physicalMixerStrip
            case .failure(let result):
                return result
            }
            let traceID = await startTraceIfEnabled(command: command)
            let routed = await withWriteBoundaryArmed(traceID) {
                await AXMixerStripBinding.$current.withValue(physical) {
                    await routedTextResult(router, operation: "mixer.set_volume", params: [
                    "index": String(index),
                    "level_db": level,
                    ])
                }
            }
            let result = TargetRefResolver.addEvidence(
                resolvedReference,
                fingerprint: resolvedFingerprint,
                to: routed
            )
            return await finalizeTrace(result, traceID: traceID)

        case "set_pan":
            // RB-1.a — same fail-closed treatment as set_volume.
            let index: Int
            let resolvedReference: TargetReference?
            let resolvedFingerprint: String?
            let physical: AXMixerStripBinding.Binding?
            switch await TargetRefResolver.resolveMutationIndex(
                params,
                targetRegistry: targetRegistry,
                cache: cache,
                operation: "mixer.set_pan",
                indexKeys: ["track", "index"],
                invalidIndexResult: toolInvalidParamsResult(
                    "set_pan requires explicit 'track' or non-conflicting 'index' (Int >= 0)"
                ),
                acceptedKinds: [.track, .mixerStrip],
                liveTrackName: liveTrackName,
                liveTrackNames: liveTrackNames
            ) {
            case .success(let resolved):
                index = resolved.index
                resolvedReference = resolved.reference
                resolvedFingerprint = resolved.binding?.observedFingerprint
                physical = resolved.binding?.physicalMixerStrip
            case .failure(let result):
                return result
            }
            guard let pan = doubleParamOrNil(params, "value", "pan") else {
                return toolInvalidParamsResult(
                    "set_pan requires explicit numeric 'value' or 'pan'"
                )
            }
            guard (-1.0...1.0).contains(pan) else {
                return toolInvalidParamsResult(
                    "set_pan 'value' must be in -1.0..1.0 (got \(pan))"
                )
            }
            let traceID = await startTraceIfEnabled(command: command)
            let routed = await withWriteBoundaryArmed(traceID) {
                await AXMixerStripBinding.$current.withValue(physical) {
                    await routedTextResult(router, operation: "mixer.set_pan", params: [
                    "index": String(index),
                    "pan": String(pan),
                    ])
                }
            }
            let result = TargetRefResolver.addEvidence(
                resolvedReference,
                fingerprint: resolvedFingerprint,
                to: routed
            )
            return await finalizeTrace(result, traceID: traceID)

        case "set_send":
            return notExposedCommandResult(
                operation: "mixer.set_send",
                reason: "Nothing was moved. For a send level in dB use set_send_level_verified \(sendLevelExample)"
            )

        case "set_output":
            // #291 R2 keeps this answering not-exposed rather than aliasing it: the verified command
            // takes a typed `destination` object this one never had, so an alias would give an old
            // name a new contract instead of a working implementation of the old one.
            return notExposedCommandResult(operation: "mixer.set_output")

        case "set_output_verified":
            let index: Int
            let resolvedReference: TargetReference?
            let resolvedFingerprint: String?
            let physical: AXMixerStripBinding.Binding?
            var trackAssociation: AccessibilityChannel.HeldSelectionAssociation.Pair?
            switch await TargetRefResolver.resolveMutationIndex(
                params,
                targetRegistry: targetRegistry,
                cache: cache,
                operation: "mixer.set_output_verified",
                indexKeys: ["track", "index"],
                invalidIndexResult: toolInvalidParamsResult(
                    "set_output_verified requires explicit 'track' or non-conflicting 'index' (Int >= 0), "
                        + "or a 'target_ref'"
                ),
                acceptedKinds: [.track, .mixerStrip],
                liveTrackName: liveTrackName,
                liveTrackNames: liveTrackNames
            ) {
            case .success(let resolved):
                index = resolved.index
                resolvedReference = resolved.reference
                resolvedFingerprint = resolved.binding?.observedFingerprint
                if let reference = resolved.reference, resolved.binding?.kind == .track {
                    guard let track = resolved.binding?.physicalTrack, let targetRegistry,
                          let pair = await cache.retainedTrackMixerAssociation(reference: reference,
                            track: track, snapshot: await targetRegistry.currentSnapshot) else {
                        return TargetRefResolver.staleTargetReferenceResult(reference.rawValue,
                            operation: "mixer.set_output_verified",
                            hint: "The track reference has no current retained physical Mixer association. Capture an actual association or use a fresh physical Mixer reference; nothing was pressed.")
                    }
                    physical = pair.strip
                    trackAssociation = pair
                } else {
                    physical = resolved.binding?.physicalMixerStrip
                }
            case .failure(let result):
                return result
            }
            guard let rawDestination = params["destination"] else {
                return toolInvalidParamsResult(
                    "set_output_verified requires 'destination': {kind:\"bus\", number:N}, "
                        + "{kind:\"physical\", ports:[a,b]}, {kind:\"stereo_output\"}, or bounded physical-source {kind:\"no_output\"}"
                )
            }
            let parsedDestination = Self.outputAssignmentParam(rawDestination, field: "destination")
            guard let destination = parsedDestination.assignment else {
                return toolInvalidParamsResult(parsedDestination.problem ?? "invalid 'destination'")
            }
            var routedParams = ["destination": destination.token]
            if let rawExpected = params["expected_current"] {
                let parsedExpected = Self.outputAssignmentParam(rawExpected, field: "expected_current")
                guard let expected = parsedExpected.assignment else {
                    return toolInvalidParamsResult(parsedExpected.problem ?? "invalid 'expected_current'")
                }
                routedParams["expected_current"] = expected.token
            }
            if let id = params["inverse_id"] { routedParams["inverse_id"] = id.stringValue ?? "" }
            routedParams["index"] = String(index)
            let outputAssociation: AccessibilityChannel.HeldSelectionAssociation.Pair?
            if let trackAssociation {
                outputAssociation = trackAssociation
            } else if let physical, let resolvedReference, let targetRegistry {
                outputAssociation = await cache.retainedMixerAssociation(reference: resolvedReference,
                    source: physical, snapshot: await targetRegistry.currentSnapshot)
            } else { outputAssociation = nil }
            let traceID = await startTraceIfEnabled(command: command)
            let routed = await withWriteBoundaryArmed(traceID) {
                await AXMixerStripBinding.$current.withValue(physical) {
                    await AXMixerStripBinding.$outputAssociation.withValue(outputAssociation) {
                        await routedTextResult(router, operation: "mixer.set_output_verified", params: routedParams)
                    }
                }
            }
            let result = TargetRefResolver.addEvidence(
                resolvedReference,
                fingerprint: resolvedFingerprint,
                to: routed
            )
            return await finalizeTrace(result, traceID: traceID)

        case "set_input":
            return notExposedCommandResult(operation: "mixer.set_input")

        case "set_master_volume":
            let level: String
            switch Self.levelParam(params, command: command) {
            case .success(let text): level = text
            case .failure(let refusal): return refusal.result
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await routedTextResult(router, operation: "mixer.set_master_volume", params: [
                    "level_db": level,
                ])
            }
            return await finalizeTrace(result, traceID: traceID)

        case "bank":
            // #862: a bank step is a Mackie Control button press whose only readback is the MCU LCD
            // upper row, so the operation is MCU-only like set_master_volume. Both params are
            // settled BEFORE the trace starts: a refusal here must not read as an attempted write.
            let direction = stringParam(params, "direction")
            guard Self.bankDirections.contains(direction) else {
                return toolInvalidParamsResult(
                    "bank requires 'direction' of exactly \"left\" or \"right\" (got \"\(direction)\")",
                    extras: ["operation": "mixer.bank"]
                )
            }
            // A missing `count` means one step. A PRESENT but unparseable count is refused rather
            // than defaulted: `intParamOrNil` returns nil for both cases, and letting garbage
            // collapse to 1 would press the bank button on a request the caller did not make.
            let count: Int
            if params["count"] == nil {
                count = 1
            } else {
                guard let parsed = intParamOrNil(params, "count"), (1...31).contains(parsed) else {
                    return toolInvalidParamsResult(
                        "bank 'count' must be an Int in 1...31 (default 1 when omitted)",
                        extras: ["operation": "mixer.bank"]
                    )
                }
                count = parsed
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await routedTextResult(router, operation: "mixer.bank", params: [
                    "direction": direction,
                    "count": String(count),
                ])
            }
            return await finalizeTrace(result, traceID: traceID)

        case "toggle_eq":
            return notExposedCommandResult(operation: "mixer.toggle_eq")

        case "reset_strip":
            return notExposedCommandResult(operation: "mixer.reset_strip")

        case "insert_plugin":
            let target: TargetRefResolver.Resolved
            switch await insertTarget(command, ["track", "track_index", "index"]) {
            case .success(let resolved): target = resolved
            case .failure(let result): return result
            }
            let expectedBus = intParamOrNil(params, "expected_input_bus")
            if params["expected_input_bus"] != nil, !(1...256).contains(expectedBus ?? 0) {
                return toolInvalidParamsResult("insert_plugin expected_input_bus must be a bus number from 1 to 256")
            }
            // Optional: omitted, the plug-in goes into the first empty Audio FX slot.
            let slot = intParamOrNil(params, "slot", "insert")
            if params["slot"] != nil || params["insert"] != nil, (slot ?? -1) < 0 {
                return toolInvalidParamsResult(
                    "insert_plugin 'slot' or 'insert' must be a non-conflicting Int >= 0 when given"
                )
            }
            let pluginName = stringParam(params, "plugin_name", "plugin", "name")
            guard let spec = AccessibilityChannel.pluginInsertSpec(named: pluginName) else {
                return toolInvalidParamsResult(
                    "insert_plugin unsupported plugin '\(pluginName)': its menu path is not in the measured canon (stock Audio FX only, e.g. Gain, Compressor, Channel EQ, DeEsser 2, ChromaVerb)",
                    extras: ["operation": "mixer.insert_plugin"]
                )
            }
            switch strictBoolParam(params, "confirmed") {
            case .missing, .value(false):
                // ADR-003: the prompt level comes from the registry's
                // ConfirmationPolicy, never a local literal. Falls back to the
                // stricter "L2" only if the registry entry ever went missing
                // (over-prompting is the safe drift direction; the census test
                // pins the entry so this cannot silently relax).
                let level = DestructivePolicy.promptLabel(
                    of: OperationRegistry.spec(
                        tool: ToolID.logicMixer.rawValue,
                        command: "insert_plugin"
                    )?.confirmation ?? .l2
                ) ?? "L2"
                return toolTextResult(
                    DestructivePolicy.terminalConfirmationResponse(
                        command: "insert_plugin",
                        level: level
                    ),
                    isError: true
                )
            case .value(true):
                break
            case .invalid(let hint):
                return toolInvalidParamsResult("insert_plugin \(hint)")
            }
            let traceID = await startTraceIfEnabled(command: command)
            let channelResult = await withInsertTarget(target, traceID) { routedTarget in
                var routed = routedTarget
                routed["plugin_name"] = spec.canonicalName
                if let slot { routed["slot"] = String(slot) }
                if let expectedBus { routed["expected_input_bus"] = String(expectedBus) }
                // #871 — forward the caller's channel configuration. This map is built EXPLICITLY
                // rather than passed through, which is why the parameter reached the registry's
                // allow-list and the channel's reader and still did nothing on the first live run:
                // a param the dispatcher does not name is a param the channel never sees.
                let configuration = stringParam(params, "configuration", "channel_configuration")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !configuration.isEmpty {
                    routed["configuration"] = configuration
                }
                return await router.route(operation: "plugin.insert", params: routed)
            }
            if FeatureFlags.adr002TargetRef, channelResultIsVerified(channelResult) {
                await targetRegistry?.bumpTopologyGeneration()
            }
            let result = toolTextResult(channelResult)
            return await finalizeTrace(result, traceID: traceID)

        case "remove_plugin":
            // #1618 — the inverse of insert_plugin: empties one occupied slot named by track, slot
            // and the plug-in expected there.
            let target: TargetRefResolver.Resolved
            switch await insertTarget(command, ["track"]) {
            case .success(let resolved): target = resolved
            case .failure(let result): return result
            }
            guard let slot = intParamOrNil(params, "slot"), slot >= 0 else {
                return toolInvalidParamsResult("remove_plugin requires explicit 'slot' (Int >= 0)")
            }
            let pluginName = stringParam(params, "plugin_name").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pluginName.isEmpty else {
                return toolInvalidParamsResult(
                    "remove_plugin requires 'plugin_name': the plug-in expected in that slot")
            }
            switch strictBoolParam(params, "confirmed") {
            case .missing, .value(false):
                let level = DestructivePolicy.promptLabel(
                    of: OperationRegistry.spec(
                        tool: ToolID.logicMixer.rawValue, command: "remove_plugin"
                    )?.confirmation ?? .l2
                ) ?? "L2"
                return toolTextResult(
                    DestructivePolicy.terminalConfirmationResponse(command: "remove_plugin", level: level),
                    isError: true
                )
            case .value(true):
                break
            case .invalid(let hint):
                return toolInvalidParamsResult("remove_plugin \(hint)")
            }
            let traceID = await startTraceIfEnabled(command: command)
            let channelResult = await withInsertTarget(target, traceID) { routedTarget in
                await router.route(operation: "plugin.remove", params: routedTarget.merging(
                    ["slot": String(slot), "plugin_name": pluginName]) { _, new in new })
            }
            if FeatureFlags.adr002TargetRef, channelResultIsVerified(channelResult) {
                await targetRegistry?.bumpTopologyGeneration()
            }
            return await finalizeTrace(toolTextResult(channelResult), traceID: traceID)

        case "ensure_aux_bus_verified":
            let target: TargetRefResolver.Resolved
            switch await insertTarget(command, ["track"]) {
            case .success(let resolved): target = resolved
            case .failure(let result): return result
            }
            var asked = ["via": params["via"] == nil ? "send" : stringParam(params, "via")]
            guard let via = AuxBus.Via(rawValue: asked["via"] ?? "") else {
                return toolInvalidParamsResult("ensure_aux_bus_verified 'via' is \"send\" or \"output\"")
            }
            if params["bus"] != nil {
                guard let bus = intParamOrNil(params, "bus"), OutputAssignment.busNumbers.contains(bus) else {
                    return toolInvalidParamsResult("ensure_aux_bus_verified 'bus' must be an integer from 1 to 256")
                }
                asked["bus"] = String(bus)
            }
            if params["name"] != nil {
                let name = params["name"]?.stringValue ?? ""
                if let problem = TrackDispatcher.renameNameFailure(name) { return toolInvalidParamsResult("ensure_aux_bus_verified 'name': \(problem)") }
                asked["name"] = name
            }
            if params["level_db"] != nil {
                guard via == .send else {
                    return toolInvalidParamsResult("ensure_aux_bus_verified 'level_db' is the level of the send; it does not go with via \"output\"")
                }
                switch Self.levelParam(params, command: command) {
                case .success(let text): asked["level_db"] = text
                case .failure(let refusal): return refusal.result
                }
            }
            if let raw = params["output"] {
                let parsed = Self.outputAssignmentParam(raw, field: "output")
                guard let output = parsed.assignment, output != .noOutput else {
                    return toolInvalidParamsResult(parsed.problem ?? "'output' must be a bus, a physical pair or stereo_output")
                }
                asked["output"] = output.token
            }
            let traceID = await startTraceIfEnabled(command: command)
            let sent = asked
            let channelResult = await withInsertTarget(target, traceID) { routed in
                await router.route(operation: "mixer.ensure_aux_bus_verified", params: routed.merging(sent) { _, new in new })
            }
            if FeatureFlags.adr002TargetRef,
               (SagaWire.jsonObject(channelResult.message) as? [String: Any])?["write_attempted"] as? Bool == true {
                await targetRegistry?.bumpTopologyGeneration()
            }
            return await finalizeTrace(toolTextResult(channelResult), traceID: traceID)

        case "remove_aux_bus_verified":
            let receipt = params["receipt"]?.stringValue ?? ""
            guard !receipt.isEmpty else {
                return toolInvalidParamsResult("remove_aux_bus_verified requires 'receipt', the one ensure_aux_bus_verified answered with")
            }
            switch strictBoolParam(params, "confirmed") {
            case .missing, .value(false):
                let level = DestructivePolicy.promptLabel(
                    of: OperationRegistry.spec(tool: ToolID.logicMixer.rawValue, command: command)?.confirmation ?? .l2) ?? "L2"
                return toolTextResult(DestructivePolicy.terminalConfirmationResponse(command: command, level: level), isError: true)
            case .value(true): break
            case .invalid(let hint): return toolInvalidParamsResult("remove_aux_bus_verified \(hint)")
            }
            let traceID = await startTraceIfEnabled(command: command)
            let channelResult = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "mixer.remove_aux_bus_verified", params: ["receipt": receipt])
            }
            if FeatureFlags.adr002TargetRef,
               (SagaWire.jsonObject(channelResult.message) as? [String: Any])?["write_attempted"] as? Bool == true {
                await targetRegistry?.bumpTopologyGeneration()
            }
            return await finalizeTrace(toolTextResult(channelResult), traceID: traceID)

        case "get_side_chain_verified", "set_side_chain_verified":
            let writing = command == "set_side_chain_verified"
            let target: TargetRefResolver.Resolved
            switch await insertTarget(command, ["track"]) {
            case .success(let resolved): target = resolved
            case .failure(let result): return result
            }
            guard let slot = intParamOrNil(params, "slot"), slot >= 0 else {
                return toolInvalidParamsResult("\(command) requires explicit 'slot' (Int >= 0)")
            }
            let pluginName = (params["plugin_name"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pluginName.isEmpty else {
                return toolInvalidParamsResult("\(command) requires 'plugin_name': the plug-in expected in that slot")
            }
            var asked = ["slot": String(slot), "plugin_name": pluginName]
            if writing {
                if let ref = target.reference { asked["target_ref"] = ref.rawValue }
                if let id = params["inverse_id"] {
                    guard let token = id.stringValue, !token.isEmpty else { return toolInvalidParamsResult("Invalid inverse_id") }
                    asked["inverse_id"] = token
                }
                for field in ["source", "expected_current"] {
                    guard let raw = params[field] else {
                        if field == "source" { return toolInvalidParamsResult("set_side_chain_verified requires 'source': \(SideChainSource.shape)") }
                        continue
                    }
                    let parsed = SideChainSource.parse(raw)
                    guard let source = parsed.value else { return toolInvalidParamsResult("'\(field)': \(parsed.problem ?? SideChainSource.shape)") }
                    asked[field] = source.token
                }
            }
            let operation = "mixer.\(command)", sent = asked
            let traceID = await startTraceIfEnabled(command: command)
            let channelResult = await withInsertTarget(target, traceID) { routed in
                await router.route(operation: operation, params: routed.merging(sent) { _, new in new })
            }
            return await finalizeTrace(toolTextResult(channelResult), traceID: traceID)

        case "bypass_plugin":
            return notExposedCommandResult(
                operation: "mixer.bypass_plugin",
                reason: "use logic_plugins set_bypass_verified"
            )

        case "set_plugin_param":
            // It sent a controller to whatever the selected track holds: nothing says that a Scripter is
            // there, which parameter moved, or that any did.
            return notExposedCommandResult(
                operation: "mixer.set_plugin_param",
                reason: "it could not say which parameter it moved, so nothing is sent; use logic_plugins "
                    + "set_param_verified, which names the plug-in and the parameter and reads the value back"
            )

        default:
            return Self.unhandledCommandResult(command, label: "mixer")
        }
    }

    /// #291 R2 — a `{kind, number|ports}` object as an `OutputAssignment`, or what is wrong with it.
    /// Unknown keys are refused rather than ignored, so a misspelt `ports` is not read as a bus.
    static let freshCreationAssociationHint =
        "Fresh-empty creation's retained original-header association was unavailable; this MCP request "
        + "terminated before writing. Call inspect_session with allow_ui_navigation:true (Tracks mixer view, List "
        + "Editors closed) and use the mixer_strip_ref it returns; its associations.coverage must not be "
        + "unavailable. Nothing was written."
    static let sendRemovalAssociationHint =
        "The send's retained original-header association was unavailable, so the removal could not be verified; "
        + "this MCP request terminated before writing. A strip reference issued after a send write has no association: "
        + "call inspect_session with allow_ui_navigation:true (Tracks mixer view, List Editors closed) and use the "
        + "mixer_strip_ref it returns. Nothing was written."
    static let busCreationHint =
        "A fresh Send is created to stereo_output only. To send to a bus, create the Stereo Send first, run "
        + "inspect_session with allow_ui_navigation:true for a fresh strip reference, then call again with "
        + "replace_existing:true, expected_current:{kind:stereo_output} and destination {kind:bus, number:N}. A bus "
        + "no strip reads as its input needs allow_create_aux:true: Logic then creates the Aux strip itself."

    static func outputAssignmentParam(
        _ value: Value,
        field: String
    ) -> (assignment: OutputAssignment?, problem: String?) {
        guard let object = value.objectValue else {
            return (nil, "'\(field)' must be an object: {kind, number} or {kind, ports}")
        }
        let unknown = Set(object.keys).subtracting(["kind", "number", "ports"])
        guard unknown.isEmpty else {
            return (nil, "'\(field)' has unknown key(s): \(unknown.sorted().joined(separator: ", "))")
        }
        guard let kind = object["kind"]?.stringValue else {
            return (nil, "'\(field)' needs a string 'kind'")
        }
        func integer(_ raw: Value) -> Int? {
            if let int = raw.intValue { return int }
            if let double = raw.doubleValue, double.isFinite { return Int(exactly: double) }
            return nil
        }
        var number: Int?
        if let raw = object["number"] {
            guard let parsed = integer(raw) else { return (nil, "'\(field).number' must be an integer") }
            number = parsed
        }
        var ports: [Int]?
        if let raw = object["ports"] {
            guard let array = raw.arrayValue else { return (nil, "'\(field).ports' must be an array") }
            let parsed = array.compactMap(integer)
            guard parsed.count == array.count else {
                return (nil, "'\(field).ports' must hold integers only")
            }
            ports = parsed
        }
        let made = OutputAssignment.make(kind: kind, number: number, ports: ports)
        if let problem = made.problem {
            return (nil, "'\(field)': \(problem)")
        }
        return (made.value, nil)
    }
}
