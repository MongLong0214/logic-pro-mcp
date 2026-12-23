import Foundation
import MCP
import Testing
@testable import LogicProMCP

private let operationTraceFlagKey = "LOGIC_MCP_ADR005_OPERATION_TRACE"

private func replaceOperationTraceFlag(with value: String?) -> String? {
    let previous: String?
    if let current = getenv(operationTraceFlagKey) {
        previous = String(cString: current)
    } else {
        previous = nil
    }
    if let value {
        setenv(operationTraceFlagKey, value, 1)
    } else {
        unsetenv(operationTraceFlagKey)
    }
    return previous
}

private actor OperationTraceTransportChannel: Channel {
    nonisolated let id: ChannelID = .accessibility
    private var states: [String]
    private(set) var executedOperations: [String] = []

    init(states: [String]) {
        self.states = states
    }

    func start() async throws {}
    func stop() async {}

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        executedOperations.append(operation)
        guard operation == "transport.get_state" else {
            return .success("Mock: \(operation)")
        }
        guard !states.isEmpty else { return .error("state unavailable") }
        return .success(states.count > 1 ? states.removeFirst() : states[0])
    }

    func healthCheck() async -> ChannelHealth {
        .healthy(detail: "operation trace transport test")
    }
}

@Suite(.serialized)
struct OperationTraceTests {
    @Test func OperationTraceTransportFlagOff() async {
        // ADR-005 #288 R2: tracing is DEFAULT ON, so proving the OFF path needs
        // the explicit "0" kill-switch — an unset variable now means ON.
        let previous = replaceOperationTraceFlag(with: "0")
        defer { _ = replaceOperationTraceFlag(with: previous) }

        let router = ChannelRouter()
        await router.register(MockChannel(id: .accessibility))

        let result = await TransportDispatcher.handle(
            command: "play",
            params: [:],
            router: router,
            cache: StateCache(),
            sleep: { _ in }
        )

        let expected = #"{"automatic_read_attempts_exhausted":true,"hint":"transport.play was sent and its resulting state could not be read in 12 automatic attempts; the effect remains unknown and this MCP request terminated.","human_dependent_transitions":0,"human_intervention_requests":0,"human_intervention_required":false,"operation":"transport.play","poll_attempts":12,"reason":"readback_unavailable","safe_to_retry":false,"state":"B","success":true,"terminal":true,"terminal_scope":"mcp_request_only","verified":false,"verify_source":"transport_state","write_attempted":true,"write_result":"Mock: transport.play"}"#
        #expect(sharedToolText(result) == expected)
        let resultIsError = result.isError ?? false
        #expect(resultIsError)
        #expect(!expected.contains("trace_id"))
    }

