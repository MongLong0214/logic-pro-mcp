import CoreMIDI
import Foundation
import MCP

/// Returns `MIDIReceived`'s status, so a send that CoreMIDI refused is not reported as sent (#1692).
@discardableResult
private func emitMIDIPacket(to source: MIDIEndpointRef, bytes: [UInt8]) -> OSStatus {
    let bufferSize = max(MemoryLayout<MIDIPacketList>.size, MemoryLayout<MIDIPacketList>.size + bytes.count)
    var buffer = [UInt8](repeating: 0, count: bufferSize)
    return buffer.withUnsafeMutableBytes { rawBuf in
        let packetList = rawBuf.baseAddress!.assumingMemoryBound(to: MIDIPacketList.self)
        var pkt = MIDIPacketListInit(packetList)
        bytes.withUnsafeBufferPointer { dataBuf in
            guard let base = dataBuf.baseAddress else { return }
            pkt = MIDIPacketListAdd(packetList, bufferSize, pkt, 0, bytes.count, base)
        }
        return MIDIReceived(source, packetList)
    }
}


struct ServerCompositionSnapshot: Sendable, Equatable {
    let channelIDs: [ChannelID]
    let toolNames: [String]
    let resourceURIs: [String]
    let templateURIs: [String]
    let startupBanner: String
}

enum ServerCatalog {
    static let tools: [Tool] = [
        toolWithOutputSchema(TransportDispatcher.tool, outputSchema: honestContractOutputSchema()),
        toolWithOutputSchema(TrackDispatcher.tool, outputSchema: honestContractOutputSchema()),
        toolWithOutputSchema(MixerDispatcher.tool, outputSchema: honestContractOutputSchema()),
        toolWithOutputSchema(MIDIDispatcher.tool, outputSchema: honestContractOutputSchema()),
        toolWithOutputSchema(EditDispatcher.tool, outputSchema: honestContractOutputSchema()),
        toolWithOutputSchema(NavigateDispatcher.tool, outputSchema: honestContractOutputSchema()),
        toolWithOutputSchema(ProjectDispatcher.tool, outputSchema: honestContractOutputSchema()),
        toolWithOutputSchema(AudioDispatcher.tool, outputSchema: genericObjectOutputSchema()),
        toolWithOutputSchema(SystemDispatcher.tool, outputSchema: genericObjectOutputSchema()),
        toolWithOutputSchema(PluginsDispatcher.tool, outputSchema: honestContractOutputSchema()),
    ].map { CommandSchemaProjection.annotated($0) }

    /// O(1) membership set for the registered tool names — used by the
    /// protocol-boundary validation to reject an unknown `tools/call` name.
    static let toolNames: Set<String> = Set(tools.map(\.name))

    static func startupBanner(channelCount: Int) -> String {
        "Starting \(ServerConfig.serverName) v\(ServerConfig.serverVersion) — \(tools.count) tools, \(ResourceProvider.resources.count) resources, \(channelCount) channels"
    }

    static func snapshot(channelIDs: [ChannelID]) -> ServerCompositionSnapshot {
        ServerCompositionSnapshot(
            channelIDs: channelIDs,
            toolNames: tools.map(\.name),
            resourceURIs: ResourceProvider.resources.map(\.uri),
            templateURIs: ResourceProvider.templates.map(\.uriTemplate),
            startupBanner: startupBanner(channelCount: channelIDs.count)
        )
    }
}

struct LogicProServerHandlers: Sendable {
    let listTools: @Sendable (ListTools.Parameters) async -> ListTools.Result
    let callTool: @Sendable (CallTool.Parameters) async -> CallTool.Result
    let listResources: @Sendable (ListResources.Parameters) async -> ListResources.Result
    let readResource: @Sendable (ReadResource.Parameters) async throws -> ReadResource.Result
    let listResourceTemplates: @Sendable (ListResourceTemplates.Parameters) async -> ListResourceTemplates.Result
}

struct LogicProServerRuntimeOverrides: @unchecked Sendable {
    var cleanupStartupArtifacts: (@Sendable () -> Void)?
    var startPorts: (@Sendable () async throws -> Void)?
    var registerChannels: (@Sendable () async -> Void)?
    var startChannels: (@Sendable () async -> ChannelRouter.StartReport)?
    var startPoller: (@Sendable () async -> Void)?
    var registerHandlers: (@Sendable () async -> Void)?
    var serve: (@Sendable (StartupReadiness) async throws -> Void)?
    var stopPoller: (@Sendable () async -> Void)?
    var stopChannels: (@Sendable () async -> Void)?
    var stopPorts: (@Sendable () async -> Void)?
    /// Replaces the stdio transport of the production `serve` path, so a test can drive that path.
    var makeTransport: (@Sendable () -> any Transport)?
}

/// Whether hardware/channel bring-up has finished, so a tool call can wait for it (#1911).
///
/// `initialize` and `tools/list` never consult this: the server answers them before the MIDI
/// ports, channels and poller are up. A tool call waits for one outcome, bounded by its own
/// timeout, and gets an honest refusal when bring-up failed or has not finished in time.
final class StartupReadiness: @unchecked Sendable {
    enum State: Equatable, Sendable {
        case pending
        case reserved
        case ready
        case failed(String)
    }

    private let lock = NSLock()
    private var state: State = .pending
    private var closed = false
    private var waiters: [UUID: CheckedContinuation<State, Never>] = [:]

    private var usage: LogicUseLock?
    private var activeReference: FileHandle?
    private var launch: (@Sendable () async -> Void)?
    private var task: Task<Void, Never>?

    func arm(usage: LogicUseLock? = nil, _ work: @escaping @Sendable () async -> Void) {
        lock.withLock {
            if !closed && state == .pending {
                self.usage = usage
                launch = work
            }
        }
    }

    /// Serialize the first request with teardown. Disarming an idle plan breaks
    /// the reference back to the plan without ever starting a task.
    func disarm() -> Task<Void, Never>? {
        lock.withLock {
            launch = nil
            return task
        }
    }

    private func startIfNeeded() -> Bool {
        lock.withLock {
            guard !closed, task == nil, let work = launch else { return true }
            guard usage?.canStart() != false else { return false }
            activeReference = usage?.activeReference()
            launch = nil
            task = Task { await BringUpExecutor.run(work) }
            return true
        }
    }

    var current: State {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    /// True once shutdown has begun; bring-up must undo whatever step it just finished.
    var isClosed: Bool {
        lock.lock(); defer { lock.unlock() }
        return closed
    }

    func markReady() { resolve(.ready) }
    func fail(_ reason: String) { resolve(.failed(reason)) }

    /// Shutdown has begun. A bring-up still in progress stops at its next step.
    func close() {
        resolve(.failed("the server is shutting down"), closing: true)
    }

    private func resolve(_ outcome: State, closing: Bool = false) {
        lock.lock()
        if closing { closed = true; launch = nil }
        guard state == .pending else { lock.unlock(); return }
        state = outcome
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for continuation in pending.values { continuation.resume(returning: outcome) }
    }

    /// Reservation time counts against the same budget as bring-up. A
    /// reservation timeout belongs to this waiter only and leaves launch armed.
    func wait(timeout seconds: Double) async -> State {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !startIfNeeded() {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return .reserved }
            try? await Task.sleep(until: min(deadline, ContinuousClock.now.advanced(by: .milliseconds(100))),
                                  clock: .continuous)
            guard ContinuousClock.now < deadline else { return .reserved }
        }
        let id = UUID()
        return await withCheckedContinuation { continuation in
            lock.lock()
            guard state == .pending else {
                let outcome = state
                lock.unlock()
                continuation.resume(returning: outcome)
                return
            }
            waiters[id] = continuation
            lock.unlock()
            // Install the waiter before scheduling even a zero-length timeout.
            DispatchQueue.global().asyncAfter(deadline: .now() + LogicProServer.secondsFromNow(until: deadline)) { [weak self] in
                self?.expire(id)
            }
        }
    }

    private func expire(_ id: UUID) {
        lock.lock()
        let continuation = waiters.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(returning: .pending)
    }
}

/// Runs hardware bring-up off the Swift concurrency pool (#1911).
///
/// Bring-up blocks threads: CoreMIDI client and endpoint creation (behind a semaphore in
/// `VirtualMIDIEndpointIdentity`), a slow MIDI server, and the OSC surface's subprocess probe.
/// On a runner with few cores those blocked threads could be the whole cooperative pool, and then
/// nothing answers `initialize`. A task executor preference sends the bring-up task, and the default
/// actors it calls into while it runs, to one dedicated serial queue instead.
@available(macOS 15.0, *)
final class BringUpTaskExecutor: TaskExecutor, @unchecked Sendable {
    static let shared = BringUpTaskExecutor()
    private let queue = DispatchQueue(label: "logic-pro-mcp.bring-up", qos: .userInitiated)

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = asUnownedTaskExecutor()
        queue.async { job.runSynchronously(on: executor) }
    }
}

enum BringUpExecutor {
    /// On macOS 14 (no task executors) bring-up stays on the shared pool, as before.
    static func run(_ work: @Sendable () async -> Void) async {
        if #available(macOS 15.0, *) {
            await withTaskExecutorPreference(BringUpTaskExecutor.shared) { await work() }
        } else {
            await work()
        }
    }
}

/// Internal lifecycle plan run by the server startup path.
///
/// #1911: the protocol is served first. MIDI ports, channels and the poller come up in the
/// background on first use and report through `readiness`; `initialize` and `tools/list` never wait on them.
/// The plan is retained until demand or shutdown, whichever comes first.
struct ServerRuntimePlan: @unchecked Sendable {
    let startPorts: () async throws -> Void
    let registerChannels: () async -> Void
    let startChannels: () async -> ChannelRouter.StartReport
    let startPoller: () async -> Void
    let registerHandlers: () async -> Void
    let serve: (StartupReadiness) async throws -> Void
    let stopPoller: () async -> Void
    let stopChannels: () async -> Void
    let stopPorts: () async -> Void
    let startupError: ([ChannelID: String]) -> Error
    var readiness = StartupReadiness()
    var usage: LogicUseLock? = nil

    func run() async throws {
        await registerHandlers()
        let plan = self
        readiness.arm(usage: usage) { await plan.bringUp() }
        do {
            try await serve(readiness)
        } catch {
            await shutDown()
            throw error
        }
        await shutDown()
    }

    /// Ports, then channels, then the poller. A failure is reported to tool calls through
    /// `readiness` instead of ending the process, so a client still gets an answer that says why.
    func bringUp() async {
        guard !readiness.isClosed else { return }
        do {
            try await startPorts()
        } catch {
            let reason = "MIDI port start-up failed: \(error)"
            Log.error(reason, subsystem: "server")
            readiness.fail(reason)
            return
        }
        if readiness.isClosed { await stopPorts(); return }
        await registerChannels()
        if readiness.isClosed { await stopPorts(); return }

        let startReport = await startChannels()
        if startReport.hasDegraded {
            let summary = startReport.degraded
                .sorted { $0.key.rawValue < $1.key.rawValue }
                .map { "\($0.key.rawValue): \($0.value)" }
                .joined(separator: "; ")
            Log.warn("Starting in degraded mode — \(summary)", subsystem: "server")
        }
        if startReport.hasFailures {
            await stopChannels()
            await stopPorts()
            let error = startupError(startReport.failures)
            Log.error("\(error)", subsystem: "server")
            readiness.fail("\(error)")
            return
        }
        if readiness.isClosed { await stopChannels(); await stopPorts(); return }

        await startPoller()
        if readiness.isClosed { await stopPoller(); await stopChannels(); await stopPorts(); return }
        readiness.markReady()
    }

    /// Only when serve returns. This bounds the readiness wait, not the actor stops below.
    /// Production stdio parks in serve and DisconnectShutdown bounds stop() independently.
    static let shutdownGrace: Double = 2

    private func shutDown() async {
        guard let bringUp = readiness.disarm() else { readiness.close(); return }
        if readiness.current == .pending { _ = await readiness.wait(timeout: Self.shutdownGrace) }
        readiness.close()
        bringUp.cancel()
        await stopPoller()
        await stopChannels()
        await stopPorts()
    }
}

final class LogicMutationGate: @unchecked Sendable {
    enum ReclaimPolicy: Equatable, Sendable {
        case automatic
        case releaseOnly
    }

    /// Opaque claim returned by `tryAcquire` and required by `release`. The
    /// `epoch` makes release idempotent and reclaim-safe: a holder that was
    /// reclaimed for staleness cannot release a successor that happens to share
    /// the same operation name.
    struct Claim: Equatable, Sendable {
        fileprivate let epoch: UInt64
        let operation: String
    }

    struct ContentionSnapshot: Equatable, Sendable {
        let operation: String
        let timedOutReclaimAfter: TimeInterval?
    }

    enum Acquisition: Equatable, Sendable {
        case acquired(Claim)
        case contended(ContentionSnapshot)
    }

    private let lock = NSLock()
    private var activeOperation: String?
    private var acquiredAt: Date?
    /// Set when the command deadline abandons the current holder (#201). A
    /// timed-out holder is reclaimable after the much shorter `timedOutReclaimGrace`
    /// rather than the blanket `staleHolderTTL`, so one hung transport/track op
    /// cannot pin the entire write surface for minutes.
    private var timedOutAt: Date?
    private var activeReclaimPolicy: ReclaimPolicy = .automatic
    private var epoch: UInt64 = 0

    /// Staleness safety valve. The #112 deadline frees the stdio loop on a hang,
    /// but the gate is released only when the (possibly wedged) detached work
    /// finally returns. If a mutating op's work never returns — every per-call
    /// timeout (AX messaging 2.5s, `BoundedProcessRunner`) bounds this in
    /// practice, but a future unbounded path could not — the gate would stay
    /// held forever and lock out every mutation server-wide. A holder older than
    /// this TTL is reclaimed so the server always recovers. Set far above the
    /// longest command deadline so a healthy long-running op never trips it.
    private let staleHolderTTL: TimeInterval

    /// #201: once the command deadline has ABANDONED a mutating op, the server
    /// already gave up on it — holding the gate for the full `staleHolderTTL`
    /// (minutes) needlessly locks out every other mutation. After the deadline
    /// marks the holder timed-out, the gate is reclaimable after this short
    /// grace, set comfortably above the worst-case single blocked AX call
    /// (≈2.5s) so the abandoned work has unwound before a successor proceeds.
    private let timedOutReclaimGrace: TimeInterval

    init(staleHolderTTL: TimeInterval = 360, timedOutReclaimGrace: TimeInterval = 15) {
        self.staleHolderTTL = staleHolderTTL
        self.timedOutReclaimGrace = timedOutReclaimGrace
    }

