import Foundation

enum OperationTraceParentBoundary {
    @TaskLocal static var onWriteBoundary: (@Sendable () async -> Void)?
}

/// #389: arm/commit carrier for `write_boundary.crossed`.
///
/// The phase used to be recorded by the dispatcher *before* it routed, which
/// made it a claim of intent rather than an observation: a route that resolved
/// no channel (unknown op, empty chain, unregistered/unhealthy channel, or a
/// preflight skip) still stamped a boundary it never crossed. The dispatcher now
/// only ARMS the boundary; the router COMMITS it at the first channel that is
/// actually dispatched, so the phase can only appear when a channel executed.
///
/// The arm is deliberately scoped to exactly ONE `router.route` call (see
/// `withWriteBoundaryArmed`) and is cleared on scope exit whether or not the
/// commit fired. A sticky, op-lifetime arm is FORBIDDEN: dispatchers that read
/// before they write (the `toggle_metronome` read-then-write class) would commit
/// the boundary onto the *pre-read's* channel.started — a false boundary earlier
/// than the write. TaskLocal scoping makes that structurally impossible instead
/// of relying on call-site ordering staying as it is today.
final class OperationTraceWriteBoundaryArm: @unchecked Sendable {
    /// Sibling TaskLocal, never state on `ChannelRouter` (a shared actor would
    /// leak arms across concurrent ops) nor on `OperationTraceStore`.
    @TaskLocal static var current: OperationTraceWriteBoundaryArm?

    private let lock = NSLock()
    private let traceID: TraceID?
    private let deadlineStage: String
    private var committed = false

    init(traceID: TraceID?, deadlineStage: String) {
        self.traceID = traceID
        self.deadlineStage = deadlineStage
    }

    /// Once-commit bit: true for the first armed channel.started only, so a
    /// fallback chain that retries on a second channel records one boundary.
    private func claimCommit() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if committed { return false }
        committed = true
        return true
    }

    /// Called at each channel.started. A read normally has no arm, but a
    /// menu-capable read can still actuate the UI through another channel.
    static func commitIfArmed(route: (operation: String, channel: any Channel)? = nil) async -> Bool {
        let menuRoute = OperationTraceContext.current?.menuRoute
        let guardedChoice: Bool
        if let route, route.operation == menuRoute {
            // An ID alone proves nothing: a replacement can use the AX ID.
            guardedChoice = route.channel is AccessibilityChannel
            #if FAULT_TEST_SEAM
            if guardedChoice { OperationTraceContext.traceMenuProbe("route") }
            #endif
            // Library and inventory dispatch without an arm. OSC inventory can
            // select a track and switch pages before any AX fallback.
            if current == nil {
                return guardedChoice ? OperationTraceContext.canPrepareMenu
                    : OperationTraceContext.claimDeadlineEffect("routed_write")
            }
        } else {
            guardedChoice = false
        }
        guard let arm = current else { return true }
        // ControlSelection rechecks the same dispatch. A fallback always supplies
        // a new route and must claim its own effect, even on a committed arm.
        let recheck = route == nil && menuRoute != nil && arm.lock.withLock { arm.committed }
        if guardedChoice || recheck {
            guard OperationTraceContext.canPrepareMenu else { return false }
        } else {
            guard OperationTraceContext.claimDeadlineEffect(arm.deadlineStage) else { return false }
        }
        guard arm.claimCommit() else { return true }
        // Saga parents inherit the corrected timing through the same hook the
        // pre-route emit used, so a child's first real write moves the parent
        // boundary too.
        if let onWriteBoundary = OperationTraceParentBoundary.onWriteBoundary {
            await onWriteBoundary()
        }
        // Explicit ID: `OperationTraceContext.record` no-ops when the op's
        // trace is not registered in this task's context (dispatcher-scoped
        // tests, saga children), but the boundary is still honest there.
        guard let traceID = arm.traceID else { return true }
        await OperationTraceStore.shared.record(traceID, phase: .writeBoundaryCrossed)
        return true
    }

    /// Arm the boundary for the duration of `route` only.
    static func armed<T>(
        _ traceID: TraceID?,
        deadlineStage: String = "routed_write",
        _ route: () async -> T
    ) async -> T {
        await $current.withValue(OperationTraceWriteBoundaryArm(
            traceID: traceID,
            deadlineStage: deadlineStage
        )) {
            await route()
        }
    }
}