    @Test func OperationTraceStoreFIFO() async {
        let store = OperationTraceStore(maximumTraceCount: 128, maximumBytes: 8 * 1024 * 1024)
        var ids: [TraceID] = []
        for _ in 0..<129 {
            let id = await store.start(operationID: OperationID.transportPlay.rawValue)
            ids.append(id)
            await store.complete(id)
        }

        let recent = await store.recent(limit: 200)
        #expect(recent.count == 128)
        #expect(recent.first?.traceID == ids.last)
        #expect(recent.last?.traceID == ids[1])
        #expect(await store.trace(ids[0]) == nil)
        #expect(ids.allSatisfy {
            $0.rawValue.hasPrefix("lpmcp_")
                && UUID(uuidString: String($0.rawValue.dropFirst("lpmcp_".count))) != nil
        })
    }

    @Test func OperationTraceStorePrivacy() async throws {
        let store = OperationTraceStore(maximumTraceCount: 2, maximumBytes: 8 * 1024)
        let id = await store.start(operationID: OperationID.transportPlay.rawValue)
        await store.record(id, phase: .requestReceived, attributes: [
            "operation_id": OperationID.transportPlay.rawValue,
            "command": "play",
            "target_ref": "opaque-sentinel",
            "project_path_hash": "hash-sentinel",
            "readback_state": "A",
            "error_code": "none",
            "unknown_key": "sentinel",
            "project_path": "sentinel",
            "prompt": "sentinel",
            "token": "sentinel",
            "environment": "sentinel",
        ])

        let trace = try #require(await store.trace(id))
        let event = try #require(trace.events.first)
        #expect(Set(event.attributes.keys) == [
            "operation_id", "command", "target_ref", "project_path_hash",
            "readback_state", "error_code",
        ])
        #expect(event.privacyClasses["project_path_hash"] == .hashed)
        #expect(event.attributes["unknown_key"] == nil)
        #expect(event.attributes["project_path"] == nil)
        #expect(event.attributes["prompt"] == nil)
        #expect(event.attributes["token"] == nil)
        #expect(event.attributes["environment"] == nil)
    }

    @Test func OperationTraceStoreByteBudget() async {
        let store = OperationTraceStore(maximumTraceCount: 128, maximumBytes: 512)
        let first = await store.start(operationID: OperationID.transportPlay.rawValue)
        await store.record(first, phase: .requestReceived, attributes: ["command": "play"])
        await store.complete(first)

        let oversized = await store.start(operationID: OperationID.transportRecord.rawValue)
        await store.record(
            oversized,
            phase: .requestReceived,
            attributes: ["command": String(repeating: "x", count: 1_024)]
        )
        await store.complete(oversized)

        #expect(await store.recent(limit: 128).count <= 1)
        #expect(await store.trace(oversized) == nil)
    }

    @Test func OperationTraceTransportEnabled() async throws {
        let previous = replaceOperationTraceFlag(with: "1")
        defer { _ = replaceOperationTraceFlag(with: previous) }
        await OperationTraceStore.shared.clear()

        let channel = OperationTraceTransportChannel(states: [
            #"{"isPlaying":false,"isRecording":false,"position":"1.1.1.1","tempo":120}"#,
            #"{"isPlaying":true,"isRecording":false,"position":"1.1.1.1","tempo":120}"#,
        ])
        let router = ChannelRouter()
        await router.register(channel)

        let result = await TransportDispatcher.handle(
            command: "play",
            params: [:],
            router: router,
            cache: StateCache(),
            sleep: { _ in }
        )

        let resultObject = try #require(sharedJSONObject(sharedToolText(result)))
        let rawID = try #require(resultObject["trace_id"] as? String)
        let trace = try #require(await OperationTraceStore.shared.trace(TraceID(rawValue: rawID)))
        let resultError = result.isError ?? false
        #expect(!resultError)
        #expect(trace.operationID == OperationID.transportPlay.rawValue)
        #expect(trace.events.map(\.phase) == [
            .requestReceived, .inputValidated, .writeBoundaryCrossed, .verificationCompleted,
            .resultEmitted,
        ])
        #expect(trace.events[3].attributes["readback_state"] == "A")
        #expect(trace.completedAt != nil)
        #expect(await channel.executedOperations == [
            "transport.get_state", "transport.play", "transport.get_state",
        ])
    }

    /// ADR-005 phase wiring: under the server's trace-context scope (as
    /// runWithDeadline opens it inside the deadline task), a verified mutation
    /// records the full phase sequence — input validation, the try-acquire
    /// gate pair, route evaluation, and the channel bracket — exactly once
    /// each and all attributes stay within the privacy allowlist.
    @Test func OperationTraceServerScopedFullSequence() async throws {
        let previous = replaceOperationTraceFlag(with: "1")
        defer { _ = replaceOperationTraceFlag(with: previous) }
        await OperationTraceStore.shared.clear()

        let channel = OperationTraceTransportChannel(states: [
            #"{"isPlaying":false,"isRecording":false,"position":"1.1.1.1","tempo":120}"#,
            #"{"isPlaying":true,"isRecording":false,"position":"1.1.1.1","tempo":120}"#,
        ])
        let router = ChannelRouter()
        await router.register(channel)

        let context = OperationTraceContext(mutationGateAcquired: true)
        let result = await OperationTraceContext.$current.withValue(context) {
            await TransportDispatcher.handle(
                command: "play",
                params: [:],
                router: router,
                cache: StateCache(),
                sleep: { _ in }
            )
        }

        let resultObject = try #require(sharedJSONObject(sharedToolText(result)))
        let rawID = try #require(resultObject["trace_id"] as? String)
        let trace = try #require(await OperationTraceStore.shared.trace(TraceID(rawValue: rawID)))
        #expect(context.traceID?.rawValue == rawID)
        // transport.play performs three routed calls — the pre-state probe,
        // the mutation itself, and the verification readback — and every one is
        // visible on the trace. #389: the write boundary sits INSIDE the second
        // (mutating) route, committed by the router at that channel's start —
        // never in the pre-read's channel group and never before any route.
        #expect(trace.events.map(\.phase) == [
            .requestReceived, .inputValidated,
            .mutationGateWaitStarted, .mutationGateAcquired,
            .routeEvaluated, .channelStarted, .channelCompleted,
            .routeEvaluated, .channelStarted, .writeBoundaryCrossed, .channelCompleted,
            .routeEvaluated, .channelStarted, .channelCompleted,
            .verificationCompleted, .resultEmitted,
        ])
        let route = try #require(trace.events.first { $0.phase == .routeEvaluated })
        // route.attributes["chain"] carries ChannelID.accessibility.rawValue,
        // which is "Accessibility" (capital A). #393: the lowercase literal made
        // the prior boolean check dead, hiding the case mismatch.
        let chainHasAccessibility = try #require(route.attributes["chain"]?.contains(ChannelID.accessibility.rawValue))
        #expect(chainHasAccessibility)
        let completed = try #require(trace.events.first { $0.phase == .channelCompleted })
        #expect(completed.attributes["outcome"] == "success")
        #expect(trace.events.allSatisfy { event in
            Set(event.attributes.keys).isSubset(of: Set(
                OperationTraceStore.attributePrivacyClasses.keys
            ))
        })
    }

    /// #389 read-then-write pin. `toggle_metronome` probes live transport state
    /// BEFORE it writes, so it is the class that a sticky, op-lifetime write-boundary
    /// arm gets wrong: the arm would commit on the PRE-READ's channel.started and
    /// report a boundary the op had not yet crossed. The arm is scoped to the write
    /// route alone, so the boundary must land inside the second route group — after
    /// the pre-read's channel bracket closes, never inside it.
    @Test func OperationTraceReadThenWriteBoundarySkipsPreReadChannel() async throws {
        let previous = replaceOperationTraceFlag(with: "1")
        defer { _ = replaceOperationTraceFlag(with: previous) }
        await OperationTraceStore.shared.clear()

        let channel = OperationTraceTransportChannel(states: [
            #"{"isPlaying":false,"isRecording":false,"position":"1.1.1.1","tempo":120}"#,
            #"{"isPlaying":false,"isRecording":false,"position":"1.1.1.1","tempo":120}"#,
        ])
        let router = ChannelRouter()
        await router.register(channel)

        let context = OperationTraceContext(mutationGateAcquired: true)
        _ = await OperationTraceContext.$current.withValue(context) {
            await TransportDispatcher.handle(
                command: "toggle_metronome",
                params: [:],
                router: router,
                cache: StateCache(),
                sleep: { _ in }
            )
        }

        let traceID = try #require(context.traceID)
        let trace = try #require(await OperationTraceStore.shared.trace(traceID))
        let phases = trace.events.map(\.phase)
        let boundary = try #require(phases.firstIndex(of: .writeBoundaryCrossed))
        // The pre-read routes first; the boundary belongs to the route AFTER it.
        let routesBeforeBoundary = phases[..<boundary].filter { $0 == .routeEvaluated }.count
        #expect(
            routesBeforeBoundary == 2,
            "boundary must sit in the WRITE route group, not the pre-read's (routes before it: \(routesBeforeBoundary))"
        )
        // The pre-read's channel bracket must be fully closed before the boundary.
        let firstCompleted = try #require(phases.firstIndex(of: .channelCompleted))
        #expect(boundary > firstCompleted, "boundary must not land inside the pre-read channel group")
        let executed = await channel.executedOperations
        #expect(executed.first == "transport.get_state")
        #expect(executed.contains("transport.toggle_metronome"))
        await OperationTraceStore.shared.clear()
    }

    /// Saga-child correlation: a context carrying a parent trace ID stamps
    /// `parent_trace_id` onto the child's request event.
    @Test func OperationTraceChildCarriesParentTraceID() async throws {
        let previous = replaceOperationTraceFlag(with: "1")
        defer { _ = replaceOperationTraceFlag(with: previous) }
        await OperationTraceStore.shared.clear()

        let parentID = await OperationTraceStore.shared.start(
            operationID: OperationID.systemSagaExecute.rawValue
        )
        let channel = OperationTraceTransportChannel(states: [
            #"{"isPlaying":false,"isRecording":false,"position":"1.1.1.1","tempo":120}"#,
            #"{"isPlaying":true,"isRecording":false,"position":"1.1.1.1","tempo":120}"#,
        ])
        let router = ChannelRouter()
        await router.register(channel)

        let childContext = OperationTraceContext(parentTraceID: parentID)
        let result = await OperationTraceContext.$current.withValue(childContext) {
            await TransportDispatcher.handle(
                command: "play",
                params: [:],
                router: router,
                cache: StateCache(),
                sleep: { _ in }
            )
        }

        let resultObject = try #require(sharedJSONObject(sharedToolText(result)))
        let rawID = try #require(resultObject["trace_id"] as? String)
        let trace = try #require(await OperationTraceStore.shared.trace(TraceID(rawValue: rawID)))
        #expect(rawID != parentID.rawValue)
        let request = try #require(trace.events.first { $0.phase == .requestReceived })
        #expect(request.attributes["parent_trace_id"] == parentID.rawValue)
    }

    /// TaskLocal isolation: two concurrent scoped dispatches register into
    /// their own contexts — no cross-contamination of trace IDs.
    @Test func OperationTraceConcurrentContextsStayIsolated() async throws {
        let previous = replaceOperationTraceFlag(with: "1")
        defer { _ = replaceOperationTraceFlag(with: previous) }
        await OperationTraceStore.shared.clear()

        @Sendable func dispatchOnce() async throws -> (context: OperationTraceContext, traceID: String) {
            let channel = OperationTraceTransportChannel(states: [
                #"{"isPlaying":false,"isRecording":false,"position":"1.1.1.1","tempo":120}"#,
                #"{"isPlaying":true,"isRecording":false,"position":"1.1.1.1","tempo":120}"#,
            ])
            let router = ChannelRouter()
            await router.register(channel)
            let context = OperationTraceContext(mutationGateAcquired: true)
            let result = await OperationTraceContext.$current.withValue(context) {
                await TransportDispatcher.handle(
                    command: "play",
                    params: [:],
                    router: router,
                    cache: StateCache(),
                    sleep: { _ in }
                )
            }
            let object = try #require(sharedJSONObject(sharedToolText(result)))
            let rawID = try #require(object["trace_id"] as? String)
            return (context, rawID)
        }

        async let first = dispatchOnce()
        async let second = dispatchOnce()
        let (a, b) = try await (first, second)
        #expect(a.traceID != b.traceID)
        #expect(a.context.traceID?.rawValue == a.traceID)
        #expect(b.context.traceID?.rawValue == b.traceID)
    }

    @Test func OperationTraceTransportNoWrite() async throws {
        let previous = replaceOperationTraceFlag(with: "1")
        defer { _ = replaceOperationTraceFlag(with: previous) }
        await OperationTraceStore.shared.clear()

        let channel = OperationTraceTransportChannel(states: [
            #"{"isPlaying":false,"isRecording":false,"position":"1.1.1.1","tempo":120}"#,
        ])
        let router = ChannelRouter()
        await router.register(channel)

        let result = await TransportDispatcher.handle(
            command: "stop",
            params: [:],
            router: router,
            cache: StateCache(),
            sleep: { _ in }
        )

        let resultObject = try #require(sharedJSONObject(sharedToolText(result)))
        let rawID = try #require(resultObject["trace_id"] as? String)
        let trace = try #require(await OperationTraceStore.shared.trace(TraceID(rawValue: rawID)))
        #expect(!trace.events.map(\.phase).contains(.writeBoundaryCrossed))
        #expect(trace.events.map(\.phase) == [
            .requestReceived, .inputValidated, .verificationCompleted, .resultEmitted,
        ])
        #expect(trace.events[2].attributes["readback_state"] == "A")
        #expect(await channel.executedOperations == ["transport.get_state"])
    }

    @Test func OperationTraceSystemLifecycle() async throws {
        let previous = replaceOperationTraceFlag(with: "1")
        defer { _ = replaceOperationTraceFlag(with: previous) }
        // PRD-015: contain the clear_traces audit receipt under a temp root so
        // the successful clear below never writes to the real user Logs dir.
        let auditKey = "LOGIC_MCP_AUDIT_LOG_ROOT_OVERRIDE"
        let previousAudit = getenv(auditKey).map { String(cString: $0) }
        let auditRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("lpmcp-prd015-lifecycle-\(UUID().uuidString)", isDirectory: true)
        setenv(auditKey, auditRoot.path, 1)
        defer {
            if let previousAudit { setenv(auditKey, previousAudit, 1) } else { unsetenv(auditKey) }
            try? FileManager.default.removeItem(at: auditRoot)
        }
        await OperationTraceStore.shared.clear()

        let id = await OperationTraceStore.shared.start(operationID: OperationID.transportPlay.rawValue)
        await OperationTraceStore.shared.record(id, phase: .requestReceived, attributes: [
            "operation_id": OperationID.transportPlay.rawValue,
            "command": "play",
            "unknown_key": "sentinel",
        ])
        await OperationTraceStore.shared.record(id, phase: .verificationCompleted, attributes: [
            "readback_state": "A",
        ])
        await OperationTraceStore.shared.record(id, phase: .resultEmitted)
        await OperationTraceStore.shared.complete(id)

        let router = ChannelRouter()
        let cache = StateCache()
        let listResult = await SystemDispatcher.handle(
            command: "list_recent_traces",
            params: ["limit": .int(999)],
            router: router,
            cache: cache
        )
        let list = try #require(sharedJSONObject(sharedToolText(listResult)))
        let summaries = try #require(list["traces"] as? [[String: Any]])
        #expect(summaries.count == 1)
        #expect(summaries[0]["trace_id"] as? String == id.rawValue)
        #expect(summaries[0]["operation_id"] as? String == OperationID.transportPlay.rawValue)
        #expect(summaries[0]["phase_count"] as? Int == 3)
        #expect(summaries[0]["readback_state"] as? String == "A")

        let zeroResult = await SystemDispatcher.handle(
            command: "list_recent_traces",
            params: ["limit": .int(-4)],
            router: router,
            cache: cache
        )
        #expect(try #require((sharedJSONObject(sharedToolText(zeroResult))?["traces"] as? [Any])?.isEmpty))

        let getResult = await SystemDispatcher.handle(
            command: "get_trace",
            params: ["trace_id": .string(id.rawValue)],
            router: router,
            cache: cache
        )
        let get = try #require(sharedJSONObject(sharedToolText(getResult)))
        let events = try #require(get["events"] as? [[String: Any]])
        #expect(events.map { $0["phase"] as? String } == [
            "request.received", "verification.completed", "result.emitted",
        ])
        #expect(events.allSatisfy { $0["timestamp"] is String })
        #expect((events[0]["attributes"] as? [String: String])?["unknown_key"] == nil)

        let clearResult = await SystemDispatcher.handle(
            command: "clear_traces",
            params: ["confirmed": .bool(true)],
            router: router,
            cache: cache
        )
        #expect(try #require(sharedJSONObject(sharedToolText(clearResult))?["success"] as? Bool))
        #expect(await OperationTraceStore.shared.recent(limit: 128).isEmpty)
    }

    @Test func OperationTraceSystemErrors() async {
        let previous = replaceOperationTraceFlag(with: "1")
        defer { _ = replaceOperationTraceFlag(with: previous) }
        await OperationTraceStore.shared.clear()
        let router = ChannelRouter()
        let cache = StateCache()

        let missing = await SystemDispatcher.handle(
            command: "get_trace", params: [:], router: router, cache: cache
        )
        let malformed = await SystemDispatcher.handle(
            command: "get_trace",
            params: ["trace_id": .string("not-a-trace-id")],
            router: router,
            cache: cache
        )
        let unknown = await SystemDispatcher.handle(
            command: "get_trace",
            params: ["trace_id": .string("lpmcp_00000000-0000-0000-0000-000000000000")],
            router: router,
            cache: cache
        )

        let missingIsError = missing.isError ?? false
        #expect(missingIsError)
        #expect(sharedJSONObject(sharedToolText(missing))?["error"] as? String == "invalid_params")
        let malformedIsError = malformed.isError ?? false
        #expect(malformedIsError)
        #expect(sharedJSONObject(sharedToolText(malformed))?["error"] as? String == "invalid_params")
        let unknownIsError = unknown.isError ?? false
        #expect(unknownIsError)
        #expect(sharedJSONObject(sharedToolText(unknown))?["error"] as? String == "element_not_found")
    }

    @Test func OperationTraceSystemFlagOffReturnsTypedDisabledResponses() async throws {
        let router = ChannelRouter()
        let cache = StateCache()
        await OperationTraceStore.shared.clear()
        let traceID = await OperationTraceStore.shared.start(operationID: "test.flag-off.seed")
        await OperationTraceStore.shared.complete(traceID)

        try await FeatureFlags.withAdr005OperationTraceForTests(false) {
            let listed = await SystemDispatcher.handle(
                command: "list_recent_traces",
                params: ["limit": .int(1)],
                router: router,
                cache: cache
            )
            let listedBody = sharedJSONObject(sharedToolText(listed)) ?? [:]
            let listedError = listed.isError ?? false
            #expect(!listedError)
            let listedTracesEmpty = (listedBody["traces"] as? [Any])?.isEmpty ?? false
            #expect(listedTracesEmpty)
            #expect(listedBody["note"] as? String == "trace_disabled")

            let fetched = await SystemDispatcher.handle(
                command: "get_trace",
                params: ["trace_id": .string(traceID.rawValue)],
                router: router,
                cache: cache
            )
            let fetchedBody = sharedJSONObject(sharedToolText(fetched)) ?? [:]
            let fetchedIsError = fetched.isError ?? false
            #expect(fetchedIsError)
            #expect(fetchedBody["state"] as? String == "C")
            #expect(fetchedBody["error"] as? String == "not_supported")
            let fetchedTraceDisabled = fetchedBody["trace_disabled"] as? Bool ?? false
            #expect(fetchedTraceDisabled)
            let fetchedWriteAttempted = fetchedBody["write_attempted"] as? Bool ?? true
            #expect(!fetchedWriteAttempted)
            #expect(try #require(fetchedBody["terminal"] as? Bool))
            #expect(try #require(fetchedBody["terminal_scope"] as? String) == "mcp_request_only")
            #expect(!(try #require(fetchedBody["safe_to_retry"] as? Bool)))
            #expect(!(try #require(fetchedBody["human_intervention_required"] as? Bool)))
            #expect(try #require(fetchedBody["human_intervention_requests"] as? Int) == 0)
            #expect(try #require(fetchedBody["human_dependent_transitions"] as? Int) == 0)
            let fetchedHint = try #require(fetchedBody["hint"] as? String)
            #expect(fetchedHint.localizedCaseInsensitiveContains("terminated"))
            #expect(!fetchedHint.localizedCaseInsensitiveContains("unset"))
            #expect(!fetchedHint.localizedCaseInsensitiveContains("set it"))
            #expect(!fetchedHint.localizedCaseInsensitiveContains("retry"))

            let unconfirmed = await SystemDispatcher.handle(
                command: "clear_traces",
                params: [:],
                router: router,
                cache: cache
            )
            let unconfirmedIsError = unconfirmed.isError ?? false
            #expect(unconfirmedIsError)
            #expect(sharedJSONObject(sharedToolText(unconfirmed))?["error"] as? String == "invalid_params")
            #expect(await OperationTraceStore.shared.trace(traceID) != nil)

            // PRD-014: a flag-off clear is a NO-OP and must never claim
            // success — typed State C, write_attempted:false, store intact.
            let cleared = await SystemDispatcher.handle(
                command: "clear_traces",
                params: ["confirmed": .bool(true)],
                router: router,
                cache: cache
            )
            let clearedBody = sharedJSONObject(sharedToolText(cleared)) ?? [:]
            let clearedIsError = cleared.isError ?? false
            #expect(clearedIsError)
            #expect(clearedBody["state"] as? String == "C")
            #expect(clearedBody["error"] as? String == "trace_disabled")
            let clearedTraceDisabled = clearedBody["trace_disabled"] as? Bool ?? false
            #expect(clearedTraceDisabled)
            let clearedWriteAttempted = clearedBody["write_attempted"] as? Bool ?? true
            #expect(!clearedWriteAttempted)
            let clearedSuccessFlag = clearedBody["success"] as? Bool ?? false
            #expect(!clearedSuccessFlag)
            #expect(try #require(clearedBody["terminal"] as? Bool))
            #expect(try #require(clearedBody["terminal_scope"] as? String) == "mcp_request_only")
            #expect(!(try #require(clearedBody["safe_to_retry"] as? Bool)))
            #expect(!(try #require(clearedBody["human_intervention_required"] as? Bool)))
            #expect(try #require(clearedBody["human_intervention_requests"] as? Int) == 0)
            #expect(try #require(clearedBody["human_dependent_transitions"] as? Int) == 0)
            let clearHint = try #require(clearedBody["hint"] as? String)
            #expect(clearHint.localizedCaseInsensitiveContains("terminated"))
            #expect(!clearHint.localizedCaseInsensitiveContains("unset"))
            #expect(!clearHint.localizedCaseInsensitiveContains("set it"))
            #expect(!clearHint.localizedCaseInsensitiveContains("retry"))
            #expect(await OperationTraceStore.shared.trace(traceID) != nil)
        }
        await OperationTraceStore.shared.clear()
    }
}

