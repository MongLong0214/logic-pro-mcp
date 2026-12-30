import CryptoKit
import Foundation
import MCP

/// One fail-closed observation of a relocation candidate. Tests use the explicit token; production
/// observations retain the exact AX track binding so an owned, append-only import can renew the
/// same physical target without reducing identity to an ordinal or display name.
struct RecordSequenceRelocationTrackObservation: @unchecked Sendable {
    let index: Int
    let name: String
    let type: TrackType
    let physicalBinding: AXTrackBinding.Binding?
    let testIdentity: String?
    let selectionReadback: Bool?

    init(index: Int, name: String, type: TrackType, testIdentity: String, selectionReadback: Bool? = nil) {
        self.index = index
        self.name = name
        self.type = type
        physicalBinding = nil
        self.testIdentity = testIdentity
        self.selectionReadback = selectionReadback
    }

    init(track: TrackState) {
        index = track.id
        name = track.name
        type = track.type
        physicalBinding = track.physicalBinding
        testIdentity = nil
        selectionReadback = track.selectionReadback
    }

    func hasIdentity() -> Bool {
        (physicalBinding != nil) != (testIdentity != nil)
    }

    func hasCurrentIdentityAtIssuedIndex() -> Bool {
        if testIdentity != nil { return physicalBinding == nil }
        guard testIdentity == nil, let physicalBinding else { return false }
        return physicalBinding.currentIndex() == index
    }

    func hasSamePhysicalIdentity(as other: Self) -> Bool {
        if let testIdentity, let otherIdentity = other.testIdentity {
            return testIdentity == otherIdentity
        }
        guard testIdentity == nil, other.testIdentity == nil,
              let physicalBinding, let otherBinding = other.physicalBinding else { return false }
        return physicalBinding.matches(otherBinding)
    }

    /// The import is expected to append one track, which intentionally retires the baseline
    /// population shape. This narrower comparison is only for that owned append transition; later
    /// the move boundary must use `hasSamePhysicalIdentity` and current-index renewal.
    func hasSameIssuedCarrier(as other: Self) -> Bool {
        if let testIdentity, let otherIdentity = other.testIdentity {
            return testIdentity == otherIdentity
        }
        guard testIdentity == nil, other.testIdentity == nil,
              let physicalBinding, let otherBinding = other.physicalBinding else { return false }
        let sameExposure: Bool
        switch (physicalBinding.exposure, otherBinding.exposure) {
        case (nil, nil): sameExposure = true
        case (let first?, let second?): sameExposure = first === second
        default: sameExposure = false
        }
        return CFEqual(physicalBinding.window, otherBinding.window)
            && CFEqual(physicalBinding.header, otherBinding.header)
            && physicalBinding.document.utf8.elementsEqual(otherBinding.document.utf8)
            && sameExposure
    }
}

/// record_sequence SMF-import implementation, extracted from
/// TrackDispatcher.swift (pure move). handleRecordSequenceSMF generates a
/// Standard MIDI File from the notes spec, imports it via AX menu, and
/// verifies the imported region by AX readback. Helpers stay private to
/// this file; the nested RecordSequenceRegionReadback enum remains in the
/// core TrackDispatcher type.
extension TrackDispatcher {

    // MARK: - record_sequence SMF-import implementation

    /// Generate a Standard MIDI File from the notes spec, write to a private temp dir,
    /// then import into the current project via AX menu navigation. Logic always
    /// creates a NEW MIDI track for the imported content (verified OQ-3).
    static func handleRecordSequenceSMF(
        params: [String: MCP.Value],
        router: ChannelRouter,
        cache: StateCache,
        traceID: TraceID? = nil,
        trackHeaderCount: @escaping @Sendable () -> Int = {
            AXHelpers.deadlineSearch { AXLogicProElements.allTrackHeaders().count }
        },
        trackNameAt: @escaping @Sendable (Int) -> String? = { AXLogicProElements.trackName(at: $0) },
        relocationTrackInventory: @escaping @Sendable () -> [RecordSequenceRelocationTrackObservation]? = {
            AccessibilityChannel.defaultGetTrackStates()?.map(RecordSequenceRelocationTrackObservation.init(track:))
        },
        targetStripReading: @escaping @Sendable (String) -> AXLogicProElements.StripReading = {
            AXLogicProElements.inspectorStripReading(expectedName: $0)
        },
        readRegions: @escaping @Sendable () -> RecordSequenceRegionReadback = {
            switch AccessibilityChannel.defaultMIDIImportRegionInfos(runtime: .production) {
            case .success(let regions, let complete): return .success(regions, complete: complete)
            case .failure(let error): return .failure(error)
            }
        },
        settleReadback: @escaping @Sendable () async -> Void = { try? await Task.sleep(nanoseconds: 150_000_000) },
        selectFullPositionDisplay: @escaping @Sendable () -> ControlBarDisplayMode.Switch = {
            ControlBarDisplayMode.selectBeats()
        },
        restorePositionDisplay: @escaping @Sendable (ControlBarDisplayMode.Lease) -> ControlBarDisplayMode.Restore = {
            ControlBarDisplayMode.restore($0)
        }
    ) async -> CallTool.Result {
        // T5 — record_sequence does not support `port` (no keycmd alternative
        // for SMF-import + AX menu navigation). Reject up-front rather than
        // silently dropping the argument, so a caller who mistakenly thinks
        // `port:"keycmd"` would route this op gets an actionable hint instead
        // of a misleading success at the wrong transport.
        if params["port"] != nil {
            return toolInvalidParamsResult(
                "port parameter not supported for record_sequence"
            )
        }
        let bar: Int
        if params["bar"] != nil {
            guard let parsed = intParamOrNil(params, "bar"),
                  (1...TransportDispatcher.maxGotoBar).contains(parsed) else {
                return toolInvalidParamsResult(
                    "record_sequence 'bar' must be an integer in 1..\(TransportDispatcher.maxGotoBar)"
                )
            }
            bar = parsed
        } else {
            bar = 1
        }
        let notes: String
        if let rawNotes = params["notes"] {
            guard let parsed = rawNotes.stringValue, !parsed.isEmpty else {
                return toolInvalidParamsResult(
                    "record_sequence requires 'notes' as a non-empty string"
                )
            }
            notes = parsed
        } else {
            return toolInvalidParamsResult(
                "record_sequence requires 'notes' (semicolon-separated 'pitch,offsetMs,durMs[,vel[,ch]]')"
            )
        }
        let requestedTempo: Double?
        if params["tempo"] != nil {
            guard let parsed = doubleParamOrNil(params, "tempo"), TransportDispatcher.supportedTempoRange.contains(parsed) else {
                return toolInvalidParamsResult(
                    "record_sequence 'tempo' must be numeric in 5..990"
                )
            }
            requestedTempo = parsed
        } else {
            requestedTempo = nil
        }
        // Opt-in GM Device relocation: Logic 12.4 imports every SMF onto a new GM Device /
        // External MIDI lane regardless of program changes or the selected track. When the
        // caller names an existing Software Instrument track, the imported region is moved
        // onto it. The index is
        // corroborated by name, like delete/duplicate/set_instrument.
        let relocationTarget: (index: Int, expectedName: String)?
        if params["target_track"] != nil || params["target_expected_name"] != nil {
            guard let index = intParamOrNil(params, "target_track"), index >= 0 else {
                return toolInvalidParamsResult(
                    "record_sequence 'target_track' must be a non-negative integer track index"
                )
            }
            guard let expectedName = params["target_expected_name"]?.stringValue,
                  !expectedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return toolInvalidParamsResult(
                    "record_sequence 'target_track' requires 'target_expected_name' (the track name you expect at that index)"
                )
            }
            relocationTarget = (index, expectedName)
        } else {
            relocationTarget = nil
        }

        guard await cache.getHasDocument() else {
            return toolTextResult("record_sequence: No project open", isError: true)
        }

