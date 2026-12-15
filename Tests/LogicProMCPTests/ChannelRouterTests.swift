import Dispatch
import Foundation
import Testing
@testable import LogicProMCP

// Mock channel for router tests
actor MockChannel: Channel {
    nonisolated let id: ChannelID
    var executedOps: [(String, [String: String])] = []
    var isAvailable: Bool = true
    let healthOverride: ChannelHealth?
    /// When set, `execute` refuses with this raw message instead of succeeding.
    let failWith: String?
    /// When set, a successful `execute` answers with this body instead of the plain mock string.
    /// Needed because router evidence rides on a HonestContract ENVELOPE, and the default mock
    /// answer is not one.
    let successEnvelope: String?

    init(
        id: ChannelID,
        available: Bool = true,
        healthOverride: ChannelHealth? = nil,
        failWith: String? = nil,
        successEnvelope: String? = nil
    ) {
        self.id = id
        self.isAvailable = available
        self.healthOverride = healthOverride
        self.failWith = failWith
        self.successEnvelope = successEnvelope
    }

    func start() async throws {}
    func stop() async {}

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        executedOps.append((operation, params))
        if let failWith { return .error(failWith) }
        return .success(successEnvelope ?? "Mock: \(operation)")
    }

    func healthCheck() async -> ChannelHealth {
        if let healthOverride {
            return healthOverride
        }
        return isAvailable
            ? ChannelHealth.healthy(detail: "Mock OK")
            : ChannelHealth.unavailable("Mock unavailable")
    }
}

enum MockStartError: Error {
    case startupFailed
}

actor FailingStartChannel: Channel {
    nonisolated let id: ChannelID

    init(id: ChannelID) {
        self.id = id
    }

    func start() async throws {
        throw MockStartError.startupFailed
    }

    func stop() async {}

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        .error("should not execute")
    }

    func healthCheck() async -> ChannelHealth {
        .unavailable("startup failed")
    }
}

/// Async gate: the blocked side suspends instead of parking a cooperative-pool
/// thread, and the test side waits for the event itself rather than a deadline,
/// so a saturated pool under parallel tests cannot make either side miss.
private final class BlockingStopProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var released = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    var wasStopCalled: Bool {
        lock.withLock { entered }
    }

    func waitUntilStopCalled() async {
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { () -> Bool in
                if entered { return true }
                enteredWaiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func unblock() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            released = true
            defer { releaseWaiters.removeAll() }
            return releaseWaiters
        }
        waiters.forEach { $0.resume() }
    }

    func blockUntilReleased() async {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            entered = true
            defer { enteredWaiters.removeAll() }
            return enteredWaiters
        }
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { continuation in
            let resumeNow = lock.withLock { () -> Bool in
                if released { return true }
                releaseWaiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }
}

private actor BlockingStopChannel: Channel {
    nonisolated let id: ChannelID
    private let probe: BlockingStopProbe

    init(id: ChannelID, probe: BlockingStopProbe) {
        self.id = id
        self.probe = probe
    }

    func start() async throws {}

    func stop() async {
        await probe.blockUntilReleased()
    }

    func execute(operation: String, params: [String : String]) async -> ChannelResult {
        .success("Mock: \(operation)")
    }

    func healthCheck() async -> ChannelHealth {
        .healthy(detail: "blocking stop channel")
    }
}

private actor StopAllCompletionProbe {
    private var completed = false

    func markCompleted() {
        completed = true
    }

    func isCompleted() -> Bool {
        completed
    }
}

private actor BlockingKeyCmdTransport: KeyCmdTransportProtocol {
    enum BlockPoint {
        case none
        case readiness
        case firstSend
    }

    private let probe: BlockingStopProbe
    private var blockPoint: BlockPoint = .none
    private(set) var sentBytes: [[UInt8]] = []

    init(probe: BlockingStopProbe) {
        self.probe = probe
    }

    func prepare() async throws {}

    func setBlockPoint(_ blockPoint: BlockPoint) {
        self.blockPoint = blockPoint
    }

    func send(_ bytes: [UInt8]) async throws {
        if blockPoint == .firstSend, sentBytes.isEmpty {
            blockPoint = .none
            await probe.blockUntilReleased()
        }
        sentBytes.append(bytes)
    }

    func readiness() async -> KeyCmdTransportReadiness {
        if blockPoint == .readiness {
            blockPoint = .none
            await probe.blockUntilReleased()
        }
        return KeyCmdTransportReadiness(available: true, detail: "blocking transport ready")
    }
}

private actor BlockingOperationReadyChannel: OperationReadinessProviding {
    nonisolated let id = ChannelID.midiKeyCommands
    private let probe: BlockingStopProbe
    private(set) var executions = 0

    init(probe: BlockingStopProbe) {
        self.probe = probe
    }

    func start() async throws {}
    func stop() async {}

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        executions += 1
        return .success("stale readiness provider executed")
    }

    func healthCheck() async -> ChannelHealth {
        .healthy(
            detail: "operation-only readiness",
            verificationStatus: .unattendedUnavailable
        )
    }

    func isReady(operation: String) async -> Bool {
        await probe.blockUntilReleased()
        return true
    }

    func executeIfReady(
        operation: String,
        params: [String: String],
        beforeExecution: @escaping @Sendable () async -> Bool
    ) async -> OperationReadyExecution {
        guard await beforeExecution() else { return .notReady }
        return .executed(await execute(operation: operation, params: params))
    }
}

private actor StartOrderRecorder {
    private var started: [ChannelID] = []

    func record(_ id: ChannelID) {
        started.append(id)
    }

    func snapshot() -> [ChannelID] {
        started
    }
}

private actor OrderedStartChannel: Channel {
    nonisolated let id: ChannelID
    private let recorder: StartOrderRecorder

    init(id: ChannelID, recorder: StartOrderRecorder) {
        self.id = id
        self.recorder = recorder
    }

    func start() async throws {
        await recorder.record(id)
    }

    func stop() async {}

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        .success("ordered start channel")
    }

    func healthCheck() async -> ChannelHealth {
        .healthy(detail: "ordered start channel")
    }
}

private func waitUntil(
    timeoutNanoseconds: UInt64 = 1_000_000_000,
    pollIntervalNanoseconds: UInt64 = 5_000_000,
    condition: @escaping @Sendable () async -> Bool
) async throws -> Bool {
    let deadline = ContinuousClock.now + .nanoseconds(Int64(timeoutNanoseconds))
    while ContinuousClock.now < deadline {
        if await condition() {
            return true
        }
        try await Task.sleep(nanoseconds: pollIntervalNanoseconds)
    }
    return await condition()
}