private actor OperationTraceMixerChannel: Channel {
    nonisolated let id: ChannelID = .accessibility
    private(set) var executedOperations: [String] = []

    func start() async throws {}
    func stop() async {}

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        executedOperations.append(operation)
        switch operation {
        case OperationID.mixerSetVolume.rawValue:
            return .success(
                #"{"operation":"mixer.set_volume","state":"A","success":true,"verified":true}"#
            )
        case OperationID.mixerSetPan.rawValue:
            return .success(
                #"{"operation":"mixer.set_pan","state":"A","success":true,"verified":true}"#
            )
        default:
            return .error("Unexpected mixer operation: \(operation)")
        }
    }

    func healthCheck() async -> ChannelHealth {
        .healthy(detail: "operation trace mixer test")
    }
}

extension OperationTraceTests {
    @Test(arguments: ["set_volume", "set_pan"])
    func OperationTraceMixerFlagOff(command: String) async {
        // ADR-005 #288 R2: DEFAULT ON — the OFF path is pinned via the "0"
        // kill-switch, not an unset variable.
        let previous = replaceOperationTraceFlag(with: "0")
        defer { _ = replaceOperationTraceFlag(with: previous) }
        await OperationTraceStore.shared.clear()

        let channel = OperationTraceMixerChannel()
        let router = ChannelRouter()
        await router.register(channel)

        let result = await MixerDispatcher.handle(
            command: command,
            params: command == "set_volume"
                ? ["track": .int(2), "level_db": .string("-20.0")]
                : ["track": .int(2), "value": .double(-0.25)],
            router: router,
            cache: StateCache(),
            verifiedGate: VerifiedOpGate()
        )

        let operationID = command == "set_volume"
            ? OperationID.mixerSetVolume
            : OperationID.mixerSetPan
        let expected = command == "set_volume"
            ? #"{"operation":"mixer.set_volume","state":"A","success":true,"verified":true}"#
            : #"{"operation":"mixer.set_pan","state":"A","success":true,"verified":true}"#
        #expect(sharedToolText(result) == expected)
        #expect(!expected.contains("trace_id"))
        #expect(await channel.executedOperations == [operationID.rawValue])
        #expect(await OperationTraceStore.shared.recent().isEmpty)
    }

