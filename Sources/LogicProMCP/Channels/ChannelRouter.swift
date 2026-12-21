import CoreFoundation
import Foundation

/// Routes tool operations to the appropriate channel with fallback chains.
///
/// Each tool operation has a primary channel and optional fallbacks.
/// If the primary channel fails or is unavailable, the router tries
/// each fallback in order.
actor ChannelRouter {
    /// #1084: project only typed ownership facts from this channel attempt. Never stringify an
    /// arbitrary extras dictionary, hint, title, path or AX error into the operation trace.
    static func frontmostTraceAttributes(from message: String) -> [String: String] {
        guard let data = message.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        var attributes: [String: String] = [:]
        if let raw = object["frontmost_preparation"] as? String,
           let preparation = FrontmostGate.Preparation(rawValue: raw) {
            attributes["frontmost_preparation"] = preparation.rawValue
        }
        guard let observation = object["frontmost_observation"] as? [String: Any] else { return attributes }
        if let raw = observation["reason"] as? String,
           let reason = ProcessUtils.KeyboardOwnershipObservation.Reason(rawValue: raw) {
            attributes["frontmost_reason"] = reason.rawValue
        }
        if let raw = observation["focus_read"] as? String,
           let focus = ProcessUtils.KeyboardOwnershipObservation.FocusRead(rawValue: raw) {
            attributes["frontmost_focus_read"] = focus.rawValue
        }
        for (source, target) in [
            ("keyboard_owner_pid", "frontmost_keyboard_owner_pid"),
            ("focused_application_pid", "frontmost_focused_application_pid"),
        ] {
            if let value = diagnosticInteger(observation[source]), (1...Int(Int32.max)).contains(value) {
                attributes[target] = String(value)
            }
        }
        if let layer = diagnosticInteger(observation["keyboard_window_layer"]),
           layer == 0 || layer == LogicOnScreenWindows.modalPanelLevel {
            attributes["frontmost_keyboard_window_layer"] = String(layer)
        }
        if let bundle = ProcessUtils.KeyboardOwnershipObservation.diagnosticBundleID(
            observation["keyboard_owner_bundle_id"] as? String
        ) {
            attributes["frontmost_keyboard_owner_bundle_id"] = bundle
        }
        return attributes
    }

    private static func diagnosticInteger(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !["f", "d"].contains(String(cString: number.objCType)) else { return nil }
        // Exact bounded parsing here is export policy only, not ProcessUtils's ownership parser.
        return Int(number.stringValue)
    }

    struct StartReport: Sendable {
        let started: [ChannelID]
        let failures: [ChannelID: String]
        let degraded: [ChannelID: String]

        var hasFailures: Bool {
            !failures.isEmpty
        }

        var hasDegraded: Bool {
            !degraded.isEmpty
        }
    }

    private var channels: [ChannelID: any Channel] = [:]
    /// #1692: a continuous wind this router's MCU started. Per router (one per server), so a wind
    /// on one server never changes how another one's Stop runs.
    nonisolated let windState = TransportWindState()
    private var channelStartOrder: [ChannelID] = []
    private var mcuDeferred = false
    private var mcuStarted = false
    private var mcuStartTask: (id: UUID, task: Task<String?, Never>)?
    private var midiGroupDeferred = false
    private var midiGroupStartTask: (id: UUID, task: Task<Void, Never>)?
    private var midiGroupStartFailures: [ChannelID: String] = [:]
    private var stopping = false
    private static let passiveMCUOperations: Set<String> = ["mixer.get_state", "mixer.get_channel_strip"]
    private static let deferredMIDIGroup: Set<ChannelID> = [.midiKeyCommands, .scripter, .coreMIDI]

    // Operations for which an Accessibility `element_not_found` is provably a
    // PRE-WRITE miss, so a later channel may still run. Three conditions must all
    // hold before an op belongs here, and #460 is why they are written down rather
    // than left implicit:
    //
    //  1. `element_not_found` means the AX control was never located, so no
    //     actuation reached Logic and no partial write can be stranded.
    //  2. The failure is Accessibility-specific — a missing control-bar button or
    //     ruler element — not a rejection of the request itself.
    //  3. Every later candidate expresses the same semantics, so falling through
    //     cannot silently change what the caller asked for.
    //
    // `transport.goto_position` satisfies all three exactly as the toggles do: a
    // missing ruler element moves nothing, and MCU/CoreMIDI/CGEvent all position
    // the playhead. Omitting it stranded a real default-install workflow whose
    // first action was `goto_position` (Discussion #455).
    //
    // An op that can leave a partial write, or whose later candidates differ in
    // meaning, must NOT be added here; it needs per-op recovery instead.
    private static let opsAllowingAXElementNotFoundFallback: Set<String> = [
        "transport.play",
        "transport.stop",
        "transport.record",
        "transport.toggle_cycle",
        "transport.toggle_metronome",
        "transport.toggle_count_in",
        "transport.goto_position",
    ]

    /// Active routing table (v2). `internal` so test-targets can introspect
    /// the table for invariant checks (T4: bypassReadinessOps ⇄ routingTable).
    internal static let routingTable = v2RoutingTable

    /// Operations that are exempt from the runtime-readiness gate
    /// (`health.ready`). These raw-MIDI bypass ops live on the KeyCmd channel,
    /// whose mapped Logic path remains `unattended_unavailable` because setup
    /// and outcomes have no programmatic readback. The bypass *only* skips the
    /// readiness check; `health.available == false` (port not published) still
    /// produces a `.portUnavailable` State C envelope (terminal, no fallback).
    ///
    /// Membership is locked by `testBypassReadinessOpsContainsAllSevenKeycmdOps`
    /// and the `routingTable` ⇄ `bypassReadinessOps` invariant in
    /// `testRoutingTableInvariantBypassMatchesKeycmdSuffix` (T5 fully wires
    /// the routingTable side).
    internal static let bypassReadinessOps: Set<String> = [
        "midi.send_cc.keycmd",
        "midi.send_note.keycmd",
        "midi.send_chord.keycmd",
        "midi.send_program_change.keycmd",
        "midi.send_pitch_bend.keycmd",
        "midi.send_aftertouch.keycmd",
        "midi.play_sequence.keycmd",
    ]

    // MARK: - Lifecycle

    /// #1906: the verified writes that try the OSC surface before Accessibility.
    static let oscFirstVerifiedOperations: Set<String> = [
        "plugin.set_param_verified", "plugin.set_eq_band_verified", "plugin.set_bypass_verified",
    ]

    func channel(_ id: ChannelID) -> (any Channel)? {
        channels[id]
    }

    func register(_ channel: any Channel) {
        // Re-registering the same id replaces the channel but keeps its original
        // position, so a caller cannot reorder startup by registering twice.
        if channels.updateValue(channel, forKey: channel.id) == nil {
            channelStartOrder.append(channel.id)
        }
    }

    func startAll(deferMCU: Bool = true, deferMIDIGroup: Bool = true) async -> StartReport {
        stopping = false
        if !deferMIDIGroup { midiGroupDeferred = false }
        var started: [ChannelID] = []
        var failures: [ChannelID: String] = [:]
        var degraded: [ChannelID: String] = [:]

        for id in channelStartOrder {
            guard let channel = channels[id] else { continue }
            if deferMIDIGroup, Self.deferredMIDIGroup.contains(id) {
                midiGroupDeferred = true
                continue
            }
            // Publishing the MCU pair makes Logic display control-surface bars, moving its
            // viewport even without a tool call. Passive server startup must not publish it.
            do {
                if id == .mcu {
                    if !mcuStarted { mcuDeferred = true }
                    if mcuDeferred && deferMCU { continue }
                    if let failure = await startMCUForUse() {
                        degraded[id] = failure
                        continue
                    }
                } else {
                    try await channel.start()
                }
                Log.info("Channel \(id.rawValue) started", subsystem: "router")
                started.append(id)
            } catch {
                Log.warn("Channel \(id.rawValue) failed to start: \(error)", subsystem: "router")
                if ServerConfig.optionalStartupChannels.contains(id) {
                    degraded[id] = String(describing: error)
                } else {
                    failures[id] = String(describing: error)
                }
            }
        }

        return StartReport(
            started: started.sorted { $0.rawValue < $1.rawValue },
            failures: failures,
            degraded: degraded
        )
    }

    /// Acquire the actual KeyCmd source before touching Learn. There is no fallback
    /// to the general MIDI port or to another channel if this instance goes away.
    func learnChannel() async -> MIDIKeyCommandsChannel? {
        guard !stopping else { return nil }
        await startDeferredMIDIGroupIfNeeded()
        guard !stopping, midiGroupStartFailures[.midiKeyCommands] == nil,
              let channel = channels[.midiKeyCommands] as? MIDIKeyCommandsChannel,
              await channel.transport.readiness().available,
              !stopping, isCurrentChannel(channel, id: .midiKeyCommands) else { return nil }
        return channel
    }

    func ownsLearnChannel(_ channel: MIDIKeyCommandsChannel) -> Bool {
        !stopping && isCurrentChannel(channel, id: .midiKeyCommands)
    }

    private func startDeferredMIDIGroupIfNeeded() async {
        guard midiGroupDeferred else { return }
        let start: (id: UUID, task: Task<Void, Never>)
        if let existing = midiGroupStartTask {
            start = existing
        } else {
            let task = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.performDeferredMIDIGroupStart()
            }
            start = (UUID(), task)
            midiGroupStartTask = start
        }
        await start.task.value
        guard midiGroupStartTask?.id == start.id else { return }
        midiGroupStartTask = nil
        midiGroupDeferred = false
    }

    private func performDeferredMIDIGroupStart() async {
        for id in channelStartOrder where Self.deferredMIDIGroup.contains(id) {
            guard !stopping else { return }
            guard let channel = channels[id] else { continue }
            do {
                try await channel.start()
                Log.info("Channel \(id.rawValue) started on first MIDI demand", subsystem: "router")
            } catch {
                midiGroupStartFailures[id] = String(describing: error)
                Log.warn("Channel \(id.rawValue) failed deferred start: \(error)", subsystem: "router")
            }
        }
    }

    func stopAll(excluding excluded: Set<ChannelID> = []) async {
        stopping = true
        // A start suspended inside CoreMIDI must finish before the owned client is disposed.
        // Keep its single-flight task through the drain; late routes cannot republish endpoints.
        if let mcuStartTask { _ = await mcuStartTask.task.value }
        if let midiGroupStartTask { await midiGroupStartTask.task.value }
        for (id, channel) in channels where !excluded.contains(id) {
            await channel.stop()
        }
        if !excluded.contains(.mcu) {
            mcuStartTask = nil
            mcuStarted = false
            mcuDeferred = channels[.mcu] != nil
        }
        midiGroupStartTask = nil
        midiGroupStartFailures = [:]
        midiGroupDeferred = channelStartOrder.contains(where: Self.deferredMIDIGroup.contains)
    }

    static var mcuUsePermitted: Bool {
        guard !Task.isCancelled else { return false }
        guard let context = OperationTraceContext.current else { return true }
        return context.mutationGateAcquired && context.ownsGate()
            && !context.cancellationRequested()
            && (context.deadline.map { ContinuousClock.now < $0 } ?? true)
    }

    /// Endpoint publication is an explicit setup side effect, or a reached MCU write rung.
    /// It is not feedback proof: callers still perform the ordinary channel readiness check.
    func startMCUForUse() async -> String? {
        guard !stopping, Self.mcuUsePermitted else { return "MCU startup cancelled or ownership expired" }
        guard mcuDeferred else { return nil }
        guard let channel = channels[.mcu] else { return "MCU channel is not registered" }
        let start: (id: UUID, task: Task<String?, Never>)
        if let existing = mcuStartTask {
            start = existing
        } else {
            let task = Task<String?, Never> {
                guard Self.mcuUsePermitted else { return "MCU startup cancelled or ownership expired" }
                do {
                    try await channel.start()
                    return nil
                } catch { return String(describing: error) }
            }
            start = (UUID(), task)
            mcuStartTask = start
        }
        let failure = await withTaskCancellationHandler {
            await start.task.value
        } onCancel: {
            start.task.cancel()
        }
        guard !stopping, mcuStartTask?.id == start.id else { return "MCU startup interrupted by shutdown" }
        if failure == nil {
            mcuStarted = true
            mcuDeferred = false
        } else {
            // A cancelled/failed attempt did not establish a running channel. A later owner
            // may retry; only this flight may clear itself, never a successor's task.
            mcuStartTask = nil
        }
        guard !stopping, Self.mcuUsePermitted else { return "MCU startup cancelled or ownership expired" }
        return failure
    }

    // MARK: - Routing

    /// Route an operation through its fallback chain.
    /// Returns the result from the first channel that succeeds.

    /// The `error` and `hint` of a HonestContract State C envelope, or nil for anything else.
    ///
    /// Only a refusal that NAMED its cause is worth carrying forward: a bare string, or a success,
    /// tells the next caller nothing it could act on.
    /// A typed failure from a channel that may have written: not one that says
    /// `write_attempted: false`.
    static func attemptedFailure(from raw: String) -> (error: String, hint: String)? {
        guard let typed = typedRefusal(from: raw),
              let object = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any],
              object["write_attempted"] as? Bool != false else { return nil }
        return typed
    }

    static func typedRefusal(from raw: String) -> (error: String, hint: String)? {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["success"] as? Bool) == false,
              let error = object["error"] as? String else {
            return nil
        }
        return (error, (object["hint"] as? String) ?? "")
    }

    // MARK: - Debug: one channel only (#1039)

    static let debugOnlyChannelEnvironmentKey = "LOGIC_MCP_DEBUG_ONLY_CHANNEL"

    /// What a debug build's `LOGIC_MCP_DEBUG_ONLY_CHANNEL` asked for.
    enum DebugOnlyChannel: Equatable, Sendable {
        /// Unset: every chain is walked as the table has it.
        case unrestricted
        /// Every chain keeps this channel alone.
        case only(ChannelID)
        /// Set to something that is not a channel id. Every routed operation is refused rather
        /// than walked in full, so a misspelt name cannot pass for a restriction that held.
        case invalid(String)
    }

    /// #1039 asks for each plain-letter operation to be driven live through CGEventChannel alone,
    /// and three of them (record, cycle, metronome) reach the Accessibility channel first. A debug
    /// build started with `LOGIC_MCP_DEBUG_ONLY_CHANNEL=<ChannelID raw value>` keeps only that
    /// channel in every chain, and refuses an operation whose chain does not hold it. Release
    /// builds never read the variable.
    static let debugOnlyChannel: DebugOnlyChannel = {
        #if DEBUG
        return debugOnlyChannel(from: ProcessInfo.processInfo.environment)
        #else
        return .unrestricted
        #endif
    }()

    static func debugOnlyChannel(from environment: [String: String]) -> DebugOnlyChannel {
        guard let raw = environment[debugOnlyChannelEnvironmentKey] else { return .unrestricted }
        return ChannelID(rawValue: raw).map(DebugOnlyChannel.only) ?? .invalid(raw)
    }

    static let debugPassOperationsEnvironmentKey = "LOGIC_MCP_DEBUG_ONLY_CHANNEL_PASS"

    /// #1029 drives each CGEvent fallback from a prepared state, and the dispatchers read state
    /// through chains that hold no CGEvent rung: pause and resume read `transport.get_state`, and a
    /// setup renames a track. A debug build started with `LOGIC_MCP_DEBUG_ONLY_CHANNEL_PASS` set to a
    /// comma-separated list of operations walks those operations' chains as the table has them,
    /// but only where the chain does not hold the restricted channel, so an operation under test
    /// cannot be widened by naming it. Release builds never read the variable.
    static let debugPassOperations: Set<String> = {
        #if DEBUG
        return debugPassOperations(from: ProcessInfo.processInfo.environment)
        #else
        return []
        #endif
    }()

    static func debugPassOperations(from environment: [String: String]) -> Set<String> {
        guard let raw = environment[debugPassOperationsEnvironmentKey] else { return [] }
        return Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }

    /// The chain `route` walks under `restriction`, or the refusal it answers instead. Pure, so the
    /// restriction is tested without the environment.
    static func effectiveChain(
        _ chain: [ChannelID], operation: String, restriction: DebugOnlyChannel,
        pass: Set<String> = []
    ) -> Result<[ChannelID], RoutingRefusal> {
        switch restriction {
        case .unrestricted:
            return .success(chain)
        case let .only(channel):
            let kept = chain.filter { $0 == channel }
            if kept.isEmpty, pass.contains(operation) {
                return .success(chain)
            }
            guard !kept.isEmpty else {
                return .failure(RoutingRefusal(message:
                    "This debug build routes only through \(channel.rawValue) "
                    + "(\(debugOnlyChannelEnvironmentKey)), and \(operation)'s chain does not include it."))
            }
            return .success(kept)
        case let .invalid(raw):
            return .failure(RoutingRefusal(message:
                "\(debugOnlyChannelEnvironmentKey) is set to \(raw), which names no channel; "
                + "nothing was routed."))
        }
    }

    /// An operation whose chain is empty needs no channel and succeeds. A restriction that names
    /// no channel refuses it all the same, since that restriction refuses everything (#1039 review
    /// R1, R-1039-03: `project.is_running`, `system.health` and `system.permissions` answered).
    /// One that keeps a channel leaves it alone: there is no chain for it to narrow.
    static func emptyChainResult(operation: String, restriction: DebugOnlyChannel) -> ChannelResult {
        if case .invalid = restriction,
           case let .failure(refusal) = effectiveChain([], operation: operation, restriction: restriction) {
            return .error(refusal.message)
        }
        return .success("No channel required for \(operation)")
    }

    struct RoutingRefusal: Error, Equatable {
        let message: String
    }

    func route(
        operation: String,
        params: [String: String] = [:],
        debugRestriction: DebugOnlyChannel = ChannelRouter.debugOnlyChannel,
        debugPassOperations: Set<String> = ChannelRouter.debugPassOperations
    ) async -> ChannelResult {
        guard let configuredChain = Self.routingTable[operation] else {
            return .error("Unknown operation: \(operation)")
        }
        // A single-step mutation answers only after it has read its own effect back. An MCU
        // packet has no delivery acknowledgement (MIDIReceived returns on submission), so Logic
        // can apply it after the readback window and after the response: such a mutation never
        // routes through MCU.
        let tableChain = OperationTraceContext.isSingleStepMutation
            ? configuredChain.filter { $0 != .mcu }
            : configuredChain

        // Operations with empty chain don't need a channel.
        if tableChain.isEmpty {
            return Self.emptyChainResult(operation: operation, restriction: debugRestriction)
        }

        let restrictedTableChain: [ChannelID]
        switch Self.effectiveChain(
            tableChain,
            operation: operation,
            restriction: debugRestriction,
            pass: debugPassOperations
        ) {
        case let .success(kept):
            restrictedTableChain = kept
        case let .failure(refusal):
            return .error(refusal.message)
        }

        if !Self.deferredMIDIGroup.isDisjoint(with: restrictedTableChain) {
            await startDeferredMIDIGroupIfNeeded()
            guard !stopping else {
                return .error(HonestContract.encodeStateC(
                    error: .cancelled,
                    hint: "MIDI channel startup was interrupted by shutdown",
                    extras: ["operation": operation, "write_attempted": false]
                ))
            }
        }

        var operationReadyChannels: Set<ChannelID> = []
        for (id, channel) in channels {
            guard restrictedTableChain.contains(id),
                  let provider = channel as? any OperationReadinessProviding,
                  await provider.isReady(operation: operation) else { continue }
            operationReadyChannels.insert(id)
        }

        // An operation-specific proof may promote that channel without changing
        // the static table or the channel-wide health contract. Unverified routes
        // retain the byte-for-byte table order.
        let prioritizedTableChain = restrictedTableChain.filter(operationReadyChannels.contains)
            + restrictedTableChain.filter { !operationReadyChannels.contains($0) }

        let chain: [ChannelID]
        switch Self.effectiveChain(
            prioritizedTableChain,
            operation: operation,
            restriction: debugRestriction,
            pass: debugPassOperations
        ) {
        case let .success(kept):
            chain = kept
        case let .failure(refusal):
            return .error(refusal.message)
        }

        // ADR-005: no-op unless an active mutation trace registered in this
        // task's context (flag on + mutating op).
        await OperationTraceContext.record(.routeEvaluated, attributes: [
            "chain": chain.map(\.rawValue).joined(separator: ","),
        ])

        var lastError: String = "No channels available"
        // The FIRST typed refusal the router walked past, kept so a later channel's answer can
        // carry it. A preferred channel often knows exactly why it declined — `track.set_arm`'s
        // accessibility rung says "track 0 is exclusively selected, but Logic could not be confirmed
        // frontmost … the key was NOT posted" — and until now that sentence went only to a DEBUG
        // log while the caller received the next channel's vaguer answer. Measured 2026-09-14: that
        // gap cost hours of root-causing an operation that had described its own precondition.
        var walkedPastRefusal: (channel: String, error: String, hint: String)?
        // The latest typed failure from a channel that attempted the write. A later channel that
        // answers only with free-form text (CGEvent's "No keyboard shortcut mapped", a not-ready
        // health string) or with a typed refusal saying `write_attempted: false` (MCU's
        // `track_state_unreadable`) sent nothing, so it must not replace the reason of the channel
        // that did (2026-12-08 review IME-04).
        var executedFailure: (channel: String, error: String, hint: String, message: String)?
        // Round 2 review IME-07: when no channel attempted the write, the latest typed no-send
        // refusal (MCU's `track_state_unreadable`) is still a better diagnosis than free-form text.
        var noSendFailure: (channel: String, error: String, hint: String, message: String)?
        let isBypass = Self.bypassReadinessOps.contains(operation)
        var lastAnsweredBy: ChannelID?
        // How many channels actually ran `execute` (#1906): the verbatim State C rule below is
        // about the channels that answered, not the table length. A chain whose earlier rungs
        // were all skipped (not registered, unhealthy) left one channel to answer.
        var executedChannelCount = 0

        for channelID in chain {
            guard let channel = channels[channelID] else {
                Log.debug("Channel \(channelID.rawValue) not registered, skipping", subsystem: "router")
                continue
            }

            if let failure = midiGroupStartFailures[channelID] {
                if isBypass {
                    return .error(HonestContract.encodeStateC(
                        error: .portUnavailable,
                        hint: "Channel \(channelID.rawValue) failed deferred startup: \(failure)",
                        extras: ["operation": operation]
                    ))
                }
                lastError = "Channel \(channelID.rawValue): deferred startup failed: \(failure)"
                continue
            }

            if channelID == .mcu && mcuDeferred,
               !Self.passiveMCUOperations.contains(operation) {
                if let failure = await startMCUForUse() {
                    if stopping || !Self.mcuUsePermitted {
                        return .error(HonestContract.encodeStateC(
                            error: .cancelled, hint: failure, extras: ["operation": operation]
                        ))
                    }
                    lastError = "Channel MCU: \(failure)"
                    continue
                }
            }

            var health = channelID == .mcu && mcuDeferred
                ? ChannelHealth.unavailable("MCU is deferred until an MCU write or consented setup")
                : await channel.healthCheck()
            // #1692: a just-started MCU has had no time to hear from Logic. Wait (bounded) for its
            // first feedback before refusing, so the first MCU call of a session is not lost.
            // Passive reads stay observational: they never wait or ask Logic again.
            if !health.available, channelID == .mcu, !mcuDeferred,
               !Self.passiveMCUOperations.contains(operation), let mcu = channel as? MCUChannel,
               await mcu.awaitFirstFeedback() != nil {
                health = await channel.healthCheck()
            }
            guard health.available else {
                if operationReadyChannels.contains(channelID) {
                    return .error(HonestContract.encodeStateC(
                        error: .portUnavailable,
                        hint: health.detail,
                        extras: [
                            "operation": operation,
                            "terminal": true,
                            "terminal_scope": "mcp_request_only",
                            "fallback_unsafe": true,
                            "safe_to_retry": true,
                            "write_attempted": false,
                        ]
                    ))
                }
                // PRD Issue #1 §4.1 step 7: a bypass op (KeyCmd MIDI send)
                // whose channel reports `available:false` means the virtual
                // port itself is not published — no other channel can supply
                // it. Surface a terminal `.portUnavailable` State C envelope
                // so the LLM agent gets an actionable hint rather than a
                // silent fallthrough into "All channels exhausted".
                if isBypass {
                    Log.debug(
                        "\(operation) bypass op blocked: channel \(channelID.rawValue) unavailable (\(health.detail))",
                        subsystem: "router"
                    )
                    return .error(HonestContract.encodeStateC(
                        error: .portUnavailable,
                        hint: health.detail,
                        extras: ["operation": operation]
                    ))
                }
                Log.debug("Channel \(channelID.rawValue) unhealthy: \(health.detail), trying next", subsystem: "router")
                lastError = "Channel \(channelID.rawValue): \(health.detail)"
                continue
            }
            guard isBypass || operationReadyChannels.contains(channelID) || health.ready else {
                Log.debug(
                    "Channel \(channelID.rawValue) is not runtime-ready: \(health.detail), trying next",
                    subsystem: "router"
                )
                lastError = "Channel \(channelID.rawValue) is not runtime-ready: \(health.detail)"
                continue
            }

            if channelID == .mcu && !Self.passiveMCUOperations.contains(operation),
               stopping || !Self.mcuUsePermitted {
                return .error(HonestContract.encodeStateC(
                    error: .cancelled, hint: "MCU execution cancelled or ownership expired",
                    extras: ["operation": operation, "write_attempted": false]
                ))
            }
            let result: ChannelResult
            if operationReadyChannels.contains(channelID) {
                guard let provider = channel as? any OperationReadinessProviding else {
                    return .error(Self.operationReadinessInvalidated(operation: operation))
                }
                let claimed = await provider.executeIfReady(
                    operation: operation,
                    params: params
                ) { [weak self] in
                    guard let self,
                          await self.isCurrentChannel(channel, id: channelID) else { return false }
                    guard OperationTraceContext.routePermittedAfterDeadlineEffect() else {
                        return false
                    }
                    await OperationTraceContext.record(.channelStarted, attributes: [
                        "channel": channelID.rawValue,
                    ])
                    guard await OperationTraceWriteBoundaryArm.commitIfArmed() else { return false }
                    return true
                }
                switch claimed {
                case .notReady:
                    return .error(Self.operationReadinessInvalidated(operation: operation))
                case .executed(let executed):
                    result = executed
                }
            } else {
                guard OperationTraceContext.routePermittedAfterDeadlineEffect() else {
                    return .error(HonestContract.encodeStateC(
                        error: .cancelled,
                        hint: "The request deadline won before this later channel started.",
                        extras: ["operation": operation, "write_attempted": false]
                    ))
                }
                await OperationTraceContext.record(.channelStarted, attributes: [
                    "channel": channelID.rawValue,
                ])
                // #389: an armed write boundary commits HERE — the first channel
                // that actually executes — and never on a route that resolved no
                // channel. Reads route without an arm, so this is a no-op for them.
                guard await OperationTraceWriteBoundaryArm.commitIfArmed() else {
                    return .error(HonestContract.encodeStateC(
                        error: .cancelled,
                        hint: "The request deadline won before this write channel started.",
                        extras: ["operation": operation, "write_attempted": false]
                    ))
                }
                if channelID == .mcu && !Self.passiveMCUOperations.contains(operation),
                   stopping || !Self.mcuUsePermitted {
                    return .error(HonestContract.encodeStateC(
                        error: .cancelled, hint: "MCU execution cancelled or ownership expired",
                        extras: ["operation": operation, "write_attempted": false]
                    ))
                }
                result = await channel.execute(operation: operation, params: params)
            }
            executedChannelCount += 1
            var completedAttributes = [
                "channel": channelID.rawValue,
                "outcome": result.isSuccess ? "success" : "error",
            ]
            completedAttributes.merge(Self.frontmostTraceAttributes(from: result.message)) { _, new in new }
            await OperationTraceContext.record(.channelCompleted, attributes: completedAttributes)
            switch result {
            case .success(let message):
                Log.debug("\(operation) succeeded via \(channelID.rawValue)", subsystem: "router")
                // ADDITIVE ONLY. The state, the verified flag and every field the answering channel
                // wrote stay exactly as they were; this appends what the SKIPPED channel said so the
                // caller can see the precondition it named. `addExtras` leaves State C envelopes
                // untouched of its own accord, so a refusal is never decorated with another
                // channel's story.
                guard let walkedPastRefusal else { return result }
                return .success(HonestContract.addExtras([
                    "fallback_from_channel": walkedPastRefusal.channel,
                    "fallback_from_error": walkedPastRefusal.error,
                    "fallback_from_hint": walkedPastRefusal.hint,
                ], into: message))
            case .error(let msg):
                // A channel can deliberately refuse an operation when trying
                // it through another channel would be unsafe (for example, a
                // keystroke whose target focus cannot be proved). This is
                // separate from terminal error-code classification and must
                // preserve the original State C envelope verbatim.
                // This check intentionally precedes terminal-State-C handling, so a marked
                // terminal `element_not_found` would bypass `shouldContinueAfterTerminalStateC`.
                // The two envelopes carrying the marker today — both marker-delete refusals — use
                // `ax_write_failed`, which is NOT terminal, so the ordering changes no current
                // behaviour. Do not reorder this, and do not put the marker on a terminal code,
                // without revisiting that consequence.
                if HonestContract.isFallbackUnsafeStateC(msg) {
                    Log.debug(
                        "\(operation) State C via \(channelID.rawValue) forbids fallback",
                        subsystem: "router"
                    )
                    return result
                }
                // v3.1.2 (P1-1) — terminal State C means no other channel can
                // improve on this answer (`element_not_found`, `invalid_params`,
                // `not_implemented`). Falling through to the next channel
                // would risk a vacuous success on a press-only MCU button or
                // a CGEvent shortcut that targets the wrong UI, masking the
                // honest AX failure. Preserve the original State C envelope
                // in that case instead of wrapping it in the generic
                // "All channels exhausted" message.
                if HonestContract.isTerminalStateC(msg) {
                    if Self.shouldContinueAfterTerminalStateC(operation: operation, channelID: channelID, message: msg) {
                        Log.debug(
                            "\(operation) terminal State C via \(channelID.rawValue) is recoverable by fallback: \(msg)",
                            subsystem: "router"
                        )
                        lastError = msg
                        if let typed = Self.attemptedFailure(from: msg) {
                            executedFailure = (channelID.rawValue, typed.error, typed.hint, msg)
                        }
                        continue
                    }
                    Log.debug(
                        "\(operation) terminal State C via \(channelID.rawValue), suppressing fallback",
                        subsystem: "router"
                    )
                    return result
                }
                lastAnsweredBy = channelID
                Log.debug("\(operation) failed via \(channelID.rawValue): \(msg), trying next", subsystem: "router")
                if walkedPastRefusal == nil, let typed = Self.typedRefusal(from: msg) {
                    walkedPastRefusal = (channelID.rawValue, typed.error, typed.hint)
                }
                if let typed = Self.attemptedFailure(from: msg) {
                    executedFailure = (channelID.rawValue, typed.error, typed.hint, msg)
                } else if let typed = Self.typedRefusal(from: msg) {
                    noSendFailure = (channelID.rawValue, typed.error, typed.hint, msg)
                }
                lastError = msg
            }
        }

        // P2 (verified-plugin envelope fidelity) — a single-channel chain has
        // NO fallback target, so when its sole channel already returned a valid
        // Honest Contract State C envelope, masking it behind
        // `channels_exhausted` would strip the State C fidelity the caller needs
        // (write_attempted, rollback_*, target_identity, hc_schema, state:"C").
        // This bites the verified-plugin ops (`plugin.set_param_verified` /
        // `insert_verified`), whose post-write failures `ax_write_failed` and
        // `readback_mismatch` are deliberately kept OUT of `terminalErrorCodes`
        // so MULTI-channel chains (e.g. track.set_mute) can still fall back —
        // but on a single `[.accessibility]` chain that non-terminal classification
        // wrongly routed them into the exhaustion wrapper below. Return the
        // channel's envelope verbatim instead.
        //
        // Scope guards keep this surgical:
        //   • `chain.count == 1` — multi-channel chains keep the
        //     `channels_exhausted` aggregate, so existing fallback semantics
        //     (testNonTerminalStateCStillFallsThrough) are untouched.
        //   • `stateCErrorCode(lastError) != nil` — the "channel never executed"
        //     fallthrough (not registered / unhealthy / not runtime-ready) leaves
        //     `lastError` as a free-form health string, which is naturally
        //     excluded, so the MCU/no-channel exhaustion contract is preserved.
        // Terminal State C is already returned verbatim inside the loop above, so
        // this only ever fires for the non-terminal-but-valid single-channel case.
        // #1906: the OSC-first verified writes keep the same fidelity. Their Accessibility rung
        // is the canonical answer; an OSC refusal before it changes nothing the caller sees.
        // #1906: a longer chain whose other rungs never executed is the same case — only one
        // channel answered, so there is nothing to aggregate. Moving MCU ahead of AX on
        // `mixer.set_volume` must not turn a lone AX State C into `channels_exhausted`.
        if chain.count == 1 || executedChannelCount == 1
            || (chain.last == .accessibility && Self.oscFirstVerifiedOperations.contains(operation)
                && lastAnsweredBy == .accessibility),
           HonestContract.stateCErrorCode(lastError) != nil {
            Log.debug(
                "\(operation) single-channel non-terminal State C surfaced verbatim (no fallback target to mask)",
                subsystem: "router"
            )
            return .error(lastError)
        }

        // v3.4.5-rc5 (Issues #10/#11) — wrap the "channels exhausted" fallthrough
        // in a Honest Contract State C envelope so external tooling can branch
        // on a structured error code instead of regex-matching a free-form
        // string. Uses the dedicated `.channelsExhausted` error rather than
        // `.portUnavailable` (which is reserved for the bypass-op "this
        // channel's port is unwired" semantic; see
        // v3.4.5-rc5). `last_error` carries the original chain detail for
        // debugging; `operation` lets the harness route to per-op recovery.
        // The channel that tried and failed explains the failure; a later channel's free-form
        // text is kept as `last_channel_error`.
        var exhaustedExtras: [String: Any] = [:]
        var exhaustedHint = lastError
        var reportedError = lastError
        if let executedFailure = executedFailure ?? noSendFailure {
            exhaustedHint = executedFailure.hint
            reportedError = executedFailure.message
            exhaustedExtras = [
                "failed_channel": executedFailure.channel,
                "failed_error": executedFailure.error,
            ]
            if lastError != executedFailure.message {
                exhaustedExtras["last_channel_error"] = lastError
            }
        }
        return .error(HonestContract.encodeStateC(
            error: .channelsExhausted,
            hint: exhaustedHint,
            extras: exhaustedExtras.merging([
                "operation": operation,
                "last_error": reportedError,
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
                "safe_to_retry": false,
            ]) { _, new in new }
        ))
    }

    private func isCurrentChannel(_ channel: any Channel, id: ChannelID) -> Bool {
        guard let current = channels[id] else { return false }
        return ObjectIdentifier(current) == ObjectIdentifier(channel)
    }

    private static func operationReadinessInvalidated(operation: String) -> String {
        HonestContract.encodeStateC(
            error: .cancelled,
            hint: "Verified operation readiness was invalidated before execution",
            extras: [
                "operation": operation,
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "fallback_unsafe": true,
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
                "safe_to_retry": true,
                "write_attempted": false,
            ]
        )
    }

    private static func shouldContinueAfterTerminalStateC(
        operation: String,
        channelID: ChannelID,
        message: String
    ) -> Bool {
        channelID == .accessibility &&
            opsAllowingAXElementNotFoundFallback.contains(operation) &&
            HonestContract.stateCErrorCode(message) == HonestContract.FailureError.elementNotFound.rawValue
    }

    /// Get health status for all registered channels.
    func healthReport() async -> [ChannelID: ChannelHealth] {
        var report: [ChannelID: ChannelHealth] = [:]
        for (id, channel) in channels {
            if id == .mcu && mcuDeferred {
                report[id] = .unavailable("MCU is deferred until an MCU write or consented setup")
            } else if Self.deferredMIDIGroup.contains(id), midiGroupDeferred {
                report[id] = .unavailable("MIDI endpoint startup is deferred until routed demand")
            } else if let failure = midiGroupStartFailures[id] {
                report[id] = .unavailable("Deferred MIDI endpoint startup failed: \(failure)")
            } else {
                report[id] = await channel.healthCheck()
            }
        }
        return report
    }
}