    /// Whether a mutating operation holds the gate AND is still entitled to it.
    ///
    /// Read-only and advisory: it keeps the background AX poller OUT of Logic's accessibility
    /// surface while a foreground operation is driving it. Deliberately NOT a synchronisation
    /// primitive — a caller that needs exclusion still calls `tryAcquire`, and a mutation can
    /// acquire the moment after this returns false.
    ///
    /// "Still entitled" is the half that matters, and the first version of this did not have it.
    /// `activeOperation != nil` stays true for a holder the command deadline already ABANDONED —
    /// a state this product reaches routinely, since a timed-out operation's envelope says
    /// `mutation_gate: reclaimable_after_grace`. Reclamation happens inside `tryAcquire`, so if no
    /// later mutation ever asks, nothing clears it: the poller would then skip every scheduled
    /// cycle indefinitely and the cache would go stale with no error anywhere. Reusing the same
    /// reclaimability rule means the poller resumes exactly when a successor would be allowed in.
    func isHeldByEntitledHolder(now: Date = Date()) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard activeOperation != nil, acquiredAt != nil else { return false }
        return !isReclaimableLocked(now: now)
    }

    /// The operation that holds the gate and is still entitled to it, or nil. Same rule as
    /// `isHeldByEntitledHolder`; used by the client-disconnect shutdown to let a write that is
    /// already under way reach its end before the process exits (#1565).
    func entitledHolderOperation(now: Date = Date()) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard activeOperation != nil, acquiredAt != nil, !isReclaimableLocked(now: now) else { return nil }
        return activeOperation
    }

    /// Whether the current holder could be taken from. Callers must hold `lock`.
    ///
    /// One rule, read by `tryAcquire` and by `isHeldByEntitledHolder`, so the poller cannot resume
    /// on a different definition of "abandoned" than the one that actually lets a successor in.
    private func isReclaimableLocked(now: Date) -> Bool {
        guard activeOperation != nil, let since = acquiredAt else { return true }
        if let timedOutAt, now.timeIntervalSince(timedOutAt) >= timedOutReclaimGrace { return true }
        if activeReclaimPolicy == .releaseOnly { return false }
        return now.timeIntervalSince(since) >= staleHolderTTL
    }

    /// Acquire the gate or return the exact holder that refused the request.
    /// Both outcomes are decided under the same lock so a release or successor
    /// cannot replace the holder between refusal and its retry metadata.
    func acquire(
        operation: String,
        now: Date = Date(),
        reclaimPolicy: ReclaimPolicy = .automatic
    ) -> Acquisition {
        lock.lock()
        defer { lock.unlock() }
        if let active = activeOperation, let since = acquiredAt {
            // #412: the grace-reclaim branch is checked BEFORE the blanket
            // `.releaseOnly` bail so a force-timed-out `.releaseOnly` saga claim
            // becomes reclaimable — but ONLY after the 15s grace, and ONLY once
            // force-marked (an un-marked `.releaseOnly` claim has no `timedOutAt`,
            // so it still never reclaims mid-saga). This applies to both an
            // automatic timed-out holder (#201) and a force-marked saga claim.
            if let timedOutAt, now.timeIntervalSince(timedOutAt) >= timedOutReclaimGrace {
                Log.warn(
                    "Reclaiming timed-out mutation gate from \(active) (grace \(Int(timedOutReclaimGrace))s elapsed) — prior op was abandoned by the command/lifecycle deadline",
                    subsystem: "server"
                )
            } else if activeReclaimPolicy == .releaseOnly {
                return .contended(contentionSnapshotLocked(operation: active, now: now))
            } else if now.timeIntervalSince(since) >= staleHolderTTL {
                Log.warn(
                    "Reclaiming stale mutation gate from \(active) held \(Int(now.timeIntervalSince(since)))s (TTL \(Int(staleHolderTTL))s) — prior op may still be wedged",
                    subsystem: "server"
                )
            } else {
                return .contended(contentionSnapshotLocked(operation: active, now: now))
            }
        }
        epoch &+= 1
        activeOperation = operation
        acquiredAt = now
        timedOutAt = nil
        activeReclaimPolicy = reclaimPolicy
        return .acquired(Claim(epoch: epoch, operation: operation))
    }

    func tryAcquire(
        operation: String,
        now: Date = Date(),
        reclaimPolicy: ReclaimPolicy = .automatic
    ) -> Claim? {
        guard case .acquired(let claim) = acquire(
            operation: operation,
            now: now,
            reclaimPolicy: reclaimPolicy
        ) else { return nil }
        return claim
    }

    /// Mark the current holder (if `claim` still owns the gate) as abandoned by
    /// the command deadline, starting the short `timedOutReclaimGrace` window.
    /// Epoch-guarded so a late mark from an abandoned op cannot affect a
    /// successor that already reclaimed the gate.
    /// #412: `force` lets the saga lifecycle-timeout path mark even a
    /// `.releaseOnly` claim as timed-out (the default `force: false` still
    /// no-ops on `.releaseOnly`, preserving every existing #201 call site and
    /// the `.releaseOnly` "no stale reclaim mid-saga" semantics). Epoch-guarded,
    /// so a late mark after a successor reclaimed is harmless.
    func markTimedOut(_ claim: Claim, force: Bool = false, now: Date = Date()) {
        lock.lock()
        if epoch == claim.epoch, force || activeReclaimPolicy == .automatic {
            timedOutAt = now
        }
        lock.unlock()
    }

    func release(_ claim: Claim) {
        lock.lock()
        if epoch == claim.epoch {
            activeOperation = nil
            acquiredAt = nil
            timedOutAt = nil
            activeReclaimPolicy = .automatic
        }
        lock.unlock()
    }

    func currentOperation() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return activeOperation
    }

    /// Caller must hold `lock`. The reclaim delay is present only after the
    /// deadline has explicitly abandoned this exact holder.
    private func contentionSnapshotLocked(
        operation: String,
        now: Date
    ) -> ContentionSnapshot {
        guard let timedOutAt,
              timedOutReclaimGrace.isFinite, timedOutReclaimGrace >= 0 else {
            return ContentionSnapshot(operation: operation, timedOutReclaimAfter: nil)
        }
        let elapsed = now.timeIntervalSince(timedOutAt)
        guard elapsed.isFinite else {
            return ContentionSnapshot(operation: operation, timedOutReclaimAfter: nil)
        }
        let remaining = min(timedOutReclaimGrace, max(0, timedOutReclaimGrace - elapsed))
        return ContentionSnapshot(operation: operation, timedOutReclaimAfter: remaining)
    }

    /// Whether `claim` STILL owns the gate: its epoch matches and a holder is
    /// active. A successor that reclaimed the gate bumps `epoch` in `tryAcquire`,
    /// so the predecessor's claim then reads false and must stop mutating.
    /// `markTimedOut` does NOT bump `epoch` (it only starts the reclaim grace), so
    /// a timed-out holder still owns the gate during its own grace window —
    /// ownership transfers only when a successor actually acquires (epoch++).
    func stillOwns(_ claim: Claim) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return epoch == claim.epoch && activeOperation != nil
    }

    /// A successor may reclaim stale preparation. Once the choice wins, keep
    /// the same epoch through readback, with no gap between checking and pinning.
    func retainForMenuChoice(_ claim: Claim) -> Bool {
        lock.withLock {
            guard epoch == claim.epoch, activeOperation != nil, timedOutAt == nil else { return false }
            activeReclaimPolicy = .releaseOnly
            return true
        }
    }
}