/// ADR-005: task-scoped carrier that lets deep seams (router, channels,
/// verification polls, saga) record onto the active operation trace without
/// threading a TraceID through every signature. The server opens one scope
/// per tool call (inside the deadline task — `Task.detached` severs TaskLocal
/// inheritance, so the scope must live within the detached work); the
/// dispatcher's trace start registers into it. Saga child dispatches open a
/// nested scope with a fresh box carrying the parent's trace ID so child
/// traces correlate instead of clobbering the parent registration.
final class OperationTraceContext: @unchecked Sendable {
    #if FAULT_TEST_SEAM
    // The opt-in live probe serializes requests and tails a private stderr file.
    // Observe admission and cancellation under the same lock, without a test pause.
    private static let menuProbeEnabled = ProcessInfo.processInfo.environment["LOGIC_MCP_MENU_PROBE"] == "1"
    private var pendingMenuPress = false

    // Record completion of the first native action after admission. A
    // cancellation inside the native call cannot establish a late placement.
    static func menuPressReturned() {
        guard menuProbeEnabled, let context = current else { return }
        let pending = context.lock.withLock {
            let armed = context.pendingMenuPress
            context.pendingMenuPress = false
            return armed
        }
        if pending { traceMenuProbe("press") }
    }

    static func traceMenuProbe(_ event: String) {
        guard menuProbeEnabled else { return }
        let line = "menu-probe \(DispatchTime.now().uptimeNanoseconds) \(event)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }

    #endif

    @TaskLocal static var current: OperationTraceContext?

    private let lock = NSLock()
    private var unreadDialogAttribute: String?
    var dialogPreflightUnread: String? {
        get { lock.withLock { unreadDialogAttribute } }
        set { lock.withLock { unreadDialogAttribute = newValue } }
    }

    private var registeredTraceID: TraceID?

    /// Parent saga trace, set when this box scopes a saga child dispatch.
    let parentTraceID: TraceID?
    /// The server's mutation gate is try-acquire (no queueing wait); true when
    /// a claim was held for this call, letting the trace record the gate
    /// phases with honest zero-wait semantics.
    let mutationGateAcquired: Bool

    /// Whether THIS operation still owns the mutation gate. Flows to deep mutating
    /// seams (e.g. the record-arm key-command setup, #413) so they can re-check
    /// ownership immediately before each forward mutation and stop if a successor
    /// reclaimed the gate. Defaults to `{ true }` when no gate is held (read-only
    /// ops, tests) so those paths are unaffected.
    let ownsGate: @Sendable () -> Bool
    // The same two seconds used to observe a pressed automation mode.
    // The server grants this once beyond admission, never per choice.
    static let menuReadbackSeconds: Double = 2
    typealias MenuReadbackDeadline = @Sendable (Bool) -> ContinuousClock.Instant?
    @TaskLocal static var dismissingOwnedMenu = false
    // A checked input preflight must finish closing its own menu even when
    // admission expires during AXPress. Its opener still checks forwardDeadline.
    @TaskLocal static var checkingInputBeforeWrite = false
    let menuRoute: String?
    let reserveMenuCleanup: (@Sendable () -> Void)?
    private let menuReadbackDeadline: MenuReadbackDeadline?
    var deadline: ContinuousClock.Instant? {
        let own = menuReadbackDeadline?(Self.dismissingOwnedMenu || Self.checkingInputBeforeWrite) ?? forwardDeadline
        guard let hold = lock.withLock({ holdDeadlines.last }) else { return own }
        return own.map { min($0, hold) } ?? hold
    }

    /// How long one operation of this context may hold the Accessibility actor. A saga step has
    /// the saga's deadline, 900 s; the operation it runs keeps its own (#971: a rename held the
    /// actor for 181 s). nil for a request, whose deadline is already its operation's.
    let actorHoldSeconds: Double?
    private var holdDeadlines: [ContinuousClock.Instant] = []

    /// Called where the actor is entered; every deadline check below then sees the bound.
    func beginActorHold(now: ContinuousClock.Instant = .now) {
        guard let actorHoldSeconds else { return }
        lock.withLock {
            let limit = now.advanced(by: .seconds(actorHoldSeconds))
            holdDeadlines.append(holdDeadlines.last.map { min($0, limit) } ?? limit)
        }
    }

    func endActorHold() {
        guard actorHoldSeconds != nil else { return }
        lock.withLock { _ = holdDeadlines.popLast() }
    }

    /// One shared monotonic deadline, including time spent waiting for the poll cycle.
    /// #1688: an operation may move it later once, through `extendDeadlineOnce(to:)`.
    private var forwardDeadline: ContinuousClock.Instant? {
        lock.lock()
        defer { lock.unlock() }
        return currentDeadline
    }
    private var currentDeadline: ContinuousClock.Instant?
    private var deadlineExtended = false
    /// #1688: the latest instant `extendDeadlineOnce(to:)` may reach. nil means the deadline
    /// is fixed, as for every context the server does not open with a cap.
    let deadlineCap: ContinuousClock.Instant?
    /// The caller's remembered cancellation, independent of detached-task registration.
    let cancellationRequested: @Sendable () -> Bool

    // A request to stop automation applies only to forward work. Feeding it
    // into the general AX walk guard would also abort cleanup and readback.
    enum AutomationStop: Sendable { case cancelled, deadline, gateLost }
    let automationStop: (@Sendable () -> AutomationStop?)?
    static var automationInterruption: AutomationStop? {
        if let check = current?.automationStop { return check() }
        if BlockingWork.isCancelled || current?.cancellationRequested() == true { return .cancelled }
        if current?.ownsGate() == false { return .gateLost }
        return nil
    }

    static func admitAutomation(_ stage: String) -> Bool {
        if current?.automationStop == nil, automationInterruption != nil { return false }
        return claimDeadlineEffect(stage, rejectTaskCancellationWithoutContext: true)
    }

    /// #1551: atomically reserve an irreversible effect against the command
    /// deadline. Only operations that opt into the deadline/effect handshake
    /// install this closure; every existing context otherwise preserves its
    /// current behavior.
    let claimDeadlineEffect: (@Sendable (String) -> Bool)?
    /// After a write boundary has been crossed, every later routed channel must
    /// re-check whether the request still owns the right to begin another
    /// external effect. This is separate from the once-only trace arm: fallback
    /// and multi-route operations may reach more than one channel execution.
    let allowRouteAfterDeadlineEffect: (@Sendable () -> Bool)?
    typealias ChoiceCheck = @Sendable (ContinuousClock.Instant?, Bool) -> HonestContract.FailureError?
    private let menuChoiceRefusal: ChoiceCheck?

    private static func choiceRefusal(committing: Bool) -> HonestContract.FailureError? {
        if BlockingWork.isCancelled || current?.cancellationRequested() == true { return .cancelled }
        guard let context = current else { return nil }
        guard context.ownsGate() else { return .staleSnapshot }
        if let check = context.menuChoiceRefusal { return check(context.forwardDeadline, committing) }
        if let deadline = context.deadline, ContinuousClock.now >= deadline { return .operationTimeout }
        return nil
    }

    static var menuChoiceError: HonestContract.FailureError {
        choiceRefusal(committing: false) ?? .operationTimeout
    }

    /// Probing or preparing a menu must never reserve the reply. Only the last
    /// check before a forward action does that. Cleanup and readback use neither.
    static var menuInterrupted: Bool { current?.menuReadbackDeadline != nil && !canPrepareMenu }
    static var canPrepareMenu: Bool { choiceRefusal(committing: false) == nil }
    static func admitMenuChoice() -> Bool {
        guard choiceRefusal(committing: true) == nil else { return false }
        #if FAULT_TEST_SEAM
        if menuProbeEnabled, let context = current {
            context.lock.withLock { context.pendingMenuPress = true }
        }
        #endif
        return true
    }

    /// Single-step mutations (tempo, volume, pan, mute, solo, arm, rename): every physical effect
    /// (an AX write or action, a posted event, an MCU packet) asks this first. It answers false
    /// once the deadline has replied, so nothing starts after the response; once it has answered
    /// true the deadline can no longer reply and the worker owns the response. nil elsewhere.
    let physicalEffectAdmission: (@Sendable () -> Bool)?

    /// Whether the current operation may start a physical effect now. True outside a
    /// single-step mutation.
    static func admitPhysicalEffect() -> Bool {
        current?.physicalEffectAdmission?() ?? true
    }

    // A saga step can require acknowledged delivery even without a server
    // gate (e.g. a direct executor). Routing must not invent an effect veto.
    let requiresAcknowledgedDelivery: Bool

    /// Whether the current operation is a deadline-owned single-step mutation.
    static var isSingleStepMutation: Bool { current?.physicalEffectAdmission != nil }

    init(
        parentTraceID: TraceID? = nil,
        mutationGateAcquired: Bool = false,
        ownsGate: @escaping @Sendable () -> Bool = { true },
        deadline: ContinuousClock.Instant? = nil,
        deadlineCap: ContinuousClock.Instant? = nil,
        actorHoldSeconds: Double? = nil,
        cancellationRequested: @escaping @Sendable () -> Bool = { false },
        automationStop: (@Sendable () -> AutomationStop?)? = nil,
        claimDeadlineEffect: (@Sendable (String) -> Bool)? = nil,
        allowRouteAfterDeadlineEffect: (@Sendable () -> Bool)? = nil,
        requiresAcknowledgedDelivery: Bool = false,
        menuChoiceRefusal: ChoiceCheck? = nil,
        menuRoute: String? = nil,
        reserveMenuCleanup: (@Sendable () -> Void)? = nil,
        menuReadbackDeadline: MenuReadbackDeadline? = nil,
        admitPhysicalEffect: (@Sendable () -> Bool)? = nil
    ) {
        let inherited = OperationTraceContext.current
        self.parentTraceID = parentTraceID
        self.mutationGateAcquired = mutationGateAcquired
        self.ownsGate = ownsGate
        self.currentDeadline = deadline ?? (inherited?.menuReadbackDeadline != nil ? inherited?.forwardDeadline : nil)
        self.deadlineCap = deadlineCap
        self.actorHoldSeconds = actorHoldSeconds
        self.cancellationRequested = cancellationRequested
        self.automationStop = automationStop ?? inherited?.automationStop
        self.claimDeadlineEffect = claimDeadlineEffect ?? inherited?.claimDeadlineEffect
        self.allowRouteAfterDeadlineEffect = allowRouteAfterDeadlineEffect
            ?? inherited?.allowRouteAfterDeadlineEffect
        self.menuChoiceRefusal = menuChoiceRefusal ?? inherited?.menuChoiceRefusal
        self.menuRoute = menuRoute ?? inherited?.menuRoute
        self.reserveMenuCleanup = reserveMenuCleanup ?? inherited?.reserveMenuCleanup
        self.menuReadbackDeadline = menuReadbackDeadline ?? inherited?.menuReadbackDeadline
        self.physicalEffectAdmission = admitPhysicalEffect ?? inherited?.physicalEffectAdmission
        self.requiresAcknowledgedDelivery = requiresAcknowledgedDelivery || self.physicalEffectAdmission != nil
            || inherited?.requiresAcknowledgedDelivery == true
    }

    var traceID: TraceID? {
        lock.lock()
        defer { lock.unlock() }
        return registeredTraceID
    }

    enum DeadlineExtension: Equatable {
        /// The deadline already reaches the requested instant; nothing changed.
        case unchanged
        /// The deadline moved to the requested instant.
        case extended
        /// The request is past the cap, the deadline is fixed, or it was already extended.
        case refused
    }

    /// #1688: an operation whose work is proportional to what it has just measured (the
    /// organize association after its population read) asks for that much time once. The
    /// deadline only moves later and never past `deadlineCap`; a request beyond the cap is
    /// refused and the deadline is left unchanged, so the caller refuses its optional work.
    func extendDeadlineOnce(to requested: ContinuousClock.Instant) -> DeadlineExtension {
        lock.lock()
        defer { lock.unlock() }
        // A delayed timer callback cannot grant more time once the instant has passed.
        guard let current = currentDeadline, ContinuousClock.now < current else { return .refused }
        if requested <= current { return .unchanged }
        guard let deadlineCap, requested <= deadlineCap, !deadlineExtended else { return .refused }
        currentDeadline = requested
        deadlineExtended = true
        return .extended
    }

    func register(_ id: TraceID) {
        lock.lock()
        defer { lock.unlock() }
        registeredTraceID = id
    }

    /// The deadline and the effect boundary must choose one winner under the
    /// same lock. A plain `Task.isCancelled` check leaves a gap in which the
    /// timer can reply and the orphaned task can still begin its write.
    ///
    /// Direct channel tests do not have a server deadline context, so the one
    /// deep seam that promises cancellation handling may opt into the ordinary
    /// task-cancellation fallback.
    static func claimDeadlineEffect(
        _ stage: String,
        rejectTaskCancellationWithoutContext: Bool = false
    ) -> Bool {
        if let claim = current?.claimDeadlineEffect {
            return claim(stage)
        }
        return !rejectTaskCancellationWithoutContext || !Task.isCancelled
    }

    /// Whether another channel execution may begin after the current operation's
    /// deadline/effect race. Context-free tests and read-only calls retain their
    /// historical behavior.
    static func routePermittedAfterDeadlineEffect() -> Bool {
        current?.allowRouteAfterDeadlineEffect?() ?? true
    }

    /// Record a phase on the active trace, if one is registered in the current
    /// task's context. Deep seams call this without knowing whether tracing is
    /// enabled — no registered trace (flag off / read-only op) means no-op.
    static func record(
        _ phase: TracePhase,
        attributes: [String: String] = [:]
    ) async {
        guard let id = current?.traceID else { return }
        await OperationTraceStore.shared.record(id, phase: phase, attributes: attributes)
    }
}

/// #452: render a monotonic interval as integer milliseconds for a trace
/// attribute. `ContinuousClock` is used rather than a `Date` difference because
/// wall-clock can step backwards across an NTP correction, which would report a
/// segment as negative or absurdly long — and a timing number that a clock
/// adjustment can invent is not evidence.
///
/// Clamped at zero: the clock is non-decreasing, so a negative reading means the
/// measurement is unusable, not that the work was fast, and emitting it as a
/// duration would let a consumer average it into nonsense.
func elapsedMilliseconds(since start: ContinuousClock.Instant) -> String {
    let components = (ContinuousClock.now - start).components
    let milliseconds = components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000
    return String(max(0, milliseconds))
}

struct TraceID: RawRepresentable, Codable, Sendable, Hashable, CustomStringConvertible {
    let rawValue: String

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    init() {
        rawValue = "lpmcp_\(UUID().uuidString)"
    }