    @Test(arguments: ["set_volume", "set_pan"])
    func OperationTraceMixerEnabled(command: String) async throws {
        let previous = replaceOperationTraceFlag(with: "1")
        defer { _ = replaceOperationTraceFlag(with: previous) }
        await OperationTraceStore.shared.clear()

        let channel = OperationTraceMixerChannel()
        let router = ChannelRouter()
        await router.register(channel)

        let result = await MixerDispatcher.handle(
            command: command,
            params: command == "set_volume"
                ? ["track": .int(2), "level_db": .string("-20.0")]
                : ["track": .int(2), "value": .double(-0.25)],
            router: router,
            cache: StateCache(),
            verifiedGate: VerifiedOpGate()
        )

        let operationID = command == "set_volume"
            ? OperationID.mixerSetVolume
            : OperationID.mixerSetPan
        let resultObject = try #require(sharedJSONObject(sharedToolText(result)))
        let rawID = try #require(resultObject["trace_id"] as? String)
        let trace = try #require(
            await OperationTraceStore.shared.trace(TraceID(rawValue: rawID))
        )
        let resultError = result.isError ?? false
        #expect(!resultError)
        #expect(trace.operationID == operationID.rawValue)
        #expect(trace.events.map(\.phase) == [
            .requestReceived, .inputValidated, .writeBoundaryCrossed, .verificationCompleted,
            .resultEmitted,
        ])
        #expect(trace.events[3].attributes["readback_state"] == "A")
        #expect(trace.completedAt != nil)
        #expect(await channel.executedOperations == [operationID.rawValue])

        let allowedAttributeKeys: Set<String> = [
            "operation_id", "command", "target_ref", "project_path_hash",
            "readback_state", "error_code",
        ]
        #expect(trace.events.allSatisfy {
            Set($0.attributes.keys).isSubset(of: allowedAttributeKeys)
        })
    }

    /// #389: write_boundary.crossed must (a) never be recorded when the op
    /// resolves no route (no channel is dispatched), and (b) on a successful op
    /// sit at/after the writing channel.started and before verification.
    @Test
    func writeBoundaryHonorsChannelDispatch() async throws {
        let previous = replaceOperationTraceFlag(with: "1")
        defer { _ = replaceOperationTraceFlag(with: previous) }

        // (a) No channel registered → route resolves nothing → NO write boundary.
        await OperationTraceStore.shared.clear()
        let deadContext = OperationTraceContext(mutationGateAcquired: true)
        _ = await OperationTraceContext.$current.withValue(deadContext) {
            await MixerDispatcher.handle(
                command: "set_volume",
                params: ["track": .int(2), "level_db": .string("-20.0")],
                router: ChannelRouter(),
                cache: StateCache(),
                verifiedGate: VerifiedOpGate()
            )
        }
        let deadTraceID = try #require(deadContext.traceID)
        let deadTrace = try #require(await OperationTraceStore.shared.trace(deadTraceID))
        let deadPhases = deadTrace.events.map(\.phase)
        #expect(!deadPhases.contains(.channelStarted))
        #expect(
            !deadPhases.contains(.writeBoundaryCrossed),
            "a write with no dispatched channel must not record write_boundary.crossed"
        )

        // (b) Healthy channel → boundary at/after channel.started, before verify.
        await OperationTraceStore.shared.clear()
        let router = ChannelRouter()
        await router.register(OperationTraceMixerChannel())
        let context = OperationTraceContext(mutationGateAcquired: true)
        _ = await OperationTraceContext.$current.withValue(context) {
            await MixerDispatcher.handle(
                command: "set_volume",
                params: ["track": .int(2), "level_db": .string("-20.0")],
                router: router,
                cache: StateCache(),
                verifiedGate: VerifiedOpGate()
            )
        }
        let traceID = try #require(context.traceID)
        let trace = try #require(await OperationTraceStore.shared.trace(traceID))
        let phases = trace.events.map(\.phase)
        let boundary = try #require(phases.firstIndex(of: .writeBoundaryCrossed))
        let started = try #require(phases.firstIndex(of: .channelStarted))
        let verified = try #require(phases.firstIndex(of: .verificationCompleted))
        #expect(boundary >= started, "write_boundary.crossed must be at/after channel.started")
        #expect(boundary < verified, "write_boundary.crossed must be before verification.completed")
        await OperationTraceStore.shared.clear()
    }

    @Test(arguments: ["set_volume", "set_pan"])
    func OperationTraceMixerInvalidParamsDoNotTrace(command: String) async {
        let previous = replaceOperationTraceFlag(with: "1")
        defer { _ = replaceOperationTraceFlag(with: previous) }
        await OperationTraceStore.shared.clear()

        let channel = OperationTraceMixerChannel()
        let router = ChannelRouter()
        await router.register(channel)

        let result = await MixerDispatcher.handle(
            command: command,
            params: ["value": .double(0.5)],
            router: router,
            cache: StateCache(),
            verifiedGate: VerifiedOpGate()
        )

        let resultIsError = result.isError ?? false
        #expect(resultIsError)
        #expect(await channel.executedOperations.isEmpty)
        #expect(await OperationTraceStore.shared.recent().isEmpty)
    }
}