        let project = await cache.getProject()
        let cacheTempo = project.tempo.flatMap { $0 > 0 ? $0 : nil } ?? 120.0
        let tempo = requestedTempo ?? cacheTempo
        // T3 — strict whole-parse-fail. The previous silent-skip parser left
        // callers unable to distinguish "user typed garbage" from "all
        // segments happened to be invalid", so the error wording was vague
        // ("could not parse any valid notes"). The new Result API surfaces
        // the specific failure (channel out of range, malformed segment,
        // etc.) so the LLM agent can self-correct on the next call.
        let events: [SMFWriter.NoteEvent]
        switch parseNotesToSMFEvents(notes: notes, tempo: tempo) {
        case .success(let parsed):
            events = parsed
        case .failure(let error):
            return toolTextResult(
                "record_sequence: invalid 'notes' — \(error.message)",
                isError: true
            )
        }
        guard !events.isEmpty else {
            return toolTextResult(
                "record_sequence: 'notes' parsed to zero events (input: '\(notes)')",
                isError: true
            )
        }
        // v3.1.2 P1-4 — enforce the 1024-note SMF-import upper bound that
        // `NoteSequenceParser`'s docstring already advertises. Without this
        // guard, a malformed (or adversarial) caller could hand SMFWriter an
        // arbitrarily large event list, which would produce an oversize
        // .mid file and slow Logic's MIDI File Import dialog enough to
        // appear hung. The 1024 limit matches the documented upper bound and
        // leaves a comfortable margin under SMFWriter's tick-encoding bounds.
        guard events.count <= 1024 else {
            return toolTextResult(
                "record_sequence: too many notes (\(events.count) > 1024 max for SMF import)",
                isError: true
            )
        }

        // A relocation refusal must precede every Logic write, including the bar-1 seek. Capture a
        // complete physical population now; an index/name pair alone cannot distinguish an Audio,
        // Aux, External MIDI, duplicate, reordered, or replaced target.
        let relocationBaseline: [RecordSequenceRelocationTrackObservation]?
        if let relocationTarget {
            var refusal: [String: Any] = [
                "success": false,
                "verified": false,
                "write_attempted": false,
                "failure_stage": "relocation_preflight",
                "target_track": relocationTarget.index,
                "target_expected_name": relocationTarget.expectedName,
            ]
            guard let inventory = relocationTrackInventory(),
                  relocationInventoryIsExact(inventory) else {
                refusal["error"] = "target_inventory_unreadable"
                refusal["hint"] = "record_sequence could not acquire one complete physical Arrange-track inventory before any write."
                return jsonToolTextResult(refusal, isError: true)
            }
            refusal["track_count_before"] = inventory.count
            guard inventory.indices.contains(relocationTarget.index),
                  inventory[relocationTarget.index].index == relocationTarget.index else {
                refusal["error"] = "target_track_not_found"
                return jsonToolTextResult(refusal, isError: true)
            }
            let target = inventory[relocationTarget.index]
            refusal["observed_target_name"] = target.name
            refusal["observed_target_type"] = target.type.rawValue
            guard target.name.utf8.elementsEqual(relocationTarget.expectedName.utf8) else {
                refusal["error"] = "target_name_mismatch"
                return jsonToolTextResult(refusal, isError: true)
            }
            guard inventory.filter({ $0.name.utf8.elementsEqual(relocationTarget.expectedName.utf8) }).count == 1 else {
                refusal["error"] = "target_name_ambiguous"
                refusal["hint"] = "target_expected_name must identify exactly one Arrange track before any write."
                return jsonToolTextResult(refusal, isError: true)
            }
            // The track header cannot tell an audio track from a software instrument and answers
            // `unknown` for both (#766), so `unknown` is not evidence against the target. The
            // inspector channel strip, when it carries this exact name, is the same evidence
            // create_instrument verifies with. The inspector shows the selected track only, so a target
            // that is not selected is selected first; nothing else is written before this is decided.
            var isInstrument = false
            if target.type != .unknown || target.selectionReadback != false {
                isInstrument = targetIsSoftwareInstrument(target, stripReading: targetStripReading)
            } else {
                let selected = await withWriteBoundaryArmed(traceID, deadlineStage: "relocation_preflight_select") {
                    await router.route(operation: "track.select", params: ["index": String(target.index)])
                }
                refusal.merge(["write_attempted": true, "selection_write_attempted": true, "target_mutation_attempted": false]) { _, new in new }
                guard channelResultIsVerified(selected) else {
                    refusal["error"] = "select_failed"
                    refusal["hint"] = "The target could not be made the only selected track, so its type could not be read: \(selected.message)"
                    return jsonToolTextResult(refusal, isError: true)
                }
                isInstrument = targetIsSoftwareInstrument(target, stripReading: targetStripReading)
            }
            guard isInstrument else {
                refusal["error"] = "target_not_software_instrument"
                refusal["hint"] = "target_track must be positively observed as a Software Instrument track."
                return jsonToolTextResult(refusal, isError: true)
            }
            relocationBaseline = inventory
        } else {
            relocationBaseline = nil
        }

        let tempFile: SMFWriter.TemporaryMIDIFile
        do {
            tempFile = try SMFWriter.temporaryMIDIFile()
        } catch {
            return toolTextResult("record_sequence: temporary SMF path failed: \(error)", isError: true)
        }
        let path = tempFile.fileURL.path
        defer {
            SMFWriter.cleanupTemporaryMIDIFile(tempFile)
        }

        // Logic's MIDI File import strips leading empty delta before the first
        // channel event (region gets placed at bar 1 regardless of SMF offset).
        // SMFWriter counters this by emitting a padding CC#110 @ tick 0 when
        // bar > 1, so the first note lands at the requested bar inside a
        // region that spans bar 1 → bar+length. The region is cosmetically
        // longer than the notes, but note timing is exact with zero drift.
        let intent: RecordedMIDIIntent?
        do {
            let data = try SMFWriter.generate(
                events: events,
                bar: bar,
                tempo: tempo,
                timeSignature: (4, 4)
            )
            intent = RecordedMIDIIntent(events: events, bar: bar, data: data, project: await cache.currentProjectIdentity())
            try data.write(to: tempFile.fileURL, options: .atomic)
        } catch {
            return toolTextResult("record_sequence: SMF generation failed: \(error)", isError: true)
        }