    var description: String { rawValue }

    static func isValid(_ value: String) -> Bool {
        value.hasPrefix("lpmcp_")
            && UUID(uuidString: String(value.dropFirst("lpmcp_".count))) != nil
    }
}

enum TracePhase: String, Codable, Sendable, CaseIterable {
    case requestReceived = "request.received"
    case inputValidated = "input.validated"
    case targetResolved = "target.resolved"
    case mutationGateWaitStarted = "mutation_gate.wait_started"
    case mutationGateAcquired = "mutation_gate.acquired"
    case routeEvaluated = "route.evaluated"
    case channelStarted = "channel.started"
    /// #389 — diagnostic only. Means: the first channel-execute entry under an
    /// armed write route (or, for the non-router writers, the genuine first
    /// external effect: support-bundle/export materialization and the project
    /// lifecycle AppleScript). It is NOT the HC `write_attempted` flag and NOT
    /// saga compensation input — both of those stay envelope-driven via
    /// `StepResult.writeBoundaryCrossed`, which this phase never feeds.
    ///
    /// Known residual (accepted): when an armed route's first channel fails
    /// before its effect lands and a fallback channel then succeeds, the
    /// boundary sits at the first attempt, not the channel that wrote. Moving
    /// it would need commit-inside-the-channel, which is out of scope; the
    /// phase's contract is "a channel began executing this write", not "this
    /// exact channel wrote".
    case writeBoundaryCrossed = "write_boundary.crossed"
    /// #452 — a bounded AppleScript execution finished inside a channel, carrying
    /// how long it actually took. `channel.started`/`channel.completed` bracket
    /// the whole channel call, so the segment governed by the osascript timeout
    /// was not separable from the surrounding Swift AX work; #449 could be
    /// argued about but not measured. This phase is diagnostic and additive:
    /// nothing gates on it, and it never replaces the channel bracket.
    case scriptSegmentCompleted = "script_segment.completed"
    case channelCompleted = "channel.completed"
    case verificationPoll = "verification.poll"
    case verificationCompleted = "verification.completed"
    case compensationStarted = "compensation.started"
    case resultEmitted = "result.emitted"
}

enum TracePrivacyClass: String, Codable, Sendable {
    case publicDiagnostic
    case hashed
    case presenceOnly
    case secret
}

struct TraceEvent: Sendable {
    let phase: TracePhase
    /// Monotonic capture, kept internal for deterministic ordering.
    let timestamp: ContinuousClock.Instant
    /// Wall-clock capture at record time. #388: the public `timestamp` field is
    /// serialized from THIS as ISO-8601 UTC (matching the trace-clear
    /// `cleared_at` and saga `sampled_at` receipts) — never the monotonic
    /// `Instant`, whose debug string ("Instant(_value: …)") leaked to callers.
    let wallClock: Date
    let attributes: [String: String]
    let privacyClasses: [String: TracePrivacyClass]
}

struct OperationTrace: Sendable {
    let traceID: TraceID
    let operationID: String
    let startedAt: ContinuousClock.Instant
    var events: [TraceEvent]
    var completedAt: ContinuousClock.Instant?
}

actor OperationTraceStore {
    // The default remains process-shared; injected scopes can isolate their trace lifetime.
    @TaskLocal static var shared = OperationTraceStore()
    static let defaultMaximumTraceCount = 128
    static let defaultMaximumBytes = 8 * 1024 * 1024
    static let attributePrivacyClasses: [String: TracePrivacyClass] = [
        "operation_id": .publicDiagnostic,
        "command": .publicDiagnostic,
        "target_ref": .publicDiagnostic,
        "project_path_hash": .hashed,
        "readback_state": .publicDiagnostic,
        "error_code": .publicDiagnostic,
        // ADR-005 phase wiring — all runtime-structural, never user content.
        "channel": .publicDiagnostic,
        "chain": .publicDiagnostic,
        "outcome": .publicDiagnostic,
        // #1084: typed per-attempt ownership projection; no window title or raw AX error.
        "frontmost_preparation": .publicDiagnostic,
        "frontmost_reason": .publicDiagnostic,
        "frontmost_keyboard_owner_pid": .publicDiagnostic,
        "frontmost_keyboard_owner_bundle_id": .publicDiagnostic,
        "frontmost_keyboard_window_layer": .publicDiagnostic,
        "frontmost_focused_application_pid": .publicDiagnostic,
        "frontmost_focus_read": .publicDiagnostic,
        "parent_trace_id": .publicDiagnostic,
        "gate_mode": .publicDiagnostic,
        // #452 — measured elapsed time of a bounded AppleScript segment.
        // Undeclared keys are DROPPED by `filteredAttributes`, so an emission
        // without this row would record nothing and expose nothing. The bound it
        // ran under is deliberately NOT emitted here: the executor is injected,
        // so the call site cannot attest to a timeout it does not own.
        "applescript_duration_ms": .publicDiagnostic,
    ]

    let maximumTraceCount: Int
    let maximumBytes: Int

    private var traces: [TraceID: OperationTrace] = [:]
    private var order: [TraceID] = []
    private var byteCounts: [TraceID: Int] = [:]
    private var totalBytes = 0

    init(
        maximumTraceCount: Int = OperationTraceStore.defaultMaximumTraceCount,
        maximumBytes: Int = OperationTraceStore.defaultMaximumBytes
    ) {
        self.maximumTraceCount = max(0, maximumTraceCount)
        self.maximumBytes = max(0, maximumBytes)
    }

    func start(operationID: String) -> TraceID {
        let id = TraceID()
        let trace = OperationTrace(
            traceID: id,
            operationID: operationID,
            startedAt: .now,
            events: [],
            completedAt: nil
        )
        traces[id] = trace
        order.append(id)
        let byteCount = estimatedBytes(for: trace)
        byteCounts[id] = byteCount
        totalBytes += byteCount
        evictIfNeeded()
        if traces[id] == nil, byteCount > maximumBytes {
            Log.warn("Operation trace rejected because it exceeds the byte budget", subsystem: .server)
        }
        return id
    }

    func record(
        _ id: TraceID,
        phase: TracePhase,
        attributes: [String: String] = [:]
    ) {
        guard var trace = traces[id] else { return }
        let filtered = Self.filteredAttributes(attributes)
        trace.events.append(TraceEvent(
            phase: phase,
            timestamp: .now,
            wallClock: Date(),
            attributes: filtered.values,
            privacyClasses: filtered.privacyClasses
        ))
        replace(trace)
        evictIfNeeded()
        if traces[id] == nil {
            Log.warn("Operation trace evicted after exceeding the byte budget", subsystem: .server)
        }
    }

    func complete(_ id: TraceID) {
        guard var trace = traces[id] else { return }
        trace.completedAt = .now
        replace(trace)
        evictIfNeeded()
    }

    func trace(_ id: TraceID) -> OperationTrace? {
        traces[id]
    }

    func recent(limit: Int = OperationTraceStore.defaultMaximumTraceCount) -> [OperationTrace] {
        let count = min(max(0, limit), maximumTraceCount)
        return order.reversed().prefix(count).compactMap { traces[$0] }
    }

    /// Number of traces currently retained. `recent()` materializes the whole
    /// trace list just to count it; callers that only need the size take this.
    var traceCount: Int {
        traces.count
    }

    /// PRD-015: atomically drain every retained trace and report how many were
    /// ACTUALLY removed. A count sampled in one actor call and a `clear()` in
    /// another straddle a suspension point, so a trace started in between makes
    /// the separately-sampled number a lie. Draining and counting in a SINGLE
    /// actor call closes that window: the returned number is exactly what this
    /// call destroyed, and nothing else can interleave.
    func clearReturningCount() -> Int {
        let removed = traces.count
        traces.removeAll(keepingCapacity: true)
        order.removeAll(keepingCapacity: true)
        byteCounts.removeAll(keepingCapacity: true)
        totalBytes = 0
        return removed
    }

    func clear() {
        _ = clearReturningCount()
    }

    private func replace(_ trace: OperationTrace) {
        let id = trace.traceID
        totalBytes -= byteCounts[id] ?? 0
        traces[id] = trace
        let byteCount = estimatedBytes(for: trace)
        byteCounts[id] = byteCount
        totalBytes += byteCount
    }

    private func evictIfNeeded() {
        while order.count > maximumTraceCount || totalBytes > maximumBytes {
            guard let oldest = order.first else { break }
            order.removeFirst()
            traces.removeValue(forKey: oldest)
            totalBytes -= byteCounts.removeValue(forKey: oldest) ?? 0
        }
    }

    private func estimatedBytes(for trace: OperationTrace) -> Int {
        var count = trace.traceID.rawValue.utf8.count + trace.operationID.utf8.count + 64
        for event in trace.events {
            count += event.phase.rawValue.utf8.count + 96
            for (key, value) in event.attributes {
                count += key.utf8.count + value.utf8.count
                count += event.privacyClasses[key]?.rawValue.utf8.count ?? 0
            }
        }
        if trace.completedAt != nil { count += 16 }
        return count
    }

    private static func filteredAttributes(
        _ attributes: [String: String]
    ) -> (values: [String: String], privacyClasses: [String: TracePrivacyClass]) {
        var values: [String: String] = [:]
        var privacyClasses: [String: TracePrivacyClass] = [:]
        for (key, value) in attributes {
            guard let privacyClass = attributePrivacyClasses[key] else { continue }
            values[key] = value
            privacyClasses[key] = privacyClass
        }
        return (values, privacyClasses)
    }
}
