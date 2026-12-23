import Foundation

/// Protocol for MCU MIDI transport — abstracted for testing.
protocol MCUTransportProtocol: Actor {
    func send(_ bytes: [UInt8]) async
    /// Sends and reports whether CoreMIDI accepted the packet (#1692). Defaults to `send` + true
    /// for transports with no CoreMIDI status.
    func sendReportingStatus(_ bytes: [UInt8]) async -> Bool
    func start(onReceive: @escaping @Sendable (MIDIFeedback.Event) -> Void) async throws
    func start(
        onReceive: @escaping @Sendable (MIDIFeedback.Event) -> Void,
        onIngressDrop: @escaping @Sendable (UInt64) -> Void
    ) async throws
    func start(
        onReceive: @escaping @Sendable (MIDIFeedback.Event) -> Void,
        onIngressDrop: @escaping @Sendable (UInt64) -> Void,
        onCallbackWorkBudgetDrop: @escaping @Sendable (UInt64) -> Void
    ) async throws
    func endpointCensus() async -> VirtualMIDIEndpointCensus
    func stop() async
}

extension MCUTransportProtocol {
    func sendReportingStatus(_ bytes: [UInt8]) async -> Bool {
        await send(bytes)
        return true
    }

    /// Test and non-CoreMIDI transports do not need a packet-structure budget;
    /// they retain the original receive-only contract. Production overrides this
    /// to report a CoreMIDI callback budget violation without awaiting an actor.
    func start(
        onReceive: @escaping @Sendable (MIDIFeedback.Event) -> Void,
        onIngressDrop: @escaping @Sendable (UInt64) -> Void
    ) async throws {
        _ = onIngressDrop
        try await start(onReceive: onReceive)
    }

    /// A valid event list can exceed one callback's bounded work budget. That
    /// is lossy and must be reported, but unlike malformed packet structure it
    /// must not finish the MCU ingress. Test transports retain their original
    /// two-sink implementation unless they need to model this distinction.
    func start(
        onReceive: @escaping @Sendable (MIDIFeedback.Event) -> Void,
        onIngressDrop: @escaping @Sendable (UInt64) -> Void,
        onCallbackWorkBudgetDrop: @escaping @Sendable (UInt64) -> Void
    ) async throws {
        _ = onCallbackWorkBudgetDrop
        try await start(onReceive: onReceive, onIngressDrop: onIngressDrop)
    }

    /// Non-CoreMIDI test transports have no endpoint catalog to inspect.
    func endpointCensus() async -> VirtualMIDIEndpointCensus { .none }
}

/// Snapshot of the MCU callback-to-actor hand-off.
///
/// The value is intentionally small and independent of `StateCache`: the
/// CoreMIDI callback must be able to reject an overload without awaiting an
/// actor or touching a JSON-RPC-owned queue.
struct MCUFeedbackIngressSnapshot: Sendable, Equatable {
    /// Every parsed or declared event that could not reach the ingress.
    let droppedEventCount: UInt64
    /// Subset of `droppedEventCount` omitted solely to keep one CoreMIDI
    /// callback bounded. This is observable but not fatal to the channel.
    let callbackWorkBudgetDroppedEventCount: UInt64
    let overflowed: Bool

    static let empty = MCUFeedbackIngressSnapshot(
        droppedEventCount: 0,
        callbackWorkBudgetDroppedEventCount: 0,
        overflowed: false
    )
}

/// Bounded, callback-safe ingress for MCU feedback.
///
/// `AsyncStream.Continuation.yield` is thread safe and returns immediately.
/// That makes this safe to call from CoreMIDI's receive thread, unlike awaiting
/// an actor or dispatching synchronously back to one.  The stream is bounded:
/// after its first overflow it is finished, making the MCU channel fail closed
/// rather than letting a malformed or runaway feedback source grow memory
/// without limit.  The drop count is surfaced by `MCUChannel.healthCheck()`.
final class MCUFeedbackIngress: @unchecked Sendable {
    private enum State {
        case active
        case overflowed
        case stopped
    }

    let stream: AsyncStream<MIDIFeedback.Event>
    private let continuation: AsyncStream<MIDIFeedback.Event>.Continuation
    private let lock = NSLock()
    private var state: State = .active
    private var droppedEventCount: UInt64 = 0
    private var callbackWorkBudgetDroppedEventCount: UInt64 = 0

    init(capacity: Int = 256) {
        let (stream, continuation) = AsyncStream<MIDIFeedback.Event>.makeStream(
            bufferingPolicy: .bufferingNewest(capacity)
        )
        self.stream = stream
        self.continuation = continuation
    }

    /// Enqueue one parsed event without suspension. Once full, finish the
    /// ingress so the MCU channel cannot continue from a lossy state.
    func yield(_ event: MIDIFeedback.Event) {
        switch continuation.yield(event) {
        case .enqueued:
            break
        case .dropped:
            recordDrop(count: 1)
        case .terminated:
            // A stream terminated by its first overflow has already rejected
            // this event. Count it too; otherwise every later callback event
            // disappears from the health total.
            recordDrop(count: 1)
        @unknown default:
            recordDrop(count: 1)
        }
    }

    /// Called for malformed ingress or a bounded-stream overflow. These are
    /// fatal because continuing would either traverse untrusted packet memory
    /// or silently run a lossy feedback channel.
    func recordDrop(count: UInt64) {
        guard count > 0 else { return }
        lock.lock()
        let shouldFinish = state == .active
        if shouldFinish {
            state = .overflowed
        }
        if state == .overflowed {
            droppedEventCount &+= count
        }
        lock.unlock()
        if shouldFinish {
            continuation.finish()
        }
    }

    /// Record events omitted only because a valid CoreMIDI list exceeded this
    /// callback's work allowance. The callback still processes its bounded
    /// prefix and the ingress stays active for later callbacks.
    func recordCallbackWorkBudgetDrop(count: UInt64) {
        guard count > 0 else { return }
        lock.lock()
        if state != .stopped {
            droppedEventCount &+= count
            callbackWorkBudgetDroppedEventCount &+= count
        }
        lock.unlock()
    }

    func finish() {
        lock.lock()
        if state == .active {
            state = .stopped
        }
        lock.unlock()
        continuation.finish()
    }

    func snapshot() -> MCUFeedbackIngressSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return MCUFeedbackIngressSnapshot(
            droppedEventCount: droppedEventCount,
            callbackWorkBudgetDroppedEventCount: callbackWorkBudgetDroppedEventCount,
            overflowed: state == .overflowed
        )
    }
}