/// Main MCP server for Logic Pro integration.
/// Exposes 10 dispatcher tools + 19 resources + 12 templates, routing through
/// the ChannelRouter to the appropriate macOS communication channel.
actor LogicProServer {
    // Only the explicit reply that won the deadline race may retarget save/close.
    static func sessionPath(from result: ReadResource.Result) -> String? {
        guard let text = result.contents.first?.text, let envelope = decodedJSONObject(text),
              envelope["success"] as? Bool != false,
              let data = envelope["data"] as? [String: Any],
              let path = data["filePath"] as? String, !path.isEmpty else { return nil }
        return path
    }

    private let server: Server
    private let router: ChannelRouter
    private let cache: StateCache
    private let targetRegistry: TargetRegistry
    private let sagaJournal: SagaJournal
    private let poller: StatePoller
    private let resourceSubscriptions: ResourceSubscriptionRegistry
    private let resourceNotifier: ResourceUpdateNotifier
    private let portManager: MIDIPortManager
    private let manualValidationStore: ManualValidationStore

    // Channel instances (8 channels, the OSC surface included)
    private let coreMIDIChannel: CoreMIDIChannel
    private let mcuChannel: MCUChannel
    private let keyCommandsChannel: MIDIKeyCommandsChannel
    private let scripterChannel: ScripterChannel
    private let oscChannel = OSCChannel()
    private let axChannel: AccessibilityChannel
    private let cgEventChannel: CGEventChannel
    private let appleScriptChannel: AppleScriptChannel
    private let runtimeOverrides: LogicProServerRuntimeOverrides?
    /// The poller's reader, also used by every tool and resource: one source for the front project.
    private let projectFileReader: LogicProjectFileReader.Runtime
    /// #201: after the command deadline abandons a mutating op, the gate is
    /// reclaimable this many seconds later so one hung op cannot pin the whole
    /// write surface for the full stale-holder TTL. Single source of truth for
    /// the gate's grace and the timeout envelope's `gate_reclaim_after_sec`.
    static let mutationGateReclaimGraceSeconds: Double = 15
    private let mutationGate: LogicMutationGate
    /// #1911: bring-up runs beside the served protocol; a tool call waits for it this long.
    nonisolated let startupReadiness = StartupReadiness()
    private let startupReadinessTimeout: Double

    init(
        runtimeOverrides: LogicProServerRuntimeOverrides? = nil,
        pollerRuntime: StatePoller.Runtime = .production,
        sagaJournal: SagaJournal = SagaJournal(),
        mutationGate: LogicMutationGate? = nil,
        startupReadinessTimeout: Double = 15,
        router: ChannelRouter = ChannelRouter(),
        cache: StateCache = StateCache(),
        targetRegistry: TargetRegistry = TargetRegistry()
    ) {
        let server = Server(
            name: ServerConfig.serverName,
            version: ServerConfig.serverVersion,
            capabilities: .init(
                prompts: .init(listChanged: false),
                resources: .init(subscribe: true, listChanged: false),
                tools: .init(listChanged: false)
            )
        )
        let resourceSubscriptions = ResourceSubscriptionRegistry()
        let resourceNotifier = ResourceUpdateNotifier(registry: resourceSubscriptions)

        self.runtimeOverrides = runtimeOverrides
        let projectFileReader = pollerRuntime.projectFileReader
        self.projectFileReader = projectFileReader
        self.startupReadinessTimeout = startupReadinessTimeout
        self.server = server
        self.router = router
        self.cache = cache
        self.targetRegistry = targetRegistry
        self.sagaJournal = sagaJournal
        self.mutationGate = mutationGate ?? LogicMutationGate(
            timedOutReclaimGrace: LogicProServer.mutationGateReclaimGraceSeconds
        )
        self.resourceSubscriptions = resourceSubscriptions
        self.resourceNotifier = resourceNotifier
        self.portManager = MIDIPortManager()
        self.manualValidationStore = ManualValidationStore()

        // Legacy channels
        let midiEngine = MIDIEngine()
        self.coreMIDIChannel = CoreMIDIChannel(engine: midiEngine, portManager: portManager)
        let axChannel = AccessibilityChannel()
        self.axChannel = axChannel
        self.cgEventChannel = CGEventChannel()
        self.appleScriptChannel = AppleScriptChannel()

        // New v2 channels (MCU, KeyCommands, Scripter)
        // These use MockMCUTransport at init — replaced with real transport in start()
        // For production, we create a real CoreMIDI-backed transport in start()
        let mcuTransport = ProductionMCUTransport(portManager: portManager)
        let mcuAXReadback = MCUChannel.AXReadback(
            readAutomationMode: { track in
                guard let header = AXLogicProElements.findTrackHeader(at: track) else { return nil }
                return AXValueExtractors.extractTrackAutomationModeIfReadable(
                    from: header,
                    runtime: .production
                )
            },
            readSelectedTrack: {
                let selected = AXLogicProElements.allTrackHeaders().enumerated().compactMap { index, header in
                    AXValueExtractors.extractSelectedState(header, runtime: .production) == true
                        ? index
                        : nil
                }
                return selected.count == 1 ? selected[0] : nil
            },
            selectTrack: { [axChannel] track in
                // An MCU probe can need restoration while the Mixer is hidden.
                // Use the AX channel directly, without routing back through MCU.
                await axChannel.execute(operation: "track.select", params: ["index": String(track)])
            },
            // #1020: the same track-header button the Accessibility channel reads for its own
            // mute / solo / arm. `extractButtonState` answers nil for a failed read and for a mixed
            // value alike; `readTrackStates()` would fold both into `false`, which is why the
            // reader is the button and not the track list.
            readMuted: { track in
                guard let button = AXLogicProElements.findTrackMuteButton(trackIndex: track) else { return nil }
                return AXValueExtractors.extractButtonState(button)
            },
            readSoloed: { track in
                guard let button = AXLogicProElements.findTrackSoloButton(trackIndex: track) else { return nil }
                return AXValueExtractors.extractButtonState(button)
            },
            readArmed: { track in
                guard let button = AXLogicProElements.findTrackArmButton(trackIndex: track) else { return nil }
                return AXValueExtractors.extractButtonState(button)
            },
            reconcileModal: AccessibilityChannel.automationModalReconciler(),
            mixerReading: { [oscChannel] track, pan, since in
                if let header = AXLogicProElements.findTrackHeader(at: track) {
                    if pan, let value = AXValueExtractors.trackHeaderPanIfReadable(from: header, runtime: .production) {
                        return value
                    }
                    if !pan, let value = AXValueExtractors.trackHeaderLevelDB(from: header, runtime: .production) {
                        return AccessibilityChannel.level(value)
                    }
                }
                return await oscChannel.selectedMixerReading(track: track, pan: pan, since: since)
            },
            // #1906 WP1: the header name the MCU LCD cell of the strip is compared with.
            readTrackName: { track in AXLogicProElements.trackName(at: track) }
        )
        // #1906 WP1: goto_position's MMC locates go out on the CoreMIDI output, where Logic listens
        // for MMC; the MCU port is its control-surface input.
        self.mcuChannel = MCUChannel(
            transport: mcuTransport, cache: cache, axReadback: mcuAXReadback,
            stripNames: { AXLogicProElements.trackNames() },
            selectBinding: MCUChannel.SelectBinding.live,
            drawMixer: { await MCUChannel.PluginTarget.draw(path: $0) },
            mixerOrigin: { MCUChannel.PluginTarget.mixerOrigin() },
            mmcSend: { bytes in
                do { try await midiEngine.sendSysEx(bytes); return true } catch { return false }
            }
        )

        let keyCmdTransport = ProductionKeyCmdTransport(portManager: portManager)
        self.keyCommandsChannel = MIDIKeyCommandsChannel(
            transport: keyCmdTransport,
            approvalStore: manualValidationStore,
            history: .standard,
            logicPID: { LogicProTarget.runningApplication()?.processIdentifier }
        )

        let scripterTransport = ProductionKeyCmdTransport(portManager: portManager, portName: "LogicProMCP-Scripter-Internal")
        self.scripterChannel = ScripterChannel(
            transport: scripterTransport,
            approvalStore: manualValidationStore
        )

        // The poller stays OUT of the AX surface while a mutation is driving it. Measured
        // 2026-09-13 with `sample`: `logic_transport.goto_position` sat in `BoundedProcessRunner`
        // waiting on its `osascript` child while, on another thread, the poller ran
        // `allTrackHeaders` — a recursive `findDescendant` over the arrange window. Both go to
        // Logic's accessibility server, which answers them one at a time, so the poller's walk
        // starves the operation's. On a freshly launched project that was the difference between
        // 3.5s and the 25s deadline.
        //
        // Skipping a tick costs nothing: the cache is invalidated after a mutation anyway, and the
        // next tick is three seconds later. An explicit `refreshNow` is NOT affected — a caller
        // asking for a refresh is not the background loop.
        //
        // #1079 — the loop also yields while Logic's focused element is a text field (an inline
        // rename lost its focus with the server idle, and did not with the process killed). That
        // gate is not attached here: it needs nothing from the server, so
        // `StatePoller.Runtime.production` carries it beside the other live AX reads. Attaching it
        // to whatever runtime arrives would hand a live AX reader to test runtimes that are inert
        // on purpose.
        var runtimeWithGate = pollerRuntime
        let pollerMutationGate = self.mutationGate
        runtimeWithGate.mutationInFlight = { pollerMutationGate.isHeldByEntitledHolder() }
        self.poller = StatePoller(
            axChannel: axChannel,
            cache: cache,
            runtime: runtimeWithGate,
            targetRegistry: targetRegistry,
            postPoll: { cacheKeys, stopBeforeNextRead in
                await resourceNotifier.publishChangedResources(
                    cacheKeys: cacheKeys,
                    cache: cache,
                    router: router,
                    readResource: { uri, cache, router in
                        try await ResourceHandlers.read(
                            uri: uri,
                            cache: cache,
                            router: router,
                            targetRegistry: targetRegistry,
                            fileReader: projectFileReader,
                            countsAsAccess: false
                        )
                    },
                    stopBeforeEachRead: stopBeforeNextRead
                ) { uri in
                    try await server.notify(ResourceUpdatedNotification.message(.init(uri: uri)))
                }
            }
        )
    }

    enum StartupError: Error, CustomStringConvertible {
        case channelStartupFailed([ChannelID: String])

        var description: String {
            switch self {
            case .channelStartupFailed(let failures):
                let summary = failures
                    .sorted { $0.key.rawValue < $1.key.rawValue }
                    .map { "\($0.key.rawValue): \($0.value)" }
                    .joined(separator: "; ")
                return "Channel startup failed — \(summary)"
            }
        }
    }

    // MARK: - Tool Registration (10 dispatchers)

    /// Resume when `work` finishes or after `seconds`, whichever is first. `work` is not
    /// awaited past the bound (a queued refresh waiter cannot be cancelled).
    static func awaitBounded(seconds: Double, _ work: @escaping @Sendable () async -> Void) async {
        final class Once: @unchecked Sendable {
            let lock = NSLock(); var done = false
            func take() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
        }
        let once = Once()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            Task { await work(); if once.take() { c.resume() } }
            Task { try? await Task.sleep(for: .seconds(seconds)); if once.take() { c.resume() } }
        }
    }

    func makeHandlers(
        dialogPresent: @escaping @Sendable () -> Bool = { false },
        supportBundleExporter: SystemDispatcher.SupportBundleExporter? = nil,
        liveTrackNames: (@Sendable () -> [Int: String]?)? = nil,
        sagaLiveReadback: SagaLiveReadback = .production,
        waitForStartup: Bool = false
    ) -> LogicProServerHandlers {
        let readiness = startupReadiness
        let readinessTimeout = startupReadinessTimeout
        let router = self.router
        let cache = self.cache
        let poller = self.poller
        let mutationGate = self.mutationGate
        let targetRegistry = self.targetRegistry
        let sagaJournal = self.sagaJournal
        let projectFileReader = self.projectFileReader
        let handlerDependencies = HandlerDependencies(
            router: router,
            cache: cache,
            targetRegistry: targetRegistry,
            poller: poller,
            dialogPresent: dialogPresent,
            supportBundleExporter: supportBundleExporter,
            sagaJournal: sagaJournal,
            mutationGate: mutationGate,
            liveTrackNames: liveTrackNames,
            sagaLiveReadback: sagaLiveReadback,
            projectFileReader: projectFileReader
        )

        return LogicProServerHandlers(
            listTools: { _ in
                // #957: the legacy shape unless the server was started with LOGIC_MCP_TOOL_SCHEMA=rich.
                ListTools.Result(tools: CommandSchemaProjection.listedTools(
                    ServerCatalog.tools, mode: CommandSchemaProjection.launchMode,
                    strictParams: FeatureFlags.adr003StrictParams
                ))
            },
            callTool: { params in
                let name = params.name
                let command = params.arguments?["command"]?.stringValue ?? ""
                let rawCmdParams = params.arguments?["params"]
                // Consent-first (#413): setup_arm_key must refuse before strict-param
                // validation, the mutation gate, the trace, and any activation when
                // consent is absent, so the one-time Key Commands config is never
                // touched — not even probed — without explicit consent.
                if name == ToolID.logicSystem.rawValue, command == "setup_arm_key",
                   let refusal = SystemDispatcher.setupArmConsentRequiredResult(
                    rawCmdParams?.objectValue ?? [:]
                   ) {
                    return refusal
                }
                if name == ToolID.logicSystem.rawValue, command == "setup_midi_key_commands",
                   let refusal = SystemDispatcher.setupMIDIKeyCommandsConsentRequiredResult(
                    rawCmdParams?.objectValue ?? [:]
                   ) {
                    return refusal
                }
                if name == ToolID.logicSystem.rawValue, command == "setup_control_surface",
                   let refusal = SystemDispatcher.setupControlSurfaceConsentRequiredResult(rawCmdParams?.objectValue ?? [:]) {
                    return refusal
                }
                // #413: an optional operator override of setup_arm_key's deadline
                // (LOGIC_PRO_MCP_SETUP_DEADLINE_MS). Read ONCE here at dispatch
                // entry, AFTER consent and BEFORE the gate/trace/activation. A
                // malformed value fails closed as State C with zero side effects; a
                // valid one becomes a REAL shorter deadline on the actual path below.
                var setupDeadlineOverride: Double?
                if name == ToolID.logicSystem.rawValue, command == "setup_arm_key" {
                    switch SystemDispatcher.parseSetupDeadlineOverride(
                        ProcessInfo.processInfo.environment[SystemDispatcher.setupDeadlineEnvVar]
                    ) {
                    case .unset:
                        setupDeadlineOverride = nil
                    case .seconds(let seconds):
                        setupDeadlineOverride = seconds
                        Log.info(
                            "setup_arm_key deadline overridden to \(seconds)s via \(SystemDispatcher.setupDeadlineEnvVar)",
                            subsystem: "server"
                        )
                    case .invalid(let raw):
                        return SystemDispatcher.setupArmDeadlineConfigInvalidResult(raw: raw)
                    }
                }
                if let invalidParams = Self.strictParamContainerValidationResult(
                    tool: name,
                    command: command,
                    params: rawCmdParams
                ) {
                    return invalidParams
                }
                let cmdParams: [String: Value] = rawCmdParams?.objectValue ?? [:]
                // #399 (CEO audit P0) — the transport fault-injection probe is a
                // qualification-only affordance compiled solely in debug via
                // `FAULT_TEST_SEAM`. In a release binary this block does
                // not exist: `__adr001b_no_write_probe` on transport.play falls
                // straight through to normal strict-param handling, so
                // `LOGIC_PRO_MCP_FAULT_INJECT` in the environment engages nothing.
                #if FAULT_TEST_SEAM
                if cmdParams["__adr001b_no_write_probe"]?.boolValue == true,
                   OperationRegistry.spec(tool: name, command: command)?.id == .transportPlay,
                   let injection = FaultInjectionSeam(
                       environment: ProcessInfo.processInfo.environment
                   ) {
                    switch injection.mode {
                    case .timeout:
                        return await Self.runWithDeadline(tool: name, command: command) {
                            try? await Task.sleep(for: .seconds(60))
                            return toolStateCResult(.operationTimeout)
                        }
                    case .partialState:
                        return toolStateCResult(
                            .readbackUnavailable,
                            hint: "Mutation state could not be fully observed; the request was refused before dispatch.",
                            extras: ["write_attempted": false]
                        )
                    }
                }
                #endif
                if let invalidParams = Self.strictParamValidationResult(
                    tool: name,
                    command: command,
                    params: cmdParams
                ) {
                    return invalidParams
                }

                let handler = OperationHandlerRegistry.handler(tool: name, command: command)
                let fallback = handler == nil
                    ? OperationHandlerRegistry.fallbackHandler(tool: name, command: command)
                    : nil
                if handler == nil, fallback == nil {
                    guard ToolID(rawValue: name) != nil else {
                        return toolTextResult("Unknown tool: \(name)", isError: true)
                    }
                    return toolStateCResult(
                        .invalidParams,
                        hint: "Command '\(command)' is not registered for MCP tool '\(name)'",
                        extras: [
                            "command": command,
                            "tool": name,
                            "write_attempted": false,
                        ]
                    )
                }

                // Retired commands have a dispatcher only to explain their refusal.
                if waitForStartup, readiness.current == .pending, let fallback, let tool = ToolID(rawValue: name),
                   OperationHandlerRegistry.notExposedCommands(for: tool).contains(command) {
                    return await fallback(handlerDependencies, cmdParams)
                }
                if waitForStartup, let refusal = await Self.startupNotReadyResult(
                    tool: name, readiness: readiness, timeout: readinessTimeout
                ) {
                    return refusal
                }
                if let projectFailure = await TargetRefResolver.validateProjectReference(
                    cmdParams,
                    targetRegistry: targetRegistry,
                    operation: "\(name).\(command)"
                ) {
                    return projectFailure
                }

                await cache.recordToolAccess()

                // #112: every tool dispatch runs under a server-side deadline.
                // A wedged/occluded Logic session (modal dialog up, AX server
                // unresponsive) makes multi-message AX operations block far past
                // the client's tools/call timeout, surfacing as a bare "timeout"
                // and — worse — stalling the stdio read loop so every subsequent
                // command also hangs. The deadline converts that into a typed
                // `operation_timeout` State C and frees the loop. Deadlines are
                // set well above each command's healthy completion time, so a
                // normal op can never false-trip (verified across the full live
                // surface); only a genuine hang is bounded.
                let sagaControlPath = Self.sagaControlBypassesGlobalMutationGate(
                    tool: name,
                    command: command
                )
                // #412: for saga_execute, compute ONE shared absolute lifecycle
                // deadline HERE, before `work()` runs. It is threaded into BOTH
                // the dispatcher's in-closure abandon race (the inner,
                // authoritative bound) and the outer transport timer (a redundant
                // liveness net derived from the same instant), so the outer is
                // provably always later than the inner regardless of
                // begin/gate/preflight pre-execute skew.
                let isSagaExecute = Self.sagaExecutionOwnsLifecycle(tool: name, command: command)
                let sagaLifecycleDeadline: ContinuousClock.Instant? = isSagaExecute
                    ? ContinuousClock.now.advanced(by: .seconds(
                        OperationRegistry.spec(
                            tool: name,
                            command: command
                        )?.deadline.seconds ?? DeadlineClass.saga.seconds
                    ))
                    : nil
                let dispatchDependencies = sagaLifecycleDeadline
                    .map { handlerDependencies.withSagaLifecycleDeadline($0) }
                    ?? handlerDependencies
                return await Self.runWithDeadline(
                    tool: name,
                    command: command,
                    commandParams: cmdParams,
                    // #413: nil for every command except a setup_arm_key run that
                    // set a valid LOGIC_PRO_MCP_SETUP_DEADLINE_MS override.
                    deadlineOverride: setupDeadlineOverride,
                    outerAbsoluteDeadline: sagaLifecycleDeadline
                        .map { Self.sagaOuterAbsoluteDeadline(lifecycleDeadline: $0) },
                    mutationGate: sagaControlPath ? nil : mutationGate,
                    externallyManagedMutation: isSagaExecute,
                    livenessProbe: LogicLivenessProbe.liveWindowOnly,
                    cpuObserver: LogicCPUObserver.shared,
                    observationCache: cache
                ) {
                    // #1602: one pre-write blocking-dialog check for every write family whose
                    // dispatcher does not run its own (transport, tracks and project do).
                    if let refusal = Self.preWriteBlockingDialogRefusal(
                        tool: name, command: command, dialogPresent: dialogPresent
                    ) {
                        return refusal
                    }
                    if let handler {
                        return await handler(dispatchDependencies, cmdParams)
                    }
                    guard let fallback else {
                        return toolTextResult("Unknown tool: \(name)", isError: true)
                    }
                    return await fallback(dispatchDependencies, cmdParams)
                }
            },
            listResources: { _ in
                // #215: always advertise the full static catalog so discovery
                // matches the documented "19 static resources" and the URIs
                // that are directly readable. `logic://mcu/state` stays listed
                // even when the MCU surface is offline — a direct read returns
                // a meaningful `{ connected: false, … }` payload, so hiding it
                // from the list while it remained readable was the discrepancy.
                ListResources.Result(
                    resources: ResourceProvider.resources,
                    nextCursor: nil
                )
            },
            readResource: { params in
                // #199: bound every resource read with the same liveness backstop
                // as tool calls. A live-route-backed read on a wedged Logic
                // session must return a typed operation_timeout body, never leave
                // the client with no JSON-RPC response.
                let result = try await Self.runResourceReadWithDeadline(
                    uri: params.uri, livenessProbe: LogicLivenessProbe.liveWindowOnly,
                    cpuObserver: LogicCPUObserver.shared
                ) {
                    try await ResourceHandlers.read(
                        uri: params.uri,
                        cache: cache,
                        router: router,
                        targetRegistry: targetRegistry,
                        fileReader: projectFileReader,
                        populateColdTracks: { [poller] in
                            // #1565: wake the guarded background loop and wait for its track
                            // commit; never an unguarded cycle, never one left queued.
                            _ = await poller.awaitPassiveTracksRefresh(timeoutNs: 8_000_000_000)
                        },
                        populateColdMixer: { [poller] in
                            _ = await poller.awaitPassiveTracksRefresh(section: .mixer, timeoutNs: 8_000_000_000)
                        }
                    )
                }
                if params.uri == "logic://project/info", let path = Self.sessionPath(from: result) {
                    await cache.setSessionProject(path)
                }
                return result
            },
            listResourceTemplates: { _ in
                ListResourceTemplates.Result(
                    templates: ResourceProvider.templates
                )
            }
        )
    }

    // MARK: - #112 command deadline (stdio-loop liveness backstop)

    /// Tools whose own dispatcher already refuses a write while a blocking dialog is open.
    static let toolsWithOwnPreWriteDialogCheck: Set<ToolID> = [.logicTransport, .logicTracks, .logicProject]
    /// Mutating operations that never touch Logic's UI, so an alert over Logic is irrelevant to them.
    /// `export_support_bundle` only writes local files; it must still work when Logic is stopped.
    /// The setup_* operations drive Logic's UI, so a blocking dialog must refuse them.
    private static let writesIndependentOfLogicUI: Set<String> = [
        "\(ToolID.logicMidi.rawValue).create_virtual_port",
        "\(ToolID.logicSystem.rawValue).saga_execute",
        "\(ToolID.logicSystem.rawValue).saga_cancel",
        "\(ToolID.logicSystem.rawValue).export_support_bundle",
        // Consent is checked before startup and again at dispatch (#1667 review).
        "\(ToolID.logicSystem.rawValue).setup_control_surface",
        // #1696: answering the open dialog is the point; it checks that dialog itself.
        "\(ToolID.logicSystem.rawValue).dialog_respond",
    ]

    /// Whether a registered operation is a Logic write that needs the shared pre-write check here.
    static func needsSharedPreWriteDialogCheck(tool: String, command: String) -> Bool {
        guard let spec = OperationRegistry.spec(tool: tool, command: command),
              spec.mutability == Mutability.`mutating`,
              !toolsWithOwnPreWriteDialogCheck.contains(spec.tool),
              !writesIndependentOfLogicUI.contains("\(tool).\(command)")
        else { return false }
        return true
    }

    static func preWriteBlockingDialogRefusal(
        tool: String,
        command: String,
        dialogPresent: @Sendable () -> Bool
    ) -> CallTool.Result? {
        guard needsSharedPreWriteDialogCheck(tool: tool, command: command) else { return nil }
        let (blocked, census) = DialogGate.run(dialogPresent)
        guard blocked else { return nil }
        let operation = OperationRegistry.spec(tool: tool, command: command)?.id.rawValue
            ?? operationName(tool: tool, command: command)
        return DialogGate.refusal(operation: operation, census: census)
    }

    /// Per-command server-side deadline in seconds. Set far above each
    /// command's healthy completion time (sub-second for the fast tier) so a
    /// normal op can never false-trip; only a wedged/occluded Logic session
    /// that would otherwise hang the stdio loop is bounded.
    static func commandDeadlineSeconds(tool: String, command: String) -> Double {
        OperationRegistry.deadlineSeconds(tool: tool, command: command) ?? 25
    }

    /// Mutations that make one bounded change and read it back. Their deadline admits effects
    /// rather than abandoning them: recording and saga lifecycles keep their own semantics.
    static let singleStepMutations: Set<OperationID> = [
        .transportSetTempo, .projectSetTempoEvent, .mixerSetVolume, .mixerSetPan,
        .tracksMute, .tracksSolo, .tracksArm, .tracksRename,
    ]

    /// The deadline's clock and timer. `.system` is the monotonic clock and a dispatch timer; tests
    /// inject a virtual clock so no test waits on wall time.
    struct DeadlineClock: Sendable {
        let now: @Sendable () -> ContinuousClock.Instant
        /// Runs the timer's work item at the instant unless it was cancelled first.
        let schedule: @Sendable (ContinuousClock.Instant, DispatchWorkItem) -> Void

        static let system = DeadlineClock(
            now: { .now },
            schedule: { instant, item in
                DispatchQueue.global(qos: .userInitiated).asyncAfter(
                    deadline: .now() + LogicProServer.secondsFromNow(until: instant), execute: item)
            }
        )
    }

    static func isSingleStepMutation(tool: String, command: String) -> Bool {
        guard let spec = OperationRegistry.spec(tool: tool, command: command) else { return false }
        return singleStepMutations.contains(spec.id)
    }

    static func sagaControlBypassesGlobalMutationGate(tool: String, command: String) -> Bool {
        sagaExecutionOwnsLifecycle(tool: tool, command: command) || tool == ToolID.logicSystem.rawValue
            && (command == "saga_execute" || command == "saga_cancel")
    }

    static func sagaExecutionOwnsLifecycle(tool: String, command: String) -> Bool {
        (tool == ToolID.logicSystem.rawValue && command == "saga_execute")
            || (tool == ToolID.logicProject.rawValue && command == "apply_session_repair")
    }

    static func deadlineTimeoutResult(
        tool: String,
        command: String,
        seconds: Double,
        mutationMayStillBeRunning: Bool = false,
        mutationGateReclaimableAfterGrace: Bool = true,
        readOnlyPopulationRead: Bool = false,
        deadlineEffect: DeadlineEffectSnapshot? = nil,
        liveness: LogicLiveness = .unavailable,
        singleStep: Bool = false
    ) -> CallTool.Result {
        let operation = operationName(tool: tool, command: command)
        var extras: [String: Any] = [
            "operation": operation,
            "timeout_sec": seconds,
            "recovery_hint": "The request reached its finite deadline and terminated. logic_system.health remains a separate read-only diagnostic and does not resume this operation.",
            "terminal": true,
            "terminal_scope": "mcp_request_only",
            "human_intervention_required": false,
            "human_intervention_requests": 0,
            "human_dependent_transitions": 0,
        ]
        if tool == ToolID.logicSystem.rawValue,
           ["saga_preflight", "saga_execute", "saga_status", "saga_cancel"].contains(command) {
            extras.merge(SagaWire.sessionFields) { _, new in new }
        }
        if mutationMayStillBeRunning {
            // #201: the abandoned op's effect is unknown, so this result is not
            // itself safe to retry — but the gate no longer pins the session
            // indefinitely. It auto-reclaims `gate_reclaim_after_sec` after this
            // timeout, so unrelated mutating commands recover on their own
            // (their `mutating_operation_in_progress` refusal is `safe_to_retry`).
            extras["safe_to_retry"] = false
            extras["underlying_operation_stopped"] = false
            if deadlineEffect?.menuReadbackTimedOut == true {
                extras["mutation_gate"] = "held_until_worker_finishes"
            } else if mutationGateReclaimableAfterGrace {
                extras["mutation_gate"] = "reclaimable_after_grace"
                extras["gate_reclaim_after_sec"] = Self.mutationGateReclaimGraceSeconds
            } else {
                extras["mutation_gate"] = "held_until_saga_unwinds"
            }
        }
        var timeoutHint = "\(operation) exceeded the \(Int(seconds))s server-side deadline and was abandoned so the stdio loop stays responsive."
        if let deadlineEffect {
            extras["write_attempted"] = deadlineEffect.writeAttempted
            extras["future_writes_blocked"] = true
            if let lastStage = deadlineEffect.lastStage {
                extras["last_write_boundary"] = lastStage
            }
            if tool == ToolID.logicTracks.rawValue, command == "set_automation", !deadlineEffect.writeAttempted {
                extras["effect_unknown"] = false
                extras["automation_write_attempted"] = false
                timeoutHint = "The deadline won before the automation mode press. This command did not change the mode. UI cleanup may still be running."
            } else if tool == ToolID.logicTracks.rawValue, command == "record_sequence" {
                extras["import_started"] = deadlineEffect.importStarted
                if deadlineEffect.importStarted {
                    extras["safe_to_retry"] = false
                    extras["underlying_operation_stopped"] = false
                    timeoutHint = "\(operation) reached its deadline after the MIDI import was committed to start. A new track and MIDI region may still appear; do not retry blindly because that would risk a duplicate import."
                } else if deadlineEffect.writeAttempted {
                    timeoutHint = "\(operation) reached its deadline after a preparation write, but before the MIDI import boundary. No MIDI import or later relocation write can start after this response."
                } else {
                    timeoutHint = "\(operation) reached its deadline before its first Logic write. No MIDI import or later write can start after this response."
                }
            } else if deadlineEffect.writeAttempted {
                timeoutHint = "\(operation) reached its deadline after its first write boundary. The effect is unknown and is not safe to retry; no later routed write can start after this response."
            } else {
                extras["effect_unknown"] = false
                timeoutHint = "\(operation) reached its deadline before its first routed write. No routed write can start after this response."
            }
        }
        if singleStep {
            // The admission deadline won before any physical effect and refuses every later one,
            // so Logic is unchanged and stays unchanged.
            extras["write_attempted"] = false
            extras["effect_unknown"] = false
            extras["later_effects_refused"] = true
            extras["safe_to_retry"] = true
            timeoutHint = "\(operation) reached its \(Int(seconds))s deadline before its first physical effect. Nothing was written, and no effect can start after this response."
        }
        if readOnlyPopulationRead {
            // An exclusive read claim must not be mistaken for an unknown
            // project write. A retry may be refused while that claim drains,
            // but navigation-disabled inspection cannot duplicate a mutation.
            extras["write_attempted"] = false
            extras["navigation_performed"] = false
            extras["safe_to_retry"] = true
        }
        extras.merge(liveness.fields) { _, new in new }
        // Even a cancelled request has a finite bound if cleanup wedges.
        // No completed worker means no evidence of dismissal or readback.
        if deadlineEffect?.menuReadbackTimedOut == true {
            timeoutHint = "The menu choice was attempted but readback did not finish within the deadline."
            extras["safe_to_retry"] = false
            if deadlineEffect?.menuCancelled == true { extras["cancel_received"] = "after_change" }
        } else if deadlineEffect?.menuCancelled == true, deadlineEffect?.writeAttempted == false {
            extras["cleanup_pending"] = true
            return toolStateCResult(.cancelled, hint: "Stopped before the menu choice.", extras: extras)
        }
        if deadlineEffect?.automationCancelled == true {
            if deadlineEffect?.writeAttempted == false {
                extras["menu_closed"] = NSNull()
                extras["cleanup_pending"] = true
                return toolTextResult(AutomationRefusal.result(.cancelled, fields: extras))
            }
            extras["cancel_received"] = "after_change"
        }
        if deadlineEffect?.writeAttempted == true {
            // #1565: a write was attempted and may still land, so this is not State C (a clean
            // failure). It is State B with the outcome unknown; the caller re-verifies with a read.
            // `success` stays false and the result stays an error: the call did not complete.
            extras["effect_unknown"] = true
            extras["safe_to_retry"] = false
            extras["success"] = false
            extras["verified"] = false
            extras["error"] = HonestContract.FailureError.operationTimeout.rawValue
            extras["hint"] = timeoutHint
            extras["recovery_hint"] = deadlineEffect?.menuReadbackTimedOut == true
                ? "Read back before retrying. The menu choice may already have taken effect."
                : "The write may or may not have landed. Re-read the affected state before doing anything else; do not retry blindly."
            let body = HonestContract.encodeStateB(reason: .effectUnknownAfterTimeout, extras: extras)
            return toolTextResult(body, isError: true)
        }
        let body = HonestContract.encodeStateC(
            error: .operationTimeout,
            hint: timeoutHint,
            extras: extras
        )
        return toolTextResult(body, isError: true)
    }

    static func mutationInProgressResult(
        tool: String,
        command: String,
        activeOperation: String?,
        gateReclaimAfterSeconds: Double? = nil
    ) -> CallTool.Result {
        let operation = operationName(tool: tool, command: command)
        var extras: [String: Any] = [
            "operation": operation,
            "active_operation": activeOperation as Any? ?? NSNull(),
            // No write was attempted (the gate refused before dispatch), so
            // the caller can safely retry once the in-flight op releases the
            // gate — matching the sibling `verified_op_in_progress` and the
            // HonestContract `safe_to_retry` semantics (write_attempted:false).
            "safe_to_retry": true,
            "write_attempted": false,
            "terminal": true,
            "terminal_scope": "mcp_request_only",
            "human_intervention_required": false,
            "human_intervention_requests": 0,
            "human_dependent_transitions": 0,
        ]
        if let gateReclaimAfterSeconds,
           gateReclaimAfterSeconds.isFinite, gateReclaimAfterSeconds >= 0 {
            extras["mutation_gate"] = "reclaimable_after_grace"
            extras["gate_reclaim_after_sec"] = gateReclaimAfterSeconds
        }
        let body = HonestContract.encodeStateC(
            error: .mutatingOperationInProgress,
            hint: "\(operation) refused because a previous mutating Logic operation has not finished yet.",
            extras: extras
        )
        return toolTextResult(body, isError: true)
    }

    /// Race the dispatch `work` against a per-command deadline. Whichever
    /// finishes first resumes the caller; on timeout we return a typed
    /// `operation_timeout` State C without waiting for non-cooperative blocking
    /// work to unwind. The orphaned synchronous AX work (if any) is left to
    /// finish and is discarded — the point is to free the stdio loop, not to
    /// pretend cooperative cancellation can interrupt a blocked system call.
    /// #412: a few hundred ms covering only the O(1) journal finalize +
    /// continuation resume on the saga abandon path (no AX). Named so the outer
    /// transport deadline provably sits above the inner lifecycle deadline.
    static let sagaTerminalizationReserveSeconds: Double = 0.3

    /// #412: the outer transport timer for `saga_execute` stays a genuine
    /// last-resort stdio-liveness net, derived from the SAME shared lifecycle
    /// instant + this slack so it is provably always later than the inner
    /// abandon machinery regardless of pre-execute skew.
    static let sagaOuterLivenessSlackSeconds: Double = 60

    /// #412: the outer transport absolute deadline derived from the shared inner
    /// `lifecycleDeadline` instant. `outerAbsolute >= lifecycleDeadline +
    /// terminalizationReserve` holds by construction, so the outer timer can
    /// never fire first while the journal is still live.
    static func sagaOuterAbsoluteDeadline(
        lifecycleDeadline: ContinuousClock.Instant
    ) -> ContinuousClock.Instant {
        lifecycleDeadline.advanced(
            by: .seconds(sagaTerminalizationReserveSeconds + sagaOuterLivenessSlackSeconds)
        )
    }

    /// Non-negative seconds from now until `instant`, for scheduling a
    /// `DispatchQueue.asyncAfter` from a shared `ContinuousClock.Instant`.
    /// #1688: the cap on a fresh inspection's self-extended deadline. It is the long
    /// transport tier (`DeadlineClass.long`, 300 s), the longest single-operation timeout this
    /// server already answers within; only a Saga lifecycle runs longer. A population whose
    /// measured work does not fit under it refuses the association instead of holding Logic.
    static let freshInspectionDeadlineCapSeconds: Double = DeadlineClass.long.seconds

    static func secondsBetween(_ start: ContinuousClock.Instant, _ end: ContinuousClock.Instant) -> Double {
        let components = start.duration(to: end).components
        return max(0, Double(components.seconds) + Double(components.attoseconds) / 1e18)
    }

    static func secondsFromNow(until instant: ContinuousClock.Instant) -> Double {
        let components = ContinuousClock.now.duration(to: instant).components
        return max(0, Double(components.seconds) + Double(components.attoseconds) / 1e18)
    }

    static func runWithDeadline(
        tool: String,
        command: String,
        commandParams: [String: Value] = [:],
        deadlineOverride: Double? = nil,
        // #412: when set (saga_execute only), the outer transport timer is
        // scheduled from this shared absolute instant instead of `.now() +
        // deadline`, so it is provably later than the inner lifecycle deadline
        // derived from the same instant.
        outerAbsoluteDeadline: ContinuousClock.Instant? = nil,
        mutationGate: LogicMutationGate? = nil,
        externallyManagedMutation: Bool = false,
        // #1565: cheap Logic liveness probe, run only when the deadline fires. nil in unit tests.
        livenessProbe: (@Sendable () -> LogicLiveness)? = nil,
        // #1565: Logic's CPU around this call, from one cumulative counter; no wait. nil in tests.
        cpuObserver: LogicCPUObserver? = nil,
        // Track and mixer observations a single-step mutation invalidates once it has written.
        observationCache: StateCache? = nil,
        deadlineClock: DeadlineClock = .system,
        work: @escaping @Sendable () async -> CallTool.Result
    ) async -> CallTool.Result {
        let singleStep = isSingleStepMutation(tool: tool, command: command)
        let operationID = OperationRegistry.spec(tool: tool, command: command)?.id
        let automation = operationID == .tracksSetAutomation
        // Only this exact operation on the concrete AX implementation is
        // known to reserve its first write at admitMenuChoice().
        let menuRoute: String?
        switch operationID {
        case .projectTempoMode, .editRegionTempo, .editQuantize, .projectNew, .mixerSetOutputVerified, .mixerSetInputBusVerified,
             .mixerSetSendOutputVerified, .mixerSetSendModeVerified, .mixerEnsureAuxBusVerified,
             .mixerRemoveAuxBusVerified:
            menuRoute = operationID?.rawValue
        case .editCreateRegion: menuRoute = "region.create"
        case .editWriteChord: menuRoute = "chord.write"
        case .navigateDeleteMarker: menuRoute = "nav.delete_marker"
        case .mixerInsertPlugin: menuRoute = "plugin.insert"
        case .mixerRemovePlugin: menuRoute = "plugin.remove"
        case .tracksListLibrary: menuRoute = "library.list"
        case .pluginsGetInventory:
            menuRoute = commandParams["reveal_mixer"]?.boolValue == true ? "plugin.get_inventory" : nil
        case .navigateToggleView where commandParams["view"]?.stringValue == "mixer":
            menuRoute = commandParams["visible"] == nil ? "view.toggle_mixer" : "view.set_mixer_visibility"
        default: menuRoute = nil
        }
        let menu = menuRoute != nil
        let normalDeadline = commandDeadlineSeconds(tool: tool, command: command)
        #if FAULT_TEST_SEAM
        // Only the private serial probe child opts in for one exact command.
        // Exercise the real admission timer without spending minutes per case.
        let probe = ProcessInfo.processInfo.environment
        let shortened = menu && probe["LOGIC_MCP_MENU_PROBE"] == "1"
            && probe["LOGIC_MCP_MENU_PROBE_DEADLINE"] == "\(tool).\(command)"
        // Checked routing and Aux preparation can exceed eight seconds.
        let probeSeconds: Double = tool == "logic_mixer" && command.hasSuffix("_verified") ? 22 : 8
        let deadline = deadlineOverride ?? (shortened ? min(probeSeconds, normalDeadline) : normalDeadline)
        #else
        let deadline = deadlineOverride ?? normalDeadline
        #endif
        let admissionOnly = singleStep || automation || menu
        let requestStart = deadlineClock.now()
        #if FAULT_TEST_SEAM
        if menu && shortened { OperationTraceContext.traceMenuProbe("start") }
        #endif
        let operationDeadline = outerAbsoluteDeadline ?? requestStart.advanced(by: .seconds(deadline))
        let operation = operationName(tool: tool, command: command)
        let heldMutationGate: LogicMutationGate?
        let heldClaim: LogicMutationGate.Claim?
        // A fresh inspection must exclude
        // MCP mutations even when navigation is disabled; this is exclusive
        // Logic access, not permission to change project or audio state.
        // Retained snapshot lookup never reads Logic or generates a replacement.
        let freshPopulationRead = tool == "logic_project" && commandParams["snapshot_id"] == nil
            && (command == "inspect_session" || (command == "organize_plan" && commandParams["capture_current"] == .bool(true)))
        let selectedRegionEventRead = tool == "logic_midi"
            && (command == "read_selected_region_events" || command == "read_region_events")
        let mutatingCommand = isMutatingCommand(tool: tool, command: command)
        // #1688: organize resolves live track bindings, which an inspection's temporary
        // exposure would retire, so it waits for Logic the same way.
        let ownedObservationRead = freshPopulationRead
            || selectedRegionEventRead
            || (tool == "logic_project" && command == "organize_plan" && commandParams["path"] == nil)
            || (tool == "logic_mixer" && ["get_output_verified", "get_input_bus_verified",
                "get_send_destination_verified", "get_send_bypass_verified"].contains(command))
        // #1692: a held note or chord is cancelled with its request, so its cleanup sends the
        // note-offs now instead of after the hold or at the deadline.
        // #1688: a fresh inspection's association work is proportional to the population it
        // has just read, so it may extend its own deadline once, up to this cap.
        let deadlineCap = freshPopulationRead && outerAbsoluteDeadline == nil
            ? requestStart.advanced(by: .seconds(freshInspectionDeadlineCapSeconds)) : nil
        // MCP cancels the handler. The saga dispatcher records that cancellation
        // at its checkpoints while the independent step worker finishes.
        // A cancelled seek must not initiate the optional audible recovery
        // from its detached worker. An already started Play owns its Stop.
        let seek = OperationRegistry.spec(tool: tool, command: command).map {
            [OperationID.transportGotoPosition, .navigateGotoBar, .navigateGotoMarker, .midiMMCLocate].contains($0.id)
        } ?? false
        let organize = tool == "logic_project" && command == "offline_edit" && commandParams["organize_plan"] != nil
        let forwardsCallerCancellation = organize || operationID == .projectSetTempoEvent || operationID == .projectBounce
            || seek || ownedObservationRead || sagaExecutionOwnsLifecycle(tool: tool, command: command)
            // OSC stops between rows and shields the inverse of an interrupted apply.
            || operationID == .pluginsApplyParametersVerified || operationID == .pluginsUndoParametersVerified
            || (tool == "logic_midi" && ["send_note", "send_chord", "play_sequence", "transform_region"].contains(command))
        if ownedObservationRead && Task.isCancelled {
            return toolStateCResult(.cancelled,
                extras: ["write_attempted": false, "navigation_performed": false])
        }
        if (mutatingCommand || ownedObservationRead), let mutationGate {
            // Menu preparation remains reclaimable until the choice is admitted.
            switch mutationGate.acquire(operation: operation,
                                        reclaimPolicy: singleStep || automation ? .releaseOnly : .automatic) {
            case .contended(let contention):
                return mutationInProgressResult(
                    tool: tool,
                    command: command,
                    activeOperation: contention.operation,
                    gateReclaimAfterSeconds: contention.timedOutReclaimAfter
                )
            case .acquired(let claim):
                heldMutationGate = mutationGate
                heldClaim = claim
            }
        } else {
            heldMutationGate = nil
            heldClaim = nil
        }
        let ownsGate: @Sendable () -> Bool = { [heldMutationGate, heldClaim] in
            guard let heldMutationGate, let heldClaim else { return true }
            return heldMutationGate.stillOwns(heldClaim)
        }
        let retainMenuGate: @Sendable () -> Bool = { [heldMutationGate, heldClaim] in
            guard let heldMutationGate, let heldClaim else { return true }
            return heldMutationGate.retainForMenuChoice(heldClaim)
        }
        let race = DeadlineRace(singleStep: singleStep, automation: automation, menu: menu, ownsGate: ownsGate,
                                retainMenuGate: retainMenuGate,
                                admissionDeadline: admissionOnly ? operationDeadline : nil,
                                now: deadlineClock.now)
        let disconnect = automation || menu ? ClientDisconnect.observeChoices { race.cancelChoice() } : nil
        defer { if let disconnect { ClientDisconnect.removeChoiceObserver(disconnect) } }
        let callerCancellation = PopulationCancellationHandle()
        return await withTaskCancellationHandler { () async -> CallTool.Result in
            await withCheckedContinuation { (continuation: CheckedContinuation<CallTool.Result, Never>) -> Void in
                let timeoutHandle = DeadlineTimeoutHandle()
                var physicalEffectAdmission: (@Sendable () -> Bool)?
                if singleStep {
                    physicalEffectAdmission = { race.admitPhysicalEffect() }
                }
                let automationStop: (@Sendable () -> OperationTraceContext.AutomationStop?)?
                if automation { automationStop = { race.automationStop() } } else { automationStop = nil }
                let menuReadbackDeadline: OperationTraceContext.MenuReadbackDeadline?
                if menu { menuReadbackDeadline = { race.readbackDeadline(dismissing: $0) } }
                else { menuReadbackDeadline = nil }
                let deadlineEffectClaim: (@Sendable (String) -> Bool)?
                let deadlineRoutePermission: (@Sendable () -> Bool)?
                if mutatingCommand || menu {
                    deadlineEffectClaim = { stage in race.claimEffect(stage) }
                    deadlineRoutePermission = { race.allowsRouteAfterEffect() }
                } else {
                    deadlineEffectClaim = nil
                    deadlineRoutePermission = nil
                }
                // ADR-005: the trace context scope must open INSIDE the detached
                // task — Task.detached severs TaskLocal inheritance, so a scope
                // opened in the caller would be invisible to the dispatcher and
                // every seam below it.
                let traceContext = OperationTraceContext(
                    mutationGateAcquired: heldClaim != nil,
                    // #413: expose live gate ownership to deep mutating seams. Task
                    // cancellation already flips at the deadline instant — ≥ the reclaim
                    // grace before any successor can acquire — so this is the explicit
                    // ownership invariant and an independently testable seam, not a
                    // behavior change. Returns true when no gate is held.
                    ownsGate: ownsGate,
                    deadline: operationDeadline,
                    deadlineCap: deadlineCap,
                    cancellationRequested: { ownedObservationRead && callerCancellation.isCancelled },
                    automationStop: automationStop,
                    claimDeadlineEffect: deadlineEffectClaim,
                    allowRouteAfterDeadlineEffect: deadlineRoutePermission,
                    menuChoiceRefusal: { deadline, committing in
                        race.choiceRefusal(before: deadline ?? operationDeadline, committing: committing)
                    },
                    menuRoute: menuRoute,
                    reserveMenuCleanup: {
                        switch operationID {
                        case .mixerSetInputBusVerified, .mixerEnsureAuxBusVerified, .mixerRemoveAuxBusVerified,
                             .tracksListLibrary, .pluginsGetInventory:
                            race.reserveMenuCleanup(seconds: 20)
                        default: race.reserveMenuCleanup(seconds: 8)
                        }
                    },
                    menuReadbackDeadline: menuReadbackDeadline,
                    admitPhysicalEffect: physicalEffectAdmission
                )
                // #1565: observed before the work touches Logic, completed when the work returns,
                // which may be after the deadline: abandoned work still loads Logic.
                let cpuArrival = cpuObserver?.arrive()
                #if DEBUG
                // Detached workers lose the per-test saga opt-in.
                let sagaOverride = FeatureFlags.adr004MutationSagaOverride
                #endif
                let workTask = Task.detached(priority: .userInitiated) {
                    defer { if cpuArrival != nil { cpuObserver?.complete() } }
                    if forwardsCallerCancellation && callerCancellation.isCancelled {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                    let input = InputCutOff()
                    var result = await InputCutOff.$current.withValue(input) {
                        await OperationTraceContext.$current.withValue(traceContext) {
                            if menu && !OperationTraceContext.canPrepareMenu {
                                return toolStateCResult(OperationTraceContext.menuChoiceError, extras: ["write_attempted": false])
                            }
                            #if DEBUG
                            return await FeatureFlags.$adr004MutationSagaOverride.withValue(sagaOverride) { await work() }
                            #else
                            return await work()
                            #endif
                        }
                    }
                    if case .text(let text, _, _)? = result.content.first,
                       let answer = InputCutOff.answer(text, for: input.seen) {
                        result = toolTextResult(answer.text, isError: answer.isError)
                    }
                    if let reason = traceContext.dialogPreflightUnread {
                        var metadata = result._meta ?? .init()
                        metadata.fields["dialog_preflight_unread"] = .string(reason)
                        result._meta = metadata
                    }
                    callerCancellation.clear()
                    // Invalidate before the gate opens, so no reader or successor sees an
                    // observation taken before this write as current.
                    if (singleStep || operationID == .projectTempoMode), race.physicalEffectStarted {
                        await observationCache?.invalidateMutatedObservations()
                    }
                    if let heldClaim { heldMutationGate?.release(heldClaim) }
                    #if FAULT_TEST_SEAM
                    if menu { OperationTraceContext.traceMenuProbe("released") }
                    #endif
                    let didWin = race.resume(continuation, returning: result)
                    if didWin {
                        timeoutHandle.cancel()
                    }
                }
                if forwardsCallerCancellation { callerCancellation.set(workTask) }
                // #1688: the work may have extended its own deadline (only up to its cap). The
                // timer then re-arms for the extended instant instead of firing at the original.
                @Sendable func scheduleTimeout(at instant: ContinuousClock.Instant) {
                    let timeoutTask = DispatchWorkItem {
                        if !menu, let current = traceContext.deadline, current > instant {
                            scheduleTimeout(at: current)
                            return
                        }
                        let effect: DeadlineEffectSnapshot
                        switch race.claimTimeout(at: instant) {
                        case .ignore: return
                        case .readback(let end):
                            scheduleTimeout(at: end)
                            return
                        case .reply(let snapshot): effect = snapshot
                        }
                        let result = Self.deadlineTimeoutResult(
                            tool: tool,
                            command: command,
                            seconds: max(deadline, Self.secondsBetween(requestStart, instant)),
                            // A single-step timeout wins only before its first physical effect, and
                            // every later effect is refused: nothing it could still do changes Logic.
                            mutationMayStillBeRunning: !singleStep
                                && (heldMutationGate != nil || externallyManagedMutation),
                            mutationGateReclaimableAfterGrace: !externallyManagedMutation,
                            readOnlyPopulationRead: freshPopulationRead
                                && commandParams["allow_ui_navigation"]?.boolValue != true,
                            deadlineEffect: mutatingCommand || menu ? effect : nil,
                            liveness: livenessProbe?().atDeadline(arrival: cpuArrival, observer: cpuObserver)
                                ?? .unavailable,
                            singleStep: singleStep
                        )
                        continuation.resume(returning: result)
                        // A started menu choice still owns cleanup and its release-only
                        // claim. Sending State B never starts gate reclamation.
                        if effect.menuReadbackTimedOut { return }
                        if !automation && !menu { workTask.cancel() }
                        // #201: the deadline has abandoned this op. Start the gate's
                        // bounded reclaim grace so a successor mutation recovers
                        // without waiting for the (possibly wedged) work to return or
                        // for the multi-minute stale-holder TTL. Epoch-guarded: if the
                        // work later returns and releases, that wins harmlessly first.
                        if let heldMutationGate, let heldClaim {
                            // A single-step timeout wins only before any physical effect, and
                            // every later effect is refused, so the abandoned worker can no
                            // longer write; its claim may be reclaimed after the grace.
                            heldMutationGate.markTimedOut(heldClaim, force: admissionOnly)
                        }
                    }
                    timeoutHandle.set(timeoutTask)
                    deadlineClock.schedule(instant, timeoutTask)
                }
                scheduleTimeout(at: operationDeadline)
            }
        } onCancel: {
            // Other commands retain their existing mutation/deadline semantics.
            if automation || menu { race.cancelChoice() }
            if forwardsCallerCancellation { callerCancellation.cancel() }
        }
    }

    /// Remembers cancellation even when it arrives before the detached task is installed.
    private final class PopulationCancellationHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        private var task: Task<Void, Never>?
        var isCancelled: Bool { lock.withLock { cancelled } }
        func set(_ task: Task<Void, Never>) {
            let shouldCancel = lock.withLock { self.task = task; return cancelled }
            if shouldCancel { task.cancel() }
        }
        func cancel() {
            let pending = lock.withLock { cancelled = true; return task }
            pending?.cancel()
        }
        func clear() { lock.withLock { task = nil } }
    }

    // MARK: - #199 resource-read deadline (resources had NO backstop)

    /// Resource reads (`logic://…`) had no deadline wrapper, unlike tool calls.
    /// A read backed by a live AX route (`logic://transport/state`,
    /// `logic://tracks/{i}/regions`) on a wedged/occluded Logic session could
    /// block past the client's read timeout and leave it with NO JSON-RPC
    /// response (#199). This backstop bounds every resource read the same way
    /// the #112 deadline bounds tool calls. Set to match the fast tool tier so a
    /// healthy read (sub-second) can never false-trip; only a genuine hang trips.
    static let resourceReadDeadlineSeconds: Double = 25

    /// Typed `operation_timeout` envelope returned as the resource body when a
    /// read exceeds its deadline — a bounded JSON-RPC response the client can
    /// classify, instead of a hang with no response.
    static func resourceReadTimeoutResult(
        uri: String, seconds: Double, liveness: LogicLiveness = .unavailable,
        timing: [String: Any]? = nil
    ) -> ReadResource.Result {
        // #1565: the phase the read had reached when the deadline fired, and what held the channel.
        // What the timeline attributes is the first likely cause; Logic's CPU and Space follow it.
        var measured = liveness.fields(measured: timing.flatMap(ReadTimeline.measuredCause))
        if let timing { measured["read_timing"] = timing }
        let body = HonestContract.encodeStateC(
            error: .operationTimeout,
            hint: "Resource read \(uri) exceeded the \(Int(seconds))s server-side deadline and was abandoned so the stdio loop stays responsive.",
            extras: measured.merging([
                "uri": uri,
                "timeout_sec": seconds,
                "recovery_hint": "The read reached its finite deadline and terminated without changing Logic; bounded callers may issue a fresh read under their existing policy.",
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
                "safe_to_retry": true,
                "write_attempted": false,
            ] as [String: Any]) { _, new in new }
        )
        return ReadResource.Result(contents: [.text(body, uri: uri, mimeType: "application/json")])
    }

    /// Race a throwing resource read against `resourceReadDeadlineSeconds`. A
    /// genuine read error (invalid URI, etc.) is rethrown unchanged so existing
    /// JSON-RPC error semantics are preserved; only a deadline overrun is
    /// converted into a typed `operation_timeout` resource body. Mirrors
    /// `runWithDeadline` but for the read-only `ReadResource.Result` shape, so
    /// it never touches the mutation gate.
    static func runResourceReadWithDeadline(
        uri: String,
        deadlineOverride: Double? = nil,
        livenessProbe: (@Sendable () -> LogicLiveness)? = nil,
        // #1565: Logic's CPU around this read, from one cumulative counter; no wait. nil in tests.
        cpuObserver: LogicCPUObserver? = nil,
        work: @escaping @Sendable () async throws -> ReadResource.Result
    ) async throws -> ReadResource.Result {
        let deadline = deadlineOverride ?? resourceReadDeadlineSeconds
        // #1565: one phase timeline per read, owned here so the timeout reply can report it too.
        // Logs name the resource without its query (`routeLabel`): a query can carry a prompt or a
        // search the caller typed, and these lines are at the default level.
        let timeline = ReadTimeline()
        let route = ReadTimeline.routeLabel(uri)
        timeline.record("read_start")
        return try await withCheckedThrowingContinuation { continuation in
            let race = ResourceDeadlineRace()
            let timeoutHandle = DeadlineTimeoutHandle()
            let cpuArrival = cpuObserver?.arrive()
            let workTask = Task.detached(priority: .userInitiated) {
                defer { if cpuArrival != nil { cpuObserver?.complete() } }
                do {
                    timeline.record("work_started")
                    let result = try await ReadTimeline.$current.withValue(timeline) { try await work() }
                    let won = race.resume(continuation, returning: result) {
                        // The snapshot the reply carried, when it carried one; logged before the reply.
                        let snapshot = timeline.publishedSnapshot ?? timeline.snapshot()
                        Log.info(ReadTimeline.logLine(route: route, outcome: "ok", snapshot: snapshot), subsystem: "server")
                    }
                    if won { timeoutHandle.cancel() }
                } catch {
                    if race.resume(continuation, throwing: error) { timeoutHandle.cancel() }
                }
            }
            let timeoutTask = DispatchWorkItem {
                // ONE snapshot at the deadline, taken before the liveness probe (whose own 0.2 s
                // sample is not the read's), used for both the reply and the log line.
                let timing = timeline.snapshot()
                let didWin = race.resume(
                    continuation,
                    returning: Self.resourceReadTimeoutResult(
                        uri: uri, seconds: deadline,
                        liveness: livenessProbe?().atDeadline(arrival: cpuArrival, observer: cpuObserver)
                            ?? .unavailable,
                        timing: timing
                    )
                ) {
                    Log.info(ReadTimeline.logLine(route: route, outcome: "timeout", snapshot: timing), subsystem: "server")
                }
                if didWin {
                    workTask.cancel()
                }
            }
            timeoutHandle.set(timeoutTask)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + deadline,
                execute: timeoutTask
            )
        }
    }

    static func isMutatingCommand(tool: String, command: String) -> Bool {
        OperationRegistry.spec(tool: tool, command: command)?.mutability == Mutability.`mutating`
    }

    private static func operationName(tool: String, command: String) -> String {
        command.isEmpty ? tool : "\(tool).\(command)"
    }

    struct DeadlineEffectSnapshot: Sendable {
        var writeAttempted = false
        var importStarted = false
        var lastStage: String?
        var automationCancelled = false
        var menuCancelled = false
        var menuReadbackTimedOut = false
    }

    private final class DeadlineRace: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private var effect = DeadlineEffectSnapshot()
        /// Single-step mutation: the deadline is an ADMISSION deadline. The router boundary is
        /// only a permission check; `write_attempted` starts at the first physical effect, and
        /// once one has started the deadline cannot reply (the worker owns the response).
        let singleStep: Bool
        private var physicalStarted = false
        private let admissionDeadline: ContinuousClock.Instant?
        private let now: @Sendable () -> ContinuousClock.Instant

        private let automation: Bool
        private let menu: Bool
        private var menuReadbackEnd: ContinuousClock.Instant?
        private var cleanupReserved = false
        private var menuChoiceStarted = false
        private var menuExpired = false
        private let ownsGate: @Sendable () -> Bool
        private let retainMenuGate: @Sendable () -> Bool

        init(singleStep: Bool = false, automation: Bool = false, menu: Bool = false, ownsGate: @escaping @Sendable () -> Bool = { true },
             retainMenuGate: @escaping @Sendable () -> Bool,
             admissionDeadline: ContinuousClock.Instant? = nil,
             now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
            self.singleStep = singleStep
            self.automation = automation
            self.menu = menu
            self.ownsGate = ownsGate
            self.retainMenuGate = retainMenuGate
            self.admissionDeadline = admissionDeadline
            self.menuReadbackEnd = menu
                ? admissionDeadline?.advanced(by: .seconds(OperationTraceContext.menuReadbackSeconds)) : nil
            self.now = now
        }

        var physicalEffectStarted: Bool { lock.withLock { physicalStarted || menuChoiceStarted } }

        /// Called immediately before every physical effect of a single-step mutation.
        func admitPhysicalEffect() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            // Past the deadline no NEW effect starts, even when an earlier one already made this
            // worker the owner of the response: it then reads back and reports what it did.
            guard !resumed, admissionDeadline.map({ now() < $0 }) ?? true else { return false }
            physicalStarted = true
            effect.writeAttempted = true
            effect.lastStage = "physical_effect"
            return true
        }

        // Moving the playhead and probing input routing borrow UI before the
        // choice. Their inverses can outlast the ordinary menu readback window.
        // Bound them once from admission. No forward action gets extra time.
        func reserveMenuCleanup(seconds: Int) {
            lock.withLock {
                guard menu, !resumed, !cleanupReserved, let admissionDeadline,
                      now() < admissionDeadline else { return }
                cleanupReserved = true
                menuReadbackEnd = admissionDeadline.advanced(by: .seconds(seconds))
            }
        }

        func readbackDeadline(dismissing: Bool) -> ContinuousClock.Instant? {
            lock.withLock { (menuChoiceStarted || dismissing) ? menuReadbackEnd : nil }
        }

        // The caller, EOF, timer and final AX decision all serialize here.
        // Never cancel the worker: it owns dismissal, restoration and readback.
        func choiceRefusal(before deadline: ContinuousClock.Instant, committing: Bool) -> HonestContract.FailureError? {
            lock.withLock {
                if effect.menuCancelled { return .cancelled }
                // Nested traces may have copied the longer readback deadline.
                let limit = min(deadline, admissionDeadline ?? deadline)
                guard !resumed, !menuExpired, now() < limit else {
                    if menu { menuExpired = true }
                    return .operationTimeout
                }
                guard menu && committing ? retainMenuGate() : ownsGate() else { return .staleSnapshot }
                if menu && committing {
                    menuChoiceStarted = true
                    #if FAULT_TEST_SEAM
                    OperationTraceContext.traceMenuProbe("choice")
                    #endif
                    effect.writeAttempted = true
                    effect.lastStage = "menu_choice"
                }
                return nil
            }
        }

        func cancelChoice() {
            lock.withLock {
                guard !resumed, effect.writeAttempted || admissionDeadline.map({ now() < $0 }) != false else { return }
                if automation { effect.automationCancelled = true }
                if menu && !effect.menuCancelled {
                    effect.menuCancelled = true
                    #if FAULT_TEST_SEAM
                    OperationTraceContext.traceMenuProbe("cancel")
                    #endif
                }
            }
        }

        private func automationStopLocked() -> OperationTraceContext.AutomationStop? {
            if effect.writeAttempted { return nil }
            if effect.automationCancelled { return .cancelled }
            if resumed || admissionDeadline.map({ now() >= $0 }) == true { return .deadline }
            return ownsGate() ? nil : .gateLost
        }

        func automationStop() -> OperationTraceContext.AutomationStop? {
            lock.withLock { automationStopLocked() }
        }

        func claimEffect(_ stage: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !resumed else { return false }
            if singleStep { return true }
            // An unguarded channel can write at dispatch without an AX choice.
            if menu {
                guard !effect.menuCancelled else { return false }
                if let admissionDeadline, now() >= admissionDeadline {
                    menuExpired = true
                    return false
                }
                guard retainMenuGate() else { return false }
            }
            if automation {
                // Channel routing and opening the list are preparation. Only
                // the mode press competes with cancellation for the change.
                guard !effect.writeAttempted else { return false }
                if stage != "automation_change" {
                    return stage != "automation_menu" || automationStopLocked() == nil
                }
                guard automationStopLocked() == nil else { return false }
            }
            effect.writeAttempted = true
            effect.importStarted = effect.importStarted || stage == "midi_import_script"
            effect.lastStage = stage
            return true
        }

        /// Reads before the first effect remain harmless. Once an effect has
        /// begun, however, a timeout winner forbids every later channel/direct
        /// effect from starting in the detached worker.
        func allowsRouteAfterEffect() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if menu { return !resumed }
            return automation ? !resumed && !effect.writeAttempted : !(resumed && effect.writeAttempted)
        }

        enum Timeout {
            case ignore
            case readback(ContinuousClock.Instant)
            case reply(DeadlineEffectSnapshot)
        }

        func claimTimeout(at instant: ContinuousClock.Instant) -> Timeout {
            lock.lock()
            defer { lock.unlock() }
            guard !resumed, !physicalStarted else { return .ignore }
            // Decide under the same lock as the press. Repeated choices cannot
            // move this end, even if the original timer was delivered late.
            #if FAULT_TEST_SEAM
            if menu { OperationTraceContext.traceMenuProbe("deadline") }
            #endif
            if let end = menuReadbackEnd, menuChoiceStarted || cleanupReserved {
                menuExpired = true
                if instant < end, now() < end { return .readback(end) }
                effect.menuReadbackTimedOut = menuChoiceStarted
            }
            resumed = true
            return .reply(effect)
        }

        @discardableResult
        func resume(
            _ continuation: CheckedContinuation<CallTool.Result, Never>,
            returning result: CallTool.Result
        ) -> Bool {
            lock.lock()
            if resumed {
                lock.unlock()
                return false
            }
            resumed = true
            #if FAULT_TEST_SEAM
            if menu, let admissionDeadline, now() >= admissionDeadline {
                OperationTraceContext.traceMenuProbe("deadline")
            }
            #endif
            let menuCancelled = effect.menuCancelled
            let cancelled = effect.automationCancelled || (menuCancelled && menuChoiceStarted)
            let changed = effect.writeAttempted
            let stopped = menuCancelled || menuExpired
            lock.unlock()
            if stopped && !changed {
                var fields: [String: Any] = [:]
                if case .text(let text, _, _)? = result.content.first {
                    fields = decodedJSONObject(text) ?? [:]
                }
                for key in ["state", "success", "error", "hint", "reason", "verified", "recovery_hint"] {
                    fields.removeValue(forKey: key)
                }
                fields["write_attempted"] = false
                continuation.resume(returning: toolStateCResult(menuCancelled ? .cancelled : .operationTimeout,
                    hint: "Stopped before the menu choice.", extras: fields))
                return true
            }
            if cancelled, case .text(let text, _, _)? = result.content.first,
               var fields = decodedJSONObject(text) {
                if changed {
                    fields["cancel_received"] = "after_change"
                    continuation.resume(returning: toolTextResult(HonestContract.jsonString(fields), isError: result.isError == true))
                } else {
                    continuation.resume(returning: toolTextResult(AutomationRefusal.result(.cancelled, fields: fields)))
                }
            } else {
                continuation.resume(returning: result)
            }
            return true
        }
    }

    /// #199 throwing-capable single-winner race for the resource-read deadline.
    /// Like `DeadlineRace` but resumes a `CheckedContinuation<…, Error>` and can
    /// resume with either a value (read success / timeout body) or a thrown
    /// error (genuine read failure), guaranteeing the continuation resumes once.
    private final class ResourceDeadlineRace: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false

        /// `beforeResume` runs only for the winner, after the race is decided and before the caller
        /// resumes, so whatever it emits (the read's log line) is out before the reply is.
        @discardableResult
        func resume(
            _ continuation: CheckedContinuation<ReadResource.Result, Error>,
            returning result: ReadResource.Result,
            beforeResume: () -> Void = {}
        ) -> Bool {
            lock.lock()
            if resumed { lock.unlock(); return false }
            resumed = true
            lock.unlock()
            beforeResume()
            continuation.resume(returning: result)
            return true
        }

        @discardableResult
        func resume(
            _ continuation: CheckedContinuation<ReadResource.Result, Error>,
            throwing error: Error
        ) -> Bool {
            lock.lock()
            if resumed { lock.unlock(); return false }
            resumed = true
            lock.unlock()
            continuation.resume(throwing: error)
            return true
        }
    }

    private final class DeadlineTimeoutHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var task: DispatchWorkItem?
        private var cancelled = false

        func set(_ task: DispatchWorkItem) {
            lock.lock()
            if cancelled {
                lock.unlock()
                task.cancel()
                return
            }
            self.task = task
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let task = self.task
            self.task = nil
            lock.unlock()
            task?.cancel()
        }
    }

    /// #218: MCP list methods paginate everything into a single page — the
    /// server never issues a `nextCursor`. So ANY cursor a client sends is a
    /// stale/fabricated continuation token. Per the MCP pagination guidance,
    /// reject it with `-32602 invalidParams` instead of silently returning the
    /// first page (which makes a fresh read indistinguishable from a broken
    /// continuation and hides client/harness pagination bugs). Absent cursor
    /// (nil) is the normal first-page read and passes.
    static func invalidCursorError(_ cursor: String?, method: String) -> MCPError? {
        guard let cursor else { return nil }
        return .invalidParams(
            "Invalid pagination cursor for \(method): \"\(cursor)\". "
                + "This server returns all results in a single page and never issues a nextCursor, "
                + "so no cursor value is valid."
        )
    }

    /// Protocol-boundary validation for `tools/call`, applied by the SDK
    /// registration wrapper BEFORE dispatch. Returns the JSON-RPC error the
    /// server must raise for a malformed request, or nil when the call is
    /// well-formed enough to dispatch.
    ///
    /// #216 + #217: reject a malformed `tools/call` at the protocol boundary
    /// with `-32602 invalidParams` (not a `result` carrying `isError: true`,
    /// which protocol clients classify as a tool-level failure). Two
    /// malformations, checked in order:
    ///  * #216 — the tool `name` is not a registered tool.
    ///  * #217 — the schema-required `command` argument is missing or empty
    ///    (previously dispatched as an empty command → misleading domain error
    ///    "Unknown system command: ."). Validates command PRESENCE only; a
    ///    present command whose command-specific params are missing (e.g.
    ///    `set_tempo` with no `tempo`) still dispatches and returns the
    ///    dispatcher's typed domain `invalid_params` State C.
    /// Single source of truth for the wire behavior; the registry route's
    /// `"Unknown tool"` result remains only as unreachable defense.
    static func toolCallProtocolError(name: String, arguments: [String: Value]?) -> MCPError? {
        guard ServerCatalog.toolNames.contains(name) else {
            return .invalidParams("Unknown tool: \(name)")
        }
        let command = arguments?["command"]?.stringValue
        if command == nil || command?.isEmpty == true {
            return .invalidParams("Missing required argument 'command' for tool '\(name)'")
        }
        return nil
    }

    static func strictParamValidationResult(
        tool: String,
        command: String,
        params: [String: Value]
    ) -> CallTool.Result? {
        guard let spec = strictValidationSpec(tool: tool, command: command) else { return nil }

        let recognizedParams = spec.allowedParams.union(
            OperationRegistry.dispatcherRejectedParamsByOperation[spec.id] ?? []
        )
        let unknownParams = Set(params.keys).subtracting(recognizedParams).sorted()
        guard !unknownParams.isEmpty else { return nil }

        let allowedParams = spec.allowedParams.sorted()
        return toolInvalidParamsResult(
            "Unknown parameters: \(unknownParams.joined(separator: ", ")). "
                + "Allowed parameters: \(allowedParams.joined(separator: ", ")).",
            extras: [
                "allowed_params": allowedParams,
                "operation": spec.id.rawValue,
                "unknown_params": unknownParams,
                "write_attempted": false,
            ]
        )
    }

    static func strictParamContainerValidationResult(
        tool: String,
        command: String,
        params: Value?
    ) -> CallTool.Result? {
        guard let spec = strictValidationSpec(tool: tool, command: command),
              let params,
              params.objectValue == nil else {
            return nil
        }
        return toolInvalidParamsResult(
            "Parameters for \(spec.id.rawValue) must be an object.",
            extras: [
                "expected_params_type": "object",
                "operation": spec.id.rawValue,
                "write_attempted": false,
            ]
        )
    }

    private static func strictValidationSpec(tool: String, command: String) -> OperationSpec? {
        guard FeatureFlags.adr003StrictParams,
              let spec = OperationRegistry.spec(tool: tool, command: command),
              !OperationRegistry.strictParamValidationOptOuts.contains(spec.id) else {
            return nil
        }
        return spec
    }

    private func registerTools(
        dialogPresent: @escaping @Sendable () -> Bool = { AXLogicProElements.dialogPresent() }
    ) async {
        let handlers = makeHandlers(dialogPresent: dialogPresent, waitForStartup: true)
        await server.withMethodHandler(ListTools.self) { params in
            if let error = Self.invalidCursorError(params.cursor, method: "tools/list") { throw error }
            return await handlers.listTools(params)
        }
        await server.withMethodHandler(CallTool.self) { params in
            // #216/#217: reject a malformed tools/call (unknown tool name or
            // missing/empty required command) with a JSON-RPC error before dispatch.
            if let error = Self.toolCallProtocolError(name: params.name, arguments: params.arguments) {
                throw error
            }
            #if DEBUG
            let command = params.arguments?["command"]?.stringValue ?? ""
            return await LanguageTrace.call(command.isEmpty ? params.name : params.name + "." + command) {
                await handlers.callTool(params)
            }
            #else
            return await handlers.callTool(params)
            #endif
        }
    }

    /// #1911: a tool call needs the MIDI ports, channels and poller. It waits for bring-up up to
    /// `timeout` and, when bring-up failed or is still running, says so instead of dispatching.
    static func startupNotReadyResult(
        tool: String,
        readiness: StartupReadiness,
        timeout: Double
    ) async -> CallTool.Result? {
        guard let body = await startupNotReadyBody(subject: ["tool": tool], readiness: readiness, timeout: timeout) else {
            return nil
        }
        return toolTextResult(body, isError: true)
    }

    /// The State C body shared by `tools/call` and `resources/read`, or nil once bring-up is ready.
    static func startupNotReadyBody(
        subject: [String: Any],
        readiness: StartupReadiness,
        timeout: Double
    ) async -> String? {
        let outcome = readiness.current == .ready ? .ready : await readiness.wait(timeout: timeout)
        switch outcome {
        case .ready:
            return nil
        case .reserved:
            return HonestContract.encodeStateC(
                error: .channelsExhausted,
                hint: "Another program has reserved Logic. Nothing was dispatched. Retry after it releases Logic.",
                extras: subject.merging([
                    "startup_readiness": "reserved",
                    "write_attempted": false,
                    "safe_to_retry": true,
                ]) { current, _ in current }
            )
        case .pending:
            return HonestContract.encodeStateC(
                error: .channelsExhausted,
                hint: "The server is still bringing up its MIDI ports and channels after \(Int(timeout.rounded()))s; nothing was dispatched. Retry shortly.",
                extras: subject.merging([
                    "startup_readiness": "timed_out",
                    "write_attempted": false,
                    "safe_to_retry": true,
                ]) { current, _ in current }
            )
        case .failed(let reason):
            return HonestContract.encodeStateC(
                error: .channelsExhausted,
                hint: "Server start-up did not bring up its MIDI ports and channels: \(reason). Nothing was dispatched.",
                extras: subject.merging([
                    "startup_readiness": "failed",
                    "startup_failure": reason,
                    "write_attempted": false,
                    "safe_to_retry": false,
                ]) { current, _ in current }
            )
        }
    }

    // MARK: - Resource Registration (19 resources + 12 templates)

    private func registerResources() async {
        let handlers = makeHandlers()
        let subscriptions = self.resourceSubscriptions
        let cache = self.cache, router = self.router
        await server.withMethodHandler(ListResources.self) { params in
            if let error = Self.invalidCursorError(params.cursor, method: "resources/list") { throw error }
            return await handlers.listResources(params)
        }

        let readiness = startupReadiness
        let readinessTimeout = startupReadinessTimeout
        await server.withMethodHandler(ReadResource.self) { params in
            let catalog = readiness.current == .pending ? try ResourceHandlers.catalogRead(uri: params.uri) : nil
            guard catalog != nil || readiness.current != .pending || ResourceHandlers.hasReadRoute(params.uri) else {
                throw MCPError.invalidParams("Unknown resource URI: \(params.uri)")
            }
            // #1911: live state is not readable before bring-up; say so instead of an empty answer.
            if let body = await Self.startupNotReadyBody(
                subject: ["uri": params.uri], readiness: readiness, timeout: readinessTimeout
            ) {
                return .init(contents: [.text(body, uri: params.uri, mimeType: "application/json")])
            }
            if let catalog {
                await cache.recordToolAccess()
                return catalog
            }
            #if DEBUG
            return try await LanguageTrace.call(params.uri) { try await handlers.readResource(params) }
            #else
            return try await handlers.readResource(params)
            #endif
        }

        await server.withMethodHandler(ListResourceTemplates.self) { params in
            if let error = Self.invalidCursorError(params.cursor, method: "resources/templates/list") { throw error }
            return await handlers.listResourceTemplates(params)
        }

        let registry = self.targetRegistry, reader = self.projectFileReader
        await server.withMethodHandler(ResourceSubscribe.self) { params in
            let uri = params.uri
            guard ResourceSubscriptionCatalog.isSubscribable(uri) else {
                throw MCPError.invalidParams("No publisher for \(uri). Use resources/read instead.")
            }
            if let body = await Self.startupNotReadyBody(
                subject: ["uri": uri], readiness: readiness, timeout: readinessTimeout
            ) {
                throw MCPError.internalError(body)
            }
            try await subscriptions.subscribe(uri: uri) {
                try await Self.runResourceReadWithDeadline(uri: uri) {
                    try await ResourceHandlers.read(uri: uri, cache: cache, router: router,
                        targetRegistry: registry, fileReader: reader, countsAsAccess: false)
                }
            }
            return Empty()
        }

        await server.withMethodHandler(ResourceUnsubscribe.self) { params in
            try await subscriptions.unsubscribe(uri: params.uri)
            return Empty()
        }
    }

    private func registerPrompts() async {
        await server.withMethodHandler(ListPrompts.self) { params in
            if let error = Self.invalidCursorError(params.cursor, method: "prompts/list") { throw error }
            return WorkflowPromptProvider.list()
        }

        await server.withMethodHandler(GetPrompt.self) { params in
            try WorkflowPromptProvider.get(name: params.name)
        }
    }

    // MARK: - Server Lifecycle

    func compositionSnapshot() -> ServerCompositionSnapshot {
        ServerCatalog.snapshot(channelIDs: registeredChannels().map(\.id))
    }

    /// Keeps the injected maintenance actions ordered: cleanup first, then modifier recovery.
    /// The direct test verifies invocation and order of those callbacks only; it does not exercise
    /// their production implementations or prove that `start()` remains wired to this helper.
    static func performStartupMaintenance(
        cleanupOrphans: () -> Void,
        recoverModifier: () -> Void
    ) {
        cleanupOrphans()
        recoverModifier()
    }

    /// Startup housekeeping that must not gate serving.
    ///
    /// `SMFWriter.cleanupStartupOrphanFiles` enumerates the user temporary directory, and the size
    /// of that directory is not this process's to bound. Measured 2026-09-13 it held 141,673
    /// entries — most of them fixture directories left behind by this project's own test suite —
    /// and `sample` caught the server still inside `start()` EIGHT SECONDS after launch, with
    /// 4,369 of 4,369 main-thread stacks in `getattrlistbulk` under `contentsOfDirectory`. The
    /// first operation of the session was already waiting on it. With a screen recording running
    /// beside it, that delay was the difference between a 3.5s `goto_position` and a 25s deadline
    /// abandonment, which is how a live harness came to report its own instrument as a product
    /// failure in German.
    ///
    /// Nothing depends on the sweep having finished — it removes directories older than five
    /// minutes, so a later sweep removes exactly what an earlier one would have. The modifier
    /// recovery beside it stays synchronous, because THAT one is a precondition: a stuck modifier
    /// must be released before this process sends any key.
    static func scheduleBackgroundOrphanCleanup(_ cleanup: @escaping @Sendable () -> Void) {
        guard orphanSweepIsDue() else { return }
        DispatchQueue.global(qos: .utility).async(execute: cleanup)
    }

    /// How often the orphan sweep may run, across every server process this user starts.
    static let orphanSweepInterval: TimeInterval = 3600

    /// Whether the sweep is due, and claim it if so.
    ///
    /// Moving the sweep off the startup thread was not enough on its own, and the second
    /// measurement said why: while it enumerated, `DialogIssuanceLedger.create()` sat in `open(2)`
    /// and `goto_position` still hit its deadline — `sample` put 4,431 of 4,440 stacks on the
    /// sweeping thread in `getattrlistbulk` and 476 on the operation's blocked `open`. Taking a
    /// cost off the critical path is not the same as not paying it.
    ///
    /// What makes the cost avoidable is that nothing about it is per-process. The sweep removes
    /// temporary directories older than five minutes; whether it runs at THIS start or the next
    /// one changes nothing a caller can observe. A live session starts many servers — every live
    /// harness run starts one — so once per process meant paying an unbounded directory
    /// enumeration over and over for the same handful of files.
    ///
    /// The marker is advisory and deliberately not locked: two servers racing at the same second
    /// may both sweep, which costs a duplicate enumeration and corrupts nothing. It is named so
    /// the sweep itself does not match and delete it.
    static func orphanSweepIsDue(
        now: Date = Date(),
        markerURL: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("logic-pro-mcp-orphan-sweep-\(getuid()).marker"),
        interval: TimeInterval? = nil
    ) -> Bool {
        let due = interval ?? orphanSweepInterval
        let manager = FileManager.default

        // What is at that path is not automatically ours. It sits at a predictable, uid-derived
        // name in a directory this process does not own, so anything there is INPUT: a directory,
        // a symlink, or a file belonging to somebody else. Take it only if it is a regular file
        // this uid owns; otherwise replace it, and if it cannot be replaced, do not sweep.
        var info = stat()
        if lstat(markerURL.path, &info) == 0 {
            let isOurRegularFile = (info.st_mode & S_IFMT) == S_IFREG && info.st_uid == getuid()
            if isOurRegularFile {
                let sweptAt = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
                let elapsed = now.timeIntervalSince(sweptAt)
                // `elapsed < due` alone is not "recently swept": a marker stamped in the FUTURE
                // gives a NEGATIVE elapsed, which satisfies that comparison forever and silences
                // the sweep for good. A timestamp ahead of now is not a reading about the past.
                if elapsed >= 0, elapsed < due { return false }
            } else if (try? manager.removeItem(at: markerURL)) == nil {
                return false
            }
        }

        // Claim it BEFORE sweeping. A sweep that stamped the marker on completion would let every
        // server started during a slow sweep start its own. A claim that FAILS means the throttle
        // is not in force, so the sweep is skipped rather than run by everyone — this is
        // housekeeping, and the honest failure direction is to do less of it, not more.
        guard manager.createFile(atPath: markerURL.path, contents: Data(),
                                 attributes: [.posixPermissions: 0o600]) else {
            return false
        }
        return true
    }

    func start() async throws {
        #if FAULT_TEST_SEAM
        OperationTraceContext.traceMenuProbe("ready")
        #endif
        await sagaJournal.clear()
        OperationHandlerRegistry.validate()
        let plan = runtimePlan()
        try await plan.run()
    }

    private nonisolated static func maintain(_ overrides: LogicProServerRuntimeOverrides?) {
        if let overrides {
            overrides.cleanupStartupArtifacts?()
        } else {
            Self.performStartupMaintenance(
                cleanupOrphans: {
                    Self.scheduleBackgroundOrphanCleanup { SMFWriter.cleanupStartupOrphanFiles() }
                },
                recoverModifier: { StuckModifierRecovery.recoverIfNeeded() }
            )
        }
    }

    /// Tear down the server in the same order that `ServerRuntimePlan.run`
    /// uses on its happy path: poller → channels → ports. Idempotent — actors
    /// underneath swallow repeat stop calls. Used by the SIGTERM/SIGINT path
    /// in `MainEntrypoint` so signal-driven shutdown actually cleans up the
    /// virtual MIDI ports, AX poller, and channel transports instead of
    /// leaking them on `exit(0)`.
    func stop() async {
        startupReadiness.close()
        guard startupReadiness.disarm() != nil else { return }
        await sagaJournal.clear()
        if let stopPoller = runtimeOverrides?.stopPoller {
            await stopPoller()
        } else {
            await poller.stopImmediately()
        }
        if let stopChannels = runtimeOverrides?.stopChannels {
            await stopChannels()
        } else {
            await router.stopAll(excluding: [.accessibility])
        }
        if let stopPorts = runtimeOverrides?.stopPorts {
            await stopPorts()
        } else {
            await portManager.stop()
        }
        await resourceSubscriptions.clear()
    }

    /// The mutating operation still under way, if any (#1565 disconnect drain).
    nonisolated func inFlightMutation() -> String? {
        mutationGate.entitledHolderOperation()
    }

    func startProtocolProbe(
        transport: any Transport,
        dialogPresent: @escaping @Sendable () -> Bool = { false }
    ) async throws {
        await sagaJournal.clear()
        OperationHandlerRegistry.validate()
        // The probe brings up no hardware, so tool calls must not wait for bring-up (#1911).
        startupReadiness.markReady()
        await registerTools(dialogPresent: dialogPresent)
        await registerResources()
        await registerPrompts()
        try await server.start(transport: HandshakeTransport(transport))
    }

    func stopProtocolProbe() async {
        await sagaJournal.clear()
        await server.stop()
        await resourceSubscriptions.clear()
    }

    /// #1077: the channel the server builds is the one that reads the modal set after a press.
    var mcuObservesModalAfterAutomationPressForTesting: Bool {
        mcuChannel.observesModalAfterAutomationPress
    }

    func replaceTracksForTesting(_ tracks: [TrackState]) async {
        await cache.updateTracks(tracks)
    }

    func publishResourceChangesForTesting(_ cacheKeys: [ResourceCacheKey]) async {
        let targetRegistry = self.targetRegistry
        let projectFileReader = self.projectFileReader
        await resourceNotifier.publishChangedResources(
            cacheKeys: cacheKeys,
            cache: cache,
            router: router,
            readResource: { uri, cache, router in
                try await ResourceHandlers.read(
                    uri: uri,
                    cache: cache,
                    router: router,
                    targetRegistry: targetRegistry,
                    fileReader: projectFileReader,
                    countsAsAccess: false
                )
            }
        ) { uri in
            try await server.notify(ResourceUpdatedNotification.message(.init(uri: uri)))
        }
    }

    func runtimePlan() -> ServerRuntimePlan {
        let server = self.server
        let router = self.router
        let poller = self.poller
        let portManager = self.portManager
        let readiness = startupReadiness
        let channels = registeredChannels()
        let snapshot = ServerCatalog.snapshot(channelIDs: channels.map(\.id))

        return ServerRuntimePlan(
            startPorts: {
                Self.maintain(self.runtimeOverrides)
                if let startPorts = self.runtimeOverrides?.startPorts {
                    try await startPorts()
                } else {
                    do {
                        try await portManager.start(readiness: readiness)
                    } catch {
                        Log.warn("MIDI port manager unavailable — continuing degraded: \(error)", subsystem: "server")
                    }
                }
            },
            registerChannels: {
                if let registerChannels = self.runtimeOverrides?.registerChannels {
                    await registerChannels()
                } else {
                    for channel in channels {
                        await router.register(channel)
                    }
                }
            },
            startChannels: {
                if let startChannels = self.runtimeOverrides?.startChannels {
                    return await startChannels()
                }
                return await router.startAll(readiness: readiness)
            },
            startPoller: {
                if let startPoller = self.runtimeOverrides?.startPoller {
                    await startPoller()
                } else {
                    await poller.start(readiness: readiness)
                }
            },
            registerHandlers: {
                if let registerHandlers = self.runtimeOverrides?.registerHandlers {
                    await registerHandlers()
                } else {
                    await self.registerTools()
                    await self.registerResources()
                    await self.registerPrompts()
                }
            },
            serve: { readiness in
                if let serve = self.runtimeOverrides?.serve {
                    try await serve(readiness)
                } else {
                    Log.info(snapshot.startupBanner, subsystem: "server")
                    // #220: serialize stdout frame writes so concurrent large
                    // responses can never interleave/corrupt the newline-
                    // delimited stream (the SDK StdioTransport's reentrant
                    // partial-write retry allows that under concurrency).
                    // #1565: the transport reports a client that is gone, so the process exits
                    // instead of polling Logic for days as an orphan (see ClientDisconnect).
                    let transport: any Transport = self.runtimeOverrides?.makeTransport?()
                        ?? SerializedStdioTransport(onPeerGone: { ClientDisconnect.report($0) },
                                                    responseLedger: ClientDisconnect.responses)
                    try await server.start(transport: HandshakeTransport(transport))
                    await server.waitUntilCompleted()
                    // The end of the input is not the end of the work: replies may still be owed
                    // and a mutation may hold the gate. When the entry point owns teardown, the
                    // runtime plan's own stop sequence must not run under that drain (#1565
                    // review STDIO-002), so this waits for the process exit instead of returning.
                    if ClientDisconnect.ownsTeardown { await ClientDisconnect.parkUntilExit() }
                }
            },
            stopPoller: {
                await self.sagaJournal.clear()
                if let stopPoller = self.runtimeOverrides?.stopPoller {
                    await stopPoller()
                } else {
                    await poller.stopImmediately()
                }
                await self.resourceSubscriptions.clear()
            },
            stopChannels: {
                if let stopChannels = self.runtimeOverrides?.stopChannels {
                    await stopChannels()
                } else {
                    await router.stopAll(excluding: [.accessibility])
                }
            },
            stopPorts: {
                if let stopPorts = self.runtimeOverrides?.stopPorts {
                    await stopPorts()
                } else {
                    await portManager.stop()
                }
            },
            startupError: {
                StartupError.channelStartupFailed($0)
            },
            readiness: startupReadiness,
            usage: runtimeOverrides == nil ? LogicUseLock() : nil
        )
    }

    private func registeredChannels() -> [any Channel] {
        [
            mcuChannel,
            keyCommandsChannel,
            scripterChannel,
            oscChannel,
            coreMIDIChannel,
            axChannel,
            cgEventChannel,
            appleScriptChannel,
        ]
    }
}