        // Logic Pro's MIDI File Import anchors the imported region to the
        // CURRENT playhead position. SMF Strategy D encodes the bar offset
        // inside the file (relative to tick 0), so the playhead must be at
        // bar 1 before import — otherwise notes land at playhead + offset,
        // not at the requested bar. A silent failure here would produce a
        // success response with content at the wrong position, so the goto
        // is a hard precondition: hasDocument is already true (guarded
        // above), so the goto-dialog is enabled on any non-empty project,
        // and on an empty project the playhead is already at bar 1 and the
        // slider fallback succeeds trivially.
        // Use the public seek's fresh pre/readback contract, not a raw channel acknowledgement.
        // Ordinary dialog OK is State B until its observed transition verifies; an indeterminate
        // global-input target must stay unverified even if the playhead happens to match.
        var preparationWriteAttempted = false
        var beforePosition = await TransportDispatcher.liveTransportState(router: router, cache: cache)
        // #1420 — the seek can only reach State A when the control bar shows all four position
        // components, and Logic's default display mode ("Beats & Project") shows bar and beat. A
        // bar-and-beat reading cannot see a sub-beat offset, and the region check after the import
        // compares bars only, so it is no substitute: switch to Beats for the seek, read the
        // position again in that mode, and put the original mode back once the seek is verified or
        // refused. The display mode moves no position, so restoring it keeps the verified anchor;
        // the import waits until the restore is confirmed.
        var displayModeFields: [String: Any] = [:]
        var displayModeLease: ControlBarDisplayMode.Lease?
        var displayModeSwitchFailure: String?
        if let observed = beforePosition?.positionReadback?.observedComponents,
           !observed.isEmpty, observed.count < TransportPositionComponent.allCases.count {
            // Selecting a menu item is this operation's first write, and it bypasses ChannelRouter.
            guard await recordWriteBoundary(
                traceID,
                deadlineStage: "position_display_switch"
            ) else {
                return recordSequenceDeadlineBoundaryRefusal("position_display_switch")
            }
            preparationWriteAttempted = true
            switch selectFullPositionDisplay() {
            case .switched(let lease):
                displayModeLease = lease
                displayModeFields["display_mode_switched_from"] = lease.original
                // The Playhead Position group gains its division and tick sliders after the popup
                // reads Beats (see `ControlBarDisplayMode.positionComponentsTimeout`), so reread
                // until all four are exposed; past the deadline, one fresh reading decides.
                let deadline = Date().addingTimeInterval(ControlBarDisplayMode.positionComponentsTimeout)
                repeat {
                    beforePosition = await TransportDispatcher.liveTransportState(router: router, cache: cache)
                    if beforePosition?.positionReadback?.observedComponents.count
                        == TransportPositionComponent.allCases.count { break }
                    let remaining = deadline.timeIntervalSinceNow
                    if remaining <= 0 {
                        beforePosition = await TransportDispatcher.liveTransportState(router: router, cache: cache)
                        break
                    }
                    try? await Task.sleep(nanoseconds: UInt64(
                        min(ControlBarDisplayMode.positionComponentsPollInterval, remaining) * 1_000_000_000))
                } while true
            case .unavailable(let reason):
                displayModeFields["display_mode_switch_unavailable"] = reason
            case .unsettled(let lease, let reason):
                displayModeSwitchFailure = reason
                displayModeFields["display_mode_switch_unsettled"] = reason
                if let lease {
                    displayModeFields["display_mode_switched_from"] = lease.original
                    guard OperationTraceContext.claimDeadlineEffect("position_display_restore") else {
                        return recordSequenceDeadlineBoundaryRefusal("position_display_restore")
                    }
                    switch restorePositionDisplay(lease) {
                    case .restored:
                        displayModeFields["display_mode_restored"] = true
                    case .refused(let restoreReason):
                        displayModeFields["display_mode_restored"] = false
                        displayModeFields["display_mode_restore_refused"] = restoreReason
                    }
                }
            }
        }
        if let displayModeSwitchFailure {
            var failure: [String: Any] = [
                "success": false,
                "verified": false,
                "error": "display_mode_switch_unsettled",
                "failure_stage": "display_mode_switch",
                "bar": bar,
                "note_count": events.count,
                "method": "smf_import",
                "hint": "record_sequence stopped before moving the playhead because the control-bar display-mode action did not settle: \(displayModeSwitchFailure)",
            ]
            failure.merge(displayModeFields) { current, _ in current }
            return jsonToolTextResult(failure, isError: true)
        }
        let gotoResult: CallTool.Result
        if let unchanged = TransportDispatcher.gotoPositionUnchangedResult(
            requestedPosition: "1.1.1.1", beforeTransport: beforePosition
        ) {
            gotoResult = unchanged
        } else {
            preparationWriteAttempted = true
            let routedGoto = await withWriteBoundaryArmed(
                traceID,
                deadlineStage: "playhead_preparation"
            ) {
                await router.route(operation: "transport.goto_position", params: ["bar": "1"])
            }
            gotoResult = await TransportDispatcher.finalizeGotoPositionResult(
                routedGoto, requestedPosition: "1.1.1.1", beforeTransport: beforePosition,
                router: router, cache: cache, requireAllComponents: true
            )
        }
        if let lease = displayModeLease {
            guard OperationTraceContext.claimDeadlineEffect("position_display_restore") else {
                return recordSequenceDeadlineBoundaryRefusal("position_display_restore")
            }
            switch restorePositionDisplay(lease) {
            case .restored:
                displayModeFields["display_mode_restored"] = true
            case .refused(let reason):
                displayModeFields["display_mode_restored"] = false
                displayModeFields["display_mode_restore_refused"] = reason
            }
        }
        guard !(gotoResult.isError ?? false) else {
            var positionDetail: String
            if case .text(let text, _, _) = gotoResult.content.first {
                positionDetail = text
                if !displayModeFields.isEmpty, var detail = importMessageJSON(text) {
                    detail.merge(displayModeFields) { current, _ in current }
                    if JSONSerialization.isValidJSONObject(detail),
                       let data = try? JSONSerialization.data(withJSONObject: detail, options: [.sortedKeys]),
                       let merged = String(data: data, encoding: .utf8) {
                        positionDetail = merged
                    }
                }
            } else {
                positionDetail = "position verification unavailable"
            }
            return toolTextResult(
                "record_sequence failed to reset playhead to bar 1 (required for accurate import): \(positionDetail)",
                isError: true
            )
        }

        if displayModeFields["display_mode_restored"] as? Bool == false {
            var failure: [String: Any] = [
                "success": false,
                "verified": false,
                "error": "display_mode_restore_unverified",
                "failure_stage": "display_mode_restore",
                "bar": bar,
                "note_count": events.count,
                "method": "smf_import",
                "hint": "record_sequence verified the playhead at 1.1.1.1 in the Beats display mode but could not confirm restoring the control bar's original display mode, so it did not import.",
            ]
            failure.merge(displayModeFields) { current, _ in current }
            return jsonToolTextResult(failure, isError: true)
        }

        // The seek/display preparation can yield to Logic and other clients. Revalidate the exact
        // pre-import population before creating the otherwise unavoidable GM lane.
        if let relocationTarget, let relocationBaseline {
            guard let renewed = relocationTrackInventory(),
                  relocationInventoriesMatch(relocationBaseline, renewed) else {
                return jsonToolTextResult([
                    "success": false,
                    "verified": false,
                    "write_attempted": preparationWriteAttempted,
                    "error": "target_changed",
                    "failure_stage": "relocation_preimport",
                    "target_track": relocationTarget.index,
                    "target_expected_name": relocationTarget.expectedName,
                    "hint": "The exact target population changed after playhead preparation, so record_sequence did not import.",
                ], isError: true)
            }
        }

        let preImportRegions: [RegionInfo]?
        switch readRegions() {
        case .success(let regions, _):
            preImportRegions = regions
        case .failure:
            preImportRegions = nil
        }
        // The take starts at bar 1, whatever `bar` is, and Logic deletes or cuts what lies under a moved region.
        // The move independently checks the full population before writing.
        if let relocationTarget, let occupied = preImportRegions?.first(where: {
            $0.trackIndex == relocationTarget.index && $0.startBar <= recordSequenceExpectedEndBar(for: events, requestedBar: bar)
        }) {
            return jsonToolTextResult([
                "success": false, "verified": false, "write_attempted": preparationWriteAttempted,
                "error": "target_bars_occupied", "failure_stage": "relocation_preimport",
                "target_track": relocationTarget.index, "target_expected_name": relocationTarget.expectedName,
                "occupied_by": occupied.name, "occupied_start_bar": occupied.startBar,
                "hint": "The take covers bar 1 to its last note, and the target track already has a region there, which Logic would delete or cut. Nothing was imported. So a second take on the same track is refused as well, whatever its 'bar' is: use a track that is empty up to the end of the take.",
            ], isError: true)
        }