/// MCU (Mackie Control Universal) channel for bidirectional Logic Pro control.
actor MCUChannel: Channel {
    nonisolated let id = ChannelID.mcu

    private struct ValidationFailure: Error {
        let hint: String
    }

    struct StripFader: Equatable, Sendable {
        let name: String
        let raw: Double
        let level: String
        /// Logic's Master strip, by its own controls (`isMasterStrip`), never by its name.
        var isMaster = false
    }

    struct AXReadback: Sendable {
        let readVolume: @Sendable (Int) async -> Double?
        let readPan: @Sendable (Int) async -> Double?
        let readAutomationMode: @Sendable (Int) async -> AutomationMode?
        let readSelectedTrack: @Sendable () async -> Int?
        /// Exact AX selection used only to restore the selection that a strip-identity probe
        /// temporarily changes. When this closure is present, strip-button writes select the
        /// candidate MCU strip and require `readSelectedTrack` to name the caller's exact track
        /// before sending the toggle. That makes an externally re-banked surface fail closed
        /// instead of trusting stale `currentBank` bookkeeping (#862).
        let selectTrack: (@Sendable (Int) async -> Bool)?
        /// Whether a track's Mute / Solo / Record button reads as on in its AX track header
        /// (#1020). The MCU strip buttons toggle, so `track.set_mute` / `set_solo` / `set_arm`
        /// compare against these before pressing. `nil` is "could not read" and is never taken
        /// for `false`: a press on an unread state is a write in an unknown direction.
        let readMuted: @Sendable (Int) async -> Bool?
        let readSoloed: @Sendable (Int) async -> Bool?
        let readArmed: @Sendable (Int) async -> Bool?
        /// Reads Logic's modal set after an automation-mode press (#1077). Logic answers the Write
        /// press with a one-button warning and leaves it up; quitting Logic under it crashed Logic
        /// 4 of 4 times. `.observe` only reads. `.reconcile` reads again and clears only what is
        /// safe to clear, a one-button informational alert or a stray open menu, never a withheld
        /// kind, and reports anything else untouched. `nil` means nothing observes the modal set,
        /// and the reply then says nothing about it.
        let reconcileModal: (@Sendable (_ request: AccessibilityChannel.ModalWatchRequest) async -> AccessibilityChannel.ModalReconcileOutcome)?
        /// The track's name as its AX header shows it (#1906 WP1). Compared with the MCU LCD cell of
        /// the strip about to be written: a cell that cannot be this name means the strip is another
        /// track, and nothing is sent. `nil` (no reader, or an unread name) leaves the Select probe
        /// as the only identity proof.
        let readTrackName: (@Sendable (Int) async -> String?)?
        /// Name, raw fader position and Logic's own dB text of every visible Mixer strip, in order;
        /// nil when any of them did not read.
        let readStripFaders: @Sendable () async -> [StripFader]?

        init(
            readVolume: @escaping @Sendable (Int) async -> Double?,
            readPan: @escaping @Sendable (Int) async -> Double?,
            readAutomationMode: @escaping @Sendable (Int) async -> AutomationMode? = { _ in nil },
            readSelectedTrack: @escaping @Sendable () async -> Int? = { nil },
            selectTrack: (@Sendable (Int) async -> Bool)? = nil,
            readMuted: @escaping @Sendable (Int) async -> Bool? = { _ in nil },
            readSoloed: @escaping @Sendable (Int) async -> Bool? = { _ in nil },
            readArmed: @escaping @Sendable (Int) async -> Bool? = { _ in nil },
            reconcileModal: (@Sendable (_ request: AccessibilityChannel.ModalWatchRequest) async -> AccessibilityChannel.ModalReconcileOutcome)? = nil,
            readTrackName: (@Sendable (Int) async -> String?)? = nil,
            readStripFaders: @escaping @Sendable () async -> [StripFader]? = { nil }
        ) {
            self.readStripFaders = readStripFaders
            self.readTrackName = readTrackName
            self.readVolume = readVolume
            self.readPan = readPan
            self.readAutomationMode = readAutomationMode
            self.readSelectedTrack = readSelectedTrack
            self.selectTrack = selectTrack
            self.readMuted = readMuted
            self.readSoloed = readSoloed
            self.readArmed = readArmed
            self.reconcileModal = reconcileModal
        }
    }

    private let transport: any MCUTransportProtocol
    private let cache: StateCache
    private let feedbackParser: MCUFeedbackParser
    private let axReadback: AXReadback?
    /// Whether an automation press is followed by reads of Logic's modal set (#1077).
    nonisolated var observesModalAfterAutomationPress: Bool { axReadback?.reconcileModal != nil }
    /// Every wait the bank-window path takes goes through here (#862). Production sleeps; a
    /// test injects a sleeper that returns at once and COUNTS the waits, because a bound on
    /// elapsed time measures the machine and a count of polls measures the code (#804).
    private let sleep: @Sendable (Duration) async -> Void
    /// Sends one MMC SysEx to Logic over the CoreMIDI output (#1906 WP1). The MCU port is Logic's
    /// control-surface input and is not where Logic listens for MMC, so the seek borrows the
    /// CoreMIDI channel's sender. `nil`: `transport.goto_position` is not applicable here.
    private let mmcSend: (@Sendable ([UInt8]) async -> Bool)?
    /// What Logic draws on the surface, kept by this channel and cleared on every start / stop:
    /// a reading from before a reconnect is never taken for the state now (#1906 WP1).
    private(set) var timeDisplay = MCUTimeDisplay()
    private(set) var transportLEDs = MCUTransportLEDs()
    /// When a seek last found Logic not following MMC locate. Seeks are skipped for
    /// `mmcIgnoredRetrySeconds` after it, so every goto does not pay for a failed probe first.
    private var mmcIgnoredAt: Date?
    static let mmcIgnoredRetrySeconds: TimeInterval = 300
    private(set) var currentBank: Int = 0
    private var bankingQueue: [CheckedContinuation<Void, Never>] = []
    private var isBanking: Bool = false
    /// Set when a bank step moved the window but may have moved it fewer than eight strips — Logic
    /// stops the last bank at the last strip (#1020) — no probe proved it full
    /// (`probeAmbiguousRightStep`), and nothing has put it back on a multiple of
    /// eight since. While it is set and `currentBank` is not 0, no strip index can be trusted and
    /// `withBanking` refuses before sending anything. Cleared only by a `mixer.bank` left walk that
    /// ends on an unchanged redraw (Logic at its left end) with `currentBank` at 0.
    private var windowOffsetUnaligned = false
    /// An exact AX selection can re-bank Logic without an MCU bank press. While AX recovery has not
    /// re-anchored track 0 and restored the prior selection through witnessed MCU bank walks,
    /// `currentBank` is no longer an address and every strip-relative operation refuses.
    private var bankPositionUntrusted = false

    // The CoreMIDI callback only calls `MCUFeedbackIngress.yield`, which is a
    // non-suspending bounded hand-off. A single task drains it in arrival order;
    // it never shares the stdio transport or the MCP Server actor.
    private var feedbackIngress: MCUFeedbackIngress?
    private var feedbackTask: Task<Void, Never>?

    // v3.1.0 (T4) — configurable echo-timeout for fader/V-Pot read-back.
    // MCU feedback timing varies by project load + Logic build; 500ms is
    // the empirical default. Override via `MCU_ECHO_TIMEOUT_MS` (250/500/1000).
    static var echoTimeoutMs: Int {
        if let s = ProcessInfo.processInfo.environment["MCU_ECHO_TIMEOUT_MS"],
           let n = Int(s), [250, 500, 1000].contains(n) {
            return n
        }
        return 500
    }

    // Note: verify-after-write was simplified to avoid actor deadlock.
    // Instead of blocking on feedback, we rely on MCUFeedbackParser updating
    // StateCache asynchronously. Callers check StateCache after a short delay if needed.

    init(
        transport: any MCUTransportProtocol,
        cache: StateCache,
        axReadback: AXReadback? = nil,
        mmcSend: (@Sendable ([UInt8]) async -> Bool)? = nil,
        sleep: @escaping @Sendable (Duration) async -> Void = { duration in
            try? await Task.sleep(for: duration)
        }
    ) {
        self.mmcSend = mmcSend
        self.transport = transport
        self.cache = cache
        self.axReadback = axReadback
        self.sleep = sleep
        self.feedbackParser = MCUFeedbackParser(cache: cache)
    }

    /// Whose echo a fader write waits for. The master is not a track, so it has no strip index.
    enum FaderEchoSource {
        case track(Int)
        case master
    }

    private func faderEchoSnapshot(_ fader: FaderEchoSource) async -> (volume: Double?, updatedAt: Date?) {
        switch fader {
        case .track(let index): return await cache.getFaderEchoSnapshot(strip: index)
        case .master: return await cache.getMasterFaderEchoSnapshot()
        }
    }

    /// v3.1.0 (T4) — poll StateCache for a matching fader echo. The MCU
    /// feedback parser writes to `cache.channelStrips[strip].volume` as
    /// pitch-bend events arrive. We poll every 25ms and accept the value if
    /// it lands within `tolerance` of `target` before `timeoutMs` elapses.
    /// The 14-bit MCU resolution tolerance is 2/16383 (±2 LSB) as the default.
    ///
    /// v3.1.0 (Ralph-2 / C1) — `requireFreshAfter`, when non-nil, requires
    /// the echo's write-timestamp (`cache.getFaderUpdatedAt(strip:)`) to be
    /// strictly newer than that deadline. This prevents a stale cache value
    /// left over from a previous confirmed `set_volume 0.5` from
    /// false-positively acknowledging a later `set_volume 0.5` against a
    /// disconnected transport.
    ///
    /// Returns the observed volume if a matching, fresh echo arrived, or nil
    /// on timeout / stale-only.
    func pollFaderEcho(
        _ fader: FaderEchoSource,
        target: Double,
        timeoutMs: Int,
        requireFreshAfter: Date? = nil
    ) async -> Double? {
        let pollIntervalNs: UInt64 = 25_000_000
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        // Logic answers with where the fader landed on its own 0...233 grid, not with the bytes it
        // was sent: 9010 came back as 8962 (measured on 13.0). Same raw step is the same volume.
        let targetStep = AXValueExtractors.logicMixerFaderRawStep(target)
        while Date() < deadline {
            // v3.4.5-rc5: read volume + timestamp
            // in a single actor turn. Two separate awaits left a TOCTOU
            // window where a concurrent `updateFader` could pair an old
            // value with a new timestamp and false-positive State A.
            let snapshot = await faderEchoSnapshot(fader)
            if let observed = snapshot.volume, AXValueExtractors.logicMixerFaderRawStep(observed) == targetStep {
                if let sendAt = requireFreshAfter {
                    if let writtenAt = snapshot.updatedAt, writtenAt > sendAt {
                        return observed
                    }
                    // Value matches but stale — keep polling until either a
                    // new echo arrives or the deadline elapses.
                } else {
                    return observed
                }
            }
            try? await Task.sleep(nanoseconds: pollIntervalNs)
        }
        // Deadline hit. Re-snapshot atomically before deciding.
        let finalSnap = await faderEchoSnapshot(fader)
        if let sendAt = requireFreshAfter {
            if let writtenAt = finalSnap.updatedAt, writtenAt > sendAt {
                return finalSnap.volume
            }
            return nil
        }
        return finalSnap.volume
    }

    /// v3.1.3 (#1) — poll StateCache for a matching V-Pot pan echo. Mirrors
    /// `pollFaderEcho` but reads the LED-ring-derived pan written by
    /// `MCUFeedbackParser` on CC 0x30..0x37.
    ///
    /// `tolerance` is normalised to the [-1, +1] pan range. The MCU LED ring
    /// has 11 discrete positions across the full range (asymmetric: 6 left,
    /// 5 right). A single LED step is ~0.167 units on the left and ~0.2 on
    /// the right; we default to ±0.1 (≈ ±0.5 LED) which is tight enough to
    /// reject obvious mismatches but tolerant of the LED-ring quantisation.
    ///
    /// `requireFreshAfter`, when non-nil, demands the cache write timestamp
    /// (`cache.getPanUpdatedAt(strip:)`) be strictly newer than that deadline,
    /// so a previously-cached pan value cannot masquerade as a fresh echo on
    /// an identical-target re-send (same anti-stale guard as Ralph-2 / C1
    /// applied to `set_volume`).
    ///
    /// Returns the observed pan if a fresh matching echo arrived, or nil on
    /// timeout / stale-only.
    func pollPanEcho(
        strip: Int,
        target: Double,
        timeoutMs: Int,
        tolerance: Double = 0.1,
        requireFreshAfter: Date? = nil
    ) async -> Double? {
        let pollIntervalNs: UInt64 = 25_000_000
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            // v3.4.5-rc5: atomic (pan, updatedAt)
            // snapshot — same TOCTOU rationale as pollFaderEcho.
            let snapshot = await cache.getPanEchoSnapshot(strip: strip)
            if let observed = snapshot.pan, abs(observed - target) <= tolerance {
                if let sendAt = requireFreshAfter {
                    if let writtenAt = snapshot.updatedAt, writtenAt > sendAt {
                        return observed
                    }
                } else {
                    return observed
                }
            }
            try? await Task.sleep(nanoseconds: pollIntervalNs)
        }
        // Deadline hit: re-snapshot atomically before deciding.
        let finalSnap = await cache.getPanEchoSnapshot(strip: strip)
        if let sendAt = requireFreshAfter {
            if let writtenAt = finalSnap.updatedAt, writtenAt > sendAt {
                return finalSnap.pan
            }
            return nil
        }
        return finalSnap.pan
    }

    func start() async throws {
        // Defensively tear down any prior session so start-stop-start (and an
        // accidental double-start) always runs on a fresh ordered stream.
        feedbackIngress?.finish()
        feedbackTask?.cancel()

        // Pass bank offset getter to feedback parser
        await feedbackParser.setBankOffsetProvider { [weak self] in
            await self?.currentBank ?? 0
        }

        // #1692: reset the connection BEFORE the receiver is installed and the Device Query goes
        // out, so Logic's reply (260-275 ms later, or sooner) is never erased by a late reset.
        await cache.updateMCUConnection { conn in
            conn.isConnected = false
            conn.registeredAsDevice = false
            conn.lastFeedbackAt = nil
            conn.portName = "LogicProMCP-MCU-Internal"
        }
        firstFeedbackWaitsMissed = 0
        resetSurfaceReadback()

        let ingress = MCUFeedbackIngress()
        feedbackIngress = ingress
        feedbackTask = Task { [weak self] in
            for await event in ingress.stream {
                await self?.receiveFeedback(event)
            }
        }

        // The transport invokes this sink synchronously on its CoreMIDI receive
        // thread. `yield` neither awaits an actor nor waits for the consumer;
        // a malformed packet or ingress overflow records a fatal drop and
        // finishes the bounded ingress. A valid callback that exceeds its
        // work budget records the omitted suffix without killing MCU.
        do {
            try await transport.start(
                onReceive: { event in ingress.yield(event) },
                onIngressDrop: { count in ingress.recordDrop(count: count) },
                onCallbackWorkBudgetDrop: { count in ingress.recordCallbackWorkBudgetDrop(count: count) }
            )
        } catch {
            let census = await transport.endpointCensus()
            await cache.updateMCUConnection { conn in
                conn.isConnected = false
                conn.registeredAsDevice = false
                conn.lastFeedbackAt = nil
                conn.portName = "LogicProMCP-MCU-Internal"
                conn.portCensus = census
            }
            throw error
        }

        // Handshake: send Device Query
        let query = MCUProtocol.encodeDeviceQuery()
        await transport.send(query)

        let census = await transport.endpointCensus()
        await cache.updateMCUConnection { conn in
            conn.portCensus = census
        }

        Log.info("MCU Channel started, handshake query sent; waiting for feedback", subsystem: "mcu")
    }

    func stop() async {
        await transport.stop()
        // Tear down the ordered consumer. Finishing the continuation ends the
        // drain loop once its buffer empties; cancel() stops it promptly and
        // guarantees any feedback arriving after stop() is dropped, not
        // applied to the cache.
        feedbackIngress?.finish()
        feedbackTask?.cancel()
        feedbackIngress = nil
        feedbackTask = nil
        resetSurfaceReadback()
        await cache.updateMCUConnection { conn in
            conn.isConnected = false
        }
        Log.info("MCU Channel stopped", subsystem: "mcu")
    }

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        switch operation {
        case "mixer.set_volume":
            return await executeSetVolume(params)
        case "mixer.set_pan":
            return await executeSetPan(params)
        case "mixer.set_master_volume":
            return await executeSetMasterVolume(params)
        case "mixer.bank":
            return await executeBank(params)
        case "mixer.set_send":
            return .error("MCU send targeting is not deterministic enough for the production MCP contract")
        case "transport.play":
            return await sendTransport(.play)
        case "transport.stop":
            return await sendTransport(.stop)
        case "transport.record":
            return await sendTransport(.record)
        case "transport.toggle_cycle":
            return await sendToggle(.cycle)
        case "transport.toggle_metronome":
            return await sendToggle(.click)
        case "transport.goto_position":
            return await executeGotoPosition(params)
        // #1692: the shuttle. Logic keeps winding after the press until a stop.
        case "transport.rewind_continuous":
            return await sendTransport(.rewind)
        case "transport.fast_forward_continuous":
            return await sendTransport(.fastForward)
        case "transport.stop_wind":
            return await sendTransport(.stop)
        case "track.set_mute":
            return await executeStripButton(.mute, operation: operation, params: params)
        case "track.set_solo":
            return await executeStripButton(.solo, operation: operation, params: params)
        case "track.set_arm":
            return await executeStripButton(.recArm, operation: operation, params: params)
        case "track.select":
            return await executeStripButton(.select, operation: operation, params: params)
        case "mixer.set_plugin_param":
            return .error("Use plugin.set_param via the Scripter channel for deterministic plugin parameter control")
        case "track.set_automation":
            return await executeAutomation(params)
        default:
            return .error("Unknown MCU operation: \(operation)")
        }
    }

    /// #1692: the first MCU use starts the channel and sends the Device Query in the same call, so
    /// the health check that follows always ran before Logic could answer, and the first
    /// `fast_forward_continuous` of a session was refused with "MCU feedback not detected".
    /// When no feedback has arrived yet and every endpoint with our name is ours, wait a bounded
    /// time for the first feedback. Returns how long it took, or nil if none came; a
    /// foreign or unread endpoint census is not waited on.
    /// `mayQuery` is the calling request's current write authority, read at the retry send itself:
    /// a request that expired or was cancelled while the census ran sends nothing.
    func awaitFirstFeedback(
        timeoutMs: Int = MCUChannel.firstFeedbackTimeoutMs,
        mayQuery: @Sendable () -> Bool = { ChannelRouter.mcuUsePermitted }
    ) async -> Int? {
        if await cache.getMCUConnection().isConnected { return 0 }
        guard feedbackIngress != nil else { return nil }   // not started, or stopped
        let census = await transport.endpointCensus()
        guard census.isObserved, let count = census.endpointCount, count > 0,
              census.hasForeignEndpoint != nil, !census.hasForeignConflict else { return nil }
        // The first wait relies on the Device Query `start()` sent (Logic answered it in 260-275 ms,
        // measured), so a first refusal still sends nothing. A wait after one that went unanswered
        // asks again, rather than waiting out the bound on a question nobody will answer.
        if firstFeedbackWaitsMissed > 0 {
            guard mayQuery() else { return nil }
            await transport.send(MCUProtocol.encodeDeviceQuery())
        }
        let start = DispatchTime.now().uptimeNanoseconds
        while true {
            let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            if await cache.getMCUConnection().isConnected {
                Log.info("MCU first feedback after \(elapsedMs) ms", subsystem: "mcu")
                return elapsedMs
            }
            if elapsedMs >= timeoutMs || Task.isCancelled || feedbackIngress == nil {
                Log.info("MCU no feedback within \(timeoutMs) ms", subsystem: "mcu")
                firstFeedbackWaitsMissed += 1
                return nil
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }
    /// Measured on Logic 13.0 (7801), ko, 2026-12-08, first MCU call of a fresh server: Logic's
    /// first feedback came 260-275 ms after the Device Query in 6 of 7 runs; once, right after another
    /// job had relaunched Logic, none came within 1.5 s. 3 s covers the measured case about ten times
    /// over and doubles the one slow observation, and is paid only by a call that would otherwise be
    /// refused. A prewarm at project open was rejected (r-4555ec3b4165): publishing the MCU port
    /// changes the viewport numbers Logic reports, for users who never call an MCU operation.
    static let firstFeedbackTimeoutMs = 3_000
    /// Waits in this start attempt that ended without feedback; reset by `start()`.
    private var firstFeedbackWaitsMissed = 0

    func healthCheck() async -> ChannelHealth {
        // Health is a read-time CoreMIDI observation. Do not republish the
        // startup census as though it still described current endpoint state.
        let census = await transport.endpointCensus()
        await cache.updateMCUConnection { conn in
            conn.portCensus = census
        }
        let ingress = feedbackIngress?.snapshot() ?? .empty
        if ingress.overflowed {
            return .unavailable(
                "MCU feedback overflow: dropped \(ingress.droppedEventCount) event(s); "
                    + "the current MCU channel session has terminated; "
                    + "no human intervention is requested"
            )
        }
        let workBudgetDetail = ingress.callbackWorkBudgetDroppedEventCount > 0
            ? "; callback work budget dropped \(ingress.callbackWorkBudgetDroppedEventCount) event(s)"
            : ""
        let conn = await cache.getMCUConnection()
        if !conn.isConnected {
            let portName = conn.portName.isEmpty ? "LogicProMCP-MCU-Internal" : conn.portName
            guard census.isObserved,
                  let endpointCount = census.endpointCount,
                  census.hasForeignEndpoint != nil else {
                return .unavailable(
                    "MCU feedback not detected: CoreMIDI endpoint census for '\(portName)' is unknown; "
                        + "this server refused to infer port ownership or publish a duplicate (\(census.reason ?? "no reason supplied"))."
                        + workBudgetDetail
                )
            }
            if census.hasForeignConflict {
                return .unavailable(
                    "MCU feedback not detected: \(endpointCount) endpoint(s) named "
                        + "'\(portName)' include one this server did not create. Another server instance "
                        + "or a stale endpoint owns this name; this server did not publish a duplicate."
                        + workBudgetDetail
                )
            }
            return .unavailable(
                "MCU feedback not detected: no feedback has been received on '\(portName)' (\(endpointCount) "
                    + "endpoint(s) visible, all owned by this server). Check the Logic Pro > Control "
                    + "Surfaces > Setup binding."
                    + workBudgetDetail
            )
        }
        let registered = conn.registeredAsDevice ? "device registration confirmed" : "MIDI feedback active, device registration not confirmed"
        // THE AGE, AND NOW THE WORD, STAY OUT OF THE PROSE.
        //
        // The age went first: `last_feedback_at` already carries it as a machine field, and
        // rendering it here made the same fact live in two places with only one of them projected
        // away — `stableHealthData` strips `feedback_stale` and `last_feedback_at`, then compares a
        // payload whose `detail` was still counting seconds. Measured 2026-09-11 on a warm server,
        // `channels[].detail` was the only field that kept moving after that projection: "feedback
        // stale (8s)" then "feedback stale (13s)" four seconds apart.
        //
        // #851 takes the WORD as well, and for a sharper reason than tidiness. `healthCheck` reads
        // the cache here; `SystemDispatcher` reads it AGAIN to build the `mcu` block. Feedback
        // arriving between those two reads put `detail: "…feedback stale"` in the same payload as
        // `mcu.feedback_stale: false` — one document contradicting itself, and neither field wrong
        // at the instant it was taken. `live_849` refused to compare the two fields for exactly
        // this reason and filed it rather than writing a check that would be green by luck.
        //
        // So staleness is rendered ONCE, by the dispatcher, from the single snapshot that also
        // produces `mcu.feedback_stale` — see `SystemDispatcher.mcuStalenessClause`. This channel
        // reports what it can answer from its own read without a clock: whether the port carries and
        // whether Logic registered the device.
        return .healthy(latencyMs: nil, detail: "MCU \(registered)" + workBudgetDetail)
    }

    /// Handle incoming feedback event (called from tests or transport callback).
    func handleFeedback(_ event: MIDIFeedback.Event) async {
        await receiveFeedback(event)
    }

    /// Test-only observation of the callback ingress. Production callers get
    /// the same count in `logic_system.health`'s MCU channel detail.
    func feedbackIngressSnapshot() -> MCUFeedbackIngressSnapshot {
        feedbackIngress?.snapshot() ?? .empty
    }

    // MARK: - Feedback Reception

    private func receiveFeedback(_ event: MIDIFeedback.Event) async {
        recordSurfaceReadback(event)
        await feedbackParser.handle(event)
    }

    // MARK: - Send with optional verify delay

    /// Send bytes. For operations that need verification, caller checks StateCache after a short delay.
    /// This avoids actor deadlock from continuation-based verify-after-write.
    /// Sends one packet unless the request's admission refuses it (a single-step mutation past its
    /// deadline). Returns whether it was sent; `write_attempted` follows this, never the attempt.
    @discardableResult
    private func sendCommand(_ bytes: [UInt8]) async -> Bool {
        guard OperationTraceContext.admitPhysicalEffect() else { return false }
        await transport.send(bytes)
        return true
    }

    /// The State C for a first packet the admission refused: nothing was sent.
    private static func admissionRefusal(operation: String, track: Int) -> ChannelResult {
        .error(HonestContract.encodeStateC(
            error: .operationTimeout,
            hint: "\(operation): the request's deadline passed before the first MCU packet; nothing was sent.",
            extras: ["operation": operation, "channel": "MCU", "track": track,
                     "write_attempted": false, "safe_to_retry": true]))
    }

    // MARK: - Diagnostic snapshot

    /// v3.4.5-rc5 (Issues #10 / #11) — snapshot the MCU connection state into
    /// HC envelope extras. Surfacing `mcu_connected` / `mcu_registered` /
    /// `mcu_last_feedback_age_ms` on every mixer write lets a safety harness
    /// distinguish the three echo-timeout root causes without an extra
    /// round-trip to `logic://mixer` or `logic_system`:
    ///   - `mcu_connected:false` → control surface not registered or the
    ///     virtual port is unbridged on this Logic install.
    ///   - `mcu_connected:true, mcu_last_feedback_age_ms` large → connection
    ///     went stale mid-session (Logic dropped MCU).
    ///   - `mcu_connected:true, age small, verified:false` → this specific
    ///     fader/V-Pot echo didn't land (Logic 12.2 regression, bank-offset
    ///     mismatch, etc.) — the only shape that points at a code issue.
    private func mcuConnectionExtras(snapshotNow: Date = Date()) async -> [String: Any] {
        let conn = await cache.getMCUConnection()
        // Clamp + nil handling live in MCUConnectionState.lastFeedbackAgeMs so
        // the write envelope and logic://mixer (B1) share one definition.
        return [
            "mcu_connected": conn.isConnected,
            "mcu_registered": conn.registeredAsDevice,
            "mcu_last_feedback_age_ms": conn.lastFeedbackAgeMs(now: snapshotNow) ?? NSNull(),
        ]
    }

    // MARK: - Command Implementations

    /// MCU fader re-sends allowed to land a quantized write on the target raw step, and how far
    /// off (in raw steps) a landing may be to count as quantization rather than a wrong fader.
    static let volumeGridCorrectionBudget = 3
    static let volumeGridCorrectionMaxSteps = 3

    private func executeSetVolume(_ params: [String: String]) async -> ChannelResult {
        let operation = "mixer.set_volume"
        let track: Int
        let value: Double
        do {
            track = try Self.requiredTrackIndex(params["index"], operation: operation)
            value = try Self.requiredUnitValue(params["volume"], field: "volume", operation: operation)
        } catch let failure as ValidationFailure {
            return Self.invalidParams(failure.hint, operation: operation)
        } catch {
            return Self.invalidParams("Invalid MCU parameters for \(operation)", operation: operation)
        }
        let timeoutMs = Self.echoTimeoutMs

        // #1906 phase 1: MCU goes before AX for set_volume, and the MCU fader echo cannot say
        // which track a strip belongs to. The target track's own AX fader reading is the
        // identity proof, so without one nothing is sent and the refusal is non-terminal: the
        // router walks on to AX. A request bound to one physical mixer strip is AX's alone.
        var refusalExtras: [String: Any] = [
            "operation": operation, "channel": "MCU", "track": track,
            "requested": value, "write_attempted": false,
        ]
        if AXMixerStripBinding.current != nil {
            return .error(HonestContract.encodeStateC(
                error: .trackStateUnreadable,
                hint: "\(operation) sent nothing over MCU: the request is bound to a physical mixer "
                    + "strip the MCU surface cannot address. Another channel may still set it.",
                extras: refusalExtras
            ))
        }
        guard let readVolume = axReadback?.readVolume, let before = await readVolume(track) else {
            refusalExtras["observed"] = NSNull()
            return .error(HonestContract.encodeStateC(
                error: .trackStateUnreadable,
                hint: "\(operation) sent nothing over MCU: track \(track)'s fader could not be read, so "
                    + "an MCU fader move could not be tied to that track. Another channel may still set it.",
                extras: refusalExtras
            ))
        }
        let targetStep = AXValueExtractors.logicMixerFaderRawStep(value)
        if AXValueExtractors.logicMixerFaderRawStep(before) == targetStep {
            var extras = refusalExtras
            extras["observed"] = before
            extras["observed_ax"] = before
            extras["verify_source"] = "ax_readback"
            return .success(HonestContract.encodeStateA(extras: extras))
        }

        // Strip identity (#1906 review 1): an AX fader reading proves the target track exists, not
        // that MCU strip `track % 8` is that track. Bind the strip first with the #1020 Select
        // probe; a probe that does not select the target sends no fader, restores the selection,
        // marks the bank untrusted and refuses non-terminally so AX sets the volume.
        if let refusal = Self.bankTargetOutOfRange(track) { return refusal }
        return await withProbedStripWrite(track: track, operation: operation) { strip in
            // v3.1.0 (Ralph-2 / C1) — stamp the send moment *before* the
            // write so pollFaderEcho can reject stale cache values that
            // pre-date this call. Without the stamp, an identical-value
            // re-send (set_volume 0.5 twice in a row) could return State A
            // on the stale echo from the first call even when the transport
            // is disconnected.
            let sendAt = Date()
            let bytes = MCUProtocol.encodeFader(track: strip, value: value)
            guard await self.sendCommand(bytes) else {
                return Self.admissionRefusal(operation: operation, track: track)
            }
            // Poll the feedback parser's echo write into StateCache. Confirmed
            // fresh echo → State A. Timeout / stale-only → State B
            // `echo_timeout_<ms>ms`.
            let observed = await self.pollFaderEcho(
                .track(track), target: value, timeoutMs: timeoutMs,
                requireFreshAfter: sendAt
            )
            var extras: [String: Any] = [
                "requested": value,
                "observed": observed ?? NSNull(),
                "observed_mcu": observed ?? NSNull(),
                "observed_ax": NSNull(),
                "track": track
            ]
            for (k, v) in await self.mcuConnectionExtras(snapshotNow: sendAt) { extras[k] = v }
            extras["write_attempted"] = true
            extras["observed_ax_before"] = before
            // The echo says a strip moved; only the target track's own AX fader says it was this
            // track's (#1906). Echo alone is never State A.
            //
            // Landed means the same raw step on Logic's own `0...233` grid, the value an AX
            // write sets and every exact re-read compares. Logic quantizes the 14-bit MCU fader
            // onto that grid and can land one step short (#1914: sent 173/233, landed 172), so
            // a fader that settles a step or two off is moved again by the observed error.
            var observedAXRead: Double?
            var sendValue = value
            for correction in 0...Self.volumeGridCorrectionBudget {
                if correction > 0 {
                    await self.sendCommand(MCUProtocol.encodeFader(track: strip, value: sendValue))
                }
                for attempt in 0..<Self.stripButtonReadbackPollBudget {
                    observedAXRead = await readVolume(track)
                    if let read = observedAXRead,
                       AXValueExtractors.logicMixerFaderRawStep(read) == targetStep { break }
                    if attempt < Self.stripButtonReadbackPollBudget - 1 {
                        await self.sleep(.milliseconds(Self.stripButtonReadbackPollMilliseconds))
                    }
                }
                guard let read = observedAXRead else { break }
                let stepError = targetStep - AXValueExtractors.logicMixerFaderRawStep(read)
                if stepError == 0 || abs(stepError) > Self.volumeGridCorrectionMaxSteps { break }
                sendValue = min(max(sendValue + (value - read), 0.0), 1.0)
                extras["grid_corrections"] = correction + 1
            }
            if let observedAX = observedAXRead {
                extras["observed"] = observedAX
                extras["observed_ax"] = observedAX
                extras["verify_source"] = "ax_readback"
                if AXValueExtractors.logicMixerFaderRawStep(observedAX) == targetStep {
                    return .success(HonestContract.encodeStateA(extras: extras))
                }
                return .success(HonestContract.encodeStateB(
                    reason: .readbackMismatch, extras: extras
                ))
            }

            return .success(HonestContract.encodeStateB(
                reason: .echoTimeout(ms: timeoutMs), extras: extras
            ))
        }
    }

    /// Logic's pan grid: -64...63, in the public pan contract (`headerPanContract`): the raw grid's
    /// electrical centre is -0.5, so step r reads (r + 0.5) / 63.5 and Logic's centre (0) is 1/127.
    /// `readPan` must answer in this same contract, or a restore lands steps away from its target.
    static func panStep(_ value: Double) -> Int {
        min(max(Int((value * 63.5).rounded(.down)), -64), 63)
    }
    /// How many V-Pot sends one set_pan may make before it gives up and lets AX set the value.
    static let panCorrectionBudget = 8

    /// `mixer.set_pan` through the MCU V-Pot (#1906 WP1). The V-Pot is a relative rotation, so the
    /// write is a closed loop on Logic's own pan: the target track's AX pan knob is read before
    /// (identity and starting point), the strip is bound by the Select probe, the V-Pot is turned
    /// by the remaining step count, and the knob is read again until it shows the requested step.
    /// No AX reading, a strip showing something other than this track's pan, or a loop that does
    /// not land: nothing more is sent and the refusal is non-terminal, so AX sets the absolute value.
    private func executeSetPan(_ params: [String: String]) async -> ChannelResult {
        let operation = "mixer.set_pan"
        let track: Int
        let value: Double
        do {
            track = try Self.requiredTrackIndex(params["index"], operation: operation)
            value = try Self.requiredPanValue(params["pan"], operation: operation)
        } catch let failure as ValidationFailure {
            return Self.invalidParams(failure.hint, operation: operation)
        } catch {
            return Self.invalidParams("Invalid MCU parameters for \(operation)", operation: operation)
        }
        var refusalExtras: [String: Any] = [
            "operation": operation, "channel": "MCU", "track": track,
            "requested": value, "write_attempted": false, "pan_write_mode": "closed_loop_vpot",
        ]
        if AXMixerStripBinding.current != nil {
            return .error(HonestContract.encodeStateC(
                error: .trackStateUnreadable,
                hint: "\(operation) sent nothing over MCU: the request is bound to a physical mixer "
                    + "strip the MCU surface cannot address. Another channel may still set it.",
                extras: refusalExtras
            ))
        }
        guard let readPan = axReadback?.readPan, let before = await readPan(track) else {
            refusalExtras["observed"] = NSNull()
            return .error(HonestContract.encodeStateC(
                error: .trackStateUnreadable,
                hint: "\(operation) sent nothing over MCU: track \(track)'s pan knob could not be read, so "
                    + "a relative V-Pot turn had no starting point and no readback. Another channel may still set it.",
                extras: refusalExtras
            ))
        }
        let targetStep = Self.panStep(value)
        if Self.panStep(before) == targetStep {
            var extras = refusalExtras
            extras["observed"] = before
            extras["observed_ax"] = before
            extras["verify_source"] = "ax_readback"
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        // The V-Pot turns whatever Logic assigned to it. Its LED ring must already show this track's
        // pan (the AX value, within one LED step) or the turn could move a send or a plug-in knob.
        let ringSnapshot = await cache.getPanEchoSnapshot(strip: track)
        let ring = ringSnapshot.updatedAt == nil ? nil : ringSnapshot.pan
        guard let ring, abs(ring - before) <= 0.2 else {
            refusalExtras["observed"] = before
            refusalExtras["vpot_ring"] = ring ?? NSNull()
            return .error(HonestContract.encodeStateC(
                error: .surfaceNotApplicable,
                hint: "\(operation) sent nothing over MCU: the V-Pot LED ring for track \(track) "
                    + (ring == nil ? "was never drawn" : "does not show its pan")
                    + ", so the V-Pot may be assigned to something else. Another channel may still set it.",
                extras: refusalExtras
            ))
        }
        if let refusal = Self.bankTargetOutOfRange(track) { return refusal }
        return await withProbedStripWrite(track: track, operation: operation) { strip in
            var current = before
            var sends = 0
            var stalled = 0
            while Self.panStep(current) != targetStep, sends < Self.panCorrectionBudget, stalled < 2 {
                let delta = targetStep - Self.panStep(current)
                let direction: MCUProtocol.VPotDirection = delta > 0 ? .clockwise : .counterClockwise
                guard await self.sendCommand(MCUProtocol.encodeVPot(
                    strip: strip, direction: direction, speed: UInt8(min(abs(delta), 15))
                )) else {
                    if sends == 0 { return Self.admissionRefusal(operation: operation, track: track) }
                    break
                }
                sends += 1
                var read: Double?
                for attempt in 0..<Self.stripButtonReadbackPollBudget {
                    read = await readPan(track)
                    if let read, Self.panStep(read) != Self.panStep(current) { break }
                    if attempt < Self.stripButtonReadbackPollBudget - 1 {
                        await self.sleep(.milliseconds(Self.stripButtonReadbackPollMilliseconds))
                    }
                }
                guard let read else { break }
                stalled = Self.panStep(read) == Self.panStep(current) ? stalled + 1 : 0
                current = read
            }
            var extras: [String: Any] = [
                "operation": operation, "requested": value, "track": track,
                "observed": current, "observed_ax": current, "observed_ax_before": before,
                "verify_source": "ax_readback", "pan_write_mode": "closed_loop_vpot",
                "vpot_sends": sends, "write_attempted": sends > 0,
            ]
            for (k, v) in await self.mcuConnectionExtras(snapshotNow: Date()) { extras[k] = v }
            if Self.panStep(current) == targetStep {
                return .success(HonestContract.encodeStateA(extras: extras))
            }
            return .error(HonestContract.encodeStateC(
                error: .readbackMismatch,
                hint: "\(operation): after \(sends) V-Pot turn(s) track \(track)'s pan reads "
                    + "\(Self.panStep(current)) of -64...63, not \(targetStep). Another channel may set the absolute value.",
                extras: extras
            ))
        }
    }

    private func executeSetMasterVolume(_ params: [String: String]) async -> ChannelResult {
        let operation = "mixer.set_master_volume"
        let value: Double
        do {
            value = try Self.requiredUnitValue(params["volume"], field: "volume", operation: operation)
        } catch let failure as ValidationFailure {
            return Self.invalidParams(failure.hint, operation: operation)
        } catch {
            return Self.invalidParams("Invalid MCU parameters for \(operation)", operation: operation)
        }
        let timeoutMs = Self.echoTimeoutMs
        func refused(_ hint: String) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: .readbackUnavailable, hint: "\(operation) sent nothing: \(hint)",
                extras: ["operation": operation, "requested": value, "write_attempted": false]))
        }
        // Logic maps this fader to the Master strip (control surfaces guide, Mackie Control faders).
        // It has to be on show before the write: a hidden one would move unseen.
        guard let before = await axReadback?.readStripFaders() else {
            return refused("the Mixer strips and their faders could not be read. Show the Mixer.")
        }
        let masters = before.indices.filter { before[$0].isMaster }
        guard masters.count == 1, let master = masters.first else {
            return refused("\(masters.count) Master strips are shown in the Mixer, so the strip this fader moves is not "
                + "settled. Show Logic's Master strip: All or Tracks view, with the Master/VCA filter on.")
        }
        let targetStep = AXValueExtractors.logicMixerFaderRawStep(value)
        func landed(_ strip: StripFader) -> Double {
            AXValueExtractors.logicMixerFaderPositionToContract(strip.raw / AXValueExtractors.logicMixerFaderRawMax)
        }
        // Send-time freshness, as for per-strip set_volume: a cached echo is not an answer to this write.
        let sendAt = Date()
        var extras: [String: Any] = [
            "operation": operation, "requested": value, "strip": before[master].name, "level": before[master].level,
            "observed": landed(before[master]), "strips_moved": [String](), "readback_source": "ax_strip_fader",
            "write_attempted": false,
        ]
        if Int(before[master].raw) == targetStep {
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        extras["write_attempted"] = true
        var echoed: Double?
        var after: [StripFader]?
        var sendValue = value
        var corrections = 0
        while true {
            let sentAt = Date()
            await transport.send(MCUProtocol.encodeFader(track: 8, value: sendValue))
            // The master fader echoes on channel 8 of the pitch-bend stream, per
            // MCU spec, into a slot no track strip writes.
            echoed = await pollFaderEcho(.master, target: value, timeoutMs: timeoutMs, requireFreshAfter: sentAt)
            after = await axReadback?.readStripFaders()
            // The same strips in the same places, or the reading says nothing about this write.
            if after?.map(\.name) != before.map(\.name) || after?.map(\.isMaster) != before.map(\.isMaster) { after = nil }
            // Without Logic's echo nothing is sent again.
            guard echoed != nil, let strip = after?[master] else { break }
            // The strip's own fader says where the write landed: Logic echoed the target's step for
            // a fader that stood one step lower (0.75789, 2026-12-23). As for a track fader (#1914),
            // a landing a step or two short is moved again by the difference.
            let stepError = targetStep - Int(strip.raw)
            if stepError == 0 || abs(stepError) > Self.volumeGridCorrectionMaxSteps
                || corrections == Self.volumeGridCorrectionBudget { break }
            corrections += 1
            sendValue = min(max(sendValue + (value - landed(strip)), 0.0), 1.0)
        }
        let moved = after.map { after in after.indices.filter { after[$0].raw != before[$0].raw } } ?? []
        extras["observed"] = after.map { landed($0[master]) } ?? NSNull()
        extras["level"] = after?[master].level ?? NSNull()
        extras["strips_moved"] = after == nil ? NSNull() : moved.map { before[$0].name }
        for (k, v) in await mcuConnectionExtras(snapshotNow: sendAt) { extras[k] = v }
        if corrections > 0 { extras["grid_corrections"] = corrections }
        guard echoed != nil else {
            return .success(HonestContract.encodeStateB(reason: .echoTimeout(ms: timeoutMs), extras: extras))
        }
        guard let after else {
            return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras))
        }
        guard moved.allSatisfy({ $0 == master }), Int(after[master].raw) == targetStep else {
            return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
        }
        return .success(HonestContract.encodeStateA(extras: extras))
    }

    /// The only way a momentary MCU button press is sent: Note On velocity 127, then velocity 0.
    /// A press with no release is a HELD button to Logic — measured 2026-09-26 (#862): after a
    /// bank-left walk and one bank-right, Logic auto-repeated both held bank buttons and redrew the
    /// LCD upper row between two windows every ~30 ms (443 SysEx frames in 3 s) from one TX triple
    /// per press; sending the release gave one redraw per press.
    /// One admission covers the press AND its release: a press without its release is a held
    /// button (#862), so once the press is admitted the release always follows.
    @discardableResult
    private func pressButton(_ function: MCUProtocol.ButtonFunction, strip: Int = 0) async -> Bool {
        guard OperationTraceContext.admitPhysicalEffect() else { return false }
        await transport.send(MCUProtocol.encodeButton(function, strip: strip, on: true))
        await transport.send(MCUProtocol.encodeButton(function, strip: strip, on: false))
        return true
    }

    private func sendTransport(_ command: MCUProtocol.TransportCommand) async -> ChannelResult {
        // #1692: the press and release outcomes are carried through. A refused press sent nothing;
        // a refused release after a sent press may leave the button's action (a wind) running.
        let button = MCUProtocol.transportButton(command)
        let pressSent = await transport.sendReportingStatus(MCUProtocol.encodeButton(button, strip: 0, on: true))
        // A refused press sent nothing to release.
        let releaseSent = pressSent
            ? await transport.sendReportingStatus(MCUProtocol.encodeButton(button, strip: 0, on: false))
            : false
        let extras: [String: Any] = ["function": "transport", "command": "\(command)",
                                     "mcu_press_sent": pressSent, "mcu_release_sent": releaseSent]
        // A refused press is a confirmed no-send: not terminal, write_attempted false, so a route
        // with a later rung (play, stop, record) still tries it. A refused release after a sent
        // press may already have acted, so it forbids fallback: a second rung would press again.
        guard pressSent else {
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "CoreMIDI refused the MCU button press; nothing was sent",
                extras: extras.merging(["write_attempted": false]) { _, b in b }
            ))
        }
        guard releaseSent else {
            return .error(HonestContract.encodeStateC(
                error: .portUnavailable,
                hint: "CoreMIDI refused the MCU button release after the press went out; the pressed action may be running",
                extras: extras.merging(["write_attempted": true, "fallback_unsafe": true]) { _, b in b }
            ))
        }
        // v3.1.2 (P0-1) — MCU transport buttons are press-only triggers; Logic
        // does not echo a transport state back over the same MIDI surface, so
        // every send is honestly `readback_unavailable`.
        return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras))
    }

    private func executeStripButton(
        _ function: MCUProtocol.ButtonFunction,
        operation: String,
        params: [String: String]
    ) async -> ChannelResult {
        let track: Int
        // `track.select` is not a toggle — callers always mean "make this track
        // the selected one." Forcing on=true avoids the previous bug where an
        // absent `enabled` param silently deselected (→ Drummer stayed focused).
        let enabled: Bool
        do {
            track = try Self.requiredTrackIndex(params["index"], operation: operation)
            if function == .select {
                enabled = true
            } else {
                enabled = try Self.requiredBool(params["enabled"], field: "enabled", operation: operation)
            }
        } catch let failure as ValidationFailure {
            return Self.invalidParams(failure.hint, operation: operation)
        } catch {
            return Self.invalidParams("Invalid MCU parameters for \(operation)", operation: operation)
        }

        guard function != .select else {
            return await executeSelect(track: track, operation: operation)
        }
        return await executeStripButtonSet(function, operation: operation, track: track, enabled: enabled)
    }

    /// `track.select` through the MCU Select button (#1906 phase 1: tried before the AX click).
    /// The press is confirmed only by the AX selected-track reading naming `track` afterwards.
    /// With no reading before the press nothing is sent and the refusal is non-terminal, so the
    /// router walks on to the Accessibility rung. A track already selected sends nothing.
    private func executeSelect(track: Int, operation: String) async -> ChannelResult {
        var extras: [String: Any] = [
            "function": "\(MCUProtocol.ButtonFunction.select)",
            "track": track,
            "enabled": true,
            "write_source": "mcu",
            "verification_source": "ax_selected_track",
        ]
        if let refusal = Self.bankTargetOutOfRange(track) { return refusal }
        return await withBankExclusion {
            guard let before = await self.axReadback?.readSelectedTrack() else {
                extras["write_attempted"] = false
                extras["observed"] = NSNull()
                extras["operation"] = operation
                extras["channel"] = "MCU"
                return .error(HonestContract.encodeStateC(
                    error: .trackStateUnreadable,
                    hint: "\(operation) sent nothing: the selected track could not be read, so an MCU "
                        + "Select press could not be confirmed. Another channel may still select it.",
                    extras: extras
                ))
            }
            if before == track {
                extras["observed"] = before
                extras["write_attempted"] = false
                return .success(HonestContract.encodeStateA(extras: extras))
            }
            // A Select press that lands on another track proves the bank is stale (#1906 review
            // 1): restore the selection, mark the bank untrusted and refuse non-terminally so the
            // Accessibility rung selects the requested track.
            var mismatch: (strip: Int, observed: Int?)?
            var lcdMismatch: (strip: Int, observed: String)?
            let result = await self.bankedStripWrite(targetTrack: track, operation: operation) { strip in
                let lcd = await self.lcdIdentity(track: track, strip: strip)
                extras["lcd_identity"] = lcd.wireValue
                if case .mismatch(let observed) = lcd {
                    lcdMismatch = (strip, observed)
                    return .success(HonestContract.encodeStateA(extras: ["write_attempted": false]))
                }
                await self.pressButton(.select, strip: strip)
                extras["write_attempted"] = true
                guard await self.pollSelectedTrack(track) else {
                    mismatch = (strip, await self.axReadback?.readSelectedTrack())
                    // Replaced by the refusal below once the walk home is done.
                    return .success(HonestContract.encodeStateA(extras: ["write_attempted": false]))
                }
                extras["observed"] = track
                return .success(HonestContract.encodeStateA(extras: extras))
            }
            if let lcdMismatch {
                self.bankPositionUntrusted = true
                return await self.stripBindingRefusal(
                    operation: operation, track: track, strip: lcdMismatch.strip,
                    selectionProbeAttempted: false, observedSelectedTrack: before,
                    selectionBefore: before, selectionRestored: true,
                    reason: "the MCU LCD cell of strip \(lcdMismatch.strip) shows '\(lcdMismatch.observed)', "
                        + "which cannot be track \(track)'s name; the bank position is stale"
                )
            }
            guard let mismatch else { return result }
            let restored = await self.restoreStripProbeSelection(
                originalTrack: before, operation: operation, bankWasBound: false
            )
            self.bankPositionUntrusted = true
            return await self.stripBindingRefusal(
                operation: operation, track: track, strip: mismatch.strip,
                selectionProbeAttempted: true, observedSelectedTrack: mismatch.observed,
                selectionBefore: before, selectionRestored: restored,
                reason: "the MCU Select press on strip \(mismatch.strip) selected track "
                    + "\(mismatch.observed.map { String($0) } ?? "unreadable") rather than \(track); the bank "
                    + "position is stale"
            )
        }
    }

    /// Runs `write` on the MCU strip for `track` only after the #1020 Select probe proved that strip
    /// is `track`, all under one bank lock. Unproven: nothing is written, the selection is
    /// restored, the bank is marked untrusted on a wrong-track probe, and the refusal is
    /// non-terminal so the router walks on (#1906 review 1).
    private func withProbedStripWrite(
        track: Int,
        operation: String,
        write: @escaping (Int) async -> ChannelResult
    ) async -> ChannelResult {
        await withBankExclusion {
            guard let original = await self.axReadback?.readSelectedTrack() else {
                return await self.stripBindingRefusal(
                    operation: operation, track: track, strip: track % 8,
                    selectionProbeAttempted: false, observedSelectedTrack: nil,
                    reason: "the selected track could not be read, so the MCU strip could not be bound "
                        + "to track \(track) and restored safely"
                )
            }
            guard original != track else {
                return await self.stripBindingRefusal(
                    operation: operation, track: track, strip: track % 8,
                    selectionProbeAttempted: false, observedSelectedTrack: original,
                    selectionBefore: original, selectionRestored: true,
                    reason: "track \(track) was already selected, so a Select probe could not prove "
                        + "which MCU strip is that track"
                )
            }
            var mismatch: (strip: Int, observed: Int?)?
            var lcdMismatch: (strip: Int, observed: String)?
            var lcdIdentity = MCULCDIdentity.unavailable
            var probeObserved: Int?
            let result = await self.bankedStripWrite(targetTrack: track, operation: operation) { strip in
                // #1906 WP1: the LCD cell names the strip's track. A cell that cannot be this
                // track's name refuses before the Select probe touches the selection.
                lcdIdentity = await self.lcdIdentity(track: track, strip: strip)
                if case .mismatch(let observed) = lcdIdentity {
                    lcdMismatch = (strip, observed)
                    return .success(HonestContract.encodeStateA(extras: ["write_attempted": false]))
                }
                await self.pressButton(.select, strip: strip)
                guard await self.pollSelectedTrack(track) else {
                    mismatch = (strip, await self.axReadback?.readSelectedTrack())
                    return .success(HonestContract.encodeStateA(extras: ["write_attempted": false]))
                }
                probeObserved = track
                return await write(strip)
            }
            let restored = await self.restoreStripProbeSelection(
                originalTrack: original, operation: operation,
                bankWasBound: mismatch == nil && lcdMismatch == nil && (result.isSuccess || probeObserved != nil)
            )
            if let lcdMismatch {
                self.bankPositionUntrusted = true
                return await self.stripBindingRefusal(
                    operation: operation, track: track, strip: lcdMismatch.strip,
                    selectionProbeAttempted: false, observedSelectedTrack: original,
                    selectionBefore: original, selectionRestored: restored,
                    reason: "the MCU LCD cell of strip \(lcdMismatch.strip) shows '\(lcdMismatch.observed)', "
                        + "which cannot be track \(track)'s name; the bank position is stale"
                )
            }
            if let mismatch {
                self.bankPositionUntrusted = true
                return await self.stripBindingRefusal(
                    operation: operation, track: track, strip: mismatch.strip,
                    selectionProbeAttempted: true, observedSelectedTrack: mismatch.observed,
                    selectionBefore: original, selectionRestored: restored,
                    reason: "the MCU Select probe on strip \(mismatch.strip) selected track "
                        + "\(mismatch.observed.map { String($0) } ?? "unreadable") rather than \(track); "
                        + "the bank position is stale"
                )
            }
            guard case .success(let message) = result else { return result }
            return .success(HonestContract.addExtras([
                "selection_probe_attempted": true,
                "selection_before": original,
                "selection_probe_observed": probeObserved.map { $0 as Any } ?? NSNull(),
                "selection_restored": restored,
                "lcd_identity": lcdIdentity.wireValue,
            ], into: message))
        }
    }

    /// The LCD verdict for `track` on `strip`, from the upper row Logic last drew and the AX name.
    private func lcdIdentity(track: Int, strip: Int) async -> MCULCDIdentity {
        guard let readTrackName = axReadback?.readTrackName else { return .unavailable }
        let snapshot = await cache.mcuUpperRowSnapshot()
        guard snapshot.sequence > 0 else { return .unavailable }
        return MCULCDIdentity.verdict(
            trackName: await readTrackName(track),
            cells: Self.bankWindowStrips(snapshot.row),
            strip: strip
        )
    }

    // MARK: - Strip buttons as a set (#1020)

    /// How many AX reads a strip-button press is given to show the new state, and the wait between
    /// them. A COUNT through the injected sleeper, as the bank window's polls are, so a test counts
    /// the waits instead of timing them (#804).
    static let stripButtonReadbackPollBudget = 10
    static let stripButtonReadbackPollMilliseconds = 50

    /// What confirms a strip-button set: the track-header button `AXValue` that the Accessibility
    /// channel reads for its own `track.set_mute` / `set_solo` / `set_arm`, and names the same way.
    /// The MCU LED echo is wired into no track state and cannot say which way a toggle went.
    static let stripButtonVerifySource = "ax_value"

    /// The AX read that answers whether a strip button's track state is on, or nil for a button
    /// this channel has no reading for. `.select` is not a toggle and has no state to compare.
    private func stripButtonStateReader(
        _ function: MCUProtocol.ButtonFunction
    ) -> (@Sendable (Int) async -> Bool?)? {
        guard let axReadback else { return nil }
        switch function {
        case .mute: return axReadback.readMuted
        case .solo: return axReadback.readSoloed
        case .recArm: return axReadback.readArmed
        default: return nil
        }
    }

    /// Mute, Solo and Record are TOGGLE buttons on the MCU: a press flips whatever Logic holds, and
    /// a release on its own is not a press (#1020, following the #862 measurement of how Logic
    /// handles a button). `enabled` therefore cannot be sent, only compared: read the track's state
    /// from its AX header, press once only when it differs, and confirm by reading again. Before
    /// this, `enabled: true` on an already-muted track unmuted it, and `enabled: false` sent a bare
    /// velocity-0 note that Logic ignored.
    ///
    /// With no reading before the press there is no way to know which way a press would move the
    /// track, so nothing is sent and the refusal carries a NON-terminal code: `ChannelRouter` walks
    /// past it to the next channel, where a terminal one would end the walk with nothing done.
    /// After a press the readback did not confirm, nothing is pressed again — a second press on a
    /// toggle is the opposite write — and the answer is State B with `write_attempted: true`.
    ///
    /// The read, the decision, the press and the readback run under ONE `withBankExclusion`. Read
    /// outside it, two concurrent `enabled: true` requests on a disarmed track both read "off", the
    /// lock then serialises their presses, and the second press disarms what the first armed: the
    /// actor re-enters at every `await`, so being an actor does not order them. Under the lock a
    /// request reads the state the previous one left. The read still comes before any bank press,
    /// so a request that already matches sends nothing at all, bank bytes included.
    private func executeStripButtonSet(
        _ function: MCUProtocol.ButtonFunction,
        operation: String,
        track: Int,
        enabled: Bool
    ) async -> ChannelResult {
        var extras: [String: Any] = [
            "function": "\(function)",
            "track": track,
            "enabled": enabled,
            "write_source": "mcu",
            "verification_source": Self.stripButtonVerifySource,
        ]
        let read = stripButtonStateReader(function)
        return await withBankExclusion {
            guard let read, let before = await read(track) else {
                extras["write_attempted"] = false
                extras["observed"] = NSNull()
                extras["operation"] = operation
                extras["channel"] = "MCU"
                return .error(HonestContract.encodeStateC(
                    error: .trackStateUnreadable,
                    hint: "\(operation) sent nothing: the MCU \(function) button toggles, and track \(track)'s "
                        + "\(function) state could not be read from its track header, so one press could set "
                        + "it or clear it. Another channel may still set it.",
                    extras: extras
                ))
            }
            if before == enabled {
                extras["observed"] = before
                extras["write_attempted"] = false
                return .success(HonestContract.encodeStateA(extras: extras))
            }

            var originalSelectedTrack: Int?
            var selectionProbeAttempted = false
            var observedSelectedTrack: Int?
            var bindingRefusal: (strip: Int, observed: Int?, reason: String)?
            let result = await bankedStripWrite(targetTrack: track, operation: operation) { strip in
                if self.axReadback?.selectTrack != nil {
                    originalSelectedTrack = await self.axReadback?.readSelectedTrack()
                    guard originalSelectedTrack != nil else {
                        return await self.stripBindingRefusal(
                            operation: operation,
                            track: track,
                            strip: strip,
                            selectionProbeAttempted: false,
                            observedSelectedTrack: nil,
                            reason: "the original selected track could not be read, so probing the MCU "
                                + "strip could not be restored safely"
                        )
                    }
                    guard originalSelectedTrack != track else {
                        return await self.stripBindingRefusal(
                            operation: operation,
                            track: track,
                            strip: strip,
                            selectionProbeAttempted: false,
                            observedSelectedTrack: originalSelectedTrack,
                            selectionBefore: originalSelectedTrack,
                            selectionRestored: true,
                            reason: "track \(track) was already selected before the candidate Select "
                                + "press, so an unchanged selection could not prove the press landed "
                                + "or bind strip \(strip) to that track"
                        )
                    }

                    if case .mismatch(let observed) = await self.lcdIdentity(track: track, strip: strip) {
                        bindingRefusal = (
                            strip: strip, observed: originalSelectedTrack,
                            reason: "the MCU LCD cell of strip \(strip) shows '\(observed)', which cannot be "
                                + "track \(track)'s name; currentBank is stale"
                        )
                        return .success(HonestContract.encodeStateA(extras: ["write_attempted": false]))
                    }
                    selectionProbeAttempted = true
                    await self.pressButton(.select, strip: strip)
                    for attempt in 0..<Self.stripButtonReadbackPollBudget {
                        observedSelectedTrack = await self.axReadback?.readSelectedTrack()
                        if observedSelectedTrack == track { break }
                        if attempt < Self.stripButtonReadbackPollBudget - 1 {
                            await self.sleep(.milliseconds(Self.stripButtonReadbackPollMilliseconds))
                        }
                    }
                    guard observedSelectedTrack == track else {
                        let observedLabel = observedSelectedTrack.map { String($0) } ?? "unreadable"
                        bindingRefusal = (
                            strip: strip,
                            observed: observedSelectedTrack,
                            reason: "selecting candidate strip \(strip) selected track "
                                + "\(observedLabel) rather than "
                                + "the requested track \(track); currentBank is stale or the strip identity "
                                + "cannot be bound"
                        )
                        // `bankedStripWrite` must still finish its witnessed walk home before AX
                        // restoration can safely establish a new bank-zero anchor. This internal
                        // success is replaced by the State C binding receipt below; no toggle ran.
                        return .success(HonestContract.encodeStateA(extras: [
                            "write_attempted": false,
                        ]))
                    }
                }

                guard await self.pressButton(function, strip: strip) else {
                    return Self.admissionRefusal(operation: operation, track: track)
                }
                extras["write_attempted"] = true
                var observed: Bool?
                for attempt in 0..<Self.stripButtonReadbackPollBudget {
                    observed = await read(track)
                    // ADR-005: every verification poll attempt is a traced phase (no-op without an
                    // active mutation trace).
                    await OperationTraceContext.record(.verificationPoll, attributes: [
                        "outcome": observed == enabled ? "matched" : "pending",
                    ])
                    if observed == enabled { break }
                    if attempt < Self.stripButtonReadbackPollBudget - 1 {
                        await self.sleep(.milliseconds(Self.stripButtonReadbackPollMilliseconds))
                    }
                }
                if let observed {
                    extras["observed"] = observed
                } else {
                    extras["observed"] = NSNull()
                }
                guard observed == enabled else {
                    return .success(HonestContract.encodeStateB(
                        reason: observed == nil ? .readbackUnavailable : .readbackMismatch,
                        extras: extras
                    ))
                }
                return .success(HonestContract.encodeStateA(extras: extras))
            }

            var selectionRestored: Bool?
            if selectionProbeAttempted, let originalSelectedTrack {
                selectionRestored = await self.restoreStripProbeSelection(
                    originalTrack: originalSelectedTrack,
                    operation: operation,
                    bankWasBound: bindingRefusal == nil && result.isSuccess
                )
            }

            if let bindingRefusal {
                return await self.stripBindingRefusal(
                    operation: operation,
                    track: track,
                    strip: bindingRefusal.strip,
                    selectionProbeAttempted: true,
                    observedSelectedTrack: bindingRefusal.observed,
                    selectionBefore: originalSelectedTrack,
                    selectionRestored: selectionRestored,
                    reason: bindingRefusal.reason
                )
            }
            guard case .success(let message) = result else { return result }
            guard selectionProbeAttempted else { return result }
            let probeExtras: [String: Any] = [
                "selection_probe_attempted": true,
                "selection_before": originalSelectedTrack.map { $0 as Any } ?? NSNull(),
                "selection_probe_observed": observedSelectedTrack.map { $0 as Any } ?? NSNull(),
                "selection_restored": selectionRestored ?? false,
            ]
            return .success(Self.withProbeSelection(
                message, probeExtras: probeExtras, restored: selectionRestored == true))
        }
    }

    /// A strip select is a non-destructive identity probe; the actual mute / solo / arm toggle was
    /// not sent. This error is intentionally non-terminal so the router may use another channel.
    private func stripBindingRefusal(
        operation: String,
        track: Int,
        strip: Int,
        selectionProbeAttempted: Bool,
        observedSelectedTrack: Int?,
        selectionBefore: Int? = nil,
        selectionRestored: Bool? = nil,
        reason: String
    ) async -> ChannelResult {
        var extras: [String: Any] = [
            "operation": operation,
            "channel": "MCU",
            "track": track,
            "strip": strip,
            "write_attempted": false,
            "selection_probe_attempted": selectionProbeAttempted,
            "observed_selected_track": observedSelectedTrack.map { $0 as Any } ?? NSNull(),
        ]
        if let selectionBefore { extras["selection_before"] = selectionBefore }
        if let selectionRestored { extras["selection_restored"] = selectionRestored }
        for (key, value) in await mcuConnectionExtras() { extras[key] = value }
        return .error(HonestContract.encodeStateC(
            error: .bankWalkUnverified,
            hint: "\(operation) sent no strip toggle: \(reason). Another channel may still set it.",
            extras: extras
        ))
    }

    /// #1906: the Select probe moved the user's selection. A value that landed while the selection
    /// stayed moved is not State A: it is State B `selection_not_restored`.
    static func withProbeSelection(_ message: String, probeExtras: [String: Any], restored: Bool) -> String {
        guard !restored,
              var object = (try? JSONSerialization.jsonObject(with: Data(message.utf8))) as? [String: Any],
              object["state"] as? String == "A" else {
            return HonestContract.addExtras(probeExtras, into: message)
        }
        for key in ["success", "verified", "state", "reason"] { object.removeValue(forKey: key) }
        return HonestContract.encodeStateB(
            reason: .selectionNotRestored, extras: object.merging(probeExtras) { _, new in new })
    }

    /// Restore a probe's original selection without leaving `currentBank` stale. A successful
    /// strip write proved the candidate bank, and `bankedStripWrite` has already walked home, so
    /// the original track can be selected through the same witnessed walk and that walk can return
    /// home again. If the write refused because the starting bank was already stale, only the
    /// exact AX selector can restore the UI; that may re-bank Logic, so bookkeeping is marked
    /// untrusted and later strip-relative operations refuse until an explicit left-edge reset.
    private func restoreStripProbeSelection(
        originalTrack: Int,
        operation: String,
        bankWasBound: Bool
    ) async -> Bool {
        if await axReadback?.readSelectedTrack() == originalTrack { return true }

        if bankWasBound,
           await restoreSelectionWithMCU(track: originalTrack, operation: operation) {
            return true
        }

        guard let selectTrack = axReadback?.selectTrack else {
            bankPositionUntrusted = true
            return false
        }
        bankPositionUntrusted = true
        // Six-character LCD rows can be identical across banks, so an unchanged bank-left redraw
        // cannot prove the left edge from an unknown starting point. Exact AX selection of track 0
        // is the only available anchor: Logic must show the first window to keep track 0 visible.
        guard await selectTrack(0), await pollSelectedTrack(0) else {
            _ = await selectTrack(originalTrack)
            _ = await pollSelectedTrack(originalTrack)
            return false
        }
        currentBank = Self.bankIndexRange.lowerBound
        windowOffsetUnaligned = false
        bankPositionUntrusted = false

        if originalTrack == 0 { return true }
        if await restoreSelectionWithMCU(track: originalTrack, operation: operation) { return true }

        // The banked restore did not establish the original selection. Preserve the user's exact
        // selection through AX, but keep bank addressing untrusted because AX may re-bank again.
        bankPositionUntrusted = true
        guard await selectTrack(originalTrack) else { return false }
        return await pollSelectedTrack(originalTrack)
    }

    private func restoreSelectionWithMCU(track: Int, operation: String) async -> Bool {
        let restored = await bankedStripWrite(
            targetTrack: track,
            operation: "\(operation).restore_selection"
        ) { strip in
            await self.pressButton(.select, strip: strip)
            guard await self.pollSelectedTrack(track) else {
                return await self.stripBindingRefusal(
                    operation: operation,
                    track: track,
                    strip: strip,
                    selectionProbeAttempted: true,
                    observedSelectedTrack: await self.axReadback?.readSelectedTrack(),
                    reason: "the MCU selection restore did not select the original track"
                )
            }
            return .success(HonestContract.encodeStateA(extras: [
                "operation": operation,
                "selection_restored": true,
            ]))
        }
        guard case .success = restored else { return false }
        return await axReadback?.readSelectedTrack() == track
    }

    private func pollSelectedTrack(_ track: Int) async -> Bool {
        for attempt in 0..<Self.stripButtonReadbackPollBudget {
            if await axReadback?.readSelectedTrack() == track { return true }
            if attempt < Self.stripButtonReadbackPollBudget - 1 {
                await sleep(.milliseconds(Self.stripButtonReadbackPollMilliseconds))
            }
        }
        return false
    }

    private func executeAutomation(_ params: [String: String]) async -> ChannelResult {
        let operation = "track.set_automation"
        let track: Int
        let mode: String
        let function: MCUProtocol.ButtonFunction
        do {
            (mode, function) = try Self.requiredAutomationMode(params["mode"], operation: operation)
            track = try Self.requiredTrackIndex(params["index"], operation: operation)
        } catch let failure as ValidationFailure {
            return Self.invalidParams(failure.hint, operation: operation)
        } catch {
            return Self.invalidParams("Invalid MCU parameters for \(operation)", operation: operation)
        }
        let requestedMode = AutomationMode(rawValue: mode)
        var extras: [String: Any] = [
            "function": "set_automation",
            "track": track,
            "mode": mode,
        ]
        var observedMode = await axReadback?.readAutomationMode(track)
        if observedMode == requestedMode {
            extras["observed_mode"] = observedMode?.rawValue
            extras["write_attempted"] = false
            return .success(HonestContract.encodeStateA(extras: extras))
        }

        return await withBanking(targetTrack: track, operation: operation) { strip in
            await self.pressButton(.select, strip: strip)
            var observedSelectedTrack: Int?
            if let axReadback = self.axReadback {
                for attempt in 0..<10 {
                    observedSelectedTrack = await axReadback.readSelectedTrack()
                    if observedSelectedTrack == track { break }
                    if attempt < 9 { try? await Task.sleep(nanoseconds: 50_000_000) }
                }
            }
            extras["write_attempted"] = true
            extras["automation_write_attempted"] = false
            if let observedSelectedTrack {
                extras["observed_selected_track"] = observedSelectedTrack
            }
            guard observedSelectedTrack == track else {
                return .success(HonestContract.encodeStateB(
                    reason: observedSelectedTrack == nil ? .readbackUnavailable : .readbackMismatch,
                    extras: extras
                ))
            }

            await self.pressButton(function)
            extras["automation_write_attempted"] = true
            let reconcileModal = self.axReadback?.reconcileModal
            var modal = AutomationModalWatch()
            if let axReadback = self.axReadback {
                for attempt in 0..<10 {
                    observedMode = await axReadback.readAutomationMode(track)
                    // ADR-005: every verification poll attempt is a traced
                    // phase (no-op without an active mutation trace).
                    await OperationTraceContext.record(.verificationPoll, attributes: [
                        "outcome": observedMode == requestedMode ? "matched" : "pending",
                    ])
                    // #1077: the modal set is read AFTER the mode in the same poll, so a dialog
                    // Logic raises while applying the mode is seen by the poll that sees the mode
                    // land. Two consecutive clean reads are asked for because one clean read
                    // taken just before a late dialog appears would otherwise end the loop.
                    if let reconcileModal { await modal.poll(reconcileModal) }
                    if observedMode == requestedMode, reconcileModal == nil || modal.cleanStreak >= 2 {
                        break
                    }
                    if attempt < 9 { await self.sleep(.milliseconds(50)) }
                }
            }
            if let observedMode { extras["observed_mode"] = observedMode.rawValue }
            if reconcileModal != nil {
                modal.apply(to: &extras)
                // A blocker still up is the fact the client must act on, whatever the mode read.
                if modal.lastRead == .open {
                    return .success(HonestContract.encodeStateB(reason: .modalLeftOpen, extras: extras))
                }
            }
            guard observedMode == requestedMode else {
                return .success(HonestContract.encodeStateB(
                    reason: observedMode == nil ? .readbackUnavailable : .readbackMismatch,
                    extras: extras
                ))
            }
            // A modal set that could not be read cannot certify the mode either.
            if reconcileModal != nil, modal.lastRead == .unreadable {
                return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras))
            }
            return .success(HonestContract.encodeStateA(extras: extras))
        }
    }

    // MARK: - Validation

    private static func invalidParams(_ hint: String, operation: String) -> ChannelResult {
        .error(HonestContract.encodeStateC(
            error: .invalidParams,
            hint: hint,
            extras: ["operation": operation, "channel": "MCU"]
        ))
    }

    private static func requiredTrackIndex(_ raw: String?, operation: String) throws -> Int {
        try requiredInt(
            raw,
            field: "index",
            range: 0...255,
            operation: operation,
            rangeDescription: "0...255"
        )
    }

    private static func requiredInt(
        _ raw: String?,
        field: String,
        range: ClosedRange<Int>,
        operation: String,
        rangeDescription: String
    ) throws -> Int {
        guard let rawValue = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !rawValue.isEmpty else {
            throw ValidationFailure(hint: "\(operation) requires '\(field)' as an integer in \(rangeDescription)")
        }
        guard let value = Int(rawValue), range.contains(value) else {
            throw ValidationFailure(hint: "\(operation) requires '\(field)' as an integer in \(rangeDescription)")
        }
        return value
    }

    private static func requiredUnitValue(_ raw: String?, field: String, operation: String) throws -> Double {
        try requiredDouble(
            raw,
            field: field,
            range: 0.0...1.0,
            operation: operation,
            rangeDescription: "0.0 and 1.0"
        )
    }

    private static func requiredPanValue(_ raw: String?, operation: String) throws -> Double {
        try requiredDouble(
            raw,
            field: "pan",
            range: -1.0...1.0,
            operation: operation,
            rangeDescription: "-1.0 and 1.0"
        )
    }

    private static func requiredDouble(
        _ raw: String?,
        field: String,
        range: ClosedRange<Double>,
        operation: String,
        rangeDescription: String
    ) throws -> Double {
        guard let rawValue = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !rawValue.isEmpty else {
            throw ValidationFailure(hint: "\(operation) requires '\(field)' as a finite number between \(rangeDescription)")
        }
        guard let value = Double(rawValue), value.isFinite, range.contains(value) else {
            throw ValidationFailure(hint: "\(operation) requires '\(field)' as a finite number between \(rangeDescription)")
        }
        return value
    }

    private static func requiredBool(_ raw: String?, field: String, operation: String) throws -> Bool {
        guard let rawValue = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !rawValue.isEmpty else {
            throw ValidationFailure(hint: "\(operation) requires '\(field)' as true/false or 1/0")
        }
        switch rawValue.lowercased() {
        case "true", "1":
            return true
        case "false", "0":
            return false
        default:
            throw ValidationFailure(hint: "\(operation) requires '\(field)' as true/false or 1/0")
        }
    }

    private static func requiredAutomationMode(
        _ raw: String?,
        operation: String
    ) throws -> (String, MCUProtocol.ButtonFunction) {
        guard let mode = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !mode.isEmpty else {
            throw ValidationFailure(
                hint: "\(operation) requires 'mode' as one of read, write, touch, latch, trim"
            )
        }
        switch mode {
        case "read":
            return (mode, .automationRead)
        case "write":
            return (mode, .automationWrite)
        case "touch":
            return (mode, .automationTouch)
        case "latch":
            return (mode, .automationLatch)
        case "trim":
            return (mode, .automationTrim)
        default:
            throw ValidationFailure(
                hint: "Unknown automation mode: \(mode). \(operation) requires 'mode' as one of read, write, touch, latch, trim"
            )
        }
    }

    // MARK: - Bank window (#862)

    /// One poll of the LCD upper row while a bank move is awaited.
    static let bankWindowPollMilliseconds = 25

    /// How many upper-row polls a bank move is given. A COUNT, not a deadline: the wait is
    /// `echoTimeoutMs` worth of 25 ms polls, so a test that injects a sleeper returning at once
    /// can count the polls instead of timing them (#804), and a loaded machine can only make the
    /// loop turn slower, never more often.
    static var bankWindowPollBudget: Int { max(1, echoTimeoutMs / bankWindowPollMilliseconds) }

    /// The only readback a bank move has. Nothing in the MCU protocol reports the bank offset;
    /// what Logic does report, after every bank move, is the eight six-character names of the
    /// strips now under the surface, as the LCD upper row (measured 2026-09-13, #862).
    static let bankWindowVerifySource = "mcu_lcd_upper_row"

    /// Bank bookkeeping is clamped to the 32 banks of a 256-track project.
    static let bankIndexRange = 0...31

    /// `mixer.bank`: move the MCU window `count` banks left or right, one press at a time, and
    /// say how many of those presses Logic moved the window for.
    ///
    /// The press being sent proves nothing — `withBanking` sends the same bytes and measured a
    /// miss (#862, 2026-09-11), and two presses sent back to back moved Logic 12.3 ONE bank
    /// (#862, 2026-09-27). So every step is its own press and its own readback: snapshot the LCD
    /// upper row, press once, then poll. A step MOVED when the row was WRITTEN after that step's
    /// snapshot (`mcuUpperRowWriteSequence` advanced), stopped moving (the sequence unchanged
    /// across two consecutive polls — Logic may redraw a row in several partial SysEx writes, and
    /// the first of them is not the window), and READS differently from that step's snapshot. A
    /// step whose redraw left the bytes identical is UNCHANGED: at bank 0 pressing left, at the
    /// last bank pressing right, or eight neighbours whose six-char truncations coincide all look
    /// like that, and six characters cannot tell them apart. A step with no quiescent redraw
    /// inside the poll budget had NO REDRAW. The walk stops at the first step that did not move,
    /// and no further press is sent.
    ///
    /// State A means every one of the `count` presses produced its own quiescent redraw to a row
    /// different from the one before it. It still cannot say WHICH bank is showing — six-char
    /// names are not an index — only that each step moved. No step moved is the single-press
    /// answer: State B `noop_unobservable` for an unchanged row, State B echo timeout for no
    /// redraw. Some but not all steps moved is State B too: `readback_mismatch` when the stopping
    /// step redrew unchanged (the end of the mixer in that direction), echo timeout when it did
    /// not redraw. `banks_moved` never exceeds the steps witnessed. A row that was never received
    /// at all is refused BEFORE anything is sent, because with nothing to compare against there
    /// is no way to know whether Logic moved and no honest answer to give afterwards.
    ///
    /// `currentBank` is bookkeeping this file keeps about itself, never read back from Logic; it
    /// moves by the witnessed `banks_moved` only, and both values are reported so drift is visible.
    private func executeBank(_ params: [String: String]) async -> ChannelResult {
        let operation = "mixer.bank"
        let direction: String
        let count: Int
        do {
            direction = try Self.requiredBankDirection(params["direction"], operation: operation)
            count = try Self.optionalBankCount(params["count"], operation: operation)
        } catch {
            let hint = (error as? ValidationFailure)?.hint ?? "Invalid MCU parameters for \(operation)"
            // Every reply this handler gives says how far it got; a refused parameter got nowhere.
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: hint,
                extras: [
                    "operation": operation, "channel": "MCU",
                    "bank_presses_sent": 0, "banks_moved": 0,
                    "step_windows": [String](), "requested_step_windows": [String](),
                ]
            ))
        }
        let button: MCUProtocol.ButtonFunction = direction == "right" ? .bankRight : .bankLeft
        let sign = direction == "right" ? 1 : -1

        return await withBankExclusion {
            let bookkeepingBefore = currentBank
            var extras: [String: Any] = [
                "operation": operation,
                "channel": "MCU",
                "direction": direction,
                "bank_bookkeeping_before": bookkeepingBefore,
            ]

            // Snapshot BEFORE the first byte goes out: the comparison is against what the row
            // held when the caller asked, not against whatever a poll happens to read first.
            let before = await cache.mcuUpperRowSnapshot()
            guard before.sequence > 0 else {
                extras["write_attempted"] = false
                extras["bank_presses_sent"] = 0
                extras["banks_moved"] = 0
                extras["banks_requested"] = count
                extras["step_windows"] = [String]()
                extras["requested_step_windows"] = [String]()
                extras["verify_source"] = Self.bankWindowVerifySource
                extras["safe_to_retry"] = false
                extras["automatic_precondition_attempts_exhausted"] = true
                extras["terminal"] = true
                extras["terminal_scope"] = "mcp_request_only"
                extras["human_intervention_required"] = false
                extras["human_intervention_requests"] = 0
                extras["human_dependent_transitions"] = 0
                for (k, v) in await mcuConnectionExtras() { extras[k] = v }
                let hint = "\(operation) sent nothing: the MCU LCD upper row has never been received on this "
                    + "server, so there is no bank window to compare a move against. This invocation "
                    + "terminated before sending a bank press because it has no authorized in-operation "
                    + "precondition recovery."
                return .error(HonestContract.encodeStateC(
                    error: .readbackUnavailable, hint: hint, extras: extras
                ))
            }
            extras["window_before"] = before.row

            var banksMoved = 0
            var pressesSent = 0
            var writesObserved = 0
            var stepWindows: [String] = []
            // One row for each caller-requested bank step, in order. `stepWindows` remains the
            // complete diagnostic trace and may additionally contain ambiguity-probe rows.
            var requestedStepWindows: [String] = []
            var lastWindow = before.row
            // nil while every step so far moved; otherwise how the stopping step ended.
            var stoppedQuiescent: Bool?
            var stoppedUnchanged = false
            var stepsDisambiguated = 0
            var probeUnresolved = false
            var probeWindowMoves = 0
            for step in 0..<count {
                var stepBefore = before
                if step > 0 { stepBefore = await cache.mcuUpperRowSnapshot() }
                let reading = await bankStep(button, from: stepBefore)
                pressesSent += 1
                writesObserved += reading.writes
                stepWindows.append(reading.window)
                requestedStepWindows.append(reading.window)
                lastWindow = reading.window

                guard reading.redrew else {
                    stoppedQuiescent = reading.quiescent
                    break
                }
                guard !reading.unchanged else {
                    stoppedQuiescent = true
                    stoppedUnchanged = true
                    break
                }
                banksMoved += 1
                guard !reading.fullShift else { continue }
                // The flag is what a later strip write reads. A bank-left step is never probed.
                guard button == .bankRight else {
                    windowOffsetUnaligned = true
                    continue
                }
                let probe = await probeAmbiguousRightStep(after: reading.window)
                pressesSent += probe.windows.count
                writesObserved += probe.writes
                stepWindows += probe.windows
                lastWindow = probe.windows.last ?? lastWindow
                if probe.verdict == .fullShift {
                    stepsDisambiguated += 1
                    continue
                }
                windowOffsetUnaligned = true
                if probe.verdict == .unresolved {
                    probeUnresolved = true
                    probeWindowMoves = probe.extraWindowMoves
                    break
                }
                // The probe was the next step's press, and it redrew the same row: Logic's last
                // bank. A further press would only say so again.
                if step + 1 < count {
                    stoppedQuiescent = true
                    stoppedUnchanged = true
                    break
                }
            }

            extras["bank_presses_sent"] = pressesSent
            extras["banks_moved"] = banksMoved
            extras["bank_steps_disambiguated"] = stepsDisambiguated
            extras["bank_probe_unresolved"] = probeUnresolved
            extras["banks_requested"] = count
            extras["step_windows"] = stepWindows
            extras["requested_step_windows"] = requestedStepWindows
            extras["upper_row_writes_observed"] = writesObserved
            extras["window_after"] = lastWindow
            for (k, v) in await mcuConnectionExtras() { extras[k] = v }

            if banksMoved + probeWindowMoves > 0 {
                currentBank = min(
                    max(currentBank + sign * (banksMoved + probeWindowMoves), Self.bankIndexRange.lowerBound),
                    Self.bankIndexRange.upperBound
                )
            }
            extras["bank_bookkeeping_after"] = currentBank
            // The one reading that re-establishes the offset: bank left redrew unchanged, which is
            // Logic at its left end, and the bookkeeping agrees it is bank 0.
            if stoppedUnchanged, sign < 0, currentBank == Self.bankIndexRange.lowerBound {
                windowOffsetUnaligned = false
            }

            if probeUnresolved {
                extras["readback_source"] = Self.bankWindowVerifySource
                extras["surface_limitation"] = "bank step \(banksMoved) redrew the LCD upper row to one that may "
                    + "be the old row slid by fewer than eight strips, and the probe that settles it (one more "
                    + "Bank Right, then a Bank Left back to the same row) did not read back as either answer; "
                    + "the walk stopped there and strip-relative writes refuse until the bank is walked left "
                    + "to its end"
                return .success(HonestContract.encodeStateB(
                    reason: .readbackMismatch, extras: extras
                ))
            }

            guard let quiescent = stoppedQuiescent else {
                extras["verify_source"] = Self.bankWindowVerifySource
                extras["strips"] = Self.bankWindowStrips(lastWindow)
                return .success(HonestContract.encodeStateA(extras: extras))
            }

            guard stoppedUnchanged else {
                extras["readback_source"] = Self.bankWindowVerifySource
                extras["row_quiescent"] = quiescent
                return .success(HonestContract.encodeStateB(
                    reason: .echoTimeout(ms: Self.echoTimeoutMs), extras: extras
                ))
            }

            extras["verify_source"] = Self.bankWindowVerifySource
            guard banksMoved > 0 else {
                let limitation = "the LCD upper row redrew with the same six-character names it held before "
                    + "the press; an identical redraw cannot confirm a bank move (bank 0 pressed left, the "
                    + "last bank pressed right, or eight neighbours whose truncated names coincide)"
                extras["surface_limitation"] = limitation
                return .success(HonestContract.encodeStateB(
                    reason: .noopUnobservable, extras: extras
                ))
            }
            let limitation = "the LCD upper row moved \(banksMoved) of \(count) requested banks, then redrew "
                + "unchanged on the next press; an identical redraw is what the end of the mixer in that "
                + "direction looks like (or eight neighbours whose truncated names coincide), so no further "
                + "press was sent"
            extras["surface_limitation"] = limitation
            return .success(HonestContract.encodeStateB(
                reason: .readbackMismatch, extras: extras
            ))
        }
    }

    /// What one bank press did to the LCD upper row, measured against the snapshot taken before it.
    private struct BankStepReading {
        /// Upper-row writes that arrived after the press.
        let writes: Int
        /// The row as it stood when the polling stopped.
        let window: String
        /// The write count held still for one more poll after the last fresh write.
        let quiescent: Bool
        /// The row reads exactly as it did before the press.
        let unchanged: Bool
        /// The new row cannot be the old one slid by fewer than eight strips (see
        /// `mayBeShortShift`). False for a step that did not move.
        let fullShift: Bool

        /// A fresh write arrived and the row then held still.
        var redrew: Bool { writes > 0 && quiescent }
        /// The one thing a bank step can be witnessed doing: a quiescent redraw to a different row.
        var moved: Bool { redrew && !unchanged }
    }

    /// ONE bank step, the only measurement a bank move has (#862, #1020): press the button once
    /// (with its release), then poll the upper row through the injected sleeper for at most
    /// `bankWindowPollBudget` polls. Fresh means WRITTEN after `stepBefore`, strictly. Quiescent
    /// means the write count held still for one more poll after the last fresh write. `mixer.bank`
    /// and `withBanking` both step through here, so there is one definition of a bank step moving.
    private func bankStep(
        _ button: MCUProtocol.ButtonFunction,
        from stepBefore: (row: String, sequence: UInt64)
    ) async -> BankStepReading {
        await pressButton(button)
        var after = stepBefore
        var quiescent = false
        for _ in 0..<Self.bankWindowPollBudget {
            await sleep(.milliseconds(Self.bankWindowPollMilliseconds))
            let snapshot = await cache.mcuUpperRowSnapshot()
            guard snapshot.sequence > stepBefore.sequence else { continue }
            if snapshot.sequence == after.sequence {
                quiescent = true
                break
            }
            after = snapshot
        }
        let unchanged = after.row == stepBefore.row
        return BankStepReading(
            writes: Int(clamping: after.sequence - stepBefore.sequence),
            window: after.row,
            quiescent: quiescent,
            unchanged: unchanged,
            fullShift: !unchanged && !Self.mayBeShortShift(
                before: stepBefore.row, after: after.row, rightward: button == .bankRight
            )
        )
    }

    /// Whether a changed upper row could be the old one slid by k < 8 strips. Logic stops the last
    /// bank at the last strip: measured 2026-09-27 on a 21-strip project, bank right from strips
    /// 8-15 showed strips 13-20, a shift of five, and strip 0 then named track 13 (#1020). So a
    /// bank-right step is suspect when, for some k in 1...7, `after[i] == before[i + k]` for every
    /// i in 0..<8-k (bank left: `after[i + k] == before[i]`). A real short shift always satisfies
    /// that; repeated names can only make it true more often, so the answer errs toward refusing.
    /// A row longer than 56 characters has no provable cell boundaries and counts as suspect.
    static func mayBeShortShift(before: String, after: String, rightward: Bool) -> Bool {
        guard before.count <= 56, after.count <= 56 else { return true }
        let old = bankWindowStrips(before)
        let new = bankWindowStrips(after)
        for k in 1...7 {
            var slid = true
            for i in 0..<(8 - k) {
                let same: Bool = rightward ? (new[i] == old[i + k]) : (new[i + k] == old[i])
                if !same {
                    slid = false
                    break
                }
            }
            if slid { return true }
        }
        return false
    }

    /// The eight seven-character cells of a 56-character LCD row — six characters of name and
    /// one separator — with trailing spaces trimmed. A row that is not 56 characters long is
    /// padded or cut to 56 first so the cell boundaries stay where the surface draws them.
    static func bankWindowStrips(_ row: String) -> [String] {
        let chars = Array(row.padding(toLength: 56, withPad: " ", startingAt: 0))
        return stride(from: 0, to: chars.count, by: 7).map { start in
            var cell = String(chars[start..<start + 7])
            while cell.hasSuffix(" ") { cell.removeLast() }
            return cell
        }
    }

    private static func requiredBankDirection(_ raw: String?, operation: String) throws -> String {
        let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard value == "left" || value == "right" else {
            throw ValidationFailure(hint: "\(operation) requires 'direction' as left or right")
        }
        return value
    }

    private static func optionalBankCount(_ raw: String?, operation: String) throws -> Int {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return 1 }
        return try requiredInt(
            raw,
            field: "count",
            range: 1...31,
            operation: operation,
            rangeDescription: "1...31"
        )
    }

    // MARK: - Banking (Proper Queue)

    /// Serialises everything that moves the bank AND everything that addresses a strip. `withBanking`
    /// moves it and moves it back; `executeBank` moves it and leaves it. Interleaving the two would
    /// restore a bank neither asked for. A strip index names a channel only relative to the bank
    /// Logic is showing, and `executeBank` updates `currentBank` only after its walk, so a strip
    /// write that read `currentBank` while a walk was suspended in a poll would land in whatever
    /// bank the walk had already drawn (#862). Every strip-relative operation therefore holds this
    /// lock too, including the one whose track is in the bank the bookkeeping holds.
    ///
    /// Not re-entrant: nothing running under it may call `withBanking`, `withBankExclusion` or
    /// `executeBank`, or it waits for itself.
    private func withBankExclusion(_ body: () async -> ChannelResult) async -> ChannelResult {
        // Wait if another banking operation is in progress (loop to handle spurious wakeups)
        while isBanking {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                bankingQueue.append(continuation)
            }
        }

        isBanking = true
        defer {
            isBanking = false
            if !bankingQueue.isEmpty {
                bankingQueue.removeFirst().resume()
            }
        }
        return await body()
    }

    /// Test-only observation: how many callers are parked waiting for `withBankExclusion`. A test
    /// that holds the lock open needs to know a second caller reached it without reading a clock.
    var bankExclusionWaiterCount: Int { bankingQueue.count }

    /// One leg of a bank walk: the presses sent, how many of them moved, and the upper row after
    /// each press. On the outward leg `banksMoved` counts only full eight-strip steps, and
    /// `shortStepMoved` says the stopping step did move the window, possibly by fewer than eight.
    private struct BankWalkLeg {
        var pressesSent = 0
        var banksMoved = 0
        var shortStepMoved = false
        var stepWindows: [String] = []
        /// Ambiguous bank-right steps a probe proved moved a full eight (`probeAmbiguousRightStep`).
        var stepsDisambiguated = 0
        /// The probe after the stopping step settled nothing; the window may be where it left it.
        var probeUnresolved = false
        /// Probe presses that changed the row and were not undone (0 or 1).
        var probeWindowMoves = 0

        /// Steps the walk home owes: every step that moved the window, full or not, and a probe
        /// press that moved it and was not walked back.
        var windowMoves: Int { banksMoved + (shortStepMoved ? 1 : 0) + probeWindowMoves }
    }

    /// What one probe settled about an ambiguous bank-right step.
    private struct BankProbe {
        enum Verdict { case lastBank, fullShift, unresolved }
        let verdict: Verdict
        /// The row after each probe press, in order (one or two).
        let windows: [String]
        let writes: Int
        /// Probe presses that changed the row and were not undone (0 or 1).
        let extraWindowMoves: Int
    }

    /// Settle a bank-right step whose new row may be the old one slid by fewer than eight strips
    /// (#1020). Logic clamps only the LAST right step (offset becomes min(offset + 8, N - 8)), so
    /// one more Bank Right answers the question:
    /// - it redraws the same row: the window is at Logic's last bank and the step may have been
    ///   clamped (`lastBank`, one press sent);
    /// - it moves: the step was not the last one, so it moved a full eight. One Bank Left then has
    ///   to redraw the ambiguous step's row byte for byte — measured live, left from the clamped
    ///   offset 13 lands on 8, the previous multiple of eight — before the walk continues
    ///   (`fullShift`, two presses sent);
    /// - anything else settles nothing (`unresolved`).
    /// The caller holds `withBankExclusion`.
    private func probeAmbiguousRightStep(after row: String) async -> BankProbe {
        let probeBefore = await cache.mcuUpperRowSnapshot()
        let probe = await bankStep(.bankRight, from: probeBefore)
        if probe.redrew, probe.window == row {
            return BankProbe(verdict: .lastBank, windows: [probe.window], writes: probe.writes, extraWindowMoves: 0)
        }
        guard probe.moved else {
            let changed = probe.writes > 0 && probe.window != row
            return BankProbe(
                verdict: .unresolved, windows: [probe.window], writes: probe.writes,
                extraWindowMoves: changed ? 1 : 0
            )
        }
        let returnBefore = await cache.mcuUpperRowSnapshot()
        let back = await bankStep(.bankLeft, from: returnBefore)
        let windows = [probe.window, back.window]
        if back.redrew, back.window == row {
            return BankProbe(verdict: .fullShift, windows: windows, writes: probe.writes + back.writes, extraWindowMoves: 0)
        }
        let returned = back.writes > 0 && back.window != probe.window
        return BankProbe(
            verdict: .unresolved, windows: windows, writes: probe.writes + back.writes,
            extraWindowMoves: returned ? 0 : 1
        )
    }

    /// Walk the bank up to `steps` presses in one direction, one `bankStep` at a time, stopping
    /// at the first press that did not move — and, with `requireFullShift`, at the first press
    /// that moved but may have moved fewer than eight strips and that a probe could not prove
    /// full (`probeAmbiguousRightStep`; a bank-left step is never probed). The caller holds
    /// `withBankExclusion` and settles `currentBank` from the legs (`settleBankBookkeeping`).
    private func walkBank(
        _ button: MCUProtocol.ButtonFunction, steps: Int, requireFullShift: Bool
    ) async -> BankWalkLeg {
        var leg = BankWalkLeg()
        for _ in 0..<steps {
            let stepBefore = await cache.mcuUpperRowSnapshot()
            let reading = await bankStep(button, from: stepBefore)
            leg.pressesSent += 1
            leg.stepWindows.append(reading.window)
            guard reading.moved else { break }
            if requireFullShift, !reading.fullShift {
                guard button == .bankRight else {
                    leg.shortStepMoved = true
                    break
                }
                let probe = await probeAmbiguousRightStep(after: reading.window)
                leg.pressesSent += probe.windows.count
                leg.stepWindows += probe.windows
                if probe.verdict == .fullShift {
                    leg.banksMoved += 1
                    leg.stepsDisambiguated += 1
                    continue
                }
                leg.shortStepMoved = true
                leg.probeUnresolved = probe.verdict == .unresolved
                leg.probeWindowMoves = probe.extraWindowMoves
                break
            }
            leg.banksMoved += 1
        }
        return leg
    }

    /// `currentBank` after a walk: moved by every outward step that moved the window (a short step
    /// counts, as `mixer.bank` counts it) and back by every homeward step that moved, never by a
    /// step that did not. A short step the walk home could not undo leaves the window off a
    /// multiple of eight, which `windowOffsetUnaligned` records.
    private func settleBankBookkeeping(origin: Int, sign: Int, out: BankWalkLeg, back: BankWalkLeg) {
        if out.shortStepMoved, back.banksMoved == 0 { windowOffsetUnaligned = true }
        currentBank = min(
            max(origin + sign * (out.windowMoves - back.banksMoved), Self.bankIndexRange.lowerBound),
            Self.bankIndexRange.upperBound
        )
    }

    /// The fields every reply behind a bank walk carries: how far out it got and whether it got
    /// home. `banks_moved` counts the outward steps verified to move a full eight strips;
    /// `bank_restored` is whether the walk back moved as many steps as the walk out moved the window.
    private func bankWalkExtras(requested: Int, out: BankWalkLeg, back: BankWalkLeg) -> [String: Any] {
        [
            "bank_presses_sent": out.pressesSent + back.pressesSent,
            "banks_moved": out.banksMoved,
            "banks_requested": requested,
            "bank_restored": back.banksMoved == out.windowMoves,
            "bank_step_short_of_eight": out.shortStepMoved,
            "bank_steps_disambiguated": out.stepsDisambiguated,
            "bank_probe_unresolved": out.probeUnresolved,
            "bank_window_unaligned": windowOffsetUnaligned,
            "step_windows": out.stepWindows + back.stepWindows,
            "bank_bookkeeping_after": currentBank,
        ]
    }

    /// Every strip-relative MCU write addresses a strip INDEX, which names a channel only relative
    /// to the bank Logic is showing. So the bank is moved one `bankStep` at a time, the write runs
    /// only when every step toward its bank was witnessed moving a FULL eight strips, and the walk
    /// home is stepped the same way (#1020). Two presses sent back to back moved Logic 12.3 ONE bank
    /// (docs/observations/2026-09-27-*-a-bank-step-answers-from-the-redrawn-upper-row.json), so
    /// `enabled: false` for armed track 16 pressed strip 0 on bank 1 and armed track 8. And Logic
    /// stops the last bank at the last strip: on a 21-strip project bank 2 showed strips 13-20, the
    /// step redrew a different row, and strip 0 armed track 13 where 16 was asked (measured
    /// 2026-09-27). A fixed settle between presses was ruled out (#862): a delay is a guess about
    /// Logic's rate, the per-step quiescent redraw is a reading.
    ///
    /// While `windowOffsetUnaligned` is set and `currentBank` is not 0, nothing is sent and the
    /// write refuses. When the bank is already `currentBank` the write runs as before, on the
    /// bookkeeping alone: nothing is pressed, and nothing in the MCU protocol reads the bank offset
    /// back (#862). Otherwise:
    /// - an upper row never received refuses with nothing sent;
    /// - a bank-right step that may have moved fewer than eight strips is probed
    ///   (`probeAmbiguousRightStep`) and the walk continues only when the probe proves it full;
    /// - a step that did not move, or moved but may have moved fewer than eight strips and was not
    ///   proved full, stops the walk, the strip is NOT pressed, every step that moved the window is walked back, and the
    ///   answer is State C `bank_walk_unverified`, which is not terminal, so the router moves on;
    /// - after the write, a walk-home step that did not move stops the walk home; the write's own
    ///   reply stands and carries `bank_restored: false`.
    private func withBanking(
        targetTrack: Int,
        operation: String,
        stripWrite: @escaping (Int) async -> ChannelResult
    ) async -> ChannelResult {
        if let refusal = Self.bankTargetOutOfRange(targetTrack) { return refusal }
        return await withBankExclusion {
            await bankedStripWrite(targetTrack: targetTrack, operation: operation, stripWrite: stripWrite)
        }
    }

    /// Sanity cap: real Logic projects rarely exceed 256 tracks (32 MCU banks). A
    /// `track.select {index: 99999}` was seen to spend 25 s walking 12499 bank-right presses then
    /// restoring — far past any client timeout. Reject up front rather than burning that time.
    private static func bankTargetOutOfRange(_ targetTrack: Int) -> ChannelResult? {
        guard (0...255).contains(targetTrack) else {
            return .error("MCU bank target track \(targetTrack) out of range (0..255)")
        }
        return nil
    }

    /// `withBanking`'s walk, write and walk home, for a caller that already holds
    /// `withBankExclusion` — `executeStripButtonSet` takes the lock itself so its state read and
    /// no-op decision sit under the same acquisition as its press (#1020). Acquiring nothing, it
    /// cannot wait for itself.
    private func bankedStripWrite(
        targetTrack: Int,
        operation: String,
        stripWrite: (Int) async -> ChannelResult
    ) async -> ChannelResult {
        if let refusal = Self.bankTargetOutOfRange(targetTrack) { return refusal }
        let targetBank = targetTrack / 8
        let strip = targetTrack % 8

        // Decided under the lock: read outside it, `currentBank` can be the bank a suspended
        // `executeBank` walk has already left.
        if bankPositionUntrusted {
            return await bankWalkRefusal(
                operation: operation, track: targetTrack, strip: strip,
                requested: abs(targetBank - currentBank), out: BankWalkLeg(), back: BankWalkLeg(),
                reason: "AX selection recovery could not re-anchor bank zero and restore the prior "
                    + "selection through witnessed MCU walks, so currentBank no longer names the "
                    + "visible window; nothing was sent"
            )
        }
        if windowOffsetUnaligned, currentBank != Self.bankIndexRange.lowerBound {
            return await bankWalkRefusal(
                operation: operation, track: targetTrack, strip: strip,
                requested: abs(targetBank - currentBank), out: BankWalkLeg(), back: BankWalkLeg(),
                reason: "an earlier bank move left the MCU window where Logic stopped the last bank "
                    + "at the last strip, so its offset is not a multiple of eight and no strip index "
                    + "names a known track; nothing was sent. Move the bank left to its end with "
                    + "mixer.bank (the step that redraws unchanged) to clear this"
            )
        }
        if targetBank == currentBank {
            return await stripWrite(strip)
        }

        let origin = currentBank
        let requested = abs(targetBank - origin)
        let sign = targetBank > origin ? 1 : -1
        let outward: MCUProtocol.ButtonFunction = sign > 0 ? .bankRight : .bankLeft
        let homeward: MCUProtocol.ButtonFunction = sign > 0 ? .bankLeft : .bankRight

        guard await cache.mcuUpperRowSnapshot().sequence > 0 else {
            return await bankWalkRefusal(
                operation: operation, track: targetTrack, strip: strip, requested: requested,
                out: BankWalkLeg(), back: BankWalkLeg(),
                reason: "the MCU LCD upper row has never been received on this server, so no bank "
                    + "step could be verified and no bank press was sent"
            )
        }

        let out = await walkBank(outward, steps: requested, requireFullShift: true)
        guard out.banksMoved == requested else {
            let back = await walkBank(homeward, steps: out.windowMoves, requireFullShift: false)
            settleBankBookkeeping(origin: origin, sign: sign, out: out, back: back)
            let stopped = "bank step \(out.banksMoved + 1) of \(requested) toward track \(targetTrack)'s bank "
            let short = stopped + "redrew the MCU LCD upper row, but the new row may be the old one slid by "
                + "fewer than eight strips: Logic stops the last bank at the last strip, so strip "
                + "\(strip) could name an earlier track"
            let reason: String
            if out.probeUnresolved {
                reason = short + "; the probe that settles it (one more Bank Right, then a Bank Left back "
                    + "to the same row) did not read back as either answer"
            } else if out.shortStepMoved {
                reason = short + "; one more Bank Right redrew the same row, so this is Logic's last bank"
            } else {
                reason = stopped + "produced no quiescent redraw of the MCU LCD upper row to a different row, "
                    + "so Logic cannot be shown to be on the bank the strip index would name (two "
                    + "presses sent back to back were measured moving Logic 12.3 one bank)"
            }
            return await bankWalkRefusal(
                operation: operation, track: targetTrack, strip: strip, requested: requested,
                out: out, back: back, reason: reason
            )
        }

        let result = await stripWrite(strip)

        let back = await walkBank(homeward, steps: requested, requireFullShift: false)
        settleBankBookkeeping(origin: origin, sign: sign, out: out, back: back)
        // `addExtras` is the merge the router already uses on success envelopes; it leaves a
        // refusal untouched, so a State C from the write is returned as the write gave it.
        guard case .success(let message) = result else { return result }
        return .success(HonestContract.addExtras(
            bankWalkExtras(requested: requested, out: out, back: back), into: message
        ))
    }

    /// State C `bank_walk_unverified`: the strip was not pressed because the bank could not be
    /// shown to be the one the strip index names. `write_attempted: false` is about the strip
    /// write; the bank presses sent are counted separately in `bank_presses_sent`.
    private func bankWalkRefusal(
        operation: String,
        track: Int,
        strip: Int,
        requested: Int,
        out: BankWalkLeg,
        back: BankWalkLeg,
        reason: String
    ) async -> ChannelResult {
        var extras = bankWalkExtras(requested: requested, out: out, back: back)
        extras["write_attempted"] = false
        extras["operation"] = operation
        extras["channel"] = "MCU"
        extras["track"] = track
        extras["readback_source"] = Self.bankWindowVerifySource
        for (k, v) in await mcuConnectionExtras() { extras[k] = v }
        let home: String
        if out.windowMoves == 0 {
            home = "No bank step moved, so there was nothing to walk back."
        } else if back.banksMoved == out.windowMoves {
            home = "The \(out.windowMoves) bank step(s) that moved were walked back."
        } else {
            home = "Walking back, \(back.banksMoved) of \(out.windowMoves) step(s) moved, so the MCU window "
                + "may not be where it was; bank_bookkeeping_after is the bank the verified steps reached."
        }
        let hint = "\(operation): strip \(strip) was not pressed for track \(track): \(reason). \(home) "
            + "Another channel may still do it."
        return .error(HonestContract.encodeStateC(error: .bankWalkUnverified, hint: hint, extras: extras))
    }
}

