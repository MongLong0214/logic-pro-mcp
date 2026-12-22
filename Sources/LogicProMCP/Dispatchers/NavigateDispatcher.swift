import Foundation
import MCP

struct NavigateDispatcher: OperationTraceDispatching {
    // Keeps dispatcher cases auditable against the registry so fallback cannot bypass strict validation.
    static let handledCommands: Set<String> = OperationRegistry.commands(for: .logicNavigate)

    static let tool = Tool(
        name: "logic_navigate",
        description: "Navigation and markers in Logic Pro. Commands: goto_bar, goto_marker, capture_markers, create_marker, delete_marker, rename_marker, zoom_to_fit, set_zoom, toggle_view. BREAKING since v3.3.0: delete_marker / rename_marker require explicit `index` (Int ≥ 0) — pre-v3.3.0 missing `index` defaulted to 0 and silently mutated marker 0; rename_marker also rejects empty `name`. Params: goto_bar -> { bar: Int }; goto_marker -> { index: Int } or { name: String } (an automatic name such as \"Marker 3\" is Logic's number for the third marker in order, not a fixed marker); capture_markers -> {} (explicit opt-in capture that may temporarily open Marker List; State A requires capture and UI-restoration readback); create_marker -> { name?: String } (at the bar nearest to the playhead; refused with marker_already_exists when that bar has one); rename_marker -> { index: Int (required, ≥ 0), name: String (required, non-empty) } (independent readback required for State A). Naming a marker needs stopped transport, no open Marker Text window, and a marker no other can be mistaken for: two markers of one name, or two that still have Logic's automatic names, cannot be told apart, and the request is refused with nothing written (create_marker then makes no marker; without a name it does). It may move the playhead to the marker and back; delete_marker -> { index: Int (required, ≥ 0) }; set_zoom -> { level: String, axis?: String } (in|out|fit|1..10; axis defaults to horizontal; vertical changes track height and does not support fit); toggle_view -> { view: String, visible?: Bool } (mixer|piano_roll|score|step_editor|library|inspector|automation). visible is Mixer-only and requests its observed final visibility; omitted visible preserves the legacy blind toggle.",
        inputSchema: commandParamsToolSchema(commandDescription: "Navigation command to execute")
    )

    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache
    ) async -> CallTool.Result {
        switch command {
        case "capture_markers":
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "nav.capture_markers")
            }
            return await finalizeTrace(
                toolTextResultTreatingUnverifiedAsError(result),
                traceID: traceID
            )

        case "goto_bar":
            guard params["bar"] != nil else {
                return toolInvalidParamsResult(
                    "goto_bar requires explicit 'bar'"
                )
            }
            guard let bar = intParamOrNil(params, "bar") else {
                return toolInvalidParamsResult(
                    "goto_bar 'bar' must be an integer in 1..\(TransportDispatcher.maxGotoBar)"
                )
            }
            guard (1...TransportDispatcher.maxGotoBar).contains(bar) else {
                return toolInvalidParamsResult(
                    "goto_bar 'bar' must be in 1..\(TransportDispatcher.maxGotoBar) (got \(bar))"
                )
            }
            let traceID = await startTraceIfEnabled(command: command)
            let requestedPosition = "\(bar).1.1.1"
            let beforeTransport = await TransportDispatcher.liveTransportState(router: router, cache: cache)
            if let unchanged = TransportDispatcher.gotoPositionUnchangedResult(
                requestedPosition: requestedPosition,
                beforeTransport: beforeTransport
            ) {
                return await finalizeTrace(unchanged, traceID: traceID)
            }
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(
                    operation: "transport.goto_position",
                    params: ["position": requestedPosition]
                )
            }
            let finalized = await TransportDispatcher.finalizeGotoPositionResult(
                result,
                requestedPosition: requestedPosition,
                beforeTransport: beforeTransport,
                router: router,
                cache: cache
            )
            return await finalizeTrace(finalized, traceID: traceID)

        case "goto_marker":
            // v3.1.10: resolve the target marker from the marker list and
            // navigate via `transport.goto_position` using its `position`
            // string. Pre-v3.1.10 this routed to `nav.goto_marker` →
            // `MIDIKeyCommandsChannel` CC 38 (Logic's "go to next marker"
            // hotkey), which ignores params entirely and just advances the
            // marker pointer by one — making both index- and name-based
            // goto silent no-ops relative to their parameter.
            // The list is read from Logic for this request. The cached one is as old as the last
            // time the Marker List was open, so a marker moved, added or renamed since then sent
            // the playhead to the wrong bar and reported State A for reaching it.
            let requestedIndex: Int?
            if params["index"] != nil {
                guard let index = intParamOrNil(params, "index"), index >= 0 else {
                    return toolInvalidParamsResult(
                        "goto_marker 'index' must be an integer >= 0"
                    )
                }
                requestedIndex = index
            } else {
                requestedIndex = nil
            }
            let name = stringParam(params, "name")
            guard requestedIndex != nil || !name.isEmpty else {
                return toolInvalidParamsResult(
                    "goto_marker requires 'index' or 'name' param",
                    extras: ["operation": "nav.goto_marker"]
                )
            }
            let traceID = await startTraceIfEnabled(command: command)
            let (freshMarkers, listExtras) = await acquireMarkers(router: router, cache: cache, traceID: traceID)
            guard let markers = freshMarkers else {
                // The one cause the caller can clear: Logic did not accept the menu press where it was.
                let pressRefused = (listExtras["marker_list_open_response"] as? String)
                    .flatMap(decodedJSONObject)?["menu_press_error"] != nil
                return await finalizeTrace(toolStateCResult(
                    .readbackUnavailable,
                    hint: "goto_marker terminated without navigation: the Marker List could not be read, so "
                        + "the marker's current position is unknown."
                        + (pressRefused ? " Logic did not accept Navigate > Open Marker List in its current "
                            + "state. Open the Marker List once and leave it open, or bring Logic Pro to the "
                            + "front, then call goto_marker again." : ""),
                    extras: listExtras.merging([
                        "operation": "nav.goto_marker", "write_attempted": false, "terminal": true,
                        "terminal_scope": "mcp_request_only", "human_intervention_required": false,
                        "human_intervention_requests": 0, "human_dependent_transitions": 0,
                    ]) { _, authoritative in authoritative }
                ), traceID: traceID)
            }
            func routeMarkerTarget(_ target: MarkerState) async -> CallTool.Result {
                // A position nobody could read is not a destination. This used to navigate anyway
                // and annotate the message afterwards, and until 2026-09-18 the value it navigated
                // to was `\(ordinal + 1).1.1.1` -- the marker's row number written in bar.beat
                // form. So `goto_marker` on an unparsed marker moved the playhead to a bar chosen
                // by list order, and told the caller in prose it had to read to find out.
                //
                // Refusing is the honest answer, and what is being refused is a WRITE. The
                // uncertainty merge below still runs for positions that DID parse but whose
                // provenance is not canonical.
                guard target.position != MarkerState.unreadablePosition else {
                    return await finalizeTrace(toolTextResult(
                        "goto_marker: the marker '\(target.name)' has no position this build could "
                        + "read from the Marker List, so there is nothing to navigate to. Its "
                        + "position_source is '\(target.positionSource.rawValue)'. Refusing rather "
                        + "than moving the playhead to a guess.",
                        isError: true
                    ), traceID: traceID)
                }
                let beforeTransport = await TransportDispatcher.liveTransportState(router: router, cache: cache)
                if let unchanged = TransportDispatcher.gotoPositionUnchangedResult(
                    requestedPosition: target.position,
                    beforeTransport: beforeTransport
                ) {
                    return await finalizeTrace(addingExtras(listExtras, to: unchanged), traceID: traceID)
                }
                var result = await withWriteBoundaryArmed(traceID) {
                    await router.route(
                        operation: "transport.goto_position",
                        params: ["position": target.position]
                    )
                }
                // canonical 마커는 응답 그대로. fallback/unknown 만 uncertainty
                // 머신 가독으로 surface (HC State A/B 한정; State C 보존).
                if !target.positionSource.isCanonical {
                    let merged = mergeMarkerUncertainty(
                        into: result.message, source: target.positionSource
                    )
                    result = result.isSuccess ? .success(merged) : .error(merged)
                }
                let finalized = await TransportDispatcher.finalizeGotoPositionResult(
                    result,
                    requestedPosition: target.position,
                    beforeTransport: beforeTransport,
                    router: router,
                    cache: cache
                )
                return await finalizeTrace(addingExtras(listExtras, to: finalized), traceID: traceID)
            }
            // H-2 (2026-05-08 enterprise review): a target that is not in the list is refused with
            // State C (`element_not_found`). The legacy `nav.goto_marker` (CC 38) fallback is
            // Logic's "go to next marker" hotkey, which ignores the requested marker.
            let target: MarkerState?
            if let requestedIndex {
                target = markers.first(where: { $0.id == requestedIndex })
            } else {
                // A name picks a marker only when it picks one: the marker called exactly that, or
                // the only one containing it.
                let exact = markers.filter { $0.name == name }
                let matches = exact.count == 1
                    ? exact : markers.filter { $0.name.localizedCaseInsensitiveContains(name) }
                if matches.count > 1 {
                    let candidates: [[String: Any]] = matches.map {
                        ["index": $0.id, "name": $0.name, "position": $0.position]
                    }
                    return await finalizeTrace(toolStateCResult(
                        .ambiguousTargetName,
                        hint: "'\(name)' matches more than one marker, so this MCP request "
                            + "terminated before the playhead moved.",
                        extras: listExtras.merging([
                            "operation": "nav.goto_marker",
                            "requested_name": name,
                            "ambiguous_marker_indices": matches.map(\.id).sorted(),
                            "ambiguous_markers": candidates,
                            "write_attempted": false,
                            "safe_to_retry": false,
                            "terminal": true,
                            "terminal_scope": "mcp_request_only",
                            "human_intervention_required": false,
                            "human_intervention_requests": 0,
                            "human_dependent_transitions": 0,
                        ]) { _, authoritative in authoritative }
                    ), traceID: traceID)
                }
                target = matches.first
            }
            if let target { return await routeMarkerTarget(target) }
            var extras = listExtras.merging([
                "marker_count": markers.count, "write_attempted": false, "terminal": true,
                "terminal_scope": "mcp_request_only", "human_intervention_required": false,
                "human_intervention_requests": 0, "human_dependent_transitions": 0,
            ]) { _, authoritative in authoritative }
            let missing: String
            if let requestedIndex {
                extras["requested_index"] = String(requestedIndex)
                missing = "marker index \(requestedIndex) was not found"
            } else {
                extras["requested_name"] = name
                missing = "no marker matching name '\(name)' was found"
            }
            return await finalizeTrace(toolStateCResult(
                .elementNotFound,
                hint: "goto_marker terminated without navigation: \(missing) in the marker list "
                    + "(count=\(markers.count)).",
                extras: extras
            ), traceID: traceID)

        case "create_marker":
            let providedName = stringParam(params, "name")
            if providedName.count > 250
                || !isOneLineMarkerName(providedName) {
                return toolInvalidParamsResult(
                    "create_marker 'name' must be one line of at most 250 characters without control characters",
                    extras: ["operation": "nav.create_marker"]
                )
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await finalizeCreateMarkerResult(
                requestedName: providedName.isEmpty ? nil : providedName,
                router: router,
                cache: cache,
                traceID: traceID
            )
            return await finalizeTrace(result, traceID: traceID)

        case "delete_marker":
            // RB-1.b (2026-05-08 enterprise review): pre-fix `intParam(default: 0)`
            // silently deleted marker 0 when `index` was missing/malformed.
            // Marker mutations are not undoable in the same project session,
            // so missing/negative target now fails closed.
            guard let index = intParamOrNil(params, "index"), index >= 0 else {
                return toolInvalidParamsResult(
                    "delete_marker requires explicit 'index' (Int ≥ 0)",
                    extras: ["operation": "nav.delete_marker"]
                )
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(
                    operation: "nav.delete_marker",
                    params: ["index": String(index)]
                )
            }
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        case "rename_marker":
            // RB-1.b — same fail-closed treatment for index, plus reject empty
            // `name` (a blank rename overwrote the marker label silently).
            guard let index = intParamOrNil(params, "index"), index >= 0 else {
                return toolInvalidParamsResult(
                    "rename_marker requires explicit 'index' (Int ≥ 0)",
                    extras: ["operation": "nav.rename_marker"]
                )
            }
            let name = stringParam(params, "name")
            guard !name.isEmpty else {
                return toolInvalidParamsResult(
                    "rename_marker requires non-empty 'name'",
                    extras: ["operation": "nav.rename_marker"]
                )
            }
            guard name.count <= 250,
                  isOneLineMarkerName(name) else {
                return toolInvalidParamsResult(
                    "rename_marker 'name' must be one line of at most 250 characters without control characters",
                    extras: ["operation": "nav.rename_marker"]
                )
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await nameMarker(index: index, name: name, router: router, cache: cache, traceID: traceID)
            return await finalizeTrace(
                toolTextResultTreatingUnverifiedAsError(result),
                traceID: traceID
            )

        case "zoom_to_fit":
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "nav.zoom_to_fit")
            }
            return await finalizeTrace(
                toolTextResultTreatingUnverifiedAsError(result),
                traceID: traceID
            )

        case "set_zoom":
            // Accept both `level` (docs) and `direction` (common caller term) —
            // matrix tests and real callers drift across both. Silently ignoring
            // a misnamed param was the class of bug that hid 100% false-positive
            // test coverage earlier in the hardening loop.
            guard params["level"] != nil || params["direction"] != nil else {
                return toolInvalidParamsResult(
                    "set_zoom requires explicit 'level' or 'direction'"
                )
            }
            let axis: String
            if let supplied = params["axis"] {
                guard case .string(let text) = supplied, ["horizontal", "vertical"].contains(text) else {
                    return toolInvalidParamsResult("set_zoom axis must be horizontal or vertical")
                }
                axis = text
            } else {
                axis = "horizontal"
            }
            let level = stringParam(params, "level", "direction", default: "fit")
            let numericLevel: Int
            switch level {
            case "in": numericLevel = 8
            case "out": numericLevel = 2
            case "fit":
                guard axis == "horizontal" else {
                    return toolInvalidParamsResult("Vertical set_zoom supports in, out, or integer 1..10, not fit")
                }
                let traceID = await startTraceIfEnabled(command: command)
                let result = await withWriteBoundaryArmed(traceID) {
                    await router.route(operation: "nav.zoom_to_fit")
                }
                return await finalizeTrace(
                    toolTextResultTreatingUnverifiedAsError(result),
                    traceID: traceID
                )
            default:
                guard let parsed = Int(level), (1...10).contains(parsed) else {
                    return toolInvalidParamsResult(
                        "set_zoom 'level' must be one of: in, out, fit, or integer 1..10"
                    )
                }
                numericLevel = parsed
            }
            let operation = axis == "vertical" ? "nav.set_vertical_zoom_level" : "nav.set_zoom_level"
            let zoomParams = axis == "vertical"
                ? ["level": String(numericLevel), "axis": axis] : ["level": String(numericLevel)]
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: operation, params: zoomParams)
            }
            return await finalizeTrace(toolTextResultTreatingUnverifiedAsError(result), traceID: traceID)

        case "toggle_view":
            guard params["view"] != nil else {
                return toolInvalidParamsResult(
                    "toggle_view requires explicit 'view'"
                )
            }
            let view = stringParam(params, "view", default: "mixer")
            if params["visible"] != nil {
                guard view == "mixer" else {
                    return toolInvalidParamsResult("visible is supported only for the Mixer view")
                }
                guard case .value(let visible) = strictBoolParam(params, "visible") else {
                    return toolInvalidParamsResult("visible must be a JSON boolean")
                }
                let traceID = await startTraceIfEnabled(command: command)
                let result = await withWriteBoundaryArmed(traceID) {
                    await router.route(operation: "view.set_mixer_visibility", params: ["visible": String(visible)])
                }
                return await finalizeTrace(toolTextResultTreatingUnverifiedAsError(result), traceID: traceID)
            }
            let operation: String
            switch view {
            case "mixer": operation = "view.toggle_mixer"
            case "piano_roll": operation = "view.toggle_piano_roll"
            case "score": operation = "view.toggle_score_editor"
            case "step_editor": operation = "view.toggle_step_editor"
            case "library": operation = "view.toggle_library"
            case "inspector": operation = "view.toggle_inspector"
            case "automation": operation = "automation.toggle_view"
            default:
                return toolInvalidParamsResult(
                    "Unknown view: \(view). Available: mixer, piano_roll, score, step_editor, library, inspector, automation",
                    extras: ["operation": "nav.toggle_view"]
                )
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: operation)
            }
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        default:
            return Self.unhandledCommandResult(command, label: "navigate")
        }
    }

    private static func finalizeCreateMarkerResult(
        requestedName: String?,
        router: ChannelRouter,
        cache: StateCache,
        traceID: TraceID?
    ) async -> CallTool.Result {
        // audit P1 #8: snapshot the marker list BEFORE the mutating route so the
        // count-delta verify reflects the +1 this create adds. Pre-fix both the
        // "before" and "after" reads ran AFTER nav.create_marker, so their
        // counts were equal on success → every verified-by-readback create fell
        // to the State-B readback-mismatch path. Still fail-closed: a nil/short
        // readback below returns State B.
        let openResult = await withWriteBoundaryArmed(traceID) {
            await router.route(operation: "nav.open_marker_list")
        }
        guard openResult.isSuccess else {
            return toolTextResult(openResult)
        }
        // A list this request opened is this request's to close, whatever the outcome below.
        let openedByThisRequest = honestContractExtras(from: openResult.message)["already_open"] as? Bool == false
        let result = await createMarkerAfterOpen(
            requestedName: requestedName, router: router, cache: cache, traceID: traceID)
        guard openedByThisRequest else { return result }
        return addingExtras(await releaseMarkerList(router: router, traceID: traceID), to: result)
    }

    /// The markers as Logic lists them now, and what this request did to the Marker List to read
    /// them. Logic 12.2 and later publish markers only through that list, so a closed one is
    /// opened for the read and closed again.
    private static func acquireMarkers(
        router: ChannelRouter,
        cache: StateCache,
        traceID: TraceID?
    ) async -> (markers: [MarkerState]?, listExtras: [String: Any]) {
        if let markers = await liveMarkers(router: router, cache: cache).markers { return (markers, [:]) }
        let openResult = await withWriteBoundaryArmed(traceID) {
            await router.route(operation: "nav.open_marker_list")
        }
        guard openResult.isSuccess else { return (nil, ["marker_list_open_response": openResult.message]) }
        let openedByThisRequest = honestContractExtras(from: openResult.message)["already_open"] as? Bool == false
        let read = await liveMarkers(router: router, cache: cache)
        var extras: [String: Any] = read.failure.map { ["marker_read_response": $0] } ?? [:]
        guard openedByThisRequest else { return (read.markers, extras) }
        extras.merge(await releaseMarkerList(router: router, traceID: traceID)) { _, released in released }
        return (read.markers, extras)
    }

    /// Closes the Marker List this request opened and reports how that went.
    private static func releaseMarkerList(router: ChannelRouter, traceID: TraceID?) async -> [String: Any] {
        let release = await withWriteBoundaryArmed(traceID) {
            await router.route(operation: "nav.release_marker_list")
        }
        let released = honestContractExtras(from: release.message)
        var closing: [String: Any] = [:]
        for key in ["marker_list_closed", "ui_restored", "ui_restore_reason"] {
            if let value = released[key] { closing[key] = value }
        }
        if !release.isSuccess { closing["marker_list_closed"] = false; closing["ui_restored"] = false }
        return closing
    }

    private static func addingExtras(_ extras: [String: Any], to result: CallTool.Result) -> CallTool.Result {
        guard !extras.isEmpty else { return result }
        let text = result.content.compactMap { item -> String? in
            if case .text(let value, _, _) = item { return value }
            return nil
        }.first ?? ""
        return toolTextResult(HonestContract.addExtras(extras, into: text), isError: result.isError ?? false)
    }

    private static func createMarkerAfterOpen(
        requestedName: String?,
        router: ChannelRouter,
        cache: StateCache,
        traceID: TraceID?
    ) async -> CallTool.Result {
        let beforeMarkers = await liveMarkers(router: router, cache: cache).markers
        if let beforeMarkers, let (existing, onItsBar) = markerWhereANewOneWouldGo(
            beforeMarkers, transport: await TransportDispatcher.liveTransportState(router: router, cache: cache)
        ) {
            return toolStateCResult(
                .markerAlreadyExists,
                hint: onItsBar
                    ? "The bar the playhead is on already has a marker, '\(existing.name)' at \(existing.position). "
                        + "Nothing was created or changed. Put the playhead on another bar, or rename that marker."
                    : "The playhead is between two bars and one of them has a marker, '\(existing.name)' at "
                        + "\(existing.position). Create Marker rounds to the nearest bar, so it might make none or a "
                        + "second one there. Nothing was created or changed. Put the playhead on the first beat of "
                        + "the bar the new marker belongs on.",
                extras: [
                    "operation": "nav.create_marker", "write_attempted": false, "marker_may_exist": false,
                    "existing_marker_index": existing.id, "existing_marker_name": existing.name,
                    "existing_marker_position": existing.position,
                ]
            )
        }
        let routeResult = await router.route(
            operation: "nav.create_marker", params: requestedName == nil ? [:] : ["to_be_named": "true"])
        guard routeResult.isSuccess else {
            return toolTextResult(routeResult)
        }
        guard channelResultIsUnverified(routeResult) else {
            return toolTextResult(routeResult)
        }
        guard let beforeMarkers else {
            return toolTextResult(
                HonestContract.addExtras(
                    ["verification_source": "logic://markers"],
                    into: routeResult.message
                ),
                isError: true
            )
        }
        var afterRead = await liveMarkers(router: router, cache: cache)
        // The new marker is the one at the position that was not there before.
        var naming: ChannelResult?
        if let requestedName, let created = afterRead.markers.flatMap({ insertedMarker(in: $0, since: beforeMarkers) }) {
            naming = await nameMarker(
                index: created.id, name: requestedName, router: router, cache: cache, traceID: traceID)
            afterRead = await liveMarkers(router: router, cache: cache)
        }
        guard let afterMarkers = afterRead.markers else {
            return toolTextResult(
                HonestContract.addExtras(
                    ["verification_source": "logic://markers",
                     "marker_read_response": afterRead.failure as Any? ?? NSNull()],
                    into: routeResult.message
                ),
                isError: true
            )
        }

        var extras = honestContractExtras(from: routeResult.message)
        extras["verification_source"] = "logic://markers"
        extras["marker_count_before"] = beforeMarkers.count
        extras["marker_count_after"] = afterMarkers.count
        // Both lists were read here, so whether a marker was made is known now, whatever the channel
        // could tell.
        extras["marker_may_exist"] = afterMarkers.count > beforeMarkers.count
        extras["hint"] = nil
        extras["safe_to_retry"] = nil
        if let requestedName {
            extras["requested_name"] = requestedName
        }

        if let naming {
            let step = honestContractExtras(from: naming.message)
            extras["name_applied"] = channelResultIsVerified(naming)
            extras["name_write_attempted"] = step["write_attempted"] ?? NSNull()
            for key in ["name_write_failure_stage", "marker_text_catch_restored", "marker_text_window_closed", "playhead_moved", "playhead_restored", "playhead_restored_to",
                        "playhead_position"] {
                if let value = step[key] { extras[key] = value }
            }
            if !channelResultIsVerified(naming) { extras["name_error"] = step["hint"] ?? naming.message }
        }

        let createdMarker = insertedMarker(in: afterMarkers, since: beforeMarkers)
        if let createdMarker {
            extras["observed_marker_id"] = createdMarker.id
            extras["observed_marker_name"] = createdMarker.name
            extras["observed_marker_position"] = createdMarker.position
            extras["observed_marker_position_source"] = createdMarker.positionSource.rawValue
        }

        guard afterMarkers.count > beforeMarkers.count, let createdMarker else {
            return toolTextResult(
                HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras),
                isError: true
            )
        }

        let changed = AccessibilityChannel.markerChanges(
            from: beforeMarkers, to: afterMarkers.filter { $0.id != createdMarker.id })
        if !changed.isEmpty {
            extras["changed_markers"] = changed
            extras["safe_to_retry"] = false
            extras["hint"] = "Other markers changed as well; changed_markers holds what they were called before."
        }
        if !changed.isEmpty || extras["playhead_restored"] as? Bool == false
            || requestedName.map({ $0 != createdMarker.name }) == true {
            return toolTextResult(
                HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras),
                isError: true
            )
        }

        // Logic's Create Marker clears the region selection and the channel writes it back. A
        // selection that did not read back as it was is a side effect this request left behind,
        // so the create is not reported as a clean success.
        if extras["region_selection"] as? String
            == AccessibilityChannel.RegionSelectionRestoreOutcome.notRestored.rawValue {
            return toolTextResult(
                HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras),
                isError: true
            )
        }

        return toolTextResult(HonestContract.encodeStateA(extras: extras))
    }

    private static func liveMarkers(
        router: ChannelRouter,
        cache: StateCache
    ) async -> (markers: [MarkerState]?, failure: String?) {
        let readback = await router.route(operation: "nav.get_markers")
        guard readback.isSuccess,
              let markers = decodeJSONValue([MarkerState].self, from: readback.message) else {
            return (nil, readback.message)
        }
        await cache.updateMarkers(markers)
        return (markers, nil)
    }

    /// The marker `after` has and `before` had not, by position: automatic names are renumbered by
    /// every insertion. Of two at one position the one that leaves the others unchanged is taken.
    private static func insertedMarker(in after: [MarkerState], since before: [MarkerState]) -> MarkerState? {
        guard after.count == before.count + 1 else { return nil }
        let candidates = after.filter { candidate in
            after.filter { $0.id != candidate.id }.map(\.position) == before.map(\.position)
        }
        return candidates.first { candidate in
            AccessibilityChannel.markerChanges(from: before, to: after.filter { $0.id != candidate.id }).isEmpty
        } ?? candidates.first
    }

    /// Logic takes the first line of a marker's text as its name and the rest as notes.
    private static func isOneLineMarkerName(_ name: String) -> Bool {
        name.rangeOfCharacter(from: .controlCharacters) == nil && !name.contains(where: \.isNewline)
    }

    /// The marker already on a bar Create Marker might use, and whether the playhead is on that bar's
    /// first beat, which leaves no doubt about the bar.
    ///
    /// Measured on Logic 13.0 in 4/4: the new marker goes to the bar NEAREST to the playhead. On an
    /// existing marker nothing is created; a quarter note or more away from it, a second marker is
    /// made at the same position. Where the middle of the bar lies depends on the time signature,
    /// which is not read here, so past the first beat a marker on either bar counts. During playback
    /// the playhead has moved on by the time of the press, so nothing is concluded.
    private static func markerWhereANewOneWouldGo(
        _ markers: [MarkerState], transport: TransportState?
    ) -> (marker: MarkerState, onItsBar: Bool)? {
        guard let transport, !transport.isPlaying, !transport.isRecording,
              let shown = transport.positionReadback?.value.split(separator: ".").compactMap({ Int($0) }),
              shown.count >= 2 else { return nil }
        let onABar = shown[1] == 1
        let bars = onABar ? [shown[0]] : [shown[0], shown[0] + 1]
        return markers.first { marker in
            marker.positionSource == .parser && bars.contains { marker.position == "\($0).1.1.1" }
        }.map { ($0, onABar) }
    }

    /// Renames marker `index`. Logic opens its marker text on the marker under the playhead, so when
    /// the channel answers that the playhead is not inside this one, and wrote nothing, the playhead
    /// is moved there for the write and put back afterwards, whether or not the write worked.
    /// During playback or recording it is left alone and the refusal stands.
    private static func nameMarker(
        index: Int, name: String, router: ChannelRouter, cache: StateCache, traceID: TraceID?
    ) async -> ChannelResult {
        func route(_ operation: String, _ params: [String: String]) async -> ChannelResult {
            await withWriteBoundaryArmed(traceID) { await router.route(operation: operation, params: params) }
        }
        /// Moves the playhead and reads where it is, for at most half a second.
        func movePlayhead(to position: String, shown: (String) -> Bool) async -> String? {
            _ = await route("transport.goto_position", ["position": position])
            var value: String?
            for attempt in 1...10 {
                value = await TransportDispatcher.liveTransportState(router: router, cache: cache)?.positionReadback?.value
                if value.map(shown) == true { break }
                if attempt < 10 { try? await Task.sleep(nanoseconds: 50_000_000) }
            }
            return value
        }
        let rename = ["index": String(index), "name": name]
        let first = await route("nav.rename_marker", rename)
        let refusal = honestContractExtras(from: first.message)
        guard !first.isSuccess, refusal["name_write_failure_stage"] as? String == "target_unproved",
              let target = refusal["target_position"] as? String,
              let transport = await TransportDispatcher.liveTransportState(router: router, cache: cache),
              !transport.isPlaying, !transport.isRecording,
              let homeRead = transport.positionReadback else { return first }
        let home = homeRead.value

        _ = await movePlayhead(to: target) { target.hasPrefix($0) }
        let result = await route("nav.rename_marker", rename)
        // Playback that started in the meantime has its own playhead now; it is not pulled back.
        let after = await TransportDispatcher.liveTransportState(router: router, cache: cache)
        var now = after?.positionReadback?.value
        if after?.isPlaying == false, after?.isRecording == false {
            // Parts the control bar does not show are 1, as exact as the position could be read.
            let parts = home.split(separator: ".").map(String.init)
            now = await movePlayhead(to: (parts + Array(repeating: "1", count: max(0, 4 - parts.count)))
                .joined(separator: ".")) { $0 == home }
        }
        let moved: [String: Any] = [
            "playhead_moved": true, "playhead_restored": now == home, "playhead_position": now ?? NSNull(),
            // The control bar may show bar and beat only; the playhead is then at the start of that beat.
            "playhead_restored_to": now == home
                ? homeRead.observedComponents.last.map { $0.rawValue as Any } ?? NSNull() : NSNull(),
        ]
        // A playhead left elsewhere is a side effect of this request, so it is no clean success.
        if channelResultIsVerified(result), now != home {
            return .success(HonestContract.encodeStateB(
                reason: .readbackMismatch,
                extras: honestContractExtras(from: result.message).merging(moved) { _, new in new }))
        }
        guard let object = decodedJSONObject(result.message) else { return result }
        let message = HonestContract.jsonString(object.merging(moved) { _, new in new })
        return result.isSuccess ? .success(message) : .error(message)
    }

    /// goto_marker 응답에 marker provenance uncertainty 를 surface — State A/B
    /// envelope 의 top-level 에 `marker_position_uncertain`/`marker_position_source`
    /// 를 merge 한다. State C (success:false) 는 보존 — `HonestContract.addExtras`
    /// 가 정책 책임.
    static func mergeMarkerUncertainty(into rawJSON: String, source: PositionSource) -> String {
        HonestContract.addExtras([
            "marker_position_uncertain": true,
            "marker_position_source": source.rawValue,
        ], into: rawJSON)
    }
}