@Test func testRouterMixerWritePrefersAccessibilityForVerifiedReadback() async {
    let router = ChannelRouter()
    let accessibility = MockChannel(id: .accessibility)
    let mcu = MockChannel(id: .mcu)
    await router.register(accessibility)
    await router.register(mcu)

    let result = await router.route(operation: "mixer.set_volume", params: ["index": "0", "volume": "0.7"])
    #expect(result.isSuccess)

    let axOps = await accessibility.executedOps
    let mcuOps = await mcu.executedOps
    #expect(axOps.count == 1)
    #expect(axOps[0].0 == "mixer.set_volume")
    #expect(mcuOps.isEmpty)
}

@Test func testRouterEditGoesToKeyCmd() async {
    let router = ChannelRouter()
    let keyCmd = MockChannel(id: .midiKeyCommands)
    await router.register(keyCmd)

    let result = await router.route(operation: "edit.undo")
    #expect(result.isSuccess)

    let ops = await keyCmd.executedOps
    #expect(ops.count == 1)
}

@Test func testRouterEditFallbackCGEvent() async {
    let router = ChannelRouter()
    let keyCmd = MockChannel(id: .midiKeyCommands, available: false)
    let cgEvent = MockChannel(id: .cgEvent)
    await router.register(keyCmd)
    await router.register(cgEvent)

    let result = await router.route(operation: "edit.undo")
    #expect(result.isSuccess)

    let keyCmdOps = await keyCmd.executedOps
    let cgOps = await cgEvent.executedOps
    #expect(keyCmdOps.count == 0) // skipped (unavailable)
    #expect(cgOps.count == 1)     // fallback used
}

@Test func testUnverifiedMetronomeBindingPreservesExistingAccessibilityFirstRoute() async throws {
    let router = ChannelRouter()
    let accessibility = MockChannel(id: .accessibility)
    let transport = MockKeyCmdTransport()
    let keyCommands = MIDIKeyCommandsChannel(transport: transport)
    try await keyCommands.start()
    await router.register(accessibility)
    await router.register(keyCommands)

    let result = await router.route(operation: "transport.toggle_metronome")

    #expect(result.isSuccess)
    #expect(await accessibility.executedOps.count == 1)
    #expect(await transport.sentBytes.isEmpty)
}

@Test func testVerifiedMetronomeBindingMovesMIDIKeyCommandsAheadOfAccessibility() async throws {
    let router = ChannelRouter()
    let accessibility = MockChannel(id: .accessibility)
    let transport = MockKeyCmdTransport()
    let keyCommands = MIDIKeyCommandsChannel(transport: transport)
    try await keyCommands.start()
    await keyCommands.recordVerifiedBinding(operation: "transport.toggle_metronome")
    await router.register(accessibility)
    await router.register(keyCommands)

    let result = await router.route(operation: "transport.toggle_metronome")

    #expect(result.isSuccess)
    #expect(await accessibility.executedOps.isEmpty)
    #expect(await transport.sentBytes == [[0xBF, 98, 0x7F], [0xBF, 98, 0x00]])
}

@Test func testStoppingKeyCommandChannelClearsVerifiedOperationReadiness() async throws {
    let transport = MockKeyCmdTransport()
    let keyCommands = MIDIKeyCommandsChannel(transport: transport)
    try await keyCommands.start()
    await keyCommands.recordVerifiedBinding(operation: "transport.toggle_metronome")
    #expect(await keyCommands.isReady(operation: "transport.toggle_metronome"))

    await keyCommands.stop()

    #expect(!(await keyCommands.isReady(operation: "transport.toggle_metronome")))
}

@Test func testVerifiedMetronomeFirstSendFailureForbidsForegroundFallback() async throws {
    let router = ChannelRouter()
    let accessibility = MockChannel(id: .accessibility)
    let transport = MockKeyCmdTransport()
    await transport.setFailOnSendAttempts([1])
    let keyCommands = MIDIKeyCommandsChannel(transport: transport)
    try await keyCommands.start()
    await keyCommands.recordVerifiedBinding(operation: "transport.toggle_metronome")
    await router.register(accessibility)
    await router.register(keyCommands)

    let result = await router.route(operation: "transport.toggle_metronome")
    let body = decodeRouterJSON(result.message)
    let fallbackUnsafe = try #require(body["fallback_unsafe"] as? Bool)
    let writeAttempted = try #require(body["write_attempted"] as? Bool)
    let safeToRetry = try #require(body["safe_to_retry"] as? Bool)

    #expect(!result.isSuccess)
    #expect(await accessibility.executedOps.isEmpty)
    #expect(fallbackUnsafe)
    #expect(writeAttempted)
    #expect(!safeToRetry)
    #expect(body["phase"] as? String == "press")
}

@Test func testVerifiedMetronomePortLossForbidsForegroundFallbackBeforeWrite() async throws {
    let router = ChannelRouter()
    let accessibility = MockChannel(id: .accessibility)
    let transport = MockKeyCmdTransport()
    let keyCommands = MIDIKeyCommandsChannel(transport: transport)
    try await keyCommands.start()
    await keyCommands.recordVerifiedBinding(operation: "transport.toggle_metronome")
    await transport.setReadiness(.init(available: false, detail: "owned port disappeared"))
    await router.register(accessibility)
    await router.register(keyCommands)

    let result = await router.route(operation: "transport.toggle_metronome")
    let body = decodeRouterJSON(result.message)
    let fallbackUnsafe = try #require(body["fallback_unsafe"] as? Bool)
    let writeAttempted = try #require(body["write_attempted"] as? Bool)
    let safeToRetry = try #require(body["safe_to_retry"] as? Bool)

    #expect(!result.isSuccess)
    #expect(await accessibility.executedOps.isEmpty)
    #expect(await transport.sentBytes.isEmpty)
    #expect(body["error"] as? String == "port_unavailable")
    #expect(fallbackUnsafe)
    #expect(!writeAttempted)
    #expect(safeToRetry)
}

