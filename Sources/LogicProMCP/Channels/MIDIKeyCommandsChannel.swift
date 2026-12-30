import Foundation

struct KeyCmdTransportReadiness: Sendable {
    let available: Bool
    let detail: String
}

/// Protocol for Key Commands MIDI transport — send-only.
protocol KeyCmdTransportProtocol: Actor {
    func prepare() async throws
    func send(_ bytes: [UInt8]) async throws
    func readiness() async -> KeyCmdTransportReadiness
    func sendPreparedLearn(_ bytes: [UInt8], stillArmed: @Sendable () -> Bool) throws
}

extension KeyCmdTransportProtocol {
    // A transport without a synchronous guarded send cannot participate in Learn.
    func sendPreparedLearn(_ bytes: [UInt8], stillArmed: @Sendable () -> Bool) throws {
        throw CancellationError()
    }
}

/// MIDI Key Commands channel: triggers Logic Pro key commands via MIDI CC on Channel 16.
/// Each operation maps to a specific CC# (§4.11 mapping table).
actor MIDIKeyCommandsChannel: KeyCmdCCChannel, OperationReadinessProviding {
    nonisolated let id = ChannelID.midiKeyCommands

    let transport: any KeyCmdTransportProtocol
    let approvalStore: any ManualValidationStoring
    private let history: MIDIKeyCommandBindingHistory?
    private var recordedIdentity: MIDIKeyCommandBindingHistory.Identity?
    private var recordedOperations: Set<String> = []
    private var verifiedOperations: Set<String> = []
    private let logicPID: (@Sendable () -> pid_t?)?
    private var verifiedPID: pid_t?
    private var stopping = false
    private var verifiedExecutionsInFlight = 0
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        transport: any KeyCmdTransportProtocol,
        approvalStore: any ManualValidationStoring = ManualValidationStore(),
        history: MIDIKeyCommandBindingHistory? = nil,
        logicPID: (@Sendable () -> pid_t?)? = nil
    ) {
        self.history = history
        self.logicPID = logicPID
        self.transport = transport
        self.approvalStore = approvalStore
    }

    /// Operation → CC# mapping table (PRD §4.11).
    /// MIDI Channel 16, CC 20-99.
    static let mappingTable: [String: UInt8] = [
        // Track creation (CC 20-25)
        "track.create_audio":           20,
        "track.create_instrument":      21,
        "track.create_external_midi":   22,
        "track.create_stack":           25,

        // Editing (CC 30-37)
        "edit.split":                   35,
        "edit.bounce_in_place":         37,

        // Piano roll / MIDI editing (CC 43-44). CC 40 cannot carry a quantize grid.
        "edit.toggle_step_input":       44,

        // View toggles (CC 50-58)
        "view.toggle_mixer":            50,
        "view.toggle_piano_roll":       51,
        "view.toggle_smart_controls":   54,
        "view.toggle_library":          55,
        "view.toggle_inspector":        56,
        "view.toggle_automation":       57,
        "view.toggle_plugin_windows":   58,

        // Project (CC 60-63)
        "project.save_as":              61,

        // Transport extras (CC 70-73)
        //
        // NOTE: "transport.set_tempo" is intentionally NOT mapped here. Logic's
        // CC-based key-command fallback cannot convey the tempo value, so firing
        // CC 70 would silently do nothing useful (Logic just triggers whatever
        // the user bound to CC 70, ignoring the BPM parameter). set_tempo must
        // go through the Accessibility channel which writes the actual value.
        "transport.capture_recording":  73,

        // Note manipulation (CC 90-93)
        "note.up_semitone":             90,
        "note.down_semitone":           91,
        "note.up_octave":              92,
        "note.down_octave":            93,

        // Additional mappings (CC 94-99) — router-keycmd gap fill
        "edit.normalize":               96,
        "transport.toggle_metronome":   98,

        // Navigation (reusing CC range with CH16 — no conflict)
        "nav.goto_marker":              38,
        "nav.create_marker":            39,
        "nav.zoom_to_fit":              46,

        // Track/View/Automation extras
        "track.create_drummer":         26,
        "view.toggle_score_editor":     59,
        "view.toggle_step_editor":      48,
        "automation.set_mode":          84,
        "automation.toggle_view":       85,
    ]

    func start() async throws {
        let readiness = try await prepareTransportForStart()
        stopping = false
        Log.info(
            "MIDIKeyCommands channel started (\(Self.mappingTable.count) commands mapped) — \(readiness.detail)",
            subsystem: "keycmd"
        )
    }

    func sendLearnValue(
        _ bytes: [UInt8], entry: MIDIKeyCommandBindingCatalog.Entry,
        stillArmed: @Sendable () -> Bool,
        authorized: @Sendable () async -> Bool
    ) async throws {
        guard MIDIKeyCommandBindingCatalog.learnable.contains(entry),
              Self.mappingTable[entry.operation] == entry.cc,
              bytes == [0xB0 | Self.midiChannel, entry.cc, 127],
              !stopping, !Task.isCancelled else { throw CancellationError() }
        verifiedExecutionsInFlight += 1
        defer { finishVerifiedExecution() }
        guard await authorized(), !stopping, !Task.isCancelled else { throw CancellationError() }
        try await transport.sendPreparedLearn(bytes, stillArmed: stillArmed)
    }

    func stop() async {
        invalidateBinding(operation: MIDIKeyCommandBindingCatalog.split.operation)
        stopping = true
        verifiedOperations.removeAll()
        recordedIdentity = nil
        recordedOperations.removeAll()
        if verifiedExecutionsInFlight > 0 {
            await withCheckedContinuation { continuation in
                stopWaiters.append(continuation)
            }
        }
        Log.info("MIDIKeyCommands channel stopped", subsystem: "keycmd")
    }

    func invalidateBinding(operation: String) {
        if operation == MIDIKeyCommandBindingCatalog.split.operation {
            splitLearn = nil
            pendingSplit = nil
        }
        verifiedOperations.remove(operation)
    }

    // Only a fresh Learn through this instance can authorize the first requested edit.
    // Never promote a label or a saved history entry to an executable binding.
    private typealias SplitBinding = (pid: pid_t, identity: MIDIKeyCommandBindingHistory.Identity)
    private var splitLearn: SplitBinding?
    private var pendingSplit: SplitBinding?

    func bindingIdentity() -> MIDIKeyCommandBindingHistory.Identity? { history?.identity() }

    func rememberSplit(_ proof: MIDIKeyCommandLearnSession.Proof, pid: pid_t?,
                       identity: MIDIKeyCommandBindingHistory.Identity) -> Bool {
        invalidateBinding(operation: MIDIKeyCommandBindingCatalog.split.operation)
        guard proof.entry == MIDIKeyCommandBindingCatalog.split, !stopping, !Task.isCancelled,
              let pid, bindingPID() == pid, bindingIdentity() == identity else { return false }
        splitLearn = (pid, identity)
        return true
    }

    func sendSplit(pid: pid_t, authorized: @Sendable () async -> Bool) async -> ChannelResult? {
        let operation = MIDIKeyCommandBindingCatalog.split.operation
        verifiedExecutionsInFlight += 1
        defer { finishVerifiedExecution() }
        guard !stopping, let learned = splitLearn else { return nil }
        func stillCurrent() -> Bool {
            guard let current = splitLearn, current == learned, bindingPID() == pid,
                  learned.pid == pid, learned.identity == bindingIdentity() else {
                invalidateBinding(operation: operation)
                return false
            }
            return true
        }
        guard stillCurrent(), await transport.readiness().available, await authorized(),
              !stopping, !Task.isCancelled, stillCurrent(),
              OperationTraceContext.routePermittedAfterDeadlineEffect(),
              await OperationTraceWriteBoundaryArm.commitIfArmed(route: (operation, self)),
              !stopping, !Task.isCancelled, stillCurrent() else { return nil }
        invalidateBinding(operation: operation)
        pendingSplit = learned
        let sent = await execute(operation: operation, params: [:], verified: true)
        if !sent.isSuccess { pendingSplit = nil }
        return sent
    }

    func confirmSplit(pid: pid_t, authorized: @Sendable () -> Bool) -> Bool {
        let operation = MIDIKeyCommandBindingCatalog.split.operation
        guard let pending = pendingSplit, pending.pid == pid,
              recordVerifiedBinding(operation: operation, pid: pid, authorized: authorized) else {
            invalidateBinding(operation: operation)
            return false
        }
        pendingSplit = nil
        splitLearn = pending
        return true
    }

    /// Keep both verification presses on the instance and Logic process that learned the CC.
    func bindingPID() -> pid_t? { logicPID?() }

    func probeMetronome(pid: pid_t?, authorized: @Sendable () async -> Bool) async -> ChannelResult? {
        guard !stopping else { return nil }
        verifiedExecutionsInFlight += 1
        defer { finishVerifiedExecution() }
        guard await transport.readiness().available, await authorized(), !stopping, !Task.isCancelled,
              logicPID == nil || (pid != nil && bindingPID() == pid) else { return nil }
        return await execute(operation: "transport.toggle_metronome", params: [:], verified: true)
    }

    /// Record only catalog operations that were functionally verified through this
    /// actor's owned transport during the current process lifetime.
    @discardableResult
    func recordVerifiedBinding(operation: String, pid: pid_t? = nil,
                               authorized: @Sendable () -> Bool = { true }) -> Bool {
        guard !stopping, !Task.isCancelled, authorized(),
              logicPID == nil || (pid != nil && bindingPID() == pid),
              MIDIKeyCommandBindingCatalog.learnable.contains(where: { $0.operation == operation }) else {
            return false
        }
        let current = history?.identity()
        if operation == MIDIKeyCommandBindingCatalog.split.operation {
            guard let pending = pendingSplit, pending.pid == pid, current == pending.identity else { return false }
        }
        if verifiedPID != pid || recordedIdentity != current { verifiedOperations.removeAll() }
        verifiedPID = pid
        verifiedOperations.insert(operation)
        // Losing diagnostic history must not turn a completed verification into a retry.
        guard let history, let current else {
            recordedIdentity = nil
            recordedOperations.removeAll()
            return true
        }
        if recordedIdentity != current {
            recordedOperations.removeAll()
            recordedIdentity = current
        }
        recordedOperations.formUnion(history.operations(for: current))
        recordedOperations.insert(operation)
        do {
            try history.save(recordedOperations, for: current)
        } catch {
            Log.warn("Could not save MIDI binding history", subsystem: "keycmd")
        }
        return true
    }

    func isReady(operation: String) -> Bool {
        guard !stopping, verifiedOperations.contains(operation) else { return false }
        guard verifiedPID == bindingPID(), recordedIdentity == history?.identity() else {
            invalidateBinding(operation: operation)
            return false
        }
        return true
    }

    func executeIfReady(
        operation: String,
        params: [String: String],
        beforeExecution: @escaping @Sendable () async -> Bool
    ) async -> OperationReadyExecution {
        guard operation != MIDIKeyCommandBindingCatalog.split.operation, params["state_known"] != "false", isReady(operation: operation) else {
            return .notReady
        }
        verifiedExecutionsInFlight += 1
        defer { finishVerifiedExecution() }

        guard await beforeExecution(), isReady(operation: operation) else {
            return .notReady
        }
        let result = await execute(operation: operation, params: params, verified: true)
        if !result.isSuccess { invalidateBinding(operation: operation) }
        return .executed(result)
    }

    private func finishVerifiedExecution() {
        precondition(verifiedExecutionsInFlight > 0)
        verifiedExecutionsInFlight -= 1
        guard verifiedExecutionsInFlight == 0 else { return }
        let waiters = stopWaiters
        stopWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    private static func verifiedMappedSendFailure(
        _ error: any Error,
        operation: String,
        phase: String,
        writeAttempted: Bool
    ) -> ChannelResult {
        .error(HonestContract.encodeStateC(
            error: .axWriteFailed,
            hint: "Verified MIDI key-command \(phase) send failed for \(operation): \(error)",
            extras: [
                "operation": operation,
                "phase": phase,
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "fallback_unsafe": true,
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
                "safe_to_retry": !writeAttempted,
                "write_attempted": writeAttempted,
            ]
        ))
    }

    private static func mappedTerminalFailure(
        _ error: HonestContract.FailureError,
        operation: String,
        hint: String,
        writeAttempted: Bool
    ) -> ChannelResult {
        let message = HonestContract.encodeStateC(
            error: error,
            hint: hint,
            extras: [
                "operation": operation,
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
                "safe_to_retry": false,
                "write_attempted": writeAttempted,
            ]
        )
        return writeAttempted ? .error(message) : .notSent(message)
    }

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        guard operation != MIDIKeyCommandBindingCatalog.split.operation else {
            return Self.mappedTerminalFailure(.unsupportedState, operation: operation,
                                              hint: "Split needs a verified Tracks target.", writeAttempted: false)
        }
        return await execute(
            operation: operation,
            params: params,
            verified: !stopping && verifiedOperations.contains(operation)
        )
    }

    private func execute(
        operation: String,
        params: [String: String],
        verified: Bool
    ) async -> ChannelResult {
        // T6 (PRD Issue#1 §4.3 / AC-1.1) — direct MIDI send path for the
        // 7 "midi.*.keycmd" ops. These bypass the CC mapping table and
        // push raw MIDI bytes through the KeyCmd virtual transport. The
        // KeyCmd port is send-only with no echo, so every success is
        // encoded as Honest Contract State B `send_only_no_readback`.
        if operation.hasSuffix(".keycmd"), operation.hasPrefix("midi.") {
            return await executeDirectSend(operation: operation, params: params)
        }

        guard let cc = Self.mappingTable[operation] else {
            return Self.mappedTerminalFailure(
                .notImplemented,
                operation: operation,
                hint: "No MIDI Key Command mapping for: \(operation)",
                writeAttempted: false
            )
        }

        // CC message on channel 16: 0xBF = CC status on ch15 (zero-indexed)
        let bytes: [UInt8] = [0xB0 | Self.midiChannel, cc, 0x7F]
        let releaseBytes: [UInt8] = [0xB0 | Self.midiChannel, cc, 0x00]

        do {
            try await transport.send(bytes)
        } catch {
            if verified {
                return Self.verifiedMappedSendFailure(
                    error, operation: operation, phase: "press", writeAttempted: true
                )
            }
            return Self.mappedTerminalFailure(
                .axWriteFailed,
                operation: operation,
                hint: "Failed to send key command for \(operation): \(error)",
                writeAttempted: true
            )
        }
        do {
            // Send CC value 0 to "release" (some Logic Pro commands need note-off style)
            try await transport.send(releaseBytes)
        } catch {
            if verified {
                return Self.verifiedMappedSendFailure(
                    error, operation: operation, phase: "release", writeAttempted: true
                )
            }
            return Self.mappedTerminalFailure(
                .axWriteFailed,
                operation: operation,
                hint: "Failed to send key command for \(operation): \(error)",
                writeAttempted: true
            )
        }

        // v3.1.1 (P2-3) — wrap success in a Honest Contract State B envelope
        // so the wire format matches AX / MCU / AppleScript channels. MIDI
        // Key Commands fire CCs blindly into Logic; we can't read back what
        // (if anything) Logic actually did with them, so all successes are
        // `verified:false / readback_unavailable`. Free-text legacy form is
        // preserved inside the `raw` field for diagnostic continuity.
        return .success(HonestContract.encodeStateB(
            reason: .readbackUnavailable,
            extras: [
                "operation": operation,
                "method": "midi_key_command",
                "cc": Int(cc),
                "channel": 16,
                "raw": "Key command triggered: \(operation) (CC \(cc) CH 16)"
            ]
        ))
    }

    // MARK: - T6 direct-send path

    /// Routes the 7 `midi.*.keycmd` ops to wire-byte construction + raw
    /// transport.send. Channel param arriving here is already a wire byte
    /// (0..15); the dispatcher (T5) handles the 1-based → 0-based shift.
    /// All successes return Honest Contract State B `send_only_no_readback`
    /// because the KeyCmd port gives no echo back from Logic.
    private func executeDirectSend(
        operation: String,
        params: [String: String]
    ) async -> ChannelResult {
        switch operation {
        case "midi.send_cc.keycmd":
            return await sendCCDirect(params: params)
        case "midi.send_note.keycmd":
            return await sendNoteDirect(params: params)
        case "midi.send_chord.keycmd":
            return await sendChordDirect(params: params)
        case "midi.send_program_change.keycmd":
            return await sendProgramChangeDirect(params: params)
        case "midi.send_pitch_bend.keycmd":
            return await sendPitchBendDirect(params: params)
        case "midi.send_aftertouch.keycmd":
            return await sendAftertouchDirect(params: params)
        case "midi.play_sequence.keycmd":
            return await playSequenceDirect(params: params)
        default:
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "Unknown midi.*.keycmd operation: \(operation)",
                extras: ["operation": operation]
            ))
        }
    }

    // MARK: Wire-byte builders

    /// Build a 3-byte CC message: status (0xB0|ch), controller, value.
    private func buildCCBytes(channel: UInt8, controller: UInt8, value: UInt8) -> [UInt8] {
        [0xB0 | (channel & 0x0F), controller, value]
    }

    /// Build a 3-byte Note On: status (0x90|ch), note, velocity.
    private func buildNoteOnBytes(channel: UInt8, note: UInt8, velocity: UInt8) -> [UInt8] {
        [0x90 | (channel & 0x0F), note, velocity]
    }

    /// Build a 3-byte Note Off: status (0x80|ch), note, vel=0.
    private func buildNoteOffBytes(channel: UInt8, note: UInt8) -> [UInt8] {
        [0x80 | (channel & 0x0F), note, 0]
    }

    // MARK: Send helpers

    /// Shared State C envelope for a KeyCmd transport send failure. Every
    /// direct-send op emits the byte-identical `ax_write_failed` code + hint,
    /// so the pinned string lives here once.
    private func failSend(operation: String, error: any Error) -> ChannelResult {
        .error(HonestContract.encodeStateC(
            error: .axWriteFailed,
            hint: "KeyCmd transport send failed: \(error)",
            extras: ["operation": operation]
        ))
    }

    /// Run a transport send, returning `nil` on success or a `failSend`
    /// envelope on throw. Collapses the repeated do/catch around a single send
    /// into a `guard`.
    private func runValidated(
        operation: String,
        _ body: () async throws -> Void
    ) async -> ChannelResult? {
        do {
            try await body()
            return nil
        } catch {
            return failSend(operation: operation, error: error)
        }
    }

    // MARK: Per-op handlers

    private func sendCCDirect(params: [String: String]) async -> ChannelResult {
        guard let controller = params["controller"].flatMap(UInt8.init), controller <= 127,
              let value = params["value"].flatMap(UInt8.init), value <= 127,
              let channel = params["channel"].flatMap(UInt8.init), channel <= 15 else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "send_cc.keycmd requires controller (0-127), value (0-127), channel (0-15 wire byte)",
                extras: ["operation": "midi.send_cc.keycmd"]
            ))
        }
        let split = MIDIKeyCommandBindingCatalog.split
        if channel == Self.midiChannel, controller == split.cc, value == split.value {
            return Self.mappedTerminalFailure(.unsupportedState, operation: "midi.send_cc.keycmd",
                                              hint: "Use edit.split with a verified Tracks target.", writeAttempted: false)
        }
        let bytes = buildCCBytes(channel: channel, controller: controller, value: value)
        if let failure = await runValidated(operation: "midi.send_cc.keycmd", { try await transport.send(bytes) }) {
            return failure
        }
        return .success(HonestContract.encodeStateB(reason: .sendOnlyNoReadback, extras: [
            "operation": "midi.send_cc.keycmd",
            "via": "midi-keycmd-direct-send",
            "controller": Int(controller),
            "value": Int(value),
            "channel_wire": Int(channel),
        ]))
    }

    private func sendNoteDirect(params: [String: String]) async -> ChannelResult {
        guard let note = params["note"].flatMap(UInt8.init), note <= 127,
              let velocity = params["velocity"].flatMap(UInt8.init), velocity <= 127,
              let channel = params["channel"].flatMap(UInt8.init), channel <= 15 else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "send_note.keycmd requires note (0-127), velocity (0-127), channel (0-15 wire byte)",
                extras: ["operation": "midi.send_note.keycmd"]
            ))
        }
        // duration_ms is capped at 30s to match CoreMIDIChannel send_note.
        let durationMs = min(params["duration_ms"].flatMap(UInt64.init) ?? 250, 30_000)
        // #1692: like send_chord, a cancelled request starts no note, and a cancel during the
        // hold ends it early with its Note Off and says so.
        if Task.isCancelled {
            return .error(HonestContract.encodeStateC(
                error: .cancelled,
                hint: "send_note.keycmd cancelled before its note-on; nothing was sent",
                extras: ["operation": "midi.send_note.keycmd", "cancelled": true, "write_attempted": false,
                         "note_on_count": 0, "note_off_count": 0]
            ))
        }
        if let failure = await runValidated(operation: "midi.send_note.keycmd", {
            try await transport.send(buildNoteOnBytes(channel: channel, note: note, velocity: velocity))
        }) {
            return failure
        }
        try? await Task.sleep(nanoseconds: durationMs * 1_000_000)
        do {
            try await transport.send(buildNoteOffBytes(channel: channel, note: note))
        } catch {
            // The note-on already sounded; best-effort a second note-off before
            // surfacing the failure so a transient KeyCmd transport error still
            // attempts to silence the note (mirrors the CoreMIDI send_note path).
            // State C stays truthful — the reliable note-off could not be confirmed.
            let cleanup = await attemptKeyCmdNoteCleanup([note], channel: channel)
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "KeyCmd transport note-off send failed after note-on: \(error)",
                extras: terminalPartialSendExtras([
                    "operation": "midi.send_note.keycmd",
                    "note_off_failed": true,
                    "note_on_sent": true,
                ],
                    noteOnCountSent: 1,
                    cleanup: cleanup,
                    priorCleanupSendFailures: 1
                )
            ))
        }
        if Task.isCancelled {
            return .error(HonestContract.encodeStateC(
                error: .cancelled,
                hint: "send_note.keycmd cancelled during its hold; the note-on got its note-off",
                extras: ["operation": "midi.send_note.keycmd", "cancelled": true,
                         "note_on_count": 1, "note_off_count": 1]
            ))
        }
        return .success(HonestContract.encodeStateB(reason: .sendOnlyNoReadback, extras: [
            "operation": "midi.send_note.keycmd",
            "via": "midi-keycmd-direct-send",
            "note": Int(note),
            "velocity": Int(velocity),
            "channel_wire": Int(channel),
            "duration_ms": Int(durationMs),
        ]))
    }

    private func sendChordDirect(params: [String: String]) async -> ChannelResult {
        let notesStr = params["notes"] ?? ""
        let parsed = notesStr
            .split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard !parsed.isEmpty, parsed.count <= 128, parsed.allSatisfy({ (0...127).contains($0) }) else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "send_chord.keycmd 'notes' must be 1..128 ints in 0..127 (CSV)",
                extras: ["operation": "midi.send_chord.keycmd"]
            ))
        }
        guard let velocity = params["velocity"].flatMap(UInt8.init), velocity <= 127,
              let channel = params["channel"].flatMap(UInt8.init), channel <= 15 else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "send_chord.keycmd requires velocity (0-127) and channel (0-15 wire byte)",
                extras: ["operation": "midi.send_chord.keycmd"]
            ))
        }
        let durationMs = min(params["duration_ms"].flatMap(UInt64.init) ?? 500, 30_000)
        let notes = parsed.map { UInt8($0) }
        var startedNotes: [UInt8] = []
        for note in notes {
            // #1692: a cancelled request starts no further notes; the ones already on get offs below.
            if Task.isCancelled { break }
            do {
                try await transport.send(buildNoteOnBytes(channel: channel, note: note, velocity: velocity))
                startedNotes.append(note)
            } catch {
                let cleanup = await attemptKeyCmdNoteCleanup(startedNotes, channel: channel)
                return .error(HonestContract.encodeStateC(
                    error: .axWriteFailed,
                    hint: "KeyCmd transport chord note-on send failed after \(startedNotes.count) note-ons: \(error)",
                    extras: terminalPartialSendExtras([
                        "operation": "midi.send_chord.keycmd",
                        "note_on_count_requested": notes.count,
                    ],
                        noteOnCountSent: startedNotes.count,
                        cleanup: cleanup
                    )
                ))
            }
        }
        if durationMs > 0, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: durationMs * 1_000_000)
        }
        if let failure = await sendKeyCmdNoteOffs(startedNotes, channel: channel) {
            // Best-effort re-send of every note-off before surfacing the failure
            // so a transient transport error still attempts to silence the chord
            // (mirrors the CoreMIDI send_chord path). State C stays truthful.
            let cleanup = await attemptKeyCmdNoteCleanup(startedNotes, channel: channel)
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "KeyCmd transport note-off send failed after chord note-ons: \(failure.firstError)",
                extras: terminalPartialSendExtras([
                    "operation": "midi.send_chord.keycmd",
                    "note_off_failed": true,
                    "failed_note_off_count": failure.count,
                    "note_on_count": startedNotes.count,
                ],
                    noteOnCountSent: startedNotes.count,
                    cleanup: cleanup,
                    priorCleanupSendFailures: failure.count
                )
            ))
        }
        if Task.isCancelled {
            return .error(HonestContract.encodeStateC(
                error: .cancelled,
                hint: "send_chord.keycmd cancelled after \(startedNotes.count) of \(notes.count) note-ons; each sent note-on got its note-off",
                extras: ["operation": "midi.send_chord.keycmd", "cancelled": true,
                         "note_on_count": startedNotes.count, "note_off_count": startedNotes.count]
            ))
        }
        return .success(HonestContract.encodeStateB(reason: .sendOnlyNoReadback, extras: [
            "operation": "midi.send_chord.keycmd",
            "via": "midi-keycmd-direct-send",
            "note_count": notes.count,
            "channel_wire": Int(channel),
            "duration_ms": Int(durationMs),
        ]))
    }

    private func sendProgramChangeDirect(params: [String: String]) async -> ChannelResult {
        guard let program = params["program"].flatMap(UInt8.init), program <= 127,
              let channel = params["channel"].flatMap(UInt8.init), channel <= 15 else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "send_program_change.keycmd requires program (0-127) and channel (0-15 wire byte)",
                extras: ["operation": "midi.send_program_change.keycmd"]
            ))
        }
        // Program Change is 2 bytes: status (0xC0|ch), program.
        let bytes: [UInt8] = [0xC0 | (channel & 0x0F), program]
        if let failure = await runValidated(operation: "midi.send_program_change.keycmd", { try await transport.send(bytes) }) {
            return failure
        }
        return .success(HonestContract.encodeStateB(reason: .sendOnlyNoReadback, extras: [
            "operation": "midi.send_program_change.keycmd",
            "via": "midi-keycmd-direct-send",
            "program": Int(program),
            "channel_wire": Int(channel),
        ]))
    }

    private func sendPitchBendDirect(params: [String: String]) async -> ChannelResult {
        // PRD §4.3: value is 0..16383 absolute (center=8192), wire-encoded as
        // LSB(value & 0x7F) + MSB(value >> 7).
        guard let raw = params["value"].flatMap(Int.init), (0...16383).contains(raw),
              let channel = params["channel"].flatMap(UInt8.init), channel <= 15 else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "send_pitch_bend.keycmd requires value (0..16383, center=8192) and channel (0-15 wire byte)",
                extras: ["operation": "midi.send_pitch_bend.keycmd"]
            ))
        }
        let lsb = UInt8(raw & 0x7F)
        let msb = UInt8((raw >> 7) & 0x7F)
        let bytes: [UInt8] = [0xE0 | (channel & 0x0F), lsb, msb]
        if let failure = await runValidated(operation: "midi.send_pitch_bend.keycmd", { try await transport.send(bytes) }) {
            return failure
        }
        return .success(HonestContract.encodeStateB(reason: .sendOnlyNoReadback, extras: [
            "operation": "midi.send_pitch_bend.keycmd",
            "via": "midi-keycmd-direct-send",
            "value": raw,
            "channel_wire": Int(channel),
        ]))
    }

    private func sendAftertouchDirect(params: [String: String]) async -> ChannelResult {
        // Channel pressure (not poly aftertouch): 2-byte 0xD0|ch, pressure.
        guard let pressure = (params["value"] ?? params["pressure"]).flatMap(UInt8.init),
              pressure <= 127,
              let channel = params["channel"].flatMap(UInt8.init), channel <= 15 else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "send_aftertouch.keycmd requires value (0-127) and channel (0-15 wire byte)",
                extras: ["operation": "midi.send_aftertouch.keycmd"]
            ))
        }
        let bytes: [UInt8] = [0xD0 | (channel & 0x0F), pressure]
        if let failure = await runValidated(operation: "midi.send_aftertouch.keycmd", { try await transport.send(bytes) }) {
            return failure
        }
        return .success(HonestContract.encodeStateB(reason: .sendOnlyNoReadback, extras: [
            "operation": "midi.send_aftertouch.keycmd",
            "via": "midi-keycmd-direct-send",
            "value": Int(pressure),
            "channel_wire": Int(channel),
        ]))
    }

    private func playSequenceDirect(params: [String: String]) async -> ChannelResult {
        // T3 Result API — strict whole-parse-fail. Any malformed segment
        // surfaces as State C invalid_params (no notes sent), so the agent
        // gets a precise diagnostic instead of a partial dispatch.
        let notesStr = params["notes"] ?? ""
        guard !notesStr.isEmpty else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "play_sequence.keycmd 'notes' must be 'pitch,offsetMs,durMs[,vel[,ch]];...'",
                extras: ["operation": "midi.play_sequence.keycmd"]
            ))
        }
        let events: [NoteSequenceParser.ParsedNote]
        switch NoteSequenceParser.parse(notesStr) {
        case .success(let parsed):
            events = parsed
        case .failure(let err):
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "play_sequence.keycmd: \(err.hint)",
                extras: ["operation": "midi.play_sequence.keycmd"]
            ))
        }
        guard !events.isEmpty else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "play_sequence.keycmd 'notes' parsed empty",
                extras: ["operation": "midi.play_sequence.keycmd"]
            ))
        }
        guard events.count <= 256 else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "play_sequence.keycmd 'notes' count must be ≤ 256 (got \(events.count))",
                extras: ["operation": "midi.play_sequence.keycmd"]
            ))
        }
        if let violation = NoteSequenceParser.realtimeTimingViolation(in: events) {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "play_sequence.keycmd: \(violation)",
                extras: ["operation": "midi.play_sequence.keycmd"]
            ))
        }

        // Tight-rhythm scheduler — same shape as CoreMIDIChannel.play_sequence.
        // Note Off tasks are retained and awaited so send failures are visible
        // to the caller instead of being dropped in detached `try?` work.
        let startNs = DispatchTime.now().uptimeNanoseconds
        let transport = self.transport
        var noteOffTasks: [Task<Void, Error>] = []
        var startedEvents: [NoteSequenceParser.ParsedNote] = []
        for event in events {
            let targetNs = startNs + UInt64(event.offsetMs) * 1_000_000
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if targetNs > nowNs {
                try? await Task.sleep(nanoseconds: targetNs - nowNs)
            }
            if Task.isCancelled { break }
            let onBytes = buildNoteOnBytes(channel: event.channel, note: event.pitch, velocity: event.velocity)
            do {
                try await transport.send(onBytes)
                startedEvents.append(event)
            } catch {
                let settledFailure = await settleSequenceNoteOffs(noteOffTasks)
                let cleanup = await attemptKeyCmdNoteCleanup(
                    startedEvents.map(\.pitch),
                    channels: startedEvents.map(\.channel)
                )
                return .error(HonestContract.encodeStateC(
                    error: .axWriteFailed,
                    hint: "KeyCmd transport sequence note-on send failed after \(startedEvents.count) note-ons: \(error)",
                    extras: terminalPartialSendExtras([
                        "operation": "midi.play_sequence.keycmd",
                        "phase": "note_on",
                        "note_on_failed": true,
                        "note_on_count_requested": events.count,
                        "failed_note_off_count": settledFailure?.count ?? 0,
                    ],
                        noteOnCountSent: startedEvents.count,
                        cleanup: cleanup,
                        priorCleanupSendFailures: settledFailure?.count ?? 0
                    )
                ))
            }
            let pitch = event.pitch
            let ch = event.channel
            let durNs = UInt64(event.durationMs) * 1_000_000
            let offBytes = buildNoteOffBytes(channel: ch, note: pitch)
            noteOffTasks.append(Task {
                try await Task.sleep(nanoseconds: durNs)
                try await transport.send(offBytes)
            })
        }
        if let lastEnd = events.map({ $0.offsetMs + $0.durationMs }).max() {
            let endTargetNs = startNs + UInt64(lastEnd) * 1_000_000
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if endTargetNs > nowNs {
                try? await Task.sleep(nanoseconds: endTargetNs - nowNs)
            }
        }
        let failure = await settleSequenceNoteOffs(noteOffTasks)
        if Task.isCancelled {
            let pending = failure?.indices.map { startedEvents[$0] } ?? []
            let cleanup = await attemptKeyCmdNoteCleanup(pending.map(\.pitch), channels: pending.map(\.channel))
            var extras = terminalPartialSendExtras([
                "operation": "midi.play_sequence.keycmd", "cancelled": true,
                "note_on_count_requested": events.count,
                "note_on_count": startedEvents.count,
                "note_off_count": startedEvents.count - cleanup.failureCount,
            ], noteOnCountSent: startedEvents.count, cleanup: cleanup, priorCleanupSendFailures: failure?.sendFailures ?? 0)
            extras["write_attempted"] = !startedEvents.isEmpty
            return .error(HonestContract.encodeStateC(
                error: .cancelled, hint: "Sequence cancelled", extras: extras
            ))
        }
        if let failure {
            let cleanup = await attemptKeyCmdNoteCleanup(
                events.map(\.pitch),
                channels: events.map(\.channel)
            )
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "KeyCmd transport note-off send failed after sequence note-ons: \(failure.firstError)",
                extras: terminalPartialSendExtras([
                    "operation": "midi.play_sequence.keycmd",
                    "note_off_failed": true,
                    "failed_note_off_count": failure.count,
                    "note_on_count": events.count,
                ],
                    noteOnCountSent: events.count,
                    cleanup: cleanup,
                    priorCleanupSendFailures: failure.count
                )
            ))
        }
        return .success(HonestContract.encodeStateB(reason: .sendOnlyNoReadback, extras: [
            "operation": "midi.play_sequence.keycmd",
            "via": "midi-keycmd-direct-send",
            "note_count": events.count,
        ]))
    }

    func healthCheck() async -> ChannelHealth {
        // The port remains usable by raw-MIDI bypass operations. Stored history
        // never makes a mapped command ready.
        let count = history?.operations.count ?? 0
        return await unattendedSendOnlyHealth {
            "Port: \(MIDIKeyCommandBindingHistory.port) — \($0.detail). "
                + "Recorded bindings: \(count) (history only). \(Self.manualValidationDetailSuffix)"
        }
    }

    /// Internal (not private) so `RoutingAuditInvariantTests` can assert it
    /// enumerates the same op set as `expectedKeycmdOnlyOps` — the runtime
    /// health string and the docs SETUP.md §4.1 matrix must agree.
    static let manualValidationDetailSuffix =
        "Mapped Logic key-command unattended execution unavailable: Metronome and project-scoped Split can qualify in-session. Other bindings have no programmatic setup or outcome readback. " +
        "No MCP command needs a binding by default. Every command has an AX/MCU/AppleScript/CGEvent path. " +
        "Orphans (in mappingTable + routingTable but no MCP tool exposes a call path): " +
        "nav.goto_marker, transport.capture_recording, " +
        "automation.set_mode, note.up_semitone, note.up_octave, note.down_semitone, note.down_octave, " +
            "view.toggle_smart_controls, view.toggle_plugin_windows, view.toggle_automation (CC 57; distinct from automation.toggle_view CC 85), " +
            "track.create_stack. Tracked in NG6 follow-up."

    private struct KeyCmdNoteOffFailure {
        let count: Int
        let firstError: any Error
    }

    private struct KeyCmdNoteCleanup {
        let attemptedCount: Int
        let failureCount: Int

        var status: String {
            guard attemptedCount > 0 else { return "not_attempted" }
            return failureCount == 0 ? "sent_no_readback" : "send_failed"
        }
    }

    private func terminalPartialSendExtras(
        _ extras: [String: Any],
        noteOnCountSent: Int,
        cleanup: KeyCmdNoteCleanup,
        priorCleanupSendFailures: Int = 0
    ) -> [String: Any] {
        extras.merging([
            "write_attempted": true,
            "safe_to_retry": false,
            "fallback_unsafe": true,
            "terminal": true,
            "terminal_scope": "mcp_request_only",
            "human_intervention_required": false,
            "human_intervention_requests": 0,
            "human_dependent_transitions": 0,
            "note_on_count_sent": noteOnCountSent,
            "note_cleanup_attempted": cleanup.attemptedCount > 0,
            "note_cleanup_status": cleanup.status,
            "note_cleanup_send_failures": priorCleanupSendFailures + cleanup.failureCount,
        ]) { _, terminalValue in terminalValue }
    }

    private func attemptKeyCmdNoteCleanup(
        _ notes: [UInt8],
        channel: UInt8
    ) async -> KeyCmdNoteCleanup {
        await attemptKeyCmdNoteCleanup(notes, channels: Array(repeating: channel, count: notes.count))
    }

    private func attemptKeyCmdNoteCleanup(
        _ notes: [UInt8],
        channels: [UInt8]
    ) async -> KeyCmdNoteCleanup {
        var failureCount = 0
        for (note, channel) in zip(notes, channels) {
            do {
                try await transport.send(buildNoteOffBytes(channel: channel, note: note))
            } catch {
                failureCount += 1
            }
        }
        return KeyCmdNoteCleanup(attemptedCount: min(notes.count, channels.count), failureCount: failureCount)
    }

    private func sendKeyCmdNoteOffs(
        _ notes: [UInt8],
        channel: UInt8
    ) async -> KeyCmdNoteOffFailure? {
        var failureCount = 0
        var firstError: (any Error)?
        for note in notes {
            do {
                try await transport.send(buildNoteOffBytes(channel: channel, note: note))
            } catch {
                failureCount += 1
                if firstError == nil {
                    firstError = error
                }
            }
        }
        guard let firstError else { return nil }
        return KeyCmdNoteOffFailure(count: failureCount, firstError: firstError)
    }


}
