import Foundation
import ApplicationServices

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

    struct AXReadback: Sendable {
        let readAutomationMode: @Sendable (Int) async -> AutomationMode?
        let readSelectedTrack: @Sendable () async -> Int?
        /// Exact AX selection used only to restore the selection that a strip-identity probe
        /// temporarily changes. When this closure is present, strip-button writes select the
        /// candidate MCU strip and require `readSelectedTrack` to name the caller's exact track
        /// before sending the toggle. That makes an externally re-banked surface fail closed
        /// instead of trusting stale `currentBank` bookkeeping (#862).
        let selectTrack: (@Sendable (Int) async -> ChannelResult)?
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
        /// track, and nothing is sent. The complete name census is required separately.
        let readTrackName: (@Sendable (Int) async -> String?)?
        let mixerReading: @Sendable (Int, Bool, Date) async -> Double?
        init(
            readAutomationMode: @escaping @Sendable (Int) async -> AutomationMode? = { _ in nil },
            readSelectedTrack: @escaping @Sendable () async -> Int? = { nil },
            selectTrack: (@Sendable (Int) async -> ChannelResult)? = nil,
            readMuted: @escaping @Sendable (Int) async -> Bool? = { _ in nil },
            readSoloed: @escaping @Sendable (Int) async -> Bool? = { _ in nil },
            readArmed: @escaping @Sendable (Int) async -> Bool? = { _ in nil },
            reconcileModal: (@Sendable (_ request: AccessibilityChannel.ModalWatchRequest) async -> AccessibilityChannel.ModalReconcileOutcome)? = nil,
            mixerReading: @escaping @Sendable (Int, Bool, Date) async -> Double? = { _, _, _ in nil },
            readTrackName: (@Sendable (Int) async -> String?)? = nil
        ) {
            self.mixerReading = mixerReading
            self.readTrackName = readTrackName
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
    private static let selectionUnreadReason = "AX could not establish the previous track selection for restoration."
    private let selectBinding: (@Sendable (Int) async -> SelectBinding?)?
    private let stripNames: @Sendable () -> [Int: String]?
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
    private var motors: [Int: (raw: Int, at: ContinuousClock.Instant)] = [:]
    private var rings: [Int: MCUProtocol.VPotLEDState] = [:]
    private var selectedStrips = Set<Int>()
    private var selectLights = Array(repeating: UInt64(0), count: 8)
    private var zoomLit = false
    // The two assignment digits, left first, as Logic sent them (CC 75 and 74).
    private var assignment: [String?] = [nil, nil]
    private var assignmentWrites: UInt64 = 0
    private var assignmentDigits: String? {
        guard let left = assignment[0], let right = assignment[1] else { return nil }
        return left + right
    }
    private var panAssigned = false
    private var flipped: Bool?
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
    private(set) var bankPositionUntrusted = false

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
        stripNames: @escaping @Sendable () -> [Int: String]? = { nil },
        selectBinding: (@Sendable (Int) async -> SelectBinding?)? = nil,
        pluginTarget: @escaping @Sendable (Int, String, Int) -> PluginTarget? = PluginTarget.live,
        // Scrolls Logic's Mixer, so only the server passes the live one.
        drawMixer: @escaping @Sendable (String) async -> AccessibilityChannel.MixerDraw? = { _ in nil },
        mixerOrigin: @escaping @Sendable () -> [Double]? = { nil },
        mmcSend: (@Sendable ([UInt8]) async -> Bool)? = nil,
        sleep: @escaping @Sendable (Duration) async -> Void = { duration in
            try? await Task.sleep(for: duration)
        }
    ) {
        self.selectBinding = selectBinding
        self.stripNames = stripNames
        self.pluginTarget = pluginTarget
        self.drawMixer = drawMixer
        self.mixerOrigin = mixerOrigin
        self.mmcSend = mmcSend
        self.transport = transport
        self.cache = cache
        self.axReadback = axReadback
        self.sleep = sleep
        self.feedbackParser = MCUFeedbackParser(cache: cache)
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
                await self?.receiveFeedback(event, from: ingress)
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
        initialDisplayDeadline = .now.advanced(by: .milliseconds(Self.firstFeedbackTimeoutMs))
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
        case "mixer.set_volume", "mixer.set_pan":
            return await withBankExclusion { await self.moveMixer(operation, params) }
        case "plugin.set_param_verified":
            return await pluginWrite(params)
        case "mixer.bank":
            return await executeBank(params)
        case "mixer.set_send":
            return .error("MCU send targeting is not deterministic enough for the production MCP contract")
        case "transport.play":
            return await sendTransport(.play)
        // Apple's control surface guide: SHIFT + PLAY is Pause.
        case "transport.pause":
            return await sendTransport(.play, shifted: true)
        case "transport.resume":
            return await sendTransport(.play)
        case "transport.stop":
            return await sendTransport(.stop)
        case "transport.record":
            return await sendTransport(.record)
        case "transport.toggle_cycle":
            return await sendToggle(.cycle, stateKnown: params["state_known"] == "true")
        case "transport.toggle_metronome":
            return await sendToggle(.click, stateKnown: params["state_known"] == "true")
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
            return .notSent("Unknown MCU operation: \(operation)")
        }
    }

    private var initialDisplayDeadline: ContinuousClock.Instant?

    /// A fader or handshake can precede the first LCD row. Give the
    /// original query time to populate both the strip and bank readers.
    /// No second query or strip press. Existing target checks still decide.
    func awaitInitialDisplay(for operation: String) async -> Bool {
        guard operation.hasPrefix("track.") || operation == "mixer.bank"
            || operation == "mixer.set_volume" || operation == "mixer.set_pan"
            || operation == "plugin.set_param_verified",
              let end = initialDisplayDeadline else { return false }
        var waited = false
        while ContinuousClock.now < end, feedbackIngress != nil, ChannelRouter.mcuUsePermitted {
            if stripLCD.text(0..<56) != nil, await cache.mcuUpperRowSnapshot().sequence > 0 { break }
            waited = true
            try? await Task.sleep(for: .milliseconds(Self.bankWindowPollMilliseconds))
        }
        return waited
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

    #if FAULT_TEST_SEAM
    // The disposable live probe decodes Logic's input independently of our LCD cache and receipts.
    private let captureLCD = ProcessInfo.processInfo.environment["LOGIC_MCP_PROBE_862_LCD"] == "1"
    #endif

    private func receiveFeedback(_ event: MIDIFeedback.Event, from source: MCUFeedbackIngress? = nil) async {
        if let source, source !== feedbackIngress { return }
        #if FAULT_TEST_SEAM
        if captureLCD, case .controlChange(_, let cc, let value) = event, (0x4A...0x4B).contains(cc) {
            FileHandle.standardError.write(Data("DISPLAY862 \(cc) \(value)\n".utf8))
        }
        #endif
        if case .sysEx(let bytes) = event {
            #if FAULT_TEST_SEAM
            if captureLCD, bytes.starts(with: MCUProtocol.sysExHeader + [0x12]) {
                FileHandle.standardError.write(Data(("LCD862 " + Data(bytes).base64EncodedString() + "\n").utf8))
            }
            #endif
            stripLCD.apply(bytes)
            redraw?.apply(bytes)
        }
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
        #if FAULT_TEST_SEAM
        if captureLCD, bytes.count == 3, bytes[0] == 0xB0, (0x10...0x17).contains(bytes[1]) {
            FileHandle.standardError.write(Data("TURN862\n".utf8))
        }
        #endif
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

    /// The only way a momentary MCU button press is sent: Note On velocity 127, then velocity 0.
    /// A press with no release is a HELD button to Logic — measured 2026-09-26 (#862): after a
    /// bank-left walk and one bank-right, Logic auto-repeated both held bank buttons and redrew the
    /// LCD upper row between two windows every ~30 ms (443 SysEx frames in 3 s) from one TX triple
    /// per press; sending the release gave one redraw per press.
    /// One admission covers the press AND its release: a press without its release is a held
    /// button (#862), so once the press is admitted the release always follows.
    @discardableResult
    private func pressButton(_ function: MCUProtocol.ButtonFunction, strip: Int = 0,
                             automationChange: Bool = false) async -> Bool {
        if function.isStripRelative, !ChannelRouter.mcuUsePermitted || feedbackIngressSnapshot().overflowed {
            return false
        }
        guard OperationTraceContext.admitPhysicalEffect() else { return false }
        if automationChange, !OperationTraceContext.admitAutomation("automation_change") { return false }
        if function == .bankLeft || function == .bankRight { stripLCD = PluginRedraw() }
        if function == .select {
            if let probe = ControlSelection.probe { probe.mark() }
            else if let runtime = ControlSelection.selectRuntime { ControlSelection.regions?.capture(runtime) }
        }
        #if FAULT_TEST_SEAM
        if captureLCD, function == .bankRight || function == .assignPan || function == .assignEQ || function == .cursorLeft || function == .cursorRight || function == .select {
            FileHandle.standardError.write(Data("TX862 \(function.rawValue)\n".utf8))
        }
        #endif
        await transport.send(MCUProtocol.encodeButton(function, strip: strip, on: true))
        await transport.send(MCUProtocol.encodeButton(function, strip: strip, on: false))
        return true
    }

    private func sendTransport(_ command: MCUProtocol.TransportCommand, shifted: Bool = false) async -> ChannelResult {
        // #1692: the press and release outcomes are carried through. A refused press sent nothing;
        // a refused release after a sent press may leave the button's action (a wind) running.
        let button = MCUProtocol.transportButton(command)
        // SHIFT goes down and up in the same packets as the button, so it cannot stay held on its own.
        let press = (shifted ? MCUProtocol.encodeButton(.shift, on: true) : []) + MCUProtocol.encodeButton(button, on: true)
        let release = MCUProtocol.encodeButton(button, on: false) + (shifted ? MCUProtocol.encodeButton(.shift, on: false) : [])
        let pressSent = await transport.sendReportingStatus(press)
        // A refused press sent nothing to release.
        let releaseSent = pressSent ? await transport.sendReportingStatus(release) : false
        let extras: [String: Any] = ["function": "transport", "command": "\(command)",
                                     "mcu_press_sent": pressSent, "mcu_release_sent": releaseSent]
        // A refused press sent nothing. A refused release after a sent press may already have acted.
        guard pressSent else {
            return .notSent(HonestContract.encodeStateC(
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

    struct Membership: Equatable, Sendable {
        let headers: [Int]
        let strips: [Int]
        var single: Int? { headers.count == 1 ? headers.first : nil }
    }

    struct SelectBinding: Sendable {
        let position: Int
        let names: [Int: String]
        let before: Membership
        let read: @Sendable () -> Membership?
        let restore: @Sendable (Membership) -> Void

        var proven = true
        var proofEffects = SessionPopulationObservation.UIEffects()
        var modifiersReleased: @Sendable () -> Bool = { true }

        static func address(_ track: Int, headers: [String], strips: [String], before: Membership) -> Int? {
            guard let selected = before.headers.first, let child = before.strips.first,
                  let pairs = AccessibilityChannel.HeldSelectionAssociation.reportMatches(
                    headers: headers, strips: strips, mode: "tracks", selected: selected, child: child),
                  before.headers.count == before.strips.count,
                  before.headers.compactMap({ pairs[$0] }).sorted() == before.strips,
                  let position = pairs[track], pairs.values.filter({ $0 == position }).count == 1 else { return nil }
            return position
        }

        // Keep the physical rail and the document across the bank walk. Logic can
        // rebuild Mixer children on Select, so renew only in the same complete order.
        private struct Held: @unchecked Sendable {
            let runtime: AXLogicProElements.Runtime
            let rail: AccessibilityChannel.ToggleSelection
            let mixer: ControlSelection.Mixer
            let labels: [String]
            let headers: [String]

            static func names(_ mixer: ControlSelection.Mixer, runtime: AXLogicProElements.Runtime) -> [String]? {
                var result = [String]()
                for (i, strip) in mixer.strips.enumerated() {
                    if let name = AXPluginInstanceIdentity.stripName(strip, runtime: runtime.ax), !name.isEmpty {
                        result.append(name)
                    } else if i != mixer.strips.count - 1 || !AXLogicProElements.isMasterStrip(strip, runtime: runtime.ax) {
                        return nil
                    }
                }
                return result
            }

            func current() -> (Membership, ControlSelection.Mixer)? {
                guard let now = ControlSelection.Mixer.read(runtime),
                      CFEqual(mixer.window, now.window), CFEqual(mixer.owner, now.owner),
                      now.document == mixer.document, now.strips.count == mixer.strips.count,
                      let names = Self.names(now, runtime: runtime) else { return nil }
                let tracks = rail.headers.compactMap { try? AXValueExtractors.extractTrackNameResult(from: $0, runtime: runtime.ax).get() }
                guard tracks.elementsEqual(headers, by: { $0.utf8.elementsEqual($1.utf8) }),
                      names.elementsEqual(labels, by: { $0.utf8.elementsEqual($1.utf8) }),
                      labels.indices.allSatisfy({ i in
                          CFEqual(now.strips[i], mixer.strips[i]) || labels.firstIndex(of: labels[i]) == labels.lastIndex(of: labels[i])
                      }),
                      let flags = rail.current(runtime: runtime),
                      case .success(.elements(let children)) = AXHelpers.getAXUIElementArrayRead(
                        now.owner, kAXSelectedChildrenAttribute as String, runtime: runtime.ax),
                      children.count == now.selected.count,
                      now.selected.allSatisfy({ i in children.contains(where: { CFEqual($0, now.strips[i]) }) })
                else { return nil }
                return (Membership(headers: flags.indices.filter { flags[$0] }, strips: now.selected), now)
            }
        }

        static func live(_ track: Int) async -> SelectBinding? {
            let runtime = ControlSelection.selectRuntime ?? AXLogicProElements.Runtime.production
            guard let rail = AccessibilityChannel.ToggleSelection(runtime: runtime),
                  let mixer = ControlSelection.Mixer.read(runtime), let document = mixer.document else { return nil }
            let headers = rail.headers.compactMap { try? AXValueExtractors.extractTrackNameResult(from: $0, runtime: runtime.ax).get() }
            guard let labels = Held.names(mixer, runtime: runtime) else { return nil }
            let before = Membership(headers: rail.selected.indices.filter { rail.selected[$0] }, strips: mixer.selected)
            guard headers.count == rail.headers.count, !document.isEmpty,
                  let position = address(track, headers: headers, strips: labels, before: before) else { return nil }
            let held = Held(runtime: runtime, rail: rail, mixer: mixer, labels: labels, headers: headers)
            let proven: Bool
            var proofEffects = SessionPopulationObservation.UIEffects()
            if AXLogicProElements.mixerTrackLayoutRefusal(mixer: mixer.owner, census: mixer.strips, runtime: runtime) != nil,
               before.headers != [track] {
                let pair = AccessibilityChannel.HeldSelectionAssociation.Pair(
                    track: .init(window: mixer.window, header: rail.headers[track], document: document,
                                 runtime: runtime, observedHeaders: rail.headers),
                    strip: .init(window: mixer.window, mixer: mixer.owner, strip: mixer.strips[position], document: document))
                let proof = await AccessibilityChannel.proveMixerTarget(pair, runtime: runtime)
                proofEffects = proof.effects
                proven = proof.pair != nil && proof.pair?.source != "held_shared_channel"
                if !proven && !proof.effects.navigationPerformed { return nil }
            } else {
                proven = true
            }
            return SelectBinding(position: position, names: Dictionary(uniqueKeysWithValues: labels.enumerated().map { ($0, $1) }),
                                 before: before, read: { held.current()?.0 }, restore: { expected in
                guard let (now, live) = held.current(), now == expected, runtime.modifiersDown().isEmpty else { return }
                _ = AXHelpers.setAttribute(live.owner, kAXSelectedChildrenAttribute,
                    before.strips.map { live.strips[$0] } as CFArray, runtime: runtime.ax)
            }, proven: proven, proofEffects: proofEffects, modifiersReleased: { runtime.modifiersDown().isEmpty })
        }
    }

    // A Select used as a witness for a control has the same addressing and
    // compensation obligations as the public Select. Already under the bank lock.
    private func selectBound(_ binding: SelectBinding, track: Int, operation: String,
                             then write: (Int) async -> ChannelResult) async -> ChannelResult {
        let wanted = Membership(headers: [track], strips: [binding.position])
        let before = binding.before
        func success(_ sent: Bool) -> ChannelResult {
            .success(HonestContract.encodeStateA(extras: ["function": "select", "enabled": true,
                "track": track, "observed": track, "write_attempted": sent, "strip_index": binding.position,
                "write_source": "mcu", "verification_source": "ax_selected_track"]))
        }
        guard binding.read() == before else {
            return await selectionChanged(binding, track: track, operation: operation, pressed: false)
        }
        guard binding.proven else { return Self.unpaired(track, operation) }
        let selecting = operation == "track.select"
        if before == wanted {
            if selecting { return success(false) }
            // No transition can witness the strip for a following control.
            return Self.unpaired(track, operation)
        }
        var landing: Membership?
        var pressed = false
        var controlStarted = false
        var witnessed = false
        let origin = stripLCD.text(0..<56)
        let originBank = currentBank
        let result = await bankedStripWrite(targetTrack: binding.position, operation: operation,
                                           physicalNames: binding.names) { button in
            let window = self.stripLCD.text(0..<56)
            guard binding.read() == before else {
                return await self.selectionChanged(binding, track: track, operation: operation, pressed: false)
            }
            let light = self.selectLights[button]
            guard window != nil, self.stripLCD.text(0..<56) == window,
                  await self.pressButton(.select, strip: button) else {
                return Self.admissionRefusal(operation: operation, track: track)
            }
            pressed = true
            for _ in 0..<Self.stripButtonReadbackPollBudget {
                await self.sleep(.milliseconds(Self.stripButtonReadbackPollMilliseconds))
                landing = binding.read()
                if let landing, landing != before {
                    // AX alone cannot distinguish an ignored button followed by a user click.
                    witnessed = landing == wanted || (self.selectLights[button] != light
                        && self.selectedStrips.contains(button) && !self.feedbackIngressSnapshot().overflowed)
                    break
                }
            }
            if !selecting, landing == wanted, binding.read() == wanted, self.stripLCD.text(0..<56) == window {
                controlStarted = true
                return await write(button)
            }
            return success(true)
        }
        guard pressed else { return result }
        var now = binding.read()
        if selecting, landing == wanted, now == wanted { return result }
        if landing != wanted || selecting { bankPositionUntrusted = true }
        if witnessed, let landing, landing != before, now == landing, binding.modifiersReleased() {
            binding.restore(landing)
            await sleep(.milliseconds(Self.stripButtonReadbackPollMilliseconds))
            for _ in 0..<Self.stripButtonReadbackPollBudget {
                now = binding.read()
                if now == before || (now != nil && now != landing) { break }
                await sleep(.milliseconds(Self.stripButtonReadbackPollMilliseconds))
            }
        }
        if now == before {
            // Selecting the old child can itself scroll the surface after the walk home.
            let bankConfirmed = origin.map { row in
                currentBank == originBank && stripLCD.text(0..<56) == row &&
                    Self.windowMatches(row, start: originBank * 8, names: binding.names)
            } ?? false
            if !bankConfirmed { bankPositionUntrusted = true }
            if controlStarted {
                guard var body = decodedJSONObject(result.message) else { return result }
                body["selection_probe_attempted"] = true
                body["selection_restored"] = true
                body["selection_before_tracks"] = before.headers
                body["selection_probe_observed"] = track
                if !bankConfirmed {
                    body["bank_restored"] = false
                    body.removeValue(forKey: "bank_bookkeeping_after")
                }
                return result.with(message: HonestContract.jsonString(body))
            }
            let refusal = await stripBindingRefusal(operation: operation, track: track, strip: binding.position % 8,
                selectionProbeAttempted: true, observedSelectedTrack: landing?.single, selectionBefore: before.single,
                selectionRestored: true, pressedOperation: selecting, reason: "Select did not establish the requested track")
            guard var body = decodedJSONObject(refusal.message) else { return refusal }
            body["selection_before_tracks"] = before.headers
            if !bankConfirmed { body["bank_restored"] = false }
            return refusal.with(message: HonestContract.jsonString(body))
        }
        return await selectionChanged(binding, track: track, operation: operation, pressed: true)
    }

    private func bankedControlWrite(track: Int, operation: String,
                                    write: (Int, Bool) async -> ChannelResult) async -> ChannelResult {
        guard let resolve = selectBinding else {
            return await bankedStripWrite(targetTrack: track, operation: operation) { await write($0, false) }
        }
        guard let binding = await resolve(track) else { return Self.unpaired(track, operation) }
        let result = await selectBound(binding, track: track, operation: operation) { button in
            await write(button, true)
        }
        return AccessibilityChannel.reportingMixerFocus(binding.proofEffects, in: result)
    }

    private static func unpaired(_ track: Int, _ operation: String) -> ChannelResult {
        .notSent(HonestContract.encodeStateC(error: .trackStateUnreadable,
            hint: "No independently associated Mixer strip for this header.",
            extras: ["operation": operation, "track": track, "write_attempted": false]))
    }

    private func selectionChanged(_ binding: SelectBinding, track: Int, operation: String, pressed: Bool) async -> ChannelResult {
        let before = binding.before
        let now = binding.read()
        var selected = now?.single
        if now == nil { selected = await axReadback?.readSelectedTrack() }
        return .success(HonestContract.encodeStateB(reason: .selectionChanged, extras: [
            "operation": operation, "channel": "MCU", "track": track, "selection_before_tracks": before.headers,
            "selection_before": before.single as Any? ?? NSNull(), "selection_restored": false,
            "observed_selected_track": selected as Any? ?? NSNull(),
            "observed_selected_tracks": now?.headers as Any? ?? NSNull(),
            "selection_probe_attempted": pressed, "write_attempted": pressed, "safe_to_retry": false]))
    }

    /// `track.select` through the MCU Select button (#1906 phase 1: tried before the AX click).
    /// The press is confirmed only by the AX selected-track reading naming `track` afterwards.
    /// Only skip the press when both views are visibly on this one track.
    /// After Undo even the same-track Select collapses a hidden Mixer group.
    private func executeSelect(track: Int, operation: String) async -> ChannelResult {
        // The press closure builds its own copy: Swift 6.1 refuses one dictionary shared with the code after it.
        func receipt() -> [String: Any] {
            [
                "function": "\(MCUProtocol.ButtonFunction.select)",
                "track": track,
                "enabled": true,
                "write_source": "mcu",
                "verification_source": "ax_selected_track",
            ]
        }
        if let refusal = Self.bankTargetOutOfRange(track) { return refusal }
        return await withBankExclusion {
            if let resolve = self.selectBinding {
                guard let binding = await resolve(track) else {
                    return Self.unpaired(track, operation)
                }
                let result = await self.selectBound(binding, track: track, operation: operation) { _ in
                    Self.unpaired(track, operation)
                }
                return AccessibilityChannel.reportingMixerFocus(binding.proofEffects, in: result)
            }
            var extras = receipt()
            guard let readback = self.axReadback else {
                return .notSent(HonestContract.encodeStateC(error: .trackStateUnreadable,
                    hint: "MCU Select has no track selection reader.",
                    extras: ["operation": operation, "channel": "MCU", "write_attempted": false]))
            }
            let before = await readback.readSelectedTrack()
            if before == track, let runtime = ControlSelection.selectRuntime,
               ControlSelection.mixerTargets(track, runtime: runtime) {
                extras["observed"] = track
                extras["write_attempted"] = false
                return .success(HonestContract.encodeStateA(extras: extras))
            }
            // A Select press that lands on another track proves the bank is stale (#1906 review
            // 1): restore the selection, mark the bank untrusted and answer with what was selected.
            // A nil ordinal can also mean several selected rows. Only use
            // those when the complete rail can be retained and compared.
            let runtime = ControlSelection.selectRuntime
            let group = before == nil ? runtime.flatMap { AccessibilityChannel.ToggleSelection(runtime: $0) } : nil
            let original = before.map { [$0] } ?? group.map { rail in rail.selected.indices.filter { rail.selected[$0] } } ?? []
            // Prior membership concerns compensation, not the destination of Select.
            let priorUnread = before == nil && group == nil
            if priorUnread { extras["selection_before_unread"] = Self.selectionUnreadReason }
            let via = before != nil || original.count > 1
                ? ControlSelection.focusDetour(original: original, target: track) : nil
            func stillOriginal(_ observed: Int?) -> Bool {
                if let before { return observed == before }
                guard let group, let runtime, observed == nil else { return false }
                return group.current(runtime: runtime) == group.selected
            }
            var detour: Int?
            var mismatch: (strip: Int, observed: Int?)?
            let result = await self.bankedStripWrite(targetTrack: track, operation: operation) { strip in
                // Confirm the identified strip against the live selection after the press.
                guard await self.pressButton(.select, strip: strip) else {
                    return Self.admissionRefusal(operation: operation, track: track)
                }
                var extras = receipt()
                if priorUnread { extras["selection_before_unread"] = Self.selectionUnreadReason }
                extras["write_attempted"] = true
                var unchanged = via != nil
                for attempt in 0..<Self.stripButtonReadbackPollBudget {
                    let observed = await readback.readSelectedTrack()
                    if observed == track {
                        extras["observed"] = track
                        return .success(HonestContract.encodeStateA(extras: extras))
                    }
                    if unchanged && !stillOriginal(observed) { unchanged = false }
                    // Reserve the last two ticks of the existing settle for
                    // the two Select presses. Never extend the poll budget.
                    if unchanged, attempt == Self.stripButtonReadbackPollBudget - 3 {
                        detour = via
                        break
                    }
                    if attempt + 1 < Self.stripButtonReadbackPollBudget {
                        await self.sleep(.milliseconds(Self.stripButtonReadbackPollMilliseconds))
                    }
                }
                mismatch = (strip, await readback.readSelectedTrack())
                // The final receipt follows the walk home.
                return .success(HonestContract.encodeStateA(extras: extras))
            }
            guard let mismatch else { return result }
            extras["write_attempted"] = true
            var observedAfterWalk = mismatch.observed
            if detour != nil, stillOriginal(mismatch.observed) {
                observedAfterWalk = await readback.readSelectedTrack()
            }
            if observedAfterWalk == track {
                extras["observed"] = track
                return .success(HonestContract.addExtras(extras, into: result.message))
            }
            if let detour, stillOriginal(mismatch.observed), stillOriginal(observedAfterWalk),
               runtime.map({ AXLogicProElements.findTrackHeader(at: track, runtime: $0) != nil }) ?? true {
                // Walk each row from the known bank, including across 7/8.
                // Do not re-enter executeSelect or permit another AX attempt.
                extras["focus_was_on_target"] = true
                for row in [detour, track] {
                    let press = await self.bankedStripWrite(targetTrack: row, operation: operation) { button in
                        guard await self.pressButton(.select, strip: button) else {
                            return Self.admissionRefusal(operation: operation, track: row)
                        }
                        return .success(HonestContract.encodeStateA())
                    }
                    if press.isSuccess { await self.sleep(.milliseconds(Self.stripButtonReadbackPollMilliseconds)) }
                    let observed = await readback.readSelectedTrack()
                    extras["observed"] = observed.map { $0 as Any } ?? NSNull()
                    guard press.isSuccess, observed == row else {
                        // The return press can land back on the old row even with
                        // an offset bank. A restored selection does not verify the bank.
                        if press.isSuccess || (observed != nil && observed != before && observed != detour) {
                            self.bankPositionUntrusted = true
                        }
                        if let before {
                            extras["selection_before"] = before
                            extras["selection_restored"] = await self.restoreStripProbeSelection(
                                originalTrack: before, operation: operation, bankWasBound: false)
                        } else if let group, let runtime, let observed {
                            extras["selection_restored"] = group.restore(
                                afterSelecting: observed, runtime: runtime, processRuntime: .production)
                        }
                        extras["safe_to_retry"] = false
                        return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
                    }
                }
                return .success(HonestContract.addExtras(extras, into: result.message))
            }
            self.bankPositionUntrusted = true
            var restored = false
            if let before {
                restored = await self.restoreStripProbeSelection(
                    originalTrack: before, operation: operation, bankWasBound: false)
            } else if let group, let runtime, let observedAfterWalk {
                restored = group.restore(afterSelecting: observedAfterWalk, runtime: runtime, processRuntime: .production)
            }
            return await self.stripBindingRefusal(
                operation: operation, track: track, strip: mismatch.strip,
                selectionProbeAttempted: true, observedSelectedTrack: observedAfterWalk,
                selectionBefore: before, selectionRestored: restored, pressedOperation: true, priorUnread: priorUnread,
                reason: "the MCU Select press on strip \(mismatch.strip) selected track "
                    + "\(observedAfterWalk.map { String($0) } ?? "unreadable") rather than \(track); the bank "
                    + "position is stale"
            )
        }
    }

    /// Runs `write` on the MCU strip for `track` only after the #1020 Select probe proved that strip
    /// is `track`, all under one bank lock. Unproven: nothing is written, the selection is
    /// restored, the bank is marked untrusted on a wrong-track probe, and the refusal is
    /// `notSent`, so the router walks on (#1906 review 1).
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
            if mismatch != nil { self.bankPositionUntrusted = true }
            let restored = await self.restoreStripProbeSelection(
                originalTrack: original, operation: operation,
                bankWasBound: mismatch == nil && lcdMismatch == nil && (result.isSuccess || probeObserved != nil)
            )
            if let lcdMismatch {
                return await self.stripBindingRefusal(
                    operation: operation, track: track, strip: lcdMismatch.strip,
                    selectionProbeAttempted: false, observedSelectedTrack: original,
                    selectionBefore: original, selectionRestored: restored,
                    reason: "the MCU LCD cell of strip \(lcdMismatch.strip) shows '\(lcdMismatch.observed)', "
                        + "which differs from track \(track)'s current name; the LCD or bank may be stale"
                )
            }
            if let mismatch {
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

    // #862. Keep the acquired AX objects across the MIDI round trip. A second lookup by
    // index alone could silently follow a reordered track or a replacement Mixer strip.
    struct PluginTarget: Sendable {
        let name: String
        let otherNames: [String]
        struct PeerFailure: Error {
            let position: Int?
            let detail: String
        }

        let peers: @Sendable (Double) async throws -> [Double]
        let selected: @Sendable () async -> Bool
        let read: @Sendable () async -> Double?
        /// Why the last `read` gave nothing.
        var readFailure: @Sendable () -> String? = { nil }
        /// Closes the EQ window that Logic opened with the EQ assignment. Closing it takes the surface back
        /// to Pan (13.0.1), so it stays open until the edit has been read back.
        var closeOpenedEditor: @Sendable () async -> Void = {}

        let front: @Sendable () async -> Bool
        let originalSelected: @Sendable () async -> Bool
        let restore: @Sendable () async -> Bool
        let mixerPosition: Int
        let membership: @Sendable () async -> Membership?

        static func live(track: Int, path: String, original: Int) -> PluginTarget? {
            guard let mixer = AccessibilityChannel.mixerWithoutRevealForInventory(
                runtime: .production, revealRequested: false
            )?.mixer, let held = resolve(track, mixer),
                  let start = resolve(original, mixer),
                  let rail = AccessibilityChannel.ToggleSelection(runtime: .production),
                  CFEqual(start.window, held.window), !held.ambiguousEditorTitle,
                  let element = slot(held), let names = census(held, path: path, selected: false),
                  let originNames = census(start, path: path, selected: true) else { return nil }
            let insert = AXUIElementSendable(element)
            let front: @Sendable () async -> Bool = {
                guard let live = await AccessibilityChannel.liveFrontDocumentPath() else { return false }
                return AppleScriptChannel.projectPathsMatch(path, live)
            }
            let bound: @Sendable (Bool) -> Bool = { selected in
                guard let fresh = renewed(held),
                      census(fresh, path: path, selected: selected) == names,
                      let current = slot(fresh) else { return false }
                return CFEqual(current, insert.element)
            }
            let reading = Reading()
            var target = PluginTarget(name: held.trackName, otherNames: names, peers: { baseline in
                guard bound(true), let current = renewed(held) else {
                    throw PeerFailure(position: nil, detail: "target binding changed before peer scan")
                }
                guard let rows = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: held.mixer)?.strips,
                      rows.indices.contains(current.mixerStripIndex), CFEqual(rows[current.mixerStripIndex], current.strip),
                      case .observed(let selected) = AXMixerStripBinding.selectedChildRead(
                        of: held.mixer, census: rows, runtime: .production), CFEqual(selected, current.strip)
                else { throw PeerFailure(position: nil, detail: "Mixer census or selected child changed") }
                var values = [Double]()
                for (index, row) in rows.enumerated() where !CFEqual(row, current.strip) {
                    guard let slots = AccessibilityChannel.verifiedInsertSlots(in: row, runtime: .production) else {
                        throw PeerFailure(position: index, detail: "insert census unread")
                    }
                    guard let slot = try peerEQ(slots, position: index) else { continue }
                    guard case .success(.some(let name)) = AXPluginInstanceIdentity.stripNameResult(row, runtime: .production)
                    else { throw PeerFailure(position: index, detail: "strip name unread") }
                    guard await front() else { throw PeerFailure(position: index, detail: "front document changed") }
                    let raw = try gain(row, name: name, insert: slot.element, position: index)
                    values.append(raw)
                    if raw == baseline { break }
                }
                guard bound(true) else {
                    throw PeerFailure(position: nil, detail: "target binding changed after reading \(values.count) peer gains")
                }
                return values
            }, selected: {
                bound(true)
            }, read: {
                reading.failure = "strip, insert or names changed before the reading"
                guard bound(false), let fresh = renewed(held) else { return nil }
                do {
                    // The first reading demands that no editor of this EQ is open. One that is open later is
                    // Logic's own, opened with the EQ assignment: read it and leave it to closeOpenedEditor.
                    let value = try gain(fresh.strip, name: held.trackName, insert: insert.element,
                                         position: fresh.mixerStripIndex, adoptingOpenEditor: reading.sawNoEditor,
                                         adopted: { reading.adoptedEditor = true })
                    reading.sawNoEditor = true
                    reading.failure = "strip, insert or names changed during the reading"
                    guard bound(false) else { return nil }
                    reading.failure = nil
                    return value
                } catch {
                    reading.failure = (error as? PeerFailure)?.detail ?? "\(error)"
                    return nil
                }
            }, front: front, originalSelected: {
                guard let current = renewed(start) else { return false }
                return census(current, path: path, selected: true) == originNames
            }, restore: {
                // Write the verified child of the retained Mixer, never an index in a new project.
                guard let current = renewed(start),
                      census(current, path: path, selected: false) == originNames,
                      AXLogicProElements.Runtime.production.modifiersDown().isEmpty else { return false }
                return AXHelpers.setAttribute(current.mixer, kAXSelectedChildrenAttribute,
                                              [current.strip] as CFArray, runtime: .production)
            }, mixerPosition: held.mixerStripIndex, membership: {
                guard let flags = rail.current(runtime: .production),
                      let live = ControlSelection.Mixer.read(.production),
                      CFEqual(live.window, held.window), CFEqual(live.owner, held.mixer) else { return nil }
                return Membership(headers: flags.indices.filter { flags[$0] }, strips: live.selected)
            })
            target.readFailure = { reading.failure }
            target.closeOpenedEditor = {
                guard reading.adoptedEditor, ChannelRouter.mcuUsePermitted,
                      let editors = try? AXLogicProElements.matchingPluginEditorWindows(forTrackName: held.trackName,
                        matchingPluginID: eqID, requireUnambiguousCensus: true).get(), editors.count == 1,
                      let close: AXUIElement = AXHelpers.getAttribute(editors[0], kAXCloseButtonAttribute as String) else { return }
                _ = AXHelpers.performAction(close, kAXPressAction as String)
            }
            return target
        }

        private final class Reading: @unchecked Sendable {
            private let lock = NSLock()
            private var seen = false, adopted = false, why: String?
            var adoptedEditor: Bool { get { lock.withLock { adopted } } set { lock.withLock { adopted = newValue } } }
            var sawNoEditor: Bool { get { lock.withLock { seen } } set { lock.withLock { seen = newValue } } }
            var failure: String? { get { lock.withLock { why } } set { lock.withLock { why = newValue } } }
        }

        /// Gives every strip of this project's Mixer the insert names the peer scan needs.
        static func draw(path: String) async -> AccessibilityChannel.MixerDraw? {
            guard let mixer = AccessibilityChannel.mixerWithoutRevealForInventory(
                runtime: .production, revealRequested: false)?.mixer else { return nil }
            return await AccessibilityChannel.drawMixerStrips(mixer, unread: {
                AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer)?.strips.contains { strip in
                    AccessibilityChannel.verifiedInsertSlots(in: strip, runtime: .production)?.contains {
                        $0.readStatus == .occupiedUnreadable || $0.readStatus == .unclassified
                    } == true
                } == true
            }, permitted: { homeward in
                guard let live = await AccessibilityChannel.liveFrontDocumentPath(),
                      AppleScriptChannel.projectPathsMatch(path, live) else { return false }
                return homeward || (ChannelRouter.mcuUsePermitted && OperationTraceContext.canPrepareMenu)
            }, runtime: .production)
        }

        /// Where the Mixer stands: the origin of its first strip.
        static func mixerOrigin() -> [Double]? {
            guard let mixer = AccessibilityChannel.mixerWithoutRevealForInventory(
                runtime: .production, revealRequested: false)?.mixer,
                let first = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer)?.strips.first,
                let frame = AXLogicProElements.elementFrame(first, runtime: AXHelpers.Runtime.production) else { return nil }
            return [Double(frame.minX), Double(frame.minY)]
        }

        /// The peer's Channel EQ, nil only when every insert is known not to be one. The
        /// surface names no track on its EQ page: an unnamed insert could be the EQ it edits
        /// with the same gain, so it refuses.
        static func peerEQ(_ slots: [AXLogicProElements.PluginInsertSlot],
                           position: Int) throws -> AXLogicProElements.PluginInsertSlot? {
            func inventory() -> String {
                slots.map { "\($0.index)=\($0.name ?? String(describing: $0.readStatus))" }.joined(separator: ", ")
            }
            func isEQ(_ slot: AXLogicProElements.PluginInsertSlot) -> Bool {
                slot.name.flatMap(VerifiedPluginCatalog.pluginID(forObservedName:)) == eqID
            }
            guard slots.allSatisfy({ $0.readStatus == .empty || $0.readStatus == .occupiedReadable }) else {
                throw PeerFailure(position: position, detail: "unread insert: " + inventory())
            }
            guard slots.contains(where: isEQ) else { return nil }
            guard let slot = slots.first, slot.index == 0, isEQ(slot) else {
                throw PeerFailure(position: position, detail: "EQ outside insert 0: " + inventory())
            }
            return slot
        }

        // An equal title is never an editor address. Open exactly one physical
        // insert with no matching editor present and observe its new window.
        private static func gain(_ row: AXUIElement, name: String, insert: AXUIElement, position: Int,
                                 adoptingOpenEditor: Bool = false, adopted: () -> Void = {}) throws -> Double {
            func failed(_ detail: String) -> PeerFailure { PeerFailure(position: position, detail: detail) }
            func editors() -> [AXUIElement]? {
                try? AXLogicProElements.matchingPluginEditorWindows(
                    forTrackName: name, matchingPluginID: eqID, requireUnambiguousCensus: true).get()
            }
            let controls = AccessibilityChannel.rankedPluginSlotOpenControls(in: insert, runtime: .production)
                .filter { $0.rank == 0 }
            guard controls.count == 1 else { throw failed("open controls: \(controls.count)") }
            guard let existing = editors() else { throw failed("editor census unread") }
            guard existing.isEmpty || (adoptingOpenEditor && existing.count == 1) else {
                throw failed("matching editors already open: \(existing.count)")
            }
            guard let baseline = AccessibilityChannel.insertEditorWindowBaseline(runtime: .production)
            else { throw failed("window baseline unread") }
            guard let openingSlot = slotElement(row), CFEqual(openingSlot, insert) else { throw failed("opening slot changed") }
            guard ChannelRouter.mcuUsePermitted else { throw failed("MCU permission lost before editor open") }
            guard OperationTraceContext.admitPhysicalEffect() else { throw failed("editor open not admitted") }
            var editor: AXUIElement? = existing.first
            if editor == nil {
                guard AXHelpers.performAction(controls[0].element, kAXPressAction as String) else { throw failed("editor AXPress failed") }
                _ = ReadbackPoll.until(bound: 900_000, step: 25_000, confirm: false, check: {
                    guard let matches = editors(), matches.count == 1,
                          !baseline.windows.contains(where: { CFEqual($0, matches[0]) }) else { return false }
                    editor = matches[0]
                    return true
                })
            }
            guard let editor else { throw failed("no unique new EQ editor") }
            var raw: Double?
            _ = ReadbackPoll.until(bound: 500_000, step: 25_000, confirm: false, check: {
                guard let slider = AXLogicProElements.pluginWindowSlider(in: editor, axDescription: "Peak 1 Gain"),
                      let value = AXHelpers.getValue(slider) as? NSNumber else { return false }
                raw = value.doubleValue
                return true
            })
            guard let closingSlot = slotElement(row), CFEqual(closingSlot, insert) else { throw failed("closing slot changed") }
            guard let matches = editors(), matches.count == 1, CFEqual(matches[0], editor) else { throw failed("editor identity changed") }
            if !existing.isEmpty {
                adopted()
                guard let raw, raw.rounded() == raw, (0...480).contains(raw) else { throw failed("invalid Peak 1 Gain: \(String(describing: raw))") }
                return raw
            }
            guard let close: AXUIElement = AXHelpers.getAttribute(editor, kAXCloseButtonAttribute as String),
                  AXHelpers.performAction(close, kAXPressAction as String) else { throw failed("editor close failed") }
            guard ReadbackPoll.until(bound: 600_000, step: 25_000, confirm: false, check: { editors()?.isEmpty == true })
            else { throw failed("editor remained open") }
            guard let raw, raw.rounded() == raw, (0...480).contains(raw) else { throw failed("invalid Peak 1 Gain: \(String(describing: raw))") }
            return raw
        }

        private static func resolve(_ index: Int, _ mixer: AXUIElement) -> AXPluginTrackBinding.Binding? {
            var refusal: String?
            if let unique = AXPluginTrackBinding.resolve(track: index, mixer: mixer, runtime: .production,
                                                         onRefusal: { refusal = $0 }) { return unique }
            guard refusal == "arrange_name_ambiguous" else { return nil }
            // Bracket duplicate names using the currently selected pair. The
            // resulting candidate still needs the physical Select and EQ witnesses.
            let runtime = AXLogicProElements.Runtime.production
            guard let rail = AccessibilityChannel.ToggleSelection(runtime: runtime),
                  let live = ControlSelection.Mixer.read(runtime), CFEqual(live.owner, mixer),
                  rail.headers.indices.contains(index) else { return nil }
            let names = rail.headers.compactMap { try? AXValueExtractors.extractTrackNameResult(from: $0, runtime: runtime.ax).get() }
            let labels = live.strips.compactMap { AXPluginInstanceIdentity.stripName($0, runtime: runtime.ax) }
            let before = Membership(headers: rail.selected.indices.filter { rail.selected[$0] }, strips: live.selected)
            guard names.count == rail.headers.count, labels.count == live.strips.count,
                  let position = SelectBinding.address(index, headers: names, strips: labels, before: before) else { return nil }
            return .init(trackIndex: index, trackName: names[index], mixerStripIndex: position, ambiguousEditorTitle: false,
                         window: live.window, header: rail.headers[index], mixer: mixer, strip: live.strips[position])
        }

        static let eqID = "logic.stock.effect.channel_eq"

        // LB-172: selection may rebuild the Mixer row. The header, window, name, order
        // and original slot element remain mandatory even when the row is renewed.
        private static func renewed(_ held: AXPluginTrackBinding.Binding) -> AXPluginTrackBinding.Binding? {
            guard let fresh = resolve(held.trackIndex, held.mixer),
                  sameChannel(held, fresh) else { return nil }
            return fresh
        }

        static func sameChannel(_ held: AXPluginTrackBinding.Binding, _ fresh: AXPluginTrackBinding.Binding) -> Bool {
            CFEqual(fresh.window, held.window) && CFEqual(fresh.mixer, held.mixer)
                && CFEqual(fresh.header, held.header) && fresh.trackIndex == held.trackIndex
                && fresh.mixerStripIndex == held.mixerStripIndex && !fresh.ambiguousEditorTitle
                && fresh.trackName.utf8.elementsEqual(held.trackName.utf8)
        }

        private static func slot(_ held: AXPluginTrackBinding.Binding) -> AXUIElement? {
            slotElement(held.strip)
        }

        private static func slotElement(_ strip: AXUIElement) -> AXUIElement? {
            guard let slots = AccessibilityChannel.verifiedInsertSlots(in: strip, runtime: .production),
                  slots.allSatisfy({ $0.readStatus == .empty || $0.readStatus == .occupiedReadable }),
                  slots.filter({ $0.name.flatMap(VerifiedPluginCatalog.pluginID(forObservedName:)) == eqID })
                    .map(\.index) == [0] else { return nil }
            return slots.first(where: { $0.index == 0 })?.element
        }

        private static func census(_ held: AXPluginTrackBinding.Binding, path: String, selected: Bool) -> [String]? {
            guard !AXLogicProElements.dialogPresent(runtime: .production),
                  let owner = AXPluginTrackBinding.owningWindow(held, runtime: .production),
                  let project = AXPluginTrackBinding.projectObservation(ofArrangeWindow: held.window, runtime: .production),
                  let mixerProject = AXPluginTrackBinding.projectObservation(ofArrangeWindow: owner, runtime: .production),
                  mixerProject.filePath.utf8.elementsEqual(project.filePath.utf8),
                  AppleScriptChannel.projectPathsMatch(path, project.filePath),
                  let strips = AXLogicProElements.mixerChannelStripsIfCompletelyRead(
                    in: held.mixer, runtime: .production
                  )?.strips,
                  case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(
                    in: held.window, runtime: .production
                  ) else { return nil }
            var names = [String]()
            for header in headers {
                guard case .success(.some(let name)) = AXValueExtractors.extractTrackNameResult(
                    from: header, runtime: .production
                ), let on = AXValueExtractors.extractSelectedState(header),
                   !selected || on == CFEqual(header, held.header) else { return nil }
                if !CFEqual(header, held.header) { names.append(name) }
            }
            for strip in strips where !CFEqual(strip, held.strip) {
                guard case .success(.some(let name)) = AXPluginInstanceIdentity.stripNameResult(
                    strip, runtime: .production
                ) else { return nil }
                names.append(name)
            }
            if selected {
                guard case .observed(let child) = AXMixerStripBinding.selectedChildRead(
                    of: held.mixer, census: strips, runtime: .production
                ), CFEqual(child, held.strip) else { return nil }
            }
            return names
        }
    }

    // A delta in another cell cannot refresh the requested name or the insert underneath it.
    private struct PluginRedraw {
        var bytes = [UInt8?](repeating: nil, count: 112)
        var selection: SelectionRedraw?
        var fullRow: String?

        mutating func apply(_ bytes: [UInt8]) {
            guard let lcd = MCUProtocol.decodeLCDSysEx(bytes) else { return }
            if lcd.offset == 0, lcd.text.utf8.count >= 56 { fullRow = String(lcd.text.prefix(56)) }
            if lcd.offset < 56 {
                selection?.apply(offset: Int(lcd.offset), payload: bytes.dropFirst(7).dropLast())
            }
            for (i, byte) in bytes.dropFirst(7).dropLast().enumerated() {
                let index = Int(lcd.offset) + i
                if index < self.bytes.count { self.bytes[index] = byte }
            }
        }
        func text(_ range: Range<Int>) -> String? {
            let values = bytes[range].compactMap { $0 }
            guard values.count == range.count else { return nil }
            return String(bytes: values, encoding: .ascii)
        }
    }

    // Compare every delta, including changes undone between two polls.
    private struct SelectionRedraw {
        let original: [UInt8]
        let cell: Range<Int>
        var row: [UInt8]
        var writes: UInt64 = 0
        var valid = true
        var overlay: ArraySlice<UInt8>?

        mutating func apply(offset: Int, payload: ArraySlice<UInt8>) {
            writes += 1
            for (i, byte) in payload.prefix(56 - offset).enumerated() {
                let position = offset + i
                if !cell.contains(position), byte != original[position] { valid = false }
                row[position] = byte
            }
            if row[cell] == original[cell] {
                overlay = nil
            } else if let overlay, overlay != row[cell] {
                // A replacement after the overlay must be the bound name.
                valid = false
            } else {
                overlay = row[cell]
            }
        }
    }

    // Unlike the display cache, this cannot retain any cells across a connection or bank move.
    private var stripLCD = PluginRedraw()
    private var redraw: PluginRedraw?
    private let pluginTarget: @Sendable (Int, String, Int) -> PluginTarget?
    private let drawMixer: @Sendable (String) async -> AccessibilityChannel.MixerDraw?
    private let mixerOrigin: @Sendable () -> [Double]?
    private var mixerDraw: AccessibilityChannel.MixerDraw?

    private func drawUnreadStrips(_ path: String) async {
        guard ChannelRouter.mcuUsePermitted, let draw = await drawMixer(path) else { return }
        mixerDraw = .init(before: mixerDraw?.before ?? draw.before, after: draw.after,
                          restored: draw.restored && mixerDraw?.restored != false)
    }
    static let pluginUnit = "mcu_raw_ax_value"
    // "E" and "Q" with the period that marks a Channel view.
    static let eqChannelDigits = "EQ."
    static let eqPressLimit = 3
    static let cursorPressLimit = 4

    enum EQPage: Equatable {
        case gain(cell: Int)
        case turn(MCUProtocol.ButtonFunction)
    }

    // The Channel view shows two bands at a time, or one value of all eight. Nil is no known page:
    // a passing message, track names, or parameters of another plug-in.
    static func eqPage(_ row: String) -> EQPage? {
        let cells = bankWindowStrips(row)
        // 13.0.1 shortens each name by itself: Peak1F Pea1Ga Peak1Q Pe1On/.
        let below = ["LoCut", "LoSh"], one = ["Pea1", "Peak1"]
        let above = ["Pea2", "Peak2", "Pea3", "Peak3", "Pea4", "Peak4", "HiSh", "HiCut"]
        func shows(_ bands: [String]) -> Bool { cells.contains { cell in bands.contains(where: cell.hasPrefix) } }
        guard cells.count == 8, cells.allSatisfy({ cell in
            cell.contains("/") || (below + one + above).contains(where: cell.hasPrefix)
        }) else { return nil }
        let hits = cells.indices.filter { cells[$0] == "Pea1Ga" }
        if let cell = hits.first { return hits.count == 1 ? .gain(cell: cell) : nil }
        switch (shows(below), shows(above)) {
        case (true, false): return .turn(.cursorRight)
        case (false, true): return .turn(.cursorLeft)
        default: return nil
        }
    }

    private func assignmentSeen() -> String {
        "assignment \(assignmentDigits ?? "unread"), LCD \(redraw?.text(0..<56) ?? "partly unread")"
    }

    /// Wait until the display has answered the last press and holds still for a quarter second.
    /// The name of a page can cover it first, so an unknown page gets the whole budget.
    private func settledAssignment(_ answered: (String) -> Bool) async -> (digits: String, row: String)? {
        var last: (digits: String, row: String)?
        var same = 0
        for _ in 0..<60 {
            await sleep(.milliseconds(50))
            guard ChannelRouter.mcuUsePermitted else { return nil }
            guard let digits = assignmentDigits, !digits.contains("_"), let row = redraw?.text(0..<56), answered(row),
                  digits != Self.eqChannelDigits || Self.eqPage(row) != nil else {
                last = nil
                continue
            }
            let now = (digits: digits, row: digits == Self.eqChannelDigits ? row : "")
            if let last, last == now { same += 1 } else { same = 1 }
            last = now
            if same == 5 { return now }
        }
        return nil
    }

    /// The EQ button opens the view Logic remembers; pressing it again switches between the Mixer view
    /// (one parameter, all channels) and the Channel view (all parameters of the selected channel). The
    /// options under a held EQ button are not used: without the hold, F6 recalls a screenset and a
    /// V-Pot press resets a parameter.
    private func openPeakGainPage(_ target: PluginTarget) async -> (cell: Int, row: String)? {
        redraw = PluginRedraw()
        assignment = [nil, nil]
        var presses = 0, moves = 0
        var next = MCUProtocol.ButtonFunction.assignEQ
        var row = ""
        while true {
            // Logic inserts an EQ when the Channel view opens on a strip without one.
            guard await target.front(), await target.selected(), ChannelRouter.mcuUsePermitted else { return nil }
            let writes = assignmentWrites
            if next == .assignEQ {
                guard presses < Self.eqPressLimit else { return nil }
                presses += 1
            } else {
                guard moves < Self.cursorPressLimit, !zoomLit, assignmentDigits == Self.eqChannelDigits else { return nil }
                moves += 1
            }
            guard await pressButton(next) else { return nil }
            let pressed = next, before = row
            guard let seen = await settledAssignment({
                pressed == .assignEQ ? self.assignmentWrites != writes : $0 != before
            }) else { return nil }
            row = seen.row
            if seen.digits == Self.eqChannelDigits {
                switch Self.eqPage(row) {
                case .gain(let cell): return (cell, row)
                case .turn(let button): next = button
                case nil: return nil
                }
            } else if seen.digits.hasPrefix("E") || seen.digits.hasPrefix("F") {
                next = .assignEQ
            } else {
                return nil
            }
        }
    }

    // Peak 1 Gain has 481 tenths of a dB, -24.0 through +24.0.
    static func gainRaw(_ cell: String) -> Int? {
        let text = cell.trimmingCharacters(in: .whitespaces)
        guard text.range(of: #"^[+-]?[0-9]{1,2}[.,][0-9] *dB$"#, options: .regularExpression) != nil,
              let db = OSCDisplayValue.number(text), (-24...24).contains(db) else { return nil }
        return Int((db * 10).rounded()) + 240
    }

    static func pluginWindow(_ row: String) -> Bool {
        row.utf8.count == 56 && row.utf8.allSatisfy({ (32...126).contains($0) }) && row.contains(where: { $0 != " " })
    }

    static func uniquePluginCell(_ row: String, strip: Int, name: String, others: [String]) -> Bool {
        guard pluginWindow(row) else { return false }
        let cells = bankWindowStrips(row)
        guard cells.indices.contains(strip),
              name == MCULCDIdentity.lcdProjection(name), !name.isEmpty,
              MCULCDIdentity.verdict(trackName: name, cells: cells, strip: strip) == .match else { return false }
        let cell = cells[strip]
        return cell == String(name.prefix(6)) && !others.contains(where: {
            MCULCDIdentity.cellCanShow(cell, name: MCULCDIdentity.lcdProjection($0))
        })
    }

    private func pluginWrite(_ params: [String: String]) async -> ChannelResult {
        guard params["mode"] == "duplicate_applyback",
              let path = params["project_expected_path"], !path.isEmpty,
              let track = params["track"].flatMap(Int.init), (0...255).contains(track),
              params["insert"] == "0", params["param"] == "peak_1_gain",
              params["unit"] == Self.pluginUnit, let value = params["value"].flatMap(Double.init),
              (0...480).contains(value), value == value.rounded(),
              VerifiedPluginCatalog.canonicalPluginID(from: params["plugin"] ?? "") == PluginTarget.eqID,
              params["expected_plugin_identity"] == nil || params["expected_plugin_identity"] == PluginTarget.eqID,
              params["expected_slot_read_status"] == nil || params["expected_slot_read_status"] == "ok"
        else {
            return .error(HonestContract.encodeV2StateC(error: .invalidParams, extras: [
                "operation": "logic_plugins.set_param_verified", "channel": "MCU", "write_attempted": false,
                "hint": "MCU requires Channel EQ insert 0, peak_1_gain, mcu_raw_ax_value and duplicate_applyback",
            ]))
        }

        return await withBankExclusion {
            self.mixerDraw = nil
            let stood = self.mixerOrigin()
            await self.drawUnreadStrips(path)
            guard let select = self.axReadback?.selectTrack, let original = await self.axReadback?.readSelectedTrack(),
                  let target = self.pluginTarget(track, path, original),
                  await target.front(), await target.originalSelected(),
                  params["expected_track_name"] == nil || params["expected_track_name"] == target.name else {
                return Self.pluginRefusal("Cannot bind the track and unique Channel EQ insert in the expected project",
                                          extras: self.mixerDraw?.fields ?? [:])
            }
            var landing: Membership?
            let result = await self.editEQ(track: track, path: path, target: target, value: value, select: select, landing: &landing)
            let moved = self.redraw != nil
            self.redraw = nil
            await target.closeOpenedEditor()
            var restored = false
            var reselected = false
            if await target.front() {
                if moved && ChannelRouter.mcuUsePermitted { _ = await self.pressButton(.assignPan) }
                restored = await target.originalSelected()
                if !restored, moved, await target.front(), let landing,
                   await target.membership() == landing, await target.restore() {
                    reselected = true
                    for _ in 0..<Self.stripButtonReadbackPollBudget {
                        await self.sleep(.milliseconds(Self.stripButtonReadbackPollMilliseconds))
                        if await target.originalSelected() { restored = true; break }
                    }
                }
            }
            let observed = await self.axReadback?.readSelectedTrack()
            if restored { restored = observed == original }
            if restored { restored = await target.front() }
            if reselected && original == 0 && restored {
                self.currentBank = 0
                self.windowOffsetUnaligned = false
                self.bankPositionUntrusted = false
            }
            guard var body = decodedJSONObject(result.message) else { return result }
            body["selection_restored"] = restored
            body["selection_before"] = original
            // Logic scrolls the Mixer by itself to show a strip that is selected (13.0.1), and nothing takes it back
            // to any place but its two ends. So the answer says where it stands now.
            if let stood, let stands = self.mixerOrigin(), stands != stood || self.mixerDraw != nil {
                self.mixerDraw = .init(before: stood, after: stands, restored: stands == stood)
            }
            body.merge(self.mixerDraw?.fields ?? [:]) { _, new in new }
            if !restored, moved, landing != Membership(headers: [track], strips: [target.mixerPosition]) {
                let now = await target.membership()
                for key in ["success", "verified", "state", "reason", "error"] { body.removeValue(forKey: key) }
                body["observed_selected_track"] = (now?.single ?? observed) as Any? ?? NSNull()
                body["observed_selected_tracks"] = now?.headers as Any? ?? NSNull()
                body["safe_to_retry"] = false
                return .success(HonestContract.encodeV2StateB(reason: .selectionChanged, extras: body))
            }
            return result.with(message: Self.withProbeSelection(HonestContract.jsonString(body), probeExtras: [:], restored: restored))
        }
    }

    private static func pluginRefusal(_ reason: String, peerPosition: Int? = nil,
                                      extras: [String: Any] = [:]) -> ChannelResult {
        var fields: [String: Any] = [
            "operation": "logic_plugins.set_param_verified", "channel": "MCU",
            "hint": reason, "write_attempted": false,
        ]
        fields.merge(extras) { _, new in new }
        if let peerPosition { fields["peer_mixer_index"] = peerPosition }
        return .error(HonestContract.encodeV2StateC(error: .targetIdentityMismatch, extras: fields))
    }

    private func editEQ(track: Int, path: String, target: PluginTarget, value: Double,
                        select: @Sendable (Int) async -> ChannelResult, landing: inout Membership?) async -> ChannelResult {
        // Always force a real selection transition, even on a repeat request.
        let anchor = track == 0 ? 1 : 0
        guard await target.front(), ChannelRouter.mcuUsePermitted, let before = await target.read(),
              (0...480).contains(before) else {
            return Self.pluginRefusal("Cannot read Peak 1 Gain from the bound Channel EQ insert")
        }
        guard abs(before - value) == 1 else {
            return Self.pluginRefusal("Need an adjacent raw value on the bound Peak 1 Gain slider")
        }
        guard (0...255).contains(target.mixerPosition) else { return Self.pluginRefusal("Mixer strip outside MCU range") }
        if let resolve = selectBinding {
            guard let binding = await resolve(track) else { return Self.pluginRefusal("No associated Mixer strip") }
            guard binding.read() == binding.before else {
                return await selectionChanged(binding, track: track, operation: "plugin.set_param_verified", pressed: false)
            }
            guard binding.proven, binding.position == target.mixerPosition else {
                return Self.pluginRefusal("EQ insert and Mixer association disagree")
            }
        }
        let ingress = feedbackIngressSnapshot()
        guard !ingress.overflowed else { return Self.pluginRefusal("MCU feedback lost") }
        guard await target.originalSelected(), await target.front(), ChannelRouter.mcuUsePermitted else {
            return Self.pluginRefusal("Starting document or selection changed")
        }
        bankPositionUntrusted = true
        redraw = PluginRedraw()
        guard ChannelRouter.mcuUsePermitted, channelResultIsVerified(await select(anchor)), await pollSelectedTrack(anchor) else {
            return Self.pluginRefusal("Could not select the first bank")
        }
        landing = await target.membership()
        guard await target.front(), ChannelRouter.mcuUsePermitted, await pressButton(.assignPan) else {
            return Self.pluginRefusal("Could not select the first bank and enter Pan view")
        }
        await sleep(.milliseconds(50))
        redraw?.fullRow = nil
        guard await target.front(), ChannelRouter.mcuUsePermitted, await pressButton(.assignTrack) else { return Self.pluginRefusal("Track assignment refused") }
        // The Track assignment overlay can outlive the first two bank presses.
        // Its eventual removal would invalidate the window between Bank and Select.
        for _ in 0..<60 {
            await sleep(.milliseconds(50))
            guard let full = redraw?.fullRow, redraw?.text(0..<56) != full,
                  ChannelRouter.mcuUsePermitted else { break }
        }
        if let full = redraw?.fullRow, redraw?.text(0..<56) != full {
            return Self.pluginRefusal("Track assignment did not restore the starting LCD window")
        }
        let position = target.mixerPosition
        let strip = position % 8
        let start = await cache.mcuUpperRowSnapshot()
        guard Self.pluginWindow(start.row), start.sequence > 0 else { return Self.pluginRefusal("Missing starting window") }
        var previous = start
        var windows = [String]()
        for _ in 0..<(position / 8) {
            redraw = PluginRedraw()
            guard await target.front(), await cache.mcuUpperRowSnapshot() == previous,
                  ChannelRouter.mcuUsePermitted else { return Self.pluginRefusal("Bank step cancelled") }
            let step = await bankStep(.bankRight, from: previous)
            let now = await cache.mcuUpperRowSnapshot()
            guard step.moved, step.fullShift, Self.pluginWindow(now.row), now.row == step.window, ChannelRouter.mcuUsePermitted,
                  now.sequence == previous.sequence + UInt64(step.writes) else {
                return Self.pluginRefusal("A requested bank step did not produce a stable full shift")
            }
            windows.append(step.window)
            previous = now
        }
        let offset = strip * 7
        let cell = offset..<(offset + 6)
        let freshCell = redraw?.text(cell) == String(previous.row.dropFirst(offset).prefix(6))
        let row = Array(previous.row.utf8)
        redraw = PluginRedraw(selection: SelectionRedraw(original: row, cell: cell, row: row))
        guard await target.front() else { return Self.pluginRefusal("Front document changed before Select") }
        let observedAnchor = await axReadback?.readSelectedTrack()
        guard observedAnchor == anchor, let anchorSelection = landing, anchorSelection.headers == [anchor],
              anchorSelection.strips.count == 1, let anchorStrip = anchorSelection.strips.first,
              (0..<8).contains(anchorStrip),
              await target.membership() == anchorSelection else {
            return Self.pluginRefusal("Before Select expected AX track \(anchor), observed \(String(describing: observedAnchor))")
        }
        let atSelect = await cache.mcuUpperRowSnapshot()
        guard atSelect == previous else {
            return Self.pluginRefusal("LCD changed before Select: \(previous) -> \(atSelect)")
        }
        let light = selectLights[strip]
        guard ChannelRouter.mcuUsePermitted, await pressButton(.select, strip: strip) else {
            return Self.pluginRefusal("Select press not admitted")
        }
        for tick in 0..<60 {
            if tick > 0, !ChannelRouter.mcuUsePermitted || redraw?.selection?.valid != true { break }
            await sleep(.milliseconds(50))
            if tick == 0 {
                let sample = await target.membership()
                if sample == anchorSelection || sample == Membership(headers: [track], strips: [position])
                    || (selectLights[strip] != light && selectedStrips.contains(strip)) {
                    landing = sample
                } else {
                    landing = nil
                }
            }
            if redraw?.selection?.overlay == nil { break }
        }
        guard let proof = redraw?.selection, proof.valid, proof.overlay == nil,
              ChannelRouter.mcuUsePermitted, await pollSelectedTrack(track), await target.selected() else {
            return Self.pluginRefusal("Select did not restore the strip name and confirm the requested channel")
        }
        guard let confirmed = await target.membership(),
              confirmed == Membership(headers: [track], strips: [position]) else {
            return Self.pluginRefusal("Select did not settle on the bound Mixer child")
        }
        landing = confirmed
        // LB-176: Select follows current order even while names show an old
        // order. AX has now proved the header, exclusive strip and held insert.
        guard freshCell else { return Self.pluginRefusal("Bank did not refresh the selected strip") }
        let lcdMatches = Self.uniquePluginCell(previous.row, strip: strip, name: target.name, others: target.otherNames)
        guard await target.front(), ChannelRouter.mcuUsePermitted else {
            return Self.pluginRefusal("Front document or MCU permission changed before peer scan")
        }
        // Selection can rebuild a Mixer row (LB-172), and a rebuilt row out of view has no names.
        await drawUnreadStrips(path)
        let peers: [Double]
        do {
            peers = try await target.peers(before)
        } catch let failure as PluginTarget.PeerFailure {
            let location = failure.position.map { "Mixer strip \($0): " } ?? ""
            return Self.pluginRefusal("Cannot prove a unique Peak 1 Gain: \(location)\(failure.detail)",
                                      peerPosition: failure.position)
        } catch {
            return Self.pluginRefusal("Cannot prove a unique Peak 1 Gain: peer EQ unread")
        }
        guard !peers.contains(before) else {
            return .error(HonestContract.encodeV2StateC(error: .targetIdentityMismatch, extras: [
                "operation": "logic_plugins.set_param_verified", "channel": "MCU",
                "hint": "Peak 1 Gain is not unique across Channel EQ strips", "write_attempted": false,
                "lcd_name_matches": lcdMatches,
            ]))
        }
        let selected = await cache.mcuUpperRowSnapshot()
        guard let settled = redraw?.selection, settled.valid, settled.overlay == nil,
              selected.row == previous.row, selected.sequence == previous.sequence + settled.writes else {
            return Self.pluginRefusal("Select changed the verified bank window")
        }
        guard await target.front(), await cache.mcuUpperRowSnapshot() == selected, ChannelRouter.mcuUsePermitted,
              let page = await openPeakGainPage(target) else {
            return Self.pluginRefusal("No EQ page with Peak 1 Gain (\(assignmentSeen()))")
        }
        let gainRange = (56 + page.cell * 7)..<(62 + page.cell * 7)
        guard let gainCell = redraw?.text(gainRange), let controllerRaw = Self.gainRaw(gainCell),
              Double(controllerRaw) == before else {
            return Self.pluginRefusal("Fresh EQ page and unique AX gain did not agree (AX \(before), LCD \(redraw?.text(gainRange) ?? "unread"), \(assignmentSeen()))")
        }
        // The last proof before the turn, in this order. The answer names what was not proved.
        func unproved() async -> String? {
            guard await target.front() else { return "front document" }
            guard await target.selected() else { return "selected channel" }
            let now = await target.read()
            guard now == before else { return "gain after the page opened: \(now.map { "\($0)" } ?? target.readFailure() ?? "nothing")" }
            guard await target.selected(), await target.front() else { return "selected channel after the gain" }
            guard assignmentDigits == Self.eqChannelDigits, redraw?.text(0..<56) == page.row,
                  redraw?.text(gainRange) == gainCell else { return "EQ page (\(assignmentSeen()))" }
            guard feedbackIngressSnapshot() == ingress else { return "display messages were lost" }
            return nil
        }
        guard ChannelRouter.mcuUsePermitted else { return Self.pluginRefusal("Control surface use is not permitted now") }
        if let missing = await unproved() {
            return Self.pluginRefusal("Channel EQ edit page or physical channel not proved: \(missing)")
        }
        // One detent moves the gain by three steps, with CMD/ALT held by one (LB-209). Logic has to see the button
        // before the turn: in the same packet it came too late, 80 ms earlier it counted in both directions.
        guard ChannelRouter.mcuUsePermitted, await sendCommand(MCUProtocol.encodeButton(.cmdAlt, on: true))
        else { return Self.pluginRefusal("The EQ turn was not sent") }
        await sleep(.milliseconds(80))
        var turned = false
        if await target.front(), await target.selected(), await target.read() == before, ChannelRouter.mcuUsePermitted {
            turned = await sendCommand(MCUProtocol.encodeVPot(strip: page.cell, direction: value > before ? .clockwise : .counterClockwise))
        }
        // Released in every case, also after the deadline: a button that stays down would change the user's next turn.
        await transport.send(MCUProtocol.encodeButton(.cmdAlt, on: false))
        guard turned else { return Self.pluginRefusal("The channel or its gain changed before the EQ turn; it was not sent") }
        await sleep(.milliseconds(250))
        let observed: Double?
        if await target.front() { observed = await target.read() } else { observed = nil }
        let extras: [String: Any] = [
            "operation": "logic_plugins.set_param_verified", "channel": "MCU", "write_attempted": true,
            "write_source": "mcu_plugin_edit", "verify_source": "ax_plugin_window",
            "target_identity": ["track_index": track, "track_name": target.name, "insert_index": 0, "plugin_id": PluginTarget.eqID],
            "param": "peak_1_gain", "unit": Self.pluginUnit, "requested_raw": value, "before_raw": before,
            "observed_raw": observed as Any? ?? NSNull(), "strip": strip, "mixer_position": position, "selection_probe_observed": track,
            "window_before": start.row, "requested_step_windows": windows, "window_after": selected.row,
            "lcd_name_matches": lcdMatches, "controller_gain_cell": gainCell, "controller_page": Self.bankWindowStrips(page.row), "peer_gains_raw": peers,
            "bank_presses_sent": windows.count, "upper_row_writes_observed": previous.sequence - start.sequence,
        ]
        guard observed == value, await target.front(), await target.selected() else {
            return .success(HonestContract.encodeV2StateB(
                reason: observed == nil ? .readbackUnavailable : .readbackMismatch, extras: extras
            ))
        }
        return .success(HonestContract.encodeV2StateA(extras: extras))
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

    // Stay on the selected strip. The LCD and selection LED must independently
    // identify the AX selection. Pitch bend is a motor position, never a dB scale.
    private func moveMixer(_ op: String, _ params: [String: String]) async -> ChannelResult {
        let pan = op == "mixer.set_pan"
        func declined() -> ChannelResult {
            .notSent(HonestContract.encodeStateC(error: .surfaceNotApplicable,
                hint: "No matching selected MCU strip with current motor feedback.",
                extras: ["operation": op, "write_attempted": false]))
        }
        guard !ControlSelection.headerOnly else {
            return .notSent(HonestContract.encodeStateC(error: .surfaceNotApplicable,
                hint: "Arrange selection unreadable. Only a directly verified header can be used.",
                extras: ["operation": op, "write_attempted": false]))
        }
        guard AXMixerStripBinding.current == nil, let reader = axReadback,
              let track = params["index"].flatMap(Int.init), (0...255).contains(track),
              !bankPositionUntrusted, !windowOffsetUnaligned else { return declined() }
        let binding: SelectBinding?
        if let resolve = selectBinding {
            guard await reader.readSelectedTrack() == track,
                  let selected = await resolve(track), selected.proven, selected.before.headers == [track],
                  selected.before.strips == [selected.position] else { return declined() }
            binding = selected
        } else { binding = nil }
        let position = binding?.position ?? track
        guard position / 8 == currentBank else { return declined() }
        let strip = position % 8
        let target: Double
        if pan {
            guard let value = params["pan"].flatMap(Double.init), (-1...1).contains(value) else { return declined() }
            let steps = value < 0 ? 64.0 : 63.0
            target = (value * steps).rounded() / steps
        } else {
            guard let level = params["level_db"].flatMap(AccessibilityChannel.level),
                  AccessibilityChannel.levelBetweenSteps(level, on: .fader, extras: [:]) == nil else { return declined() }
            target = level
        }
        // `proven` is the row under which the strip was proved, given once a step of ours can have let Logic write over its cell.
        func identified(_ proven: [String]?) async -> Bool {
            if await lcdIdentity(track: track, strip: strip) == .match { return true }
            guard let proven else { return false }
            return MCULCDIdentity.onlyCellChanged(from: proven,
                                                  to: Self.bankWindowStrips(await cache.mcuUpperRowSnapshot().row), strip: strip)
        }
        func read(since: Date, under proven: [String]? = nil) async -> Double? {
            guard !Task.isCancelled, await reader.readSelectedTrack() == track, await identified(proven),
                  let value = await reader.mixerReading(track, pan, since), flipped == false,
                  selectedStrips == [strip], let motor = motors[strip],
                  motor.at.duration(to: .now) < .seconds(5) else { return nil }
            if pan {
                guard panAssigned, (-1...1).contains(value), let ring = rings[strip],
                      ring.position == MCUProtocol.panToVPotPosition(value) else { return nil }
            }
            return value
        }
        var since = Date.distantPast
        guard let start = await read(since: since), let initial = motors[strip] else { return declined() }
        let provenRow = Self.bankWindowStrips(await cache.mcuUpperRowSnapshot().row)
        var current = start
        var raw = initial.raw
        var attempted = false
        var fields: [String: Any] = ["operation": op, "track": track, "strip": strip, "lcd_identity": "match",
                                     "verify_source": "mcu_and_ax", "write_attempted": false]
        // Walk from the echoed position. Bisect when a fader step crosses the
        // requested display value. A missing echo ends the walk immediately.
        var low = 0, high = 16383
        while low <= high, let held = await read(since: since, under: attempted ? provenRow : nil), held == current, motors[strip]?.raw == raw {
            if held == target {
                fields["changed"] = start != held
                fields["motor_position"] = raw
                if pan { fields["observed"] = held }
                else { fields["level_db"] = AccessibilityChannel.levelText(held) }
                return .success(HonestContract.encodeStateA(extras: fields))
            }
            let up = current < target
            let packet: [UInt8]
            var next = raw
            if pan {
                packet = MCUProtocol.encodeVPot(strip: strip, direction: up ? .clockwise : .counterClockwise)
            } else {
                if up { low = raw + 1 } else { high = raw - 1 }
                guard low <= high else { break }
                next = up ? min(raw + 64, (low + high + 1) / 2) : max(raw - 64, (low + high) / 2)
                packet = [0xE0 | UInt8(strip), UInt8(next & 127), UInt8(next >> 7)]
            }
            let mark = ContinuousClock.now
            since = Date()
            // The selected-strip route cannot bank without invalidating its motor and LED proof.
            // A cache-only match or a matching name on another bank must decline before sending.
            guard binding?.read() == binding?.before, let names = binding?.names ?? stripNames() else { break }
            if !stripMatches(position, names: names, counted: false) { guard attempted, await identified(provenRow) else { break } }
            guard ChannelRouter.mcuUsePermitted, await sendCommand(packet) else { break }
            attempted = true
            fields["write_attempted"] = true
            var landed: Double?
            // The strip of a folder made a moment ago answers late: after more than 100 ms, and on a busy Mac after more than
            // 400 ms, when the header already showed the new level (12-31). A value that is there ends the wait.
            for wait in 0..<200 {
                await sleep(.milliseconds(10))
                guard let motor = motors[strip], motor.raw == next, pan || motor.at > mark,
                      let value = await read(since: since, under: provenRow), !pan || value != current else { continue }
                landed = value
                if wait > 20 { Log.info("Surface level step answered after \((wait + 1) * 10) ms or more", subsystem: "mcu") }
                break
            }
            guard let value = landed, up ? value >= current : value <= current else { break }
            if pan, abs(value - target) >= abs(current - target) { break }
            current = value
            raw = next
        }
        guard attempted else { return declined() }
        Log.info("Surface level walk stopped: raw=\(raw) motor=\(String(describing: motors[strip]?.raw)) value=\(current) "
            + "target=\(target) selected=\(selectedStrips.sorted()) strip=\(strip) flipped=\(String(describing: flipped)) "
            + "lcd=\(await lcdIdentity(track: track, strip: strip))", subsystem: "mcu")
        return .error(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: fields))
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
    /// track, so nothing is sent and the answer is `notSent`: `ChannelRouter` walks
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
                return .notSent(HonestContract.encodeStateC(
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
            let result = await bankedControlWrite(track: track, operation: operation) { strip, bound in
                let boundWindow = self.stripLCD.text(0..<56)
                if !bound, self.axReadback?.selectTrack != nil {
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
                                + "track \(track)'s current name; the LCD or bank may be stale"
                        )
                        return .success(HonestContract.encodeStateA(extras: ["write_attempted": false]))
                    }
                    guard boundWindow == self.stripLCD.text(0..<56) else {
                        bindingRefusal = (strip, originalSelectedTrack, "the LCD changed before Select")
                        return .success(HonestContract.encodeStateA(extras: ["write_attempted": false]))
                    }
                    guard await self.pressButton(.select, strip: strip) else {
                        return Self.admissionRefusal(operation: operation, track: track)
                    }
                    selectionProbeAttempted = true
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

                if let probe = ControlSelection.probe, !probe.landed(track) {
                    return .success(HonestContract.encodeStateB(reason: .readbackMismatch,
                        extras: ["track": track, "write_attempted": false, "selection_not_exclusive": true]))
                }
                guard boundWindow == self.stripLCD.text(0..<56) else {
                    bindingRefusal = (strip, observedSelectedTrack, "the LCD changed before the toggle")
                    return .success(HonestContract.encodeStateA(extras: ["write_attempted": false]))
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
            if bindingRefusal != nil && selectionProbeAttempted { self.bankPositionUntrusted = true }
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
                    selectionProbeAttempted: selectionProbeAttempted,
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
    /// not sent. For `track.select` the press is the operation itself (`pressedOperation`).
    private func stripBindingRefusal(
        operation: String,
        track: Int,
        strip: Int,
        selectionProbeAttempted: Bool,
        observedSelectedTrack: Int?,
        selectionBefore: Int? = nil,
        selectionRestored: Bool? = nil,
        pressedOperation: Bool = false,
        priorUnread: Bool = false,
        reason: String
    ) async -> ChannelResult {
        var extras: [String: Any] = [
            "operation": operation,
            "channel": "MCU",
            "track": track,
            "strip": strip,
            "write_attempted": pressedOperation,
            "selection_probe_attempted": selectionProbeAttempted,
            "observed_selected_track": observedSelectedTrack.map { $0 as Any } ?? NSNull(),
        ]
        if priorUnread { extras["selection_before_unread"] = Self.selectionUnreadReason }
        if let selectionBefore { extras["selection_before"] = selectionBefore }
        if let selectionRestored { extras["selection_restored"] = selectionRestored }
        for (key, value) in await mcuConnectionExtras() { extras[key] = value }
        let hint = pressedOperation
            ? "\(operation) pressed Select: \(reason). Selection restored: \(selectionRestored == true)."
            : "\(operation) sent no strip toggle: \(reason). Another channel may still set it."
        let message = HonestContract.encodeStateC(error: .bankWalkUnverified, hint: hint, extras: extras)
        return pressedOperation ? .error(message) : .notSent(message)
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
    /// home again. After a mismatch, allow recovery only through AX or a new left-edge proof.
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

        bankPositionUntrusted = true
        if await restoreViaAX(0) {
            currentBank = Self.bankIndexRange.lowerBound
            windowOffsetUnaligned = false
            bankPositionUntrusted = false
            if originalTrack == 0 { return true }
            if await restoreSelectionWithMCU(track: originalTrack, operation: operation) { return true }
            bankPositionUntrusted = true
        }

        if originalTrack != 0, await restoreViaAX(originalTrack) { return true }
        if await axReadback?.readSelectedTrack() == originalTrack { return true }
        // AX can refuse both selections. A new end-stop observation is then mandatory,
        // even if the same misleading cell is still visible.
        guard await restoreSelectionWithMCU(track: originalTrack, operation: operation, recovering: true)
        else { return false }
        bankPositionUntrusted = false
        return true
    }

    // Keep the first AX refusal for the duration of this bank lock, including any MCU recovery.
    private var restorationRefusal: String?

    private func restoreViaAX(_ track: Int) async -> Bool {
        guard let select = axReadback?.selectTrack else { return false }
        let result = await select(track)
        guard channelResultIsVerified(result) else {
            if restorationRefusal == nil { restorationRefusal = result.message }
            return false
        }
        return await pollSelectedTrack(track)
    }

    /// The AX fallback already did the selection. Reuse that witnessed anchor,
    /// without an extra Select probe or another bank walk on a small project.
    func observeAXBankZero() async {
        guard bankPositionUntrusted else { return }
        _ = await withBankExclusion {
            guard bankPositionUntrusted, await axReadback?.readSelectedTrack() == 0 else { return .notSent("") }
            currentBank = Self.bankIndexRange.lowerBound
            windowOffsetUnaligned = false
            bankPositionUntrusted = false
            return .success("")
        }
    }

    private func restoreSelectionWithMCU(track: Int, operation: String, recovering: Bool = false) async -> Bool {
        let restored = await bankedStripWrite(
            targetTrack: track,
            operation: "\(operation).restore_selection", recovering: recovering
        ) { strip in
            guard await self.pressButton(.select, strip: strip), await self.pollSelectedTrack(track) else {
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
        extras["mode_before"] = observedMode?.rawValue ?? NSNull()
        extras["menu_closed"] = true
        if let stop = OperationTraceContext.automationInterruption {
            extras["observed_mode"] = observedMode?.rawValue ?? NSNull()
            return AutomationRefusal.result(stop, fields: extras)
        }
        if observedMode == requestedMode {
            extras["observed_mode"] = observedMode?.rawValue
            extras["write_attempted"] = false
            return .success(HonestContract.encodeStateA(extras: extras))
        }

        return await withBanking(targetTrack: track, operation: operation) { strip, bound in
            if let stop = OperationTraceContext.automationInterruption {
                extras["observed_mode"] = await self.axReadback?.readAutomationMode(track)?.rawValue ?? NSNull()
                return AutomationRefusal.result(stop, fields: extras)
            }
            if !bound, !(await self.pressButton(.select, strip: strip)) {
                return Self.admissionRefusal(operation: operation, track: track)
            }
            extras["selection_write_attempted"] = true
            var observedSelectedTrack: Int?
            if let axReadback = self.axReadback {
                for attempt in 0..<10 {
                    observedSelectedTrack = await axReadback.readSelectedTrack()
                    if observedSelectedTrack == track || OperationTraceContext.automationInterruption != nil { break }
                    if attempt < 9 { try? await Task.sleep(nanoseconds: 50_000_000) }
                }
            }
            extras["write_attempted"] = true
            extras["automation_write_attempted"] = false
            if let observedSelectedTrack {
                extras["observed_selected_track"] = observedSelectedTrack
            }
            if let stop = OperationTraceContext.automationInterruption {
                extras["observed_mode"] = await self.axReadback?.readAutomationMode(track)?.rawValue ?? NSNull()
                return AutomationRefusal.result(stop, fields: extras)
            }
            guard observedSelectedTrack == track, ControlSelection.probe?.landed(track) != false else {
                return .success(HonestContract.encodeStateB(
                    reason: observedSelectedTrack == nil ? .readbackUnavailable : .readbackMismatch,
                    extras: extras
                ))
            }

            guard await self.pressButton(function, automationChange: true) else {
                extras["observed_mode"] = await self.axReadback?.readAutomationMode(track)?.rawValue ?? NSNull()
                return AutomationRefusal.result(OperationTraceContext.automationInterruption ?? .gateLost, fields: extras)
            }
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
        #if DEBUG
        LanguageTrace.compared("control surface display")
        #endif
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
            restorationRefusal = nil
            isBanking = false
            if !bankingQueue.isEmpty {
                bankingQueue.removeFirst().resume()
            }
        }
        let result = await body()
        return result.reportingAXRefusal(restorationRefusal)
    }

    /// Test-only observation: how many callers are parked waiting for `withBankExclusion`. A test
    /// that holds the lock open needs to know a second caller reached it without reading a clock.
    var bankExclusionWaiterCount: Int { bankingQueue.count }

    /// One leg of a bank walk: the presses sent, how many of them moved, and the upper row after
    /// each press. On the outward leg `banksMoved` counts only full eight-strip steps, and
    /// `shortStepMoved` says the stopping step did move the window, possibly by fewer than eight.
    private struct BankWalkLeg {
        var pressesSent = 0
        var soughtNewOrigin = false
        var restoredOrigin: Bool?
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
            if requireFullShift && !ChannelRouter.mcuUsePermitted { break }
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
    /// A counted walk with a known starting row verifies restoration against that row.
    private func bankWalkExtras(requested: Int, out: BankWalkLeg, back: BankWalkLeg) -> [String: Any] {
        [
            "bank_presses_sent": out.pressesSent + back.pressesSent,
            "banks_moved": out.banksMoved,
            "banks_requested": requested,
            "bank_restored": back.restoredOrigin ?? (!out.soughtNewOrigin && back.banksMoved == out.windowMoves),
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
    /// write refuses. Even a same-bank write needs a fresh LCD identity or a counted walk
    /// from a witnessed left edge. The counter alone is never a strip binding.
    /// - a bank-right step that may have moved fewer than eight strips is probed
    ///   (`probeAmbiguousRightStep`) and the walk continues only when the probe proves it full;
    /// - a step that did not move, or moved but may have moved fewer than eight strips and was not
    ///   proved full, stops the walk, the strip is NOT pressed, every step that moved the window is walked back, and the
    ///   answer is State C `bank_walk_unverified`, sent as `notSent`, so the router moves on;
    /// - after the write, a walk-home step that did not move stops the walk home; the write's own
    ///   reply stands and carries `bank_restored: false`.
    private func withBanking(
        targetTrack: Int,
        operation: String,
        stripWrite: @escaping (Int, Bool) async -> ChannelResult
    ) async -> ChannelResult {
        if let refusal = Self.bankTargetOutOfRange(targetTrack) { return refusal }
        return await withBankExclusion {
            if self.selectBinding != nil {
                return await self.bankedControlWrite(track: targetTrack, operation: operation, write: stripWrite)
            }
            let original = await self.axReadback?.readSelectedTrack()
            let result = await bankedStripWrite(targetTrack: targetTrack, operation: operation) { await stripWrite($0, false) }
            guard var receipt = decodedJSONObject(result.message),
                  receipt["selection_write_attempted"] as? Bool == true else { return result }
            guard let original else {
                receipt["selection_before_unread"] = Self.selectionUnreadReason
                return result.with(message: HonestContract.jsonString(receipt))
            }
            guard receipt["observed_selected_track"] as? Int != targetTrack else { return result }
            receipt["selection_before"] = original
            receipt["selection_restored"] = await self.restoreStripProbeSelection(
                originalTrack: original, operation: operation, bankWasBound: false)
            return result.with(message: HonestContract.jsonString(receipt))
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

    private static func windowMatches(_ row: String, start: Int, names: [Int: String]) -> Bool {
        guard pluginWindow(row), names[start] != nil else { return false }
        for (i, cell) in bankWindowStrips(row).enumerated() {
            guard let name = names[start + i] else { break } // output and master strips may follow
            guard MCULCDIdentity.cellCanShow(cell, name: MCULCDIdentity.lcdProjection(name)) else { return false }
        }
        return true
    }

    /// A silent press is never an end stop. Require two complete, identical windows across
    /// a left press, and reject an identical neighbouring bank masquerading as the first.
    private func seekLeftEdge(names: [Int: String], leg: inout BankWalkLeg) async -> Bool {
        for _ in 0...Self.bankIndexRange.count {
            guard ChannelRouter.mcuUsePermitted else { return false }
            let before = await cache.mcuUpperRowSnapshot()
            let previous = stripLCD.text(0..<56)
            let step = await bankStep(.bankLeft, from: before)
            leg.pressesSent += 1
            leg.stepWindows.append(step.window)
            if step.moved { currentBank = max(0, currentBank - 1) }
            if !step.redrew || !step.unchanged || previous != step.window { leg.soughtNewOrigin = true }
            guard step.redrew, Self.pluginWindow(step.window), stripLCD.text(0..<56) == step.window else { return false }
            guard step.unchanged, previous == step.window else { continue }
            let matches = stride(from: 0, to: names.count, by: 8).filter {
                Self.windowMatches(step.window, start: $0, names: names)
            }
            // An identical redraw can hide a physical move between matching banks.
            if matches.count > 1 { bankPositionUntrusted = true }
            guard matches == [0] else { return false }
            currentBank = 0
            windowOffsetUnaligned = false
            return true
        }
        return false
    }

    private func stripMatches(_ track: Int, names: [Int: String], counted: Bool) -> Bool {
        guard !feedbackIngressSnapshot().overflowed, let row = stripLCD.text(0..<56),
              Self.pluginWindow(row), let name = names[track] else { return false }
        let strip = track % 8
        if counted { return Self.windowMatches(row, start: track - strip, names: names) }
        return Self.uniquePluginCell(row, strip: strip, name: name, others: names.compactMap {
            $0.key == track ? nil : $0.value
        })
    }

    /// `withBanking`'s walk, write and walk home, for a caller that already holds
    /// `withBankExclusion` — `executeStripButtonSet` takes the lock itself so its state read and
    /// no-op decision sit under the same acquisition as its press (#1020). Acquiring nothing, it
    /// cannot wait for itself.
    private func bankedStripWrite(
        targetTrack: Int,
        operation: String,
        recovering: Bool = false,
        physicalNames: [Int: String]? = nil,
        stripWrite: (Int) async -> ChannelResult
    ) async -> ChannelResult {
        if let refusal = Self.bankTargetOutOfRange(targetTrack) { return refusal }
        let targetBank = targetTrack / 8
        let strip = targetTrack % 8

        // Decided under the lock: read outside it, `currentBank` can be the bank a suspended
        // `executeBank` walk has already left.
        if bankPositionUntrusted && !recovering {
            return await bankWalkRefusal(
                operation: operation, track: targetTrack, strip: strip,
                requested: abs(targetBank - currentBank), out: BankWalkLeg(), back: BankWalkLeg(),
                reason: "the strip bank is untrusted after a binding mismatch and track zero has not "
                    + "been verified as an AX anchor; nothing was sent"
            )
        }
        if !recovering, windowOffsetUnaligned, currentBank != Self.bankIndexRange.lowerBound {
            return await bankWalkRefusal(
                operation: operation, track: targetTrack, strip: strip,
                requested: abs(targetBank - currentBank), out: BankWalkLeg(), back: BankWalkLeg(),
                reason: "an earlier bank move left the MCU window where Logic stopped the last bank "
                    + "at the last strip, so its offset is not a multiple of eight and no strip index "
                    + "names a known track; nothing was sent. Move the bank left to its end with "
                    + "mixer.bank (the step that redraws unchanged) to clear this"
            )
        }
        guard let names = physicalNames ?? stripNames(), let name = names[targetTrack], !name.isEmpty,
              names.keys.allSatisfy({ (0..<names.count).contains($0) }) else {
            return await bankWalkRefusal(operation: operation, track: targetTrack, strip: strip,
                requested: abs(targetBank - currentBank), out: BankWalkLeg(), back: BankWalkLeg(),
                reason: "the track names could not be read")
        }
        let projected = MCULCDIdentity.lcdProjection(name)
        let duplicate = names.contains(where: {
            $0.key != targetTrack && MCULCDIdentity.cellCanShow(String(projected.prefix(6)),
                name: MCULCDIdentity.lcdProjection($0.value))
        })
        var anchor = BankWalkLeg()
        let originMatches = stripLCD.text(0..<56).map {
            Self.windowMatches($0, start: currentBank * 8, names: names)
        } ?? false
        let counted = recovering || duplicate || (targetBank == currentBank
            ? !stripMatches(targetTrack, names: names, counted: false) : !originMatches)
        if !counted, targetBank == currentBank { return await stripWrite(strip) }

        // Seeking zero changes the base for counting, not the user's return destination.
        let savedBank = currentBank
        let savedRow = counted && originMatches && !recovering && !windowOffsetUnaligned
            ? stripLCD.text(0..<56) : nil
        func returnToOrigin(from position: Int, row: String) async -> BankWalkLeg {
            let delta = savedBank - position
            var back = await walkBank(delta > 0 ? .bankRight : .bankLeft,
                                      steps: abs(delta), requireFullShift: false)
            currentBank = position + (delta > 0 ? back.banksMoved : -back.banksMoved)
            back.restoredOrigin = currentBank == savedBank && stripLCD.text(0..<56) == row
            return back
        }
        if counted, !(await seekLeftEdge(names: names, leg: &anchor)) {
            var back = BankWalkLeg()
            if bankPositionUntrusted {
                back.restoredOrigin = false
            } else if let savedRow {
                back = await returnToOrigin(from: currentBank, row: savedRow)
            }
            return await bankWalkRefusal(operation: operation, track: targetTrack, strip: strip,
                requested: targetBank, out: anchor, back: back,
                reason: "no fresh, unambiguous left-edge LCD redraw")
        }

        let origin = currentBank
        let requested = abs(targetBank - origin)
        let sign = targetBank > origin ? 1 : -1
        let outward: MCUProtocol.ButtonFunction = sign > 0 ? .bankRight : .bankLeft
        let homeward: MCUProtocol.ButtonFunction = sign > 0 ? .bankLeft : .bankRight

        func walkHome(_ out: BankWalkLeg) async -> BankWalkLeg {
            if let savedRow {
                let back = await returnToOrigin(from: origin + sign * out.windowMoves, row: savedRow)
                if out.shortStepMoved, back.banksMoved == 0 { windowOffsetUnaligned = true }
                return back
            }
            let back = await walkBank(homeward, steps: out.windowMoves, requireFullShift: false)
            settleBankBookkeeping(origin: origin, sign: sign, out: out, back: back)
            return back
        }

        var out = await walkBank(outward, steps: requested, requireFullShift: true)
        out.soughtNewOrigin = anchor.soughtNewOrigin
        out.pressesSent += anchor.pressesSent
        out.stepWindows = anchor.stepWindows + out.stepWindows
        guard out.banksMoved == requested else {
            let back = await walkHome(out)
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

        guard physicalNames != nil || stripNames() == names, stripMatches(targetTrack, names: names, counted: counted) else {
            let back = await walkHome(out)
            return await bankWalkRefusal(operation: operation, track: targetTrack, strip: strip,
                requested: requested, out: out, back: back, reason: "the final LCD does not identify the track")
        }
        let result = await stripWrite(strip)

        let back = await walkHome(out)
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
        if let restored = back.restoredOrigin {
            home = restored ? "The starting LCD window was restored." : "The starting LCD window could not be confirmed."
        } else if out.soughtNewOrigin {
            home = "The starting bank could not be verified or restored."
        } else if out.windowMoves == 0 {
            home = "No bank step moved, so there was nothing to walk back."
        } else if back.banksMoved == out.windowMoves {
            home = "The \(out.windowMoves) bank step(s) that moved were walked back."
        } else {
            home = "Walking back, \(back.banksMoved) of \(out.windowMoves) step(s) moved, so the MCU window "
                + "may not be where it was; bank_bookkeeping_after is the bank the verified steps reached."
        }
        let hint = "\(operation): strip \(strip) was not pressed for track \(track): \(reason). \(home) "
            + "Another channel may still do it."
        return .notSent(HonestContract.encodeStateC(error: .bankWalkUnverified, hint: hint, extras: extras))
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
            if cc == 0x4A || cc == 0x4B {
                let code = value & 0x3F
                assignment[cc == 0x4B ? 0 : 1] = String(UnicodeScalar(code < 32 ? code + 64 : code))
                    + (value & 0x40 != 0 ? "." : "")
                assignmentWrites &+= 1
            }
            if let ring = MCUProtocol.decodeVPotLEDRing(cc: cc, value: value) {
                rings[ring.strip] = value & 15 <= 11 ? ring : nil
            }
        case .pitchBend(let strip, let raw) where strip < 8:
            motors[Int(strip)] = raw <= 16383 ? (Int(raw), ContinuousClock.now) : nil
        case .noteOn(_, let note, let velocity):
            recordLED(note: note, on: velocity > 0)
        case .noteOff(_, let note, _):
            recordLED(note: note, on: false)
        default:
            break
        }
    }

    private func recordLED(note: UInt8, on: Bool) {
        if (0x18...0x1F).contains(note) {
            let strip = Int(note - 0x18)
            if on { selectLights[strip] &+= 1 }
            if on { selectedStrips.insert(strip) } else { selectedStrips.remove(strip) }
        }
        if note == 0x32 { flipped = on }
        if note == 0x64 { zoomLit = on }
        if note == 0x2A || (on && (0x28...0x2D).contains(note)) { panAssigned = note == 0x2A && on }
        // SMPTE / BEATS LEDs (0x71 / 0x72) say which mode the time display is in.
        switch note {
        case 0x71: if on { timeDisplay.mode = .smpte } else if timeDisplay.mode == .smpte { timeDisplay.mode = nil }
        case 0x72: if on { timeDisplay.mode = .beats } else if timeDisplay.mode == .beats { timeDisplay.mode = nil }
        default: transportLEDs.apply(note: note, on: on)
        }
    }

    fileprivate func resetSurfaceReadback() {
        motors.removeAll()
        rings.removeAll()
        selectedStrips.removeAll()
        panAssigned = false
        flipped = nil
        zoomLit = false
        assignment = [nil, nil]
        stripLCD = PluginRedraw()
        redraw = nil
        timeDisplay = MCUTimeDisplay()
        transportLEDs = MCUTransportLEDs()
    }

    // MARK: Cycle / Click with the LED read before and after

    /// `toggle_cycle` / `toggle_metronome`: the LED Logic lit for the button is read before the
    /// press and polled after it. A flip is State A from the surface itself. With a cold LED (never
    /// drawn since this connection started) the press needs the dispatcher's own reading before it
    /// (`stateKnown`), and that reading decides afterwards too; with neither, nothing is pressed.
    fileprivate func sendToggle(_ command: MCUProtocol.TransportCommand, stateKnown: Bool) async -> ChannelResult {
        let before = transportLEDs.state(for: command)
        guard before != nil || stateKnown else {
            return .notSent(HonestContract.encodeStateC(
                error: .readbackUnavailable,
                hint: "The state of \(command) could not be read before the press, so nothing was pressed.",
                extras: ["function": "transport", "command": "\(command)", "mcu_press_sent": false, "write_attempted": false]
            ))
        }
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
        let message = HonestContract.encodeStateC(
            error: error, hint: "transport.goto_position via MMC locate: " + hint, extras: all
        )
        return writeAttempted ? .error(message) : .notSent(message)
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
