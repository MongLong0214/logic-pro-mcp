import Testing
@testable import LogicProMCP

private enum RuntimePlanTestError: Error {
    case boom
}

private actor RuntimePlanRecorder {
    var events: [String] = []

    func record(_ event: String) {
        events.append(event)
    }

    func snapshot() -> [String] {
        events
    }
}

@Test func testServerRuntimePlanRunsLifecycleAndCleansUpOnSuccess() async throws {
    let recorder = RuntimePlanRecorder()
    let plan = ServerRuntimePlan(
        startPorts: { await recorder.record("startPorts") },
        registerChannels: { await recorder.record("registerChannels") },
        startChannels: {
            await recorder.record("startChannels")
            return .init(started: [.coreMIDI], failures: [:], degraded: [:])
        },
        startPoller: { await recorder.record("startPoller") },
        registerHandlers: { await recorder.record("registerHandlers") },
        serve: { ready in _ = await ready.wait(timeout: 5); await recorder.record("serve") },
        stopPoller: { await recorder.record("stopPoller") },
        stopChannels: { await recorder.record("stopChannels") },
        stopPorts: { await recorder.record("stopPorts") },
        startupError: { _ in RuntimePlanTestError.boom }
    )

    try await plan.run()

    let events = await recorder.snapshot()
    // #1911: handlers first, serve beside bring-up, stops after both.
    #expect(events.contains("serve"))
    #expect(events.filter { $0 != "serve" } == [
        "registerHandlers",
        "startPorts",
        "registerChannels",
        "startChannels",
        "startPoller",
        "stopPoller",
        "stopChannels",
        "stopPorts",
    ])
}

@Test func testServerRuntimePlanReportsChannelStartupFailureThroughReadiness() async throws {
    let readiness = StartupReadiness()
    let recorder = RuntimePlanRecorder()
    let plan = ServerRuntimePlan(
        startPorts: { await recorder.record("startPorts") },
        registerChannels: { await recorder.record("registerChannels") },
        startChannels: {
            await recorder.record("startChannels")
            return .init(started: [], failures: [.mcu: "failed"], degraded: [:])
        },
        startPoller: { await recorder.record("startPoller") },
        registerHandlers: { await recorder.record("registerHandlers") },
        serve: { ready in _ = await ready.wait(timeout: 5); await recorder.record("serve") },
        stopPoller: { await recorder.record("stopPoller") },
        stopChannels: { await recorder.record("stopChannels") },
        stopPorts: { await recorder.record("stopPorts") },
        startupError: { _ in RuntimePlanTestError.boom },
        readiness: readiness
    )

    // #1911: a failed bring-up no longer ends the process; tool calls read it from readiness.
    try await plan.run()

    #expect(readiness.current == .failed("boom"))
    let events = await recorder.snapshot()
    #expect(events.contains("serve"))
    #expect(events.filter { $0 != "serve" } == [
        "registerHandlers",
        "startPorts",
        "registerChannels",
        "startChannels",
        "stopChannels",
        "stopPorts",
        "stopPoller",
        "stopChannels",
        "stopPorts",
    ])
}

@Test func testServerRuntimePlanCleansUpWhenServeThrows() async {
    let recorder = RuntimePlanRecorder()
    let plan = ServerRuntimePlan(
        startPorts: { await recorder.record("startPorts") },
        registerChannels: { await recorder.record("registerChannels") },
        startChannels: {
            await recorder.record("startChannels")
            return .init(started: [.coreMIDI], failures: [:], degraded: [:])
        },
        startPoller: { await recorder.record("startPoller") },
        registerHandlers: { await recorder.record("registerHandlers") },
        serve: { ready in _ = await ready.wait(timeout: 5)
            await recorder.record("serve")
            throw RuntimePlanTestError.boom
        },
        stopPoller: { await recorder.record("stopPoller") },
        stopChannels: { await recorder.record("stopChannels") },
        stopPorts: { await recorder.record("stopPorts") },
        startupError: { _ in RuntimePlanTestError.boom }
    )

    await #expect(throws: RuntimePlanTestError.boom) {
        try await plan.run()
    }

    let events = await recorder.snapshot()
    // #1911: handlers first, serve beside bring-up, stops after both.
    #expect(events.contains("serve"))
    #expect(events.filter { $0 != "serve" } == [
        "registerHandlers",
        "startPorts",
        "registerChannels",
        "startChannels",
        "startPoller",
        "stopPoller",
        "stopChannels",
        "stopPorts",
    ])
}