/// What the polls after an automation press saw of Logic's modal set (#1077).
///
/// `cleanStreak` counts consecutive complete reads that found no blocker; a blocker or an
/// incomplete read drops it to 0. A blocker is acted on at most once per kind through the same
/// `ModalActionLatch` the track-delete poll uses, so a press that did not close a dialog is not
/// repeated into the operation deadline, and a fresh read that finds a kind already acted on does
/// not act on it again. Every read is absorbed, the observation and then the executor's own read,
/// so a blocker the observation saw is named even when the executor's read then fails. The last
/// blocker seen outlives the reads that follow, clean or unreadable, so a reply after an
/// acknowledged warning still names it.
struct AutomationModalWatch {
    private(set) var cleanStreak = 0
    private var polled = false
    private var lastReadComplete = true
    private var lastKind: ModalReconciliation.BlockingModalKind = .none
    private var latch = AccessibilityChannel.ModalActionLatch()
    /// The last blocker any read saw.
    private var kind: ModalReconciliation.BlockingModalKind = .none
    private var refusal: AccessibilityChannel.AlertAcknowledgeRefusal?
    private var unreadableReason: AccessibilityChannel.ModalReadFailure?
    private var sheetScanFailureDetail: AccessibilityChannel.ModalSheetScanFailureDetail?

