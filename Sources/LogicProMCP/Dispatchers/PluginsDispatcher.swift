import Foundation
import MCP

/// Global serialization gate for verified mutating ops (R14): AX UI state is a
/// shared resource, so at most one editor-acquiring read/write/insert may be in flight
/// server-wide. A second concurrent request is refused with State C
/// `verified_op_in_progress` (`safe_to_retry:true`) rather than interleaving.
/// `get_inventory` is non-mutating and is NOT gated.
final class VerifiedOpGate: @unchecked Sendable {
    static let shared = VerifiedOpGate()
    private let lock = NSLock()
    private var inProgress = false

    /// Try to acquire the gate. Returns false if a verified op is already
    /// running. The caller MUST call `release()` when done (use defer).
    func tryAcquire() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if inProgress { return false }
        inProgress = true
        return true
    }

    func release() {
        lock.lock()
        inProgress = false
        lock.unlock()
    }
}

/// A single release for one acquired existing gate, including terminal/defer
/// paths. A later request's gate must never be released by an old defer.
final class VerifiedPluginSagaLease: @unchecked Sendable {
    private let lock = NSLock()
    private let gate: VerifiedOpGate
    private var active = true
    private var closing = false
    private var workers = 0
    init?(gate: VerifiedOpGate) {
        guard gate.tryAcquire() else { return nil }
        self.gate = gate
    }
    func matches(_ other: VerifiedOpGate) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return active && !closing && gate === other
    }
    func beginWorker() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard active, !closing else { return false }
        workers += 1
        return true
    }
    func endWorker() {
        lock.lock(); defer { lock.unlock() }
        workers -= 1
        if closing && workers == 0 && active { active = false; gate.release() }
    }
    func release() {
        lock.lock(); defer { lock.unlock() }
        guard active else { return }
        // A deadline can return before an inner AX worker exits. Close admission
        // immediately, but retain the actual gate until that worker unwinds.
        closing = true
        if workers == 0 { active = false; gate.release() }
    }
}

/// `logic_plugins` — verified plugin apply-back surface (R16 Plane 1).
///
/// Commands: get_inventory, get_host_parameter_manifest, get_param_verified, get_channel_eq_state_verified, set_param_verified, set_eq_band_verified,
/// insert_verified. The dispatcher
/// validates/normalizes input then routes through `ChannelRouter` to the
/// AX-only verified operations (`plugin.*`). Verified ops never fall back
/// (router chain is `[.accessibility]` alone) so a State C is always the honest
/// AX result.
struct PluginsDispatcher: OperationTraceDispatching {
    // An internal Saga scope holds the same gate across its complete before-set,
    // forward writes and compensation. No client-supplied lease is accepted.
    @TaskLocal static var sagaLease: VerifiedPluginSagaLease?
    // Keeps dispatcher cases auditable against the registry so fallback cannot bypass strict validation.
    static let handledCommands: Set<String> = OperationRegistry.commands(for: .logicPlugins)