@Test(arguments: [false, true])
func testRevocationDuringVerifiedHealthCheckPreventsAnyWrite(cancel: Bool) async throws {
    let router = ChannelRouter()
    let accessibility = MockChannel(id: .accessibility)
    let probe = BlockingStopProbe()
    let transport = BlockingKeyCmdTransport(probe: probe)
    let keyCommands = MIDIKeyCommandsChannel(transport: transport)
    try await keyCommands.start()
    await keyCommands.recordVerifiedBinding(operation: "transport.toggle_metronome")
    await transport.setBlockPoint(.readiness)
    await router.register(accessibility)
    await router.register(keyCommands)

    let route = Task {
        await router.route(operation: "transport.toggle_metronome")
    }
    await probe.waitUntilStopCalled()
    if cancel {
        route.cancel()
    } else {
        await keyCommands.stop()
    }
    probe.unblock()

    let result = await route.value
    let body = decodeRouterJSON(result.message)
    let fallbackUnsafe = try #require(body["fallback_unsafe"] as? Bool)
    let writeAttempted = try #require(body["write_attempted"] as? Bool)
    let safeToRetry = try #require(body["safe_to_retry"] as? Bool)
    #expect(!result.isSuccess)
    #expect(await accessibility.executedOps.isEmpty)
    #expect(await transport.sentBytes.isEmpty)
    #expect(fallbackUnsafe)
    #expect(!writeAttempted)
    #expect(safeToRetry)
}

@Test func testReadyProviderReplacedByNonProviderCannotUseStaleIDProof() async throws {
    let router = ChannelRouter()
    let accessibility = MockChannel(id: .accessibility)
    let probe = BlockingStopProbe()
    let provedProvider = BlockingOperationReadyChannel(probe: probe)
    let replacement = MockChannel(
        id: .midiKeyCommands,
        healthOverride: .healthy(
            detail: "replacement has no operation proof",
            verificationStatus: .unattendedUnavailable
        )
    )
    await router.register(accessibility)
    await router.register(provedProvider)

    let route = Task {
        await router.route(operation: "transport.toggle_metronome")
    }
    await probe.waitUntilStopCalled()
    await router.register(replacement)
    probe.unblock()

    let result = await route.value
    let body = decodeRouterJSON(result.message)
    let fallbackUnsafe = try #require(body["fallback_unsafe"] as? Bool)
    let writeAttempted = try #require(body["write_attempted"] as? Bool)
    #expect(!result.isSuccess)
    #expect(await provedProvider.executions == 0)
    #expect(await replacement.executedOps.isEmpty)
    #expect(await accessibility.executedOps.isEmpty)
    #expect(fallbackUnsafe)
    #expect(!writeAttempted)
}

@Test(arguments: [false, true])
func testStopDuringVerifiedPreflightPreventsFirstSend(restart: Bool) async throws {
    let gate = BlockingStopProbe()
    let transport = MockKeyCmdTransport()
    let channel = MIDIKeyCommandsChannel(transport: transport)
    let operation = "transport.toggle_metronome"
    try await channel.start()
    await channel.recordVerifiedBinding(operation: operation)

    let pending = Task {
        await channel.executeIfReady(operation: operation, params: [:]) {
            await gate.blockUntilReleased()
            return true
        }
    }
    await gate.waitUntilStopCalled()
    let stop = Task { await channel.stop() }
    while await channel.isReady(operation: operation) {
        await Task.yield()
    }
    if restart {
        // A new verification on the same actor cannot revive an older claim.
        try await channel.start()
        await channel.recordVerifiedBinding(operation: operation)
        #expect(await channel.isReady(operation: operation))
    }
    gate.unblock()
    let result = await pending.value
    await stop.value

    if case .executed = result {
        Issue.record("A stopped channel claimed an unsent operation")
    }
    #expect(await transport.sentBytes.isEmpty)
}

@Test(arguments: [false, true])
func testCancellationDuringVerifiedCommandRespectsPressBoundary(pressStarted: Bool) async throws {
    let gate = BlockingStopProbe()
    let transport = BlockingKeyCmdTransport(probe: gate)
    let channel = MIDIKeyCommandsChannel(transport: transport)
    let operation = "transport.toggle_metronome"
    try await channel.start()
    await channel.recordVerifiedBinding(operation: operation)
    if pressStarted { await transport.setBlockPoint(.firstSend) }
    let pending = Task {
        await channel.executeIfReady(operation: operation, params: [:]) {
            if !pressStarted { await gate.blockUntilReleased() }
            return true
        }
    }
    await gate.waitUntilStopCalled()
    pending.cancel()
    gate.unblock()
    let result = await pending.value
    if pressStarted {
        #expect(await transport.sentBytes == [[0xBF, 98, 0x7F], [0xBF, 98, 0x00]])
    } else {
        if case .executed = result { Issue.record("Cancelled preflight claimed execution") }
        #expect(await transport.sentBytes.isEmpty)
    }
    #expect(await channel.isReady(operation: operation))
    await channel.stop()
}

@Test func testStopDrainsVerifiedExecutionAlreadyInsideFirstSend() async throws {
    let router = ChannelRouter()
    let probe = BlockingStopProbe()
    let stopCompletion = StopAllCompletionProbe()
    let transport = BlockingKeyCmdTransport(probe: probe)
    let keyCommands = MIDIKeyCommandsChannel(transport: transport)
    try await keyCommands.start()
    await keyCommands.recordVerifiedBinding(operation: "transport.toggle_metronome")
    await transport.setBlockPoint(.firstSend)
    await router.register(keyCommands)

    let route = Task {
        await router.route(operation: "transport.toggle_metronome")
    }
    await probe.waitUntilStopCalled()
    let stop = Task {
        await keyCommands.stop()
        await stopCompletion.markCompleted()
    }
    // stop() flips readiness before it suspends on the in-flight drain; wait for
    // that state change itself, not a wall-clock deadline.
    while await keyCommands.isReady(operation: "transport.toggle_metronome") {
        await Task.yield()
    }
    #expect(!(await stopCompletion.isCompleted()))

    probe.unblock()
    let result = await route.value
    await stop.value

    #expect(result.isSuccess)
    #expect(await stopCompletion.isCompleted())
    #expect(await transport.sentBytes == [[0xBF, 98, 0x7F], [0xBF, 98, 0x00]])
    #expect(!(await keyCommands.isReady(operation: "transport.toggle_metronome")))
}

@Test func testVerifiedMetronomeReleaseFailureForbidsForegroundFallbackAsPartialSend() async throws {
    let router = ChannelRouter()
    let accessibility = MockChannel(id: .accessibility)
    let transport = MockKeyCmdTransport()
    await transport.setFailOnSendAttempts([2])
    let keyCommands = MIDIKeyCommandsChannel(transport: transport)
    try await keyCommands.start()
    await keyCommands.recordVerifiedBinding(operation: "transport.toggle_metronome")
    await router.register(accessibility)
    await router.register(keyCommands)

    let result = await router.route(operation: "transport.toggle_metronome")
    let body = decodeRouterJSON(result.message)
    let fallbackUnsafe = try #require(body["fallback_unsafe"] as? Bool)
    let writeAttempted = try #require(body["write_attempted"] as? Bool)
    let safeToRetry = try #require(body["safe_to_retry"] as? Bool)

    #expect(!result.isSuccess)
    #expect(await accessibility.executedOps.isEmpty)
    #expect(fallbackUnsafe)
    #expect(writeAttempted)
    #expect(!safeToRetry)
    #expect(body["phase"] as? String == "release")
    #expect(await transport.sentBytes == [[0xBF, 98, 0x7F]])
}