    mutating func poll(
        _ reader: @Sendable (_ request: AccessibilityChannel.ModalWatchRequest) async
            -> AccessibilityChannel.ModalReconcileOutcome
    ) async {
        let step = await latch.poll(
            observe: { await reader(.observe) },
            reconcile: { withholding in await reader(.reconcile(withholding: withholding)) }
        )
        absorb(step.observed)
        if let reconciled = step.reconciled { absorb(reconciled) }
    }

    private mutating func absorb(_ outcome: AccessibilityChannel.ModalReconcileOutcome) {
        polled = true
        lastReadComplete = outcome.modalObservationIsComplete
        lastKind = outcome.kind
        cleanStreak = outcome.kind == .none && lastReadComplete ? cleanStreak + 1 : 0
        // The unreadable cause describes the latest read only; a later complete read clears it.
        unreadableReason = outcome.unreadableReason
        sheetScanFailureDetail = outcome.sheetScanFailureDetail
        guard outcome.kind != .none else { return }
        kind = outcome.kind
        if let refusal = outcome.refusal { self.refusal = refusal }
    }

    /// The state of the last read: `open` (it found a blocker), `clear` (complete, no blocker) or
    /// `unreadable` (no blocker found, but the read could not establish the whole set). The shared
    /// reader carries an unreadable reason only beside `.none`, so the first two never overlap.
    /// The reading an action was taken on counts as `open`: only a later read can say it went.
    enum LastRead: String { case clear, open, unreadable }