    static let tool = commandTool(
        name: "logic_plugins",
        description: "set_param_verified with unit=mcu_raw_ax_value requires a visible Mixer, Channel EQ in insert 0, peak_1_gain and a raw slider value one step from the present reading and a unique existing gain confirmed by AX and the controller. It never falls back. " +
            "plan_parameter_changes takes an occupied target_ref (ins_..., or trk_... with insert) and changes:[{param,value,unit}] and returns a read-only requested-supported-subset before-state/diff. Every request is validated before acquisition; unknown/unsupported/missing/extra fields remain visible. Raw B0 readers run under one UI lease with repeated value bookends and separate cleanup receipts. No audio mutation, atomic snapshot, retained plan or application authority. " + "get_param_verified reads one current occupied insert parameter without audio mutation. Inputs: target_ref (ins_..., or trk_... or mix_... with insert) and param; optional unit, project_ref, track, insert and plugin aliases only corroborate the observed binding. No value, mode, confirmation or caller-supplied project path. Raw units: threshold normalized 0..100 percentage, Channel EQ raw_ax_value, limiter_on/auto_release boolean. Compressor mix, limiter_threshold, input_gain, and output_gain are read-only: raw_ax_value plus verbatim observed_display; none grants a write method. set_param_verified writes Compressor ratio (unit ':1', 1 to 30), attack ('ms', 0 to 200), release ('ms', 5 to 5000), makeup ('dB', -20 to 50) and knee ('none', 0 to 1) as a number Logic shows, or with raw_ax_value. Compressor circuit_type, auto_gain, and distortion are read-only current strings; they neither open the popups nor grant write methods or complete choice lists. observed_display is verbatim, not an inferred conversion. Reads can acquire an editor and temporarily change views; data and UI cleanup outcomes are reported separately. " +
            "get_host_parameter_manifest reads every observed Controls-view row for one occupied target_ref. expected_build_fingerprint is required but explicitly reported as caller_expected_unverified because Logic's measured AX tree exposes no trusted build identifier. The manifest is read-only and unapproved; unreadable, unsupported and refused rows stay visible and never become write qualification. " +
            "get_channel_eq_state_verified reads the current referenced Channel EQ insert's eight bands in one owned Controls-view acquisition. Required target_ref (ins_..., or trk_... or mix_... with insert); optional project_ref, track, insert, plugin aliases and project_expected_path only corroborate that binding. No param, unit, value, mode or confirmation. Returns frequency/gain/Q raw_ax_value with actual host displays, Cut slope host_choice_text, separate Boolean band enable and plugin bypass observations. Missing/unstable required data is partial, never an invented zero or complete state. Stable bookends are not an atomic snapshot; editor/view acquisition and cleanup are reported separately. " +
            "Verified plugin apply-back for Logic Pro (logic_plugins.*). Commands: get_inventory, get_host_parameter_manifest, get_param_verified, get_channel_eq_state_verified, plan_parameter_changes, get_parameters_verified, apply_parameters_verified, undo_parameters_verified, set_param_verified, set_eq_band_verified, insert_verified, set_bypass_verified. get_parameters_verified -> {target_ref, insert?, compare_to?: the parameters of an earlier read} reads every parameter of one insert over Logic's OSC surface. apply_parameters_verified -> {target_ref, insert?, idempotency_key, confirmed: true, changes?: [{param, value, unit?, expected_before?, nearest?} or a row of get_parameters_verified], reset?: true (the state of a new Compressor or Channel EQ), recommendation?: {artifact_fingerprint}} checks the whole list before the first write, writes the circuit type first, reports an outcome per row, and puts back what it wrote when a row fails; one key writes once. undo_parameters_verified -> {target_ref, insert?, idempotency_key} puts a list back and leaves alone what somebody moved since. These three need setup_control_surface {surface: osc}. In them and in set_param_verified and get_param_verified the Compressor takes Logic's own units (ratio :1, attack and release ms, makeup and threshold dB with unit dB, circuit_type by name); a value between two steps is refused with both (Ratio has 3.9 and 4.1, no 4.0), unless the row says nearest: true. set_bypass_verified -> {target_ref: mix_... (exact physical Mixer strip), trk_... (the Mixer strip at the same position that carries the track name; refused with a hint naming mix_ when the Mixer order differs) or an insert ins_... (slot must be its slot), project_ref?, slot: Int >= 0, bypassed: Bool} presses that occupied insert slot's own bypass toggle, never choosing the instance by plug-in name; a value already equal is a no-op, and State A requires the readback to match with every other slot, send and I/O control unchanged. This surface identifies the target track/insert/plugin/param via AX, writes, and reads back — State A only when the observed value matches within tolerance. get_inventory -> { track: Int >= 0 or target_ref: trk_... or mix_..., reveal_mixer?: Bool (default false) } reads without UI actuation by default. Explicit reveal requires a positively observable non-modal Logic window; unknown windows never authorize a menu click or fallback key. Binding refusals include binding_refusal_reason and binding_refusal_header_index. For outputs, Aux and track strips use the mix_ target_ref from project.inspect_session or logic://mixer alone for inventory, with insert for get_param_verified, get_channel_eq_state_verified, set_param_verified and set_eq_band_verified (AX only). Never combine mix_ with track or index. It returns a drift-safe insert chain (physical slot index, read_status ok|empty|unreadable, complete). set_param_verified -> { track: Int, insert: Int, plugin: canonical logic.stock.* id or alias, param: key (e.g. gain_db), value: Float, unit: String, mode: \"duplicate_applyback\", project_expected_path: String (required) }. set_eq_band_verified -> { track: Int, insert: Int, band: String (e.g. Peak 1), parameter: String (e.g. Frequency), value: Float, unit: raw_ax_value|Hz|dB|Q, mode: \"duplicate_applyback\", project_expected_path: String (required) }. Engineering-unit Channel EQ requests are checked against Logic's AXValueDescription; no Hz-to-raw mapping is used. insert_verified -> { track: Int, insert: Int, plugin: Gain|Channel EQ|Compressor, mode: \"duplicate_applyback\", project_expected_path: String (required), expected_name: String }. PRD-007 index binding: insert_verified is `corroborated` — a bare `track` index is REFUSED with index_binding_corroboration_required; supply expected_name (the track name you expect at that index, corroborated against the live header and required to be unique across the surface) or a target_ref instead; expected_name + target_ref together is invalid_params; every binding failure is pre-write with write_attempted:false and takes no verified-op gate. mode confirmed_live is not supported in Release 1 (State C unsupported_mode). ADR-002 (on by default; disable with LOGIC_MCP_ADR002_TARGET_REF=0): set_param_verified, set_eq_band_verified, and insert_verified ALSO accept a session-stable { target_ref: String } from logic://tracks (trk_…) or logic_plugins.get_inventory (ins_…); plugin-insert refs resolve track and physical insert, and explicit track/insert values must agree when supplied or the op fails closed (stale_target_reference); when the kill-switch is set, any supplied target_ref fails closed with target_ref_unavailable; omit target_ref to use explicit selectors.",
        commandDescription: "Verified plugin command to execute"
    )

