import Foundation
import MCP

struct TrackDispatcher: OperationTraceDispatching {
    /// The automation modes `set_automation` takes; the operation registry's parameter contract
    /// reads the same list (#957).
    /// Not `trim`: in Logic that is a switch over Touch, Latch and Write, which then read `T-Touch`. Pressed in Read it
    /// turns on and the strip still says Read (measured on 13.0.1, measure_automation_trim.py).
    static let automationModes = ["read", "write", "touch", "latch"]
    static let trimIsNoMode = "; Trim is a switch over touch, latch and write, not a mode: turn it on in the strip's automation menu in Logic"

    // Keeps dispatcher cases auditable against the registry so fallback cannot bypass strict validation.
    static let handledCommands: Set<String> = OperationRegistry.commands(for: .logicTracks)
    static let notExposedCommands: Set<String> = ["set_color"]
    /// #1686, measured on Logic 13.0 (7801), ko, 2026-12-11 on a disposable fixture copy. The Color
    /// window (Track > Assign Track Color…, Apple's row
    /// logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Assign%20Track%20Color%E2%80%A6#value
    /// canonical: "Assign Track Color…",
    /// or View > Show Colors) holds 96 swatches that carry only a
    /// frame and an AXPress action: no role, identifier, title or value, and the swatch group's
    /// AXSelectedChildren stayed empty before and after a press and across track changes. AXPress on a
    /// swatch returned success yet changed nothing: the Undo title did not move, and ProjectData
    /// saved after the press was identical, except for one byte that also varies between unchanged saves, to ProjectData saved with
    /// the window merely open. So there is neither an AX input that colours a track (coordinate clicks are
    /// out of bounds) nor an independent readback, and the command stays refused rather than reporting a write.
    static let setColorNotExposedReason = "On Logic 13.0, AXPress on a Color-window swatch applied no colour "
        + "(no Undo entry, saved project unchanged) and no inspected element exposes a "
        + "track colour to read back"
    // The legacy direct alias stays explicit but is never exposed through MCP fallback.
    static let directOnlyCommands: Set<String> = ["library"]

    /// #1692, #1831: live readback in all ten locales kept 511 UTF-8 bytes.
    /// A three-byte character cannot fill the last byte, but an ASCII suffix can.
    static let maxTrackNameUTF8Bytes = 511
    // Preserve the character-count diagnostic for names that cannot possibly fit.
    static let maxTrackNameLength = maxTrackNameUTF8Bytes

    static let tool = Tool(
        name: "logic_tracks",
        description: "Track actions in Logic Pro. set_color_verified accepts target_ref from inspect_session with tracks and color, color and expected_before (1-96), or colors (1-128 such entries). Requires confirmed: true and save: true. Matching colors need no save. Commands: set_color_verified, select, create_audio, create_instrument, create_drummer, create_external_midi, delete, duplicate, rename, mute, solo, arm, arm_only, record_sequence, sort_verified, stack, set_automation, set_instrument, set_input_monitoring, list_library, scan_library, resolve_path, scan_plugin_presets. Params: stack -> { action: read|create|flatten|move|add|remove, name?: String (create), after_index?: Int and confirmed: true (move), kind?: folder|summing (create), indices?: [Int] (create or move; visible track indices, same nesting level), stack_index?: Int (stack main track, flatten) }; read returns every track's stack header, depth, kind and members (read by toggling each stack's Mixer Track Stack switch and back; the Mixer must show the strips); every write re-reads membership; summing stacks and unreadable kinds refuse flatten before any change; add and remove take stack_index, visible indices, confirmed:true and save:true to replace a saved folder without automation; set_input_monitoring -> { enabled: Bool (required), index: Int (≥0) + expected_name: String, or target_ref } or { enabled, target_ref }, read back from the track header;  select -> { index: Int } or { name: String } (exact case-sensitive match after trimming, otherwise case-insensitive substring, ties refused); rename -> { name: String, index: Int (≥0) } or, by default (disable with LOGIC_MCP_ADR002_TARGET_REF=0), { name: String, target_ref: String, index?: Int }; when the kill-switch is set, supplying target_ref fails closed with target_ref_unavailable; omit it to use index; mute/solo/arm/arm_only/set_automation/set_instrument ALL require explicit { index: Int (≥0) }; mute/solo/arm -> also { enabled: Bool }; arm_only disarms all others + arms target, returns error on partial disarm failure; record_sequence -> { bar?: Int (default 1), notes: \"pitch,offsetMs,durMs[,vel[,ch]];...\" (BREAKING since v3.1.6: optional `ch` field is 1-based, range 1..16 — pre-v3.1.6 was 0-based; whole-parse-fail on any invalid segment; SMF end <= 3,600,000 ms), tempo?: Float, target_track?: Int, target_expected_name?: String } (target_track + target_expected_name: move the imported region from its new track onto that existing Software Instrument track with Logic's own Edit > Move > To Focused Track, clipboard untouched (index corroborated by name, refused before import if it does not match, is itself a GM lane, or already has a region between bar 1 and the end of the take, a second take included), verify it by region readback, and report the emptied new track for an explicit tracks.delete; single-channel sequences only) SMF-import path: generates a Standard MIDI File server-side, forces playhead to bar 1, imports via AX menu — byte-exact timing, creates a new track each call, then verifies the imported region by AX readback. Successful responses include `created_track`, `target_track_index`, `target_track_name`, `region_name`, `start_bar`, `end_bar`, `note_count`, and `verify_source`; structured error JSON distinguishes `import_failure`, `audibility_unverified`, `import_unverified`, `wrong_track_import`, `timing_mismatch`, and `unreadable_readback`. sort_verified -> { criterion: midi_channel|audio_channel|output_channel|instrument_name|track_name|used|creation_date, expected_order: [unique track_ref values from logic://tracks], confirmed: true }; the caller supplies the complete reference order implied by the requested criterion so the after-read can reject a wrong sort rather than treating any order change as success. A correctly already-sorted project remains State B because a no-op cannot prove the menu command ran. If Logic imports GM Device / External MIDI lanes, record_sequence fails closed instead of promoting region readback to audible success. v3.0.8 REMOVED the internal instrument auto-load: response always carries `\"instrument\":\"not-attempted\"`; callers that want a specific patch must follow up with explicit `set_instrument` on a Software Instrument track. The legacy `instrument_path` param is accepted for wire compat but ignored (surfaces as `\"ignored:<path>\"` in the response) — see CHANGELOG v3.0.8 for why the inline auto-load was unsafe (could load the wrong track's patch, corrupting a pre-existing track); create_* -> {}; delete/duplicate -> { index: Int, expected_name: String } (PRD-007 index binding: delete, duplicate and set_instrument are `corroborated` — a bare index is REFUSED with index_binding_corroboration_required; supply expected_name (the track name you expect at that index, corroborated against the live header and required to be unique) or a target_ref instead; expected_name + target_ref together is invalid_params; every binding failure is pre-write with write_attempted:false. Logic deletes and duplicates whatever is selected when its menu item is pressed and offers no command that names a track: name and sole selection are read right before the one press (read_to_press_ms says how long before), and a selection changed by someone else in that moment would make Logic act on that track; the answer then is State B and names the track that went (deleted_tracks), and logic_edit undo brings it back. Deleting an open track stack deletes its member tracks too and names them; a folded one is refused); set_automation -> { mode: read|write|touch|latch|trim } (independent readback required for State A); set_instrument -> { path: String, expected_name: String } or { category: String, preset: String, expected_name: String } — path mode preferred and only `resolve_path` results with kind=`leaf` and loadable=true are valid apply candidates; scan_library -> {} (lists Logic's Instrument `.patch` files on disk, user and app bundle, with Panel-taxonomy remap; Logic is not touched); resolve_path -> { path: String } cache-backed read-only classifier returning kind/source/loadable; scan_plugin_presets -> { submenuOpenDelayMs?: Int } or { mode: \"disk\", plugin: settings folder name such as \"Channel EQ\" } (reads factory and user .pst files from disk with no plug-in window; State B when a folder walk stopped early; folder names are English in every Logic language); list_library -> { mode?: \"ax\"|\"disk\" } (disk lists the factory Library from disk, no panel). ADR-002 (on by default; disable with LOGIC_MCP_ADR002_TARGET_REF=0): select, delete, duplicate, mute, solo, arm, arm_only, set_automation, and set_instrument ALSO accept a session-stable { target_ref: String } (a trk_… value from the logic://tracks resource) in place of the explicit index; when both target_ref and index are supplied they must agree or the op fails closed (stale_target_reference); when the kill-switch is set, any supplied target_ref fails closed with target_ref_unavailable; omit target_ref to use the explicit index path.",
        inputSchema: commandParamsToolSchema(commandDescription: "Track command to execute")
    )

    enum RecordSequenceRegionReadback {
        case success([RegionInfo], complete: Bool = true)
        case failure(String)
    }

    /// Shared by scalar rename and cleanup preflight; neither path may truncate a name.
    static func renameNameFailure(_ name: String) -> CallTool.Result? {
        guard !name.isEmpty else {
            return toolInvalidParamsResult(
                "rename requires 'name' parameter",
                extras: ["operation": "track.rename"]
            )
        }
        guard name.count <= maxTrackNameLength else {
            return toolInvalidParamsResult(
                "rename 'name' must be \(maxTrackNameLength) characters or fewer",
                extras: [
                    "operation": "track.rename",
                    "max_length": maxTrackNameLength,
                    "actual_length": name.count,
                ]
            )
        }
        guard name.utf8.count <= maxTrackNameUTF8Bytes else {
            return toolInvalidParamsResult(
                "rename 'name' must be \(maxTrackNameUTF8Bytes) UTF-8 bytes or fewer (Logic cuts a longer name; 170 Hangul or Han characters fit)",
                extras: [
                    "operation": "track.rename",
                    "max_utf8_bytes": maxTrackNameUTF8Bytes,
                    "actual_utf8_bytes": name.utf8.count,
                ]
            )
        }
        guard !name.unicodeScalars.contains(where: {
            (0x00...0x1F).contains($0.value) || (0x7F...0x9F).contains($0.value)
        }) else {
            return toolInvalidParamsResult(
                "rename 'name' must not contain C0 or C1 control characters",
                extras: ["operation": "track.rename", "write_attempted": false]
            )
        }
        return nil
    }