private actor OperationTraceTrackChannel: Channel {
    nonisolated let id: ChannelID = .accessibility
    private(set) var executedOperations: [String] = []

    func start() async throws {}
    func stop() async {}

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        executedOperations.append(operation)
        switch operation {
        case "track.rename", "track.set_mute":
            return .success(
                "{\"operation\":\"\(operation)\",\"state\":\"A\",\"success\":true,\"verified\":true}"
            )
        default:
            return .error("Unexpected track operation: \(operation)")
        }
    }

    func healthCheck() async -> ChannelHealth {
        .healthy(detail: "operation trace track test")
    }
}

extension OperationTraceTests {
    @Test(arguments: ["rename", "mute"])
    func OperationTraceTracksFlagOff(command: String) async {
        // ADR-005 #288 R2: DEFAULT ON — the OFF path is pinned via the "0"
        // kill-switch, not an unset variable.
        let previous = replaceOperationTraceFlag(with: "0")
        defer { _ = replaceOperationTraceFlag(with: previous) }
        await OperationTraceStore.shared.clear()

        let channel = OperationTraceTrackChannel()
        let router = ChannelRouter()
        await router.register(channel)

        let result = await TrackDispatcher.handle(
            command: command,
            params: command == "rename"
                ? ["index": .int(2), "name": .string("Trace Track")]
                : ["index": .int(2), "enabled": .bool(true)],
            router: router,
            cache: StateCache()
        )

        let operation = command == "rename" ? "track.rename" : "track.set_mute"
        #expect(sharedJSONObject(sharedToolText(result))?["trace_id"] == nil)
        #expect(await channel.executedOperations == [operation])
        #expect(await OperationTraceStore.shared.recent().isEmpty)
    }