    static func handle(
        // The server-wide verified-op gate (R14). Production always takes `.shared`. Tests pass a gate
        // of their own, so no suite holds or releases the one another suite's dispatch takes (#1104).
        verifiedGate: VerifiedOpGate = .shared,
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache,
        targetRegistry: TargetRegistry? = nil,
        // PRD-007 — live AX track-header scan for `insert_verified`'s index-path
        // corroboration. The verified plugin surface historically passed nil to
        // the resolver and did its F1 identity cross-check INSIDE the AX write
        // (via `expected_track_name`), which is unreachable on the bare-index
        // path and cannot see across tracks to detect a duplicate name. The
        // ratchet needs a pre-write, dispatcher-side check with a typed
        // fail-closed shape, so the scan is threaded in here the way
        // TrackDispatcher already does. Nil by default: the deterministic suite
        // never touches live AX; production wires the real reader at the
        // dispatch chokepoint.
        liveTrackNames: (@Sendable () -> [Int: String]?)? = nil,
        // The AX runtime the dispatcher reads live Logic through (set_bypass_verified re-finds a
        // rebuilt Mixer strip). Production reads the running Logic; tests pass the runtime their
        // channel uses, so the re-find sees the same elements the write will.
        axRuntime: AXLogicProElements.Runtime = .production
    ) async -> CallTool.Result {
        let mixerReference = nonEmptyString(params, "target_ref")?.hasPrefix("mix_") == true
        if ["get_inventory", "get_param_verified", "get_channel_eq_state_verified",
            "set_param_verified", "set_eq_band_verified"].contains(command) {
            let indices = ["track", "track_index", "index"].filter { params[$0] != nil }
            // A track or insert reference may still stand beside its Arrange index, as before. A Mixer strip has none.
            let explicitAddress = params["target_ref"] != nil && (command == "get_inventory" || mixerReference)
            if indices.count > 1 || (!indices.isEmpty && explicitAddress) {
                return toolInvalidParamsResult("Supply one track index or target_ref", extras: ["write_attempted": false])
            }
        }
        if let projectFailure = await TargetRefResolver.validateProjectReference(
            params,
            targetRegistry: targetRegistry,
            operation: "plugin.\(command)"
        ) {
            return projectFailure
        }

        // PRD-007: reject two competing bindings BEFORE ref resolution, so a
        // stale ref cannot mask the caller's actual mistake.
        if let conflict = IndexBindingGuard.conflictingBindingFailure(
            policy: indexBindingPolicy(for: command),
            operation: "logic_plugins.\(command)",
            params: params
        ) {
            return conflict
        }

        switch command {
        case "get_host_parameter_manifest":
            let operation = "logic_plugins.get_host_parameter_manifest"
            let allowed = OperationRegistry.spec(tool: "logic_plugins", command: command)?.allowedParams ?? []
            guard params.keys.allSatisfy({ allowed.contains($0) || $0 == "command" }),
                  nonEmptyString(params, "target_ref") != nil,
                  let buildFingerprint = nonEmptyString(params, "expected_build_fingerprint"),
                  ["track", "insert"].allSatisfy({
                      switch params[$0] {
                      case nil: return true
                      case .int(let value): return value >= 0
                      case .double(let value): return value.isFinite && value >= 0 && Int(exactly: value) != nil
                      default: return false
                      }
                  }),
                  ["plugin", "plugin_id", "plugin_name"].allSatisfy({
                      params[$0] == nil || nonEmptyString(params, $0) != nil
                  }) else {
                return toolInvalidParamsResult(
                    "get_host_parameter_manifest requires an occupied insert target_ref and non-empty expected_build_fingerprint; it accepts no write inputs"
                )
            }
            return await runVerified(operation: "plugin.get_host_parameter_manifest", gate: verifiedGate) {
                switch await TargetRefResolver.resolveMutationIndex(
                    params,
                    targetRegistry: targetRegistry,
                    cache: cache,
                    operation: operation,
                    indexKeys: ["track"],
                    invalidIndexResult: toolInvalidParamsResult("get_host_parameter_manifest requires target_ref"),
                    acceptedKinds: [.pluginInsert]
                ) {
                case .failure(let result):
                    return result
                case .success(let resolved):
                    guard let targetRegistry,
                          let binding = resolved.binding,
                          let project = await targetRegistry.currentProjectIdentity,
                          let projectPath = project.projectFilePath,
                          let plugin = TargetRefResolver.pluginInsertIdentity(from: binding),
                          !plugin.isEmpty else {
                        return TargetRefResolver.staleTargetReferenceResult(
                            params["target_ref"]?.stringValue,
                            operation: operation
                        )
                    }
                    var readParams = [
                        "track": String(resolved.index),
                        "plugin": plugin,
                        "expected_build_fingerprint": buildFingerprint,
                        "project_expected_path": projectPath,
                        "expected_track_name": binding.descriptor.trackName,
                    ]
                    let displayName = AccessibilityChannel.passiveManifestDisplayName(for: plugin)
                    for key in ["plugin", "plugin_id", "plugin_name"] {
                        if let requested = nonEmptyString(params, key), requested != displayName,
                           (VerifiedPluginCatalog.canonicalPluginID(from: requested) ?? requested)
                            != (VerifiedPluginCatalog.canonicalPluginID(from: plugin) ?? plugin) {
                            return TargetRefResolver.staleTargetReferenceResult(
                                params["target_ref"]?.stringValue,
                                operation: operation
                            )
                        }
                    }
                    if let failure = applyPluginInsertBinding(
                        resolved,
                        params: params,
                        writeParams: &readParams,
                        operation: operation
                    ) {
                        return failure
                    }
                    let result = await router.route(
                        operation: "plugin.get_host_parameter_manifest",
                        params: readParams
                    )
                    guard !Task.isCancelled,
                          await targetRegistry.resolve(binding.reference) != nil,
                          await targetRegistry.currentProjectIdentity == project else {
                        return toolTextResult(AccessibilityChannel.parameterReadContextFailure(
                            result,
                            error: .staleTargetReference,
                            operation: operation
                        ))
                    }
                    return TargetRefResolver.addEvidence(
                        resolved.reference,
                        fingerprint: binding.observedFingerprint,
                        to: toolTextResult(result)
                    )
                }
            }

        case "get_param_verified", "get_channel_eq_state_verified", "plan_parameter_changes":
            // Reads need the same editor/view custody as writes, but never arm a write boundary.
            let wholeEQState = command == "get_channel_eq_state_verified"
            let parameterPlan = command == "plan_parameter_changes"
            let operation = "logic_plugins.\(command)"
            let allowed = OperationRegistry.spec(tool: "logic_plugins", command: command)?.allowedParams ?? []
            guard params.keys.allSatisfy({ allowed.contains($0) || $0 == "command" }),
                  nonEmptyString(params, "target_ref") != nil,
                  wholeEQState || parameterPlan || nonEmptyString(params, "param") != nil,
                  !parameterPlan || !(params["changes"]?.arrayValue?.isEmpty ?? true),
                  ["track", "insert"].allSatisfy({
                      switch params[$0] {
                      case nil: return true
                      case .int(let value): return value >= 0
                      case .double(let value): return value.isFinite && value >= 0 && Int(exactly: value) != nil
                      default: return false
                      }
                  }),
                  ["unit", "plugin", "plugin_id", "plugin_name", "project_expected_path"].allSatisfy({
                      params[$0] == nil || nonEmptyString(params, $0) != nil
                  }) else {
                return toolInvalidParamsResult("\(command) requires an occupied insert target_ref; scalar reads also require a named param. No value, mode or confirmation is accepted")
            }
            return await runVerified(operation: "plugin.\(command)", gate: verifiedGate) {
                if mixerReference && !parameterPlan {
                    return await routeMixerPlugin(command: command, params: params, channelParams: [:],
                        router: router, cache: cache, registry: targetRegistry, runtime: axRuntime)
                }
                var params = params
                if let failure = await Self.substituteTrackInsertReference(
                    &params, operation: operation, router: router, cache: cache, targetRegistry: targetRegistry
                ) {
                    return failure
                }
                switch await TargetRefResolver.resolveMutationIndex(
                    params, targetRegistry: targetRegistry, cache: cache, operation: operation,
                    indexKeys: ["track"],
                    invalidIndexResult: toolInvalidParamsResult("get_param_verified requires target_ref"),
                    acceptedKinds: [.pluginInsert]
                ) {
                case .failure(let result): return result
                case .success(let resolved):
                    guard let targetRegistry, let binding = resolved.binding,
                          let project = await targetRegistry.currentProjectIdentity,
                          let projectPath = project.projectFilePath,
                          let plugin = TargetRefResolver.pluginInsertIdentity(from: binding), !plugin.isEmpty else {
                        return TargetRefResolver.staleTargetReferenceResult(params["target_ref"]?.stringValue, operation: operation)
                    }
                    if wholeEQState, plugin != "logic.stock.effect.channel_eq" {
                        return TargetRefResolver.staleTargetReferenceResult(params["target_ref"]?.stringValue, operation: operation)
                    }
                    if let expectedPath = nonEmptyString(params, "project_expected_path"),
                       !AppleScriptChannel.projectPathsMatch(expectedPath, projectPath) {
                        return toolTextResult(.error(HonestContract.encodeV2StateC(
                            error: .projectIdentityMismatch,
                            extras: ["operation": operation, "write_attempted": false]
                        )))
                    }
                    var readParams = [
                        "track": String(resolved.index), "plugin": plugin,
                        "project_expected_path": projectPath, "expected_track_name": binding.descriptor.trackName,
                    ]
                    if let param = nonEmptyString(params, "param") { readParams["param"] = param }
                    if let unit = nonEmptyString(params, "unit") { readParams["unit"] = unit }
                    for key in ["plugin", "plugin_id", "plugin_name"] {
                        if let requested = nonEmptyString(params, key),
                           (VerifiedPluginCatalog.canonicalPluginID(from: requested) ?? requested) != plugin {
                            return TargetRefResolver.staleTargetReferenceResult(params["target_ref"]?.stringValue, operation: operation)
                        }
                    }
                    if let failure = applyPluginInsertBinding(resolved, params: params, writeParams: &readParams, operation: operation) {
                        return failure
                    }
                    let result: ChannelResult
                    if parameterPlan, let changes = params["changes"]?.arrayValue,
                       let osc = await Self.oscParameterPlan(changes: changes, readParams: readParams, router: router) {
                        result = osc
                    } else if parameterPlan, let changes = params["changes"]?.arrayValue {
                        result = await Self.parameterPlan(changes: changes, pluginID: plugin, readParams: readParams,
                            router: router, contextIsCurrent: {
                                guard !Task.isCancelled, await targetRegistry.resolve(binding.reference) != nil,
                                      await targetRegistry.currentProjectIdentity == project else { return false }
                                return true
                            })
                    } else { result = await router.route(operation: "plugin.\(command)", params: readParams) }
                    guard !Task.isCancelled, await targetRegistry.resolve(binding.reference) != nil,
                          await targetRegistry.currentProjectIdentity == project else {
                        if parameterPlan { return toolTextResult(Self.parameterPlanContextFailure(result)) }
                        return toolTextResult(AccessibilityChannel.parameterReadContextFailure(
                            result, error: .staleTargetReference, operation: operation
                        ))
                    }
                    return TargetRefResolver.addEvidence(
                        resolved.reference, fingerprint: binding.observedFingerprint, to: toolTextResult(result)
                    )
                }
            }

        case "get_parameters_verified", "apply_parameters_verified", "undo_parameters_verified":
            if let refusal = parameterBatchRefusal(command: command, params: params) { return Self.hcV2Refusal(refusal) }
            func run() async -> CallTool.Result {
                await runVerified(operation: "plugin.\(command)", gate: verifiedGate) {
                    await parameterBatch(command: command, params: params, router: router, cache: cache, targetRegistry: targetRegistry)
                }
            }
            if command == "get_parameters_verified" { return Self.hcV2Refusal(await run()) }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) { await run() }
            return await finalizeTrace(Self.hcV2Refusal(result), traceID: traceID)

        case "get_inventory":
            // Non-mutating read — not gated by the verified-op serializer. The
            // channel owns validation and emits the HC v2 envelope (the verified
            // surface speaks HC v2 only), so the dispatcher just coerces the
            // track param if present and routes; a missing/invalid track is
            // reported by the channel as HC v2 invalid_params.
            var inventoryParams: [String: String] = [:]
            if let track = intParamOrNil(params, "track", "track_index", "index") {
                inventoryParams["track"] = String(track)
            }
            if params["reveal_mixer"] != nil {
                guard case .value(let reveal) = strictBoolParam(params,"reveal_mixer") else {
                    return toolInvalidParamsResult("reveal_mixer must be a Boolean")
                }
                inventoryParams["reveal_mixer"] = reveal ? "true" : "false"
            }
            if mixerReference {
                return await routeMixerPlugin(command: command, params: params, channelParams: inventoryParams,
                    router: router, cache: cache, registry: targetRegistry, runtime: axRuntime)
            }
            if params["target_ref"] != nil {
                switch await TargetRefResolver.resolveMutationIndex(
                    params, targetRegistry: targetRegistry, cache: cache, operation: "logic_plugins.get_inventory",
                    invalidIndexResult: toolInvalidParamsResult("track or target_ref required"), acceptedKinds: [.track]
                ) {
                case .failure(let result): return result
                case .success(let resolved):
                    inventoryParams["track"] = String(resolved.index)
                    inventoryParams["expected_track_name"] = resolved.binding?.descriptor.trackName
                }
            }
            let targetSnapshot: TargetRegistrySnapshot?
            if FeatureFlags.adr002TargetRef, let targetRegistry {
                targetSnapshot = await targetRegistry.currentSnapshot
            } else {
                targetSnapshot = nil
            }
            let result = await routedTextResult(router, operation: "plugin.get_inventory", params: inventoryParams)
            return await addInventoryTargetReferences(
                to: result,
                cache: cache,
                targetRegistry: targetRegistry,
                targetSnapshot: targetSnapshot
            )

        case "set_param_verified":
            // Even with strict checking disabled, never ignore a requested surface and write elsewhere.
            if params["surface"] != nil {
                return toolInvalidParamsResult("surface is unsupported. Use unit=mcu_raw_ax_value for Mackie Control.")
            }
            let traceID = await startTraceIfEnabled(command: command)
            var resolvedReference: TargetReference?
            var resolvedFingerprint: String?
            let result = await runVerified(operation: "plugin.set_param_verified", gate: verifiedGate) {
                var writeParams = verifiedWriteParams(params)
                if mixerReference {
                    return await withWriteBoundaryArmed(traceID) {
                        await routeMixerPlugin(command: command, params: params, channelParams: writeParams,
                            router: router, cache: cache, registry: targetRegistry, runtime: axRuntime)
                    }
                }
                if params["target_ref"] != nil {
                    switch await TargetRefResolver.resolveMutationIndex(
                        params,
                        targetRegistry: targetRegistry,
                        cache: cache,
                        operation: "logic_plugins.set_param_verified",
                        indexKeys: ["track"],
                        invalidIndexResult: toolInvalidParamsResult(
                            "set_param_verified requires explicit 'track' (Int >= 0)"
                        ),
                        acceptedKinds: [.track, .pluginInsert]
                    ) {
                    case .success(let resolved):
                        writeParams["track"] = String(resolved.index)
                        resolvedReference = resolved.reference
                        resolvedFingerprint = resolved.binding?.observedFingerprint
                        // ADR-002 F1: thread the ref's bound track name so the AX
                        // write can cross-check it against the live header before
                        // writing (defends the stale-cache/out-of-band-reorder window).
                        if let boundTrackName = resolved.binding?.descriptor.trackName {
                            writeParams["expected_track_name"] = boundTrackName
                        }
                        if let failure = applyPluginInsertBinding(
                            resolved,
                            params: params,
                            writeParams: &writeParams,
                            operation: "logic_plugins.set_param_verified"
                        ) {
                            return failure
                        }
                    case .failure(let result):
                        return result
                    }
                }
                return await withWriteBoundaryArmed(traceID) {
                    await routedTextResult(router, operation: "plugin.set_param_verified",
                                           params: writeParams)
                }
            }
            return await finalizeTrace(
                TargetRefResolver.addEvidence(
                    resolvedReference,
                    fingerprint: resolvedFingerprint,
                    to: result
                ),
                traceID: traceID
            )

        case "set_eq_band_verified":
            let traceID = await startTraceIfEnabled(command: command)
            var resolvedReference: TargetReference?
            var resolvedFingerprint: String?
            let result = await runVerified(operation: "plugin.set_eq_band_verified", gate: verifiedGate) {
                var writeParams = eqBandVerifiedParams(params)
                if mixerReference {
                    return await withWriteBoundaryArmed(traceID) {
                        await routeMixerPlugin(command: command, params: params, channelParams: writeParams,
                            router: router, cache: cache, registry: targetRegistry, runtime: axRuntime)
                    }
                }
                if params["target_ref"] != nil {
                    switch await TargetRefResolver.resolveMutationIndex(
                        params,
                        targetRegistry: targetRegistry,
                        cache: cache,
                        operation: "logic_plugins.set_eq_band_verified",
                        indexKeys: ["track"],
                        invalidIndexResult: toolInvalidParamsResult(
                            "set_eq_band_verified requires explicit 'track' (Int >= 0)"
                        ),
                        acceptedKinds: [.track, .pluginInsert]
                    ) {
                    case .success(let resolved):
                        writeParams["track"] = String(resolved.index)
                        resolvedReference = resolved.reference
                        resolvedFingerprint = resolved.binding?.observedFingerprint
                        if let boundTrackName = resolved.binding?.descriptor.trackName {
                            writeParams["expected_track_name"] = boundTrackName
                        }
                        if let failure = applyPluginInsertBinding(
                            resolved,
                            params: params,
                            writeParams: &writeParams,
                            operation: "logic_plugins.set_eq_band_verified"
                        ) {
                            return failure
                        }
                    case .failure(let result):
                        return result
                    }
                }
                return await withWriteBoundaryArmed(traceID) {
                    await routedTextResult(
                        router,
                        operation: "plugin.set_eq_band_verified",
                        params: writeParams
                    )
                }
            }
            return await finalizeTrace(
                TargetRefResolver.addEvidence(
                    resolvedReference,
                    fingerprint: resolvedFingerprint,
                    to: result
                ),
                traceID: traceID
            )

        case "insert_verified":
            // PRD-007: corroborate the bare-index target BEFORE taking the
            // verified-op gate or starting a trace — a refusal here has no side
            // effect of any kind. Skipped when `track` is absent/malformed: the
            // channel's own schema step reports that precisely, and a missing
            // selector cannot mutate a wrong target anyway.
            if let requestedTrack = intParamOrNil(params, "track"), requestedTrack >= 0,
               let bindingFailure = IndexBindingGuard.evaluate(
                   policy: indexBindingPolicy(for: command),
                   operation: "logic_plugins.insert_verified",
                   params: params,
                   index: requestedTrack,
                   liveTrackNames: liveTrackNames
               ) {
                return bindingFailure
            }
            let traceID = await startTraceIfEnabled(command: command)
            var resolvedReference: TargetReference?
            var resolvedFingerprint: String?
            let result = await runVerified(operation: "plugin.insert_verified", gate: verifiedGate) {
                var writeParams = insertVerifiedParams(params)
                if params["target_ref"] != nil {
                    switch await TargetRefResolver.resolveMutationIndex(
                        params,
                        targetRegistry: targetRegistry,
                        cache: cache,
                        operation: "logic_plugins.insert_verified",
                        indexKeys: ["track"],
                        invalidIndexResult: toolInvalidParamsResult(
                            "insert_verified requires explicit 'track' (Int >= 0)"
                        ),
                        acceptedKinds: [.track, .pluginInsert]
                    ) {
                    case .success(let resolved):
                        writeParams["track"] = String(resolved.index)
                        resolvedReference = resolved.reference
                        resolvedFingerprint = resolved.binding?.observedFingerprint
                        // ADR-002 F1: thread the ref's bound track name so the AX
                        // insert can cross-check it against the live header before
                        // mutating topology (defends the stale-cache/reorder window).
                        if let boundTrackName = resolved.binding?.descriptor.trackName {
                            writeParams["expected_track_name"] = boundTrackName
                        }
                        if let failure = applyPluginInsertBinding(
                            resolved,
                            params: params,
                            writeParams: &writeParams,
                            operation: "logic_plugins.insert_verified"
                        ) {
                            return failure
                        }
                    case .failure(let result):
                        return result
                    }
                }
                let result = await withWriteBoundaryArmed(traceID) {
                    await router.route(
                        operation: "plugin.insert_verified",
                        params: writeParams
                    )
                }
                if FeatureFlags.adr002TargetRef, channelResultIsVerified(result) {
                    await targetRegistry?.bumpTopologyGeneration()
                }
                return toolTextResult(result)
            }
            return await finalizeTrace(
                TargetRefResolver.addEvidence(
                    resolvedReference,
                    fingerprint: resolvedFingerprint,
                    to: result
                ),
                traceID: traceID
            )

        case "set_bypass_verified":
            // #1694: the strip is an exact physical Mixer target_ref and the slot a physical position;
            // the plug-in's name never selects the instance (#726).
            let operation = "plugins.set_bypass_verified"
            guard params.keys.allSatisfy({ ["target_ref", "project_ref", "slot", "bypassed"].contains($0) }),
                  params["target_ref"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
                  let slot = intParamOrNil(params, "slot"), slot >= 0,
                  case .value(let desired) = strictBoolParam(params, "bypassed") else {
                return toolInvalidParamsResult("set_bypass_verified requires a target_ref (a strip's mix_, a track's trk_ or an insert's ins_), a slot (Int >= 0) and a literal Boolean bypassed",
                    extras: ["write_attempted": false])
            }
            let traceID = await startTraceIfEnabled(command: command)
            var resolvedReference: TargetReference?
            var resolvedFingerprint: String?
            let result = await runVerified(operation: operation, gate: verifiedGate) {
                switch await Self.resolveBypassTarget(params, slot: slot, targetRegistry: targetRegistry, cache: cache,
                                                      operation: operation, axRuntime: axRuntime) {
                case .failure(let result): return result
                case .success(let target):
                    resolvedReference = target.reference
                    resolvedFingerprint = target.fingerprint
                    return await withWriteBoundaryArmed(traceID) {
                        await AXMixerStripBinding.$current.withValue(target.physical) {
                            await routedTextResult(router, operation: "plugin.set_bypass_verified",
                                params: ["slot": String(target.slot), "bypassed": desired ? "true" : "false"])
                        }
                    }
                }
            }
            return await finalizeTrace(
                TargetRefResolver.addEvidence(resolvedReference, fingerprint: resolvedFingerprint,
                                              to: Self.hcV2Refusal(result)),
                traceID: traceID
            )

        default:
            return Self.unhandledCommandResult(command, label: "plugins")
        }
    }