private func decodeRouterJSON(_ text: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
}

@Test func testRouterTransportFallsBackToAppleScript() async {
    let router = ChannelRouter()
    let mcu = MockChannel(id: .mcu, available: false)
    let coreMIDI = MockChannel(id: .coreMIDI, available: false)
    let cgEvent = MockChannel(id: .cgEvent, available: false)
    let appleScript = MockChannel(id: .appleScript)
    await router.register(mcu)
    await router.register(coreMIDI)
    await router.register(cgEvent)
    await router.register(appleScript)

    let result = await router.route(operation: "transport.stop")
    #expect(result.isSuccess)

    let appleScriptOps = await appleScript.executedOps
    #expect(appleScriptOps.count == 1)
    #expect(appleScriptOps[0].0 == "transport.stop")
}

@Test func testRouterTransportPlayFallsBackToAppleScriptAfterAXLookupMiss() async {
    let router = ChannelRouter()
    let ax = TerminalStateCChannel(
        id: .accessibility,
        envelope: HonestContract.encodeStateC(
            error: .elementNotFound,
            hint: "transport button 'Play' not located after automatic transport lookup; operation terminated without a write",
            extras: [
                "button": "Play",
                "write_attempted": false,
                "safe_to_retry": false,
                "automatic_transport_lookup_exhausted": true,
                "terminal": true,
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
            ]
        )
    )
    let mcu = MockChannel(id: .mcu, available: false)
    let coreMIDI = MockChannel(id: .coreMIDI, available: false)
    let cgEvent = MockChannel(id: .cgEvent, available: false)
    let appleScript = MockChannel(id: .appleScript)
    await router.register(ax)
    await router.register(mcu)
    await router.register(coreMIDI)
    await router.register(cgEvent)
    await router.register(appleScript)

    let result = await router.route(operation: "transport.play")
    #expect(result.isSuccess, "transport.play should fall through after AX element_not_found")

    let appleScriptOps = await appleScript.executedOps
    #expect(appleScriptOps.count == 1)
    #expect(appleScriptOps[0].0 == "transport.play")
}

@Test func testRouterSkipsUnattendedUnavailableChannelsAndFallsBackToRuntimeReadyChannel() async {
    let router = ChannelRouter()
    let keyCmd = MockChannel(id: .midiKeyCommands, healthOverride: .healthy(
        detail: "Preset installation is not verifiable programmatically",
        verificationStatus: .unattendedUnavailable
    ))
    let cgEvent = MockChannel(id: .cgEvent)
    await router.register(keyCmd)
    await router.register(cgEvent)

    let result = await router.route(operation: "edit.undo")
    #expect(result.isSuccess)

    let keyCmdOps = await keyCmd.executedOps
    let cgOps = await cgEvent.executedOps
    #expect(keyCmdOps.isEmpty)
    #expect(cgOps.count == 1)
}

@Test func testRouterSetTempoRoutesOnlyToAccessibility() async {
    // Post-hardening: transport.set_tempo now routes AX-only. MIDIKeyCommands
    // and CGEvent fallbacks were removed because they can't convey the tempo
    // value (CC fire / key press ignores the numeric param).
    let router = ChannelRouter()
    let mcu = MockChannel(id: .mcu)
    let keyCmd = MockChannel(id: .midiKeyCommands)
    let ax = MockChannel(id: .accessibility)
    await router.register(mcu)
    await router.register(keyCmd)
    await router.register(ax)

    let result = await router.route(operation: "transport.set_tempo")
    #expect(result.isSuccess)

    let mcuOps = await mcu.executedOps
    let keyCmdOps = await keyCmd.executedOps
    let axOps = await ax.executedOps
    #expect(mcuOps.count == 0)
    #expect(keyCmdOps.count == 0)
    #expect(axOps.count == 1)
}

@Test func testRouterMixerNoFallback() async {
    let router = ChannelRouter()
    let mcu = MockChannel(id: .mcu, available: false)
    await router.register(mcu)

    let result = await router.route(operation: "mixer.set_volume")
    #expect(!result.isSuccess) // No fallback for mixer
}

@Test func testRouterNewCommandSetPluginParam() async {
    let router = ChannelRouter()
    let scripter = MockChannel(id: .scripter)
    await router.register(scripter)

    let result = await router.route(operation: "mixer.set_plugin_param")
    #expect(result.isSuccess)
}

@Test func testRouterNewCommandStepInput() async {
    let router = ChannelRouter()
    let coreMidi = MockChannel(id: .coreMIDI)
    await router.register(coreMidi)

    let result = await router.route(operation: "midi.step_input")
    #expect(result.isSuccess)
}

@Test func testRouterNewCommandSetAutomation() async {
    let router = ChannelRouter()
    let mcu = MockChannel(id: .mcu)
    await router.register(mcu)

    let result = await router.route(operation: "track.set_automation")
    #expect(result.isSuccess)
}

@Test func testProjectBounceRoutesOnlyToTheAccessibilityHelper() throws {
    // #1695: a key-command fallback would open the dialog without the contract's settings.
    let chain = try #require(ChannelRouter.routingTable["project.bounce_pcm"])

    #expect(chain == [.accessibility])
    #expect(ChannelRouter.routingTable["project.bounce"]?.first == .accessibility)
}

@Test func testRouterAllOperationsHaveChannel() async {
    let table = ChannelRouter.v2RoutingTable
    // `system.cache_state` and `system.refresh` were removed from the table in #575: nothing routed
    // either, and `system.refresh` was shadowed by the registered `system.refresh_cache`. Leaving
    // them in this exclusion list would let them be reintroduced without anyone noticing.
    let systemOps = ["system.health", "system.permissions", "project.is_running"]
    for (op, channels) in table {
        if systemOps.contains(op) {
            continue // System ops intentionally have no channel
        }
        #expect(!channels.isEmpty, "Operation '\(op)' has no channels assigned")
    }
    #expect(table.count > 80, "Expected 80+ operations, got \(table.count)")
}