    /// #389 scoped ordering pin for the tracks surface. The tracks dispatcher
    /// routes its writes through `handleToggle`, a seam the transport/mixer pins
    /// do not cover — under a trace context its boundary must be committed BY the
    /// router at the channel it dispatched, never stamped ahead of it.
    @Test(arguments: ["rename", "mute"])
    func OperationTraceTracksScopedBoundaryFollowsChannelStarted(command: String) async throws {
        let previous = replaceOperationTraceFlag(with: "1")
        defer { _ = replaceOperationTraceFlag(with: previous) }
        await OperationTraceStore.shared.clear()

        let channel = OperationTraceTrackChannel()
        let router = ChannelRouter()
        await router.register(channel)

        let context = OperationTraceContext(mutationGateAcquired: true)
        _ = await OperationTraceContext.$current.withValue(context) {
            await TrackDispatcher.handle(
                command: command,
                params: command == "rename"
                    ? ["index": .int(2), "name": .string("Trace Track")]
                    : ["index": .int(2), "enabled": .bool(true)],
                router: router,
                cache: StateCache()
            )
        }

        let traceID = try #require(context.traceID)
        let trace = try #require(await OperationTraceStore.shared.trace(traceID))
        let phases = trace.events.map(\.phase)
        let boundary = try #require(phases.firstIndex(of: .writeBoundaryCrossed))
        let started = try #require(phases.firstIndex(of: .channelStarted))
        let verified = try #require(phases.firstIndex(of: .verificationCompleted))
        #expect(boundary >= started, "write_boundary.crossed must be at/after channel.started")
        #expect(boundary < verified, "write_boundary.crossed must be before verification.completed")
        let operation = command == "rename" ? "track.rename" : "track.set_mute"
        #expect(await channel.executedOperations == [operation])
        await OperationTraceStore.shared.clear()
    }