        // v3.1.2 (P0-2) — verify track creation against LIVE AX, not the
        // 3-second StatePoller cache. The previous cache-poll loop (2s
        // window, 100ms granularity) was strictly shorter than the poller
        // interval (3s, see ServerConfig.statePollingIntervalNs), so on a
        // healthy import the track count delta would not propagate to
        // `cache.getTracks()` until *after* the verification deadline,
        // false-failing every successful run on first call. Live-witnessed
        // 3× in production sessions.
        //
        // The downstream import handler (AccessibilityChannel
        // `defaultImportMIDIFile`) already validates the count delta against
        // live AX before returning success, so an `importResult.isSuccess`
        // proves a new track was created. We still re-read live track headers
        // here to discover the new track index and then verify the imported
        // region on that specific track.
        let tracksBefore = relocationBaseline?.count ?? trackHeaderCount()
        let importResult = await router.route(
            operation: "midi.import_file",
            params: ["path": path]
        )
        guard importResult.isSuccess else {
            // #140 — surface the import handler's dialog-seen flags at the top
            // level (not only buried in `detail`) so callers can distinguish an
            // occluded session (no file-open sheet ever appeared) from a real
            // import miss. The flags originate in
            // `AccessibilityChannel.defaultImportMIDIFile`.
            var failure: [String: Any] = [
                "success": false,
                "verified": false,
                "error": "import_failure",
                "failure_stage": "midi.import_file",
                "bar": bar,
                "note_count": events.count,
                "method": "smf_import",
                "detail": importResult.message,
                "hint": "record_sequence failed at midi.import_file: \(importResult.message)",
            ]
            if let inner = importMessageJSON(importResult.message) {
                for key in [
                    "file_open_dialog_seen", "tempo_dialog_seen", "missing_element", "osascript_stderr",
                    "permission", "safe_to_retry",
                    "automatic_permission_attempts_exhausted", "terminal", "terminal_scope",
                    "human_intervention_required", "human_intervention_requests",
                    "human_dependent_transitions",
                ] {
                    if let value = inner[key] { failure[key] = value }
                }
                if let innerWriteAttempted = inner["write_attempted"] as? Bool {
                    failure["write_attempted"] = preparationWriteAttempted || innerWriteAttempted
                } else if preparationWriteAttempted {
                    failure["write_attempted"] = true
                }
                if let innerError = inner["error"] as? String {
                    failure["import_error"] = innerError
                    if innerError == HonestContract.FailureError.systemEventsAutomationDenied.rawValue {
                        failure["error"] = innerError
                        if let hint = inner["hint"] as? String {
                            failure["hint"] = hint
                        }
                    }
                }
            }
            failure.merge(displayModeFields) { current, _ in current }
            return jsonToolTextResult(failure, isError: true)
        }

        if let inner = importMessageJSON(importResult.message),
           (inner["verified"] as? Bool) == false {
            let reason = (inner["reason"] as? String) ?? "import_unverified"
            let audibilityDowngrade = reason == HonestContract.UncertainReason.importedAsGMDevice.rawValue
            if audibilityDowngrade, let relocationTarget, let relocationBaseline {
                return await relocateImport(
                    intent: intent,
                    importDetail: inner,
                    target: relocationTarget,
                    baseline: relocationBaseline,
                    tracksBefore: tracksBefore,
                    requestedBar: bar,
                    events: events,
                    router: router,
                    cache: cache,
                    traceID: traceID,
                    relocationTrackInventory: relocationTrackInventory,
                    targetStripReading: targetStripReading,
                    readRegions: readRegions,
                    settleReadback: settleReadback
                )
            }
            var failure: [String: Any] = [
                "success": false,
                "verified": false,
                "error": audibilityDowngrade ? "audibility_unverified" : "import_unverified",
                "failure_stage": "midi.import_file",
                "import_reason": reason,
                "bar": bar,
                "note_count": events.count,
                "method": "smf_import",
                "detail": importResult.message,
                "hint": audibilityDowngrade
                    ? "record_sequence imported GM Device / external-MIDI lane(s); region readback cannot prove audible routing, so the take is blocked before a silent Logic Bounce can be claimed."
                    : "record_sequence import returned an unverified State B result; refusing to promote it to a verified take.",
            ]
            for key in [
                "audible",
                "gm_device_lanes",
                "imported_lanes",
                "track_count_before",
                "track_count_after",
                "observed_delta",
                "file_open_dialog_seen",
                "tempo_dialog_seen",
            ] {
                if let value = inner[key] { failure[key] = value }
            }
            failure.merge(displayModeFields) { current, _ in current }
            return jsonToolTextResult(failure, isError: true)
        }

        // The import can also land on a new Software Instrument track (measured on Logic 13.0). A caller who
        // named a target gets the take there, not a success on another track.
        if let relocationTarget, let relocationBaseline {
            return await relocateImport(
                intent: intent,
                importDetail: importMessageJSON(importResult.message) ?? [:],
                target: relocationTarget,
                baseline: relocationBaseline,
                tracksBefore: tracksBefore,
                requestedBar: bar,
                events: events,
                router: router,
                cache: cache,
                traceID: traceID,
                relocationTrackInventory: relocationTrackInventory,
                targetStripReading: targetStripReading,
                readRegions: readRegions,
                settleReadback: settleReadback
            )
        }

        // Re-read live AX to confirm the new track index. Import handler has
        // already verified the delta, so we expect tracksAfter > tracksBefore
        // immediately; the small retry loop is purely defensive against AX
        // tree settle latency on slow machines.
        let tracksAfter = await AccessibilityChannel.pollImportedTrackCount(
            before: tracksBefore, read: trackHeaderCount,
            settle: { try? await Task.sleep(nanoseconds: 100_000_000) }
        ) ?? tracksBefore
        guard tracksAfter > tracksBefore else {
            var failure: [String: Any] = [
                "success": false,
                "verified": false,
                "error": "import_failure",
                "failure_stage": "track_creation",
                "bar": bar,
                "note_count": events.count,
                "method": "smf_import",
                "track_count_before": tracksBefore,
                "track_count_after": tracksAfter,
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
                "safe_to_retry": false,
                "automatic_precondition_attempts_exhausted": true,
                "hint": "record_sequence: import handler reported success but the bounded live AX census still shows \(tracksBefore) tracks. No further write was issued; the import effect remains unverified.",
            ]
            failure.merge(displayModeFields) { current, _ in current }
            return jsonToolTextResult(failure, isError: true)
        }

        let createdTrack = tracksAfter - 1

        // v3.0.8 — instrument auto-load has been REMOVED from record_sequence.
        //
        // Prior versions (v3.0.2 – v3.0.7) auto-routed `track.set_instrument`
        // on the just-created track, defaulted `instrument_path` to
        // `"Synthesizer/Bass"`, and reported `"instrument":"loaded:..."` based
        // on `setResult.isSuccess`. Live testing on v3.0.7 + v3.0.8-draft
        // revealed two compounding bugs that made that path untrustworthy:
        //
        //   1. `LibraryAccessor.selectPath`'s AXPress on the preset leaf
        //      returns `.success` when the AX action is *delivered*, not when
        //      Logic's handler actually swaps the channel-strip instrument.
        //      `selectCategory` unconditionally returns `true` once the
        //      AXStaticText element is found, whether or not the AX write
        //      committed.
        //   2. `AXLogicProElements.selectTrackViaAX(at:)` is silently unable
        //      to change selection on a freshly-created track header on the
        //      first run-loop tick after SMF import. AXPress, AXSelected,
        //      child AXPress, and coord-click ALL get dropped; the header is
        //      visible in the AX tree and `findTrackHeader` resolves it, but
        //      selection never moves off the previously-selected track. The
        //      downstream `selectPath` then loads the preset onto whichever
        //      track was already selected — which can CORRUPT a pre-existing
        //      track's patch. Observed live: `record_sequence` with
        //      `instrument_path: "Electronic Drums/Brooklyn Borough"` on a
        //      project with a pre-existing `Deluxe Classic` (Electric Piano)
        //      track silently replaced `Deluxe Classic`'s patch with the
        //      Brooklyn Borough drum kit, while the new MIDI-imported track
        //      kept its default `Studio Grand` piano.
        //
        // v3.0.9 note — the `selectTrackViaAX` primitive itself is now fixed
        // (switched to AXSelectedChildren on the parent "Tracks header" group,
        // which is what Library preset selection already used). Callers of
        // `track.set_instrument { index: N }` now consistently target track N.
        // The record_sequence internal auto-load is STILL removed, however:
        // bundling two separate live Logic ops inside one dispatcher call
        // creates ordering dependencies that are hard to reason about, and
        // Isaac's policy on this ("decouple") stands. Callers who want a
        // specific patch after `record_sequence` should call `track.select`
        // + `track.set_instrument` explicitly on the returned track index.
        let instrumentPath = stringParam(params, "instrument_path", "instrument")
        let instrumentStatus: String
        if instrumentPath.isEmpty {
            instrumentStatus = "not-attempted"
        } else {
            instrumentStatus = "ignored:\(instrumentPath) (v3.0.8: internal auto-load removed to prevent corrupting a pre-existing track — call set_instrument explicitly; see CHANGELOG v3.0.8 for the selectTrackViaAX limitation on fresh SMF-created tracks)"
        }