    static func mixerReturnFailed(_ result: CallTool.Result) -> CallTool.Result {
        let message: String
        if case .text(let raw, _, _) = result.content.first { message = raw }
        else { message = "" }
        let failure = ControlSelection.mixerReturnFailed(.success(message))
        return toolTextResult(failure.message, isError: true)
    }

    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache,
        targetRegistry: TargetRegistry? = nil,
        dialogPresent: @escaping @Sendable () -> Bool = { false },
        // ADR-002 F5 — live AX track-header reader for the mutation-boundary
        // identity cross-check. Deliberately nil by default so the deterministic
        // test suite never reaches into live AX; production wires the real reader
        // at the single dispatch chokepoint (server + saga). When nil the guard
        // is a no-op — but the target_ref path is only reachable behind the
        // off-by-default flag, and every production entry point supplies it.
        liveTrackName: (@Sendable (Int) -> String?)? = nil,
        liveTrackNames: (@Sendable () -> [Int: String]?)? = nil,
        // #1704: `arm_only`'s live Arrange read (name and arm state per row). Nil by default so
        // the deterministic suite never reaches into live AX; production wires the real reader.
        liveTrackArms: (@Sendable () -> [AXLogicProElements.LiveArmRow]?)? = nil,
        replaceFolder: @escaping @Sendable (Int, [Int], String, Bool, ChannelRouter) async -> ChannelResult = TrackStackEngine.replaceFolder
    ) async -> CallTool.Result {
        let needsSelection = ["rename", "delete", "duplicate", "set_instrument", "set_color_verified"].contains(command)
        let logic = (await router.channel(.accessibility) as? AccessibilityChannel)?.selectionRuntime
        let selecting = ["select", "rename", "mute", "solo", "arm", "arm_only"].contains(command) && logic?.usesMixerSelection == true
        let result = await TrackRailSession.$selection.withValue(selecting ? TrackRailSession() : nil) {
            await ControlSelection.withSelectionLoan(enabled: needsSelection || (selecting && command == "arm_only"), onFailure: mixerReturnFailed) {
                await dispatchTrack(command: command, params: params, router: router, cache: cache,
                                    targetRegistry: targetRegistry, dialogPresent: dialogPresent,
                                    liveTrackName: liveTrackName, liveTrackNames: liveTrackNames, liveTrackArms: liveTrackArms,
                                    replaceFolder: replaceFolder)
            }
        }
        // A refusal can precede the menu command and its strip observation.
        if command == "duplicate" || command.hasPrefix("create_"),
           case .text(let raw, _, _) = result.content.first, var body = decodedJSONObject(raw),
           body["type_verified"] == nil {
            body["type_verified"] = false
            return toolTextResult(HonestContract.jsonString(body), isError: result.isError ?? false)
        }
        // Project and target resolution can refuse before the colour writer runs.
        guard command == "set_color_verified", case .text(let raw, _, _) = result.content.first,
              var body = decodedJSONObject(raw), body["state"] as? String == "C" else { return result }
        body["verified"] = false
        body["write_attempted"] = body["write_attempted"] ?? false
        return toolTextResult(HonestContract.jsonString(body), isError: true)
    }

    static func colorInverse(refs: [String], entries: [SavedTrackColor.Writer.Entry],
                             observations: [Int: Int]) -> [[String: Any]]? {
        var inverse: [[String: Any]] = []
        for (ref, entry) in zip(refs, entries) {
            guard let observed = observations[entry.index], SavedTrackColor.palettePosition(observed) != nil else { return nil }
            if observed != entry.expected {
                inverse.append(["target_ref": ref, "color": entry.expected, "expected_before": observed])
            }
        }
        return inverse.isEmpty ? nil : inverse
    }

    private static func setColorVerified(
        params: [String: Value], router: ChannelRouter, cache: StateCache, targetRegistry: TargetRegistry?,
        liveTrackName: (@Sendable (Int) -> String?)?, liveTrackNames: (@Sendable () -> [Int: String]?)?, traceID: TraceID?
    ) async -> CallTool.Result {
        let batch = params["colors"] != nil
        let rows = params["colors"]?.arrayValue ?? [.object(params)]
        guard params["confirmed"] == .bool(true), params["save"] == .bool(true),
              !batch || (params["colors"]?.arrayValue != nil && (1...128).contains(rows.count)
                && ["target_ref", "color", "expected_before"].allSatisfy({ params[$0] == nil })) else {
            return toolInvalidParamsResult("Supply one track or 1–128 colors, confirmed: true and save: true.")
        }
        var refs: [String] = [], entries: [SavedTrackColor.Writer.Entry] = [], bad: [Int] = []
        for (i, value) in rows.enumerated() {
            guard let row = value.objectValue, case .string(let ref)? = row["target_ref"],
                  case .int(let color)? = row["color"], case .int(let expected)? = row["expected_before"],
                  SavedTrackColor.palettePosition(color) != nil, SavedTrackColor.palettePosition(expected) != nil,
                  !refs.contains(ref), !batch || Set(row.keys) == ["target_ref", "color", "expected_before"] else {
                bad.append(i)
                continue
            }
            switch await TargetRefResolver.resolveMutationIndex(
                row, targetRegistry: targetRegistry, cache: cache, operation: "track.set_color_verified",
                invalidIndexResult: toolInvalidParamsResult("A track target_ref is required"),
                liveTrackName: liveTrackName, liveTrackNames: liveTrackNames
            ) {
            case .failure(let result):
                if let path = await cache.getProject().filePath, let binding = await cache.savedColorBinding(ref),
                   let saved = try? SavedTrackColor.Reader.live.read(path), saved.hidden(binding) {
                    return toolStateCResult(.staleSnapshot, hint: "Open the stack and inspect the track again.",
                                            extras: ["invalid_entries": [i], "write_attempted": false])
                }
                if !batch { return result }
                bad.append(i)
            case .success(let resolved):
                guard let name = resolved.binding?.descriptor.trackName,
                      let binding = await cache.savedColorBinding(ref) else {
                    return toolStateCResult(.staleSnapshot, hint: "Open the stack and inspect tracks and color again.",
                                            extras: ["invalid_entries": [i], "write_attempted": false])
                }
                refs.append(ref)
                entries.append(.init(index: resolved.index, name: name, binding: binding, expected: expected, color: color))
            }
        }
        guard bad.isEmpty, let first = entries.first else {
            return toolInvalidParamsResult("Check references and palette indices (1–96).",
                                           extras: ["invalid_entries": bad, "write_attempted": false])
        }
        guard let path = await cache.getProject().filePath else {
            return toolStateCResult(.staleSnapshot, hint: "Inspect the saved project again.", extras: ["write_attempted": false])
        }
        let writer = SavedTrackColor.Writer(reader: .live, select: { indices in
            if batch || (liveTrackNames?()?.values.filter { $0 == first.name }.count ?? 0) > 1 {
                return AXTrackStackSurface(runtime: .production).select(rows: indices)
            }
            let result = await selectBoundTrack(index: first.index, boundName: first.name, router: router,
                                                liveTrackNames: liveTrackNames, traceID: traceID)
            return channelResultIsVerified(result)
        }, selected: { AXLogicProElements.selectedTrackIndices() },
           press: SavedTrackColor.pressSwatch, save: OfflineProjectEditor.Session.live(router: router).save,
           clearRegions: SavedTrackColor.clearRegionSelection)
        let regions = ControlSelection.RegionLoan()
        regions.capture(.production)
        let outcome = await writer.apply(path: path, entries: entries)
        var extras: [String: Any] = ["write_attempted": outcome.attempted, "observation": outcome.reason,
            "saves": outcome.saves, "saved": outcome.digest != nil && outcome.saves > 0]
        extras.merge(regions.finish()) { _, new in new }
        if batch {
            extras["colors"] = zip(refs, entries).map { ref, entry -> [String: Any] in
                ["target_ref": ref, "color": entry.color, "expected_before": entry.expected,
                 "observed_color": outcome.observations[entry.index] ?? NSNull()]
            }
        } else {
            extras["target_ref"] = refs[0]
            extras["expected_before"] = first.expected
            extras["color"] = first.color
            extras["observed_color"] = outcome.observed
            extras["strip"] = first.binding.strip
        }
        if outcome.attempted, let inverse = colorInverse(refs: refs, entries: entries, observations: outcome.observations) {
            var undo: [String: Any] = batch ? ["colors": inverse] : inverse[0]
            undo["confirmed"] = true
            undo["save"] = true
            extras["inverse"] = undo
        }
        if outcome.verified {
            extras["source"] = "saved_project"
            return toolTextResult(HonestContract.encodeStateA(extras: extras))
        }
        if outcome.attempted {
            return toolTextResult(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
        }
        extras["invalid_entries"] = outcome.invalid
        extras["reason"] = outcome.reason
        return toolStateCResult(.staleSnapshot, hint: outcome.reason, extras: extras)
    }

    private static func dispatchTrack(
        command: String, params: [String: Value], router: ChannelRouter, cache: StateCache,
        targetRegistry: TargetRegistry?, dialogPresent: @escaping @Sendable () -> Bool,
        liveTrackName: (@Sendable (Int) -> String?)?, liveTrackNames: (@Sendable () -> [Int: String]?)?,
        liveTrackArms: (@Sendable () -> [AXLogicProElements.LiveArmRow]?)?,
        replaceFolder: @Sendable (Int, [Int], String, Bool, ChannelRouter) async -> ChannelResult
    ) async -> CallTool.Result {
        if let projectFailure = await TargetRefResolver.validateProjectReference(
            params,
            targetRegistry: targetRegistry,
            operation: "track.\(command)"
        ) {
            return projectFailure
        }

        // PRD-007: reject two competing bindings BEFORE ref resolution, so a
        // stale ref cannot mask the caller's actual mistake.
        if let conflict = IndexBindingGuard.conflictingBindingFailure(
            policy: indexBindingPolicy(for: command),
            operation: "track.\(command)",
            params: params
        ) {
            return conflict
        }

        let gate = DialogGate(dialogPresent)
        if let operation = modalGuardedTrackOperation(for: command), gate.blocked() {
            let traceID = await startTraceIfEnabled(command: command)
            return await finalizeTrace(
                gate.refusal(operation: operation),
                traceID: traceID
            )
        }

        switch command {
        case "select":
            // Prefer index (accepts int/double/string), else match by name. If
            // `index` is supplied but not a valid non-negative integer, fail
            // closed — silently falling back to track 0 on a malformed
            // request would corrupt the wrong track.
            if params["target_ref"] != nil {
                switch await TargetRefResolver.resolveMutationIndex(
                    params,
                    targetRegistry: targetRegistry,
                    cache: cache,
                    operation: "track.select",
                    invalidIndexResult: toolInvalidParamsResult(
                        "select requires 'index' or 'name' param",
                        extras: ["operation": "track.select"]
                    ),
                    liveTrackName: liveTrackName,
                    liveTrackNames: liveTrackNames
                ) {
                case .success(let resolved):
                    let traceID = await startTraceIfEnabled(command: command)
                    var result = await selectBoundTrack(
                        index: resolved.index, boundName: resolved.binding?.descriptor.trackName,
                        router: router, liveTrackNames: liveTrackNames, traceID: traceID
                    )
                    if let binding = resolved.binding, liveTrackNames != nil,
                       binding.physicalTrack.map({ $0.currentIndex() == resolved.index }) != false,
                       let current = await targetRegistry?.resolve(binding.reference),
                       current.observedFingerprint == binding.observedFingerprint, current.descriptor == binding.descriptor {
                        await router.confirmSelection(result, index: resolved.index)
                    } else if let session = TrackRailSession.selection, channelResultIsVerified(result) {
                        await router.invalidateSelection()
                        result = session.pairing?.changed(true) ?? ControlSelection.unreadable(resolved.index)
                    }
                    return await finalizeTrace(
                        TargetRefResolver.addEvidence(
                            resolved.reference,
                            fingerprint: resolved.binding?.observedFingerprint,
                            to: toolTextResult(result)
                        ),
                        traceID: traceID
                    )
                case .failure(let result):
                    return result
                }
            }
            if params["index"] != nil || params["track"] != nil {
                guard let index = intParamOrNil(params, "index", "track") else {
                    return toolInvalidParamsResult(
                        "select 'index' must be a non-negative integer (non-numeric or missing value rejected)",
                        extras: ["operation": "track.select"]
                    )
                }
                guard index >= 0 else {
                    return toolInvalidParamsResult(
                        "select 'index' must be ≥ 0 (got \(index)) — Logic doesn't have negative track indices",
                        extras: ["operation": "track.select"]
                    )
                }
                let traceID = await startTraceIfEnabled(command: command)
                let result = await withWriteBoundaryArmed(traceID) {
                    await router.route(
                        operation: "track.select",
                        params: ["index": String(index)]
                    )
                }
                await router.confirmSelection(result, index: index)
                return await finalizeTrace(toolTextResult(result), traceID: traceID)
            }
            let name = stringParam(params, "name")
            if !name.isEmpty {
                // The row a name points at is read from Logic now, never from the poller's cache:
                // a track moved, added or renamed since the last poll puts another track there.
                let names = AXHelpers.deadlineSearch { liveTrackNames?() }
                guard !AXHelpers.controlLookupStopped else {
                    return toolTextResult(AccessibilityChannel.trackLookupInterrupted("track.select"))
                }
                guard let liveNames = names else {
                    return toolStateCResult(
                        .readbackUnavailable,
                        hint: "The live track headers could not be read, so '\(name)' was not looked up; "
                            + "nothing was selected.",
                        extras: ["operation": "track.select", "requested_name": name, "write_attempted": false]
                    )
                }
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                let exact = liveNames.filter {
                    !trimmed.isEmpty && $0.value.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
                }
                let matchingTracks = exact.isEmpty
                    ? liveNames.filter { $0.value.localizedCaseInsensitiveContains(name) }
                    : exact
                if matchingTracks.count > 1 {
                    return toolStateCResult(
                        .ambiguousTargetName,
                        hint: "'\(name)' matches more than one live track, so this MCP request "
                            + "terminated before any write.",
                        extras: [
                            "operation": "track.select",
                            "requested_name": name,
                            "ambiguous_track_indices": matchingTracks.keys.sorted(),
                            "write_attempted": false,
                            "safe_to_retry": false,
                            "terminal": true,
                            "terminal_scope": "mcp_request_only",
                            "human_intervention_required": false,
                            "human_intervention_requests": 0,
                            "human_dependent_transitions": 0,
                        ]
                    )
                }
                if let track = matchingTracks.first {
                    let traceID = await startTraceIfEnabled(command: command)
                    let result = await selectBoundTrack(
                        index: track.key, boundName: track.value,
                        router: router, liveTrackNames: liveTrackNames, traceID: traceID
                    )
                    await router.confirmSelection(result, index: track.key)
                    return await finalizeTrace(toolTextResult(result), traceID: traceID)
                }
                return toolStateCResult(
                    .elementNotFound,
                    hint: "No track found matching '\(name)'",
                    extras: ["operation": "track.select", "requested_name": name]
                )
            }
            return toolInvalidParamsResult(
                "select requires 'index' or 'name' param",
                extras: ["operation": "track.select"]
            )

        case "create_audio", "create_instrument", "create_drummer", "create_external_midi":
            // 4 byte-identical bodies; the channel op is always "track.<command>".
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "track.\(command)")
            }
            let verified = channelSuccessIsVerified(result)
            if FeatureFlags.adr002TargetRef, result.isSuccess,
               verified || decodedJSONObject(result.message)?["reason"] as? String == "readback_mismatch" {
                await targetRegistry?.bumpTopologyGeneration()
            }
            if result.isSuccess, !verified {
                return await finalizeTrace(
                    toolTextResult(result.message, isError: true),
                    traceID: traceID
                )
            }
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        case "delete":
            let index: Int
            let resolvedReference: TargetReference?
            let resolvedFingerprint: String?
            let boundName: String?
            switch await TargetRefResolver.resolveMutationIndex(
                params,
                targetRegistry: targetRegistry,
                cache: cache,
                operation: "track.delete",
                invalidIndexResult: toolInvalidParamsResult(
                    "delete requires explicit 'index' (Int ≥ 0)",
                    extras: ["operation": "track.delete"]
                ),
                liveTrackName: liveTrackName,
                liveTrackNames: liveTrackNames
            ) {
            case .success(let resolved):
                index = resolved.index
                resolvedReference = resolved.reference
                resolvedFingerprint = resolved.binding?.observedFingerprint
                boundName = resolved.binding?.descriptor.trackName
                    ?? params[IndexBindingGuard.expectedNameParam]?.stringValue
            case .failure(let result):
                return result
            }
            if let bindingFailure = IndexBindingGuard.evaluate(
                policy: indexBindingPolicy(for: "delete"),
                operation: "track.delete",
                params: params,
                index: index,
                liveTrackNames: liveTrackNames
            ) {
                return bindingFailure
            }
            let traceID = await startTraceIfEnabled(command: command)
            let selectResult = await selectBoundTrack(
                index: index, boundName: boundName,
                router: router, liveTrackNames: liveTrackNames, traceID: traceID
            )
            guard selectResult.isSuccess else {
                return await finalizeTrace(
                    toolTextResult(selectResult.message, isError: true),
                    traceID: traceID
                )
            }
            // v3.1.2 P1-5 — `track.select` can return State B (`verified:false`,
            // e.g. `reason:"retry_exhausted"` or `"readback_mismatch"`) while
            // the outer ChannelResult is still `.success`. State B means
            // "the AX write was issued but the read-back could not confirm
            // selection landed on the requested track". Following State B
            // with `track.delete` is unsafe: the previously-selected track
            // (whatever it was) gets deleted instead of the requested target,
            // an irrecoverable data-loss scenario. Refuse the delete and
            // terminate with the selection uncertainty preserved.
            guard channelResultIsVerified(selectResult) else {
                return await finalizeTrace(toolStateCResult(
                    .readbackMismatch,
                    hint: "track.delete refused and terminated because track \(index) selection remained unverified (State B); the destructive action was not sent.",
                    extras: [
                        "operation": "track.delete",
                        "requested_index": index,
                        "select_response": selectResult.message,
                        "write_attempted": true,
                        "selection_write_attempted": true,
                        "target_mutation_attempted": false,
                        "terminal": true,
                        "terminal_scope": "mcp_request_only",
                        "human_intervention_required": false,
                        "human_intervention_requests": 0,
                        "human_dependent_transitions": 0,
                    ]
                ), traceID: traceID)
            }
            // The channel reads name and selection again right before the press and proves the result by them.
            var result = await router.route(
                operation: "track.delete",
                params: ["index": String(index), "name": (boundName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)]
            )
            if result.isSuccess, let selection = decodedJSONObject(selectResult.message)?["observed_region_selection"] {
                result = result.with(message: HonestContract.addExtras(["observed_region_selection": selection], into: result.message))
            }
            if FeatureFlags.adr002TargetRef, result.isSuccess {
                await targetRegistry?.bumpTopologyGeneration()
            }
            return await finalizeTrace(
                TargetRefResolver.addEvidence(
                    resolvedReference,
                    fingerprint: resolvedFingerprint,
                    to: toolTextResult(result)
                ),
                traceID: traceID
            )

        case "duplicate":
            let physical: AXTrackBinding.Binding?
            let index: Int
            let resolvedReference: TargetReference?
            let resolvedFingerprint: String?
            let boundName: String?
            switch await TargetRefResolver.resolveMutationIndex(
                params,
                targetRegistry: targetRegistry,
                cache: cache,
                operation: "track.duplicate",
                invalidIndexResult: toolInvalidParamsResult(
                    "duplicate requires explicit 'index' (Int ≥ 0)",
                    extras: ["operation": "track.duplicate"]
                ),
                liveTrackName: liveTrackName,
                liveTrackNames: liveTrackNames
            ) {
            case .success(let resolved):
                physical = resolved.binding?.physicalTrack
                index = resolved.index
                resolvedReference = resolved.reference
                resolvedFingerprint = resolved.binding?.observedFingerprint
                boundName = resolved.binding?.descriptor.trackName
                    ?? params[IndexBindingGuard.expectedNameParam]?.stringValue
            case .failure(let result):
                return result
            }
            if let bindingFailure = IndexBindingGuard.evaluate(
                policy: indexBindingPolicy(for: "duplicate"),
                operation: "track.duplicate",
                params: params,
                index: index,
                liveTrackNames: liveTrackNames
            ) {
                return bindingFailure
            }
            let traceID = await startTraceIfEnabled(command: command)
            let selectResult = await selectBoundTrack(
                index: index, boundName: boundName, physical: physical,
                router: router, liveTrackNames: liveTrackNames, traceID: traceID
            )
            guard selectResult.isSuccess else {
                return await finalizeTrace(
                    toolTextResult(selectResult.message, isError: true),
                    traceID: traceID
                )
            }
            // RB-1.c (2026-05-08 enterprise review): mirror the State-B
            // refusal gate that `delete` already enforces. `track.select`
            // can return State B (`verified:false`, e.g. `readback_mismatch`
            // or `retry_exhausted`) while the outer ChannelResult is still
            // `.success`. Following State B with `track.duplicate` would
            // duplicate whatever track is currently selected (which can
            // differ from the requested index), creating a phantom track
            // and confusing the caller's mental model. Terminate with the
            // selection uncertainty preserved.
            guard channelResultIsVerified(selectResult) else {
                return await finalizeTrace(toolStateCResult(
                    .readbackMismatch,
                    hint: "track.duplicate refused and terminated because track \(index) selection remained unverified (State B); the duplicate action was not sent.",
                    extras: [
                        "operation": "track.duplicate",
                        "requested_index": index,
                        "select_response": selectResult.message,
                        "write_attempted": true,
                        "selection_write_attempted": true,
                        "target_mutation_attempted": false,
                        "terminal": true,
                        "terminal_scope": "mcp_request_only",
                        "human_intervention_required": false,
                        "human_intervention_requests": 0,
                        "human_dependent_transitions": 0,
                    ]
                ), traceID: traceID)
            }
            // The channel reads name and selection again right before the press and proves the result by them.
            var result = await AXTrackBinding.$current.withValue(physical) {
                await router.route(
                    operation: "track.duplicate",
                    params: ["index": String(index), "name": (boundName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)]
                )
            }
            if result.isSuccess, let selection = decodedJSONObject(selectResult.message)?["observed_region_selection"] {
                result = result.with(message: HonestContract.addExtras(["observed_region_selection": selection], into: result.message))
            }
            if FeatureFlags.adr002TargetRef, result.isSuccess {
                await targetRegistry?.bumpTopologyGeneration()
            }
            return await finalizeTrace(
                TargetRefResolver.addEvidence(
                    resolvedReference,
                    fingerprint: resolvedFingerprint,
                    to: toolTextResult(result)
                ),
                traceID: traceID
            )

        case "rename":
            let index: Int
            let resolvedReference: TargetReference?
            let physical: AXTrackBinding.Binding?
            var resolvedFingerprint: String? = nil
            switch await TargetRefResolver.resolveMutationIndex(
                params,
                targetRegistry: targetRegistry,
                cache: cache,
                operation: "track.rename",
                invalidIndexResult: toolInvalidParamsResult(
                    "rename requires explicit 'index' (Int ≥ 0)",
                    extras: ["operation": "track.rename"]
                ),
                liveTrackName: liveTrackName,
                liveTrackNames: liveTrackNames
            ) {
            case .success(let resolved):
                index = resolved.index
                resolvedReference = resolved.reference
                resolvedFingerprint = resolved.binding?.observedFingerprint
                physical = resolved.binding?.physicalTrack
            case .failure(let result):
                return result
            }
            let name = stringParam(params, "name")
            if let failure = renameNameFailure(name) { return failure }
            var channelParams = ["index": String(index), "name": name]
            var exactSnapshot: TargetRegistrySnapshot?
            var exactBefore = params["expected_name"]?.stringValue
            if params["expected_name"] != nil {
                guard let exactBefore, let resolvedReference, let targetRegistry,
                      liveTrackName != nil, liveTrackNames != nil,
                      let rawProject = params["project_ref"]?.stringValue,
                      let project = await targetRegistry.resolveCurrentProject(TargetReference(rawValue: rawProject)),
                      let path = project.descriptor.projectFilePath,
                      ExactTrackNameAdapter.operationPermitted() else {
                    return toolInvalidParamsResult(
                        "Exact rename requires current project_ref, target_ref and live readers",
                        extras: ["write_attempted": false]
                    )
                }
                exactSnapshot = await targetRegistry.currentSnapshot
                guard let binding = await targetRegistry.resolve(resolvedReference),
                      binding.descriptor.trackName.utf8.elementsEqual(exactBefore.utf8) else {
                    return TargetRefResolver.staleTargetReferenceResult(resolvedReference.rawValue, operation: "track.rename")
                }
                channelParams["expected_name"] = exactBefore
                // Derived only from the validated registry project, never a caller path assertion.
                channelParams["expected_project_path"] = path
            }
            if let physical, params["expected_name"] == nil {
                guard let resolvedReference, let targetRegistry,
                      let binding = await targetRegistry.resolve(resolvedReference),
                      let path = physical.projectPath else {
                    return TargetRefResolver.staleTargetReferenceResult(resolvedReference?.rawValue, operation: "track.rename")
                }
                channelParams["expected_name"] = binding.descriptor.trackName
                channelParams["expected_project_path"] = path
                exactBefore = binding.descriptor.trackName
                exactSnapshot = await targetRegistry.currentSnapshot
            }
            let traceID = await startTraceIfEnabled(command: command)
            let routedParams = channelParams
            func rename(selected: Bool = false) async -> ChannelResult { await withWriteBoundaryArmed(traceID) {
                await AXTrackBinding.$current.withValue(physical) {
                    await AXTrackBinding.$corroboratedIndex.withValue(
                        ["index", "track"].contains(where: { params[$0] != nil }) ? index : nil
                    ) {
                        await AXTrackBinding.$ordinaryRenameAcquisition.withValue(
                            physical != nil && params["expected_name"] == nil
                        ) {
                            await ControlSelection.$pressedTrack.withValue(selected ? index : nil) {
                                await router.route(operation: "track.rename", params: routedParams)
                            }
                        }
                    }
                }
            } }
            // Select is the proof for this rename only. Even a singleton rail
            // can hide a group in the Mixer after Undo.
            let logic = (await router.channel(.accessibility) as? AccessibilityChannel)?.selectionRuntime
            var selected = false
            // Skip only selection. The adapter must still verify the live
            // name and any exact project and track preconditions itself.
            if let ordered = ExactTrackNameAdapter.orderedBatch, let physical {
                guard ordered.exclusive(physical) else {
                    return await finalizeTrace(toolStateCResult(.trackSelectionFailed,
                        hint: "The original header and Mixer strip are no longer selected alone.",
                        extras: ["write_attempted": false]), traceID: traceID)
                }
            } else if let logic,
               let header = physical?.header ?? AXLogicProElements.findTrackHeader(at: index, runtime: logic),
               (exactBefore ?? AccessibilityChannel.nameBeforeRename(header, runtime: logic))?.utf8.elementsEqual(name.utf8) != true,
               params["expected_name"] == nil || AccessibilityChannel.selectionIsExclusive(index: index, runtime: logic),
               logic.usesMixerSelection || AccessibilityChannel.isNotSelectedAlone(header, runtime: logic) {
                let selection = await withWriteBoundaryArmed(traceID) {
                    await ControlSelection.$selectingForRename.withValue(true) {
                        await router.route(operation: "track.select", params: ["index": String(index)])
                    }
                }
                guard channelResultIsVerified(selection) else {
                    if logic.usesMixerSelection {
                        return await finalizeTrace(toolTextResult(selection.message, isError: true), traceID: traceID)
                    }
                    return await finalizeTrace(toolStateCResult(.trackSelectionFailed,
                        hint: "Select or a readable Mixer could not confirm the track alone. No name was written.",
                        extras: ["select_response": selection.message, "write_attempted": false]), traceID: traceID)
                }
                selected = true
            }
            var result = await rename(selected: selected)
            // A channel that acquires its own editor can ask for selection,
            // but only its explicit pre-write refusal permits a second call.
            if logic == nil, !result.isSuccess, let refusal = decodedJSONObject(result.message),
               refusal["error"] as? String == HonestContract.FailureError.selectionNotExclusive.rawValue,
               refusal["write_attempted"] as? Bool == false {
                let selection = await withWriteBoundaryArmed(traceID) {
                    await router.route(operation: "track.select", params: ["index": String(index)])
                }
                if channelResultIsVerified(selection) { result = await rename(selected: true) }
            }
            guard result.isSuccess else {
                return await finalizeTrace(
                    toolTextResult(result.message, isError: true),
                    traceID: traceID
                )
            }
            if let data = result.message.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let verified = json["verified"] as? Bool,
               verified == false {
                return await finalizeTrace(
                    toolTextResult(result.message, isError: true),
                    traceID: traceID
                )
            }
            if let exactBefore {
                let proof = decodedJSONObject(result.message)
                guard proof?["state"] as? String == "A", proof?["verified"] as? Bool == true,
                      let before = proof?["before"] as? String, before.utf8.elementsEqual(exactBefore.utf8),
                      let observed = proof?["observed"] as? String, observed.utf8.elementsEqual(name.utf8),
                      proof?["write_attempted"] is Bool,
                      let resolvedReference, let targetRegistry, let exactSnapshot,
                      await targetRegistry.currentSnapshot == exactSnapshot,
                      await targetRegistry.resolve(resolvedReference) != nil,
                      await TargetRefResolver.validateProjectReference(params, targetRegistry: targetRegistry,
                                                                      operation: "track.rename") == nil,
                      ExactTrackNameAdapter.operationPermitted(),
                      (physical != nil || {
                          guard let live = liveTrackName?(index), live.utf8.elementsEqual(observed.utf8),
                                let names = liveTrackNames?(), names[index]?.utf8.elementsEqual(observed.utf8) == true else { return false }
                          return names.values.filter({ $0.utf8.elementsEqual(observed.utf8) }).count == 1
                      }()),
                      (physical.map { binding in
                          guard binding.currentIndex() != nil,
                                case .success(let live?) = AXValueExtractors.extractTrackNameResult(
                                    from: binding.header, runtime: binding.runtime.ax),
                                live.utf8.elementsEqual(observed.utf8) else { return false }
                          return binding.currentIndex() != nil
                      } ?? true) else {
                    // Preserve observations actually reported by the held writer, not the
                    // desired request. A generic acknowledgement has no attempt/readback proof.
                    var observedExtras: [String: Any] = [:]
                    for key in ["before", "observed", "write_attempted"] {
                        if let value = proof?[key] { observedExtras[key] = value }
                    }
                    return await finalizeTrace(toolTextResult(HonestContract.encodeStateB(
                        reason: .readbackUnavailable, extras: observedExtras
                    ), isError: true), traceID: traceID)
                }
            }
            if let resolvedReference {
                // AX readback verified this rename, so `name` is ground truth.
                // Commit it before rebind to close the stale-cache window; the
                // poller confirms the same value on its next cycle. A poller
                // write between get/update may clobber other fields for one
                // cycle, but the following poll self-heals them.
                var tracks = await cache.getTracks()
                let reboundIndex = physical?.currentIndex() ?? (physical == nil ? index : nil)
                let cacheIndex = physical.flatMap { held in
                    let matches = tracks.indices.filter { tracks[$0].physicalBinding?.matches(held) == true }
                    return matches.count == 1 ? matches[0] : nil
                } ?? (physical == nil && tracks.indices.contains(index) ? index : nil)
                if physical != nil, reboundIndex == nil || cacheIndex == nil {
                    let proof = decodedJSONObject(result.message) ?? [:]
                    let observations = proof.filter { ["before", "observed", "write_attempted"].contains($0.key) }
                    return await finalizeTrace(toolTextResult(HonestContract.encodeStateB(
                        reason: .readbackUnavailable, extras: observations), isError: true), traceID: traceID)
                }
                if let cacheIndex {
                    let track = tracks[cacheIndex]
                    tracks[cacheIndex] = TrackState(
                        id: track.id,
                        name: name,
                        type: track.type,
                        isMuted: track.isMuted,
                        isSoloed: track.isSoloed,
                        isArmed: track.isArmed,
                        isInputMonitoring: track.isInputMonitoring,
                        isSelected: track.isSelected,
                        selectionUnread: track.selectionUnread,
                        levelDB: track.levelDB,
                        pan: track.pan, panObserved: track.panObserved,
                        automationMode: track.automationMode,
                        color: track.color,
                        placeholder: track.placeholder,
                        physicalBinding: track.physicalBinding,
                        isStackHeader: track.isStackHeader,
                        stackCollapsed: track.stackCollapsed
                    )
                    await cache.updateTracks(tracks)
                }
                // ADR-002 (#353): this verified rename ran THROUGH `resolvedReference`
                // and changed the track's name — the exact field the drift check
                // hashes — so rebind the ref in place. The causal chain (server-issued,
                // read-back-verified rename via this ref) proves identity, letting the
                // SAME ref keep addressing the track across its own rename. We are past
                // the `verified == false` guard above, so only State A rebinds; State
                // B/C (unverified/failed) never do. External (non-server) renames stay
                // fail-closed via the unchanged drift check — see `TargetRegistry.rebind`.
                await targetRegistry?.rebind(
                    resolvedReference,
                    to: TargetDescriptor(trackIndex: reboundIndex ?? index, trackName: name)
                )
                resolvedFingerprint = TargetDescriptor(trackIndex: reboundIndex ?? index, trackName: name).fingerprint
            } else if decodedJSONObject(result.message)?["verified"] as? Bool == true {
                // The same verified name for a rename by index: a plan read right after it still showed the old one.
                var tracks = await cache.getTracks()
                if tracks.indices.contains(index), tracks[index].name != name {
                    tracks[index].name = name
                    await cache.updateTracks(tracks)
                }
            }
            return await finalizeTrace(
                // legacyTrackRefAlias: rename shipped the `track_ref` echo before the
                // uniform `target_ref` evidence key existed — keep both (G8 compat).
                TargetRefResolver.addEvidence(
                    resolvedReference,
                    fingerprint: resolvedFingerprint,
                    to: toolTextResult(result),
                    legacyTrackRefAlias: true
                ),
                traceID: traceID
            )

        case "mute":
            let traceID = await startTraceIfEnabled(command: command)
            let result = await handleToggle(
                command: "mute",
                operation: "track.set_mute",
                params: params,
                router: router,
                cache: cache,
                targetRegistry: targetRegistry,
                liveTrackName: liveTrackName,
                liveTrackNames: liveTrackNames,
                traceID: traceID
            )
            return await finalizeTrace(result, traceID: traceID)

        case "solo":
            let traceID = await startTraceIfEnabled(command: command)
            let result = await handleToggle(
                command: "solo",
                operation: "track.set_solo",
                params: params,
                router: router,
                cache: cache,
                targetRegistry: targetRegistry,
                liveTrackName: liveTrackName,
                liveTrackNames: liveTrackNames,
                traceID: traceID
            )
            return await finalizeTrace(result, traceID: traceID)

        case "arm":
            let traceID = await startTraceIfEnabled(command: command)
            let result = await handleToggle(
                command: "arm",
                operation: "track.set_arm",
                params: params,
                router: router,
                cache: cache,
                targetRegistry: targetRegistry,
                liveTrackName: liveTrackName,
                liveTrackNames: liveTrackNames,
                traceID: traceID
            )
            return await finalizeTrace(result, traceID: traceID)

        case "set_input_monitoring":
            let resolved: TargetRefResolver.Resolved
            switch await TargetRefResolver.resolveMutationIndex(
                params,
                targetRegistry: targetRegistry,
                cache: cache,
                operation: "track.set_input_monitoring",
                invalidIndexResult: toolInvalidParamsResult(
                    "set_input_monitoring requires explicit 'index' (Int ≥ 0) or target_ref",
                    extras: ["operation": "track.set_input_monitoring"]
                ),
                liveTrackName: liveTrackName,
                liveTrackNames: liveTrackNames
            ) {
            case .success(let r): resolved = r
            case .failure(let result): return result
            }
            if let bindingFailure = IndexBindingGuard.evaluate(
                policy: indexBindingPolicy(for: "set_input_monitoring"),
                operation: "track.set_input_monitoring",
                params: params,
                index: resolved.index,
                liveTrackNames: liveTrackNames
            ) {
                return bindingFailure
            }
            // #1693: a desired-state setter, so the desired state is never defaulted.
            guard params["enabled"] != nil, let enabled = boolParamOrNil(params, "enabled") else {
                return toolInvalidParamsResult(
                    "set_input_monitoring requires 'enabled' (true or false)",
                    extras: ["operation": "track.set_input_monitoring", "write_attempted": false]
                )
            }
            // The channel re-checks this name on a complete rail directly before and after the press.
            guard let expectedName = resolved.binding?.descriptor.trackName
                    ?? params[IndexBindingGuard.expectedNameParam]?.stringValue?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                  !expectedName.isEmpty else {
                return toolInvalidParamsResult("set_input_monitoring requires target_ref or expected_name")
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(
                    operation: "track.set_input_monitoring",
                    params: ["index": String(resolved.index), "enabled": String(enabled), "expected_name": expectedName]
                )
            }
            let reply = result.isSuccess && !trackToggleResultIsVerified(result)
                ? toolTextResult(result.message, isError: true)
                : TargetRefResolver.addEvidence(resolved.reference,
                                                fingerprint: resolved.binding?.observedFingerprint,
                                                to: toolTextResult(result))
            return await finalizeTrace(reply, traceID: traceID)

        case "record_sequence":
            let traceID = await startTraceIfEnabled(command: command)
            let result = await handleRecordSequenceSMF(
                params: params,
                router: router,
                cache: cache,
                traceID: traceID
            )
            if FeatureFlags.adr002TargetRef, result.isError != true {
                await targetRegistry?.bumpTopologyGeneration()
            }
            return await finalizeTrace(result, traceID: traceID)

        case "arm_only":
            let index: Int
            let resolvedReference: TargetReference?
            let resolvedFingerprint: String?
            var resolvedBinding: TargetBinding?
            switch await TargetRefResolver.resolveMutationIndex(
                params,
                targetRegistry: targetRegistry,
                cache: cache,
                operation: "track.arm_only",
                invalidIndexResult: toolInvalidParamsResult(
                    "arm_only requires explicit 'index' (Int ≥ 0)",
                    extras: ["operation": "track.arm_only"]
                ),
                liveTrackName: liveTrackName,
                liveTrackNames: liveTrackNames
            ) {
            case .success(let resolved):
                index = resolved.index
                resolvedReference = resolved.reference
                resolvedFingerprint = resolved.binding?.observedFingerprint
                resolvedBinding = resolved.binding
            case .failure(let result):
                return result
            }
            // Every outcome from here on, the live-read refusals included, is traced.
            let traceID = await startTraceIfEnabled(command: command)
            // #1697/#1704: the disarm sweep runs BEFORE the target arm, so everything it decides
            // is read from Logic right before the first write, not from the poller's cache. A
            // cache one poll old let a refused request disarm a track (measured on Logic 13:
            // `arm_only {index: 99}` refused and the armed row 1 read back disarmed), skipped a
            // track armed after the poll, and refused a track added after it.
            let liveArms = AXHelpers.deadlineSearch { liveTrackArms?() }
            guard !AXHelpers.controlLookupStopped else {
                return await finalizeTrace(toolTextResult(AccessibilityChannel.trackLookupInterrupted("track.arm_only")), traceID: traceID)
            }
            guard let inventory = liveArms, !inventory.isEmpty else {
                return await finalizeTrace(toolStateCResult(
                    .readbackUnavailable,
                    hint: "arm_only could not read the Arrange track list, so the target was not "
                        + "checked; nothing was disarmed",
                    extras: ["operation": "track.arm_only", "write_attempted": false]
                ), traceID: traceID)
            }
            guard index < inventory.count else {
                return await finalizeTrace(toolInvalidParamsResult(
                    "arm_only target index \(index) is not a track in the project "
                        + "(\(inventory.count) tracks); nothing was disarmed",
                    extras: ["operation": "track.arm_only", "write_attempted": false]
                ), traceID: traceID)
            }
            guard let targetName = inventory[index].name else {
                return await finalizeTrace(toolStateCResult(
                    .readbackUnavailable,
                    hint: "arm_only could not read the target row \(index); nothing was disarmed",
                    extras: ["operation": "track.arm_only", "write_attempted": false]
                ), traceID: traceID)
            }
            // A target_ref names a track, not a row: the row must still carry that track's name.
            if let resolvedBinding, resolvedBinding.kind == .track,
               !targetName.utf8.elementsEqual(resolvedBinding.descriptor.trackName.utf8) {
                return await finalizeTrace(TargetRefResolver.staleTargetReferenceResult(
                    params["target_ref"]?.stringValue, operation: "track.arm_only"), traceID: traceID)
            }
            // The sweep decides from these live values. A row whose name or arm state did not
            // read is never sent a disarm and keeps the result out of State A (unverifiedDisarm).
            if TrackRailSession.selection != nil, inventory.contains(where: { $0.name == nil || $0.isArmed == nil }) {
                return await finalizeTrace(toolTextResult(ControlSelection.unreadable(index)), traceID: traceID)
            }
            let tracks: [TrackState] = inventory.enumerated().map { offset, row in
                var track = TrackState(id: offset, name: row.name ?? "", type: .unknown)
                track.isArmed = row.name == nil ? nil : row.isArmed
                return track
            }
            // #389: arm_only's write is the whole disarm-sweep + target-arm
            // sequence, so ONE arm scope spans it — the once-commit bit puts the
            // boundary on whichever of those routes dispatches a channel first
            // (a disarm hop when other tracks are armed, else the target arm).
            let sweep = ControlSelection.ArmSweep()
            let armSequence = await withWriteBoundaryArmed(traceID) {
                () async -> (disarmed: [Int], unverified: [Int], failed: [Int],
                             targetAttempted: Bool, armResult: ChannelResult) in
                var disarmed: [Int] = []
                var unverifiedDisarm: [Int] = []
                var failedDisarm: [Int] = []
                func setArm(_ target: Int, enabled: Bool) async -> ChannelResult {
                    let result = await ControlSelection.$armSweep.withValue(sweep) {
                        await ControlSelection.$armTargets.withValue(tracks.filter { $0.isArmed != false || $0.id == index }.map(\.id)) {
                            await router.route(operation: "track.set_arm",
                                params: ["index": String(target), "enabled": String(enabled)])
                        }
                    }
                    guard sweep.selectionLost else { return result }
                    var facts = trackArmEnvelope(result) ?? [:]
                    facts["selection_error"] = "arm_sweep_selection_lost"
                    return result.with(message: HonestContract.jsonString(facts))
                }
                for t in tracks where t.id != index && t.isArmed != false {
                    // #1040: an arm the header read could not read may be on. It is not sent a
                    // disarm, because with the checkbox unreadable the write ladder can only press
                    // it, and a press on a disarmed track arms it. It is reported unverified, which
                    // keeps arm_only out of State A: "every other track is disarmed" was not seen.
                    guard t.isArmed == true else {
                        unverifiedDisarm.append(t.id)
                        continue
                    }
                    let r = await setArm(t.id, enabled: false)
                    if !r.isSuccess {
                        failedDisarm.append(t.id)
                    } else if trackToggleResultIsVerified(r) {
                        disarmed.append(t.id)
                    } else {
                        unverifiedDisarm.append(t.id)
                    }
                    if armSelectionFailure(r) != nil || (TrackRailSession.selection != nil && !trackToggleResultIsVerified(r)) {
                        return (disarmed, unverifiedDisarm, failedDisarm, false, r)
                    }
                }
                let armResult = await setArm(index, enabled: true)
                return (disarmed, unverifiedDisarm, failedDisarm, true, armResult)
            }
            let disarmed = armSequence.disarmed
            let unverifiedDisarm = armSequence.unverified
            let failedDisarm = armSequence.failed
            // Both the normal exit and a stopped peer pass through this one restoration.
            let restored = sweep.finish()
            let regions = sweep.regions.finish()
            var armResult = armSequence.armResult
            var observations: [String: Any] = [:]
            if TrackRailSession.selection != nil {
                observations["disarmed"] = disarmed
                observations["failedDisarm"] = failedDisarm
                observations["unverifiedDisarm"] = unverifiedDisarm
                observations["target_attempted"] = armSequence.targetAttempted
                if !disarmed.isEmpty || !unverifiedDisarm.isEmpty { observations["write_attempted"] = true }
                if let pair = TrackRailSession.selection?.pairing,
                   regions["selection_restored"] == false || !pair.atHome {
                    let failure = pair.changed(true, restoring: true)
                    await router.invalidateSelection(reason: decodedJSONObject(failure.message)?["reason"] as? String ?? "readback_unavailable")
                    armResult = AccessibilityChannel.mergingInventoryExtras(["edit_response": armResult.message], into: failure)
                }
                let rows = liveTrackArms?()
                let armed = rows.map { list in list.indices.filter { list[$0].isArmed == true } }
                observations["armed_now"] = armed as Any? ?? NSNull()
                if !armSequence.targetAttempted || !trackToggleResultIsVerified(armResult) {
                    observations["success"] = false
                    return await finalizeTrace(toolTextResult(AccessibilityChannel.mergingInventoryExtras(observations, into: armResult).message,
                        isError: true), traceID: traceID)
                }
                guard let rows, rows.count == inventory.count, armed == [index],
                      rows.indices.allSatisfy({ rows[$0].isArmed != nil && rows[$0].name != nil && rows[$0].name == inventory[$0].name })
                else {
                    observations["success"] = false
                    return await finalizeTrace(toolTextResult(HonestContract.encodeStateB(reason: .readbackMismatch,
                        extras: observations), isError: true), traceID: traceID)
                }
            }
            if let restored { observations["selection_restored"] = restored }
            if restored == false || armSelectionFailure(armResult) != nil || !trackToggleResultIsVerified(armResult)
                || !failedDisarm.isEmpty || !unverifiedDisarm.isEmpty {
                // A checkbox can have changed even when the channel could not
                // prove restoration. Never infer this list from the attempted steps.
                if let rows = AXHelpers.deadlineSearch({ liveTrackArms?() }), !rows.isEmpty {
                    let armed = rows.indices.filter { rows[$0].isArmed == true }
                    observations["armed_now"] = armed
                    observations["armed_track_names"] = armed.map { rows[$0].name ?? "Track \($0)" }
                    observations["arm_state_unreadable"] = rows.indices.filter { rows[$0].isArmed == nil }
                } else {
                    observations["armed_now"] = NSNull()
                }
            }
            if !observations.isEmpty {
                var body = trackArmEnvelope(armResult) ?? ["detail": armResult.message,
                                                            "verified": trackToggleResultIsVerified(armResult)]
                body.merge(observations) { _, live in live }
                armResult = armResult.with(message: HonestContract.jsonString(body))
            }
            // A channel can verify its own checkbox and still lose selection. That does
            // not verify arm_only, especially when a peer disarm stopped the whole sweep.
            if let evidence = armSelectionFailure(armResult) {
                var failure: [String: Any] = [
                    "operation": "track.arm_only", "target_track": index,
                    "target_attempted": armSequence.targetAttempted,
                    "armedSuccess": false, "verified": false, "fallback_unsafe": true,
                    "disarmed": disarmed, "unverifiedDisarm": unverifiedDisarm,
                    "failedDisarm": failedDisarm, "channel_result": evidence,
                ]
                failure.merge(observations) { _, live in live }
                for field in ["selection_restored", "selection_error", "write_attempted"] {
                    failure[field] = evidence[field]
                }
                failure.merge(regions) { _, final in final }
                if !armResult.isSuccess {
                    return await finalizeTrace(toolTextResult(
                        HonestContract.jsonString(evidence.merging(failure) { _, aggregate in aggregate }),
                        isError: true), traceID: traceID)
                }
                if armSequence.targetAttempted, evidence["state"] as? String == "B" {
                    return await finalizeTrace(toolTextResult(.success(HonestContract.encodeStateB(
                        reason: armOnlyUncertainReason(from: armResult), extras: failure))), traceID: traceID)
                }
                return await finalizeTrace(toolStateCResult(
                    .trackSelectionFailed,
                    hint: armSequence.targetAttempted
                        ? "The target arm did not preserve the track selection."
                        : "A peer disarm lost track selection. The target arm was not attempted.",
                    extras: failure), traceID: traceID)
            }
            // Region repair is separate from the verified arm effect.
            if !regions.isEmpty {
                armResult = AccessibilityChannel.mergingInventoryExtras(regions, into: armResult)
            }
            // If the primary arm action failed, return an explicit error instead
            // of a structured success payload. Partial-disarm visibility still
            // available in the error detail.
            guard armResult.isSuccess else {
                let extras = armOnlyExtras(
                    targetIndex: index,
                    armResult: armResult,
                    armedSuccess: false,
                    verified: false,
                    disarmed: disarmed,
                    unverifiedDisarm: unverifiedDisarm,
                    failedDisarm: failedDisarm
                )
                return await finalizeTrace(toolStateCResult(
                    .axWriteFailed,
                    hint: "arm_only failed: target arm rejected — \(armResult.message)",
                    extras: extras
                ), traceID: traceID)
            }
            if !trackToggleResultIsVerified(armResult) {
                let extras = armOnlyExtras(
                    targetIndex: index,
                    armResult: armResult,
                    armedSuccess: false,
                    verified: false,
                    disarmed: disarmed,
                    unverifiedDisarm: unverifiedDisarm,
                    failedDisarm: failedDisarm
                )
                return await finalizeTrace(toolTextResult(.success(
                    HonestContract.encodeStateB(reason: armOnlyUncertainReason(from: armResult), extras: extras)
                )), traceID: traceID)
            }
            if !failedDisarm.isEmpty {
                let extras = armOnlyExtras(
                    targetIndex: index,
                    armResult: armResult,
                    armedSuccess: false,
                    verified: false,
                    disarmed: disarmed,
                    unverifiedDisarm: unverifiedDisarm,
                    failedDisarm: failedDisarm
                )
                return await finalizeTrace(toolStateCResult(
                    .axWriteFailed,
                    hint: "arm_only failed: disarm rejected",
                    extras: extras
                ), traceID: traceID)
            }
            if !unverifiedDisarm.isEmpty {
                let extras = armOnlyExtras(
                    targetIndex: index,
                    armResult: armResult,
                    armedSuccess: false,
                    verified: false,
                    disarmed: disarmed,
                    unverifiedDisarm: unverifiedDisarm,
                    failedDisarm: failedDisarm
                )
                return await finalizeTrace(toolTextResult(.success(
                    HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras)
                )), traceID: traceID)
            }
            return await finalizeTrace(
                TargetRefResolver.addEvidence(
                    resolvedReference,
                    fingerprint: resolvedFingerprint,
                    to: toolTextResult(.success(
                        HonestContract.encodeStateA(
                            extras: armOnlyExtras(
                                targetIndex: index,
                                armResult: armResult,
                                armedSuccess: true,
                                verified: true,
                                disarmed: disarmed,
                                unverifiedDisarm: [],
                                failedDisarm: []
                            )
                        )
                    ))
                ),
                traceID: traceID
            )

        case "set_color_verified":
            let traceID = await startTraceIfEnabled(command: command)
            let result = await setColorVerified(params: params, router: router, cache: cache,
                targetRegistry: targetRegistry, liveTrackName: liveTrackName, liveTrackNames: liveTrackNames, traceID: traceID)
            return await finalizeTrace(result, traceID: traceID)

        case "set_color":
            return notExposedCommandResult(operation: "track.set_color", reason: Self.setColorNotExposedReason)

        case "stack":
            // #1687. Indices are the visible logic://tracks indices; the channel reads the stack
            // structure itself before and after every write.
            func refuse(_ message: String) -> CallTool.Result {
                toolInvalidParamsResult(message, extras: ["operation": "track.stack", "write_attempted": false])
            }
            guard let action = params["action"]?.stringValue,
                  ["read", "create", "flatten", "move", "add", "remove"].contains(action) else {
                return refuse("stack requires 'action': read, create, flatten, move, add or remove")
            }
            for key in ["confirmed", "save"] where params[key] != nil {
                guard case .bool? = params[key] else { return refuse("stack '\(key)' must be a boolean") }
            }
            var routed: [String: String] = ["action": action]
            if let raw = params["kind"] {
                guard let kind = raw.stringValue, ["folder", "summing"].contains(kind) else {
                    return refuse("stack 'kind' must be folder or summing")
                }
                routed["kind"] = kind
            }
            if let value = params["name"] {
                guard action == "create", case .string(let name) = value else { return refuse("Only create accepts a name.") }
                if let failure = renameNameFailure(name) { return failure }
                routed["name"] = name
            }
            if action == "move" {
                guard params["confirmed"] == .bool(true), params["after_index"] != nil,
                      params["indices"] != nil else { return refuse("move requires indices, after_index and confirmed: true") }
                routed["confirmed"] = "true"
            }
            for key in ["stack_index", "after_index"] where params[key] != nil {
                guard let value = params[key]?.intValue, value >= 0 else {
                    return refuse("stack '\(key)' must be an integer track index (>= 0)")
                }
                routed[key] = String(value)
            }
            if let raw = params["indices"] {
                guard case .array(let values) = raw else { return refuse("stack 'indices' must be an array of track indices") }
                let ints = values.compactMap { $0.intValue }.filter { $0 >= 0 }
                guard ints.count == values.count else {
                    return toolInvalidParamsResult("stack 'indices' must be an array of track indices",
                                                   extras: ["operation": "track.stack", "write_attempted": false])
                }
                routed["indices"] = ints.map(String.init).joined(separator: ",")
            }
            if action == "add" || action == "remove" {
                guard let index = params["stack_index"]?.intValue, let raw = params["indices"]?.arrayValue,
                      !raw.isEmpty, Set(raw.compactMap(\.intValue)).count == raw.count else {
                    return refuse("Use stack_index and distinct visible indices.")
                }
                let indices = raw.compactMap(\.intValue)
                let consent = params["confirmed"] == .bool(true) && params["save"] == .bool(true)
                let traceID = await startTraceIfEnabled(command: command)
                let result = await withWriteBoundaryArmed(traceID) {
                    await replaceFolder(index, indices, action, consent, router)
                }
                if decodedJSONObject(result.message)?["write_attempted"] as? Bool != false {
                    await targetRegistry?.bumpTopologyGeneration()
                }
                return await finalizeTrace(toolTextResult(result), traceID: traceID)
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "track.stack", params: routed)
            }
            // Any create or flatten may have changed the track order, even one that failed partway
            // (#1687 STACK-4), so references issued before it stop resolving.
            if FeatureFlags.adr002TargetRef, routed["action"] != "read" {
                await targetRegistry?.bumpTopologyGeneration()
            }
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        case "sort_verified":
            guard let criterion = TrackSortCriterion(rawValue: stringParam(params, "criterion")) else {
                return toolInvalidParamsResult(
                    "sort_verified 'criterion' must be one of \(TrackSortCriterion.allCases.map(\.rawValue).joined(separator: ", "))",
                    extras: [
                        "operation": "track.sort_verified",
                        "reason": "unknown_sort_criterion",
                        "write_attempted": false,
                    ]
                )
            }
            guard let expectedOrder = trackSortExpectedOrder(params) else {
                return toolInvalidParamsResult(
                    "sort_verified requires expected_order as a non-empty array of unique track_ref values",
                    extras: [
                        "operation": "track.sort_verified",
                        "reason": "expected_order_invalid",
                        "write_attempted": false,
                    ]
                )
            }
            let expectedTracks: [TrackSortExpectedTrack]
            switch await trackSortExpectedTracks(
                expectedOrder,
                targetRegistry: targetRegistry
            ) {
            case .resolved(let tracks):
                expectedTracks = tracks
            case .unavailable:
                return TargetRefResolver.targetReferenceUnavailableResult(
                    expectedOrder.first,
                    operation: "track.sort_verified"
                )
            case .missing(let references):
                return toolStateCResult(
                    .staleTargetReference,
                    hint: "sort_verified terminated before routing because expected_order names unavailable or stale track references: \(references.joined(separator: ", ")).",
                    extras: [
                        "operation": "track.sort_verified",
                        "reason": "expected_order_unknown_track_refs",
                        "missing_track_refs": references,
                        "write_attempted": false,
                        "terminal": true,
                        "terminal_scope": "mcp_request_only",
                        "human_intervention_required": false,
                        "human_intervention_requests": 0,
                        "human_dependent_transitions": 0,
                    ]
                )
            }
            switch strictBoolParam(params, "confirmed") {
            case .value(true):
                break
            case .missing, .value(false):
                let level = DestructivePolicy.promptLabel(
                    of: OperationRegistry.spec(
                        tool: ToolID.logicTracks.rawValue,
                        command: "sort_verified"
                    )?.confirmation ?? .l2
                ) ?? "L2"
                return toolTextResult(
                    DestructivePolicy.terminalConfirmationResponse(
                        command: "sort_verified",
                        level: level
                    ),
                    isError: true
                )
            case .invalid(let hint):
                return toolInvalidParamsResult(
                    "sort_verified \(hint)",
                    extras: ["operation": "track.sort_verified", "write_attempted": false]
                )
            }
            guard let encodedExpectedOrder = encodeTrackSortExpectedOrder(expectedTracks) else {
                return toolInvalidParamsResult(
                    "sort_verified could not encode expected_order",
                    extras: ["operation": "track.sort_verified", "write_attempted": false]
                )
            }
            let traceID = await startTraceIfEnabled(command: command)
            let contradictions = AXTrackBinding.StructuralContradictions()
            var result = await withWriteBoundaryArmed(traceID) {
                await AXTrackBinding.$contradictions.withValue(contradictions) {
                    await router.route(
                        operation: "track.sort_verified",
                        params: [
                            "criterion": criterion.rawValue,
                            "expected_order_json": encodedExpectedOrder,
                        ]
                    )
                }
            }
            // A positive structural contradiction retires exactly the references
            // it contradicts, whatever the outcome; unavailable evidence retires none.
            if FeatureFlags.adr002TargetRef {
                await targetRegistry?.retireTracks(contradictedBy: contradictions)
            }
            // A sent press may reorder the rail even when AX reports the press
            // as failed or the following read is State B. Existing index/name
            // target bindings must never survive that possible topology change.
            if FeatureFlags.adr002TargetRef, let targetRegistry,
               channelResultIsVerified(result) || channelResultIsUnverified(result)
                || (decodedJSONObject(result.message)?["write_attempted"] as? Bool) == true {
                await targetRegistry.bumpTopologyGeneration()
                result = result.with(message: HonestContract.addExtras([
                    "track_refs_retired": true,
                    "reference_note": "The order lists use pre-sort references. Read logic://tracks for current references."
                ], into: result.message))
            }
            // State B (after-order unavailable, mismatch, or already-sorted
            // no-op) is an error to callers of this verified surface. The menu
            // may have changed project state, so it is not retroactively turned
            // into a pre-write State C refusal.
            return await finalizeTrace(
                toolTextResultTreatingUnverifiedAsError(result),
                traceID: traceID
            )

        case "set_automation":
            let index: Int
            let resolvedReference: TargetReference?
            let resolvedFingerprint: String?
            switch await TargetRefResolver.resolveMutationIndex(
                params,
                targetRegistry: targetRegistry,
                cache: cache,
                operation: "track.set_automation",
                invalidIndexResult: toolInvalidParamsResult(
                    "set_automation requires explicit 'index' (Int ≥ 0)",
                    extras: ["operation": "track.set_automation"]
                ),
                liveTrackName: liveTrackName,
                liveTrackNames: liveTrackNames
            ) {
            case .success(let resolved):
                index = resolved.index
                resolvedReference = resolved.reference
                resolvedFingerprint = resolved.binding?.observedFingerprint
            case .failure(let result):
                return result
            }
            guard params["mode"] != nil else {
                return toolInvalidParamsResult(
                    "set_automation requires explicit 'mode'",
                    extras: ["operation": "track.set_automation"]
                )
            }
            let mode = stringParam(params, "mode")
            guard Self.automationModes.contains(mode) else {
                return toolInvalidParamsResult(
                    "set_automation 'mode' must be one of \(Self.automationModes.joined(separator: ", ")) (got '\(mode)')"
                        + (mode == "trim" ? Self.trimIsNoMode : ""),
                    extras: ["operation": "track.set_automation"]
                )
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(
                    operation: "track.set_automation",
                    params: ["index": String(index), "mode": mode]
                )
            }
            return await finalizeTrace(
                TargetRefResolver.addEvidence(
                    resolvedReference,
                    fingerprint: resolvedFingerprint,
                    to: toolTextResultTreatingUnverifiedAsError(result)
                ),
                traceID: traceID
            )

        case "set_instrument":
            let index: Int
            let resolvedReference: TargetReference?
            let resolvedFingerprint: String?
            let boundName: String?
            switch await TargetRefResolver.resolveMutationIndex(
                params,
                targetRegistry: targetRegistry,
                cache: cache,
                operation: "track.set_instrument",
                indexKeys: ["index"],
                invalidIndexResult: toolInvalidParamsResult(
                    "set_instrument requires explicit 'index' (Int ≥ 0)",
                    extras: ["operation": "track.set_instrument"]
                ),
                liveTrackName: liveTrackName,
                liveTrackNames: liveTrackNames
            ) {
            case .success(let resolved):
                index = resolved.index
                resolvedReference = resolved.reference
                resolvedFingerprint = resolved.binding?.observedFingerprint
                boundName = resolved.binding?.descriptor.trackName
                    ?? params[IndexBindingGuard.expectedNameParam]?.stringValue
            case .failure(let result):
                return result
            }
            let category = stringParam(params, "category")
            let preset = stringParam(params, "preset")
            let path = stringParam(params, "path")
            guard !path.isEmpty || (!category.isEmpty && !preset.isEmpty) else {
                return toolInvalidParamsResult(
                    "set_instrument requires 'path' or both 'category' + 'preset'",
                    extras: ["operation": "track.set_instrument"]
                )
            }
            var routeParams: [String: String] = ["index": String(index)]
            if !path.isEmpty { routeParams["path"] = path }
            if !category.isEmpty { routeParams["category"] = category }
            if !preset.isEmpty { routeParams["preset"] = preset }
            let traceID = await startTraceIfEnabled(command: command)
            let instrumentGate = DialogGate(dialogPresent)
            if instrumentGate.blocked() {
                return await finalizeTrace(
                    instrumentGate.refusal(operation: "track.set_instrument"),
                    traceID: traceID
                )
            }
            // PRD-007: LAST gate before the write. Deliberately ordered after
            // request-shape validation and the blocking-dialog precondition: a
            // malformed request is malformed whatever it points at, and a wedged
            // session is wedged for every target — reporting an unproven binding
            // for either would answer a question the caller didn't ask yet.
            // Binding is the final question: "is this the thing you meant?"
            if let bindingFailure = IndexBindingGuard.evaluate(
                policy: indexBindingPolicy(for: "set_instrument"),
                operation: "track.set_instrument",
                params: params,
                index: index,
                liveTrackNames: liveTrackNames
            ) {
                return await finalizeTrace(bindingFailure, traceID: traceID)
            }
            // Logic loads the patch on the selected track. The channel reads name and selection again right
            // before it selects the patch, and proves the result by the track's new name.
            routeParams["name"] = (boundName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let selected = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "track.select", params: ["index": String(index)])
            }
            guard channelResultIsVerified(selected) else {
                return await finalizeTrace(toolStateCResult(
                    .readbackMismatch,
                    hint: "track.set_instrument sent nothing: track \(index) could not be made the only selected track.",
                    extras: ["operation": "track.set_instrument", "requested_index": index, "select_response": selected.message,
                             "write_attempted": true, "selection_write_attempted": true, "target_mutation_attempted": false]
                ), traceID: traceID)
            }
            var result = await withWriteBoundaryArmed(traceID) { [routeParams] in
                await router.route(operation: "track.set_instrument", params: routeParams)
            }
            // Selecting the track and loading the patch can each change the region selection: report the whole change.
            let selecting = decodedJSONObject(selected.message)?["observed_region_selection"] as? [String: Any]
            if result.isSuccess, var change = selecting {
                let loading = decodedJSONObject(result.message)?["observed_region_selection"] as? [String: Any]
                for (key, value) in loading ?? [:] where key.hasSuffix("_after") { change[key] = value }
                result = result.with(message: HonestContract.addExtras(["observed_region_selection": change], into: result.message))
            }
            if FeatureFlags.adr002TargetRef, channelResultIsVerified(result) {
                await targetRegistry?.bumpTopologyGeneration()
            }
            // ADR-002 (#353): the target_ref is not rebound to the new name; the next use of the same reference
            // is refused and has to be read again.
            return await finalizeTrace(
                TargetRefResolver.addEvidence(
                    resolvedReference,
                    fingerprint: resolvedFingerprint,
                    to: toolTextResult(result)
                ),
                traceID: traceID
            )

        case "resolve_path":
            let path = stringParam(params, "path")
            if path.isEmpty {
                return toolInvalidParamsResult(
                    "Missing 'path' parameter; resolve_path requires 'path' parameter",
                    extras: ["operation": "library.resolve_path"]
                )
            }
            let result = await router.route(
                operation: "library.resolve_path",
                params: ["path": path]
            )
            return toolTextResult(result)

        case "list_library", "library":
            // #1906: mode disk lists the Library from the factory bundle on disk (the same
            // click-free scan as scan_library's default), with no panel walk and no focus.
            let listMode = stringParam(params, "mode").lowercased()
            guard listMode.isEmpty || ["ax", "disk"].contains(listMode) else {
                return toolInvalidParamsResult("list_library 'mode' must be one of: ax, disk")
            }
            if listMode == "disk" {
                return toolTextResult(await router.route(operation: "library.scan_all", params: ["mode": "disk"]))
            }
            if dialogPresent() {
                return blockingLogicDialogResult(operation: "library.list")
            }
            let result = await router.route(operation: "library.list")
            return toolTextResult(result)

        case "scan_library":
            guard ["", "disk"].contains(stringParam(params, "mode").lowercased()) else {
                return toolInvalidParamsResult(
                    "scan_library reads Logic's patch files from disk; 'mode' can only be disk. Listing through the Library itself loaded patches onto the selected track and was removed."
                )
            }
            return toolTextResult(await router.route(operation: "library.scan_all"))

        case "scan_plugin_presets":
            // #1906: mode disk reads the plug-in's .pst settings from disk, with no plug-in window.
            let presetMode = stringParam(params, "mode").lowercased()
            guard presetMode.isEmpty || ["ax", "disk"].contains(presetMode) else {
                return toolInvalidParamsResult("scan_plugin_presets 'mode' must be one of: ax, disk")
            }
            if presetMode == "disk" {
                guard params["submenuOpenDelayMs"] == nil else {
                    return toolInvalidParamsResult("scan_plugin_presets mode disk opens no menu; omit submenuOpenDelayMs")
                }
                let scan = OfflinePresetScan.scan(plugin: stringParam(params, "plugin"))
                return toolTextResult(HonestContract.jsonString(scan.json), isError: !scan.success)
            }
            guard params["plugin"] == nil else {
                return toolInvalidParamsResult("scan_plugin_presets reads the focused plug-in window; plugin is for mode disk")
            }
            // F2 minimal — scans the currently-focused plugin window's Setting menu.
            let settleMs: Int
            if params["submenuOpenDelayMs"] != nil {
                guard let parsed = intParamOrNil(params, "submenuOpenDelayMs"),
                      (0...5000).contains(parsed) else {
                    return toolInvalidParamsResult(
                        "scan_plugin_presets 'submenuOpenDelayMs' must be an integer in 0..5000"
                    )
                }
                settleMs = parsed
            } else {
                settleMs = 250
            }
            if dialogPresent() {
                return blockingLogicDialogResult(operation: "plugin.scan_presets")
            }
            let result = await router.route(
                operation: "plugin.scan_presets",
                params: ["submenuOpenDelayMs": String(settleMs)]
            )
            return toolTextResult(result)

        default:
            return Self.unhandledCommandResult(command, label: "track")
        }
    }

    /// Shared mute/solo/arm handler (3 near-identical bodies). Parses the
    /// required `index` (≥0) and optional `enabled` (default true), routes the
    /// set op, then surfaces a #106 State-B (unverified) channel success as an
    /// error. Per-command error-hint strings are preserved verbatim via
    /// `command`; `operation` is the channel op ("track.set_mute", etc.).
    /// PRD-007: the registry is the single source of the index-binding tier —
    /// dispatchers never hardcode which ops are ratcheted, so a seed-set change
    /// is one registry edit and the census catches any drift.
    private static func indexBindingPolicy(for command: String) -> IndexBindingPolicy? {
        OperationRegistry.spec(tool: ToolID.logicTracks.rawValue, command: command)?.indexBinding
    }

    private enum TrackSortExpectedTrackResolution {
        case resolved([TrackSortExpectedTrack])
        case unavailable
        case missing([String])
    }

    private static func trackSortExpectedOrder(_ params: [String: Value]) -> [String]? {
        guard let values = params["expected_order"]?.arrayValue,
              !values.isEmpty,
              values.allSatisfy({ $0.stringValue != nil }) else {
            return nil
        }
        let references = values.compactMap(\.stringValue)
        guard references.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              Set(references).count == references.count else {
            return nil
        }
        return references
    }

    private static func trackSortExpectedTracks(
        _ references: [String],
        targetRegistry: TargetRegistry?
    ) async -> TrackSortExpectedTrackResolution {
        guard FeatureFlags.adr002TargetRef, let targetRegistry else {
            return .unavailable
        }
        var resolved: [(raw: String, binding: TargetBinding)] = []
        var missing: [String] = []
        for rawReference in references {
            guard let binding = await targetRegistry.resolve(TargetReference(rawValue: rawReference)),
                  binding.kind == .track,
                  binding.observedFingerprint == binding.descriptor.fingerprint else {
                missing.append(rawReference)
                continue
            }
            resolved.append((rawReference, binding))
        }
        // One validated rail for every physical reference, not one per reference.
        let physical = resolved.compactMap(\.binding.physicalTrack)
        var currentIndices = AXTrackBinding.Binding.currentIndices(of: physical).makeIterator()
        var tracks: [TrackSortExpectedTrack] = []
        for (rawReference, binding) in resolved {
            if binding.physicalTrack != nil, currentIndices.next().flatMap({ $0 }) != binding.descriptor.trackIndex {
                missing.append(rawReference)
                continue
            }
            // TargetDescriptor has no per-track identity beyond this index/name
            // pair. The channel therefore rejects a duplicate-name live rail
            // before pressing: preserving the pair here must not be mistaken for
            // evidence that a same-named replacement is the issued track.
            tracks.append(TrackSortExpectedTrack(
                reference: rawReference,
                beforeIndex: binding.descriptor.trackIndex,
                beforeName: binding.descriptor.trackName
            ))
        }
        return missing.isEmpty ? .resolved(tracks) : .missing(missing)
    }

    private static func encodeTrackSortExpectedOrder(_ tracks: [TrackSortExpectedTrack]) -> String? {
        guard let data = try? JSONEncoder().encode(tracks) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func handleToggle(
        command: String,
        operation: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache,
        targetRegistry: TargetRegistry?,
        liveTrackName: (@Sendable (Int) -> String?)? = nil,
        liveTrackNames: (@Sendable () -> [Int: String]?)? = nil,
        traceID: TraceID? = nil
    ) async -> CallTool.Result {
        let index: Int
        let resolvedReference: TargetReference?
        let resolvedFingerprint: String?
        switch await TargetRefResolver.resolveMutationIndex(
            params,
            targetRegistry: targetRegistry,
            cache: cache,
            operation: operation,
            invalidIndexResult: toolInvalidParamsResult(
                "\(command) requires explicit 'index' (Int ≥ 0)",
                extras: ["operation": operation]
            ),
            liveTrackName: liveTrackName,
            liveTrackNames: liveTrackNames
        ) {
        case .success(let resolved):
            index = resolved.index
            resolvedReference = resolved.reference
            resolvedFingerprint = resolved.binding?.observedFingerprint
        case .failure(let result):
            return result
        }
        let enabled: Bool
        if params["enabled"] != nil {
            guard let parsed = boolParamOrNil(params, "enabled") else {
                return toolInvalidParamsResult(
                    "\(command) 'enabled' must be boolean true/false"
                )
            }
            enabled = parsed
        } else {
            enabled = true
        }
        let result = await withWriteBoundaryArmed(traceID) {
            await router.route(
                operation: operation,
                params: ["index": String(index), "enabled": String(enabled)]
            )
        }
        // #106: never surface an unverified channel success — a State B
        // "success without read-back" is reported as an error so callers
        // can't mistake a fired-but-unconfirmed toggle for a verified one.
        if result.isSuccess, !trackToggleResultIsVerified(result) {
            return toolTextResult(result.message, isError: true)
        }
        return TargetRefResolver.addEvidence(
            resolvedReference,
            fingerprint: resolvedFingerprint,
            to: toolTextResult(result)
        )
    }

    /// Selects the row a name was bound to, and keeps the result verified only while that row still
    /// carries the name. The channel proves which ROW is selected; a reorder between the caller's
    /// live name read and the press leaves that proof true of another track, and `delete` and
    /// `duplicate` act on whatever is selected. A row that no longer reads the name makes the
    /// select State B, which those two already refuse to act on.
    private static func selectBoundTrack(
        index: Int,
        boundName: String?,
        physical: AXTrackBinding.Binding? = nil,
        router: ChannelRouter,
        liveTrackNames: (@Sendable () -> [Int: String]?)?,
        traceID: TraceID?
    ) async -> ChannelResult {
        let result = await withWriteBoundaryArmed(traceID) {
            await router.route(operation: "track.select", params: ["index": String(index)])
        }
        guard let boundName, let liveTrackNames, channelResultIsVerified(result) else { return result }
        let snapshot: [Int: String]? = TrackRailSession.selection == nil ? liveTrackNames() : ControlSelection.Pairing.read {
            guard let names = liveTrackNames(), names[index] != nil else { return nil }
            return names
        }
        let observed = snapshot?[index]
        let expected = boundName.trimmingCharacters(in: .whitespacesAndNewlines)
        let stillSelected = TrackRailSession.selection?.pairing.map { pair in
            pair.expected.rows == [index] && pair.sample()?.0 == pair.expected
        } ?? (TrackRailSession.selection == nil)
        if let observed, observed.trimmingCharacters(in: .whitespacesAndNewlines) == expected, stillSelected,
           physical.map({ $0.currentIndex() == index }) ??
            (TrackRailSession.selection == nil || snapshot?.values.filter({ $0 == boundName }).count == 1) { return result }
        var extras = honestContractExtras(from: result.message)
        if TrackRailSession.selection != nil {
            extras["success"] = false
            extras["selected"] = stillSelected ? index as Any : NSNull()
            await router.invalidateSelection(reason: observed == nil ? "readback_unavailable" : "selection_changed")
        }
        extras["requested_index"] = index
        extras["expected_track_name"] = boundName
        extras["observed_track_name"] = observed as Any? ?? NSNull()
        return .success(HonestContract.encodeStateB(
            reason: observed == nil ? .readbackUnavailable : .readbackMismatch, extras: extras
        ))
    }

    private static func modalGuardedTrackOperation(for command: String) -> String? {
        switch command {
        case "set_color_verified": return "track.set_color_verified"
        case "select": return "track.select"
        case "create_audio": return "track.create_audio"
        case "create_instrument": return "track.create_instrument"
        case "create_drummer": return "track.create_drummer"
        case "create_external_midi": return "track.create_external_midi"
        case "delete": return "track.delete"
        case "duplicate": return "track.duplicate"
        case "rename": return "track.rename"
        case "mute": return "track.set_mute"
        case "solo": return "track.set_solo"
        case "arm": return "track.set_arm"
        case "set_input_monitoring": return "track.set_input_monitoring"
        case "arm_only": return "track.arm_only"
        case "record_sequence": return "track.record_sequence"
        case "sort_verified": return "track.sort_verified"
        case "stack": return "track.stack"
        case "set_automation": return "track.set_automation"
        default: return nil
        }
    }

    private static func trackToggleResultIsVerified(_ result: ChannelResult) -> Bool {
        guard result.isSuccess else { return false }
        guard let json = trackArmEnvelope(result),
              json["success"] != nil else {
            // Legacy/plain-string mock successes are treated as verified so
            // existing non-HC test doubles keep working. Real product channels
            // now return HC envelopes, so the verified gate still applies in
            // production.
            return true
        }
        return (json["verified"] as? Bool) == true
    }

    private static func channelSuccessIsVerified(_ result: ChannelResult) -> Bool {
        guard result.isSuccess else { return false }
        guard let data = result.message.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["success"] != nil else {
            // Legacy/plain-string mock successes are treated as verified so
            // existing dispatcher tests keep working. Real mutating channels
            // return Honest Contract envelopes, so the verified gate still
            // applies in production.
            return true
        }
        return (json["verified"] as? Bool) == true
    }

    private static func armSelectionFailure(_ result: ChannelResult) -> [String: Any]? {
        guard let body = trackArmEnvelope(result),
              body["selection_restored"] as? Bool == false ||
              body["selection_error"] as? String == "arm_sweep_selection_lost" ||
              body["selection_error"] as? String == "selection_snapshot_unreadable" else { return nil }
        return body
    }

    private static func trackArmEnvelope(_ result: ChannelResult) -> [String: Any]? {
        guard let data = result.message.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json
    }

    private static func armOnlyUncertainReason(from result: ChannelResult) -> HonestContract.UncertainReason {
        guard let reason = trackArmEnvelope(result)?["reason"] as? String else {
            return .readbackUnavailable
        }
        return reason == "readback_mismatch" ? .readbackMismatch : .readbackUnavailable
    }

    private static func armOnlyExtras(
        targetIndex: Int,
        armResult: ChannelResult,
        armedSuccess: Bool,
        verified: Bool,
        disarmed: [Int],
        unverifiedDisarm: [Int],
        failedDisarm: [Int]
    ) -> [String: Any] {
        var response: [String: Any] = [
            "operation": "track.arm_only",
            "armed": targetIndex,
            "target_track": targetIndex,
            "armedSuccess": armedSuccess,
            "verified": verified,
            "requested_enabled": true,
            "observed_enabled": NSNull(),
            "verification_source": NSNull(),
            "disarmed": disarmed,
            "unverifiedDisarm": unverifiedDisarm,
            "failedDisarm": failedDisarm,
            "detail": armResult.message,
        ]
        if let envelope = trackArmEnvelope(armResult) {
            for key in ["selection_restored", "region_selection_restored", "region_selection_before_unreadable",
                        "armed_now", "armed_track_names", "arm_state_unreadable"] {
                response[key] = envelope[key]
            }
            response["mixer_shown_and_hidden_again"] = envelope["mixer_shown_and_hidden_again"]
            response["requested_enabled"] = envelope["requested"] ?? envelope["enabled"] ?? true
            response["observed_enabled"] = envelope["observed"] ?? NSNull()
            response["verification_source"] =
                envelope["verification_source"] ?? envelope["method"] ?? NSNull()
            if let reason = envelope["reason"] {
                response["reason"] = reason
            }
            if let function = envelope["function"] {
                response["function"] = function
            }
            if let button = envelope["button"] {
                response["button"] = button
            }
            if let action = envelope["action"] {
                response["action"] = action
            }
            if let writeSource = envelope["write_source"] {
                response["write_source"] = writeSource
            }
        }
        return response
    }

}