    var lastRead: LastRead {
        if lastKind != .none { return .open }
        return lastReadComplete ? .clear : .unreadable
    }

    /// `modal_after_press` carries `lastRead`; the reconcile fields name the last blocker seen
    /// and what was done about that kind: the action, its witness and any AX failure come from
    /// the last action issued on it, and `none` when nothing acted on it.
    func apply(to extras: inout [String: Any]) {
        guard polled else { return }
        extras["modal_after_press"] = lastRead.rawValue
        let acted = latch.action(on: kind)
        AccessibilityChannel.mergeReconcileExtras(
            &extras,
            kind: kind,
            action: acted.map(AccessibilityChannel.attemptedReconcileActionLabel) ?? "none",
            newTrackAutoConfirmed: false,
            witnessSummary: acted?.witnessSummary,
            refusal: refusal,
            actionFailure: acted?.actionFailure,
            unreadableReason: unreadableReason,
            sheetScanFailureDetail: sheetScanFailureDetail
        )
    }
}

// MARK: - Surface readback: transport LEDs, time display, MMC seek (#1906 WP1)

extension MCUChannel {
    /// Polls after a toggle press for the LED to show the other state: count and wait, through the
    /// injected sleeper so tests count waits instead of timing them (#804).
    static let ledReadbackPollBudget = 10
    static let ledReadbackPollMilliseconds = 30
    /// After an MMC locate: how long the time display is given to start redrawing, and how long it
    /// must then stay quiet before it is read (Logic redraws the ten digits one CC at a time, so a
    /// read inside a burst can mix two positions).
    static let seekRedrawPolls = 15
    static let seekQuietPolls = 3
    static let seekPollMilliseconds = 10
    /// 24 h at 24 fps and 100 subframes is 207 360 000 locate times: 28 halvings find any of them.
    static let seekProbeBudget = 32