        return await verifyRecordSequenceImport(
            intent: intent, cache: cache,
            createdTrack: createdTrack,
            targetTrackName: trackNameAt(createdTrack),
            requestedBar: bar,
            noteCount: events.count,
            instrumentStatus: instrumentStatus,
            events: events,
            preImportRegions: preImportRegions,
            readRegions: readRegions,
            settleReadback: settleReadback,
            displayModeFields: displayModeFields
        )
    }

    private static func recordSequenceDeadlineBoundaryRefusal(_ stage: String) -> CallTool.Result {
        jsonToolTextResult([
            "success": false,
            "verified": false,
            "error": HonestContract.FailureError.cancelled.rawValue,
            "failure_stage": stage,
            "write_attempted": false,
            "hint": "record_sequence stopped because its request deadline won before this write boundary.",
        ], isError: true)
    }

    /// Moves an import that made one new track onto a caller-named Software Instrument track.
    ///
    /// File > Import > MIDI File always makes a new track: a GM Device lane, even with a GM program change in
    /// the file and a Software Instrument track selected (measured on 12.4), or an instrument track (13.0). Edit > Move > To Focused Track takes
    /// the region off that External MIDI lane at the same bars (measured on 13.0). The lane is never deleted
    /// here; the result names it so the caller can remove it with a corroborated `tracks.delete`.
    private static func relocateImport(
        intent: RecordedMIDIIntent?,
        importDetail: [String: Any],
        target: (index: Int, expectedName: String),
        baseline: [RecordSequenceRelocationTrackObservation],
        tracksBefore: Int,
        requestedBar: Int,
        events: [SMFWriter.NoteEvent],
        router: ChannelRouter,
        cache: StateCache,
        traceID: TraceID?,
        relocationTrackInventory: @escaping @Sendable () -> [RecordSequenceRelocationTrackObservation]?,
        targetStripReading: @escaping @Sendable (String) -> AXLogicProElements.StripReading,
        readRegions: @escaping @Sendable () -> RecordSequenceRegionReadback,
        settleReadback: @escaping @Sendable () async -> Void
    ) async -> CallTool.Result {
        let expectedEndBar = recordSequenceExpectedEndBar(for: events, requestedBar: requestedBar)
        let gmLanes = (importDetail["gm_device_lanes"] as? [String]) ?? []
        guard let afterImport = relocationTrackInventory() else {
            return jsonToolTextResult([
                "success": false, "verified": false, "error": "target_inventory_unreadable",
                "failure_stage": "relocation_postimport",
                "write_attempted": true,
                "hint": "The imported take remains in Logic, but the exact post-import track population could not be read; nothing was moved.",
            ], isError: true)
        }
        let tracksAfter = afterImport.count
        let gmLane = tracksAfter - 1
        let gmLaneName = afterImport.last?.name ?? ""
        let base: [String: Any] = [
            "bar": requestedBar,
            "note_count": events.count,
            "method": "smf_import",
            "relocation": "import_moved_to_target",
            "imported_track_index": gmLane,
            "imported_track_name": gmLaneName,
            "imported_as_gm_device": !gmLanes.isEmpty,
            "target_track_index": target.index,
            "target_track_name": target.expectedName,
            "expected_start_bar": 1,
            "expected_end_bar": expectedEndBar,
            "track_count_before": tracksBefore,
            "track_count_after": tracksAfter,
            "write_attempted": true,
        ]
        func failure(_ error: String, stage: String, hint: String, extras: [String: Any] = [:]) -> CallTool.Result {
            var payload = base.merging(extras) { _, new in new }
            payload["success"] = false
            payload["verified"] = false
            payload["error"] = error
            payload["failure_stage"] = stage
            payload["terminal"] = true
            payload["terminal_scope"] = "mcp_request_only"
            payload["human_intervention_required"] = false
            payload["human_intervention_requests"] = 0
            payload["human_dependent_transitions"] = 0
            payload["safe_to_retry"] = false
            payload["automatic_precondition_attempts_exhausted"] = true
            payload["hint"] = hint + (extras["move_attempted"] == nil ? " The imported take is still on track \(gmLane) ('\(gmLaneName)')." : "")
            return jsonToolTextResult(payload, isError: true)
        }

        // Only the shape that was measured is supported: one new track, appended after the existing ones,
        // with the target still where the preflight saw it.
        guard gmLanes.count <= 1,
              tracksAfter == tracksBefore + 1,
              relocationInventoryIsOwnedAppend(baseline: baseline, current: afterImport),
              afterImport.last?.index == gmLane else {
            return failure(
                "relocation_unsupported", stage: "relocation_preflight",
                hint: "Moving the take needs exactly one new track at the end (single MIDI channel); observed \(tracksAfter - tracksBefore) new track(s).",
                extras: ["gm_device_lanes": gmLanes]
            )
        }
        guard afterImport.indices.contains(target.index),
              afterImport[target.index].name.utf8.elementsEqual(target.expectedName.utf8),
              afterImport[target.index].type == baseline[target.index].type else {
            return failure(
                "target_changed", stage: "relocation_postimport",
                hint: "The exact Software Instrument target did not survive the owned GM-lane append unchanged."
            )
        }

        guard let sourceRegion = await pollRegionReadback(
            readRegions: readRegions, settleReadback: settleReadback,
            match: { regions in
                let lane = regions.filter { $0.trackIndex == gmLane }
                if let midi = preferredRecordSequenceRegion(from: lane) { return midi }
                // An external MIDI strip may have no type signal. Require the
                // exact single region witnessed by this import on its owned append.
                guard lane.count == 1, let only = lane.first, only.kind == "unknown",
                      let imported = importDetail["imported_regions"] as? [[String: Any]], imported.count == 1,
                      imported[0]["kind"] as? String == "unknown",
                      imported[0]["track_index"] as? Int == gmLane,
                      imported[0]["name"] as? String == only.name,
                      imported[0]["start_bar"] as? Int == only.startBar,
                      imported[0]["end_bar"] as? Int == only.endBar else { return nil }
                return only
            }
        ) else {
            return failure(
                "unreadable_readback", stage: "relocation_source",
                hint: "No MIDI region could be verified on the imported track. A region of unknown kind needs matching import evidence. Nothing was moved."
            )
        }
        guard sourceRegion.startBar == 1, sourceRegion.endBar == expectedEndBar else {
            var observed = recordSequenceRegionFields(sourceRegion, prefix: "observed_")
            observed["observed_track_index"] = gmLane
            return failure("timing_mismatch", stage: "relocation_source",
                           hint: "The imported region's bars do not match the notes, so nothing was moved.", extras: observed)
        }
        let selectTarget = await withWriteBoundaryArmed(traceID, deadlineStage: "relocation_select_target") {
            await router.route(operation: "track.select", params: ["index": String(target.index)])
        }
        guard channelResultIsVerified(selectTarget) else {
            return failure("select_failed", stage: "relocation_select_target",
                           hint: "Could not verify exclusive selection of target track \(target.index): \(selectTarget.message). Nothing was moved.")
        }
        // The target is now the sole selected track, so its inspector strip is the one to read.
        guard let renewed = relocationTrackInventory(), relocationInventoriesMatch(afterImport, renewed),
              relocationInventoryConfirmsExclusiveSelection(renewed, selectedIndex: target.index),
              targetIsSoftwareInstrument(renewed[target.index], stripReading: targetStripReading) else {
            return failure(
                "target_changed", stage: "relocation_move_boundary",
                hint: "The target was not read again as the same, sole selected Software Instrument track. Nothing was moved."
            )
        }

        // Logic's own Edit > Move > To Focused Track. The channel proves region and track again right before
        // its one press and reads every region afterwards; the clipboard is not involved.
        let move = await withWriteBoundaryArmed(traceID, deadlineStage: "relocation_move") {
            await router.route(operation: "edit.move_to_focused_track", params: [
                "from_track": String(gmLane), "region": sourceRegion.name,
                "to_track": String(target.index), "to_track_name": target.expectedName,
            ])
        }
        guard channelResultIsVerified(move) else {
            return move.isSuccess
                ? failure("move_unverified", stage: "relocation_move",
                          hint: "The move was sent once and the regions do not prove it; it is not sent again: \(move.message)",
                          extras: ["move_attempted": true])
                : failure("move_failed", stage: "relocation_move", hint: "The region was not moved: \(move.message).")
        }

        var moved = sourceRegion
        moved.trackIndex = target.index
        var payload = base.merging(recordSequenceRegionFields(moved)) { _, new in new }
        payload["success"] = true
        payload["verified"] = true
        payload["verify_source"] = "arrange_regions"
        if sourceRegion.kind == "unknown" { payload["import_evidence"] = importDetail["import_evidence"] }
        payload["recorded_to_track"] = target.index
        payload["instrument"] = "existing_target_track"
        let modern = (await router.channel(.accessibility) as? AccessibilityChannel)?.selectionRuntime?.usesMixerSelection == true
        let (kept, laneName) = await TrackRailSession.$selection.withValue(modern ? TrackRailSession() : nil) {
            await ControlSelection.withSelectionLoan(enabled: modern) {
                await removeEmptiedImportTrack(
                    at: gmLane, name: gmLaneName, before: renewed, target: target.index, router: router, traceID: traceID,
                    relocationTrackInventory: relocationTrackInventory, readRegions: readRegions)
            }
        }
        payload["imported_track_retained"] = kept != nil
        if kept == nil {
            payload["track_count_after"] = tracksBefore
        } else {
            payload["cleanup_refusal"] = kept
            payload["cleanup_hint"] = "Track \(gmLane) (\"\(laneName)\") is empty now. Remove it with logic_tracks delete and "
                + (laneName != gmLaneName || renewed.filter { $0.name == gmLaneName }.count == 1 ? "{ index: \(gmLane), expected_name: \"\(laneName)\" }." : "a name of its own first: logic_tracks rename { index: \(gmLane), name: ... }; another track has the same name.")
        }
        payload.merge(RecordedMIDIIntent.referenceFields(intent, project: await cache.currentProjectIdentity(),
                                                        cache: cache, region: moved,
                                                        movedTo: renewed[target.index].physicalBinding)) { _, new in new }
        return jsonToolTextResult(payload)
    }

    /// Deletes the track this request's import made, once, when it is read as the same last track and no region
    /// is on it. Logic names an imported track after its default instrument, so another track often has that
    /// name; then the empty track first gets a name of its own, and is read again under it. Anything else
    /// leaves the track, and the take's result stands either way. Returns why it was kept, nil when it is gone,
    /// and the name the track has now.
    private static func removeEmptiedImportTrack(
        at index: Int, name: String, before: [RecordSequenceRelocationTrackObservation], target: Int,
        router: ChannelRouter, traceID: TraceID?,
        relocationTrackInventory: @Sendable () -> [RecordSequenceRelocationTrackObservation]?,
        readRegions: @Sendable () -> RecordSequenceRegionReadback
    ) async -> (kept: String?, name: String) {
        func isEmptied() -> Bool {
            guard case .success(let regions, complete: true) = readRegions() else { return false }
            return regions.contains { $0.trackIndex == target } && !regions.contains { $0.trackIndex == index }
        }
        guard index == before.count - 1, let now = relocationTrackInventory(), relocationInventoriesMatch(before, now),
              isEmptied() else { return ("the track could not be read as the same, last and empty one", name) }
        let selected = await withWriteBoundaryArmed(traceID, deadlineStage: "relocation_cleanup_select") {
            await router.route(operation: "track.select", params: ["index": String(index)])
        }
        guard channelResultIsVerified(selected) else { return (selected.message, name) }
        var name = name, kept: String?
        var isOwn = before.filter { $0.name == name }.count == 1
        if !isOwn {
            let taken = Set(before.map(\.name))
            let own = (["Imported take"] + (2...(taken.count + 2)).map { "Imported take \($0)" }).first { !taken.contains($0) } ?? name
            let renamed = await withWriteBoundaryArmed(traceID, deadlineStage: "relocation_cleanup_rename") {
                await router.route(operation: "track.rename", params: ["index": String(index), "name": own])
            }
            if channelResultIsVerified(renamed) {
                isOwn = await AccessibilityChannel.waitForEffect(2) {
                    let names = relocationTrackInventory()?.map(\.name) ?? []
                    if names.indices.contains(index) { name = names[index] }
                    // It was read as empty before it was selected; selecting the last track can scroll the others
                    // out of view, so here a region on it speaks against it and an incomplete view does not.
                    guard names == before.dropLast().map(\.name) + [own], case .success(let regions, _) = readRegions() else { return false }
                    return !regions.contains { $0.trackIndex == index }
                }
                if !isOwn { kept = "after its rename the track could not be read as the same, last and empty one" }
            } else { kept = renamed.message }
        }
        if isOwn {
            let deleted = await withWriteBoundaryArmed(traceID, deadlineStage: "relocation_cleanup_delete") { [name] in
                await router.route(operation: "track.delete", params: ["index": String(index), "name": name])
            }
            if !channelResultIsVerified(deleted) { kept = deleted.message }
        }
        // The caller's track is left selected, as it is without the cleanup.
        _ = await withWriteBoundaryArmed(traceID, deadlineStage: "relocation_cleanup_reselect") {
            await router.route(operation: "track.select", params: ["index": String(target)])
        }
        return (kept, name)
    }

    /// A header that read `software_instrument` is a positive reading. One that read `unknown`
    /// is accepted only when the inspector strip carrying this exact name shows a MIDI effect
    /// slot, which no audio or external MIDI strip has. A Drummer strip has the same slot
    /// (#766), so this cannot exclude a Drummer track; that still needs a live measurement.
    private static func targetIsSoftwareInstrument(
        _ target: RecordSequenceRelocationTrackObservation,
        stripReading: @Sendable (String) -> AXLogicProElements.StripReading
    ) -> Bool {
        switch target.type {
        case .softwareInstrument:
            return true
        case .unknown:
            switch stripReading(target.name) {
            case .type(.softwareInstrument), .instrumentFamily: return true
            case .type, .undetermined: return false
            }
        default:
            return false
        }
    }

    private static func relocationInventoryIsExact(
        _ inventory: [RecordSequenceRelocationTrackObservation]
    ) -> Bool {
        guard !inventory.isEmpty,
              inventory.enumerated().allSatisfy({
                  $0.offset == $0.element.index
                      && $0.element.hasIdentity()
                      && $0.element.hasCurrentIdentityAtIssuedIndex()
              })
        else { return false }
        for first in inventory.indices {
            for second in inventory.indices where first < second {
                if inventory[first].hasSamePhysicalIdentity(as: inventory[second]) { return false }
            }
        }
        return true
    }

    private static func relocationInventoryHadExactIssuedStructure(
        _ inventory: [RecordSequenceRelocationTrackObservation]
    ) -> Bool {
        guard !inventory.isEmpty,
              inventory.enumerated().allSatisfy({ $0.offset == $0.element.index && $0.element.hasIdentity() })
        else { return false }
        for first in inventory.indices {
            for second in inventory.indices where first < second {
                if inventory[first].hasSameIssuedCarrier(as: inventory[second]) { return false }
            }
        }
        return true
    }

    private static func relocationInventoriesMatch(
        _ expected: [RecordSequenceRelocationTrackObservation],
        _ observed: [RecordSequenceRelocationTrackObservation]
    ) -> Bool {
        guard expected.count == observed.count,
              relocationInventoryIsExact(expected), relocationInventoryIsExact(observed) else { return false }
        return zip(expected, observed).allSatisfy { prior, current in
            prior.index == current.index
                && prior.name.utf8.elementsEqual(current.name.utf8)
                && prior.type == current.type
                && prior.hasSamePhysicalIdentity(as: current)
        }
    }

    private static func relocationInventoryIsOwnedAppend(
        baseline: [RecordSequenceRelocationTrackObservation],
        current: [RecordSequenceRelocationTrackObservation]
    ) -> Bool {
        guard current.count == baseline.count + 1,
              relocationInventoryHadExactIssuedStructure(baseline), relocationInventoryIsExact(current) else { return false }
        return zip(baseline, current.prefix(baseline.count)).allSatisfy { prior, observed in
            prior.index == observed.index
                && prior.name.utf8.elementsEqual(observed.name.utf8)
                && prior.type == observed.type
                && prior.hasSameIssuedCarrier(as: observed)
        }
    }

    private static func relocationInventoryConfirmsExclusiveSelection(
        _ inventory: [RecordSequenceRelocationTrackObservation],
        selectedIndex: Int
    ) -> Bool {
        guard inventory.indices.contains(selectedIndex) else { return false }
        return inventory.enumerated().allSatisfy { index, observation in
            observation.selectionReadback == (index == selectedIndex)
        }
    }

    /// Reads regions until `match` finds something, giving Logic's AX tree the same settle budget
    /// as the import verification.
    private static func pollRegionReadback(
        attempts: Int = 10,
        readRegions: @Sendable () -> RecordSequenceRegionReadback,
        settleReadback: @Sendable () async -> Void,
        match: ([RegionInfo]) -> RegionInfo?
    ) async -> RegionInfo? {
        let budget = AccessibilityChannel.ImportPollBudget(.seconds(3))
        for attempt in 0..<attempts {
            guard budget.allows() else { break }
            if case .success(let regions, _) = readRegions(), let found = match(regions) {
                return found
            }
            guard attempt < attempts - 1, budget.allows(.milliseconds(150)) else { break }
            await settleReadback()
        }
        return nil
    }

    private enum RecordSequenceReadbackStatus {
        case verified([String: Any])
        case failed([String: Any])
        case pending
    }

    /// Parse the `midi.import_file` envelope (a JSON string carried in
    /// `ChannelResult.message`) so record_sequence can lift specific fields
    /// (e.g. #140 dialog-seen flags) to its own top-level envelope. Returns nil
    /// for non-JSON/free-form messages.
    private static func importMessageJSON(_ message: String) -> [String: Any]? {
        guard let data = message.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private static func jsonToolTextResult(_ object: [String: Any], isError: Bool = false) -> CallTool.Result {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              let text = String(data: data, encoding: .utf8) else {
            return toolTextResult("record_sequence: failed to encode JSON response", isError: true)
        }
        return toolTextResult(text, isError: isError)
    }

    private static func verifyRecordSequenceImport(
        intent: RecordedMIDIIntent?, cache: StateCache,
        createdTrack: Int,
        targetTrackName: String?,
        requestedBar: Int,
        noteCount: Int,
        instrumentStatus: String,
        events: [SMFWriter.NoteEvent],
        preImportRegions: [RegionInfo]?,
        readRegions: @escaping @Sendable () -> RecordSequenceRegionReadback,
        settleReadback: @escaping @Sendable () async -> Void,
        displayModeFields: [String: Any] = [:]
    ) async -> CallTool.Result {
        let expectedStartBar = 1
        let expectedEndBar = recordSequenceExpectedEndBar(for: events, requestedBar: requestedBar)
        var base: [String: Any] = [
            "bar": requestedBar,
            "created_track": createdTrack,
            "recorded_to_track": createdTrack,
            "target_track_index": createdTrack,
            "target_track_name": targetTrackName ?? "",
            "note_count": noteCount,
            "method": "smf_import",
            "instrument": instrumentStatus,
            "expected_start_bar": expectedStartBar,
            "expected_end_bar": expectedEndBar,
        ]
        base.merge(displayModeFields) { current, _ in current }
        let preRegionKeys = Set((preImportRegions ?? []).map(recordSequenceRegionKey))
        let hasPreImportSnapshot = preImportRegions != nil
        let verifySource = hasPreImportSnapshot ? "ax_region_delta" : "ax_region_readback"

        var bestFailure: [String: Any]?
        var lastReadbackError: String?
        var lastRegionCount = 0
        var lastNewRegionCount = 0

        var sawComplete = false
        let budget = AccessibilityChannel.ImportPollBudget(.seconds(3))
        for attempt in 0..<10 {
            guard budget.allows() else { break }
            switch readRegions() {
            case .failure(let error):
                lastReadbackError = error
            case .success(let regions, let complete):
                if complete && !sawComplete { bestFailure = nil }
                if complete || !sawComplete {
                    sawComplete = complete
                    lastReadbackError = nil
                    lastRegionCount = regions.count
                    lastNewRegionCount = hasPreImportSnapshot
                        ? regions.filter { !preRegionKeys.contains(recordSequenceRegionKey($0)) }.count
                        : 0
                }

                switch diagnoseRecordSequenceReadback(
                    postImportRegions: regions,
                    hasPreImportSnapshot: hasPreImportSnapshot,
                    preImportRegionKeys: preRegionKeys,
                    createdTrack: createdTrack,
                    expectedStartBar: expectedStartBar,
                    expectedEndBar: expectedEndBar,
                    base: base,
                    verifySource: verifySource
                ) {
                case .verified(var payload):
                    let name = payload["region_name"] as? String
                    let region = regions.first(where: { $0.trackIndex == createdTrack && $0.name == name })
                    payload.merge(RecordedMIDIIntent.referenceFields(intent, project: await cache.currentProjectIdentity(),
                                                                    cache: cache, region: region)) { _, new in new }
                    return jsonToolTextResult(payload)
                case .failed(let payload):
                    if (complete || !sawComplete), shouldPreferRecordSequenceFailure(candidate: payload, over: bestFailure) {
                        bestFailure = payload
                    }
                case .pending:
                    break
                }
            }

            guard attempt < 9, budget.allows(.milliseconds(150)) else { break }
            await settleReadback()
        }

        if var bestFailure {
            bestFailure["region_count"] = lastRegionCount
            bestFailure["new_region_count"] = lastNewRegionCount
            if let lastReadbackError {
                bestFailure["readback_error"] = lastReadbackError
            }
            return jsonToolTextResult(bestFailure, isError: true)
        }

        var payload = base
        payload["success"] = false
        payload["verified"] = false
        payload["error"] = "unreadable_readback"
        payload["verify_source"] = verifySource
        payload["region_count"] = lastRegionCount
        payload["new_region_count"] = lastNewRegionCount
        payload["hint"] = lastReadbackError.map {
            "record_sequence region readback failed: \($0)"
        } ?? "record_sequence imported a new track but no MIDI region could be verified from AX readback"
        if let lastReadbackError {
            payload["readback_error"] = lastReadbackError
        }
        return jsonToolTextResult(payload, isError: true)
    }

    private static func diagnoseRecordSequenceReadback(
        postImportRegions: [RegionInfo],
        hasPreImportSnapshot: Bool,
        preImportRegionKeys: Set<String>,
        createdTrack: Int,
        expectedStartBar: Int,
        expectedEndBar: Int,
        base: [String: Any],
        verifySource: String
    ) -> RecordSequenceReadbackStatus {
        let newRegions = hasPreImportSnapshot
            ? postImportRegions.filter { !preImportRegionKeys.contains(recordSequenceRegionKey($0)) }
            : []
        let targetRegions = postImportRegions.filter { $0.trackIndex == createdTrack }

        if let targetRegion = preferredRecordSequenceRegion(from: targetRegions) {
            var payload = base
            payload["verify_source"] = verifySource
            for (key, value) in recordSequenceRegionFields(targetRegion) {
                payload[key] = value
            }
            if targetRegion.startBar < 0 || targetRegion.endBar < 0 {
                payload["success"] = false
                payload["verified"] = false
                payload["error"] = "unreadable_readback"
                payload["hint"] = "record_sequence found a region on the created track, but AX did not expose readable start/end bars"
                return .failed(payload)
            }
            if targetRegion.startBar == expectedStartBar && targetRegion.endBar == expectedEndBar {
                payload["success"] = true
                payload["verified"] = true
                return .verified(payload)
            }
            payload["success"] = false
            payload["verified"] = false
            payload["error"] = "timing_mismatch"
            payload["hint"] = "record_sequence region readback did not match the expected bar envelope"
            return .failed(payload)
        }

        if let wrongTrackRegion = preferredRecordSequenceRegion(from: newRegions.filter { $0.trackIndex >= 0 && $0.trackIndex != createdTrack }) {
            var payload = base
            payload["success"] = false
            payload["verified"] = false
            payload["error"] = "wrong_track_import"
            payload["verify_source"] = verifySource
            payload["hint"] = "record_sequence imported a region, but AX readback placed it on track \(wrongTrackRegion.trackIndex) instead of the newly created track \(createdTrack)"
            for (key, value) in recordSequenceRegionFields(wrongTrackRegion, prefix: "observed_") {
                payload[key] = value
            }
            return .failed(payload)
        }

        if postImportRegions.isEmpty {
            return .pending
        }

        var payload = base
        payload["success"] = false
        payload["verified"] = false
        payload["error"] = "unreadable_readback"
        payload["verify_source"] = verifySource
        payload["hint"] = "record_sequence imported a new track but no MIDI region could be verified on the created track"
        return .failed(payload)
    }

    private static func shouldPreferRecordSequenceFailure(
        candidate: [String: Any],
        over current: [String: Any]?
    ) -> Bool {
        guard let current else { return true }
        return recordSequenceFailurePriority(candidate) > recordSequenceFailurePriority(current)
    }

    private static func recordSequenceFailurePriority(_ payload: [String: Any]) -> Int {
        switch payload["error"] as? String {
        case "wrong_track_import":
            return 3
        case "timing_mismatch":
            return 2
        case "unreadable_readback":
            return 1
        default:
            return 0
        }
    }

    /// The bar Logic will report as the region's end.
    ///
    /// Logic numbers a region's end as the bar line it stops on: a region filling exactly bar 1 is
    /// "1 to 2". The previous integer division added 2 unconditionally, which pushed a sequence
    /// ending exactly ON a bar line into the next bar. Measured live at 120 BPM 4/4, four quarter
    /// notes — the most ordinary sequence there is — produced expected 3 against Logic's observed 2
    /// and the write was reported as `timing_mismatch`; shortening the last note by 100 ms made the
    /// same sequence verify. Rounding up and adding one matches Logic in both cases and for
    /// multi-bar sequences.
    static func recordSequenceExpectedEndBar(
        for events: [SMFWriter.NoteEvent],
        requestedBar: Int,
        timeSignatureNumerator: Int = 4,
        ticksPerQuarter: Int = 480
    ) -> Int {
        let ticksPerBar = timeSignatureNumerator * ticksPerQuarter
        guard ticksPerBar > 0 else { return 2 }
        let maxEndTicks = events.map { $0.offsetTicks + $0.durationTicks }.max() ?? 0
        let absoluteEndTicks = maxEndTicks + max(0, requestedBar - 1) * ticksPerBar
        let barsSpanned = (absoluteEndTicks + ticksPerBar - 1) / ticksPerBar
        return max(2, barsSpanned + 1)
    }

    private static func recordSequenceRegionKey(_ region: RegionInfo) -> String {
        [
            region.name,
            String(region.trackIndex),
            String(region.startBar),
            String(region.endBar),
            region.kind,
        ].joined(separator: "|")
    }

    private static func preferredRecordSequenceRegion(from regions: [RegionInfo]) -> RegionInfo? {
        regions.filter { $0.kind.lowercased() == "midi" }.max { lhs, rhs in
            if lhs.trackIndex != rhs.trackIndex { return lhs.trackIndex < rhs.trackIndex }
            if lhs.endBar != rhs.endBar { return lhs.endBar < rhs.endBar }
            if lhs.startBar != rhs.startBar { return lhs.startBar < rhs.startBar }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private static func recordSequenceRegionFields(
        _ region: RegionInfo,
        prefix: String = ""
    ) -> [String: Any] {
        var payload: [String: Any] = [
            "\(prefix)region_name": region.name,
            "\(prefix)start_bar": region.startBar,
            "\(prefix)end_bar": region.endBar,
            "\(prefix)region_kind": region.kind,
        ]
        if !prefix.isEmpty {
            payload["\(prefix)track_index"] = region.trackIndex
        }
        if let rawHelp = region.rawHelp, !rawHelp.isEmpty {
            payload["\(prefix)raw_help"] = rawHelp
        }
        return payload
    }

    private static func parseNotesToSMFEvents(
        notes: String,
        tempo: Double
    ) -> Result<[SMFWriter.NoteEvent], RecordSequenceNoteValidationError> {
        switch NoteSequenceParser.parse(notes) {
        case .failure(let error):
            return .failure(RecordSequenceNoteValidationError(message: error.hint))
        case .success(let parsed):
            if let violation = NoteSequenceParser.smfTimingViolation(in: parsed) {
                return .failure(RecordSequenceNoteValidationError(message: violation))
            }
            return .success(parsed.map { note in
                let ticks = SMFWriter.msToTicks(
                    offsetMs: note.offsetMs,
                    durationMs: note.durationMs,
                    tempo: tempo
                )
                return SMFWriter.NoteEvent(
                    pitch: note.pitch,
                    offsetTicks: ticks.offsetTicks,
                    durationTicks: ticks.durationTicks,
                    velocity: note.velocity,
                    channel: note.channel
                )
            })
        }
    }

    private struct RecordSequenceNoteValidationError: Error {
        let message: String
    }

}

/// Only the writer can commit an artifact. Neither AX observations nor public parameters
/// can be used to construct a commitment after the import.
struct RecordedMIDIIntent: Sendable {
    let id = "seq_" + UUID().uuidString
    let notes: [MIDINoteEvent]
    let digest: String
    let artifact: Data
    let artifactDigest: Data
    let before: SelectedMIDIRegion.RecordingBaseline

    // The Arrange result is independent of the optional note-comparison reference.
    static func referenceFields(_ intent: Self?, project: StateCache.ProjectIdentity?, cache: StateCache,
                                region: RegionInfo?, movedTo: AXTrackBinding.Binding? = nil) -> [String: Any] {
        guard let intent else { return ["sequence_ref_unavailable": "pre_write_identity_or_inventory_unavailable"] }
        guard let project else { return ["sequence_ref_unavailable": "post_write_project_identity_unread"] }
        guard !SelectedMIDIRegion.projectChanged(intent.before.project, project) else {
            return ["sequence_ref_unavailable": "project_changed"]
        }
        guard let region, let token = SelectedMIDIRegion.bindRecording(intent, cache: cache, region: region, movedTo: movedTo) else {
            return ["sequence_ref_unavailable": "unique_physical_region_delta_unproven"]
        }
        return ["sequence_ref": token]
    }

    static func notes(_ events: [SMFWriter.NoteEvent], bar: Int) -> [MIDINoteEvent] {
        events.map { event in
            MIDINoteEvent(pitch: event.pitch, startTicks: (Int64(bar) - 1) * 1920 + Int64(event.offsetTicks),
                          durationTicks: Int64(event.durationTicks), velocity: event.velocity, channel: event.channel + 1)
        }
    }

    fileprivate init?(events: [SMFWriter.NoteEvent], bar: Int, data: Data, project: StateCache.ProjectIdentity?) {
        guard let project else {
            Log.info("MIDI recording missing pre-write project identity", subsystem: "midi")
            return nil
        }
        guard let baseline = SelectedMIDIRegion.recordingBaseline(project) else { return nil }
        self.init(events: events, bar: bar, data: data, before: baseline)
    }

    #if FAULT_TEST_SEAM
    static func fixture(_ events: [SMFWriter.NoteEvent], before: SelectedMIDIRegion.RecordingBaseline) throws -> Self {
        let data = try SMFWriter.generate(events: events, bar: 1, tempo: 120, timeSignature: (4, 4))
        return Self(events: events, bar: 1, data: data, before: before)
    }
    #endif

    private init(events: [SMFWriter.NoteEvent], bar: Int, data: Data, before: SelectedMIDIRegion.RecordingBaseline) {
        self.before = before
        notes = Self.notes(events, bar: bar)
        digest = midiRegionNoteDigest(notes, ppq: 480)
        artifact = data
        artifactDigest = Data(SHA256.hash(data: data))
    }
}