@Test func testServerRuntimePlanReportsPortFailureThroughReadiness() async throws {
    let readiness = StartupReadiness()
    let recorder = RuntimePlanRecorder()
    let plan = ServerRuntimePlan(
        startPorts: {
            await recorder.record("startPorts")
            throw RuntimePlanTestError.boom
        },
        registerChannels: { await recorder.record("registerChannels") },
        startChannels: {
            await recorder.record("startChannels")
            return .init(started: [], failures: [:], degraded: [:])
        },
        startPoller: { await recorder.record("startPoller") },
        registerHandlers: { await recorder.record("registerHandlers") },
        serve: { ready in _ = await ready.wait(timeout: 5); await recorder.record("serve") },
        stopPoller: { await recorder.record("stopPoller") },
        stopChannels: { await recorder.record("stopChannels") },
        stopPorts: { await recorder.record("stopPorts") },
        startupError: { _ in RuntimePlanTestError.boom },
        readiness: readiness
    )

    try await plan.run()

    #expect(readiness.current == .failed("MIDI port start-up failed: boom"))
    let events = await recorder.snapshot()
    #expect(events.filter { $0 != "serve" } == [
        "registerHandlers", "startPorts", "stopPoller", "stopChannels", "stopPorts",
    ])
}

@Test func testServerRuntimePlanContinuesWhenOnlyDegradedChannelsFail() async throws {
    let recorder = RuntimePlanRecorder()
    let plan = ServerRuntimePlan(
        startPorts: { await recorder.record("startPorts") },
        registerChannels: { await recorder.record("registerChannels") },
        startChannels: {
            await recorder.record("startChannels")
            return .init(started: [.coreMIDI], failures: [:], degraded: [.accessibility: "not trusted"])
        },
        startPoller: { await recorder.record("startPoller") },
        registerHandlers: { await recorder.record("registerHandlers") },
        serve: { ready in _ = await ready.wait(timeout: 5); await recorder.record("serve") },
        stopPoller: { await recorder.record("stopPoller") },
        stopChannels: { await recorder.record("stopChannels") },
        stopPorts: { await recorder.record("stopPorts") },
        startupError: { _ in RuntimePlanTestError.boom }
    )

    try await plan.run()

    let events = await recorder.snapshot()
    // #1911: handlers first, serve beside bring-up, stops after both.
    #expect(events.contains("serve"))
    #expect(events.filter { $0 != "serve" } == [
        "registerHandlers",
        "startPorts",
        "registerChannels",
        "startChannels",
        "startPoller",
        "stopPoller",
        "stopChannels",
        "stopPorts",
    ])
}

@Test func simultaneousDemandsStartExactlyOnce() async {
    let recorder = RuntimePlanRecorder()
    let ready = StartupReadiness()
    ready.arm {
        await recorder.record("started")
        ready.markReady()
    }
    await withTaskGroup(of: StartupReadiness.State.self) { group in
        for _ in 0..<32 { group.addTask { await ready.wait(timeout: 5) } }
        for await result in group { #expect(result == .ready) }
    }
    #expect(await recorder.snapshot() == ["started"])
}

@Test func idleServeReturnsWithoutMaintenanceOrStops() async throws {
    let recorder = RuntimePlanRecorder()
    let server = LogicProServer(runtimeOverrides: .init(
        cleanupStartupArtifacts: { Issue.record("idle maintenance") },
        startPorts: { await recorder.record("ports") },
        registerHandlers: { await recorder.record("handlers") },
        serve: { _ in await recorder.record("serve") },
        stopPoller: { await recorder.record("stopPoller") },
        stopChannels: { await recorder.record("stopChannels") },
        stopPorts: { await recorder.record("stopPorts") }
    ))
    try await server.start()
    #expect(await recorder.snapshot() == ["handlers", "serve"])
}
