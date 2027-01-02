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
    private var blockedPID: pid_t?
    private var blockedReason = "selection_changed"
    private var logicPID: pid_t? { (channels[.accessibility] as? AccessibilityChannel)?.selectionRuntime?.logicProPID() }
    func invalidateSelection(reason: String = "selection_changed") {
        blockedPID = logicPID ?? blockedPID ?? -1
        blockedReason = reason
    }
    func confirmSelection(_ result: ChannelResult, index: Int) {
        guard channelResultIsVerified(result), decodedJSONObject(result.message)?["observed"] as? Int == index else { return }
        blockedPID = nil
    }
    // Paste uses the selected destination. Live MIDI and Record can reach the
    // selected instrument even when the caller supplied no track.
    private static let usesCurrentTrack: Set<String> = [
        "edit.paste", "transport.record", "mmc.record_strobe", "midi.step_input",
        "midi.send_note", "midi.send_chord", "midi.play_sequence", "midi.send_cc",
        "midi.send_program_change", "midi.send_pitch_bend", "midi.send_aftertouch"
    ]
    // No implicit edit may inherit the accidental landing of an MCU Select.
    static func inheritsSelection(_ operation: String, _ params: [String: String]) -> Bool {
        if operation == "track.stack" {
            switch params["action"] {
            case "read": return false
            case "create": return params["indices"]?.isEmpty != false
            case "move": return params["indices"]?.isEmpty != false || params["after_index"] == nil
            case "flatten": return params["stack_index"]?.isEmpty != false
            default: return true
            }
        }
        if ["index", "track", "track_index", "target_ref", "track_ref", "region_ref"].contains(where: {
            params[$0]?.isEmpty == false
        }) { return false }
        switch operation {
        case "track.select", "track.get_tracks", "track.get_selected", "track.sort_verified",
             "edit.undo", "edit.redo", "region.get_regions", "mixer.get_state", "mixer.bank",
             "mixer.set_master_volume", "plugin.scan_presets": return false
        case "track.create_audio", "track.create_instrument", "track.create_external_midi", "track.create_drummer":
            return false
        case "midi.send_note", "midi.send_chord", "midi.play_sequence", "midi.send_cc", "midi.send_program_change",
             "midi.send_pitch_bend", "midi.send_aftertouch", "midi.send_sysex",
             "transport.record", "transport.capture_recording", "mmc.record_strobe",
             "midi.step_input", "midi.import_file", "chord.write": return true
        default:
            return ["track.", "edit.", "region.", "mixer.", "plugin.", "automation.", "note."].contains {
                operation.hasPrefix($0)
            }
        }
    }
    /// #1692: a continuous wind this router's MCU started. Per router (one per server), so a wind
    /// on one server never changes how another one's Stop runs.
    nonisolated let windState = TransportWindState()
    private var channelStartOrder: [ChannelID] = []
    private var mcuDeferred = false
    private var mcuStarted = false
    private var mcuStartTask: (id: UUID, task: Task<String?, Never>)?
    private var midiGroupDeferred = false
    private var midiGroupStartTask: (id: UUID, task: Task<Void, Never>)?
    private var heldMIDIPorts: Set<ChannelID> = []
    private var midiGroupStartFailures: [ChannelID: String] = [:]
    private var stopping = false
    private static let deferredMIDIGroup: Set<ChannelID> = [.midiKeyCommands, .scripter, .coreMIDI]

    /// Active routing table (v2). `internal` so test-targets can introspect
    /// the table for invariant checks (T4: bypassReadinessOps ⇄ routingTable).
    internal static let routingTable = UIFlow.channels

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

    func startAll(deferMCU: Bool = true, deferMIDIGroup: Bool = true,
                  readiness: StartupReadiness? = nil) async -> StartReport {
        guard readiness?.isClosed != true else { return .init(started: [], failures: [:], degraded: [:]) }
        stopping = false
        if !deferMIDIGroup { midiGroupDeferred = false }
        var started: [ChannelID] = []
        var failures: [ChannelID: String] = [:]
        var degraded: [ChannelID: String] = [:]

        for id in channelStartOrder {
            if stopping || readiness?.isClosed == true { break }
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

    private func startDeferredMIDIGroupIfNeeded(retryHeld: Bool = true) async {
        guard !stopping, midiGroupDeferred || (retryHeld && !heldMIDIPorts.isEmpty) || midiGroupStartTask != nil else { return }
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
        let pending = midiGroupDeferred ? Self.deferredMIDIGroup : heldMIDIPorts
        for id in channelStartOrder where pending.contains(id) {
            guard !stopping else { return }
            guard let channel = channels[id] else { continue }
            do {
                try await channel.start()
                heldMIDIPorts.remove(id)
                midiGroupStartFailures[id] = nil
                Log.info("Channel \(id.rawValue) started on MIDI demand", subsystem: "router")
            } catch {
                if (error as? MIDIPortError)?.heldElsewhere == true ||
                    (error as? MIDIEngineError)?.heldElsewhere == true {
                    heldMIDIPorts.insert(id)
                } else {
                    heldMIDIPorts.remove(id)
                }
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
        heldMIDIPorts.removeAll()
        midiGroupDeferred = channelStartOrder.contains(where: Self.deferredMIDIGroup.contains)
    }

    private static var mcuDenial: (error: HonestContract.FailureError, hint: String)? {
        let context = OperationTraceContext.current
        if let deadline = context?.deadline, ContinuousClock.now >= deadline {
            return (.operationTimeout, "The MCU request deadline expired.")
        }
        if Task.isCancelled || context?.cancellationRequested() == true {
            return (.cancelled, "The MCU request was cancelled.")
        }
        if let context, !context.mutationGateAcquired || !context.ownsGate() {
            return (.mutationGateNotOwned, "MCU execution requires ownership of the mutation gate.")
        }
        return nil
    }

    static var mcuUsePermitted: Bool { mcuDenial == nil }

    /// Set while a level goes to a strip that was made in the same request. Logic moves the fader of such a strip by the
    /// first step, but the surface got no answer to it: 3 of 3 with 0.4 s to wait, one of them again with 2 s (13.0.1,
    /// 2026-12-31). The strip's own slider took all of 22 levels.
    @TaskLocal static var newStrip = false

    private func mcuRefusal(_ operation: String) -> ChannelResult? {
        let shutdown: (HonestContract.FailureError, String)? = stopping ? (.cancelled, "MCU shutdown") : nil
        guard let (error, hint) = Self.mcuDenial ?? shutdown else { return nil }
        return .error(HonestContract.encodeStateC(error: error, hint: hint,
            extras: ["operation": operation, "write_attempted": false]))
    }

    /// Takes the surface's port away and gives it back, as a new start of the server does. Logic greets a bound
    /// surface whose port appears; it does not answer a Device Query on a port it knows (13.0.1, 2027-01-01).
    /// Returns why the port did not come back.
    func replugMCU(gap: Duration = .milliseconds(300)) async -> String? {
        guard !stopping, Self.mcuDenial == nil, let mcu = channels[.mcu] as? MCUChannel else { return nil }
        do { try await mcu.replug(gap: gap) } catch { return String(describing: error) }
        return nil
    }

    /// Endpoint publication is an explicit setup side effect, or a reached MCU write rung.
    /// It is not feedback proof: callers still perform the ordinary channel readiness check.
    func startMCUForUse() async -> String? {
        guard !stopping else { return "MCU shutdown" }
        if let denial = Self.mcuDenial { return denial.hint }
        guard mcuDeferred else { return nil }
        guard let channel = channels[.mcu] else { return "MCU channel is not registered" }
        let start: (id: UUID, task: Task<String?, Never>)
        if let existing = mcuStartTask {
            start = existing
        } else {
            let task = Task<String?, Never> {
                if let denial = Self.mcuDenial { return denial.hint }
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
        guard !stopping else { return "MCU shutdown" }
        if let denial = Self.mcuDenial { return denial.hint }
        return failure
    }

    // MARK: - Routing

    /// Route an operation through its fallback chain.
    /// Returns the result from the first channel that succeeds.

    /// The `error` and `hint` of a HonestContract State C envelope, or nil for anything else.
    ///
    /// Only a refusal that NAMED its cause is worth carrying forward: a bare string, or a success,
    /// tells the next caller nothing it could act on.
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
        stopRequiresPlaybackRead: Bool = false,
        debugRestriction: DebugOnlyChannel = ChannelRouter.debugOnlyChannel,
        debugPassOperations: Set<String> = ChannelRouter.debugPassOperations
    ) async -> ChannelResult {
        if let blockedPID, let pid = logicPID, pid != blockedPID { self.blockedPID = nil }
        if blockedPID != nil, Self.usesCurrentTrack.contains(operation) || Self.bypassReadinessOps.contains(operation) {
            return .error(HonestContract.encodeStateC(error: .trackSelectionFailed,
                hint: "Select and verify a track before using the current selection.",
                extras: ["operation": operation, "reason": blockedReason, "write_attempted": false]))
        }
        guard let defaultChain = Self.routingTable[operation] else {
            return .error("Unknown operation: \(operation)")
        }

        if blockedPID != nil && Self.inheritsSelection(operation, params) {
            return .error(HonestContract.encodeStateC(error: .selectionNotExclusive,
                hint: "The previous Select changed the selection. Verify a track with tracks.select first.",
                extras: ["operation": operation, "write_attempted": false, "reason": blockedReason]))
        }

        // An explicit Mackie request must never fall through to a different writer (#862).
        let configuredChain: [ChannelID]
        if AXMixerStripBinding.current != nil, operation.hasPrefix("plugin."), params["mixer_strip_index"] != nil {
            // OSC and MCU select Arrange tracks. Only AX can use the retained strip.
            configuredChain = defaultChain.filter { $0 == .accessibility }
        } else if operation == "transport.stop", stopRequiresPlaybackRead {
            configuredChain = defaultChain.filter { $0 == .accessibility }
        } else if operation == "plugin.set_param_verified", params["unit"] == MCUChannel.pluginUnit {
            configuredChain = [.mcu]
        } else if (operation == "mixer.set_volume" || operation == "mixer.set_pan"),
                  AXMixerStripBinding.current != nil || Self.newStrip || !(channels[.mcu] is MCUChannel) {
            // Only MCUChannel binds a selected strip by LCD name and motor feedback.
            // A channel ID alone cannot authorize an indexed level write.
            configuredChain = defaultChain.filter { $0 != .mcu }
        } else {
            configuredChain = defaultChain
        }

        // MCU submission has no delivery acknowledgement. Exclude it before readiness,
        // deferred startup and debug routing for direct writes and saga steps alike.
        let mixerSelection = (operation == "track.select" || ControlSelection.fields[operation]?.toggle == true)
            && (channels[.accessibility] as? AccessibilityChannel)?.selectionRuntime?.usesMixerSelection == true
        if mixerSelection {
            await OperationTraceContext.record(.routeEvaluated, attributes: [
                "excluded": "mcu", "reason": "logic_13_mixer_selection", "operation": operation])
        }
        let tableChain = mixerSelection || OperationTraceContext.current?.requiresAcknowledgedDelivery == true
            ? configuredChain.filter { $0 != .mcu } : configuredChain
        if configuredChain.isEmpty {
            return Self.emptyChainResult(operation: operation, restriction: debugRestriction)
        }
        guard !tableChain.isEmpty else {
            return .error(HonestContract.encodeStateC(error: .channelsExhausted,
                hint: "No channel with delivery acknowledgement is available.",
                extras: ["operation": operation, "write_attempted": false]))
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
            await startDeferredMIDIGroupIfNeeded(retryHeld: operation.hasPrefix("midi."))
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

        // A Select probe can replace both memberships even if MCU declines and AX answers.
        // Keep a single snapshot across the configured chain, including compensation.
        // OSC insert bypass addresses a slot on the selected strip. Guard
        // that whole chain too, before OSC can move the surface selection.
        let oscBypass = operation == "plugin.set_bypass_verified" && chain.contains(.osc) && channels[.osc] != nil
        let oscSend = operation == "mixer.set_send_level_verified" && chain.contains(.osc) && channels[.osc] != nil
        if chain.contains(.mcu) || oscBypass || oscSend, let field = ControlSelection.fields[operation],
           let ax = channels[.accessibility] as? AccessibilityChannel, ax.guardsControlWrites {
            let ready = operationReadyChannels
            let selector = field.toggle && channels[.mcu] != nil ? self : nil
            let result = await ControlSelection.$toggleRouter.withValue(selector) {
                await ax.protectSurfaceChain(field, operation: operation, params: params) {
                    await self.executeChain(chain, operation: operation, params: params,
                                            operationReadyChannels: ready, mixerSelection: mixerSelection)
                }
            }
            if oscBypass, var body = decodedJSONObject(result.message), body["hc_schema"] == nil {
                body["hc_schema"] = HonestContract.schemaVersionV2
                body["operation"] = "logic_plugins.set_bypass_verified"
                return result.with(message: HonestContract.jsonString(body))
            }
            return result
        }
        if operation == "track.select" || operation == "track.rename" ||
            (operation == "track.stack" && (params["action"] == "create" || params["action"] == "move")) ||
            (chain.contains(.osc) && channels[.osc] != nil),
           let runtime = (channels[.accessibility] as? AccessibilityChannel)?.selectionRuntime {
            return await ControlSelection.withRegions(nil, operation: operation, runtime: runtime) {
                await self.executeChain(chain, operation: operation, params: params,
                                        operationReadyChannels: operationReadyChannels, mixerSelection: mixerSelection)
            }
        }
        return await executeChain(chain, operation: operation, params: params,
                                  operationReadyChannels: operationReadyChannels, mixerSelection: mixerSelection)
    }

    private func executeChain(_ chain: [ChannelID], operation: String, params: [String: String],
                              operationReadyChannels: Set<ChannelID>, mixerSelection: Bool) async -> ChannelResult {
        // Bracket the entire Select chain, including any compensated MCU probe.
        let observesSelection = ControlSelection.regions == nil
            && AccessibilityChannel.ObservedRegions.watches(operation)
        let axObserver = observesSelection ? channels[.accessibility] as? AccessibilityChannel : nil
        // Guarded writes share this observation with the selection loan.
        let observer = ControlSelection.fields[operation] != nil && axObserver?.guardsControlWrites == true
            ? nil : axObserver
        let initialRegions = await observer?.observedRegions()
        var lastError: String = "No channels available"
        // The FIRST typed refusal the router walked past, kept so a later channel's answer can
        // carry it. A preferred channel often knows exactly why it declined — `track.set_arm`'s
        // accessibility rung says "track 0 is exclusively selected, but Logic could not be confirmed
        // frontmost … the key was NOT posted" — and until now that sentence went only to a DEBUG
        // log while the caller received the next channel's vaguer answer. Measured 2026-09-14: that
        // gap cost hours of root-causing an operation that had described its own precondition.
        var walkedPastRefusal: (channel: String, error: String, hint: String)?
        // The latest typed refusal. A later channel's free-form text ("No keyboard shortcut mapped")
        // must not replace it as the reason (2026-12-08 review IME-04, IME-07).
        var typedReason: (channel: String, error: String, hint: String, message: String)?
        let isBypass = Self.bypassReadinessOps.contains(operation)
        // How many channels actually ran `execute` (#1906): one that answered alone is quoted
        // verbatim, whatever the length of the table row.
        var executedChannelCount = 0
        var axRefusal: String?
        var compensatedSelect: String?

        for channelID in chain {
            if operation == "track.set_automation", executedChannelCount > 0,
               let stop = OperationTraceContext.automationInterruption {
                return AutomationRefusal.result(stop, fields: decodedJSONObject(lastError) ?? [:])
            }
            guard let channel = channels[channelID] else {
                Log.debug("Channel \(channelID.rawValue) not registered, skipping", subsystem: "router")
                continue
            }

            if let failure = midiGroupStartFailures[channelID] {
                if isBypass {
                    return .error(HonestContract.encodeStateC(
                        error: .portUnavailable,
                        hint: "Channel \(channelID.rawValue) failed deferred startup: \(failure)",
                        extras: ["operation": operation, "write_attempted": false]
                    ))
                }
                lastError = "Channel \(channelID.rawValue): deferred startup failed: \(failure)"
                continue
            }

            if channelID == .mcu && mcuDeferred {
                if let failure = await startMCUForUse() {
                    if let refusal = mcuRefusal(operation) { return refusal.reportingAXRefusal(axRefusal) }
                    lastError = "Channel MCU: \(failure)"
                    continue
                }
            }

            var health: ChannelHealth
            if channelID == .mcu && mcuDeferred {
                health = .unavailable("MCU is deferred until an MCU write or consented setup")
            } else if let osc = channel as? OSCChannel {
                health = await osc.connectionHealthForRequest()
            } else {
                health = await channel.healthCheck()
            }
            // #1692: a just-started MCU has had no time to hear from Logic. Wait (bounded) for its
            // first feedback before refusing, so the first MCU call of a session is not lost.
            // Passive reads stay observational: they never wait or ask Logic again.
            if !health.available, channelID == .mcu, !mcuDeferred,
               let mcu = channel as? MCUChannel,
               await mcu.awaitFirstFeedback() != nil {
                health = await channel.healthCheck()
            }
            if health.available, let mcu = channel as? MCUChannel,
               await mcu.awaitInitialDisplay(for: operation) {
                health = await mcu.healthCheck()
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

            if channelID == .mcu, let refusal = mcuRefusal(operation) { return refusal.reportingAXRefusal(axRefusal) }
            var result: ChannelResult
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
                    guard await OperationTraceWriteBoundaryArm.commitIfArmed(route: (operation, channel)) else { return false }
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
                guard await OperationTraceWriteBoundaryArm.commitIfArmed(route: (operation, channel)) else {
                    return .error(HonestContract.encodeStateC(
                        error: .cancelled,
                        hint: "The request deadline won before this write channel started.",
                        extras: ["operation": operation, "write_attempted": false]
                    ))
                }
                if channelID == .mcu, let refusal = mcuRefusal(operation) { return refusal.reportingAXRefusal(axRefusal) }
                if channelID == .mcu, operation == "track.select" {
                    let ax = channels[.accessibility] as? AccessibilityChannel
                    result = await ControlSelection.$selectRuntime.withValue(ax?.selectionRuntime) {
                        await channel.execute(operation: operation, params: params)
                    }
                } else {
                    result = await channel.execute(operation: operation, params: params)
                }
            }
            #if DEBUG
            if case .only(let restricted) = Self.debugOnlyChannel, restricted == channelID {
                let line = "atlas-channel \(operation) \(channelID.rawValue)\n"
                FileHandle.standardError.write(Data(line.utf8))
            }
            #endif
            if channelID == .accessibility, chain.contains(.mcu), case .notSent(let message) = result {
                axRefusal = message
            } else if channelID == .mcu {
                result = result.reportingAXRefusal(axRefusal)
            }
            if operation == "track.select", !mixerSelection, channelResultIsVerified(result) {
                blockedPID = nil
            } else if channelID == .mcu, decodedJSONObject(result.message)?["selection_restored"] as? Bool == false {
                invalidateSelection()
            }
            if (operation == "track.select" || operation == "track.rename" || ControlSelection.fields[operation]?.toggle == true),
               let facts = decodedJSONObject(result.message),
               facts["reason"] as? String == "selection_changed" || facts["selection_error"] as? String == "readback_unavailable" {
                invalidateSelection(reason: facts["selection_error"] as? String ?? "selection_changed")
            }
            executedChannelCount += 1
            var completedAttributes = [
                "channel": channelID.rawValue,
                "outcome": result.isSuccess ? "success" : "error",
            ]
            completedAttributes.merge(Self.frontmostTraceAttributes(from: result.message)) { _, new in new }
            await OperationTraceContext.record(.channelCompleted, attributes: completedAttributes)
            switch result {
            case .success(var message):
                if let initialRegions, let after = await observer?.observedRegions() {
                    message = initialRegions.reportingChange(to: after, in: message)
                }
                Log.debug("\(operation) succeeded via \(channelID.rawValue)", subsystem: "router")
                // Keep the answering channel's state and verification flag. A prior compensated
                // Select belongs to the probe, not to the final AX selection.
                if channelID == .accessibility, operation == "track.select", params["index"] == "0",
                   (channel as? AccessibilityChannel)?.selectionRuntime?.usesMixerSelection != true,
                   channelResultIsVerified(result), let mcu = channels[.mcu] as? MCUChannel {
                    await mcu.observeAXBankZero()
                }
                if let compensatedSelect, let probe = decodedJSONObject(compensatedSelect) {
                    message = HonestContract.addExtras(["mcu_select_probe": probe], into: message)
                }
                guard let walkedPastRefusal else { return .success(message) }
                return .success(HonestContract.addExtras([
                    "fallback_from_channel": walkedPastRefusal.channel,
                    "fallback_from_error": walkedPastRefusal.error,
                    "fallback_from_hint": walkedPastRefusal.hint,
                ], into: message))
            case .error(let msg) where channelID == .mcu && operation == "track.select"
                && Self.restoredSelectProbe(msg):
                if axRefusal != nil { return result }
                // Select did reach Logic. The stale-bank probe has already put back the
                // verified prior selection. Only this compensated press can fall through.
                compensatedSelect = msg
                lastError = msg
                if let typed = Self.typedRefusal(from: msg) {
                    walkedPastRefusal = (channelID.rawValue, typed.error, typed.hint)
                    typedReason = (channelID.rawValue, typed.error, typed.hint, msg)
                }
            case .error(let msg):
                // It may have reached Logic, so nothing is sent again (`ChannelResult`).
                Log.debug("\(operation) failed via \(channelID.rawValue): \(msg)", subsystem: "router")
                // A directed arm press may have reached Logic. Retain the attempted
                // write and the MCU binding refusal instead of reporting no route.
                if operation == "track.set_arm", channelID == .accessibility,
                   let body = decodedJSONObject(msg), body["state"] as? String == "B",
                   body["write_attempted"] as? Bool == true {
                    guard let walkedPastRefusal else { return result }
                    return .error(HonestContract.addExtras([
                        "fallback_from_channel": walkedPastRefusal.channel,
                        "fallback_from_error": walkedPastRefusal.error,
                        "fallback_from_hint": walkedPastRefusal.hint,
                    ], into: msg))
                }
                return HonestContract.stateCErrorCode(msg) != nil
                    ? result
                    : .error(Self.failureEnvelope(operation: operation, hint: msg, lastError: msg))
            case .notSent(let msg):
                Log.debug("\(operation) not sent via \(channelID.rawValue): \(msg), trying next", subsystem: "router")
                lastError = msg
                if let typed = Self.typedRefusal(from: msg) {
                    if walkedPastRefusal == nil {
                        walkedPastRefusal = (channelID.rawValue, typed.error, typed.hint)
                    }
                    typedReason = (channelID.rawValue, typed.error, typed.hint, msg)
                }
            }
        }

        if let compensatedSelect { return ChannelResult.error(compensatedSelect).reportingAXRefusal(axRefusal) }
        if executedChannelCount == 1, HonestContract.stateCErrorCode(lastError) != nil {
            return .error(lastError)
        }
        var extras: [String: Any] = ["write_attempted": false]
        if let typedReason {
            extras["failed_channel"] = typedReason.channel
            extras["failed_error"] = typedReason.error
            if lastError != typedReason.message { extras["last_channel_error"] = lastError }
        }
        let exhausted = ChannelResult.error(Self.failureEnvelope(
            operation: operation, hint: typedReason?.hint ?? lastError,
            lastError: typedReason?.message ?? lastError, extras: extras
        ))
        return executedChannelCount > 1 ? exhausted.reportingAXRefusal(axRefusal) : exhausted
    }

    private static func restoredSelectProbe(_ message: String) -> Bool {
        guard HonestContract.stateCErrorCode(message) == "bank_walk_unverified",
              let fields = decodedJSONObject(message) else { return false }
        return fields["operation"] as? String == "track.select"
            && fields["write_attempted"] as? Bool == true
            && fields["selection_probe_attempted"] as? Bool == true
            && (fields["selection_before"] as? Int != nil || (fields["selection_before_tracks"] as? [Int])?.isEmpty == false)
            && fields["selection_restored"] as? Bool == true
    }

    /// v3.4.5-rc5 (Issues #10/#11): an answer without a Honest Contract envelope gets one, so external
    /// tooling can branch on a structured code. `last_error` keeps the channel's own text.
    private static func failureEnvelope(
        operation: String, hint: String, lastError: String, extras: [String: Any] = [:]
    ) -> String {
        HonestContract.encodeStateC(
            error: .channelsExhausted,
            hint: hint,
            extras: extras.merging([
                "operation": operation,
                "last_error": lastError,
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
                "safe_to_retry": false,
            ]) { _, new in new }
        )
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

    /// Get health status for all registered channels.
    /// `askingLogic` waits for one real answer from Logic. Only the health answer to a user does: a repair's preflight
    /// reads the same report, and one missed read must not refuse the whole plan as `route_unavailable`.
    func healthReport(askingLogic: Bool = false) async -> [ChannelID: ChannelHealth] {
        var report: [ChannelID: ChannelHealth] = [:]
        for (id, channel) in channels {
            if id == .mcu && mcuDeferred {
                report[id] = .unavailable("MCU is deferred until an MCU write or consented setup")
            } else if Self.deferredMIDIGroup.contains(id), midiGroupDeferred {
                report[id] = .unavailable("MIDI endpoint startup is deferred until routed demand")
            } else if heldMIDIPorts.contains(id) {
                report[id] = .unavailable("MIDI port held by another server, tried again at the next MIDI command")
            } else if let failure = midiGroupStartFailures[id] {
                report[id] = .unavailable("Deferred MIDI endpoint startup failed: \(failure)")
            } else if askingLogic, let ax = channel as? AccessibilityChannel {
                report[id] = await ax.connectionHealth(probe: true)
            } else {
                report[id] = await channel.healthCheck()
            }
        }
        return report
    }
}

extension ChannelResult {
    func reportingAXRefusal(_ refusal: String?) -> ChannelResult {
        guard let refusal, var body = decodedJSONObject(message) else { return self }
        if let fields = decodedJSONObject(refusal) { body["ax_refusal"] = fields }
        else { body["ax_refusal"] = refusal }
        return with(message: HonestContract.jsonString(body))
    }
}
