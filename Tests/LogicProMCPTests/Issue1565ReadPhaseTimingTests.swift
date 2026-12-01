import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #1565 (3.20.1 retest): a `logic://transport/state` read that times out must say which phase it
/// was in and what held `AccessibilityChannel`, so the reporter's read-only retest names the slow
/// phase instead of only "25 seconds passed".
///
/// Measured values come from docs/observations/2026-12-01-issue-1565-first-read-phase-timing-en-US.json
/// (Logic Pro 13.0 (7801), en-US, a 39-track project, the instrumented build): the poller's
/// `mixer.read_mixer_states` held the channel 2837 ms, and a transport read that arrived 1569.3 ms
/// into that holding acquired the channel at 1267.7 ms and finished at 1631.5 ms.
@Suite("#1565 transport read phase timing", .serialized)
struct Issue1565ReadPhaseTimingTests {

    /// Uses only API that existed before the timing was added, so it runs unchanged on the base.
    @Test("a timed-out read names the phase it reached and the AX operation it waited behind")
    func timedOutReadNamesPhaseAndHolder() async throws {
        let mixerEntered = Flag()
        // The measured 2837 ms holding, scaled 1:10, against a deadline that fires inside it.
        let channel = AccessibilityChannel(runtime: makeRuntime(mixerStates: { _ in
            mixerEntered.set()
            Thread.sleep(forTimeInterval: 0.2837)
            return (nil, false)
        }))
        let poller = Task { _ = await channel.readMixerStates(stoppingWhen: { false }) }
        while !mixerEntered.isSet { try await Task.sleep(nanoseconds: 1_000_000) }

        let result = try await LogicProServer.runResourceReadWithDeadline(
            uri: "logic://transport/state", deadlineOverride: 0.12
        ) {
            _ = await channel.execute(operation: "transport.get_state", params: [:])
            return ReadResource.Result(contents: [])
        }
        await poller.value

        let text = try #require(result.contents.first?.text)
        let body = try #require(sharedJSONObject(text))
        #expect(body["error"] as? String == "operation_timeout")
        let timing = try #require(body["read_timing"] as? [String: Any])
        #expect(timing["last_phase"] as? String == "ax_actor_wait:transport.get_state")
        let waited = try #require(timing["ax_actor_holder_at_wait"] as? [String: Any])
        #expect(waited["operation"] as? String == "mixer.read_mixer_states")
        let now = try #require(timing["ax_actor_holder_now"] as? [String: Any])
        #expect(now["operation"] as? String == "mixer.read_mixer_states")
        #expect(try #require(now["in_progress"] as? Bool))
    }

    /// The 3.20.1 retest's timeout reply read `logic_cpu_percent: 102.9` and told the reporter to
    /// close a Browser that was not open; the CPU was the server's own reads. A timeout whose timeline
    /// shows the poller holding the channel names that first, and the CPU without the Browser.
    @Test("a timeout the poller caused names the poller first and no Browser")
    func measuredCauseComesFirst() async throws {
        let mixerEntered = Flag()
        let channel = AccessibilityChannel(runtime: makeRuntime(mixerStates: { _ in
            mixerEntered.set()
            Thread.sleep(forTimeInterval: 0.2837)
            return (nil, false)
        }))
        let poller = Task {
            await AXActorOccupancy.$owner.withValue("poller") {
                _ = await channel.readMixerStates(stoppingWhen: { false })
            }
        }
        while !mixerEntered.isSet { try await Task.sleep(nanoseconds: 1_000_000) }

        let result = try await LogicProServer.runResourceReadWithDeadline(
            uri: "logic://transport/state", deadlineOverride: 0.12,
            livenessProbe: { LogicLiveness(windowOnScreen: true, cpuPercent: 102.9) }
        ) {
            _ = await channel.execute(operation: "transport.get_state", params: [:])
            return ReadResource.Result(contents: [])
        }
        await poller.value

        let text = try #require(result.contents.first?.text)
        let body = try #require(sharedJSONObject(text))
        let causes = try #require(body["likely_causes"] as? [String])
        let first = try #require(causes.first)
        #expect(first.contains("poller"))
        #expect(first.contains("mixer.read_mixer_states"))
        #expect(!causes.contains { $0.contains("Browser") })
        // The CPU reading stays, after the measured cause.
        #expect(causes.count == 2)
        let cpuCause = try #require(causes.last)
        #expect(cpuCause.contains("102.9"))
    }

