import Foundation
import MCP

protocol GotoPlaybackObserver: Sendable {
    func gotoPlaybackEvidence() async -> GotoPlaybackEvidence
}

enum GotoPlaybackEvidence: Sendable {
    case unavailable(String)
    case observed(maxima: [Int?])

    /// Subtract one displayed unit from the request. Every borrow must
    /// be witnessed by the actual meter or slider range at the landing.
    func skipReason(_ read: TransportPositionReadback, requested: String) -> String? {
        let maxima: [Int?]
        switch self {
        case .unavailable(let reason): return reason
        case .observed(let limits): maxima = limits
        }
        let n = read.observedComponents.count
        let target = requested.split(separator: ".", omittingEmptySubsequences: false)
        let actual = read.value.split(separator: ".", omittingEmptySubsequences: false)
        let want = target.compactMap { Int($0) }
        let have = actual.compactMap { Int($0) }
        guard n >= 2, n == maxima.count, n == have.count, actual.count == n, target.count == want.count,
              read.observedComponents.elementsEqual(TransportPositionComponent.allCases.prefix(n)),
              want.count == TransportPositionComponent.allCases.count, want.allSatisfy({ $0 > 0 }),
              want.dropFirst(n).allSatisfy({ $0 == 1 }) else { return "precision_unavailable" }
        // Reject an out-of-range request rather than carrying it into the
        // next unit. The meter here describes the *observed* bar.
        for i in 1..<n {
            if let last = maxima[i], have[i] > last || (want[0] == have[0] && want[i] > last) { return "position_out_of_range" }
        }
        var previous = Array(want.prefix(n))
        for i in previous.indices.reversed() {
            if i == 0 || previous[i] > 1 {
                previous[i] -= 1
                return previous == have ? nil : "not_one_unit_early"
            }
            guard let last = maxima[i], last > 0 else {
                return i == 1 ? "meter_unavailable" : "slider_range_unavailable"
            }
            previous[i] = last
        }
        return "not_one_unit_early"
    }
}

struct TransportDispatcher: OperationTraceDispatching {
    // Keeps dispatcher cases auditable against the registry so fallback cannot bypass strict validation.
    static let handledCommands: Set<String> = OperationRegistry.commands(for: .logicTransport)
    /// Logic's public tempo contract. Keep every tempo-writing surface on this one range.
    /// The wait after each unmatched reading of a transport verification, 12 attempts. It starts at
    /// 10 ms and grows to the old 100 ms-class steps. The first 11 entries sum to the old 1100 ms
    /// at which the 12th and last reading was taken, so the observation horizon is the old one
    /// (a transition that holds from 1080 ms on is still seen); with the 12th entry, which only
    /// play and record wait out after their last reading, the entries sum to the old 12 x 100 ms.
    /// Stop returns after its last reading and sleeps 11 of them, as it always did.
    static let verifyPollSleepNanoseconds: [UInt64] = [
        10_000_000, 20_000_000, 40_000_000, 80_000_000, 130_000_000, 130_000_000,
        130_000_000, 130_000_000, 130_000_000, 130_000_000, 170_000_000, 100_000_000,
    ]
    static let supportedTempoRange: ClosedRange<Double> = 5.0...990.0
    /// #1692: the highest bar goto_position, goto_bar and record_sequence accept. Measured on Logic 13.0
    /// (7801) in ko on 2026-12-12: the playhead never goes past the project end (a 128-bar project lands
    /// every request past it at 129.1), and the project end itself stops at 12 hours of project time
    /// whatever the regions say. With regions reaching bar 100001, 120 bpm stopped at 21601.1 and
    /// 240 bpm at 43201.1 (43201 landed, 43202 and 99999 stayed at 43201.1). The bound is the highest bar
    /// observed reached; the readback answers anything Logic clamps as State B with the observed bar.
    static let maxGotoBar = 43_201