// MARK: - Production Transports

/// Real MIDI transport for MCU channel using MIDIPortManager.
actor ProductionMCUTransport: MCUTransportProtocol {
    /// A callback must finish promptly even if a source presents a large valid
    /// event list. This is a work bound, not malformed input: normal MCU
    /// traffic is one packet per callback and the #683 harness sends 142
    /// packets over 1.42 seconds. A valid list above this count delivers its
    /// bounded prefix and reports only its omitted suffix; malformed packet
    /// structure still fails MCU closed through `MCUFeedbackIngressSnapshot`.
    private static let maximumPacketsPerReceiveCallback = 64
    private static let maximumWordsPerPacket = 64

    // v3.8.0 (P1 restart fix) — the CURRENT callback sinks, held in a stable
    // lock-guarded box rather than captured by value inside the CoreMIDI
    // callback. `MIDIPortManager.createBidirectionalPort` REUSES an existing
    // destination on restart WITHOUT re-registering the callback, so the
    // closure installed by the FIRST start() is the one CoreMIDI keeps firing.
    // If that closure captured any sink by value it would forever route into
    // the first (now-finished) AsyncStream continuation — every feedback event
    // or ingress-drop report after any stop→start silently dropped. Holding
    // every callback output in a box that the callback dereferences per event
    // lets a restart's fresh continuation and health sink be picked up by the
    // reused callback. The box is read on the
    // CoreMIDI real-time thread, so access is NSLock-guarded and lock-light:
    // the lock spans only the pointer read/write, never the delivery call.
    private final class FeedbackSink: @unchecked Sendable {
        private let lock = NSLock()
        private var eventSink: (@Sendable (MIDIFeedback.Event) -> Void)?
        private var ingressDropSink: (@Sendable (UInt64) -> Void)?
        private var callbackWorkBudgetDropSink: (@Sendable (UInt64) -> Void)?

        func set(
            onReceive: (@Sendable (MIDIFeedback.Event) -> Void)?,
            onIngressDrop: (@Sendable (UInt64) -> Void)?,
            onCallbackWorkBudgetDrop: (@Sendable (UInt64) -> Void)?
        ) {
            lock.lock()
            eventSink = onReceive
            ingressDropSink = onIngressDrop
            callbackWorkBudgetDropSink = onCallbackWorkBudgetDrop
            lock.unlock()
        }

        func deliver(_ event: MIDIFeedback.Event) {
            lock.lock()
            let current = eventSink
            lock.unlock()
            current?(event)
        }

        func recordIngressDrop(_ count: UInt64) {
            lock.lock()
            let current = ingressDropSink
            lock.unlock()
            current?(count)
        }

        func recordCallbackWorkBudgetDrop(_ count: UInt64) {
            lock.lock()
            let current = callbackWorkBudgetDropSink
            lock.unlock()
            current?(count)
        }

    }

    private let portManager: any VirtualPortManaging
    private let packetSink: @Sendable (MIDIEndpointRef, [UInt8]) -> OSStatus
    private let feedbackSink = FeedbackSink()
    private var port: MIDIPortManager.MIDIPortPair?

    init(
        portManager: any VirtualPortManaging,
        packetSink: @escaping @Sendable (MIDIEndpointRef, [UInt8]) -> OSStatus = emitMIDIPacket
    ) {
        self.portManager = portManager
        self.packetSink = packetSink
    }

    func send(_ bytes: [UInt8]) async {
        _ = await sendReportingStatus(bytes)
    }

    func sendReportingStatus(_ bytes: [UInt8]) async -> Bool {
        guard let source = port?.source else {
            Log.warn("MCU port not started — dropping \(bytes.count) bytes", subsystem: "mcu")
            return false
        }
        let status = packetSink(source, bytes)
        MCUTrace.emit(.tx, bytes)
        if status != noErr { Log.warn("MCU MIDIReceived failed with status \(status)", subsystem: "mcu") }
        return status == noErr
    }

    func unplug() async {
        port = nil
        await portManager.removePort(name: "LogicProMCP-MCU-Internal")
    }

    func endpointCensus() async -> VirtualMIDIEndpointCensus {
        await portManager.endpointCensus(name: "LogicProMCP-MCU-Internal")
    }

    func start(onReceive: @escaping @Sendable (MIDIFeedback.Event) -> Void) async throws {
        try await start(
            onReceive: onReceive,
            onIngressDrop: { _ in },
            onCallbackWorkBudgetDrop: { _ in }
        )
    }

    func start(
        onReceive: @escaping @Sendable (MIDIFeedback.Event) -> Void,
        onIngressDrop: @escaping @Sendable (UInt64) -> Void
    ) async throws {
        try await start(
            onReceive: onReceive,
            onIngressDrop: onIngressDrop,
            onCallbackWorkBudgetDrop: { _ in }
        )
    }

    func start(
        onReceive: @escaping @Sendable (MIDIFeedback.Event) -> Void,
        onIngressDrop: @escaping @Sendable (UInt64) -> Void,
        onCallbackWorkBudgetDrop: @escaping @Sendable (UInt64) -> Void
    ) async throws {
        // Publish the new sink BEFORE (re)creating the port so a reused
        // destination's already-registered callback immediately routes feedback
        // into this start()'s AsyncStream continuation.
        feedbackSink.set(
            onReceive: onReceive,
            onIngressDrop: onIngressDrop,
            onCallbackWorkBudgetDrop: onCallbackWorkBudgetDrop
        )
        // Capture the stable box (NOT callback closures by value, NOT `self`):
        // the callback registered here may be reused verbatim across restarts,
        // so it must dereference whichever sinks are current at delivery time.
        let sink = feedbackSink
        do {
            guard ChannelRouter.mcuUsePermitted else { throw CancellationError() }
            port = try await portManager.createBidirectionalPort(name: "LogicProMCP-MCU-Internal") { eventList, _ in
                // Parse UMP event list → MIDI 1.0 bytes → MIDIFeedback.Event
                // Use original eventList pointer (not a stack copy) for safe traversal
                let declaredPackets = Int(eventList.pointee.numPackets)
                guard declaredPackets > 0 else { return }
                let packetsToRead = min(declaredPackets, Self.maximumPacketsPerReceiveCallback)
                var packetPtr = UnsafeRawPointer(eventList)
                    .advanced(by: MemoryLayout.offset(of: \MIDIEventList.packet)!)
                    .assumingMemoryBound(to: MIDIEventPacket.self)
                for packetIndex in 0..<packetsToRead {
                    let declaredWords = Int(packetPtr.pointee.wordCount)
                    // Do not call MIDIEventPacketNext after a word-count
                    // violation: that macro advances by the untrusted declared
                    // count. Every unprocessed declared packet is actually
                    // lost, so report that exact suffix rather than one token.
                    guard declaredWords <= Self.maximumWordsPerPacket else {
                        sink.recordIngressDrop(UInt64(declaredPackets - packetIndex))
                        return
                    }
                    let wordCount = declaredWords
                    if wordCount > 0 {
                        // UMP WORDS, converted — not the words' memory image. Measured 2026-09-08:
                        // slicing the image handed a MIDI 1.0 parser `[data2, data1, status, …]`,
                        // so 161 packets from Logic produced 8 events instead of 112 and every
                        // fader echo was dropped by the two-data-byte guard.
                        let umpWords: [UInt32] = withUnsafeBytes(of: packetPtr.pointee.words) { raw in
                            Array(raw.bindMemory(to: UInt32.self).prefix(wordCount))
                        }
                        let converted = MIDIFeedback.midi1Bytes(fromUMPWords: umpWords)
                        let bytes = converted.bytes
                        // Words this converter does not read — SysEx7 today, and anything else
                        // Logic sends that is not MIDI 1.0 channel voice or system. A known gap
                        // rather than an error, and it goes on the TRACE gate, which is off unless
                        // asked for.
                        //
                        // Two shapes were wrong here before. The first set a sink `FeedbackSink()`
                        // never supplied, so the count reached nothing while a comment promised a
                        // health field. The second replaced it with `Log.info`, which is worse than
                        // silent: CoreMIDI documents this block as real-time and non-blocking, and
                        // that call takes locks and writes stderr synchronously, so a backpressured
                        // stderr stalls the callback and delays the valid feedback in this very
                        // packet. Publishing the count properly needs a field on
                        // `MCUFeedbackIngressSnapshot` and is a separate change.
                        if converted.unconverted > 0 {
                            MCUTrace.note("\(converted.unconverted) word(s) not read")
                        }
                        // The trace shows what the PARSER sees, which after this change is the
                        // converted stream rather than the raw words.
                        MCUTrace.emit(.rx, bytes)
                        // v3.8.0 (WS6 / AC1) — deliver each parsed event to the
                        // CURRENT sink SYNCHRONOUSLY in arrival order. The
                        // previous per-event `Task { self.onReceive?(event) }`
                        // hop admitted events out of order (the 2-site race), so
                        // there is NO per-event Task here — FIFO is preserved.
                        // `sink` is a stable box (see FeedbackSink), so a restart
                        // that reuses this very callback still delivers into the
                        // fresh AsyncStream yield. Packets arriving after stop()
                        // read a nil sink (box cleared) and are dropped.
                        for event in MIDIFeedback.parseBytes(bytes) {
                            sink.deliver(event)
                        }
                    }
                    if packetIndex + 1 < packetsToRead {
                        packetPtr = UnsafePointer(MIDIEventPacketNext(packetPtr))
                    }
                }
                if declaredPackets > packetsToRead {
                    // The list's declared shape was valid enough to traverse a
                    // bounded prefix. Its suffix is intentionally omitted to
                    // keep this callback finite, reported non-fatally as the
                    // exact number of events that did not reach the ingress.
                    sink.recordCallbackWorkBudgetDrop(UInt64(declaredPackets - packetsToRead))
                }
            }
        } catch {
            Log.warn("MCU port creation failed: \(error)", subsystem: "mcu")
            throw error
        }
    }

    func stop() async {
        // Clear the sink first so any packet delivered on a reused destination
        // after stop() reads nil and is dropped (post-stop-ignored contract),
        // then release the port reference.
        feedbackSink.set(onReceive: nil, onIngressDrop: nil, onCallbackWorkBudgetDrop: nil)
        port = nil
    }
}