// v3.1.2 P1-1 — terminal State C from a primary channel must not fall
// through to the next channel. Pre-v3.1.2, an AX `element_not_found` on
// `track.select { index: 99999 }` bubbled into the MCU fallback, which then
// pressed a press-only LED button and reported State B `readback_unavailable`
// — masking the honest "this index does not exist" answer with what looked
// like a successful press.
actor TerminalStateCChannel: Channel {
    nonisolated let id: ChannelID
    let envelope: String

    init(id: ChannelID, envelope: String) {
        self.id = id
        self.envelope = envelope
    }

    func start() async throws {}
    func stop() async {}

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        .error(envelope)
    }

    func healthCheck() async -> ChannelHealth { .healthy(detail: "Mock OK") }
}

@Test func testTerminalStateCDoesNotFallThrough() async {
    // Primary channel returns terminal State C `element_not_found`. Router
    // must surface that envelope verbatim instead of advancing to the MCU
    // fallback (which would press a button on the wrong strip and lie about it).
    let router = ChannelRouter()
    let terminalEnvelope = HonestContract.encodeStateC(
        error: .elementNotFound,
        hint: "no track at index 99999"
    )
    let ax = TerminalStateCChannel(id: .accessibility, envelope: terminalEnvelope)
    let mcu = MockChannel(id: .mcu)
    await router.register(ax)
    await router.register(mcu)

    let result = await router.route(
        operation: "track.select",
        params: ["index": "99999"]
    )
    #expect(!result.isSuccess, "terminal State C must surface as router error")
    #expect(
        result.message == terminalEnvelope,
        "router must preserve the original State C envelope, got: \(result.message)"
    )
    let mcuOps = await mcu.executedOps
    #expect(
        mcuOps.isEmpty,
        "MCU fallback must NOT execute when AX returned terminal State C"
    )
}

@Test func testNonTerminalStateCStillFallsThrough() async {
    // `ax_write_failed` is non-terminal: the AX write may have failed for
    // reasons (focus stolen, plugin window grabbing input) that the next
    // channel down can route around. Router must keep the existing fallback
    // behavior in that case so we don't over-correct the P1-1 fix.
    let router = ChannelRouter()
    let nonTerminalEnvelope = HonestContract.encodeStateC(
        error: .axWriteFailed,
        hint: "AX write returned -25212"
    )
    let ax = TerminalStateCChannel(id: .accessibility, envelope: nonTerminalEnvelope)
    let mcu = MockChannel(id: .mcu)
    await router.register(ax)
    await router.register(mcu)

    let result = await router.route(
        operation: "track.set_mute",
        params: ["index": "0", "enabled": "true"]
    )
    #expect(result.isSuccess, "non-terminal State C should advance to MCU fallback")
    let mcuOps = await mcu.executedOps
    #expect(mcuOps.count == 1, "MCU fallback should fire on ax_write_failed")
}

// MARK: - P2 (verified-plugin envelope fidelity): single-channel non-terminal
// State C must surface VERBATIM (not wrapped in channels_exhausted).
//
// `ax_write_failed` / `readback_mismatch` are deliberately non-terminal (so a
// MULTI-channel chain can still fall back — guarded by
// testNonTerminalStateCStillFallsThrough above). But the verified-plugin ops
// (`plugin.set_param_verified` / `insert_verified`) route through a SINGLE
// `[.accessibility]` chain. Before the fix, those non-terminal envelopes fell
// through the loop and got wrapped in `channels_exhausted`, stripping AC8's
// post-write fidelity (write_attempted, rollback_*, target_identity, hc_schema,
// state). The router must instead return the channel's State C verbatim because
// a single-channel chain has no fallback target to mask it.

/// Build the exact `readback_mismatch` envelope `performVerifiedParamWrite`
/// emits on a tolerance miss (AccessibilityChannel+VerifiedPlugins.swift
/// step 13 rollback path), so this test pins the real wire shape rather than a
/// stand-in.
private func verifiedReadbackMismatchEnvelope() -> String {
    HonestContract.encodeV2StateC(
        error: .readbackMismatch,
        extras: [
            "operation": "logic_plugins.set_param_verified",
            "target_identity": [
                "plugin_id": "logic.stock.effect.compressor",
                "track_index": 0,
                "insert": 6,
            ],
            "param": "threshold",
            "requested_normalized": 60,
            "observed_normalized": 40,
            "observed_display": "40 %",
            "display_unit": "%",
            "tolerance": 1.0,
            "rollback_attempted": true,
            "rollback_succeeded": false,
            "rollback_to": 51,
            "what_was_attempted": "verify the 'Threshold' write within tolerance 1.0",
            "what_was_observed": "observed 40.0 differs from requested 60.0 beyond tolerance",
            "safe_to_retry": false,
            "write_attempted": true,
        ]
    )
}

@Test func testVerifiedSetParamReadbackMismatchSurfacesVerbatimNotChannelsExhausted() async {
    let router = ChannelRouter()
    let envelope = verifiedReadbackMismatchEnvelope()
    let ax = TerminalStateCChannel(id: .accessibility, envelope: envelope)
    await router.register(ax)

    let result = await router.route(
        operation: "plugin.set_param_verified",
        params: ["track": "0", "insert": "6"]
    )

    #expect(!result.isSuccess, "a verified readback_mismatch must remain a failure")
    #expect(
        result.message == envelope,
        "single-channel verified State C must be returned byte-for-byte, got: \(result.message)"
    )

    // Field-level fidelity: prove the AC8 / §4 payload survived the router
    // instead of being buried inside a channels_exhausted `hint` string.
    guard let obj = try? JSONSerialization.jsonObject(
        with: Data(result.message.utf8)
    ) as? [String: Any] else {
        Issue.record("router output must be a structured HC envelope, got: \(result.message)")
        return
    }
    #expect(obj["error"] as? String == "readback_mismatch", "must NOT be rewritten to channels_exhausted")
    #expect(obj["state"] as? String == "C")
    #expect(obj["hc_schema"] as? Int == 2)
    #expect(!((obj["verified"] as? Bool)!))
    #expect((obj["write_attempted"] as? Bool)!)
    #expect((obj["rollback_attempted"] as? Bool)!)
    #expect(!((obj["rollback_succeeded"] as? Bool)!))
    #expect(obj["rollback_to"] as? Double == 51)
    #expect(obj["requested_normalized"] as? Double == 60)
    #expect(obj["observed_normalized"] as? Double == 40)
    #expect(!((obj["safe_to_retry"] as? Bool)!))
    #expect(obj["target_identity"] is [String: Any], "target_identity must be preserved")
    // The exhaustion-only fields must be absent — confirms no wrapping occurred.
    #expect(obj["last_error"] == nil, "channels_exhausted wrapper must not be applied")
}