    @Test(arguments: ["rename", "mute"])
    func OperationTraceTracksEnabled(command: String) async throws {
        let previous = replaceOperationTraceFlag(with: "1")
        defer { _ = replaceOperationTraceFlag(with: previous) }
        await OperationTraceStore.shared.clear()

        let channel = OperationTraceTrackChannel()
        let router = ChannelRouter()
        await router.register(channel)

        var params: [String: Value] = command == "rename"
            ? ["index": .int(2), "name": .string("Trace Track")]
            : ["index": .int(2), "enabled": .bool(true)]
        params["project_path"] = .string("/Users/test/secret.logicx")
        params["token"] = .string("secret-token")
        let result = await TrackDispatcher.handle(
            command: command,
            params: params,
            router: router,
            cache: StateCache()
        )

        let operationID = command == "rename" ? OperationID.tracksRename : OperationID.tracksMute
        let operation = command == "rename" ? "track.rename" : "track.set_mute"
        let resultObject = try #require(sharedJSONObject(sharedToolText(result)))
        let rawID = try #require(resultObject["trace_id"] as? String)
        let trace = try #require(
            await OperationTraceStore.shared.trace(TraceID(rawValue: rawID))
        )
        let resultError = result.isError ?? false
        #expect(!resultError)
        #expect(trace.operationID == operationID.rawValue)
        #expect(trace.events.map(\.phase) == [
            .requestReceived, .inputValidated, .writeBoundaryCrossed, .verificationCompleted,
            .resultEmitted,
        ])
        #expect(trace.events[3].attributes["readback_state"] == "A")
        #expect(trace.completedAt != nil)
        #expect(await channel.executedOperations == [operation])

        let allowedAttributeKeys: Set<String> = [
            "operation_id", "command", "target_ref", "project_path_hash",
            "readback_state", "error_code",
        ]
        #expect(trace.events.allSatisfy {
            Set($0.attributes.keys).isSubset(of: allowedAttributeKeys)
                && !$0.attributes.values.contains("/Users/test/secret.logicx")
                && !$0.attributes.values.contains("secret-token")
        })
    }
}

/// Renders a three-state `Bool?` as a distinct non-Optional token. `#expect` on
/// an `Optional<Bool>` compared to a `nil`/`true`/`false` literal is one of this
/// repo's known DEAD assertion forms — it passes regardless of the actual value.
/// Projecting to `String` first keeps the comparison live and makes the failure
/// message name the state that leaked.
private func describeThreeStateFlag(_ value: Bool?) -> String {
    guard let value else { return "nil" }
    return value ? "true" : "false"
}

/// LPMCP-PRD-003 residual: `finalizeTrace` injects `trace_id` into the first
/// text block, and that injection must be surgical. It previously rebuilt the
/// whole result through `toolTextResult(merged, isError:)`, which silently
/// discarded block 0's annotations/`_meta`, every later content block, the
/// result-level `_meta`, and flattened a nil `isError` to `false`.
extension OperationTraceTests {
    private static let preservedAnnotations = Resource.Annotations(
        audience: [.assistant],
        priority: 0.5,
        lastModified: "2026-07-17T00:00:00Z"
    )

    private static let preservedBlockMeta = Metadata(
        additionalFields: ["block_meta": .string("preserved")]
    )

    private static let preservedResultMeta = Metadata(
        additionalFields: ["result_meta": .string("preserved")]
    )

    /// A multi-block State-A result carrying annotations and `_meta` on both
    /// block 0 and the result itself. Only block 0's JSON may change.
    private static func preservationFixture(isError: Bool?) -> CallTool.Result {
        let raw = HonestContract.encodeStateA(extras: ["operation": "transport.play"])
        return CallTool.Result(
            content: [
                .text(
                    text: raw,
                    annotations: preservedAnnotations,
                    _meta: preservedBlockMeta
                ),
                .image(
                    data: "aW1hZ2U=",
                    mimeType: "image/png",
                    annotations: nil,
                    _meta: nil
                ),
            ],
            structuredContent: structuredContentValue(fromToolText: raw),
            isError: isError,
            _meta: preservedResultMeta
        )
    }

    private func assertTracePreservesResult(isError: Bool?) async throws {
        let traceID = await OperationTraceStore.shared.start(
            operationID: OperationID.transportPlay.rawValue
        )
        let original = Self.preservationFixture(isError: isError)
        let finalized = await TransportDispatcher.finalizeTrace(original, traceID: traceID)

        // isError is a THREE-state field: nil must survive as nil, never coerce
        // to false. Compare through a non-Optional projection — `#expect` on an
        // `Optional<Bool>` compared against `nil`/`true`/`false` expands to a
        // DEAD check that passes even when the values differ (proven here: the
        // pre-fix `isError: false` rebuild did not trip `== nil`).
        #expect(
            describeThreeStateFlag(finalized.isError) == describeThreeStateFlag(isError),
            "isError must carry through verbatim (three-state: nil/true/false)"
        )

