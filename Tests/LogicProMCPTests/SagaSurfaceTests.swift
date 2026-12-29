import Foundation
import MCP
import Testing
@testable import LogicProMCP

private actor SagaSurfaceWriteProbeChannel: Channel {
    nonisolated let id: ChannelID
    private let cache: StateCache
    private let surface: SagaLiveTrackSurface?
    private let failureCalls: Set<Int>
    /// Whether a write actually lands. `false` models a write Logic silently
    /// ignored: neither the live surface nor the cache moves.
    private let updatesState: Bool
    private var calls: [(operation: String, params: [String: String])] = []
    private var boundarySeenAtFirstDispatch = false
    private var injectForeignTrace = false
    private(set) var starts = 0
    private var muteHook: (@Sendable () async -> Void)?
    private(set) var gatedMutes: [Bool] = []

    func onFirstMute(_ hook: @escaping @Sendable () async -> Void) {
        muteHook = hook
    }

    init(
        id: ChannelID = .accessibility,
        cache: StateCache = StateCache(),
        surface: SagaLiveTrackSurface? = nil,
        failureCalls: Set<Int> = [],
        updatesState: Bool = true
    ) {
        self.id = id
        self.cache = cache
        self.surface = surface
        self.failureCalls = failureCalls
        self.updatesState = updatesState
    }

    func start() async throws { starts += 1 }
    func stop() async {}

    func enableForeignTrace() { injectForeignTrace = true }

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        calls.append((operation, params))
        if calls.count == 1 {
            if injectForeignTrace {
                let foreign = await OperationTraceStore.shared.start(operationID: OperationID.systemSagaExecute.rawValue)
                await OperationTraceStore.shared.complete(foreign)
            }
            if let parent = OperationTraceContext.current?.parentTraceID {
                boundarySeenAtFirstDispatch = await OperationTraceStore.shared.trace(parent)?
                    .events.contains { $0.phase == .writeBoundaryCrossed } ?? false
            }
        }
        if failureCalls.contains(calls.count) {
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                extras: ["write_attempted": false]
            ))
        }
        guard let rawIndex = params["index"], let index = Int(rawIndex) else {
            return .error(HonestContract.encodeStateC(error: .invalidParams))
        }
        switch operation {
        case "track.set_mute":
            let context = OperationTraceContext.current
            let gated = context?.mutationGateAcquired == true
            gatedMutes.append(gated)
            if gated {
                let owned = context?.ownsGate() == true
                #expect(owned)
                #expect(context?.deadline != nil)
            }
            #expect(OperationTraceContext.isSingleStepMutation == gated)
            #expect(OperationTraceContext.admitPhysicalEffect())
            let hook = muteHook
            muteHook = nil
            await hook?()
            // Cancellation during the channel call must leave its write and proof intact.
            #expect(!Task.isCancelled)
            let cancelled = context?.cancellationRequested() == true
            #expect(!cancelled)
            #expect(OperationTraceContext.admitPhysicalEffect())
            let enabled = params["enabled"] == "true"
            surface?.update(index) { $0.isMuted = enabled }
            await cache.updateTrack(at: index) { $0.isMuted = enabled }
        case "track.rename":
            guard let name = params["name"] else {
                return .error(HonestContract.encodeStateC(error: .invalidParams))
            }
            if updatesState {
                surface?.update(index) { $0.name = name }
                await cache.updateTrack(at: index) { $0.name = name }
            }
        case "mixer.set_volume":
            guard let value = params["level_db"] else {
                return .error(HonestContract.encodeStateC(error: .invalidParams))
            }
            if updatesState {
                surface?.update(index) { $0.levelDB = value }
                await cache.updateTrack(at: index) { $0.levelDB = value }
            }
        default:
            return .error(HonestContract.encodeStateC(error: .commandNotExposed))
        }
        return .success(HonestContract.encodeStateA(extras: ["operation": operation]))
    }

    func healthCheck() async -> ChannelHealth {
        .healthy(detail: "saga surface write probe")
    }

    func writeCount() -> Int { calls.count }
    func recordedOperations() -> [String] { calls.map(\.operation) }
    func sawSystemBoundaryAtFirstDispatch() -> Bool { boundarySeenAtFirstDispatch }
}

private actor SagaSurfaceCountingExecutor: SagaStepExecutor {
    private var calls = 0

    func run(_ step: SagaStep) async -> StepResult {
        calls += 1
        return StepResult(state: .stateA, writeBoundaryCrossed: true, detail: "dispatched")
    }

    func readState(_ step: SagaStep) async -> ObservedState? { nil }
    func runCount() -> Int { calls }
}