    /// The verified plugin surface speaks HC v2, whose State C carries `verified:false` and
    /// `hc_schema`. Shared refusals (stale target_ref, gate busy, channel State C) are built by the
    /// v1 encoder; this lifts such a refusal to the v2 envelope and leaves every other result as is.
    static func hcV2Refusal(_ result: CallTool.Result) -> CallTool.Result {
        guard result.isError == true,
              case .text(let text, _, _) = result.content.first,
              let data = text.data(using: .utf8),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["state"] as? String == "C", object["verified"] == nil else { return result }
        object["verified"] = false
        object["hc_schema"] = HonestContract.schemaVersionV2
        guard let encoded = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let json = String(data: encoded, encoding: .utf8) else { return result }
        return toolTextResult(json, isError: true)
    }

    /// PRD-007: the registry is the single source of the index-binding tier —
    /// dispatchers never hardcode which ops are ratcheted.
    private static func indexBindingPolicy(for command: String) -> IndexBindingPolicy? {
        OperationRegistry.spec(tool: ToolID.logicPlugins.rawValue, command: command)?.indexBinding
    }

    // MARK: - Verified-op serialization (R14)

    /// Acquire the global verified-op gate, run `body`, and release. If the gate
    /// is held, refuse with State C `verified_op_in_progress` before touching AX.
    private static func runVerified(
        operation: String,
        gate: VerifiedOpGate,
        _ body: () async -> CallTool.Result
    ) async -> CallTool.Result {
        let inheritedLease = sagaLease
        let acquired: Bool
        if let inheritedLease { acquired = inheritedLease.matches(gate) }
        else { acquired = gate.tryAcquire() }
        guard acquired else {
            return toolTextResult(HonestContract.encodeV2StateC(
                error: .verifiedOpInProgress,
                extras: [
                    "operation": "logic_plugins.\(operation.replacingOccurrences(of: "plugin.", with: ""))",
                    "what_was_attempted": "begin a verified op",
                    "what_was_observed": "another verified op is already in progress (serialized server-wide)",
                    "safe_to_retry": true,
                    "write_attempted": false,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                ]
            ), isError: true)
        }
        defer { if inheritedLease == nil { gate.release() } }
        return await body()
    }