    @Test("a timeout the timeline cannot attribute keeps the CPU cause with the Browser hint")
    func unattributedTimeoutKeepsBrowserHint() throws {
        let timeline = ReadTimeline(startNs: 0)
        timeline.record("read_start", atNs: 0)
        timeline.record("work_started", atNs: 100_000)
        let result = LogicProServer.resourceReadTimeoutResult(
            uri: "logic://transport/state", seconds: 25,
            liveness: LogicLiveness(windowOnScreen: true, cpuPercent: 102.9),
            timing: timeline.snapshot(nowNs: 25_000_000_000)
        )
        let text = try #require(result.contents.first?.text)
        let body = try #require(sharedJSONObject(text))
        #expect(body["likely_causes"] as? [String] == [LogicLivenessProbe.saturatedMessage])
    }

    @Test("a timeout inside a phase names the phase and how long it ran, before the off-Space cause")
    func phaseCauseComesBeforeOffSpace() throws {
        let ms: UInt64 = 1_000_000
        let timeline = ReadTimeline(startNs: 0)
        timeline.record("read_start", atNs: 0)
        timeline.record("work_started", atNs: 1 * ms)
        timeline.record("control_bar_census", atNs: 5 * ms)
        let result = LogicProServer.resourceReadTimeoutResult(
            uri: "logic://transport/state", seconds: 25,
            liveness: LogicLiveness(windowOnScreen: false, cpuPercent: 12),
            timing: timeline.snapshot(nowNs: 25_005 * ms)
        )
        let text = try #require(result.contents.first?.text)
        let body = try #require(sharedJSONObject(text))
        let causes = try #require(body["likely_causes"] as? [String])
        #expect(causes.count == 2)
        let phaseCause = try #require(causes.first)
        #expect(phaseCause.contains("control_bar_census"))
        #expect(phaseCause.contains("25000"))
        #expect(causes.last == LogicLivenessProbe.windowOffSpaceMessage)
    }

