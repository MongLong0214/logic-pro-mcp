import CoreGraphics
import Foundation
import Testing
@testable import LogicProMCP

// #1092: rewind and fast_forward move the playhead one bar and stop, by one write on the control bar's bar
// slider (#1516, Issue1516ViewTests). The MCU Rewind/Forward buttons and MMC REWIND/FAST FORWARD start a shuttle
// that keeps winding after the reply: driven live in ko on 2026-10-03 from bar 9, the MCU rung read
// 5, 2, -3 at 0.5, 1.5 and 3 s for rewind and 13, 16, 19 for forward. So neither rung may answer,
// and a refused step must not walk on to them.
//
// These tests drive the real router. Beside the Accessibility channel stand rungs that would answer
// anything: healthy, so the router does not skip them for health, and successful, so reaching one
// ends the walk with a reply. Each counts what reached it.

/// A rung that answers anything and records each operation that reaches it.
private actor AnsweringRung: Channel {
    nonisolated let id: ChannelID
    private(set) var reached: [String] = []

    init(_ id: ChannelID) { self.id = id }

    func start() async throws {}
    func stop() async {}

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        reached.append(operation)
        return .success("answered by \(id.rawValue)")
    }

    func healthCheck() async -> ChannelHealth { .healthy(detail: "test rung") }
}

private let steps = ["transport.rewind", "transport.fast_forward"]

/// Every channel but Accessibility, as answering rungs.
private func answeringRungs() -> [AnsweringRung] {
    ChannelID.allCases.filter { $0 != .accessibility }.map { AnsweringRung($0) }
}

private func reachedRungs(_ rungs: [AnsweringRung]) async -> [String] {
    var reached: [String] = []
    for rung in rungs {
        for operation in await rung.reached {
            reached.append("\(rung.id.rawValue): \(operation)")
        }
    }
    return reached
}

@Test func rewindAndForwardRouteToTheBarSliderAlone() {
    // Mutation killed: `.mcu` or `.coreMIDI` put back in either chain.
    for operation in steps {
        #expect(ChannelRouter.v2RoutingTable[operation] == [.accessibility], "\(operation)")
    }
}

@Test func aRefusedStepWalksOntoNoShuttle() async throws {
    // The control bar shows no bars, so the step sends nothing; no other rung runs after it.
    for operation in steps {
        let router = ChannelRouter()
        let rungs = answeringRungs()
        await router.register(MockChannel(id: .accessibility, notSent: "Logic's control bar shows no bar and beat"))
        for rung in rungs { await router.register(rung) }

        let result = await router.route(operation: operation)

        #expect(!result.isSuccess, "\(operation): \(result.message)")
        let reached = await reachedRungs(rungs)
        #expect(reached.isEmpty, "\(operation) walked on to \(reached)")
    }
}

@Test func theShuttleRungsSendNothingForAStep() async {
    // Called directly, the MCU and CoreMIDI channels have no step to send and send nothing.
    // Mutation killed: either channel's old case restored (a button press or an MMC SysEx).
    for operation in steps {
        let transport = MockMCUTransport()
        let mcu = await MCUChannel(transport: transport, cache: StateCache()).execute(operation: operation, params: [:])
        #expect(!mcu.isSuccess, "\(operation): \(mcu.message)")
        let pressed = await transport.sentBytes
        #expect(pressed.isEmpty, "\(operation) pressed \(pressed)")

        let engine = MockCoreMIDIEngine()
        let mmc = await CoreMIDIChannel(engine: engine).execute(operation: operation, params: [:])
        #expect(!mmc.isSuccess, "\(operation): \(mmc.message)")
        let sent = await engine.sysexMessages
        #expect(sent.isEmpty, "\(operation) sent \(sent)")
    }
}

// #1092 review R1, R1092-01: macOS discards a synthetic event this process is not authorized to post,
// and `postToPid` says nothing, so a State B success would report a key Logic never received. The
// channel asks first (`Runtime.canPostEvents`, `CGPreflightPostEventAccess` in production).

private final class Activations: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func record() -> Bool {
        lock.lock(); defer { lock.unlock() }
        count += 1
        return true
    }

    var total: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }
}

private func unauthorizedChannel(_ recorder: CGEventRecorder, _ activations: Activations) -> CGEventChannel {
    CGEventChannel(runtime: CGEventChannel.Runtime(
        isLogicProRunning: { true },
        logicProPID: { 42 },
        postKeyEvent: { keyCode, flags, pid in recorder.post(keyCode: keyCode, flags: flags, pid: pid) },
        sleepMicros: { _ in },
        isLogicFrontmost: { false },
        activateLogic: { activations.record() },
        canPostEvents: { false }
    ))
}