        // Block 0: trace_id merged in, annotations/_meta carried through.
        // #require, not #expect: a dropped block would otherwise trap on the
        // index below and kill the whole test process instead of failing.
        try #require(finalized.content.count == 2, "later content blocks must survive")
        guard case .text(let mergedText, let annotations, let meta) = finalized.content[0] else {
            #expect(Bool(false), "block 0 must remain text")
            return
        }
        let body = try #require(
            (try? JSONSerialization.jsonObject(with: Data(mergedText.utf8))) as? [String: Any]
        )
        #expect(body["trace_id"] as? String == traceID.rawValue)
        #expect(body["state"] as? String == "A")
        #expect(body["operation"] as? String == "transport.play")
        #expect(annotations == Self.preservedAnnotations, "block 0 annotations dropped")
        #expect(meta == Self.preservedBlockMeta, "block 0 _meta dropped")

        // Block 1 is untouched — only block 0 is text-merged.
        #expect(finalized.content[1] == original.content[1], "second content block mutated")

        // Result-level _meta survives; structuredContent tracks the merged JSON
        // so it cannot desync from block 0's text.
        #expect(finalized._meta == Self.preservedResultMeta, "result _meta dropped")
        #expect(finalized.structuredContent == structuredContentValue(fromToolText: mergedText))
        let structured = try #require(finalized.structuredContent)
        #expect(structured.objectValue?["trace_id"]?.stringValue == traceID.rawValue)

        await OperationTraceStore.shared.clear()
    }

    @Test func finalizeTracePreservesResultWhenIsErrorIsNil() async throws {
        try await assertTracePreservesResult(isError: nil)
    }

    @Test func finalizeTracePreservesResultWhenIsErrorIsFalse() async throws {
        try await assertTracePreservesResult(isError: false)
    }

    /// isError == true with a State-A body is deliberately contradictory: it
    /// pins that finalizeTrace carries isError through verbatim rather than
    /// re-deriving it from the envelope. (`addExtras` refuses success:false
    /// bodies, so a State-C body would early-return before the rebuild and
    /// never exercise this path.)
    @Test func finalizeTracePreservesResultWhenIsErrorIsTrue() async throws {
        try await assertTracePreservesResult(isError: true)
    }
}

// MARK: - Live-discovered defects (2026-07-17)

extension OperationTraceTests {
    /// #388 (P1): every get_trace event `timestamp` must be an ISO-8601 UTC
    /// wall-clock string (the same format as the trace-clear `cleared_at` and
    /// saga `sampled_at` receipts), never a raw `ContinuousClock.Instant` debug
    /// string like "Instant(_value: 2451508.288 seconds)". RED-first.
    @Test func getTraceEmitsISO8601Timestamps() async throws {
        let previous = replaceOperationTraceFlag(with: "1")
        defer { _ = replaceOperationTraceFlag(with: previous) }
        await OperationTraceStore.shared.clear()

        let id = await OperationTraceStore.shared.start(
            operationID: OperationID.transportPlay.rawValue
        )
        await OperationTraceStore.shared.record(
            id, phase: .requestReceived, attributes: ["command": "play"]
        )
        await OperationTraceStore.shared.record(id, phase: .writeBoundaryCrossed)
        await OperationTraceStore.shared.record(id, phase: .resultEmitted)
        await OperationTraceStore.shared.complete(id)

        let getResult = await SystemDispatcher.handle(
            command: "get_trace",
            params: ["trace_id": .string(id.rawValue)],
            router: ChannelRouter(),
            cache: StateCache()
        )
        let get = try #require(sharedJSONObject(sharedToolText(getResult)))
        let events = try #require(get["events"] as? [[String: Any]])
        #expect(!events.isEmpty)

        // Matches ISO8601DateFormatter.cacheFormatter ([.withInternetDateTime,
        // .withFractionalSeconds]) output, e.g. 2026-07-17T12:34:56.789Z.
        let isoPattern = #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$"#
        for event in events {
            let timestamp = try #require(event["timestamp"] as? String)
            #expect(
                !timestamp.contains("Instant("),
                "timestamp leaked a ContinuousClock.Instant debug string: \(timestamp)"
            )
            #expect(
                timestamp.range(of: isoPattern, options: .regularExpression) != nil,
                "timestamp is not ISO-8601 UTC: \(timestamp)"
            )
        }
        await OperationTraceStore.shared.clear()
    }

    /// #452: the AppleScript segment of `midi.import_file` must be measurable
    /// from outside the process. It lives in THIS suite rather than beside the
    /// other #452 tests because it drives `OperationTraceStore.shared`; run in a
    /// parallel suite it races the clears here and reads back a nil trace.
    ///
    /// The load-bearing assertion is that the value survives the store's
    /// attribute filter. Undeclared keys are dropped silently, so a test that
    /// only checked "record was called" would pass while the trace exposed
    /// nothing — the exact failure this observability work exists to prevent.
    @Test func OperationTraceMIDIImportRecordsScriptSegmentDuration() async throws {
        await OperationTraceStore.shared.clear()
        let traceID = await OperationTraceStore.shared.start(operationID: "midi.import_file")
        let context = OperationTraceContext()
        context.register(traceID)

        let midiFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("issue452-\(UUID().uuidString).mid")
        try Data([0x4D, 0x54, 0x68, 0x64]).write(to: midiFile)
        defer { try? FileManager.default.removeItem(at: midiFile) }

        await OperationTraceContext.$current.withValue(context) {
            _ = await AccessibilityChannel.defaultImportMIDIFile(
                systemEventsAuthorized: { true },
                path: midiFile.path,
                executeScript: { _ in
                    // A deterministic, measurable segment: the recorded value has
                    // to reflect this rather than the surrounding Swift AX work.
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    return .error("stop after the measured segment")
                }
            )
        }

        let trace = try #require(await OperationTraceStore.shared.trace(traceID))
        let segment = try #require(
            trace.events.first { $0.phase == .scriptSegmentCompleted },
            "the import path must emit a script_segment.completed event"
        )
        let raw = try #require(
            segment.attributes["applescript_duration_ms"],
            "the duration must survive the attribute filter, not merely be passed to record"
        )
        let milliseconds = try #require(Int(raw), "the duration must be an integer count of milliseconds")
        #expect(milliseconds >= 40, "the recorded segment must cover the 50ms executor, got \(milliseconds)ms")
        #expect(milliseconds < 30_000, "a segment longer than the bound itself means the clock is wrong")
        #expect(segment.privacyClasses["applescript_duration_ms"] == .publicDiagnostic)
        await OperationTraceStore.shared.clear()
    }
}