@Test func testVerifiedSetParamAxWriteFailedSurfacesVerbatimNotChannelsExhausted() async {
    // The other non-terminal verified post-write failure: the AXValue write was
    // rejected (step 11). Same single-channel verbatim contract.
    let router = ChannelRouter()
    let envelope = HonestContract.encodeV2StateC(
        error: .axWriteFailed,
        extras: [
            "operation": "logic_plugins.set_param_verified",
            "target_identity": ["plugin_id": "logic.stock.effect.compressor", "track_index": 0, "insert": 6],
            "param": "threshold",
            "requested_normalized": 60,
            "what_was_attempted": "set AXValue 60.0 on the 'Threshold' slider",
            "what_was_observed": "the AX value write was rejected",
            "safe_to_retry": true,
            "write_attempted": true,
        ]
    )
    let ax = TerminalStateCChannel(id: .accessibility, envelope: envelope)
    await router.register(ax)

    let result = await router.route(operation: "plugin.set_param_verified", params: ["track": "0"])

    #expect(!result.isSuccess)
    #expect(result.message == envelope, "ax_write_failed on a single-channel verified op must surface verbatim")
    guard let obj = try? JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any] else {
        Issue.record("expected structured envelope, got: \(result.message)")
        return
    }
    #expect(obj["error"] as? String == "ax_write_failed")
    #expect((obj["write_attempted"] as? Bool)!)
    #expect(obj["hc_schema"] as? Int == 2)
    #expect(obj["last_error"] == nil)
}

@Test func testVerifiedInsertReadbackMismatchSurfacesVerbatim() async {
    // insert_verified shares the same single-channel `[.accessibility]` chain
    // and the same non-terminal post-write codes, so it gets the same fix.
    let router = ChannelRouter()
    let envelope = HonestContract.encodeV2StateC(
        error: .readbackMismatch,
        extras: [
            "operation": "logic_plugins.insert_verified",
            "target_identity": ["plugin_id": "logic.stock.effect.compressor", "track_index": 0, "insert": 6],
            "write_attempted": true,
            "safe_to_retry": false,
        ]
    )
    let ax = TerminalStateCChannel(id: .accessibility, envelope: envelope)
    await router.register(ax)

    let result = await router.route(operation: "plugin.insert_verified", params: ["track": "0"])
    #expect(result.message == envelope, "insert_verified single-channel State C must surface verbatim")
    let obj = try? JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any]
    #expect(obj?["error"] as? String == "readback_mismatch")
    #expect(obj?["last_error"] == nil)
}

@Test func testSingleChannelFreeFormErrorStillWrapsAsChannelsExhausted() async throws {
    // Companion guard for the fix's `stateCErrorCode != nil` scope clause: a
    // single-channel op whose only channel produces a FREE-FORM (non-State-C)
    // error — or never executes — must still fall through to the structured
    // channels_exhausted envelope. This is the MCU/no-channel exhaustion
    // contract (EndToEndTests / IntegrationTests) and must not regress.
    let router = ChannelRouter()
    let ax = TerminalStateCChannel(id: .accessibility, envelope: "free-form: AX subsystem hiccup")
    await router.register(ax)

    // transport.set_tempo is single-channel [.accessibility].
    let result = await router.route(operation: "transport.set_tempo", params: ["bpm": "120"])
    #expect(!result.isSuccess)
    guard let obj = try? JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any] else {
        Issue.record("expected structured channels_exhausted envelope, got: \(result.message)")
        return
    }
    #expect(
        obj["error"] as? String == "channels_exhausted",
        "free-form single-channel error must still be wrapped (no valid State C to surface)"
    )
    #expect(obj["operation"] as? String == "transport.set_tempo")
    #expect(obj["last_error"] as? String == "free-form: AX subsystem hiccup")
    #expect(try #require(obj["terminal"] as? Bool))
    #expect(obj["terminal_scope"] as? String == "mcp_request_only")
    #expect(!(try #require(obj["human_intervention_required"] as? Bool)))
    #expect(obj["human_intervention_requests"] as? Int == 0)
    #expect(obj["human_dependent_transitions"] as? Int == 0)
    #expect(!(try #require(obj["safe_to_retry"] as? Bool)))
}

@Test func testFreeFormErrorStillFallsThrough() async {
    // Plain non-JSON error strings (legacy channels that haven't been
    // promoted to the contract yet) must keep the existing fallback
    // behavior — `isTerminalStateC` only short-circuits on real State C
    // envelopes with a known terminal error code.
    let router = ChannelRouter()
    let ax = TerminalStateCChannel(id: .accessibility, envelope: "free-form: something went wrong")
    let mcu = MockChannel(id: .mcu)
    await router.register(ax)
    await router.register(mcu)

    let result = await router.route(
        operation: "track.set_arm",
        params: ["index": "1", "enabled": "true"]
    )
    #expect(result.isSuccess, "free-form error should not be treated as terminal")
    let mcuOps = await mcu.executedOps
    #expect(mcuOps.count == 1)
}

@Test func testTransportToggleAXButtonMissFallsThroughToKeyCmd() async {
    let router = ChannelRouter()
    let ax = TerminalStateCChannel(
        id: .accessibility,
        envelope: HonestContract.encodeStateC(
            error: .elementNotFound,
            hint: "transport button 'Metronome' not located in control bar",
            extras: ["button": "Metronome"]
        )
    )
    let keyCmd = MockChannel(id: .midiKeyCommands)
    await router.register(ax)
    await router.register(keyCmd)

    let result = await router.route(operation: "transport.toggle_metronome")

    #expect(result.isSuccess, "transport toggle should fall through when AX control-bar lookup misses")
    let keyCmdOps = await keyCmd.executedOps
    #expect(keyCmdOps.count == 1)
    #expect(keyCmdOps[0].0 == "transport.toggle_metronome")
}

@Test func testTransportToggleCyclePrefersKeyCmdBeforeMCUAfterAXButtonMiss() async {
    let router = ChannelRouter()
    let ax = TerminalStateCChannel(
        id: .accessibility,
        envelope: HonestContract.encodeStateC(
            error: .elementNotFound,
            hint: "transport button 'Cycle' not located in control bar",
            extras: ["button": "Cycle"]
        )
    )
    let keyCmd = MockChannel(id: .midiKeyCommands)
    let mcu = MockChannel(id: .mcu)
    await router.register(ax)
    await router.register(keyCmd)
    await router.register(mcu)

    let result = await router.route(operation: "transport.toggle_cycle")

    #expect(result.isSuccess, "cycle toggle should use learned key command before MCU readback-unavailable success")
    let keyCmdOps = await keyCmd.executedOps
    let mcuOps = await mcu.executedOps
    #expect(keyCmdOps.count == 1)
    #expect(keyCmdOps[0].0 == "transport.toggle_cycle")
    #expect(mcuOps.isEmpty)
}