    static let tool = Tool(
        name: "logic_transport",
        description: "Control Logic Pro transport. Commands: play, stop, record, pause, rewind, fast_forward, rewind_continuous, fast_forward_continuous, toggle_cycle, toggle_metronome, set_tempo, goto_position, toggle_count_in, toggle_autopunch. Params: set_tempo -> { tempo: Float } (5.0-990.0); goto_position -> { bar: Int (1..43201) } or { position: String } where String is bar.beat.sub.tick (e.g. \"9.1.1.1\"), sent through Logic's Go To Position dialog, which brings Logic to the front, or HH:MM:SS:FF SMPTE (e.g. \"00:00:08:12\"), sent over the control surface (MCU) and refused without it; rewind/fast_forward move the playhead one bar and stop; rewind_continuous/fast_forward_continuous start winding (MCU Rewind/Forward buttons) that keeps going until stop; others -> {}. Legacy set_cycle_range is unsupported on Logic 13 and returns State C not_implemented without writing.",
        inputSchema: commandParamsToolSchema(commandDescription: "Transport command to execute")
    )

    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache,
        sleep: @escaping (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) },
        dialogPresent: @escaping @Sendable () -> Bool = { false },
        windState: TransportWindState? = nil,
        // The clock the wind-stillness check measures its gap on. Production keeps the real
        // clock; tests that inject `sleep` pass the matching clock so the gap is the one slept.
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) async -> CallTool.Result {
        let windState = windState ?? router.windState
        let gate = DialogGate(dialogPresent)
        if let operation = modalGuardedTransportOperation(for: command), gate.blocked() {
            let traceID = await startTraceIfEnabled(command: command)
            return await finalizeTrace(
                gate.refusal(operation: operation),
                traceID: traceID
            )
        }

        switch command {
        case "play":
            let traceID = await startTraceIfEnabled(command: command)
            let result = await verifiedPlayResult(
                router: router,
                sleep: sleep,
                traceID: traceID
            )
            return await finalizeTrace(result, traceID: traceID)

        case "stop":
            let traceID = await startTraceIfEnabled(command: command)
            let result = await verifiedStopResult(
                router: router,
                cache: cache,
                sleep: sleep,
                traceID: traceID,
                windState: windState,
                now: now
            )
            return await finalizeTrace(result, traceID: traceID)

        case "record":
            let traceID = await startTraceIfEnabled(command: command)
            let result = await handleVerifiedTransportCommand(
                action: .record,
                router: router,
                sleep: sleep,
                traceID: traceID
            )
            return await finalizeTrace(result, traceID: traceID)

        case "pause":
            let traceID = await startTraceIfEnabled(command: command)
            let result = await verifiedPauseResult(
                router: router,
                cache: cache,
                sleep: sleep,
                traceID: traceID
            )
            return await finalizeTrace(result, traceID: traceID)

        case "rewind":
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "transport.rewind")
            }
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        case "fast_forward":
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "transport.fast_forward")
            }
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        case "rewind_continuous", "fast_forward_continuous":
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "transport.\(command)")
            }
            // A press that went out may have started a wind, whatever the reply says about it (a
            // refused release still leaves the pressed button's wind running). A refused press
            // started nothing.
            if mcuPressSent(result) { await windState.started() }
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        case "toggle_cycle", "toggle_metronome":
            let traceID = await startTraceIfEnabled(command: command)
            let beforeTransport = await liveTransportState(router: router, cache: cache)
            let observed: (TransportState) -> Bool? = {
                command == "toggle_cycle" ? $0.observedCycleEnabled : $0.isMetronomeEnabled
            }
            let stateKnown = beforeTransport.flatMap(observed) != nil
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "transport.\(command)", params: ["state_known": String(stateKnown)])
            }
            // Only the MCU fallback needs new Cycle verification. Preserve the
            // other channels' receipts, including any refused write. A press that failed its own
            // short wait may still land, so that one is read again.
            if command == "toggle_cycle", !mcuPressSent(result), !failedAfterWrite(result) {
                return await finalizeTrace(toolTextResult(result), traceID: traceID)
            }
            let finalized = await finalizeToggleResult(
                result,
                beforeTransport: beforeTransport,
                observed: observed,
                router: router,
                cache: cache,
                sleep: sleep
            )
            return await finalizeTrace(finalized, traceID: traceID)

        case "toggle_count_in":
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "transport.toggle_count_in")
            }
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        case "toggle_autopunch":
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(operation: "transport.toggle_autopunch")
            }
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        case "set_tempo":
            guard params["tempo"] != nil || params["bpm"] != nil else {
                return toolInvalidParamsResult(
                    "set_tempo requires explicit 'tempo' or 'bpm'"
                )
            }
            guard let tempo = doubleParamOrNil(params, "tempo", "bpm") else {
                return toolInvalidParamsResult(
                    "set_tempo requires numeric 'tempo' or 'bpm'"
                )
            }
            // Logic's range: Apple's guide says 5 to 990, and so do the tempo slider's ends (Logic 13.0).
            guard Self.supportedTempoRange.contains(tempo) else {
                    return toolInvalidParamsResult(
                        "set_tempo 'tempo' must be in 5..990 (got \(tempo))"
                    )
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(
                    operation: "transport.set_tempo",
                    params: ["bpm": String(tempo)]
                )
            }
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        case "goto_position":
            // Reject unknown keys before falling back to defaults. Prior to
            // v3.0.0 a legacy `time` alias was silently accepted; callers that
            // never updated their schema would silently seek to bar 1. Now the
            // tool fails closed and surfaces exactly which key was wrong.
            let allowedKeys: Set<String> = ["bar", "position"]
            let unknownKeys = params.keys.filter { !allowedKeys.contains($0) }
            if !unknownKeys.isEmpty {
                let sorted = unknownKeys.sorted().joined(separator: ", ")
                return toolTextResult(
                    "goto_position got unknown param(s): \(sorted). Allowed: \(allowedKeys.sorted().joined(separator: ", ")). The legacy 'time' alias was removed in v3.0.0.",
                    isError: true
                )
            }
            guard params["bar"] != nil || params["position"] != nil else {
                return toolInvalidParamsResult(
                    "goto_position requires explicit 'bar' or 'position'"
                )
            }
            // intParam coerces int/double/string so `{"bar":"5"}` works too.
            if params["bar"] != nil {
                guard let bar = intParamOrNil(params, "bar") else {
                    return toolInvalidParamsResult(
                        "goto_position 'bar' must be an integer in 1..\(maxGotoBar)"
                    )
                }
                guard (1...maxGotoBar).contains(bar) else {
                    return toolInvalidParamsResult(
                        "goto_position 'bar' must be in 1..\(maxGotoBar) (got \(bar))"
                    )
                }
                let traceID = await startTraceIfEnabled(command: command)
                let finalized = await handleGotoPosition(
                    requestedPosition: "\(bar).1.1.1",
                    router: router,
                    cache: cache,
                    traceID: traceID
                )
                return await finalizeTrace(finalized, traceID: traceID)
            }
            let time = stringParam(params, "position", default: "1.1.1.1")
            // Validate position format before routing. Accept:
            //   Bar/beat: "N.N.N.N" with bar 1..maxGotoBar, beat 1..16, sub 1..16, tick 1..999
            //   SMPTE:    "HH:MM:SS:FF" with HH 0..23, MM/SS 0..59, FF 0..99
            guard TransportDispatcher.isValidPositionString(time) else {
                return toolInvalidParamsResult(
                    "goto_position 'position' must be bar.beat.sub.tick (e.g. 1.1.1.1) or HH:MM:SS:FF (got '\(time)')"
                )
            }
            let traceID = await startTraceIfEnabled(command: command)
            let finalized = await handleGotoPosition(
                requestedPosition: time,
                router: router,
                cache: cache,
                traceID: traceID
            )
            return await finalizeTrace(finalized, traceID: traceID)

        case "set_cycle_range":
            guard params["start"] != nil, params["end"] != nil else {
                return toolInvalidParamsResult(
                    "set_cycle_range requires explicit 'start' and 'end'"
                )
            }
            guard let start = intParamOrNil(params, "start"),
                  let end = intParamOrNil(params, "end") else {
                return toolInvalidParamsResult(
                    "set_cycle_range requires integer 'start' and 'end'"
                )
            }
            // Bounds: 1..9999.
            // Enforce start <= end so a swapped-argument typo surfaces early.
            guard (1...9999).contains(start), (1...9999).contains(end) else {
                return toolInvalidParamsResult(
                    "set_cycle_range 'start' and 'end' must be in 1..9999 (got \(start)..\(end))"
                )
            }
            guard start <= end else {
                return toolInvalidParamsResult(
                    "set_cycle_range 'start' (\(start)) must be <= 'end' (\(end))"
                )
            }
            let traceID = await startTraceIfEnabled(command: command)
            let result = await withWriteBoundaryArmed(traceID) {
                await router.route(
                    operation: "transport.set_cycle_range",
                    params: ["start": "\(start).1.1.1", "end": "\(end).1.1.1"]
                )
            }
            return await finalizeTrace(toolTextResult(result), traceID: traceID)

        default:
            return Self.unhandledCommandResult(command, label: "transport")
        }
    }

    private static func modalGuardedTransportOperation(for command: String) -> String? {
        switch command {
        case "play": return "transport.play"
        case "stop": return "transport.stop"
        case "record": return "transport.record"
        case "pause": return "transport.pause"
        case "rewind": return "transport.rewind"
        case "fast_forward": return "transport.fast_forward"
        case "rewind_continuous": return "transport.rewind_continuous"
        case "fast_forward_continuous": return "transport.fast_forward_continuous"
        case "toggle_cycle": return "transport.toggle_cycle"
        case "toggle_metronome": return "transport.toggle_metronome"
        case "set_tempo": return "transport.set_tempo"
        case "goto_position": return "transport.goto_position"
        case "set_cycle_range": return "transport.set_cycle_range"
        case "toggle_count_in": return "transport.toggle_count_in"
        case "toggle_autopunch": return "transport.toggle_autopunch"
        default: return nil
        }
    }

    /// Measured on Logic 13.0 (2026-12-23), Record and Stop with nothing played: an audio track kept a new
    /// region and its audio file, an instrument track neither, and Undo named the recording on both.
    static let recordingLeftBehind = "Stop keeps what was recorded: on an audio track a new region and an audio file "
        + "even when nothing was played, on an instrument track no region when no note was played. This answer does not "
        + "name them; Logic's Undo takes a recording back."

    private static func verifiedStopResult(
        router: ChannelRouter,
        cache: StateCache,
        sleep: @escaping (UInt64) async -> Void,
        traceID: TraceID?,
        windState: TransportWindState,
        now: @escaping @Sendable () -> ContinuousClock.Instant
    ) async -> CallTool.Result {
        // #1692: a wind this server started reads as stopped (Play off) while the playhead moves,
        // so a pending wind stops through the MCU Stop alone instead of answering "already
        // stopped". Play or Record freshly observed ON takes the ordinary Stop route even with a
        // wind pending (a stale flag must not block a normal playback stop).
        let initial = await cache.currentVersion(for: .transport)
        let winding = await windState.isActive()
        var reading = await router.route(operation: "transport.get_state")
        var beforeWrite = await cache.currentVersion(for: .transport)
        // A resource poll advances the revision even for identical observations.
        // Refresh once, but never wait for a quiet cache before sending Stop.
        if !isUnanswered(reading), beforeWrite.projectEpoch == initial.projectEpoch,
           beforeWrite.sectionRevision != initial.sectionRevision {
            reading = await router.route(operation: "transport.get_state")
            beforeWrite = await cache.currentVersion(for: .transport)
        }
        guard beforeWrite.projectEpoch == initial.projectEpoch else {
            return toolTextResult(HonestContract.encodeStateC(
                error: .staleSnapshot, hint: "Transport changed before Stop.",
                extras: ["write_attempted": false]), isError: true)
        }
        if isUnanswered(reading) {
            return toolStateCResult(.axUnresponsive, hint: DialogGate.unansweredHint(), extras: [
                "operation": "transport.stop", "failure_stage": "transport.get_state",
                "write_attempted": false, "safe_to_retry": true
            ])
        }
        let beforeState = decodeTransportReading(reading)
        let playbackObserved = beforeState.map { $0.isPlaying || $0.isRecording } ?? false
        if winding && !playbackObserved {
            return await verifiedWindStopResult(
                epoch: initial.projectEpoch, preReadUnavailable: beforeState == nil,
                router: router, cache: cache, sleep: sleep, traceID: traceID, windState: windState, now: now)
        }
        if !winding, let beforeState, !playbackObserved {
            // verify_source distinguishes the two verified-stop paths for
            // downstream consumers: `transport_state` = already-stopped, proven by
            // a pure pre-read with no write attempted (this branch);
            // `ax_transport_state` = proven by the post-write AX readback below.
            return toolTextResult(.success(HonestContract.encodeStateA(
                extras: [
                    "operation": "transport.stop",
                    "requested_state": "stopped",
                    "verify_source": "transport_state",
                    "write_attempted": false,
                    "unchanged": true,
                    "observed_before": transportStateSummary(beforeState),
                    "observed_after": transportStateSummary(beforeState)
                ]
            )))
        }

        // AX reads Play and Record immediately before pressing. MCU Stop can rewind a stopped project.
        let needsPlaybackRead = beforeState == nil
        let writeResult = await withWriteBoundaryArmed(traceID) {
            await router.route(operation: "transport.stop", stopRequiresPlaybackRead: needsPlaybackRead)
        }
        // The control bar waits 0.6 s for its press; the end of a recording can take longer.
        guard writeResult.isSuccess || failedAfterWrite(writeResult) else {
            return toolTextResult(writeResult)
        }
        let writePayload = jsonValue(from: writeResult.message)

        var retriedObservation = false
        var attempts = 0
        var afterState: TransportState?
        var refreshError: String?
        for attempt in 1...12 {
            attempts = attempt
            let version = await cache.currentVersion(for: .transport)
            guard version.projectEpoch == initial.projectEpoch else {
                return toolTextResult(HonestContract.encodeStateC(
                    error: .staleSnapshot, hint: "Project changed during Stop.",
                    extras: ["write_attempted": true, "safe_to_retry": false]), isError: true)
            }
            let liveRefresh = await ResourceHandlers.readLiveTransportState(router: router)
            guard let liveState = liveRefresh.state else {
                refreshError = liveRefresh.errorCode
                if attempt < 12 { await sleep(Self.verifyPollSleepNanoseconds[attempt - 1]) }
                continue
            }

            if !(await cache.updateTransport(liveState, ifCurrent: version)) {
                guard await cache.currentVersion(for: .transport).projectEpoch == initial.projectEpoch else {
                    return toolTextResult(HonestContract.encodeStateC(
                        error: .staleSnapshot, hint: "Project changed during stop verification.",
                        extras: ["write_attempted": true, "safe_to_retry": false]), isError: true)
                }
                if !retriedObservation, attempt < 12 {
                    retriedObservation = true
                    continue
                }
            }
            afterState = liveState
            var observedExtras = stopObservedExtras(
                for: liveState,
                pollAttempts: attempts,
                writePayload: writePayload
            )
            if beforeState == nil { observedExtras["unread"] = ["transport_pre_read_unavailable"] }
            if beforeState?.isRecording == true { observedExtras["recording_note"] = recordingLeftBehind }

            if liveState.isPlaying == false, liveState.isRecording == false {
                // The verified ordinary Stop also ends any wind this server started.
                if winding { await windState.clear() }
                return toolTextResult(HonestContract.encodeStateA(extras: observedExtras))
            }

            if attempt < 12 { await sleep(Self.verifyPollSleepNanoseconds[attempt - 1]) }
        }
        guard writeResult.isSuccess else { return toolTextResult(writeResult) }

        guard let afterState else {
            let cachedState = await cache.getTransport()
            var extras = stopReadbackUnavailableExtras(
                cachedState: cachedState,
                refreshError: refreshError ?? "live_transport_read_failed"
            )
            if beforeState == nil { extras["unread"] = ["transport_pre_read_unavailable"] }
            extras["poll_attempts"] = attempts
            extras["write_result"] = writePayload
            extras["write_attempted"] = true
            extras["automatic_read_attempts_exhausted"] = true
            extras["human_intervention_required"] = false
            extras["human_intervention_requests"] = 0
            extras["human_dependent_transitions"] = 0
            extras["terminal"] = true
            extras["terminal_scope"] = "mcp_request_only"
            return toolTextResult(HonestContract.encodeStateC(
                error: .readbackUnavailable,
                hint: "transport.stop exhausted 12 automatic live readback attempts; the command terminated with the stop effect unverified and no further writes.",
                extras: extras
            ), isError: true)
        }

        var observedExtras = stopObservedExtras(
            for: afterState,
            pollAttempts: attempts,
            writePayload: writePayload
        )
        if beforeState == nil { observedExtras["unread"] = ["transport_pre_read_unavailable"] }
        observedExtras["safe_to_retry"] = true
        observedExtras["automatic_read_attempts_exhausted"] = true
        observedExtras["human_intervention_required"] = false
        observedExtras["human_intervention_requests"] = 0
        observedExtras["human_dependent_transitions"] = 0
        observedExtras["terminal"] = true
        observedExtras["terminal_scope"] = "mcp_request_only"
        return toolTextResult(HonestContract.encodeStateC(
            error: .readbackMismatch,
            hint: "transport.stop executed, but live transport state still reports playback or recording after 12 automatic readback attempts; this MCP request terminated.",
            extras: observedExtras
        ), isError: true)
    }

    /// #1692 stop after a wind this server started. A wind reads Play off while the playhead
    /// moves, and Logic's ordinary Stop on an already-stopped transport jumps the playhead to the
    /// project start or cycle locator. So only the MCU Stop is pressed, once: two settled reads that
    /// prove stillness give State A and clear the wind; anything else is State B with the wind kept
    /// pending and nothing more pressed. The receipt lists exactly the presses that went out.
    private static func verifiedWindStopResult(
        epoch: UInt64,
        preReadUnavailable: Bool,
        router: ChannelRouter,
        cache: StateCache,
        sleep: @escaping (UInt64) async -> Void,
        traceID: TraceID?,
        windState: TransportWindState,
        now: @escaping @Sendable () -> ContinuousClock.Instant
    ) async -> CallTool.Result {
        let mcuStopResult = await withWriteBoundaryArmed(traceID) {
            await router.route(operation: "transport.stop_wind")
        }
        let mcuPayload = jsonValue(from: mcuStopResult.message)
        let pressSent = mcuPressSent(mcuStopResult)
        let releaseSent = (mcuPayload as? [String: Any])?["mcu_release_sent"] as? Bool == true
        var extras: [String: Any] = [
            "operation": "transport.stop",
            "requested_state": "stopped",
            "verify_source": "ax_transport_state",
            "write_attempted": pressSent,
            "wind_was_active": true,
            "mcu_stop_result": mcuPayload,
            "mcu_press_sent": pressSent,
            "mcu_release_sent": releaseSent,
            "ordinary_stop_sent": false,
        ]
        if preReadUnavailable { extras["unread"] = ["transport_pre_read_unavailable"] }
        // A refused MCU Stop press sent nothing: no write was attempted, and the wind may still run.
        guard pressSent else {
            extras["safe_to_retry"] = true
            return toolTextResult(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "The MCU Stop press was refused, so nothing was sent and the wind may still be running. Send stop again.",
                extras: extras
            ), isError: true)
        }
        await sleep(windStopSettleNanoseconds)
        let motion = await sampleWindMotion(epoch: epoch, router: router, cache: cache, sleep: sleep, now: now, extras: &extras)
        guard motion == .still else {
            extras["stillness"] = motion == .moving ? "moving" : "unproven"
            return toolTextResult(HonestContract.encodeStateB(
                reason: .readbackMismatch, extras: extras
            ), isError: true)
        }
        await windState.clear()
        return toolTextResult(HonestContract.encodeStateA(extras: extras))
    }

    private enum WindMotion { case still, moving, unproven }

    /// Whether the MCU button press went out. The MCU channel reports `mcu_press_sent` from
    /// CoreMIDI's status; an answer without it (another channel, a refusal) sent nothing provable.
    static func mcuPressSent(_ result: ChannelResult) -> Bool {
        guard let object = jsonValue(from: result.message) as? [String: Any] else { return false }
        return object["mcu_press_sent"] as? Bool == true
    }

    /// The channel answered an error, and what it sent may still take effect.
    static func failedAfterWrite(_ result: ChannelResult) -> Bool {
        !result.isSuccess && (jsonValue(from: result.message) as? [String: Any])?["write_attempted"] as? Bool == true
    }

    /// Time the MCU Stop gets to take effect before the first read.
    static let windStopSettleNanoseconds: UInt64 = 300_000_000

    /// Longest gap the stillness check waits between its two reads: one beat and a quarter at
    /// 15 BPM, as pause uses (`pauseStillnessGapNanoseconds`), so a bar.beat readback resolves
    /// a beat down to that tempo within the request budget.
    static let windStillnessMaxGapNanoseconds: UInt64 = 5_000_000_000

    /// Two live reads a gap apart. Still needs both stopped with the same readback, and that
    /// readback must resolve motion over the gap: all four bar.beat.division.tick components, or
    /// bar.beat with a gap longer than one beat at the read tempo (a moving transport, played or
    /// wound, advances at least a beat per beat). Equal bar.beat over a shorter gap is unproven, so
    /// the wind stays pending. Moving needs the same components on both reads with different
    /// values, or Play on.
    private static func sampleWindMotion(
        epoch: UInt64,
        router: ChannelRouter,
        cache: StateCache,
        sleep: @escaping (UInt64) async -> Void,
        now: () -> ContinuousClock.Instant,
        extras: inout [String: Any]
    ) async -> WindMotion {
        guard await cache.currentVersion(for: .transport).projectEpoch == epoch else { return .unproven }
        let first = await ResourceHandlers.readLiveTransportState(router: router).state
        // The tempo is the one read on its own (`observedTempo`), never the state's `tempo`, which
        // keeps a 120 default when its read fails: at 20 BPM a beat lasts 3 s, and a gap sized
        // from 120 would read a moving playhead as still (#1715 review, WIND-STILLNESS).
        let tempo = await observedTempo(router: router)
        if let tempo { extras["observed_tempo"] = tempo }
        let beatNanoseconds = tempo.map { UInt64(60_000_000_000 / $0) }
        let gap = max(400_000_000, beatNanoseconds.map { $0 + $0 / 4 } ?? 0)
        let slept = now()
        await sleep(min(gap, windStillnessMaxGapNanoseconds))
        // What counts is the time that actually passed: a cancelled sleep returns at once.
        let elapsed = now() - slept
        let beatResolves = beatNanoseconds.map { elapsed > .nanoseconds(Int64($0)) } ?? false
        let version = await cache.currentVersion(for: .transport)
        guard version.projectEpoch == epoch else { return .unproven }
        let second = await ResourceHandlers.readLiveTransportState(router: router).state
        if let second, !(await cache.updateTransport(second, ifCurrent: version)) { return .unproven }
        extras["observed_before"] = first.map(transportStateSummary)
        extras["observed_after"] = second.map(transportStateSummary)
        extras["position_held"] = second?.positionReadback?.value
        extras["stillness_gap_ms"] = Int(elapsed.components.seconds * 1000
            + elapsed.components.attoseconds / 1_000_000_000_000_000)
        guard let first, let second else { return .unproven }
        if first.isPlaying || second.isPlaying { return .moving }
        if first.isRecording || second.isRecording { return .unproven }
        guard let a = first.positionReadback, let b = second.positionReadback,
              !a.observedComponents.isEmpty,
              a.observedComponents == b.observedComponents else { return .unproven }
        if a.value != b.value { return .moving }
        if Set(a.observedComponents) == Set(TransportPositionComponent.allCases) { return .still }
        return beatResolves && a.observedComponents.contains(.beat) ? .still : .unproven
    }

    /// Verified `pause`. Logic's Pause (keypad Period) is a TOGGLE, and it does not turn Play off.
    /// Measured 2026-09-27 on Logic 12 in ko: while playing, Pause freezes the playhead and leaves
    /// the Play control on, and a second Pause resumes playback. From stopped, Pause turns Play on
    /// with the playhead still. So a paused transport reads Play on, playhead still.
    ///
    /// Two things follow:
    /// - Pause is never pressed blind. The transport is read twice first; an already-paused
    ///   transport (Play on, the two positions equal) gets no keystroke.
    /// - State A is Play still on AND two playhead readings a gap apart that are equal. A mismatch
    ///   after the keystroke is NOT safe to retry: the retry is another toggle, and it resumed
    ///   playback when it was tried.
    private static func verifiedPauseResult(
        router: ChannelRouter,
        cache: StateCache,
        sleep: @escaping (UInt64) async -> Void,
        traceID: TraceID?
    ) async -> CallTool.Result {
        var extras: [String: Any] = [
            "operation": "transport.pause",
            "requested_state": "paused",
            "verify_source": "transport_state",
        ]
        // Every refusal before the keystroke has sent nothing, so it can be retried as it stands.
        func refusalBeforeWrite(_ hint: String) -> CallTool.Result {
            extras["write_attempted"] = false
            extras["safe_to_retry"] = true
            extras["human_intervention_required"] = false
            extras["human_intervention_requests"] = 0
            extras["human_dependent_transitions"] = 0
            extras["terminal"] = true
            extras["terminal_scope"] = "mcp_request_only"
            let terminalHint = hint.localizedCaseInsensitiveContains("terminated")
                ? hint : "\(hint) This MCP request terminated."
            return toolTextResult(HonestContract.encodeStateC(
                error: .readbackUnavailable,
                hint: terminalHint,
                extras: extras
            ), isError: true)
        }
        func notPlaying(_ state: TransportState) -> CallTool.Result {
            extras["write_attempted"] = false
            extras["unchanged"] = true
            // Nothing was sent because Play is off. From stopped, Logic's Pause key would turn Play on
            // with the playhead still (measured), so this answer is a choice, and it says so.
            extras["not_playing"] = true
            extras["observed_before"] = transportStateSummary(state)
            extras["observed_after"] = transportStateSummary(state)
            return toolTextResult(.success(HonestContract.encodeStateA(extras: extras)))
        }
        func terminalAfterWrite(
            _ error: HonestContract.FailureError,
            hint: String
        ) -> CallTool.Result {
            extras["safe_to_retry"] = false
            extras["terminal"] = true
            extras["terminal_scope"] = "mcp_request_only"
            extras["automatic_read_attempts_exhausted"] = true
            extras["human_intervention_required"] = false
            extras["human_intervention_requests"] = 0
            extras["human_dependent_transitions"] = 0
            return toolTextResult(HonestContract.encodeStateC(
                error: error,
                hint: hint,
                extras: extras
            ), isError: true)
        }

        guard let first = await liveTransportState(router: router, cache: cache) else {
            return refusalBeforeWrite("transport.pause terminated before the toggle because live transport state was unavailable; nothing was sent.")
        }
        if first.isPlaying == false {
            return notPlaying(first)
        }
        guard let tempo = await observedTempo(router: router) else {
            return stillnessUnmeasuredResult(
                reason: "tempo_unreadable",
                hint: "Play is on, but the tempo is not readable in the current Control Bar display mode, so the gap that tells a paused playhead from a playing one could not be sized. Nothing was sent, and the transport was not called paused or playing. To fix it, switch the Control Bar display to one that shows the tempo (for example Beats & Project, not Beats & Time).",
                extras: extras
            )
        }
        extras["observed_tempo"] = tempo
        guard let gap = pauseStillnessGapNanoseconds(tempo: tempo) else {
            return stillnessUnmeasuredResult(
                reason: "tempo_too_slow_to_measure",
                hint: "Play is on, but at this tempo a beat lasts too long for two readings within the command deadline to tell a paused playhead from a playing one. Nothing was sent.",
                extras: extras
            )
        }
        extras["stillness_gap_ms"] = Int(gap / 1_000_000)
        await sleep(gap)
        guard let second = await liveTransportState(router: router, cache: cache) else {
            return refusalBeforeWrite("transport.pause terminated before the toggle because the second live transport reading failed; nothing was sent.")
        }
        if second.isPlaying == false {
            return notPlaying(second)
        }
        guard let stillBefore = playheadStill(first, second) else {
            return refusalBeforeWrite("transport.pause is a toggle and the playhead position was not read, so a paused transport could not be told from a playing one and nothing was sent.")
        }
        if stillBefore {
            extras["write_attempted"] = false
            extras["unchanged"] = true
            extras["already_paused"] = true
            extras["observed_before"] = [transportStateSummary(first), transportStateSummary(second)]
            extras["observed_after"] = transportStateSummary(second)
            return toolTextResult(.success(HonestContract.encodeStateA(extras: extras)))
        }
        extras["observed_before"] = [transportStateSummary(first), transportStateSummary(second)]

        let writeResult = await withWriteBoundaryArmed(traceID) {
            await router.route(operation: "transport.pause")
        }
        guard writeResult.isSuccess else {
            return toolTextResult(writeResult)
        }
        extras["write_attempted"] = true
        extras["write_result"] = jsonValue(from: writeResult.message)

        await sleep(pauseSettleNanoseconds)
        let settled = await liveTransportState(router: router, cache: cache)
        await sleep(gap)
        let confirming = await liveTransportState(router: router, cache: cache)
        guard let settled, let confirming, let stillAfter = playheadStill(settled, confirming) else {
            return terminalAfterWrite(
                .readbackUnavailable,
                hint: "transport.pause was sent and its resulting state could not be read twice; the effect remains unknown and this MCP request terminated."
            )
        }
        extras["observed_after"] = [transportStateSummary(settled), transportStateSummary(confirming)]
        extras["observed_isPlaying"] = confirming.isPlaying
        extras["observed_position"] = confirming.positionReadback?.value
        if settled.isPlaying, confirming.isPlaying, stillAfter {
            return toolTextResult(.success(HonestContract.encodeStateA(extras: extras)))
        }
        return terminalAfterWrite(
            .readbackMismatch,
            hint: "transport.pause was sent, but the transport did not read as paused; the effect remains unconfirmed and this MCP request terminated."
        )
    }

    /// How long to wait after the Pause or Play key before the first reading. Measured for Pause:
    /// 0.3 s after the post the playhead already read still, twice, one second apart.
    static let pauseSettleNanoseconds: UInt64 = 300_000_000

    /// The control bar shows bar and beat only (measured: `12.4`, components bar and beat), so a
    /// playing transport can read the same position for up to one beat. Two readings can call the
    /// playhead still only when they are more than a beat apart: 1.25 beats at the observed tempo,
    /// and never under the one second the measurement used (120 BPM: 1000 ms, 60 BPM: 1250 ms,
    /// 20 BPM: 3750 ms). Above five seconds (under 15 BPM) there is no gap, and pause and play
    /// answer `tempo_too_slow_to_measure` without waiting. Five seconds keeps the two waits and the
    /// settle at 10.3 s of the 25 s command deadline, which leaves room for the reads.
    /// Play uses the same gap to tell a moving playhead from a paused one.
    static func pauseStillnessGapNanoseconds(tempo: Double) -> UInt64? {
        guard tempo.isFinite, tempo > 0 else { return nil }
        let seconds = max(1.0, 1.25 * 60.0 / tempo)
        guard seconds <= 5.0 else { return nil }
        return UInt64(seconds * 1_000_000_000)
    }

    /// The tempo the stillness gap is sized from, read in the same measurement, or nil when it was
    /// not read. A reading's own `tempo` is not used: `TransportState.tempo` keeps the model's 120
    /// default when its tempo read fails, and a gap sized from 120 during slow playback reads a
    /// moving playhead as still (#1029 review, R-02).
    static func observedTempo(router: ChannelRouter) async -> Double? {
        let result = await router.route(operation: "transport.get_tempo")
        guard result.isSuccess,
              let object = jsonValue(from: result.message) as? [String: Any],
              let tempo = object["tempo"] as? Double,
              tempo.isFinite, tempo > 0 else {
            return nil
        }
        return tempo
    }

    /// State C before any write, for pause and play: the stillness check could not be made, so
    /// nothing was sent and the transport is called neither paused nor playing. State B would say
    /// an action was attempted, and none was (round 2, R-04). The shape is the pre-write refusal's
    /// (`refusalBeforeWrite`): `readback_unavailable`, `write_attempted` false, `safe_to_retry`
    /// true, and `reason` names why (`tempo_unreadable`, `tempo_too_slow_to_measure`).
    private static func stillnessUnmeasuredResult(
        reason: String,
        hint: String,
        extras: [String: Any]
    ) -> CallTool.Result {
        var extras = extras
        extras["reason"] = reason
        extras["write_attempted"] = false
        extras["safe_to_retry"] = true
        extras["terminal"] = true
        extras["terminal_scope"] = "mcp_request_only"
        extras["human_intervention_required"] = false
        extras["human_intervention_requests"] = 0
        extras["human_dependent_transitions"] = 0
        let terminalHint = hint.localizedCaseInsensitiveContains("terminated")
            ? hint : "\(hint) This MCP request terminated."
        return toolTextResult(
            HonestContract.encodeStateC(
                error: .readbackUnavailable,
                hint: terminalHint,
                extras: extras
            ),
            isError: true
        )
    }

    /// Whether two readings show the same playhead. nil when either position was not read from
    /// Logic: the model's default `1.1.1.1` is not a reading, and two defaults would compare equal.
    static func playheadStill(_ first: TransportState, _ second: TransportState) -> Bool? {
        guard let a = first.positionReadback, !a.observedComponents.isEmpty,
              let b = second.positionReadback, !b.observedComponents.isEmpty else {
            return nil
        }
        return a.value == b.value
    }

    /// Verified `play`. A paused transport reads Play ON with the playhead still (measured
    /// 2026-09-27 on Logic 12 in ko), so Play on alone is not "playing": already playing means Play
    /// on AND the playhead moving, told apart with pause's gap and `playheadStill`.
    ///
    /// - Play off, or the transport unreadable: the verified play path, unchanged.
    /// - Play on and moving: already playing, State A, nothing sent.
    /// - Play on and still: paused. The Accessibility Play control already reads on and would do
    ///   nothing, so Logic's Play key (keypad Enter, measured to resume a paused transport) is sent
    ///   through `transport.resume`, and State A needs Play on with two playhead readings that
    ///   differ. A mismatch after the key is not safe to retry, as for pause.
    ///
    /// `observed_after` stays one reading, the later one, because the play oracle reads
    /// `observed_after.isPlaying`.
    private static func verifiedPlayResult(
        router: ChannelRouter,
        sleep: @escaping (UInt64) async -> Void,
        traceID: TraceID?
    ) async -> CallTool.Result {
        guard let first = await readTransportState(router: router) else {
            return stateUnreadBeforeWrite("transport.play")
        }
        guard first.isPlaying else {
            return await routeAndVerifyTransportCommand(
                action: .play, beforeState: first, router: router, sleep: sleep, traceID: traceID
            )
        }
        var extras: [String: Any] = [
            "operation": "transport.play",
            "verify_source": "transport_state",
        ]
        func refusalBeforeWrite(_ hint: String) -> CallTool.Result {
            extras["write_attempted"] = false
            extras["safe_to_retry"] = true
            extras["human_intervention_required"] = false
            extras["human_intervention_requests"] = 0
            extras["human_dependent_transitions"] = 0
            extras["terminal"] = true
            extras["terminal_scope"] = "mcp_request_only"
            let terminalHint = hint.localizedCaseInsensitiveContains("terminated")
                ? hint : "\(hint) This MCP request terminated."
            return toolTextResult(HonestContract.encodeStateC(
                error: .readbackUnavailable,
                hint: terminalHint,
                extras: extras
            ), isError: true)
        }
        func terminalAfterWrite(
            _ error: HonestContract.FailureError,
            hint: String
        ) -> CallTool.Result {
            extras["safe_to_retry"] = false
            extras["terminal"] = true
            extras["terminal_scope"] = "mcp_request_only"
            extras["automatic_read_attempts_exhausted"] = true
            extras["human_intervention_required"] = false
            extras["human_intervention_requests"] = 0
            extras["human_dependent_transitions"] = 0
            return toolTextResult(HonestContract.encodeStateC(
                error: error,
                hint: hint,
                extras: extras
            ), isError: true)
        }
        guard let tempo = await observedTempo(router: router) else {
            return stillnessUnmeasuredResult(
                reason: "tempo_unreadable",
                hint: "Play is on, but the tempo is not readable in the current Control Bar display mode, so the gap that tells a moving playhead from a paused one could not be sized. Nothing was sent, and the transport was not called paused or playing. To fix it, switch the Control Bar display to one that shows the tempo (for example Beats & Project, not Beats & Time).",
                extras: extras
            )
        }
        extras["observed_tempo"] = tempo
        guard let gap = pauseStillnessGapNanoseconds(tempo: tempo) else {
            return stillnessUnmeasuredResult(
                reason: "tempo_too_slow_to_measure",
                hint: "Play is on, but at this tempo a beat lasts too long for two readings within the command deadline to tell a moving playhead from a paused one. Nothing was sent.",
                extras: extras
            )
        }
        extras["stillness_gap_ms"] = Int(gap / 1_000_000)
        await sleep(gap)
        guard let second = await readTransportState(router: router) else {
            return refusalBeforeWrite("transport.play terminated before resume because the second live transport reading failed; no transport command was sent.")
        }
        if second.isPlaying == false {
            return await routeAndVerifyTransportCommand(
                action: .play, beforeState: second, router: router, sleep: sleep, traceID: traceID
            )
        }
        guard let stillBefore = playheadStill(first, second) else {
            return refusalBeforeWrite("Play is on, but the playhead position was not read, so a paused transport could not be told from a playing one and nothing was sent.")
        }
        extras["observed_before"] = [transportStateSummary(first), transportStateSummary(second)]
        if stillBefore == false {
            extras["write_attempted"] = false
            extras["unchanged"] = true
            extras["already_playing"] = true
            extras["observed_after"] = transportStateSummary(second)
            return toolTextResult(.success(HonestContract.encodeStateA(extras: extras)))
        }
        extras["resumed_from_pause"] = true
        let writeResult = await withWriteBoundaryArmed(traceID) {
            await router.route(operation: "transport.resume")
        }
        guard writeResult.isSuccess else {
            return toolTextResult(writeResult)
        }
        extras["write_attempted"] = true
        extras["write_result"] = jsonValue(from: writeResult.message)
        await sleep(pauseSettleNanoseconds)
        let settled = await readTransportState(router: router)
        await sleep(gap)
        let confirming = await readTransportState(router: router)
        guard let settled, let confirming, let stillAfter = playheadStill(settled, confirming) else {
            return terminalAfterWrite(
                .readbackUnavailable,
                hint: "The play key was sent to a paused transport and its resulting state could not be read twice; the effect remains unknown and this MCP request terminated."
            )
        }
        extras["observed_settled"] = transportStateSummary(settled)
        extras["observed_after"] = transportStateSummary(confirming)
        if settled.isPlaying, confirming.isPlaying, stillAfter == false {
            return toolTextResult(.success(HonestContract.encodeStateA(extras: extras)))
        }
        return terminalAfterWrite(
            .readbackMismatch,
            hint: "The play key was sent to a paused transport, but the playhead did not move with Play on; the effect remains unconfirmed and this MCP request terminated."
        )
    }

    private static func stopReadbackUnavailableExtras(
        cachedState: TransportState,
        refreshError: String?
    ) -> [String: Any] {
        [
            "operation": "transport.stop",
            "requested_state": "stopped",
            "verify_source": "cache_only",
            "cached_source": cachedState.lastUpdated > .distantPast ? "cache" : "default",
            "cache_age_sec": cacheAgeExtra(for: cachedState),
            "refresh_error": refreshError ?? "live_transport_read_failed",
            "safe_to_retry": true,
        ]
    }

    private static func stopObservedExtras(
        for state: TransportState,
        pollAttempts: Int,
        writePayload: Any
    ) -> [String: Any] {
        var extras: [String: Any] = [
            "operation": "transport.stop",
            "requested_state": "stopped",
            "verify_source": "ax_transport_state",
            "write_attempted": true,
            "poll_attempts": pollAttempts,
            "observed_isPlaying": state.isPlaying,
            "observed_isRecording": state.isRecording,
            "write_result": writePayload,
        ]
        extras["observed_position"] = state.positionReadback?.value
        extras["observed_time_position"] = state.timePosition
        return extras
    }

    private static func cacheAgeExtra(for state: TransportState) -> Any {
        guard state.lastUpdated > .distantPast else {
            return NSNull()
        }
        return max(0, Date().timeIntervalSince(state.lastUpdated))
    }

    /// Accept "bar.beat.sub.tick" (each positive) or "HH:MM:SS:FF" (with
    /// each field within its canonical range). Anything else — including
    /// empty string and malformed tokens like "99:99:99:99" — is rejected.
    static func isValidPositionString(_ s: String) -> Bool {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return false }

        // Bar/beat format.
        let dots = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        if dots.count == 4 {
            guard let bar = Int(dots[0]), (1...maxGotoBar).contains(bar),
                  let beat = Int(dots[1]), (1...16).contains(beat),
                  let sub = Int(dots[2]), (1...16).contains(sub),
                  let tick = Int(dots[3]), (1...999).contains(tick) else {
                return false
            }
            return true
        }

        // SMPTE format.
        let colons = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        if colons.count == 4 {
            guard let h = Int(colons[0]), (0...23).contains(h),
                  let m = Int(colons[1]), (0...59).contains(m),
                  let sec = Int(colons[2]), (0...59).contains(sec),
                  let f = Int(colons[3]), (0...99).contains(f) else {
                return false
            }
            return true
        }

        return false
    }

    /// A Go To Position receipt has two distinct truthful success shapes:
    ///
    /// * a no-op, where a complete pre-write AX read already matched the request and no global
    ///   dialog/input path was entered; or
    /// * an observed movement, where complete pre- and post-write AX reads differ and the latter
    ///   lands on the request.
    ///
    /// A post-write match alone is never enough: it can predate this request.
    static func handleGotoPosition(
        requestedPosition: String,
        router: ChannelRouter,
        cache: StateCache,
        traceID: TraceID?,
        markerSource: PositionSource? = nil
    ) async -> CallTool.Result {
        guard let beforeTransport = await liveTransportState(router: router, cache: cache, retrySeekBaseline: true) else {
            return toolStateCResult(
                .readbackUnavailable,
                hint: "Could not read the live transport before moving the playhead. No seek was sent.",
                extras: [
                    "operation": "transport.goto_position", "requested": requestedPosition,
                    "pre_write_readback": "transport_unavailable", "verification_source": "transport_state",
                    "write_attempted": false, "safe_to_retry": true,
                ]
            )
        }
        if let unchanged = gotoPositionUnchangedResult(
            requestedPosition: requestedPosition,
            beforeTransport: beforeTransport
        ) { return unchanged }

        var result = await withWriteBoundaryArmed(traceID) {
            await router.route(
                operation: "transport.goto_position",
                params: ["position": requestedPosition]
            )
        }
        if let markerSource, !markerSource.isCanonical {
            let merged = NavigateDispatcher.mergeMarkerUncertainty(into: result.message, source: markerSource)
            result = result.isSuccess ? .success(merged) : .error(merged)
        }
        return await finalizeGotoPositionResult(
            result,
            requestedPosition: requestedPosition,
            beforeTransport: beforeTransport,
            router: router,
            cache: cache
        )
    }

    static func gotoPositionUnchangedResult(
        requestedPosition: String,
        beforeTransport: TransportState?
    ) -> CallTool.Result? {
        guard let beforePosition = completeObservedMusicalPosition(
            from: beforeTransport,
            matching: requestedPosition
        ) else { return nil }

        // This is deliberately an idempotent State A, not a claimed write effect. The complete AX
        // pre-read established that the requested state already held, so callers avoid opening a
        // global-input dialog and see the no-write boundary explicitly.
        return toolTextResult(HonestContract.encodeStateA(extras: [
            "operation": "transport.goto_position",
            "requested": requestedPosition,
            "observed": beforePosition.value,
            "observed_position_components": beforePosition.observedComponents.map(\.rawValue),
            "unobserved_position_components": [],
            "verification_source": "transport_state",
            "write_attempted": false,
            "unchanged": true,
        ]))
    }

    static func completeObservedMusicalPosition(
        from transport: TransportState?,
        matching requestedPosition: String
    ) -> TransportPositionReadback? {
        guard !requestedPosition.contains(":"),
              let readback = transport?.positionReadback,
              Set(readback.observedComponents) == Set(TransportPositionComponent.allCases),
              readback.value == requestedPosition
        else { return nil }
        return readback
    }

    static func completeObservedMusicalPosition(
        _ transport: TransportState?
    ) -> TransportPositionReadback? {
        guard let readback = transport?.positionReadback,
              Set(readback.observedComponents) == Set(TransportPositionComponent.allCases)
        else { return nil }
        return readback
    }

    private static var canRecoverSeek: Bool {
        guard !Task.isCancelled else { return false }
        guard let context = OperationTraceContext.current else { return true }
        return !context.cancellationRequested() && context.ownsGate()
            && (context.deadline.map { ContinuousClock.now < $0 } ?? true)
    }

    static func finalizeGotoPositionResult(
        _ result: ChannelResult,
        requestedPosition: String,
        beforeTransport: TransportState?,
        router: ChannelRouter,
        cache: StateCache,
        requireAllComponents: Bool = false
    ) async -> CallTool.Result {
        guard result.isSuccess else {
            return toolTextResult(result)
        }
        // No route-level State A is sufficient by itself for a seek. A future channel may observe
        // its own actuator, but its receipt can still coincide with a playhead that was already at
        // the requested position; this common finalizer owns the cross-route effect requirement.
        guard channelResultIsUnverified(result) || channelResultIsVerified(result) else {
            return toolTextResult(result)
        }
        guard var observedTransport = await liveTransportState(router: router, cache: cache) else {
            // `post_write_readback` is additive evidence that THIS read, the one after the write,
            // is what failed. A failed pre-write read with a good post-write read takes the path
            // below and never carries it.
            return toolTextResult(
                HonestContract.addExtras(
                    ["verification_source": "transport_state", "post_write_readback": "unavailable",
                     "recovery_skipped": "post_write_readback_unavailable"],
                    into: result.message
                ),
                isError: true
            )
        }

        var extras = honestContractExtras(from: result.message)
        func cleanSubmission(_ fields: [String: Any]) -> Bool {
            fields["dialog_submission_attempted"] as? Bool == true &&
                fields["dialog_cleanup"] as? String == "closed" &&
                fields["dialog_input_target"] as? String != "unknown" &&
                fields["fallback_unsafe"] as? Bool != true &&
                fields["write_attempted_indeterminate"] as? Bool != true
        }
        // A closed dialog can precede the LCD update. Two matching samples
        // settle a late arrival. Only *all* identical misses can authorize Play.
        func settled(_ state: TransportState) async -> (state: TransportState, stableMiss: Bool) {
            guard !state.isPlaying, !state.isRecording, let initial = state.positionReadback,
                  musicalPrefixMatch(initial, requested: requestedPosition) == false else { return (state, false) }
            var matching = false
            for _ in 0..<4 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled, let next = await liveTransportState(router: router, cache: cache),
                      !next.isPlaying, !next.isRecording, let read = next.positionReadback,
                      read.observedComponents == initial.observedComponents else { return (state, false) }
                if musicalPrefixMatch(read, requested: requestedPosition) == true {
                    if matching { return (next, false) }
                    matching = true
                } else if read != initial || matching {
                    return (state, false)
                }
            }
            return (state, !matching)
        }

        enum Recovery {
            case skip(String)
            case play(TransportState)
        }
        func recovery(_ initial: TransportPositionReadback, stableMiss: Bool) async -> Recovery {
            // Record-sequence preparation shares this verifier and must never start playback.
            guard !requireAllComponents else { return .skip("exact_position_required") }
            guard canRecoverSeek else { return .skip("cancelled") }
            guard !observedTransport.isRecording else { return .skip("recording") }
            guard !observedTransport.isPlaying else { return .skip("playing") }
            guard musicalPrefixMatch(observedTransport.positionReadback, requested: requestedPosition) == false else {
                return .skip("no_displayed_miss")
            }
            guard stableMiss else { return .skip("landing_unstable") }
            guard !(await router.windState.isActive()) else { return .skip("wind_active") }
            guard let observer = await router.channel(.accessibility) as? any GotoPlaybackObserver else {
                return .skip("observer_unavailable")
            }
            let evidence = await observer.gotoPlaybackEvidence()
            guard canRecoverSeek else { return .skip("cancelled") }
            if let reason = evidence.skipReason(initial, requested: requestedPosition) { return .skip(reason) }
            guard let fresh = await liveTransportState(router: router, cache: cache) else {
                return .skip("transport_unavailable")
            }
            guard !fresh.isRecording else { return .skip("recording") }
            guard !fresh.isPlaying else { return .skip("playing") }
            guard fresh.positionReadback == initial else { return .skip("landing_unstable") }
            guard canRecoverSeek else { return .skip("cancelled") }
            return .play(fresh)
        }

        if !cleanSubmission(extras) {
            extras["recovery_skipped"] = "dialog_submission_unconfirmed"
        } else if beforeTransport?.isRecording == true {
            extras["recovery_skipped"] = "recording_before"
        } else if beforeTransport?.isPlaying == true {
            extras["recovery_skipped"] = "playing_before"
        } else if musicalPrefixMatch(beforeTransport?.positionReadback, requested: requestedPosition) != false {
            extras["recovery_skipped"] = "no_distinct_start_position"
        } else if let initial = observedTransport.positionReadback {
            let landing = await settled(observedTransport)
            observedTransport = landing.state
            if observedTransport.positionReadback != initial { extras["first_observed"] = initial.value }
            switch await recovery(initial, stableMiss: landing.stableMiss) {
            case .skip(let reason):
                extras["recovery_skipped"] = reason
            case .play(let fresh):
                extras["first_observed"] = initial.value
                extras["requested"] = requestedPosition
                extras["safe_to_retry"] = false
                func failed(_ stage: String) -> CallTool.Result {
                    extras["recovery_failed"] = stage
                    return toolTextResult(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras),
                                          isError: true)
                }
                // The same verified Play path used for an observed stopped
                // transport. Do not enter the pause/resume or recording paths.
                let play = await routeAndVerifyTransportCommand(action: .play, beforeState: fresh,
                    router: router, sleep: { try? await Task.sleep(nanoseconds: $0) }, traceID: nil)
                let played = toolResultIsVerified(play)
                let afterPlay = play.structuredContent?.objectValue?["observed_after"]?.objectValue
                let playingOnly = played && afterPlay?["isRecording"]?.boolValue == false
                if playingOnly && canRecoverSeek { try? await Task.sleep(for: .milliseconds(500)) }
                // A failed Play receipt can still mean the press landed. Always
                // finish Stop, even if the caller went away during playback.
                let stopped = await Task {
                    await verifiedStopResult(router: router, cache: cache,
                        sleep: { try? await Task.sleep(nanoseconds: $0) }, traceID: nil,
                        windState: router.windState, now: { .now })
                }.value
                extras["recovery_playback"] = played ? "play started" : "play attempted"
                extras["recovery_stop_verified"] = toolResultIsVerified(stopped)
                guard toolResultIsVerified(stopped) else { return failed("stop") }
                guard playingOnly else { return failed("play") }
                extras["recovery_playback"] = "played briefly"
                guard canRecoverSeek else { return failed("cancelled") }
                // Bypass the unchanged-position shortcut: playback itself may
                // have reached the target beat without landing on its start.
                let retry = await withWriteBoundaryArmed(nil) {
                    await router.route(operation: "transport.goto_position", params: ["position": requestedPosition])
                }
                extras["goto_attempts"] = 2
                let receipt = honestContractExtras(from: retry.message)
                extras["retry_dialog_cleanup"] = receipt["dialog_cleanup"] ?? "unobserved"
                guard channelResultIsVerified(retry) || channelResultIsUnverified(retry),
                      cleanSubmission(receipt) else { return failed("second_submission") }
                guard let second = await liveTransportState(router: router, cache: cache),
                      !second.isPlaying, !second.isRecording,
                      second.positionReadback?.observedComponents == initial.observedComponents else {
                    return failed("second_read")
                }
                observedTransport = await settled(second).state
                if musicalPrefixMatch(observedTransport.positionReadback, requested: requestedPosition) == true {
                    extras["wind_offset_cleared"] = "played briefly"
                }
            }
        } else {
            extras["recovery_skipped"] = "position_unavailable"
        }
        // #105: drop any channel-level "keystroke sent; not read back" note —
        // this finalize step IS the authoritative read-back, so carrying that
        // note forward would contradict the verified verdict below.
        extras.removeValue(forKey: "note")
        extras["verification_source"] = "transport_state"
        extras["requested"] = requestedPosition
        // `position` and `timePosition` have display defaults. Only a position readback may name
        // an observed landing in this receipt; otherwise `observed` would falsely report the
        // model's `1.1.1.1` default as an AX read.
        if let positionReadback = observedTransport.positionReadback {
            extras["observed"] = positionReadback.value
            extras["observed_time_position"] = observedTransport.timePosition
        }
        if let beforePositionReadback = beforeTransport?.positionReadback {
            extras["observed_before"] = beforePositionReadback.value
            extras["observed_before_position_components"] = beforePositionReadback.observedComponents.map(\.rawValue)
        } else {
            extras["pre_write_readback"] = beforeTransport == nil ? "transport_unavailable" : "position_unavailable"
        }

        // A matching playhead cannot independently verify this request when the dialog channel
        // says its global input target or write boundary was indeterminate. The position remains
        // useful readback evidence, but it is not proof that this call performed the write.
        let channelVerificationWithheld: String? =
            (extras["dialog_input_target"] as? String) == "unknown" ? "dialog_input_target" :
            (extras["fallback_unsafe"] as? Bool) == true ? "fallback_unsafe" :
            (extras["write_attempted_indeterminate"] as? Bool) == true
                ? "write_attempted_indeterminate" : nil

        let requestedMusicalComponents: [TransportPositionComponent] = requestedPosition.contains(":")
            ? []
            : TransportPositionComponent.allCases
        let observedMusicalComponents = observedTransport.positionReadback?.observedComponents ?? []
        let unobservedMusicalComponents = requestedMusicalComponents.filter {
            !observedMusicalComponents.contains($0)
        }
        if !requestedPosition.contains(":") {
            extras["observed_position_components"] = observedMusicalComponents.map(\.rawValue)
            extras["unobserved_position_components"] = unobservedMusicalComponents.map(\.rawValue)
        }

        // #1601: the control bar's display mode decides how many components Logic shows. The
        // default Beats & Project display shows bar and beat only, so a four-component request
        // can never be read back whole there. Compare at the precision the display has, and say
        // which components were not compared. The display mode is never switched here.
        let beforePrefix = musicalPrefixMatch(beforeTransport?.positionReadback, requested: requestedPosition)
        let afterPrefix = musicalPrefixMatch(observedTransport.positionReadback, requested: requestedPosition)
        // The components past the readable prefix are compared by nothing, so only a request
        // that leaves them at the 1 that a beat boundary has can be called verified; any other
        // sub-beat request is State B at the precision Logic's display cannot show.
        let unreadableRequestedBeyondDefault = unobservedMusicalComponents.contains { component in
            guard let value = requestedComponentValue(requestedPosition, component) else { return true }
            return value != 1
        }
        let observedEffect = !requestedPosition.contains(":")
            && beforePrefix == false && afterPrefix == true
        let verificationWithheld = channelVerificationWithheld
            ?? (afterPrefix == true && !observedEffect ? "observed_effect_unavailable" : nil)
        if let verificationWithheld {
            extras["verification_withheld"] = verificationWithheld
        }
        if !unobservedMusicalComponents.isEmpty {
            extras["verified_precision"] = observedMusicalComponents.map(\.rawValue).joined(separator: ".")
        }

        // A matching post-write value is a landing observation, not evidence that this invocation
        // moved the playhead. State A needs a readable pre-write position that differs from the
        // request and a post-write one that equals it, at the precision the display shows.
        // record_sequence imports at the playhead, so it accepts only a tick-exact reading (#1420).
        if verificationWithheld == nil, observedEffect, !unreadableRequestedBeyondDefault,
           !(requireAllComponents && !unobservedMusicalComponents.isEmpty) {
            extras.removeValue(forKey: "recovery_skipped")
            return toolTextResult(HonestContract.encodeStateA(extras: extras))
        }

        // A readable position that differs from the request is a mismatch; anything else could
        // not be compared. Both stay State B: the write was issued and is not confirmed.
        let reason: HonestContract.UncertainReason =
            verificationWithheld == nil && afterPrefix == false && !requestedPosition.contains(":")
                ? .readbackMismatch : .readbackUnavailable
        return toolTextResult(
            HonestContract.encodeStateB(reason: reason, extras: extras),
            isError: true
        )
    }

    /// nil: nothing readable to compare. Otherwise whether the components the readback shows
    /// (a leading prefix of bar, beat, subdivision, tick) equal the same components of the request.
    static func musicalPrefixMatch(
        _ readback: TransportPositionReadback?,
        requested: String
    ) -> Bool? {
        guard !requested.contains(":"), let readback, !readback.observedComponents.isEmpty
        else { return nil }
        let want = requested.split(separator: ".", omittingEmptySubsequences: false)
        let have = readback.value.split(separator: ".", omittingEmptySubsequences: false)
        let count = readback.observedComponents.count
        guard want.count == 4, have.count >= count else { return nil }
        return Array(want.prefix(count)) == Array(have.prefix(count))
    }

    private static func requestedComponentValue(
        _ requested: String,
        _ component: TransportPositionComponent
    ) -> Int? {
        let parts = requested.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, let index = TransportPositionComponent.allCases.firstIndex(of: component)
        else { return nil }
        return Int(parts[index])
    }

    private static func finalizeToggleResult(
        _ result: ChannelResult,
        beforeTransport: TransportState?,
        observed: (TransportState) -> Bool?,
        router: ChannelRouter,
        cache: StateCache,
        sleep: (UInt64) async -> Void
    ) async -> CallTool.Result {
        let failed = failedAfterWrite(result)
        guard failed || channelResultIsUnverified(result) else {
            return toolTextResult(result)
        }
        let previous = beforeTransport.flatMap(observed)
        var after: Bool?
        for pause in Self.verifyPollSleepNanoseconds {
            // A later reading that fails does not take back an earlier one.
            after = await liveTransportState(router: router, cache: cache).flatMap(observed) ?? after
            if previous == nil || (after != nil && after != previous) { break }
            await sleep(pause)
        }
        if failed, previous == nil || after == nil || after == previous { return toolTextResult(result) }
        guard let previousEnabled = previous, let observedEnabled = after else {
            return toolTextResult(
                HonestContract.addExtras(
                    ["verification_source": "transport_state"],
                    into: result.message
                ),
                isError: true
            )
        }

        // What the failed press answered was true when it was read, not any more, so it stands apart.
        var extras: [String: Any] = failed
            ? ["write_attempted": true, "write_result": jsonValue(from: result.message)]
            : honestContractExtras(from: result.message)
        extras["verification_source"] = "transport_state"
        extras["previous_enabled"] = previousEnabled
        extras["requested_enabled"] = !previousEnabled
        extras["observed_enabled"] = observedEnabled

        if previousEnabled != observedEnabled {
            return toolTextResult(HonestContract.encodeStateA(extras: extras))
        }

        return toolTextResult(
            HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras),
            isError: true
        )
    }

    static func liveTransportState(
        router: ChannelRouter,
        cache: StateCache,
        retrySeekBaseline: Bool = false
    ) async -> TransportState? {
        // A seek gets one more live sample if the first failed, was superseded,
        // or lacked a position. Never retry the write or substitute cached state.
        if retrySeekBaseline {
            let first = await liveTransportState(router: router, cache: cache)
            if first?.positionReadback != nil || Task.isCancelled { return first }
        }
        let version = await cache.currentVersion(for: .transport)
        let readback = await router.route(operation: "transport.get_state")
        guard readback.isSuccess,
              let transport = decodeJSONValue(TransportState.self, from: readback.message),
              await cache.updateTransport(transport, ifCurrent: version) else {
            return nil
        }
        return transport
    }

    private enum VerifiedTransportAction: String {
        case play
        case record

        var operation: String { "transport.\(rawValue)" }

        func matches(_ state: TransportState) -> Bool {
            switch self {
            case .play:
                return state.isPlaying
            case .record:
                return state.isPlaying && state.isRecording
            }
        }
    }

    private static func handleVerifiedTransportCommand(
        action: VerifiedTransportAction,
        router: ChannelRouter,
        sleep: @escaping (UInt64) async -> Void,
        traceID: TraceID?
    ) async -> CallTool.Result {
        guard let beforeState = await readTransportState(router: router) else {
            return stateUnreadBeforeWrite(action.operation)
        }
        if action.matches(beforeState) {
            return toolTextResult(.success(HonestContract.encodeStateA(
                extras: [
                    "operation": action.operation,
                    "verify_source": "transport_state",
                    "write_attempted": false,
                    "unchanged": true,
                    "observed_before": transportStateSummary(beforeState),
                    "observed_after": transportStateSummary(beforeState)
                ]
            )))
        }
        return await routeAndVerifyTransportCommand(
            action: action,
            beforeState: beforeState,
            router: router,
            sleep: sleep,
            traceID: traceID
        )
    }

    // Logic can already report Recording during the count-in (9.1 → 8.1
    // on the Korean fixture). Reacquire the header through that first bar.
    static func recordArmEvidence(
        before: AccessibilityChannel.ArmRead,
        read: () async -> AccessibilityChannel.ArmRead,
        sleep: (UInt64) async -> Void
    ) async -> [String: Any] {
        func missing(_ phase: String, _ reason: String, _ polls: Int) -> [String: Any] {
            ["record_arm_note": "record arm not readable", "record_arm_phase": phase,
             "record_arm_reason": reason, "record_arm_polls": polls]
        }
        switch before {
        case .unavailable(let reason): return missing("before", reason, 0)
        case .observed(let original):
            let deadline = ContinuousClock.now.advanced(by: .seconds(4))
            for poll in 1...31 {
                if poll > 1 { await sleep(100_000_000) }
                guard !Task.isCancelled else { return missing("after", "cancelled", poll - 1) }
                let sample = await read()
                let last = poll == 31 || ContinuousClock.now >= deadline
                switch sample {
                case .unavailable(let reason):
                    if last || reason == "selection_not_exclusive" { return missing("after", reason, poll) }
                case .observed(let current):
                    guard original.index == current.index, original.document.utf8.elementsEqual(current.document.utf8)
                    else { return missing("after", "selection_or_document_changed", poll) }
                    if current.armed != original.armed || original.armed || last {
                        return ["record_arm_polls": poll,
                                "observed_record_arm": ["track": original.index, "before": original.armed,
                                                        "after": current.armed] as [String: Any]]
                    }
                }
            }
            return missing("after", "timeout", 31)
        }
    }

    /// The write half of `handleVerifiedTransportCommand`: route the action, then poll until the
    /// transport matches it. `beforeState` is the reading the caller already took, so no second
    /// pre-read consumes a reading the caller did not intend.
    private static func routeAndVerifyTransportCommand(
        action: VerifiedTransportAction,
        beforeState: TransportState?,
        router: ChannelRouter,
        sleep: @escaping (UInt64) async -> Void,
        traceID: TraceID?
    ) async -> CallTool.Result {
        let observer = action == .record ? await router.channel(.accessibility) as? AccessibilityChannel : nil
        var armBefore = await observer?.observedArm()
        if let observer {
            for _ in 0..<2 {
                guard case .some(.unavailable(let reason)) = armBefore, reason != "selection_not_exclusive" else { break }
                await sleep(50_000_000)
                armBefore = await observer.observedArm()
            }
        }
        let writeResult = await withWriteBoundaryArmed(traceID) {
            await router.route(operation: action.operation)
        }
        let writePayload = jsonValue(from: writeResult.message)
        var attempts = 0
        var afterState: TransportState?
        for attempt in 0..<12 {
            attempts += 1
            if let observed = await readTransportState(router: router) {
                afterState = observed
                if action.matches(observed) {
                    var extras: [String: Any] = [
                        "operation": action.operation,
                        "verify_source": "transport_state",
                        "write_attempted": true,
                        "poll_attempts": attempts,
                        "observed_after": transportStateSummary(observed),
                        "write_result": writePayload
                    ]
                    if let beforeState {
                        extras["observed_before"] = transportStateSummary(beforeState)
                    }
                    if action == .record {
                        extras["recording_note"] = recordingLeftBehind
                        let evidence = await recordArmEvidence(before: armBefore ?? .unavailable("observer"),
                            read: { await observer?.observedArm() ?? .unavailable("observer") }, sleep: sleep)
                        extras.merge(evidence) { _, new in new }
                    }
                    if !writeResult.isSuccess {
                        extras["write_result_error"] = writeResult.message
                    }
                    return toolTextResult(.success(HonestContract.encodeStateA(extras: extras)))
                }
            }
            await sleep(Self.verifyPollSleepNanoseconds[attempt])
        }

        guard writeResult.isSuccess else {
            return toolTextResult(writeResult)
        }

        var extras: [String: Any] = [
            "operation": action.operation,
            "verify_source": "transport_state",
            "write_attempted": true,
            "poll_attempts": attempts,
            "write_result": writePayload
        ]
        if let beforeState {
            extras["observed_before"] = transportStateSummary(beforeState)
        }
        extras["safe_to_retry"] = false
        extras["terminal"] = true
        extras["terminal_scope"] = "mcp_request_only"
        extras["automatic_read_attempts_exhausted"] = true
        extras["human_intervention_required"] = false
        extras["human_intervention_requests"] = 0
        extras["human_dependent_transitions"] = 0
        if let afterState {
            extras["observed_after"] = transportStateSummary(afterState)
            extras["hint"] = "\(action.operation) was sent, but the transport did not reach the requested state after 12 automatic readback attempts; the effect remains unconfirmed and this MCP request terminated."
            return toolTextResult(HonestContract.encodeStateB(
                reason: .readbackMismatch,
                extras: extras
            ), isError: true)
        }
        extras["hint"] = "\(action.operation) was sent and its resulting state could not be read in 12 automatic attempts; the effect remains unknown and this MCP request terminated."
        return toolTextResult(HonestContract.encodeStateB(
            reason: .readbackUnavailable,
            extras: extras
        ), isError: true)
    }

    /// Stop on a stopped transport moves the playhead to the start, Record on a recording one ends
    /// it, and Play on a playing one restarts it. Without the state none of them is sent.
    private static func stateUnreadBeforeWrite(_ operation: String) -> CallTool.Result {
        toolTextResult(HonestContract.encodeStateC(
            error: .readbackUnavailable,
            hint: "\(operation) sent nothing: whether Logic is playing or recording could not be read. This MCP request terminated.",
            extras: [
                "operation": operation,
                "write_attempted": false,
                "safe_to_retry": true,
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
            ]
        ), isError: true)
    }

    private static func readTransportState(router: ChannelRouter) async -> TransportState? {
        decodeTransportReading(await router.route(operation: "transport.get_state"))
    }

    private static func isUnanswered(_ result: ChannelResult) -> Bool {
        !result.isSuccess && HonestContract.stateCErrorCode(result.message) == HonestContract.FailureError.axUnresponsive.rawValue
    }

    private static func decodeTransportReading(_ result: ChannelResult) -> TransportState? {
        guard result.isSuccess,
              let dict = jsonValue(from: result.message) as? [String: Any] else {
            return nil
        }
        var state = TransportState()
        if let isPlaying = dict["isPlaying"] as? Bool { state.isPlaying = isPlaying }
        if let isRecording = dict["isRecording"] as? Bool { state.isRecording = isRecording }
        if let isCycleEnabled = dict["isCycleEnabled"] as? Bool { state.isCycleEnabled = isCycleEnabled }
        if let isMetronomeEnabled = dict["isMetronomeEnabled"] as? Bool { state.isMetronomeEnabled = isMetronomeEnabled }
        if let raw = dict["tempo"], let tempo = JSONInspector.number(of: raw) {
            state.tempo = tempo
            state.observedTempo = tempo
        }
        if let position = dict["position"] as? String { state.position = position }
        if let readback = dict["positionReadback"] as? [String: Any],
           let data = try? JSONSerialization.data(withJSONObject: readback) {
            state.positionReadback = try? JSONDecoder().decode(TransportPositionReadback.self, from: data)
        }
        if let timePosition = dict["timePosition"] as? String { state.timePosition = timePosition }
        return state
    }

    private static func transportStateSummary(_ state: TransportState) -> [String: Any] {
        var summary: [String: Any] = ["isPlaying": state.isPlaying, "isRecording": state.isRecording]
        summary["position"] = state.positionReadback?.value
        summary["tempo"] = state.observedTempo
        return summary
    }

    private static func jsonValue(from text: String) -> Any {
        guard let data = text.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) else {
            return text
        }
        return value
    }
}

/// #1692: whether a continuous wind this process started may still be running. Logic shows the wind
/// with Play off, so the transport read cannot see it; stop reads this flag to decide to write.
actor TransportWindState {
    private var active = false
    func started() { active = true }
    func isActive() -> Bool { active }
    /// Only a stop verified by two still, stopped readbacks clears it.
    func clear() { active = false }
}