private func stateCObject(_ result: ChannelResult) -> [String: Any]? {
    guard let data = result.message.data(using: .utf8) else { return nil }
    return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
}

@Test func aStepWithoutPostingAuthorizationIsRefusedEvenWithLogicInFront() async throws {
    // The original failure (#1095 review round 1, R1092-01): Logic owns the keyboard, posting is not
    // authorized, and the key went out to be discarded with a State B success. Mutation killed: the
    // check removed from the keystroke path (the key is posted and the reply is a success).
    for operation in ["track.create_audio"] {
        let recorder = CGEventRecorder()
        let channel = CGEventChannel(runtime: CGEventChannel.Runtime(
            isLogicProRunning: { true },
            logicProPID: { 42 },
            postKeyEvent: { keyCode, flags, pid in recorder.post(keyCode: keyCode, flags: flags, pid: pid) },
            sleepMicros: { _ in },
            isLogicFrontmost: { true },
            canPostEvents: { false }
        ))

        let result = await channel.execute(operation: operation, params: [:])

        #expect(!result.isSuccess, "\(operation): \(result.message)")
        let object = try #require(stateCObject(result), "\(operation): \(result.message)")
        #expect(object["error"] as? String == "permission_denied", "\(operation)")
        #expect(try #require(object["terminal"] as? Bool), "\(operation)")
        #expect(object["terminal_scope"] as? String == "mcp_request_only", "\(operation)")
        #expect(!(try #require(object["human_intervention_required"] as? Bool)), "\(operation)")
        #expect(object["human_intervention_requests"] as? Int == 0, "\(operation)")
        #expect(object["human_dependent_transitions"] as? Int == 0, "\(operation)")
        #expect(!(try #require(object["safe_to_retry"] as? Bool)), "\(operation)")
        #expect(try #require(object["automatic_permission_attempts_exhausted"] as? Bool), "\(operation)")
        #expect(recorder.postedEvents.isEmpty, "\(operation)")
    }
}

@Test func aKeyWithoutPostingAuthorizationIsRefusedBeforeLogicIsBroughtForward() async throws {
    // Mutation killed: the check removed from the keystroke path (Logic is activated and the frontmost
    // refusal answers instead of permission_denied).
    let recorder = CGEventRecorder()
    let activations = Activations()
    let result = await unauthorizedChannel(recorder, activations).execute(operation: "track.create_audio", params: [:])

    #expect(!result.isSuccess, "\(result.message)")
    let object = try #require(stateCObject(result), "\(result.message)")
    #expect(object["error"] as? String == "permission_denied")
    #expect(recorder.postedEvents.isEmpty)
    #expect(activations.total == 0)
}

@Test func goToPositionWithoutPostingAuthorizationTypesNothing() async throws {
    // The goto sequence asks too, with Logic in front, so only the authorization check stands between
    // the call and the opener. Mutation killed: the check removed from the goto path (the opener is
    // posted).
    let recorder = CGEventRecorder()
    let result = await CGEventChannel(runtime: CGEventChannel.Runtime(
        isLogicProRunning: { true },
        logicProPID: { 42 },
        postKeyEvent: { keyCode, flags, pid in recorder.post(keyCode: keyCode, flags: flags, pid: pid) },
        sleepMicros: { _ in },
        isLogicFrontmost: { true },
        canPostEvents: { false }
    )).execute(operation: "transport.goto_position", params: ["position": "9.1.1.1"])

    #expect(!result.isSuccess, "\(result.message)")
    let object = try #require(stateCObject(result), "\(result.message)")
    #expect(object["error"] as? String == "permission_denied")
    #expect(recorder.postedEvents.isEmpty)
}

@Test func deniedPostingIsUnhealthyButDoesNotBlockAX() async {
    let recorder = CGEventRecorder()
    let events = unauthorizedChannel(recorder, Activations())
    let health = await events.healthCheck()
    #expect(!health.ready)
    #expect(!health.available)
    #expect(health.verificationStatus == .unavailable)
    #expect(health.detail.contains("PostEvent"))
    let router = ChannelRouter()
    await router.register(events)
    let ax = AnsweringRung(.accessibility)
    await router.register(ax)
    let result = await router.route(operation: "track.create_audio")
    #expect(result.isSuccess)
    #expect(await ax.reached == ["track.create_audio"])
    #expect(recorder.postedEvents.isEmpty)
}