    // MARK: - Param coercion

    /// Coerce the MCP `set_param_verified` arguments to the string params the
    /// channel layer parses. Missing keys are omitted so the channel's R6 step-1
    /// schema validation reports them precisely.
    private static func verifiedWriteParams(_ params: [String: Value]) -> [String: String] {
        var out: [String: String] = [:]
        if let track = intParamOrNil(params, "track") { out["track"] = String(track) }
        if let insert = intParamOrNil(params, "insert") { out["insert"] = String(insert) }
        if let plugin = nonEmptyString(params, "plugin", "plugin_id", "plugin_name") { out["plugin"] = plugin }
        if let param = nonEmptyString(params, "param") { out["param"] = param }
        if let value = doubleParamOrNil(params, "value") { out["value"] = String(value) }
        else if let name = nonEmptyString(params, "value") { out["value"] = name }   // a named choice, "Studio VCA"
        if let unit = nonEmptyString(params, "unit") { out["unit"] = unit }
        if let mode = nonEmptyString(params, "mode") { out["mode"] = mode }
        if let path = nonEmptyString(params, "project_expected_path") { out["project_expected_path"] = path }
        return out
    }

    private static func eqBandVerifiedParams(_ params: [String: Value]) -> [String: String] {
        var out: [String: String] = [:]
        if let track = intParamOrNil(params, "track") { out["track"] = String(track) }
        if let insert = intParamOrNil(params, "insert") { out["insert"] = String(insert) }
        if let band = nonEmptyString(params, "band") { out["band"] = band }
        if let parameter = nonEmptyString(params, "parameter") { out["parameter"] = parameter }
        if let value = doubleParamOrNil(params, "value") { out["value"] = String(value) }
        if let unit = nonEmptyString(params, "unit") { out["unit"] = unit }
        if let mode = nonEmptyString(params, "mode") { out["mode"] = mode }
        if let path = nonEmptyString(params, "project_expected_path") { out["project_expected_path"] = path }
        return out
    }

    private static func insertVerifiedParams(_ params: [String: Value]) -> [String: String] {
        var out: [String: String] = [:]
        if let track = intParamOrNil(params, "track") { out["track"] = String(track) }
        if let insert = intParamOrNil(params, "insert", "slot") { out["insert"] = String(insert) }
        if let plugin = nonEmptyString(params, "plugin", "plugin_id", "plugin_name") { out["plugin"] = plugin }
        if let mode = nonEmptyString(params, "mode") { out["mode"] = mode }
        if let path = nonEmptyString(params, "project_expected_path") { out["project_expected_path"] = path }
        return out
    }

    /// First non-empty string among `keys`, or nil. Trims whitespace so a blank
    /// value is treated as absent (the channel reports it as a schema error).
    private static func nonEmptyString(_ params: [String: Value], _ keys: String...) -> String? {
        for key in keys {
            guard let raw = params[key]?.stringValue else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            // audit P2 #20: return the TRIMMED value, not the padded `raw` — the
            // doc promises a trimmed token and forwarding padding drifts the wire.
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }
}