@Test func testRouterStartAllReportsChannelFailures() async {
    let router = ChannelRouter()
    await router.register(MockChannel(id: .coreMIDI))
    await router.register(FailingStartChannel(id: .appleScript))

    let report = await router.startAll(deferMIDIGroup: false)

    #expect(report.started.contains(.coreMIDI))
    #expect(report.failures[.appleScript] != nil)
    #expect(report.hasFailures)
}

@Test func issue736RouterStartsChannelsInRegistrationOrder() async {
    let router = ChannelRouter()
    let recorder = StartOrderRecorder()
    let registeredOrder: [ChannelID] = [.mcu, .midiKeyCommands, .scripter, .coreMIDI]

    for id in registeredOrder {
        await router.register(OrderedStartChannel(id: id, recorder: recorder))
    }
    _ = await router.startAll(deferMCU: false, deferMIDIGroup: false)

    let observedOrder = await recorder.snapshot()
    let preservesRegistrationOrder = observedOrder == registeredOrder
    #expect(preservesRegistrationOrder)
}

@Test func testRouterStartAllTreatsOptionalStartupFailureAsDegraded() async {
    let router = ChannelRouter()
    await router.register(FailingStartChannel(id: .accessibility))

    let report = await router.startAll()

    #expect(report.failures.isEmpty)
    #expect(report.degraded[.accessibility] != nil)
    #expect(!(report.hasFailures))
    #expect(report.hasDegraded)
}

@Test func testRouterStopAllCanSkipAccessibilityDuringForcedShutdown() async throws {
    let probe = BlockingStopProbe()
    let completion = StopAllCompletionProbe()
    let router = ChannelRouter()
    await router.register(BlockingStopChannel(id: .accessibility, probe: probe))
    await router.register(MockChannel(id: .coreMIDI))

    let stopTask = Task {
        await router.stopAll(excluding: [.accessibility])
        await completion.markCompleted()
    }

    #expect(try await waitUntil { await completion.isCompleted() })
    #expect(!probe.wasStopCalled)

    probe.unblock()
    await stopTask.value
}

// MARK: - #373: a walked-past refusal rides along

/// Measured 2026-09-14. `track.set_arm`'s accessibility rung answered
/// `logic_not_frontmost` with the hint "track 0 is exclusively selected, but Logic could not be
/// confirmed frontmost … the key was NOT posted" — and the caller received MCU's
/// `readback_unavailable` instead, because the router walked past that refusal and wrote it only to
/// a DEBUG log. Hours went into re-deriving a precondition the operation had already named.
@Test func routerCarriesTheRefusalItWalkedPast() async throws {
    let refusal = HonestContract.encodeStateC(
        error: .axWriteFailed,
        hint: "track 0 is exclusively selected, but Logic could not be confirmed frontmost.",
        extras: ["track": 0]
    )
    let router = ChannelRouter()
    let ax = MockChannel(id: .accessibility, failWith: refusal)
    let mcu = MockChannel(
        id: .mcu,
        successEnvelope: HonestContract.encodeStateB(reason: .readbackUnavailable, extras: [:])
    )
    await router.register(ax)
    await router.register(mcu)

    let result = await router.route(operation: "track.set_arm")
    #expect(result.isSuccess)
    guard case .success(let body) = result,
          let data = body.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        Issue.record("expected a JSON envelope, got \(result)")
        return
    }
    #expect(object["fallback_from_channel"] as? String == ChannelID.accessibility.rawValue)
    #expect(object["fallback_from_error"] as? String == "ax_write_failed")
    #expect((object["fallback_from_hint"] as? String ?? "").contains("frontmost"))
    // The answering channel's own fields are untouched — this is additive, not a rewrite.
    #expect(object["state"] as? String == "B")
    // Bound with `try #require` and asserted bare. Comparing an optional Bool to a literal is a
    // dead assertion in swift-testing: it passes whatever the value is.
    let success = try #require(object["success"] as? Bool)
    #expect(success)
}

/// A channel that refused without naming a cause has nothing to hand on. Carrying a bare string
/// would put noise where an actionable sentence belongs.
@Test func routerCarriesNothingFromAnUntypedFailure() async {
    let router = ChannelRouter()
    let ax = MockChannel(id: .accessibility, failWith: "Cannot find Record button on track 0")
    let mcu = MockChannel(
        id: .mcu,
        successEnvelope: HonestContract.encodeStateB(reason: .readbackUnavailable, extras: [:])
    )
    await router.register(ax)
    await router.register(mcu)

    guard case .success(let body) = await router.route(operation: "track.set_arm"),
          let data = body.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        Issue.record("expected a JSON envelope")
        return
    }
    #expect(object["fallback_from_channel"] == nil)
    #expect(object["fallback_from_error"] == nil)
}

/// The FIRST refusal is the one the routing table preferred, so it is the one worth reporting.
@Test func routerKeepsTheFirstRefusalNotTheLast() async {
    let first = HonestContract.encodeStateC(error: .axWriteFailed, hint: "first refusal")
    // Both refusals use a NON-terminal code on purpose: a terminal State C stops the walk, and
    // this test is about which refusal survives a walk that continues.
    let second = HonestContract.encodeStateC(error: .axWriteFailed, hint: "second refusal")
    let router = ChannelRouter()
    await router.register(MockChannel(id: .accessibility, failWith: first))
    await router.register(MockChannel(id: .mcu, failWith: second))
    await router.register(MockChannel(
        id: .cgEvent,
        successEnvelope: HonestContract.encodeStateA(extras: [:])
    ))

    guard case .success(let body) = await router.route(operation: "track.set_arm"),
          let data = body.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        Issue.record("expected a JSON envelope")
        return
    }
    #expect(object["fallback_from_channel"] as? String == ChannelID.accessibility.rawValue)
    #expect(object["fallback_from_hint"] as? String == "first refusal")
}

/// Nothing was walked past, so nothing is added. A first-channel success must look exactly as it
/// did before this existed.
@Test func routerAddsNothingWhenThePreferredChannelAnswers() async {
    let router = ChannelRouter()
    await router.register(MockChannel(
        id: .accessibility,
        successEnvelope: HonestContract.encodeStateA(extras: ["track": 0])
    ))

    guard case .success(let body) = await router.route(operation: "track.set_arm"),
          let data = body.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        Issue.record("expected a JSON envelope")
        return
    }
    #expect(object["fallback_from_channel"] == nil)
    #expect(object["state"] as? String == "A")
}

// MARK: - #373: a composing input source explains a synthetic-key failure