private actor BlockingSagaRefreshProbe {
    private var entered = false
    private var didBlock = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func blockFirstRefresh() async {
        guard !didBlock else { return }
        didBlock = true
        entered = true
        let waiters = enteredWaiters
        enteredWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func unblock() {
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor SagaRefreshCounter {
    private var calls = 0
    func note() { calls += 1 }
    func count() -> Int { calls }
}

private actor SagaPhaseBarrier {
    private var entered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiters.append($0) }
    }

    func enterAndWait() async {
        entered = true
        let waiters = enteredWaiters
        enteredWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func release() {
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

@Suite("Saga public MCP surface", .serialized)
struct SagaSurfaceTests {
    private struct Fixture: Sendable {
        let router: ChannelRouter
        let cache: StateCache
        /// The live AX surface the saga reads — distinct from `cache`.
        let surface: SagaLiveTrackSurface
        let targetRegistry: TargetRegistry
        let journal: SagaJournal
        let channel: SagaSurfaceWriteProbeChannel
        let targets: [TargetReference]
    }

    private func withSagaEnabled<Result>(
        _ operation: () async throws -> Result
    ) async rethrows -> Result {
        try await FeatureFlags.withAdr004MutationSagaForTests(true, operation: operation)
    }

    private func withSagaFeatures<Result>(
        _ operation: () async throws -> Result
    ) async rethrows -> Result {
        try await withSagaEnabled {
            try await FeatureFlags.withAdr002TargetRefForTests(true, operation: operation)
        }
    }

    private func withTraceEnabled<Result>(
        _ operation: () async throws -> Result
    ) async rethrows -> Result {
        try await OperationTraceStore.$shared.withValue(OperationTraceStore()) {
            try await FeatureFlags.withAdr005OperationTraceForTests(true, operation: operation)
        }
    }

    private func resultObject(_ result: CallTool.Result) throws -> [String: Any] {
        guard case .text(let text, _, _) = result.content.first else {
            Issue.record("expected text tool result")
            return [:]
        }
        return try #require(
            JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        )
    }

    private func dispatcher(
        command: String,
        params: [String: Value],
        channel: SagaSurfaceWriteProbeChannel
    ) async -> CallTool.Result {
        let router = ChannelRouter()
        await router.register(channel)
        return await SystemDispatcher.handle(
            command: command,
            params: params,
            router: router,
            cache: StateCache()
        )
    }

    /// `populateState` seeds BOTH the live surface and the cache mirror. An
    /// empty live surface is what makes a before-state unavailable now — the
    /// cache is no longer a saga read source at all.
    private func makeFixture(
        failureCalls: Set<Int> = [],
        populateState: Bool = true,
        updatesState: Bool = true,
        journal: SagaJournal = SagaJournal()
    ) async -> Fixture {
        let cache = StateCache()
        let tracks = [
            TrackState(id: 0, name: "Bass", type: .audio, levelDB: "-30.0"),
            TrackState(id: 1, name: "Keys", type: .softwareInstrument, levelDB: "-32.0"),
        ]
        if populateState { await cache.updateTracks(tracks) }
        let surface = SagaLiveTrackSurface(populateState ? tracks : [])
        let targetRegistry = TargetRegistry()
        var targets: [TargetReference] = []
        for track in tracks {
            let descriptor = TargetDescriptor(trackIndex: track.id, trackName: track.name)
            targets.append(await targetRegistry.bind(
                kind: .track,
                descriptor: descriptor,
                fingerprint: descriptor.fingerprint
            ))
        }
        let channel = SagaSurfaceWriteProbeChannel(
            cache: cache,
            surface: surface,
            failureCalls: failureCalls,
            updatesState: updatesState
        )
        let router = ChannelRouter()
        await router.register(channel)
        return Fixture(
            router: router,
            cache: cache,
            surface: surface,
            targetRegistry: targetRegistry,
            journal: journal,
            channel: channel,
            targets: targets
        )
    }

    private func step(
        operationID: OperationID,
        target: TargetReference,
        valueParameter: String,
        value: Value
    ) -> Value {
        .object([
            "operation_id": .string(operationID.rawValue),
            "target_ref": .string(target.rawValue),
            "params": .object([valueParameter: value]),
            "expected_inverse": .object([
                "operation_id": .string(operationID.rawValue),
                "value_parameter": .string(valueParameter),
            ]),
        ])
    }

    private func plan(
        idempotencyKey: String,
        steps: [Value]
    ) -> [String: Value] {
        [
            "steps": .array(steps),
            "idempotency_key": .string(idempotencyKey),
        ]
    }

    private func twoStepPlan(_ fixture: Fixture, key: String) -> [String: Value] {
        plan(idempotencyKey: key, steps: [
            step(
                operationID: .tracksRename,
                target: fixture.targets[0],
                valueParameter: "name",
                value: .string("Sub Bass")
            ),
            step(
                operationID: .mixerSetVolume,
                target: fixture.targets[1],
                valueParameter: "level_db",
                value: .string("-8.0")
            ),
        ])
    }

    private func dispatch(
        command: String,
        params: [String: Value],
        fixture: Fixture,
        dialogPresent: @escaping @Sendable () -> Bool = { false },
        mutationGate: LogicMutationGate? = nil,
        sagaAfterJournalBegin: (@Sendable () async -> Void)? = nil,
        sagaRefreshAfterWrite: (@Sendable () async -> Void)? = nil,
        sagaLifecycleDeadline: ContinuousClock.Instant? = nil
    ) async -> CallTool.Result {
        await SystemDispatcher.handle(
            command: command,
            params: params,
            router: fixture.router,
            cache: fixture.cache,
            targetRegistry: fixture.targetRegistry,
            dialogPresent: dialogPresent,
            sagaJournal: fixture.journal,
            mutationGate: mutationGate,
            sagaAfterJournalBegin: sagaAfterJournalBegin,
            sagaRefreshAfterWrite: sagaRefreshAfterWrite,
            sagaLiveReadback: fixture.surface.readback,
            sagaLifecycleDeadline: sagaLifecycleDeadline
        )
    }

    @Test("saga wire rejects unknown keys, wrong types, and blank keys before writes")
    func strictWireValidationIsStateCAndWriteFree() async throws {
        var malformed: [[String: Value]] = [
            [
                "steps": .array([]),
                "idempotency_key": .string("unknown-plan-key"),
                "unexpected": .bool(true),
            ],
            [
                "steps": .string("not-an-array"),
                "idempotency_key": .string("wrong-steps-type"),
            ],
            [
                "steps": .array([.object([
                    "operation_id": .string(OperationID.tracksRename.rawValue),
                    "params": .object(["name": .string("Lead")]),
                    "expected_inverse": .object([
                        "operation_id": .string(OperationID.tracksRename.rawValue),
                        "value_parameter": .string("name"),
                    ]),
                    "unexpected": .bool(true),
                ])]),
                "idempotency_key": .string("unknown-step-key"),
            ],
            [
                "steps": .array([]),
                "idempotency_key": .string("   "),
            ],
            plan(idempotencyKey: "rename-type", steps: [
                .object([
                    "operation_id": .string(OperationID.tracksRename.rawValue),
                    "params": .object(["name": .int(42)]),
                    "expected_inverse": .object([
                        "operation_id": .string(OperationID.tracksRename.rawValue),
                        "value_parameter": .string("name"),
                    ]),
                ]),
            ]),
            plan(idempotencyKey: "volume-type", steps: [
                .object([
                    "operation_id": .string(OperationID.mixerSetVolume.rawValue),
                    "params": .object(["level_db": .double(0.8)]),
                    "expected_inverse": .object([
                        "operation_id": .string(OperationID.mixerSetVolume.rawValue),
                        "value_parameter": .string("level_db"),
                    ]),
                ]),
            ]),
            plan(idempotencyKey: "toggle-type", steps: [
                .object([
                    "operation_id": .string(OperationID.tracksMute.rawValue),
                    "params": .object(["enabled": .int(1)]),
                    "expected_inverse": .object([
                        "operation_id": .string(OperationID.tracksMute.rawValue),
                        "value_parameter": .string("enabled"),
                    ]),
                ]),
            ]),
            plan(idempotencyKey: "unknown-param", steps: [
                .object([
                    "operation_id": .string(OperationID.tracksRename.rawValue),
                    "params": .object([
                        "name": .string("Lead"),
                        "unexpected": .bool(true),
                    ]),
                    "expected_inverse": .object([
                        "operation_id": .string(OperationID.tracksRename.rawValue),
                        "value_parameter": .string("name"),
                    ]),
                ]),
            ]),
            [
                "steps": .array([]),
                "idempotency_key": .string(String(repeating: "k", count: 257)),
            ],
        ]
        malformed.append(plan(
            idempotencyKey: "too-many-steps",
            steps: Array(repeating: .object([
                "operation_id": .string(OperationID.tracksRename.rawValue),
                "params": .object(["name": .string("Lead")]),
                "expected_inverse": .object([
                    "operation_id": .string(OperationID.tracksRename.rawValue),
                    "value_parameter": .string("name"),
                ]),
            ]), count: SagaWire.maxPlanSteps + 1)
        ))

        for command in ["saga_preflight", "saga_execute"] {
            for params in malformed {
                let channel = SagaSurfaceWriteProbeChannel()
                let result = await dispatcher(
                    command: command,
                    params: params,
                    channel: channel
                )
                let object = try resultObject(result)
                #expect(result.isError!)
                #expect(object["state"] as? String == "C")
                #expect(object["error"] as? String == "invalid_params")
                #expect(object["journal_scope"] as? String == "session")
                let terminal = try #require(object["terminal"] as? Bool)
                #expect(terminal)
                #expect(object["terminal_scope"] as? String == "mcp_request_only")
                let humanInterventionRequired = try #require(
                    object["human_intervention_required"] as? Bool
                )
                #expect(!humanInterventionRequired)
                #expect(object["human_intervention_requests"] as? Int == 0)
                #expect(object["human_dependent_transitions"] as? Int == 0)
                #expect(await channel.writeCount() == 0)
            }
        }

        for command in ["saga_status", "saga_cancel"] {
            let channel = SagaSurfaceWriteProbeChannel()
            let result = await dispatcher(
                command: command,
                params: [
                    "idempotency_key": .string("strict-key"),
                    "unexpected": .bool(true),
                ],
                channel: channel
            )
            let object = try resultObject(result)
            #expect(result.isError!)
            #expect(object["state"] as? String == "C")
            #expect(object["error"] as? String == "invalid_params")
            let terminal = try #require(object["terminal"] as? Bool)
            #expect(terminal)
            #expect(object["terminal_scope"] as? String == "mcp_request_only")
            let humanInterventionRequired = try #require(
                object["human_intervention_required"] as? Bool
            )
            #expect(!humanInterventionRequired)
            #expect(object["human_intervention_requests"] as? Int == 0)
            #expect(object["human_dependent_transitions"] as? Int == 0)
            #expect(await channel.writeCount() == 0)
        }
    }

    @Test("Server saga mute and direct mute use the same acknowledged channel")
    func serverSagaMute() async throws {
        let fixture = await makeFixture()
        fixture.surface.update(0) { $0.isMuted = false }
        let mcu = SagaSurfaceWriteProbeChannel(id: .mcu)
        await fixture.router.register(mcu)
        let server = LogicProServer(pollerRuntime: .fastTest, router: fixture.router,
            cache: fixture.cache, targetRegistry: fixture.targetRegistry)
        let handlers = await server.makeHandlers(liveTrackNames: { [0: "Bass", 1: "Keys"] },
            sagaLiveReadback: fixture.surface.readback)
        let params = plan(idempotencyKey: "server-mute", steps: [
            step(operationID: .tracksMute, target: fixture.targets[0],
                 valueParameter: "enabled", value: .bool(true))
        ])
        let response = await withSagaFeatures {
            await handlers.callTool(.init(name: "logic_system", arguments: [
                "command": .string("saga_execute"), "params": .object(params)
            ]))
        }
        let body = try resultObject(response)
        #expect(body["saga_state"] as? String == "completed", "\(body)")
        let muted = fixture.surface.snapshot(0)?.isMuted == true
        #expect(muted)
        #expect(await fixture.channel.recordedOperations() == ["track.set_mute"])
        let direct = await handlers.callTool(.init(name: "logic_tracks", arguments: [
            "command": .string("mute"),
            "params": .object(["index": .int(0), "enabled": .bool(false)])
        ]))
        let succeeded = response.isError != true && direct.isError != true
        #expect(succeeded)
        let restored = fixture.surface.snapshot(0)?.isMuted == false
        #expect(restored)
        #expect(await fixture.channel.gatedMutes == [true, true])
        #expect(await mcu.writeCount() == 0)
    }

    @Test("A direct executor without a gate requires acknowledgement without installing admission")
    func ungatedSagaMute() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture()
            fixture.surface.update(0) { $0.isMuted = false }
            let mcu = SagaSurfaceWriteProbeChannel(id: .mcu)
            await fixture.router.register(mcu)
            let params = plan(idempotencyKey: "ungated", steps: [
                step(operationID: .tracksMute, target: fixture.targets[0],
                     valueParameter: "enabled", value: .bool(true))
            ])
            let result = await dispatch(command: "saga_execute", params: params, fixture: fixture)
            let body = try resultObject(result)
            #expect(body["saga_state"] as? String == "completed")
            #expect(await fixture.channel.gatedMutes == [false])
            #expect(await mcu.writeCount() == 0)
        }
    }

    enum CancellationSource: CaseIterable, Sendable { case client, sagaCancel }

    @Test("Cancellation during step one lets it verify, restores it and prevents step two",
          arguments: CancellationSource.allCases)
    func serverSagaCancellation(source: CancellationSource) async throws {
        let fixture = await makeFixture()
        fixture.surface.update(0) { $0.isMuted = false }
        let mcu = SagaSurfaceWriteProbeChannel(id: .mcu)
        await fixture.router.register(mcu)
        _ = await fixture.router.startAll()
        let server = LogicProServer(pollerRuntime: .fastTest, router: fixture.router,
            cache: fixture.cache, targetRegistry: fixture.targetRegistry)
        let live = fixture.surface.readback
        let readback = SagaLiveReadback(readTrackName: live.readTrackName,
            readTrackLevelDB: live.readTrackLevelDB, readTrackPan: live.readTrackPan,
            readTrackToggle: { index, field in
                // A real AX walk would stop immediately in a cancelled task.
                guard !Task.isCancelled, !AXHelpers.walkStopped,
                      OperationTraceContext.current?.cancellationRequested() != true else { return nil }
                return await live.readTrackToggle(index, field)
            })
        let handlers = await server.makeHandlers(liveTrackNames: { [0: "Bass", 1: "Keys"] },
            sagaLiveReadback: readback)
        let params = plan(idempotencyKey: "cancel-two", steps: [
            step(operationID: .tracksMute, target: fixture.targets[0],
                 valueParameter: "enabled", value: .bool(true)),
            step(operationID: .tracksRename, target: fixture.targets[1],
                 valueParameter: "name", value: .string("Never written"))
        ])
        let start = AsyncStream<Void>.makeStream()
        let request = Task {
            for await _ in start.stream { break }
            return await FeatureFlags.withAdr004MutationSagaForTests(true) {
                await handlers.callTool(.init(name: "logic_system", arguments: [
                    "command": .string("saga_execute"), "params": .object(params)
                ]))
            }
        }
        await fixture.channel.onFirstMute {
            switch source {
            case .client:
                request.cancel() // MCP notifications/cancelled cancels the handler task.
            case .sagaCancel:
                let pending = await handlers.callTool(.init(name: "logic_system", arguments: [
                    "command": .string("saga_cancel"),
                    "params": .object(["idempotency_key": .string("cancel-two")])
                ]))
                let accepted = pending.isError != true
                #expect(accepted)
            }
        }
        start.continuation.yield(())
        start.continuation.finish()
        let body = try resultObject(await request.value)
        #expect(body["saga_state"] as? String == "fullyCompensated", "\(body)")
        let steps = try #require(body["steps"] as? [[String: Any]])
        #expect(steps.count == 1)
        let first = try #require(steps.first)
        let result = try #require(first["result"] as? [String: Any])
        #expect(result["state"] as? String == "A")
        #expect(await fixture.channel.gatedMutes == [true, true])
        #expect(await mcu.starts == 0)
        let evidence = try #require(first["evidence"] as? [String: Any])
        let verification = try #require(evidence["verification"] as? [String: Any])
        #expect(verification["disposition"] as? String == "applied")
        let observed = try #require(verification["readback"] as? [String: Any])
        let applied = try #require(observed["value"] as? Bool)
        #expect(applied)
        let compensation = try #require(first["compensation"] as? [String: Any])
        #expect(compensation["disposition"] as? String == "verified")
        let restored = try #require(compensation["readback"] as? [String: Any])
        let muted = try #require(restored["value"] as? Bool)
        #expect(!muted)
        #expect(await fixture.channel.recordedOperations() == ["track.set_mute", "track.set_mute"])
        #expect(await mcu.writeCount() == 0)
        do {
            let held = fixture.surface.snapshot(0)?.isMuted == false
            #expect(held)
        }
        #expect(fixture.surface.snapshot(1)?.name == "Keys")
    }

    @Test("An MCU request without gate ownership is not a cancellation", arguments: [false, true])
    func missingMCUGate(deferred: Bool) async throws {
        let router = ChannelRouter()
        let mcu = SagaSurfaceWriteProbeChannel(id: .mcu)
        await router.register(mcu)
        if deferred { _ = await router.startAll() }
        let result = await OperationTraceContext.$current.withValue(OperationTraceContext()) {
            await router.route(operation: "track.set_mute")
        }
        let body = try #require(decodedJSONObject(result.message))
        #expect(body["error"] as? String == "mutation_gate_not_owned")
        do {
            let held = body["write_attempted"] as? Bool == false
            #expect(held)
        }
        #expect(await mcu.writeCount() == 0)
    }

    @Test("preflight reports engine issues and guarantees zero writes")
    func emptyPlanPreflightReportsIssueWithoutWrites() async throws {
        try await withSagaEnabled {
            let channel = SagaSurfaceWriteProbeChannel()
            let result = await dispatcher(
                command: "saga_preflight",
                params: [
                    "steps": .array([]),
                    "idempotency_key": .string("empty-plan"),
                ],
                channel: channel
            )
            let object = try resultObject(result)
            let issues = try #require(object["issues"] as? [[String: Any]])

            do {
                let held = result.isError != true
                #expect(held)
            }
            #expect(!(try #require(object["ok"] as? Bool)))
            #expect(issues.contains { $0["code"] as? String == "empty_plan" })
            #expect(object["writes_performed"] as? Int == 0)
            #expect(await channel.writeCount() == 0)
        }
    }

    @Test("preflight gate refusal is request-terminal and safe to retry without a write")
    func preflightGateRefusalIsRequestTerminal() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture()
            let gate = LogicMutationGate()
            let held = try #require(gate.tryAcquire(operation: "test.preflight-holder"))
            defer { gate.release(held) }
            let sendLevelStep: Value = .object([
                "operation_id": .string(OperationID.mixerSetSendLevelVerified.rawValue),
                "target_ref": .string(fixture.targets[0].rawValue),
                "params": .object([
                    "ordinal": .int(0),
                    "level_db": .string("-6"),
                    "expected_current": .string("-∞"),
                ]),
                "expected_inverse": .object([
                    "operation_id": .string(OperationID.mixerSetSendLevelVerified.rawValue),
                    "value_parameter": .string("level_db"),
                ]),
            ])

            let result = await dispatch(
                command: "saga_preflight",
                params: plan(idempotencyKey: "preflight-gate-busy", steps: [sendLevelStep]),
                fixture: fixture,
                mutationGate: gate
            )
            let body = try resultObject(result)
            let failed = try #require(result.isError)
            let verified = try #require(body["verified"] as? Bool)
            let attempted = try #require(body["write_attempted"] as? Bool)
            let retryable = try #require(body["safe_to_retry"] as? Bool)
            let terminal = try #require(body["terminal"] as? Bool)
            let humanRequired = try #require(body["human_intervention_required"] as? Bool)

            #expect(failed)
            #expect(body["state"] as? String == "C")
            #expect(body["error"] as? String == "verified_op_in_progress")
            #expect(body["operation"] as? String == OperationID.systemSagaPreflight.rawValue)
            #expect(!verified)
            #expect(!attempted)
            #expect(retryable)
            #expect(terminal)
            #expect(body["terminal_scope"] as? String == "mcp_request_only")
            #expect(!humanRequired)
            #expect(body["human_intervention_requests"] as? Int == 0)
            #expect(body["human_dependent_transitions"] as? Int == 0)
            #expect(await fixture.channel.writeCount() == 0)
        }
    }

    @Test("saga_status registry keys match its in-process exact parser")
    func sagaStatusRegistryMatchesDispatcherValidation() async throws {
        // Deterministic saga parser only; AX/CGEvent parameter truth remains live qualification (B4).
        let spec = try #require(OperationRegistry.spec(
            tool: ToolID.logicSystem.rawValue,
            command: "saga_status"
        ))
        #expect(spec.allowedParams == ["idempotency_key"])
        #expect(OperationRegistry.strictParamValidationOptOuts.contains(spec.id))

        let allowedChannel = SagaSurfaceWriteProbeChannel()
        let allowed = await dispatcher(
            command: "saga_status",
            params: ["idempotency_key": .string("registry-parser-proof")],
            channel: allowedChannel
        )
        let allowedBody = try resultObject(allowed)
        #expect(allowed.isError!)
        #expect(allowedBody["error"] as? String == "element_not_found")
        #expect(allowedBody["journal_scope"] as? String == "session")
        #expect(await allowedChannel.writeCount() == 0)
        #expect(LogicProServer.strictParamValidationResult(
            tool: spec.tool.rawValue,
            command: spec.command,
            params: ["idempotency_key": .string("registry-parser-proof")]
        ) == nil)

        for key in ["index", "target_ref", "__unregistered"] {
            let channel = SagaSurfaceWriteProbeChannel()
            let rejected = await dispatcher(
                command: "saga_status",
                params: [
                    "idempotency_key": .string("registry-parser-proof"),
                    key: .string("rejected"),
                ],
                channel: channel
            )
            let body = try resultObject(rejected)
            #expect(rejected.isError!)
            #expect(body["state"] as? String == "C")
            #expect(body["error"] as? String == "invalid_params")
            #expect(body["journal_scope"] as? String == "session")
            #expect(await channel.writeCount() == 0)
            #expect(LogicProServer.strictParamValidationResult(
                tool: spec.tool.rawValue,
                command: spec.command,
                params: [key: .string("generic opt-out remains explicit")]
            ) == nil)
        }
    }

    @Test("status and cancel return typed missing-record failures")
    func missingJournalRecordIsTyped() async throws {
        for command in ["saga_status", "saga_cancel"] {
            let channel = SagaSurfaceWriteProbeChannel()
            let result = await dispatcher(
                command: command,
                params: ["idempotency_key": .string("missing-record")],
                channel: channel
            )
            let object = try resultObject(result)
            #expect(result.isError!)
            #expect(object["state"] as? String == "C")
            #expect(object["error"] as? String == "element_not_found")
            #expect(object["journal_scope"] as? String == "session")
            #expect(!(try #require(object["journal_survives_process_restart"] as? Bool)))
            #expect(await channel.writeCount() == 0)
        }
    }

    @Test("logic_system documents the four saga commands and honest limits")
    func toolDescriptionDocumentsSagaContract() throws {
        let description = try #require(SystemDispatcher.tool.description)

        for command in ["saga_preflight", "saga_execute", "saga_status", "saga_cancel"] {
            #expect(description.contains(command))
        }
        #expect(description.contains("does not promise all-or-nothing completion or durable recovery"))
        #expect(description.contains("cleared when the server session ends"))
        #expect(description.contains("process restart"))
    }

    @Test("preflight reports per-step before-state availability and an unavailable issue")
    func preflightAvailabilityIsPerStepAndWriteFree() async throws {
        try await withSagaFeatures {
            let ready = await makeFixture()
            let readyResult = await dispatch(
                command: "saga_preflight",
                params: twoStepPlan(ready, key: "preflight-ready"),
                fixture: ready
            )
            let readyObject = try resultObject(readyResult)
            let readyAvailability = try #require(
                readyObject["before_state_availability"] as? [[String: Any]]
            )

            #expect(try #require(readyObject["ok"] as? Bool))
            #expect(readyAvailability.count == 2)
            #expect(readyAvailability.allSatisfy { ($0["available"] as? Bool)! })
            #expect(await ready.channel.writeCount() == 0)

            let unavailable = await makeFixture(populateState: false)
            let unavailableResult = await dispatch(
                command: "saga_preflight",
                params: plan(idempotencyKey: "preflight-unavailable", steps: [
                    step(
                        operationID: .tracksRename,
                        target: unavailable.targets[0],
                        valueParameter: "name",
                        value: .string("Lead")
                    ),
                ]),
                fixture: unavailable
            )
            let unavailableObject = try resultObject(unavailableResult)
            let issues = try #require(unavailableObject["issues"] as? [[String: Any]])
            let availability = try #require(
                unavailableObject["before_state_availability"] as? [[String: Any]]
            )
            let firstAvailability = try #require(availability.first)
            let isAvailable = try #require(firstAvailability["available"] as? Bool)

            #expect(!(try #require(unavailableObject["ok"] as? Bool)))
            #expect(issues.contains { $0["code"] as? String == "before_state_unavailable" })
            #expect(!isAvailable)
            #expect(await unavailable.channel.writeCount() == 0)
        }
    }

    @Test("two-step execute returns State A with per-step evidence")
    func executeSuccessReturnsEvidence() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture()
            let result = await dispatch(
                command: "saga_execute",
                params: twoStepPlan(fixture, key: "execute-success"),
                fixture: fixture
            )
            let object = try resultObject(result)
            let steps = try #require(object["steps"] as? [[String: Any]])
            let isError = result.isError!

            #expect(!isError)
            #expect(object["state"] as? String == "A")
            #expect(try #require(object["success"] as? Bool))
            #expect(!(try #require(object["duplicate"] as? Bool)))
            #expect(steps.count == 2)
            for step in steps {
                let stepResult = try #require(step["result"] as? [String: Any])
                let evidence = try #require(step["evidence"] as? [String: Any])
                let verification = try #require(evidence["verification"] as? [String: Any])
                let readback = try #require(verification["readback"] as? [String: Any])
                #expect(stepResult["state"] as? String == "A")
                #expect(verification["disposition"] as? String == "applied")
                #expect(!(try #require(readback["evidence"] as? String)).isEmpty)

                // LPMCP-PRD-004: every serialized saga observation names an
                // independent LIVE read, structurally — not just in prose.
                let before = try #require(evidence["before_state"] as? [String: Any])
                for observation in [before, readback] {
                    let summary = try #require(observation["evidence"] as? String)
                    #expect(summary.hasPrefix("ax_live "))
                    #expect(!summary.contains("state_cache"))
                    #expect(observation["provenance"] as? String == "live_independent")
                    #expect(observation["track_index"] is NSNumber)
                    #expect(!(try #require(observation["read_source"] as? String)).isEmpty)
                    #expect(!(try #require(observation["field"] as? String)).isEmpty)
                    #expect(!(try #require(observation["sampled_at"] as? String)).isEmpty)
                }

                // ...and the comparator that decided it is on the wire.
                let comparison = try #require(verification["comparison"] as? [String: Any])
                let comparator = try #require(comparison["comparator"] as? String)
                #expect(["exact", "abs_eps"].contains(comparator))
                #expect(try #require(comparison["equal"] as? Bool))
            }

            // The whole envelope must never claim a cache provenance anywhere.
            guard case .text(let rawBody, _, _) = result.content.first else {
                Issue.record("expected text tool result")
                return
            }
            #expect(!rawBody.contains("state_cache"))
            #expect(rawBody.contains("ax_live"))
            #expect(rawBody.contains("live_independent"))
            let volumeEvidence = try #require(steps[1]["evidence"] as? [String: Any])
            let volumeVerification = try #require(
                volumeEvidence["verification"] as? [String: Any]
            )
            let volumeReadback = try #require(
                volumeVerification["readback"] as? [String: Any]
            )
            #expect(volumeReadback["value"] as? String == "-8.0")
            #expect(await fixture.channel.recordedOperations() == [
                "track.rename", "mixer.set_volume",
            ])
        }
    }

    /// LPMCP-PRD-004 — the debt, at the public surface. `refreshAfterWrite` is a
    /// RESOURCE-cache mitigation and nothing more: it must never be able to
    /// manufacture a saga verification.
    ///
    /// Here the write does NOT land (the live fader stays 0.2) but the refresh
    /// writes the desired 0.75 into the cache mirror. Pre-fix, the saga read
    /// that cache, saw its own refresh echoed back, and reported a clean State A
    /// for a write that never happened — the cache verifying the cache. Now the
    /// saga reads the live surface, sees 0.2 against a desired 0.75, and reports
    /// drift instead of a false success.
    @Test("refreshAfterWrite cannot manufacture a saga verification")
    func refreshAfterWriteCannotManufactureVerification() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture(updatesState: false)
            let refreshed = SagaRefreshCounter()
            let result = try resultObject(await dispatch(
                command: "saga_execute",
                params: plan(idempotencyKey: "refresh-before-verify", steps: [
                    step(
                        operationID: .mixerSetVolume,
                        target: fixture.targets[1],
                        valueParameter: "level_db",
                        value: .string("-10.0")
                    ),
                ]),
                fixture: fixture,
                sagaRefreshAfterWrite: {
                    await refreshed.note()
                    await fixture.cache.updateTrack(at: 1) { $0.levelDB = "-10.0" }
                }
            ))

            // refreshAfterWrite still runs on the write path (it stays as the
            // resource-cache mitigation it was always meant to be)...
            #expect(await refreshed.count() == 1)
            #expect(await fixture.cache.getTracks()[1].levelDB == "-10.0")
            #expect(await fixture.channel.writeCount() == 1)

            // ...but it did NOT buy a State A. The live fader never moved.
            #expect(result["state"] as? String != "A")
            #expect(fixture.surface.snapshot(1)?.levelDB == "-32.0")

            let steps = try #require(result["steps"] as? [[String: Any]])
            let evidence = try #require(steps.first?["evidence"] as? [String: Any])
            let verification = try #require(evidence["verification"] as? [String: Any])
            #expect(verification["disposition"] as? String == "unknown")
            let readback = try #require(verification["readback"] as? [String: Any])
            #expect(readback["provenance"] as? String == "live_independent")
            #expect(readback["value"] as? String == "-32.0")
        }
    }

    @Test("second-step failure stays State C after reverse compensation")
    func executeFailureReturnsCompensationEvidence() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture(failureCalls: [2])
            let result = await dispatch(
                command: "saga_execute",
                params: twoStepPlan(fixture, key: "execute-compensated"),
                fixture: fixture
            )
            let object = try resultObject(result)
            let compensation = try #require(object["compensation"] as? [String: Any])
            let readback = try #require(compensation["readback_evidence"] as? [[String: Any]])
            let summary = try #require(compensation["journal_summary"] as? [String: Any])

            #expect(result.isError!)
            #expect(object["state"] as? String == "C")
            #expect(object["error"] as? String == "saga_execution_failed")
            #expect(compensation["status"] as? String == "fully_compensated")
            #expect(try #require(compensation["fully_compensated"] as? Bool))
            #expect(!readback.isEmpty)
            #expect(summary["record_count"] as? Int == 2)
            #expect(summary["write_boundary_count"] as? Int == 2)
            #expect(summary["forward_write_boundary_count"] as? Int == 1)
            #expect(summary["compensation_write_boundary_count"] as? Int == 1)
            #expect(await fixture.channel.recordedOperations() == [
                "track.rename", "mixer.set_volume", "track.rename",
            ])
            #expect((await fixture.cache.getTracks()).first?.name == "Bass")
        }
    }

    @Test("an idempotency key cannot replay a different plan")
    func idempotencyKeyIsBoundToCanonicalPlan() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture()
            let firstPlan = twoStepPlan(fixture, key: "plan-bound-key")
            let secondPlan = plan(idempotencyKey: "plan-bound-key", steps: [
                step(
                    operationID: .tracksRename,
                    target: fixture.targets[0],
                    valueParameter: "name",
                    value: .string("Different Name")
                ),
            ])

            let first = try resultObject(await dispatch(
                command: "saga_execute",
                params: firstPlan,
                fixture: fixture
            ))
            let preflight = try resultObject(await dispatch(
                command: "saga_preflight",
                params: secondPlan,
                fixture: fixture
            ))
            let conflict = try resultObject(await dispatch(
                command: "saga_execute",
                params: secondPlan,
                fixture: fixture
            ))
            let preflightIssues = try #require(preflight["issues"] as? [[String: Any]])

            #expect(first["state"] as? String == "A")
            #expect(!(try #require(preflight["ok"] as? Bool)))
            #expect(preflightIssues.contains {
                $0["code"] as? String == "idempotency_key_conflict"
            })
            #expect(preflight["before_state_availability"] != nil)
            #expect(conflict["state"] as? String == "C")
            #expect(conflict["error"] as? String == "idempotency_key_conflict")
            #expect(conflict["steps"] == nil)
            #expect(await fixture.channel.writeCount() == 2)
        }
    }

    @Test("execute classifies unavailable before-state separately from malformed input")
    func executeUnavailableBeforeStateIsReadbackUnavailable() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture(populateState: false)
            let result = try resultObject(await dispatch(
                command: "saga_execute",
                params: plan(idempotencyKey: "execute-no-before", steps: [
                    step(
                        operationID: .tracksRename,
                        target: fixture.targets[0],
                        valueParameter: "name",
                        value: .string("Lead")
                    ),
                ]),
                fixture: fixture
            ))

            #expect(result["state"] as? String == "C")
            #expect(result["error"] as? String == "readback_unavailable")
            #expect(await fixture.channel.writeCount() == 0)
        }
    }

    @Test("execute preserves feature-disabled and stale-target failure classes")
    func executePreflightFailureClassesAreTyped() async throws {
        let featureFixture = await makeFixture()
        let featureResult = try await FeatureFlags.withAdr004MutationSagaForTests(false) {
            try await FeatureFlags.withAdr002TargetRefForTests(true) {
                try resultObject(await dispatch(
                    command: "saga_execute",
                    params: twoStepPlan(featureFixture, key: "feature-disabled"),
                    fixture: featureFixture
                ))
            }
        }
        #expect(featureResult["error"] as? String == "not_supported")
        #expect(await featureFixture.channel.writeCount() == 0)

        try await withSagaFeatures {
            let staleFixture = await makeFixture()
            let stale = try resultObject(await dispatch(
                command: "saga_execute",
                params: plan(idempotencyKey: "stale-target", steps: [
                    step(
                        operationID: .tracksRename,
                        target: TargetReference(rawValue: "trk_missing"),
                        valueParameter: "name",
                        value: .string("Lead")
                    ),
                ]),
                fixture: staleFixture
            ))
            #expect(stale["error"] as? String == "stale_target_reference")
            #expect(await staleFixture.channel.writeCount() == 0)
        }
    }

    @Test("failed compensation returns State B with reconciliation evidence")
    func uncertainCompensationReturnsStateB() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture(failureCalls: [2, 3])
            let result = await dispatch(
                command: "saga_execute",
                params: twoStepPlan(fixture, key: "execute-reconcile"),
                fixture: fixture
            )
            let object = try resultObject(result)
            let compensation = try #require(object["compensation"] as? [String: Any])
            let evidence = try #require(compensation["readback_evidence"] as? [[String: Any]])
            let isError = result.isError!

            #expect(!isError)
            #expect(object["state"] as? String == "B")
            #expect(object["reason"] as? String == "saga_reconciliation_required")
            #expect(compensation["status"] as? String == "compensation_failed")
            #expect(!(try #require(compensation["fully_compensated"] as? Bool)))
            #expect(!evidence.isEmpty)
        }
    }

    @Test("completed idempotency key returns the stored outcome and status without re-execution")
    func duplicateAndStatusUseSessionJournal() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture()
            let params = twoStepPlan(fixture, key: "duplicate-completed")
            let first = try resultObject(await dispatch(
                command: "saga_execute",
                params: params,
                fixture: fixture
            ))
            let duplicate = try resultObject(await dispatch(
                command: "saga_execute",
                params: params,
                fixture: fixture
            ))
            let status = try resultObject(await dispatch(
                command: "saga_status",
                params: ["idempotency_key": .string("duplicate-completed")],
                fixture: fixture
            ))
            let record = try #require(status["record"] as? [String: Any])
            let outcome = try #require(record["outcome"] as? [String: Any])

            #expect(!(try #require(first["duplicate"] as? Bool)))
            #expect(try #require(duplicate["duplicate"] as? Bool))
            #expect(duplicate["state"] as? String == "A")
            #expect(await fixture.channel.writeCount() == 2)
            #expect(record["status"] as? String == "completed")
            #expect(outcome["state"] as? String == "A")
            #expect(status["journal_scope"] as? String == "session")

            let cancel = try resultObject(await dispatch(
                command: "saga_cancel",
                params: ["idempotency_key": .string("duplicate-completed")],
                fixture: fixture
            ))
            #expect(cancel["state"] as? String == "C")
            #expect(cancel["error"] as? String == "unsupported_state")
        }
    }

    /// LPMCP-PRD-005: capacity now means "cannot admit a NEW key" — the COMPACT
    /// replay-protection tier is full. This test used to pin `maxRecords: 1`
    /// (the body tier) rejecting a second key; bodies are now reclaimable, so
    /// exhausting the body tier admits the new key by evicting an older BODY
    /// (see SagaJournalReclaimTests). Saturating the compact tier is what still
    /// fails closed, and it must, because admitting a key we cannot
    /// replay-protect is a correctness hole rather than an availability one.
    @Test("bounded journal fails closed once the compact replay tier is full")
    func journalCapacityFailsClosed() async throws {
        try await withSagaFeatures {
            let journal = SagaJournal(maxRecords: 1, compactCapacity: 1)
            let fixture = await makeFixture(journal: journal)
            let first = try resultObject(await dispatch(
                command: "saga_execute",
                params: twoStepPlan(fixture, key: "capacity-first"),
                fixture: fixture
            ))
            let second = try resultObject(await dispatch(
                command: "saga_execute",
                params: plan(idempotencyKey: "capacity-second", steps: [
                    step(
                        operationID: .mixerSetVolume,
                        target: fixture.targets[1],
                        valueParameter: "level_db",
                        value: .string("-16.0")
                    ),
                ]),
                fixture: fixture
            ))

            #expect(first["state"] as? String == "A")
            #expect(second["state"] as? String == "C")
            #expect(second["error"] as? String == "saga_journal_capacity_exceeded")
            #expect(await fixture.channel.writeCount() == 2)
        }
    }

    @Test("session clear invalidates late journal completion")
    func journalGenerationRejectsLateCompletion() async throws {
        let journal = SagaJournal()
        let plan = SagaPlan(steps: [], idempotencyKey: "old-session")
        let begin = await journal.begin(plan)
        let claim: SagaJournal.Claim
        switch begin {
        case .started(let startedClaim): claim = startedClaim
        default:
            Issue.record("expected a new journal claim")
            return
        }
        await journal.clear()
        await journal.complete(
            claim,
            outcome: SagaJournal.StoredOutcome(
                body: HonestContract.encodeStateA(),
                isError: false
            )
        )

        #expect(await journal.record(for: "old-session") == nil)
    }

    @Test("an in-progress idempotency key remains bound to its original plan")
    func inProgressJournalClaimRejectsDifferentPlan() async throws {
        let journal = SagaJournal()
        let original = SagaPlan(steps: [], idempotencyKey: "plan-bound-running")
        let different = SagaPlan(
            steps: [SagaStep(
                operationID: .tracksRename,
                targetRef: nil,
                params: ["name": .string("Different")],
                expectedInverse: SagaExpectedInverse(
                    operationID: .tracksRename,
                    valueParameter: "name"
                )
            )],
            idempotencyKey: original.idempotencyKey
        )

        guard case .started = await journal.begin(original) else {
            Issue.record("expected a new journal claim")
            return
        }

        #expect(await journal.begin(different) == .conflict)
        #expect(await journal.disposition(for: different) == .conflict)
    }

    @Test("task cancellation prevents the next surface step dispatch")
    func cancelledSurfaceExecutorDoesNotDispatch() async {
        let base = SagaSurfaceCountingExecutor()
        let executor = SagaSurfaceStepExecutor(base: base)
        let step = SagaStep(
            operationID: .tracksRename,
            targetRef: nil,
            params: ["name": .string("Cancelled")],
            expectedInverse: SagaExpectedInverse(
                operationID: .tracksRename,
                valueParameter: "name"
            )
        )
        let task = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            return await executor.run(step)
        }
        task.cancel()

        let result = await task.value
        #expect(result.state == .stateC)
        #expect(!result.writeBoundaryCrossed)
        #expect(await base.runCount() == 0)
    }

    @Test("saga mutation gate is never stale-reclaimed before explicit release")
    func sagaGateClaimIsReleaseOnly() throws {
        let gate = LogicMutationGate(staleHolderTTL: 360, timedOutReclaimGrace: 15)
        let start = Date(timeIntervalSince1970: 1_000)
        let claim = try #require(gate.tryAcquire(
            operation: OperationID.systemSagaExecute.rawValue,
            now: start,
            reclaimPolicy: .releaseOnly
        ))

        gate.markTimedOut(claim, now: start.addingTimeInterval(300))
        #expect(gate.tryAcquire(
            operation: OperationID.tracksMute.rawValue,
            now: start.addingTimeInterval(361)
        ) == nil)

        gate.release(claim)
        #expect(gate.tryAcquire(
            operation: OperationID.tracksMute.rawValue,
            now: start.addingTimeInterval(362)
        ) != nil)
    }

    // MARK: - #412 bounded saga lifecycle deadline
    //
    // Single lifecycle budget, no reserved compensation slice: a full-budget
    // forward leaves ~0 compensation budget, so all applied inverses are
    // honestly abandoned as `uncertain` (→ `rollbackUncertain`); the saga-level
    // mid-compensation deadline-flip test exercises that. No
    // reserved-compensation-budget guarantee is claimed.

    @Test("#412: a force-timed-out releaseOnly saga claim reclaims only after the 15s grace")
    func sagaGateForceTimeoutIsReclaimableAfterGrace() throws {
        let gate = LogicMutationGate(staleHolderTTL: 360, timedOutReclaimGrace: 15)
        let start = Date(timeIntervalSince1970: 5_000)
        let claim = try #require(gate.tryAcquire(
            operation: OperationID.systemSagaExecute.rawValue,
            now: start,
            reclaimPolicy: .releaseOnly
        ))
        let mark = start.addingTimeInterval(2)
        gate.markTimedOut(claim, force: true, now: mark)
        // No early free: 14.9s after the force-mark still returns nil.
        #expect(gate.tryAcquire(
            operation: OperationID.tracksMute.rawValue,
            now: mark.addingTimeInterval(14.9)
        ) == nil)
        // Reclaimable at the 15s grace.
        let reclaimed = try #require(gate.tryAcquire(
            operation: OperationID.tracksMute.rawValue,
            now: mark.addingTimeInterval(15)
        ))
        #expect(reclaimed.operation == OperationID.tracksMute.rawValue)
    }

    @Test("#412: an un-force-marked releaseOnly claim never reclaims, even past the stale TTL")
    func sagaGateDefaultTimeoutNeverReclaimsReleaseOnly() throws {
        let gate = LogicMutationGate(staleHolderTTL: 360, timedOutReclaimGrace: 15)
        let start = Date(timeIntervalSince1970: 6_000)
        let claim = try #require(gate.tryAcquire(
            operation: OperationID.systemSagaExecute.rawValue,
            now: start,
            reclaimPolicy: .releaseOnly
        ))
        // Default force:false is a no-op on a `.releaseOnly` claim (no timedOutAt),
        // so it never reclaims even long past the stale TTL.
        gate.markTimedOut(claim, now: start.addingTimeInterval(10))
        #expect(gate.tryAcquire(
            operation: OperationID.tracksMute.rawValue,
            now: start.addingTimeInterval(1_000)
        ) == nil)
    }

    @Test("#412: the outer transport deadline is provably later than the inner")
    func sagaOuterDeadlineExceedsInnerPlusReserve() {
        let inner = ContinuousClock.now.advanced(by: .seconds(300))
        let outer = LogicProServer.sagaOuterAbsoluteDeadline(lifecycleDeadline: inner)
        let minimum = inner.advanced(
            by: .seconds(LogicProServer.sagaTerminalizationReserveSeconds)
        )
        #expect(outer >= minimum)
        #expect(outer == inner.advanced(by: .seconds(
            LogicProServer.sagaTerminalizationReserveSeconds
                + LogicProServer.sagaOuterLivenessSlackSeconds
        )))
    }

    @Test("An expired saga reports timeout even when preflight finishes before the timer")
    func expiredSagaReportsDeadline() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture()
            let result = await dispatch(command: "saga_execute",
                params: twoStepPlan(fixture, key: "expired-before-step"), fixture: fixture,
                mutationGate: LogicMutationGate(), sagaLifecycleDeadline: .now)
            let body = try resultObject(result)
            #expect(body["error"] as? String == "operation_timeout")
            #expect(await fixture.channel.writeCount() == 0)
        }
    }

    @Test("#412: a wedged saga is abandoned with a fail-closed body, terminal journal, and grace-reclaimable gate")
    func sagaWedgeTimeoutAbandonsFailClosedWithGraceReclaimableGate() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture()
            let probe = BlockingSagaRefreshProbe()
            let gate = LogicMutationGate(staleHolderTTL: 360, timedOutReclaimGrace: 15)
            let key = "wedge-abandon-key"
            let params = plan(idempotencyKey: key, steps: [
                step(
                    operationID: .mixerSetVolume,
                    target: fixture.targets[0],
                    valueParameter: "level_db",
                    value: .string("-10.0")
                ),
            ])

            // The work child gets a deterministic head-start to reach — and wedge
            // in — the never-signaled refresh (a NON-cancellable await, past the
            // step executor's `Task.isCancelled` guard) before the lifecycle
            // timeout fires. The mock work is microseconds; the deadline is 0.5s,
            // so the block always happens first, then the timeout wins the race
            // while the run stays blocked. This is not a synchronization sleep —
            // the block-first ordering is what makes it deterministic.
            let result = await dispatch(
                command: "saga_execute",
                params: params,
                fixture: fixture,
                mutationGate: gate,
                sagaRefreshAfterWrite: { await probe.blockFirstRefresh() },
                sagaLifecycleDeadline: ContinuousClock.now.advanced(by: .milliseconds(500))
            )
            let mark = Date()

            // The work child reached the wedge (after its write) and is STILL
            // blocked — the probe is never released until the drain below.
            try await waitForEntry(of: Task { result }) { await probe.waitUntilEntered() }
            #expect(await fixture.channel.writeCount() == 1)   // a dispatch DID start

            // (1) typed State C operation_timeout + fail-closed field set.
            let object = try resultObject(result)
            #expect(result.isError!)
            #expect(object["state"] as? String == "C")
            #expect(object["error"] as? String == "operation_timeout")
            #expect((object["write_attempted"] as? Bool)!)
            #expect((object["write_boundary_crossed"] as? Bool)!)
            #expect(!(try #require(object["safe_to_retry"] as? Bool)))
            #expect(!(try #require(object["verified"] as? Bool)))
            #expect(object["mutation_gate"] as? String == "reclaimable_after_grace")

            // (2) journal reached a TERMINAL record, not stuck inProgress.
            guard case .completed(let stored) = try #require(
                await fixture.journal.record(for: key)
            ) else {
                Issue.record("expected a terminal completed journal record")
                return
            }

            // (4) response bytes == winning journal terminal bytes.
            guard case .text(let responseText, _, _) = result.content.first else {
                Issue.record("expected a text result")
                return
            }
            #expect(responseText == stored.body)

            // (5) gate: no early free now; reclaimable only after the 15s grace.
            #expect(gate.tryAcquire(
                operation: OperationID.tracksMute.rawValue,
                now: mark
            ) == nil)
            let reclaimed = try #require(gate.tryAcquire(
                operation: OperationID.tracksMute.rawValue,
                now: mark.addingTimeInterval(16)
            ))
            #expect(reclaimed.operation == OperationID.tracksMute.rawValue)

            // Drain the leaked work child (finalize is already a no-op).
            await probe.unblock()
        }
    }

    @Test("#412: the timeout envelope is fail-closed and never State A")
    func sagaTimeoutEnvelopeIsFailClosed() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture()
            let probe = BlockingSagaRefreshProbe()
            let key = "fail-closed-envelope"
            let params = plan(idempotencyKey: key, steps: [
                step(
                    operationID: .mixerSetVolume,
                    target: fixture.targets[0],
                    valueParameter: "level_db",
                    value: .string("-10.0")
                ),
            ])
            let result = await dispatch(
                command: "saga_execute",
                params: params,
                fixture: fixture,
                sagaRefreshAfterWrite: { await probe.blockFirstRefresh() },
                sagaLifecycleDeadline: ContinuousClock.now.advanced(by: .milliseconds(500))
            )
            try await waitForEntry(of: Task { result }) { await probe.waitUntilEntered() }

            let object = try resultObject(result)
            #expect(object["state"] as? String == "C")   // never State A on timeout
            #expect((object["write_attempted"] as? Bool)!)
            #expect((object["write_boundary_crossed"] as? Bool)!)
            #expect(!(try #require(object["safe_to_retry"] as? Bool)))
            #expect(!(try #require(object["verified"] as? Bool)))
            let outcomeRetained = try #require(object["outcome_retained"] as? Bool)
            #expect(outcomeRetained)
            #expect(object["gate_reclaim_after_sec"] != nil)

            // Drain the leaked work child (finalize is already a no-op).
            await probe.unblock()
        }
    }

    @Test("#412: a healthy saga releases the gate immediately, no 15s pin")
    func sagaHealthyCompletionReleasesGateImmediately() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture()
            let gate = LogicMutationGate(staleHolderTTL: 360, timedOutReclaimGrace: 15)
            let key = "healthy-no-pin"
            let params = plan(idempotencyKey: key, steps: [
                step(
                    operationID: .mixerSetVolume,
                    target: fixture.targets[0],
                    valueParameter: "level_db",
                    value: .string("-10.0")
                ),
            ])
            // Default lifecycle deadline (registry 300s budget): the timeout never
            // fires during the test, the work child wins, and the defer releases.
            let result = await dispatch(
                command: "saga_execute",
                params: params,
                fixture: fixture,
                mutationGate: gate
            )
            let object = try resultObject(result)
            #expect(object["state"] as? String == "A")   // completed saga, inner body

            guard case .completed(let stored) = try #require(
                await fixture.journal.record(for: key)
            ) else {
                Issue.record("expected a terminal completed journal record")
                return
            }
            // The inner (work child) body finalized — not the outer legacy body.
            #expect(!stored.body.contains("held_until_saga_unwinds"))

            // Immediately acquirable: no force-mark, no 15s pin.
            let acquired = try #require(gate.tryAcquire(
                operation: OperationID.tracksMute.rawValue,
                now: Date()
            ))
            #expect(acquired.operation == OperationID.tracksMute.rawValue)
        }
    }

    @Test("#412: a timeout winning the race after a successful journal finalize does NOT pin the gate")
    func timeoutWinningRaceAfterSuccessfulFinalizeDoesNotPinGate() async throws {
        // Reproduces the race window: the work child finalizes SUCCESS (wins the
        // JOURNAL finalize), then the lifecycle timeout fires and wins the RESUME
        // race — but `completeOnTimeout` finds the entry already terminal, so it
        // reports `didFinalize == false`. The dispatcher gates its abandon side
        // effects on that bit (`guard didTerminalizeTimeout`), so a
        // successfully-completed saga is NEVER force-marked / gate-pinned. Driven
        // against a real journal + gate; the exact dispatcher gating decision is
        // applied inline (a production seam to control the async race window would
        // be out of scope).
        let journal = SagaJournal()
        let sagaPlan = SagaPlan(
            steps: [SagaStep(
                operationID: .tracksRename,
                targetRef: nil,
                params: ["name": .string("X")],
                expectedInverse: SagaExpectedInverse(
                    operationID: .tracksRename,
                    valueParameter: "name"
                )
            )],
            idempotencyKey: "success-then-timeout-race"
        )
        guard case .started(let claim) = await journal.begin(sagaPlan) else {
            Issue.record("expected a new journal claim")
            return
        }
        let gate = LogicMutationGate(staleHolderTTL: 360, timedOutReclaimGrace: 15)
        let start = Date(timeIntervalSince1970: 9_000)
        let sagaClaim = try #require(gate.tryAcquire(
            operation: OperationID.systemSagaExecute.rawValue,
            now: start,
            reclaimPolicy: .releaseOnly
        ))

        // Work child finalizes SUCCESS first — it DID finalize.
        let successBody = SagaJournal.StoredOutcome(
            body: "{\"state\":\"A\",\"success\":true}",
            isError: false
        )
        let workChild = await journal.finalizeReturningWinner(claim, proposed: successBody)
        #expect(workChild.didFinalize)

        // Timeout fires later and wins the resume race, but terminalized nothing.
        let timeoutBody = SagaWire.sagaWedgeTimeout(
            idempotencyKey: sagaPlan.idempotencyKey,
            seconds: 300,
            gateReclaimAfterSec: LogicProServer.mutationGateReclaimGraceSeconds
        )
        let timeout = await journal.completeOnTimeout(claim, outcome: timeoutBody)
        #expect(!timeout.didFinalize)

        // (a) The winning body is the SUCCESS body — never operation_timeout.
        #expect(timeout.body.body == successBody.body)
        #expect(!(timeout.body.isError))

        // The dispatcher's gating decision, applied verbatim.
        let sagaAbandonedByTimeout = SagaAbandonFlag()
        if timeout.didFinalize {
            sagaAbandonedByTimeout.set(true)
            gate.markTimedOut(sagaClaim, force: true, now: start)
        }
        if !sagaAbandonedByTimeout.value { gate.release(sagaClaim) }

        // (b) No abandon, no force-mark → the gate is reclaimable IMMEDIATELY,
        //     with no 15s grace.
        #expect(!sagaAbandonedByTimeout.value)
        let reacquired = try #require(gate.tryAcquire(
            operation: OperationID.tracksMute.rawValue,
            now: start
        ))
        #expect(reacquired.operation == OperationID.tracksMute.rawValue)

        // (c) the journal terminal record is the SUCCESS body, equal to the
        //     winning (client) body.
        guard case .completed(let stored) = try #require(
            await journal.record(for: sagaPlan.idempotencyKey)
        ) else {
            Issue.record("expected a completed terminal record")
            return
        }
        #expect(stored.body == successBody.body)
        #expect(stored.body == timeout.body.body)
    }

    @Test("saga deadline responses preserve session journal disclosure")
    func sagaTimeoutsDiscloseJournalScope() throws {
        for command in ["saga_preflight", "saga_execute", "saga_status", "saga_cancel"] {
            let result = LogicProServer.deadlineTimeoutResult(
                tool: ToolID.logicSystem.rawValue,
                command: command,
                seconds: 1,
                mutationMayStillBeRunning: command == "saga_execute",
                mutationGateReclaimableAfterGrace: command != "saga_execute"
            )
            let object = try resultObject(result)

            #expect(object["journal_scope"] as? String == "session")
            #expect(!(try #require(object["journal_survives_process_restart"] as? Bool)))
        }
    }

    @Test("saga cancel transitions an in-progress journal entry and status reads it back")
    func sagaCancelTransitionsInFlightJournalEntryToCancelled() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture()
            let params = twoStepPlan(fixture, key: "running-key")
            let runningPlan = try SagaWire.plan(from: params)
            let begin = await fixture.journal.begin(runningPlan)
            guard case .started(let claim) = begin else {
                Issue.record("expected a new in-progress journal claim")
                return
            }

            let execute = try resultObject(await dispatch(
                command: "saga_execute",
                params: params,
                fixture: fixture
            ))
            let cancel = try resultObject(await dispatch(
                command: "saga_cancel",
                params: ["idempotency_key": .string("running-key")],
                fixture: fixture
            ))
            let status = try resultObject(await dispatch(
                command: "saga_status",
                params: ["idempotency_key": .string("running-key")],
                fixture: fixture
            ))
            let duplicateCancel = try resultObject(await dispatch(
                command: "saga_cancel",
                params: ["idempotency_key": .string("running-key")],
                fixture: fixture
            ))
            let record = try #require(status["record"] as? [String: Any])

            #expect(execute["state"] as? String == "C")
            #expect(execute["error"] as? String == "saga_in_progress")
            #expect(cancel["state"] as? String == "B")
            #expect(!((cancel["verified"] as? Bool)!))
            #expect(cancel["status"] as? String == "cancellation_requested")
            #expect(record["status"] as? String == "cancellation_requested")
            #expect(duplicateCancel["state"] as? String == "B")
            #expect(duplicateCancel["status"] as? String == "cancellation_requested")
            #expect(!(await fixture.journal.complete(
                claim,
                outcome: SagaJournal.StoredOutcome(body: "late", isError: false)
            )))
            #expect(await fixture.channel.writeCount() == 0)
        }
    }

    @Test("cancellation racing mutation-gate refusal reaches a verified terminal record")
    func sagaCancellationAtMutationGateRefusalDoesNotRemainPending() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture()
            let barrier = SagaPhaseBarrier()
            let gate = LogicMutationGate()
            let heldClaim = try #require(gate.tryAcquire(operation: "test.blocking_mutation"))
            let params = plan(idempotencyKey: "cancel-gate-refusal", steps: [
                step(
                    operationID: .tracksRename,
                    target: fixture.targets[0],
                    valueParameter: "name",
                    value: .string("Never Written")
                ),
            ])
            let execution = Task {
                await dispatch(
                    command: "saga_execute",
                    params: params,
                    fixture: fixture,
                    mutationGate: gate,
                    sagaAfterJournalBegin: { await barrier.enterAndWait() }
                )
            }

            try await waitForEntry(of: execution) { await barrier.waitUntilEntered() }
            let pending = try resultObject(await dispatch(
                command: "saga_cancel",
                params: ["idempotency_key": .string("cancel-gate-refusal")],
                fixture: fixture
            ))
            await barrier.release()
            let execute = try resultObject(await execution.value)
            gate.release(heldClaim)
            let status = try resultObject(await dispatch(
                command: "saga_status",
                params: ["idempotency_key": .string("cancel-gate-refusal")],
                fixture: fixture
            ))
            let terminalCancel = try resultObject(await dispatch(
                command: "saga_cancel",
                params: ["idempotency_key": .string("cancel-gate-refusal")],
                fixture: fixture
            ))
            let record = try #require(status["record"] as? [String: Any])

            #expect(pending["state"] as? String == "B")
            #expect(execute["state"] as? String == "C")
            #expect(record["status"] as? String == "cancelled")
            #expect((record["verified"] as? Bool)!)
            #expect(terminalCancel["state"] as? String == "A")
            #expect((terminalCancel["verified"] as? Bool)!)
            #expect(await fixture.channel.writeCount() == 0)
        }
    }

    @Test("cancellation racing rejected preflight reaches a verified terminal record")
    func sagaCancellationAtRejectedPreflightDoesNotRemainPending() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture(populateState: false)
            let barrier = SagaPhaseBarrier()
            let params = plan(idempotencyKey: "cancel-preflight-refusal", steps: [
                step(
                    operationID: .tracksRename,
                    target: fixture.targets[0],
                    valueParameter: "name",
                    value: .string("Never Written")
                ),
            ])
            let execution = Task {
                await dispatch(
                    command: "saga_execute",
                    params: params,
                    fixture: fixture,
                    sagaAfterJournalBegin: { await barrier.enterAndWait() }
                )
            }

            try await waitForEntry(of: execution) { await barrier.waitUntilEntered() }
            let pending = try resultObject(await dispatch(
                command: "saga_cancel",
                params: ["idempotency_key": .string("cancel-preflight-refusal")],
                fixture: fixture
            ))
            await barrier.release()
            let execute = try resultObject(await execution.value)
            let status = try resultObject(await dispatch(
                command: "saga_status",
                params: ["idempotency_key": .string("cancel-preflight-refusal")],
                fixture: fixture
            ))
            let terminalCancel = try resultObject(await dispatch(
                command: "saga_cancel",
                params: ["idempotency_key": .string("cancel-preflight-refusal")],
                fixture: fixture
            ))
            let record = try #require(status["record"] as? [String: Any])

            #expect(pending["state"] as? String == "B")
            #expect(execute["state"] as? String == "C")
            #expect(record["status"] as? String == "cancelled")
            #expect((record["verified"] as? Bool)!)
            #expect(terminalCancel["state"] as? String == "A")
            #expect((terminalCancel["verified"] as? Bool)!)
            #expect(await fixture.channel.writeCount() == 0)
        }
    }

    @Test("cancellation stays pending until failed compensation is persisted")
    func sagaCancellationPersistsFailedCompensationBeforeTerminalStatus() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture(failureCalls: [2])
            let probe = BlockingSagaRefreshProbe()
            let params = plan(idempotencyKey: "cancel-compensation-failure", steps: [
                step(
                    operationID: .tracksRename,
                    target: fixture.targets[0],
                    valueParameter: "name",
                    value: .string("Changed")
                ),
            ])
            let execution = Task {
                await dispatch(
                    command: "saga_execute",
                    params: params,
                    fixture: fixture,
                    sagaRefreshAfterWrite: { await probe.blockFirstRefresh() }
                )
            }

            try await waitForEntry(of: execution) { await probe.waitUntilEntered() }
            let cancelResponse = await dispatch(
                command: "saga_cancel",
                params: ["idempotency_key": .string("cancel-compensation-failure")],
                fixture: fixture
            )
            let pendingStatusResponse = await dispatch(
                command: "saga_status",
                params: ["idempotency_key": .string("cancel-compensation-failure")],
                fixture: fixture
            )
            await probe.unblock()
            let executeResponse = await execution.value
            let terminalStatusResponse = await dispatch(
                command: "saga_status",
                params: ["idempotency_key": .string("cancel-compensation-failure")],
                fixture: fixture
            )
            let duplicateCancelResponse = await dispatch(
                command: "saga_cancel",
                params: ["idempotency_key": .string("cancel-compensation-failure")],
                fixture: fixture
            )

            let cancel = try resultObject(cancelResponse)
            let pendingStatus = try resultObject(pendingStatusResponse)
            let execute = try resultObject(executeResponse)
            let terminalStatus = try resultObject(terminalStatusResponse)
            let duplicateCancel = try resultObject(duplicateCancelResponse)
            let pendingRecord = try #require(pendingStatus["record"] as? [String: Any])
            let terminalRecord = try #require(terminalStatus["record"] as? [String: Any])
            let storedOutcome = try #require(terminalRecord["outcome"] as? [String: Any])

            #expect(cancel["state"] as? String == "B")
            #expect(!((cancel["verified"] as? Bool)!))
            #expect(cancel["status"] as? String == "cancellation_requested")
            #expect(pendingRecord["status"] as? String == "cancellation_requested")
            #expect(execute["state"] as? String == "B")
            #expect(execute["saga_state"] as? String == "compensationFailed")
            #expect(terminalRecord["status"] as? String == "cancelled")
            #expect(!((terminalRecord["verified"] as? Bool)!))
            #expect(storedOutcome["saga_state"] as? String == "compensationFailed")
            #expect(duplicateCancel["state"] as? String == "B")
            #expect(duplicateCancel["status"] as? String == "cancelled")
            #expect(await fixture.channel.recordedOperations() == ["track.rename", "track.rename"])
            #expect((await fixture.cache.getTracks()).first?.name == "Changed")
        }
    }

    @Test("terminal cancellation is State A only after verified compensation")
    func sagaCancellationBecomesVerifiedAfterSuccessfulCompensation() async throws {
        try await withSagaFeatures {
            let fixture = await makeFixture()
            let probe = BlockingSagaRefreshProbe()
            let params = plan(idempotencyKey: "cancel-compensation-success", steps: [
                step(
                    operationID: .tracksRename,
                    target: fixture.targets[0],
                    valueParameter: "name",
                    value: .string("Changed")
                ),
            ])
            let execution = Task {
                await dispatch(
                    command: "saga_execute",
                    params: params,
                    fixture: fixture,
                    sagaRefreshAfterWrite: { await probe.blockFirstRefresh() }
                )
            }

            try await waitForEntry(of: execution) { await probe.waitUntilEntered() }
            let pendingCancel = await dispatch(
                command: "saga_cancel",
                params: ["idempotency_key": .string("cancel-compensation-success")],
                fixture: fixture
            )
            await probe.unblock()
            _ = await execution.value
            let status = try resultObject(await dispatch(
                command: "saga_status",
                params: ["idempotency_key": .string("cancel-compensation-success")],
                fixture: fixture
            ))
            let terminalCancel = try resultObject(await dispatch(
                command: "saga_cancel",
                params: ["idempotency_key": .string("cancel-compensation-success")],
                fixture: fixture
            ))
            let pending = try resultObject(pendingCancel)
            let record = try #require(status["record"] as? [String: Any])
            let outcome = try #require(record["outcome"] as? [String: Any])

            #expect(pending["state"] as? String == "B")
            #expect(!((pending["verified"] as? Bool)!))
            #expect(record["status"] as? String == "cancelled")
            #expect((record["verified"] as? Bool)!)
            #expect(outcome["saga_state"] as? String == "fullyCompensated")
            #expect(terminalCancel["state"] as? String == "A")
            #expect((terminalCancel["verified"] as? Bool)!)
            #expect(await fixture.channel.recordedOperations() == ["track.rename", "track.rename"])
            #expect((await fixture.cache.getTracks()).first?.name == "Bass")
        }
    }

    @Test("execute trace crosses the surface boundary before first step dispatch")
    func executeTraceBoundaryPrecedesStepDispatch() async throws {
        try await withTraceEnabled {
            try await withSagaFeatures {
                let fixture = await makeFixture()
                await fixture.channel.enableForeignTrace()
                let result = await OperationTraceContext.$current.withValue(OperationTraceContext()) {
                    await dispatch(
                        command: "saga_execute",
                        params: plan(idempotencyKey: "trace-execute", steps: [
                            step(
                                operationID: .tracksRename,
                                target: fixture.targets[0],
                                valueParameter: "name",
                                value: .string("Trace Bass")
                            ),
                        ]),
                        fixture: fixture
                    )
                }
                let object = try resultObject(result)
                let traceID = try #require(object["trace_id"] as? String)
                let trace = try #require(await OperationTraceStore.shared.trace(TraceID(rawValue: traceID)))

                #expect(object["state"] as? String == "A")
                #expect(trace.events.contains { $0.phase == .writeBoundaryCrossed })
                #expect(await fixture.channel.sawSystemBoundaryAtFirstDispatch())
            }
        }
    }

    @Test("execute trace stays before the boundary when downstream validation refuses dispatch")
    func executeTraceDoesNotCrossForBlockingDialog() async throws {
        try await withTraceEnabled {
            try await withSagaFeatures {
                let fixture = await makeFixture()
                let context = OperationTraceContext()
                let result = await OperationTraceContext.$current.withValue(context) {
                    await dispatch(
                        command: "saga_execute",
                        params: plan(idempotencyKey: "trace-no-dispatch", steps: [
                            step(
                                operationID: .tracksRename,
                                target: fixture.targets[0],
                                valueParameter: "name",
                                value: .string("Blocked")
                            ),
                        ]),
                        fixture: fixture,
                        dialogPresent: { true }
                    )
                }
                // A different invocation may finish while this refused call is awaiting validation.
                let foreign = await OperationTraceStore.shared.start(operationID: OperationID.systemSagaExecute.rawValue)
                await OperationTraceStore.shared.record(foreign, phase: .writeBoundaryCrossed)
                await OperationTraceStore.shared.complete(foreign)
                let traceID = try #require(context.traceID)
                let trace = try #require(await OperationTraceStore.shared.trace(traceID))

                #expect(result.isError!)
                #expect(!trace.events.contains { $0.phase == .writeBoundaryCrossed })
                #expect(await fixture.channel.writeCount() == 0)
            }
        }
    }

    @Test("MCP protocol routes typed saga failures and pending cancellation")
    func protocolSurfaceReturnsTypedSagaOutcomes() async throws {
        let journal = SagaJournal()
        let mutationGate = LogicMutationGate()
        let server = LogicProServer(pollerRuntime: .fastTest, sagaJournal: journal, mutationGate: mutationGate)
        let transport = MCPProtocolProbeTransport()
        try await server.startProtocolProbe(transport: transport)
        defer { Task { await server.stopProtocolProbe() } }

        await transport.queueJSON(probeInitializeFrame(id: 1))
        _ = try await waitForProbeResponse(transport, id: 1)

        let runningPlan = SagaPlan(steps: [], idempotencyKey: "protocol-running")
        guard case .started = await journal.begin(runningPlan) else {
            Issue.record("expected in-progress protocol journal record")
            return
        }
        let gateClaim = try #require(
            mutationGate.tryAcquire(operation: OperationID.systemSagaExecute.rawValue)
        )
        defer { mutationGate.release(gateClaim) }

        let cases: [(id: Int, command: String, params: String, error: String)] = [
            (
                2,
                "saga_preflight",
                #"{"steps":[],"idempotency_key":"protocol-invalid","unexpected":true}"#,
                "invalid_params"
            ),
            (3, "saga_status", #"{"idempotency_key":"protocol-missing"}"#, "element_not_found"),
            (
                4,
                "saga_execute",
                #"{"steps":[],"idempotency_key":"protocol-running"}"#,
                "saga_in_progress"
            ),
        ]

        for item in cases {
            await transport.queueJSON(probeToolCallFrame(
                id: item.id,
                name: SystemDispatcher.tool.name,
                command: item.command,
                params: item.params
            ))
            let response = try await waitForProbeResponse(transport, id: item.id)
            let result = try #require(response["result"] as? [String: Any])
            let content = try #require(result["content"] as? [[String: Any]])
            let first = try #require(content.first)
            let text = try #require(first["text"] as? String)
            let body = try #require(
                JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            )

            #expect((result["isError"] as? Bool)!)
            #expect(body["state"] as? String == "C")
            #expect(body["error"] as? String == item.error)
            #expect(body["journal_scope"] as? String == "session")
        }

        await transport.queueJSON(probeToolCallFrame(
            id: 5,
            name: SystemDispatcher.tool.name,
            command: "saga_cancel",
            params: #"{"idempotency_key":"protocol-running"}"#
        ))
        let cancelResponse = try await waitForProbeResponse(transport, id: 5)
        let cancelResult = try #require(cancelResponse["result"] as? [String: Any])
        let cancelContent = try #require(cancelResult["content"] as? [[String: Any]])
        let cancelText = try #require(cancelContent.first?["text"] as? String)
        let cancelBody = try #require(
            JSONSerialization.jsonObject(with: Data(cancelText.utf8)) as? [String: Any]
        )
        #expect(!((cancelResult["isError"] as? Bool)!))
        #expect(cancelBody["state"] as? String == "B")
        #expect(!((cancelBody["verified"] as? Bool)!))
        #expect(cancelBody["status"] as? String == "cancellation_requested")

        await transport.queueJSON(probeToolCallFrame(
            id: 6,
            name: SystemDispatcher.tool.name,
            command: "saga_status",
            params: #"{"idempotency_key":"protocol-running"}"#
        ))
        let statusResponse = try await waitForProbeResponse(transport, id: 6)
        let statusResult = try #require(statusResponse["result"] as? [String: Any])
        let statusContent = try #require(statusResult["content"] as? [[String: Any]])
        let statusText = try #require(statusContent.first?["text"] as? String)
        let statusBody = try #require(
            JSONSerialization.jsonObject(with: Data(statusText.utf8)) as? [String: Any]
        )
        let statusRecord = try #require(statusBody["record"] as? [String: Any])
        #expect(!((statusResult["isError"] as? Bool)!))
        #expect(statusRecord["status"] as? String == "cancellation_requested")
        #expect(statusBody["journal_scope"] as? String == "session")
        await server.stopProtocolProbe()
        #expect(await journal.record(for: "protocol-running") == nil)
    }
}