    fileprivate func recordSurfaceReadback(_ event: MIDIFeedback.Event) {
        switch event {
        case .controlChange(let channel, let cc, let value) where channel == 0:
            timeDisplay.apply(cc: cc, value: value)
        case .noteOn(_, let note, let velocity):
            recordLED(note: note, on: velocity > 0)
        case .noteOff(_, let note, _):
            recordLED(note: note, on: false)
        default:
            break
        }
    }

    private func recordLED(note: UInt8, on: Bool) {
        // SMPTE / BEATS LEDs (0x71 / 0x72) say which mode the time display is in.
        switch note {
        case 0x71: if on { timeDisplay.mode = .smpte } else if timeDisplay.mode == .smpte { timeDisplay.mode = nil }
        case 0x72: if on { timeDisplay.mode = .beats } else if timeDisplay.mode == .beats { timeDisplay.mode = nil }
        default: transportLEDs.apply(note: note, on: on)
        }
    }

    fileprivate func resetSurfaceReadback() {
        timeDisplay = MCUTimeDisplay()
        transportLEDs = MCUTransportLEDs()
    }

    // MARK: Cycle / Click with the LED read before and after

    /// `toggle_cycle` / `toggle_metronome`: the LED Logic lit for the button is read before the
    /// press and polled after it. A flip is State A from the surface itself. A cold LED (never drawn
    /// since this connection started) or one that did not flip stays unverified, and the
    /// dispatcher's transport-state read before and after decides, as it did before.
    fileprivate func sendToggle(_ command: MCUProtocol.TransportCommand) async -> ChannelResult {
        let before = transportLEDs.state(for: command)
        let result = await sendTransport(command)
        guard case .success(let message) = result else { return result }
        guard let before else {
            return .success(HonestContract.addExtras(
                ["led_before": NSNull(), "led_state": "cold"], into: message
            ))
        }
        var after = transportLEDs.state(for: command)
        var polls = 0
        while after == before, polls < Self.ledReadbackPollBudget {
            await sleep(.milliseconds(Self.ledReadbackPollMilliseconds))
            polls += 1
            after = transportLEDs.state(for: command)
        }
        var extras: [String: Any] = [
            "function": "transport", "command": "\(command)",
            "mcu_press_sent": true, "mcu_release_sent": true, "write_attempted": true,
            "led_before": before, "led_after": after.map { $0 as Any } ?? NSNull(),
            "previous_enabled": before, "requested_enabled": !before,
        ]
        if let after, after != before {
            extras["observed_enabled"] = after
            extras["verification_source"] = "mcu_led"
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
    }

    // MARK: goto_position through MMC locate, read back from the MCU time display

    private func seekRefusal(
        _ error: HonestContract.FailureError, _ hint: String, writeAttempted: Bool, extras: [String: Any] = [:]
    ) -> ChannelResult {
        var all: [String: Any] = [
            "operation": "transport.goto_position", "channel": "MCU", "write_attempted": writeAttempted,
            "verify_source": "mcu_time_display",
        ]
        all.merge(extras) { _, new in new }
        return .error(HonestContract.encodeStateC(
            error: error, hint: "transport.goto_position via MMC locate: " + hint, extras: all
        ))
    }

    /// Waits for Logic to redraw the time display after a locate and then for the redraw to end.
    /// A locate that lands on the position already shown draws nothing, which reads as unchanged.
    private func settledTimeDisplay(after writes: UInt64) async -> MCUTimeDisplay {
        var polls = 0
        while timeDisplay.writes == writes, polls < Self.seekRedrawPolls {
            await sleep(.milliseconds(Self.seekPollMilliseconds))
            polls += 1
        }
        var quiet = 0
        var seen = timeDisplay.writes
        while quiet < Self.seekQuietPolls {
            await sleep(.milliseconds(Self.seekPollMilliseconds))
            if timeDisplay.writes == seen { quiet += 1 } else { seen = timeDisplay.writes; quiet = 0 }
        }
        return timeDisplay
    }

    /// Sends one locate and returns the settled display, or nil when CoreMIDI refused the send.
    private func mmcLocate(_ bytes: [UInt8], send: @Sendable ([UInt8]) async -> Bool) async -> MCUTimeDisplay? {
        let writes = timeDisplay.writes
        guard await send(bytes) else { return nil }
        return await settledTimeDisplay(after: writes)
    }

    fileprivate func executeGotoPosition(_ params: [String: String]) async -> ChannelResult {
        guard let raw = params["position"], let target = MCUGotoTarget(raw) else {
            return seekRefusal(.surfaceNotApplicable, "the position is not a form the MCU time display shows; nothing was sent", writeAttempted: false)
        }
        guard let mmcSend else {
            return seekRefusal(.surfaceNotApplicable, "no MMC output is wired to this channel; nothing was sent", writeAttempted: false)
        }
        if let ignoredAt = mmcIgnoredAt, Date().timeIntervalSince(ignoredAt) < Self.mmcIgnoredRetrySeconds {
            return seekRefusal(.surfaceNotApplicable, "Logic did not follow an MMC locate in the last \(Int(Self.mmcIgnoredRetrySeconds)) s (Listen to MMC input may be off); nothing was sent", writeAttempted: false)
        }
        if transportLEDs.play == true {
            return seekRefusal(.surfaceNotApplicable, "the MCU Play LED is lit; a moving playhead cannot be read back exactly; nothing was sent", writeAttempted: false)
        }
        let wantMode: MCUTimeDisplay.Mode
        switch target { case .musical: wantMode = .beats; case .smpte: wantMode = .smpte }
        func reading(_ display: MCUTimeDisplay) -> [Int]? {
            switch target {
            case .musical: return display.musicalPosition
            case .smpte: return display.smptePosition
            }
        }
        let targetValue: [Int]
        switch target { case .musical(let v), .smpte(let v): targetValue = v }
        guard timeDisplay.mode == wantMode, let before = reading(timeDisplay) else {
            return seekRefusal(.surfaceNotApplicable, "the MCU time display is cold, not in \(wantMode.rawValue) mode, or not fully drawn since this connection started; nothing was sent", writeAttempted: false, extras: [
                "display_mode": timeDisplay.mode?.rawValue ?? NSNull(),
            ])
        }
        // A playhead that redraws while nothing is sent is moving: no exact read is possible.
        let stillWrites = timeDisplay.writes
        await sleep(.milliseconds(Self.seekPollMilliseconds * Self.seekQuietPolls * 2))
        guard timeDisplay.writes == stillWrites else {
            return seekRefusal(.surfaceNotApplicable, "the MCU time display kept changing with nothing sent (playing or scrubbing); nothing was sent", writeAttempted: false)
        }
        var extras: [String: Any] = [
            "operation": "transport.goto_position", "requested": raw,
            "observed_before": before, "verify_source": "mcu_time_display",
        ]
        if before == targetValue {
            extras["observed"] = before
            extras["write_attempted"] = false
            extras["unchanged"] = true
            return .success(HonestContract.encodeStateA(extras: extras))
        }

        var sent = 0

        var landed: [Int]?
        var anyMove = false
        var last = before
        switch target {
        case .smpte(let v):
            guard let display = await mmcLocate(MMCCommands.locate(
                hours: UInt8(v[0]), minutes: UInt8(v[1]), seconds: UInt8(v[2]), frames: UInt8(v[3])
            ), send: mmcSend) else {
                return seekRefusal(.portUnavailable, "CoreMIDI refused the MMC locate; nothing was sent", writeAttempted: false)
            }
            sent += 1
            let read = reading(display)
            if let read { anyMove = read != before; last = read; if read == targetValue { landed = read } }
        case .musical:
            // Bisection on locate time: the displayed position never decreases as the time grows
            // (before the project start it clamps, past the end it clamps), so the halving that
            // finds an exact match is the position; none found means none reachable by MMC.
            var lo = 0
            var hi = MMCLocateTime.max.index
            while lo <= hi, sent < Self.seekProbeBudget {
                let mid = MMCLocateTime(index: lo + (hi - lo) / 2)
                guard let display = await mmcLocate(mid.sysEx, send: mmcSend) else {
                    return seekRefusal(.portUnavailable, "CoreMIDI refused an MMC locate after \(sent) were sent", writeAttempted: sent > 0)
                }
                sent += 1
                guard let position = reading(display) else { break }
                if position != last { anyMove = true }
                last = position
                if !anyMove, sent >= 2 { break }
                if position == targetValue { landed = position; break }
                if position.lexicographicallyPrecedes(targetValue) { lo = mid.index + 1 } else { hi = mid.index - 1 }
            }
        }
        extras["mmc_locates_sent"] = sent
        extras["write_attempted"] = sent > 0
        guard anyMove || landed != nil else {
            mmcIgnoredAt = Date()
            return seekRefusal(.readbackMismatch, "the MCU time display did not change after \(sent) MMC locate(s): Logic is not following MMC locate (Listen to MMC input may be off)", writeAttempted: sent > 0, extras: extras)
        }
        guard let landed else {
            extras["observed"] = last
            return seekRefusal(.readbackMismatch, "no MMC locate time showed exactly \(raw) on the MCU time display", writeAttempted: true, extras: extras)
        }
        // Read once more after a quiet gap: a late redraw would mean the landing was not the end.
        let confirm = await settledTimeDisplay(after: timeDisplay.writes)
        guard reading(confirm) == landed else {
            extras["observed"] = reading(confirm) ?? NSNull()
            return seekRefusal(.readbackMismatch, "the MCU time display moved off \(raw) after landing", writeAttempted: true, extras: extras)
        }
        extras["observed"] = landed
        return .success(HonestContract.encodeStateA(extras: extras))
    }
}