/// Measured 2026-09-14: with `com.apple.inputmethod.Korean.2SetKorean` active, a chord posted as
/// virtual key 14 with control+shift reaches Logic as `⌃⇧ㄷ` and matches no key command. Four
/// operations moved from refusing to qualifying between two sweeps that differed in nothing else.
/// The hint has to be able to say so.
@Test func inputSourceHintNamesAComposingSource() {
    let suffix = AccessibilityChannel.inputSourceHintSuffix("com.apple.inputmethod.Korean.2SetKorean")
    #expect(suffix.contains("com.apple.inputmethod.Korean.2SetKorean"))
    #expect(suffix.contains("⌃⇧ㄷ"))
}

/// A Latin LAYOUT delivers the character its key carries, so there is nothing to explain and
/// nothing to append. An unreadable source is not evidence either, and must not be blamed.
@Test func inputSourceHintStaysSilentWhenItCannotExplainAnything() {
    #expect(AccessibilityChannel.inputSourceHintSuffix("com.apple.keylayout.ABC").isEmpty)
    #expect(AccessibilityChannel.inputSourceHintSuffix("com.apple.keylayout.US").isEmpty)
    #expect(AccessibilityChannel.inputSourceHintSuffix(nil).isEmpty)
}

/// The classification is narrow on purpose: `keylayout` delivers keys, every `inputmethod`
/// composes. A remapping Latin layout (Dvorak) was NOT measured, so it is not flagged.
@Test func onlyInputMethodsAreTreatedAsComposing() {
    #expect(AccessibilityChannel.inputSourceDeliversLatinKeys("com.apple.keylayout.Dvorak"))
    #expect(AccessibilityChannel.inputSourceDeliversLatinKeys("com.apple.keylayout.ABC"))
    #expect(!AccessibilityChannel.inputSourceDeliversLatinKeys("com.apple.inputmethod.Korean.2SetKorean"))
    #expect(!AccessibilityChannel.inputSourceDeliversLatinKeys("com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese"))
}

// The two `#373 Phase C` sections that stood here drove `QualificationTransport`, which is
// held back with the rest of the qualification subsystem (its gate is opt-in and off, its
// pinned verifier is 7,522 lines behind, and a Phase-B record cannot pass its own shape
// rule). They come back with it. What stays is the router change itself, which depends on
// nothing in that subsystem.

// MARK: - 2026-12-08: the channel that tried reports the failure

/// Measured 2026-12-08 under 2-Set Korean: track.set_mute's AX rung posted 'm' three times and
/// failed with a hint naming the input source, then CGEvent (which has no mute shortcut and tried
/// nothing) answered "No keyboard shortcut mapped", and that text became the reply's hint.
@Test func testExhaustedHintComesFromTheChannelThatTried() async throws {
    let router = ChannelRouter()
    let axHint = "track 1 Mute=true: read-back never matched. Key command not observed after 3 key post(s); "
        + "active input source com.apple.inputmethod.Korean.2SetKorean."
    let ax = TerminalStateCChannel(
        id: .accessibility,
        envelope: HonestContract.encodeStateC(error: .axWriteFailed, hint: axHint)
    )
    let cg = TerminalStateCChannel(id: .cgEvent, envelope: "No keyboard shortcut mapped for: track.set_mute")
    await router.register(ax)
    await router.register(cg)

    let result = await router.route(operation: "track.set_mute", params: ["index": "1", "enabled": "true"])

    #expect(!result.isSuccess)
    let obj = try #require(try JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
    #expect(obj["error"] as? String == "channels_exhausted")
    #expect(obj["hint"] as? String == axHint)
    #expect(obj["failed_channel"] as? String == "Accessibility")
    #expect(obj["failed_error"] as? String == "ax_write_failed")
    #expect(obj["last_channel_error"] as? String == "No keyboard shortcut mapped for: track.set_mute")
}

/// Review round 1 (IME-04): the production chain for mute, solo and arm is Accessibility, MCU,
/// CGEvent. AX posts keys and exhausts its read-back; MCU refuses typed with write_attempted false;
/// CGEvent has no mapping. The reply must name AX's failure and keep its input-source detail.
@Test(arguments: ["track.set_mute", "track.set_solo", "track.set_arm"])
func testExhaustedHintSkipsANoSendRefusal(_ operation: String) async throws {
    let router = ChannelRouter()
    let axHint = "Key command not observed after 3 key post(s); active input source "
        + "com.apple.inputmethod.Korean.2SetKorean."
    let ax = TerminalStateCChannel(id: .accessibility, envelope: HonestContract.encodeStateC(
        error: .axWriteFailed, hint: axHint,
        extras: ["input_source_id": "com.apple.inputmethod.Korean.2SetKorean", "keys_posted": 3]))
    let mcu = TerminalStateCChannel(id: .mcu, envelope: HonestContract.encodeStateC(
        error: .trackStateUnreadable, hint: "\(operation) sent nothing", extras: ["write_attempted": false]))
    let cg = TerminalStateCChannel(id: .cgEvent, envelope: "No keyboard shortcut mapped for: \(operation)")
    await router.register(ax)
    await router.register(mcu)
    await router.register(cg)

    let result = await router.route(operation: operation, params: ["index": "1", "enabled": "true"])

    let obj = try #require(try JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
    #expect(obj["error"] as? String == "channels_exhausted")
    #expect(obj["failed_channel"] as? String == "Accessibility")
    #expect(obj["hint"] as? String == axHint)
    let lastError = try #require(obj["last_error"] as? String)
    #expect(lastError.contains("com.apple.inputmethod.Korean.2SetKorean"))
}

/// Review round 2 (IME-07): when no channel attempted the write, MCU's typed no-send refusal is the
/// diagnosis, not CGEvent's "No keyboard shortcut mapped".
@Test func testExhaustedKeepsTypedNoSendRefusalWhenNothingAttempted() async throws {
    let router = ChannelRouter()
    let mcuHint = "track.set_mute sent nothing: the MCU mute button state did not read"
    let mcu = TerminalStateCChannel(id: .mcu, envelope: HonestContract.encodeStateC(
        error: .trackStateUnreadable, hint: mcuHint, extras: ["write_attempted": false]))
    let cg = TerminalStateCChannel(id: .cgEvent, envelope: "No keyboard shortcut mapped for: track.set_mute")
    await router.register(mcu)
    await router.register(cg)

    let result = await router.route(operation: "track.set_mute", params: ["index": "1", "enabled": "true"])

    let obj = try #require(try JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
    #expect(obj["error"] as? String == "channels_exhausted")
    #expect(obj["hint"] as? String == mcuHint)
    #expect(obj["failed_channel"] as? String == "MCU")
    #expect(obj["failed_error"] as? String == "track_state_unreadable")
}