/// Real MIDI transport for KeyCmd/Scripter channels — send-only.
actor ProductionKeyCmdTransport: KeyCmdTransportProtocol {
    private let portManager: any VirtualPortManaging
    private let portName: String
    private let packetSink: @Sendable (MIDIEndpointRef, [UInt8]) -> OSStatus
    private var port: MIDIPortManager.MIDIPortPair?
    private var startupError: String?

    init(
        portManager: any VirtualPortManaging,
        portName: String = MIDIKeyCommandBindingHistory.port,
        packetSink: @escaping @Sendable (MIDIEndpointRef, [UInt8]) -> OSStatus = emitMIDIPacket
    ) {
        self.portManager = portManager
        self.portName = portName
        self.packetSink = packetSink
    }

    func prepare() async throws {
        guard port == nil else { return }
        do {
            port = try await portManager.createSendOnlyPort(name: portName)
            startupError = nil
        } catch {
            startupError = "Failed to create virtual MIDI port '\(portName)': \(error)"
            Log.warn("KeyCmd port creation failed: \(error)", subsystem: "keycmd")
            throw error
        }
    }

    func send(_ bytes: [UInt8]) async throws {
        try await prepare()
        try emitPrepared(bytes)
    }

    func sendPreparedLearn(_ bytes: [UInt8], stillArmed: @Sendable () -> Bool) throws {
        guard !Task.isCancelled, stillArmed(), !Task.isCancelled else { throw CancellationError() }
        try emitPrepared(bytes)
    }

    private func emitPrepared(_ bytes: [UInt8]) throws {
        guard let source = port?.source else {
            throw NSError(domain: "LogicProMCP.ProductionKeyCmdTransport", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Virtual MIDI port '\(portName)' is unavailable"
            ])
        }
        let status = packetSink(source, bytes)
        guard status == noErr else {
            throw NSError(domain: "LogicProMCP.ProductionKeyCmdTransport", code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "MIDIReceived failed with status \(status) on '\(portName)'"
            ])
        }
    }

    func readiness() async -> KeyCmdTransportReadiness {
        if let port {
            return KeyCmdTransportReadiness(
                available: true,
                detail: "Virtual MIDI port '\(port.name)' is ready"
            )
        }
        if let startupError {
            return KeyCmdTransportReadiness(available: false, detail: startupError)
        }
        return KeyCmdTransportReadiness(
            available: false,
            detail: "Virtual MIDI port '\(portName)' has not been prepared"
        )
    }

    func stop() async {
        port = nil
        startupError = nil
    }
}