    @Test("the measured en-US wait is attributed to the poller's Mixer read")
    func measuredWaitAttribution() throws {
        let ms: UInt64 = 1_000_000
        let holdStart: UInt64 = 1_000_000 * ms
        let readStart = holdStart + 1_569_300_000          // 2837 - 1267.7 ms into the holding
        let occupancy = AXActorOccupancy()
        let token = AXActorOccupancy.$owner.withValue("poller") {
            occupancy.enter("mixer.read_mixer_states", nowNs: holdStart)
        }
        let timeline = ReadTimeline(startNs: readStart)
        timeline.record("transport_read_route", atNs: readStart)
        timeline.noteWaiting(behind: occupancy.current(), on: occupancy)
        timeline.record("ax_actor_wait:transport.get_state", atNs: readStart + 600_000)
        occupancy.exit(token, nowNs: holdStart + 2837 * ms)
        timeline.record("ax_actor_acquired:transport.get_state", atNs: readStart + 1_267_700_000)
        let snap = timeline.snapshot(nowNs: readStart + 1_631_500_000)

        #expect(snap["elapsed_ms"] as? Double == 1631.5)
        let phases = try #require(snap["phases"] as? [[Any]])
        #expect(phases.map { $0[0] as? String } == [
            "transport_read_route", "ax_actor_wait:transport.get_state", "ax_actor_acquired:transport.get_state",
        ])
        #expect(phases.last?[1] as? Double == 1267.7)
        let waited = try #require(snap["ax_actor_holder_at_wait"] as? [String: Any])
        #expect(waited["owner"] as? String == "poller")
        #expect(waited["operation"] as? String == "mixer.read_mixer_states")
        #expect(waited["started_at_ms"] as? Double == -1569.3)
        #expect(snap["ax_actor_holder_now"] == nil)
        let recent = try #require(snap["ax_actor_recent"] as? [[String: Any]])
        #expect(recent.count == 1)
        #expect(recent.first?["held_ms"] as? Double == 2837)
    }

    @Test("a walk counts its steps and its slowest gap")
    func walkCounters() throws {
        let timeline = ReadTimeline(startNs: 0)
        for at: UInt64 in [10_000_000, 12_000_000, 112_000_000, 113_000_000] {
            timeline.countStep("control_bar_census", atNs: at)
        }
        let walks = try #require(timeline.snapshot(nowNs: 200_000_000)["ax_walks"] as? [String: [String: Any]])
        #expect(walks["control_bar_census"]?["steps"] as? Int == 4)
        #expect(walks["control_bar_census"]?["max_gap_ms"] as? Double == 100)
        #expect(timeline.logLine(uri: "logic://transport/state", outcome: "ok")
            .contains("walk=control_bar_census:steps=4,max_gap_ms=100"))
    }

    @Test("a read with no timeline records nothing, and events past the bound are only counted")
    func boundedAndInert() throws {
        ReadTimeline.mark("outside")       // no recorder: no-op
        ReadTimeline.tick("outside")
        let timeline = ReadTimeline(startNs: 0)
        for i in 0..<(ReadTimeline.maxEvents + 5) { timeline.record("p\(i)", atNs: UInt64(i)) }
        let snap = timeline.snapshot(nowNs: 1_000)
        #expect((snap["phases"] as? [[Any]])?.count == ReadTimeline.maxEvents)
        #expect(snap["phases_dropped"] as? Int == 5)
    }

    @Test("only work under the poller's label is attributed to the poller")
    func ownerLabel() {
        let occupancy = AXActorOccupancy()
        let request = occupancy.enter("transport.get_state")
        #expect(occupancy.current()?.owner == "request")
        let poller = AXActorOccupancy.$owner.withValue("poller") { occupancy.enter("track.read_track_states") }
        #expect(occupancy.current()?.owner == "poller")
        #expect(occupancy.current()?.operation == "track.read_track_states")
        occupancy.exit(poller)
        #expect(occupancy.current()?.operation == "transport.get_state")
        occupancy.exit(request)
        #expect(occupancy.current() == nil)
    }

    @Test("a successful transport read carries its timeline")
    func successfulReadCarriesTimeline() async throws {
        let cache = StateCache()
        let router = ChannelRouter()
        await router.register(TransportStub())
        let result = try await LogicProServer.runResourceReadWithDeadline(
            uri: "logic://transport/state", deadlineOverride: 5
        ) {
            try await ResourceHandlers.read(uri: "logic://transport/state", cache: cache, router: router)
        }
        let text = try #require(result.contents.first?.text)
        let body = try #require(sharedJSONObject(text))
        #expect(body["source"] as? String == "ax_live")
        let timing = try #require(body["read_timing"] as? [String: Any])
        let names = try #require(timing["phases"] as? [[Any]]).compactMap { $0[0] as? String }
        #expect(names == [
            "read_start", "work_started", "transport_read_route", "transport_live_read",
            "observed_tempo_route", "observed_tempo_done", "response_encode",
        ])
        #expect(timing["last_phase"] as? String == "response_encode")
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

private actor TransportStub: Channel {
    nonisolated let id: ChannelID = .accessibility
    func start() async throws {}
    func stop() async {}
    func healthCheck() async -> ChannelHealth { .healthy(detail: "hermetic transport read") }
    func execute(operation: String, params _: [String: String]) async -> ChannelResult {
        guard operation == "transport.get_state" else { return .error("not read in this test") }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var state = TransportState()
        state.lastUpdated = Date()
        guard let data = try? encoder.encode(state), let json = String(data: data, encoding: .utf8) else {
            return .error("encode")
        }
        return .success(json)
    }
}

private func makeRuntime(
    mixerStates: @escaping @Sendable (@escaping @Sendable () -> Bool) -> (states: [ChannelStripState]?, yielded: Bool)
) -> AccessibilityChannel.Runtime {
    AccessibilityChannel.Runtime(
        isTrusted: { true },
        isLogicProRunning: { true },
        appRoot: { nil },
        transportState: { .success("{}") },
        toggleTransportButton: { _ in .success("{}") },
        setTempo: { _ in .success("{}") },
        setCycleRange: { _ in .success("{}") },
        tracks: { .success("[]") },
        trackStates: { nil },
        selectedTrack: { .success("{}") },
        selectTrack: { _ in .success("{}") },
        setTrackToggle: { _, _ in .success("{}") },
        renameTrack: { _ in .success("{}") },
        mixerState: { .success("{}") },
        mixerStates: mixerStates,
        channelStrip: { _ in .success("{}") },
        setMixerValue: { _, _ in .success("{}") },
        projectInfo: { .success("{}") }
    )
}
