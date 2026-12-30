@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #1565 (3.20.1 retest): a `logic://transport/state` read that times out must say which phase it
/// was in and what ran on `AccessibilityChannel` during its wait, so the reporter's read-only retest
/// names the slow phase instead of only "25 seconds passed".
///
/// Measured values come from docs/observations/2026-12-01-issue-1565-first-read-phase-timing-en-US.json
/// (Logic Pro 13.0 (7801), en-US, a 39-track project, the instrumented build): the poller's
/// `mixer.read_mixer_states` held the channel 2837 ms, and a transport read that arrived 1569.3 ms
/// into that holding acquired the channel at 1267.7 ms and finished at 1631.5 ms.
@Suite("#1565 transport read phase timing", .serialized)
struct Issue1565ReadPhaseTimingTests {
    private static let ms: UInt64 = 1_000_000

    /// #971: the limit counts from the entry, holds for every deadline check inside, ends with the
    /// holding, and never moves an earlier deadline later.
    @Test("an operation holds the actor no longer than its own deadline", arguments: [900.0, 0.0])
    func theHoldIsBoundedByTheOperation(outer: Double) async {
        let seen = Seen()
        let channel = AccessibilityChannel(runtime: makeRuntime(mixerStates: { _ in (nil, false) }, tracks: {
            seen.record(AXHelpers.requestDeadlineReached)
            Thread.sleep(forTimeInterval: 0.08)
            seen.record(AXHelpers.requestDeadlineReached)
            return .success("[]")
        }))
        let end = ContinuousClock.now.advanced(by: .seconds(outer))
        let context = OperationTraceContext(mutationGateAcquired: true, deadline: end, actorHoldSeconds: 0.04)
        await OperationTraceContext.$current.withValue(context) {
            _ = await channel.execute(operation: "track.get_tracks", params: [:])
        }
        #expect(seen.values == [outer == 0, true])
        #expect(context.deadline == end)
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Bool] = []
        func record(_ value: Bool) { lock.withLock { stored.append(value) } }
        var values: [Bool] { lock.withLock { stored } }
    }

    @Test("a timed-out read names the phase it reached and the operation running during its wait")
    func timedOutReadNamesPhaseAndHolder() async throws {
        let mixerEntered = Flag()
        // A holding that outlasts the deadline by a wide margin, so a loaded machine cannot let it
        // end before the deadline fires.
        let channel = AccessibilityChannel(runtime: makeRuntime(mixerStates: { _ in
            mixerEntered.set()
            Thread.sleep(forTimeInterval: 0.9)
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

        let body = try #require(sharedJSONObject(try requireText(result)))
        #expect(body["error"] as? String == "operation_timeout")
        let timing = try #require(body["read_timing"] as? [String: Any])
        #expect(timing["last_phase"] as? String == "ax_actor_wait:transport.get_state")
        let wait = try #require((timing["ax_waits"] as? [[String: Any]])?.first)
        #expect(wait["operation"] as? String == "transport.get_state")
        #expect(!(try #require(wait["acquired"] as? Bool)))
        let blocker = try #require((wait["blockers"] as? [[String: Any]])?.first)
        #expect(blocker["operation"] as? String == "mixer.read_mixer_states")
        #expect(!(try #require(blocker["completed"] as? Bool)))
    }

    /// R1565-01: two waits in one read, each blamed only on what ran during IT. The Mixer read
    /// finishes before the tempo wait begins and must not be named for it; the track read an
    /// explicit refresh is running must not be called the background poller.
    @Test("two waits are attributed separately, by operation, duration and completion")
    func twoWaitsAttributedSeparately() async throws {
        let mixerEntered = Flag()
        let trackEntered = Flag()
        let channel = AccessibilityChannel(runtime: makeRuntime(
            mixerStates: { _ in
                mixerEntered.set()
                Thread.sleep(forTimeInterval: 0.03)
                return (nil, false)
            },
            trackStatesStopping: { _ in
                trackEntered.set()
                Thread.sleep(forTimeInterval: 1.5)
                return (nil, false)
            }))
        let poller = Task {
            await AXActorOccupancy.$owner.withValue("poller") {
                _ = await channel.readMixerStates(stoppingWhen: { false })
            }
        }
        while !mixerEntered.isSet { try await Task.sleep(nanoseconds: 1_000_000) }
        let refresh = RefreshHandle()

        let result = try await LogicProServer.runResourceReadWithDeadline(
            uri: "logic://transport/state", deadlineOverride: 0.6
        ) {
            _ = await channel.execute(operation: "transport.get_state", params: [:])
            refresh.task = Task {
                await AXActorOccupancy.$owner.withValue("refresh") {
                    _ = await channel.readTrackStates(stoppingWhen: { false })
                }
            }
            while !trackEntered.isSet { try? await Task.sleep(nanoseconds: 1_000_000) }
            _ = await channel.execute(operation: "transport.get_tempo", params: [:])
            return ReadResource.Result(contents: [])
        }
        await poller.value
        await refresh.task?.value

        let body = try #require(sharedJSONObject(try requireText(result)))
        let timing = try #require(body["read_timing"] as? [String: Any])
        let waits = try #require(timing["ax_waits"] as? [[String: Any]])
        #expect(waits.count == 2)
        let state = try #require(waits.first)
        let tempo = try #require(waits.last)

        #expect(state["operation"] as? String == "transport.get_state")
        #expect(try #require(state["acquired"] as? Bool))
        let stateBlockers = try #require(state["blockers"] as? [[String: Any]])
        #expect(stateBlockers.map { $0["operation"] as? String } == ["mixer.read_mixer_states"])
        let mixer = try #require(stateBlockers.first)
        #expect(mixer["owner"] as? String == "poller")
        #expect(try #require(mixer["completed"] as? Bool))
        let mixerOverlap = try #require(mixer["overlap_ms"] as? Double)
        let stateWaited = try #require(state["waited_ms"] as? Double)
        #expect(mixerOverlap <= stateWaited && mixerOverlap > 0)

        #expect(tempo["operation"] as? String == "transport.get_tempo")
        #expect(!(try #require(tempo["acquired"] as? Bool)))
        let tempoBlockers = try #require(tempo["blockers"] as? [[String: Any]])
        #expect(tempoBlockers.map { $0["operation"] as? String } == ["track.read_track_states"])
        let track = try #require(tempoBlockers.first)
        #expect(track["owner"] as? String == "refresh")
        #expect(!(try #require(track["completed"] as? Bool)))
        let trackOverlap = try #require(track["overlap_ms"] as? Double)
        let tempoWaited = try #require(tempo["waited_ms"] as? Double)
        #expect(trackOverlap <= tempoWaited && trackOverlap > 0)

        let cause = try #require((body["likely_causes"] as? [String])?.first)
        #expect(cause.contains("transport.get_tempo"))
        #expect(cause.contains("an explicit cache refresh's track.read_track_states"))
        #expect(cause.contains("still running at the deadline"))
        #expect(!cause.contains("mixer"))
    }

    /// R1565-01: an operation that awaits inside the actor is suspended while another runs, and
    /// the wait is blamed on what ran, not on the suspended one.
    @Test("a suspended operation is not named for a wait another operation filled")
    func suspendedOperationNotBlamed() async throws {
        let selectEntered = Flag()
        let mixerEntered = Flag()
        let channel = AccessibilityChannel(runtime: makeRuntime(
            mixerStates: { _ in
                mixerEntered.set()
                Thread.sleep(forTimeInterval: 0.9)
                return (nil, false)
            },
            selectTrack: { _ in
                selectEntered.set()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                return .success("{}")
            }))
        let select = Task { _ = await channel.execute(operation: "track.select", params: [:]) }
        while !selectEntered.isSet { try await Task.sleep(nanoseconds: 1_000_000) }
        let poller = Task {
            await AXActorOccupancy.$owner.withValue("poller") {
                _ = await channel.readMixerStates(stoppingWhen: { false })
            }
        }
        while !mixerEntered.isSet { try await Task.sleep(nanoseconds: 1_000_000) }

        let result = try await LogicProServer.runResourceReadWithDeadline(
            uri: "logic://transport/state", deadlineOverride: 0.12
        ) {
            _ = await channel.execute(operation: "transport.get_state", params: [:])
            return ReadResource.Result(contents: [])
        }
        await poller.value
        await select.value

        let body = try #require(sharedJSONObject(try requireText(result)))
        let timing = try #require(body["read_timing"] as? [String: Any])
        let wait = try #require((timing["ax_waits"] as? [[String: Any]])?.first)
        let blockers = try #require(wait["blockers"] as? [[String: Any]])
        #expect(blockers.map { $0["operation"] as? String } == ["mixer.read_mixer_states"])
        let suspended = try #require(wait["suspended"] as? [[String: Any]])
        #expect(suspended.map { $0["operation"] as? String } == ["track.select"])
        let cause = try #require((body["likely_causes"] as? [String])?.first)
        #expect(cause.contains("ran on it"))
        #expect(cause.contains("mixer.read_mixer_states"))
    }

    /// R1565-01 (round 2): an operation suspended across `await` inside the actor is not credited.
    /// A Mixer read runs 20 ms of an 80 ms tempo wait while `track.select` is suspended; the Mixer
    /// gets 20 ms, `track.select` nothing, and the other 60 ms are reported as unattributed.
    @Test("a suspended operation gets no share of a wait; only observed running time is credited")
    func suspendedOperationGetsNoShare() throws {
        let ms = Self.ms
        let occupancy = AXActorOccupancy()
        let select = occupancy.enter("track.select", nowNs: 1_000 * ms)
        let timeline = ReadTimeline(startNs: 1_090 * ms)
        let wait = timeline.beginWait("transport.get_tempo", on: occupancy, atNs: 1_100 * ms)
        let mixer = AXActorOccupancy.$owner.withValue("poller") {
            occupancy.enter("mixer.read_mixer_states", nowNs: 1_100 * ms)
        }
        occupancy.exit(mixer, nowNs: 1_120 * ms)
        let snap = timeline.snapshot(cutoffNs: 1_180 * ms)
        occupancy.exit(select, nowNs: 1_400 * ms)
        _ = wait
        let row = try #require((snap["ax_waits"] as? [[String: Any]])?.first)
        #expect(row["waited_ms"] as? Double == 80)
        let blockers = try #require(row["blockers"] as? [[String: Any]])
        #expect(blockers.map { $0["operation"] as? String } == ["mixer.read_mixer_states"])
        #expect(blockers.first?["overlap_ms"] as? Double == 20)
        #expect(row["unattributed_ms"] as? Double == 60)
        let suspended = try #require(row["suspended"] as? [[String: Any]])
        #expect(suspended.map { $0["operation"] as? String } == ["track.select"])
        let cause = try #require(ReadTimeline.measuredCause(snap))
        #expect(cause.contains("mixer.read_mixer_states ran on it for 20 ms"))
        #expect(cause.contains("60 ms of the wait were not observed running any operation"))
    }

    /// R1565-02 (round 2): holdings that complete after a fixed cutoff cannot change what the
    /// snapshot at that cutoff says, however many of them there are.
    @Test("completions after a fixed cutoff do not change the snapshot at that cutoff")
    func completionsAfterCutoffDoNotChangeSnapshot() throws {
        let ms = Self.ms
        let occupancy = AXActorOccupancy()
        let timeline = ReadTimeline(startNs: 1_000 * ms)
        let wait = timeline.beginWait("transport.get_state", on: occupancy, atNs: 1_010 * ms)
        let mixer = AXActorOccupancy.$owner.withValue("poller") {
            occupancy.enter("mixer.read_mixer_states", nowNs: 1_005 * ms)
        }
        occupancy.exit(mixer, nowNs: 1_050 * ms)
        let cutoff = 1_060 * ms
        func blockerCount() throws -> Int {
            let row = try #require((timeline.snapshot(cutoffNs: cutoff)["ax_waits"] as? [[String: Any]])?.first)
            return try #require(row["blockers"] as? [[String: Any]]).count
        }
        let before = try blockerCount()
        for index in 0..<64 {
            let id = occupancy.enter("nav.get_markers", nowNs: cutoff + UInt64(index * 2 + 1) * ms)
            occupancy.exit(id, nowNs: cutoff + UInt64(index * 2 + 2) * ms)
        }
        _ = wait
        #expect(before == 1)
        #expect(try blockerCount() == before)
    }

    /// R1565-02: the deadline snapshot is taken once, before the liveness probe, and both the
    /// reply and the stderr line report it, even when the read moves to a new phase meanwhile.
    @Test("the reply and the log line describe the same deadline snapshot")
    func replyAndLogShareOneSnapshot() async throws {
        let log = LogCapture()
        defer { log.restore() }
        let result = try await LogicProServer.runResourceReadWithDeadline(
            uri: "logic://transport/state", deadlineOverride: 0.1,
            livenessProbe: {
                Thread.sleep(forTimeInterval: 0.8)
                return LogicLiveness(windowOnScreen: true, cpuPercent: 10)
            }
        ) {
            ReadTimeline.mark("phase_before_deadline")
            try? await Task.sleep(nanoseconds: 400_000_000)
            ReadTimeline.mark("phase_during_probe")
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            return ReadResource.Result(contents: [])
        }
        let body = try #require(sharedJSONObject(try requireText(result)))
        let timing = try #require(body["read_timing"] as? [String: Any])
        #expect(timing["last_phase"] as? String == "phase_before_deadline")
        let lines = log.lines.filter { $0.contains("read_timing") && $0.contains("outcome=timeout") }
        let line = try #require(lines.first)
        #expect(line.contains("phase_before_deadline"))
        #expect(!line.contains("phase_during_probe"))
    }

    /// R1565-02: an operation that enters after the cutoff is not in the snapshot, and nothing
    /// computed across the cutoff underflows.
    @Test("a holder entering just after the cutoff is excluded and no duration underflows")
    func holderAfterCutoffExcluded() throws {
        let ms = Self.ms
        let occupancy = AXActorOccupancy()
        let timeline = ReadTimeline(startNs: 1_000 * ms)
        timeline.record("read_start", atNs: 1_000 * ms)
        let wait = timeline.beginWait("transport.get_state", on: occupancy, atNs: 1_010 * ms)
        let cutoff = 1_100 * ms
        _ = AXActorOccupancy.$owner.withValue("poller") {
            occupancy.enter("mixer.read_mixer_states", nowNs: cutoff + 1)
        }
        let snap = timeline.snapshot(cutoffNs: cutoff)
        let row = try #require((snap["ax_waits"] as? [[String: Any]])?.first)
        #expect(row["waited_ms"] as? Double == 90)
        let blockers = try #require(row["blockers"] as? [[String: Any]])
        #expect(blockers.isEmpty)
        _ = wait
        // Durations clamp at zero: a phase recorded after the cutoff is not reported, and an
        // offset before the read's start is negative, not a wrapped unsigned number.
        timeline.record("late", atNs: cutoff + 5 * ms)
        let again = timeline.snapshot(cutoffNs: cutoff)
        #expect((again["phases"] as? [[Any]])?.compactMap { $0[0] as? String } == ["read_start", "ax_actor_wait:transport.get_state"])
        #expect(ReadTimeline.ms(from: cutoff + 1, to: cutoff) == 0)
        #expect(ReadTimeline.offsetMs(990 * ms, from: 1_000 * ms) == -10)
    }

    @Test("the measured en-US wait is attributed to the poller's Mixer read")
    func measuredWaitAttribution() throws {
        let ms = Self.ms
        let holdStart: UInt64 = 1_000_000 * ms
        let readStart = holdStart + 1_569_300_000          // 2837 - 1267.7 ms into the holding
        let occupancy = AXActorOccupancy()
        let token = AXActorOccupancy.$owner.withValue("poller") {
            occupancy.enter("mixer.read_mixer_states", nowNs: holdStart)
        }
        let timeline = ReadTimeline(startNs: readStart)
        timeline.record("transport_read_route", atNs: readStart)
        let wait = timeline.beginWait("transport.get_state", on: occupancy, atNs: readStart + 600_000)
        occupancy.exit(token, nowNs: holdStart + 2837 * ms)
        timeline.acquired(wait, atNs: readStart + 1_267_700_000)
        let snap = timeline.snapshot(cutoffNs: readStart + 1_631_500_000)

        #expect(snap["elapsed_ms"] as? Double == 1631.5)
        let phases = try #require(snap["phases"] as? [[Any]])
        #expect(phases.map { $0[0] as? String } == [
            "transport_read_route", "ax_actor_wait:transport.get_state", "ax_actor_acquired:transport.get_state",
        ])
        #expect(phases.last?[1] as? Double == 1267.7)
        let row = try #require((snap["ax_waits"] as? [[String: Any]])?.first)
        #expect(row["waited_ms"] as? Double == 1267.1)
        #expect(try #require(row["acquired"] as? Bool))
        let blocker = try #require((row["blockers"] as? [[String: Any]])?.first)
        #expect(blocker["owner"] as? String == "poller")
        #expect(blocker["operation"] as? String == "mixer.read_mixer_states")
        #expect(blocker["overlap_ms"] as? Double == 1267.1)
        #expect(blocker["held_ms"] as? Double == 2837)
        #expect(blocker["started_at_ms"] as? Double == -1569.3)
        #expect(try #require(blocker["completed"] as? Bool))
        #expect(row["unattributed_ms"] as? Double == 0)
    }

    /// R1565-03: two traversals (state, then tempo) with a wait between them: each pass reports
    /// only its own gaps. Uses the real control-bar census.
    @Test("each census pass counts only its own gaps, through the real reader")
    func censusPassesThroughRealReader() throws {
        let f = CensusFixture()
        let runtime = f.batchedRuntime(failing: false)
        let timeline = ReadTimeline()
        try ReadTimeline.$current.withValue(timeline) {
            #expect(AXLogicProElements.getControlBar(in: f.window, runtime: runtime) != nil)
            Thread.sleep(forTimeInterval: 0.15)
            #expect(AXLogicProElements.getControlBar(in: f.window, runtime: runtime) != nil)
            let walks = try #require(timeline.snapshot()["ax_walks"] as? [[String: Any]])
            #expect(walks.count == 2)
            for walk in walks {
                let gap = try #require(walk["max_gap_ms"] as? Double)
                let duration = try #require(walk["duration_ms"] as? Double)
                #expect(gap < 100, "a pass charged the 150 ms between passes to itself")
                #expect(gap <= duration)
                #expect(try #require(walk["steps"] as? Int) > 0)
            }
        }
    }

    @Test("a failed batched census and its scalar retry are two passes")
    func batchedThenScalarAreTwoPasses() throws {
        let f = CensusFixture()
        let failingBatch = f.batchedRuntime(failing: true)
        let timeline = ReadTimeline()
        try ReadTimeline.$current.withValue(timeline) {
            #expect(AXLogicProElements.getControlBar(in: f.window, runtime: failingBatch) != nil)
            let walks = try #require(timeline.snapshot()["ax_walks"] as? [[String: Any]])
            #expect(walks.compactMap { $0["name"] as? String } == [
                "control_bar_census.batched", "control_bar_census.scalar",
            ])
            let states: [String] = walks.map { walk in
                guard let done = walk["completed"] as? Bool else { return "open" }
                return done ? "completed" : "incomplete"
            }
            #expect(states == ["incomplete", "completed"])
        }
    }

    @Test("a pass counts its steps and its slowest gap, and the log names every pass")
    func walkCounters() throws {
        let ms = Self.ms
        let timeline = ReadTimeline(startNs: 0)
        let first = timeline.beginWalk("control_bar_census.batched", atNs: 10 * ms)
        for at: UInt64 in [12, 13, 113, 114] { timeline.countStep(atNs: at * ms) }
        timeline.endWalk(first, completed: true, atNs: 115 * ms)
        let second = timeline.beginWalk("control_bar_census.batched", atNs: 400 * ms)
        timeline.countStep(atNs: 401 * ms)
        timeline.endWalk(second, completed: true, atNs: 402 * ms)
        let snap = timeline.snapshot(cutoffNs: 500 * ms)
        let walks = try #require(snap["ax_walks"] as? [[String: Any]])
        #expect(walks.compactMap { $0["steps"] as? Int } == [4, 1])
        #expect(walks.compactMap { $0["max_gap_ms"] as? Double } == [100, 1])
        #expect(walks.compactMap { $0["duration_ms"] as? Double } == [105, 2])
        let line = ReadTimeline.logLine(route: "logic://transport/state", outcome: "ok", snapshot: snap)
        #expect(line.contains("walk=control_bar_census.batched:steps=4,duration_ms=105.0,max_gap_ms=100.0"))
        #expect(line.contains("walk=control_bar_census.batched:steps=1,duration_ms=2.0,max_gap_ms=1.0"))
    }

    /// R1565-04: a resource query can carry a prompt or a search the caller typed. The default
    /// log level must not receive it.
    @Test("a query string never reaches the stderr log")
    func queryStringStaysOutOfLogs() async throws {
        let log = LogCapture()
        defer { log.restore() }
        let secret = "SECRET-1565-PROMPT-TEXT"
        _ = try await LogicProServer.runResourceReadWithDeadline(
            uri: "logic://workflows/plan?prompt=\(secret)", deadlineOverride: 5
        ) { ReadResource.Result(contents: []) }
        _ = try await LogicProServer.runResourceReadWithDeadline(
            uri: "logic://library/search?query=\(secret)#\(secret)", deadlineOverride: 0.05
        ) {
            try? await Task.sleep(nanoseconds: 300_000_000)
            return ReadResource.Result(contents: [])
        }
        let lines = log.lines
        #expect(!lines.isEmpty)
        #expect(!lines.contains { $0.contains(secret) })
        #expect(lines.contains { $0.contains("route=logic://workflows/plan ") })
        #expect(lines.contains { $0.contains("route=logic://library/search ") })
    }

    /// R1565-01: an explicit refresh is not the background poller.
    @Test("only the background loop's cycle is labelled poller; refreshNow is labelled refresh")
    func refreshIsNotBackgroundPoller() async throws {
        let owners = OwnerLog()
        let channel = AccessibilityChannel(runtime: makeRuntime(
            mixerStates: { _ in (nil, false) },
            trackStatesStopping: { _ in
                owners.append(AXActorOccupancy.owner)
                return ([TrackState(id: 0, name: "Fixture", type: .audio)], false)
            }))
        let poller = StatePoller(
            axChannel: channel, cache: StateCache(),
            runtime: .init(hasVisibleWindow: { true }, sleep: { _ in try await Task.sleep(for: .seconds(3600)) }))
        _ = await poller.refreshNow()
        #expect(owners.values == ["refresh"])
        await poller.start()
        let deadline = ContinuousClock.now + .seconds(10)
        while owners.values.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        await poller.stop()
        #expect(owners.values.prefix(2) == ["refresh", "poller"])
    }

    /// The 3.20.1 retest's timeout reply read `logic_cpu_percent: 102.9` and told the reporter to
    /// close a Browser that was not open; the CPU was the server's own reads. A timeout whose timeline
    /// shows the poller holding the channel names that first, and the CPU without the Browser.
    @Test("a timeout the poller caused names the poller first and no Browser")
    func measuredCauseComesFirst() async throws {
        let mixerEntered = Flag()
        let channel = AccessibilityChannel(runtime: makeRuntime(mixerStates: { _ in
            mixerEntered.set()
            Thread.sleep(forTimeInterval: 0.9)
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
            livenessProbe: { LogicLiveness(windowOnScreen: true, cpuPercent: 102.9) },
            cpuObserver: ScriptedCPUSampler.observer(before: 102.9, atDeadline: 102.9)
        ) {
            _ = await channel.execute(operation: "transport.get_state", params: [:])
            return ReadResource.Result(contents: [])
        }
        await poller.value

        let body = try #require(sharedJSONObject(try requireText(result)))
        let causes = try #require(body["likely_causes"] as? [String])
        let first = try #require(causes.first)
        #expect(first.contains("the background poller's mixer.read_mixer_states"))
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
            timing: timeline.snapshot(cutoffNs: 25_000_000_000)
        )
        let body = try #require(sharedJSONObject(try requireText(result)))
        #expect(body["likely_causes"] as? [String] == [LogicLivenessProbe.saturatedMessage])
    }

    @Test("a timeout inside a phase names the phase and how long it ran, before the off-Space cause")
    func phaseCauseComesBeforeOffSpace() throws {
        let ms = Self.ms
        let timeline = ReadTimeline(startNs: 0)
        timeline.record("read_start", atNs: 0)
        timeline.record("work_started", atNs: 1 * ms)
        timeline.record("control_bar_census", atNs: 5 * ms)
        let result = LogicProServer.resourceReadTimeoutResult(
            uri: "logic://transport/state", seconds: 25,
            liveness: LogicLiveness(windowOnScreen: false, cpuPercent: 12),
            timing: timeline.snapshot(cutoffNs: 25_005 * ms)
        )
        let body = try #require(sharedJSONObject(try requireText(result)))
        let causes = try #require(body["likely_causes"] as? [String])
        #expect(causes.count == 2)
        let phaseCause = try #require(causes.first)
        #expect(phaseCause.contains("control_bar_census"))
        #expect(phaseCause.contains("25000"))
        #expect(causes.last == LogicLivenessProbe.windowOffSpaceMessage)
    }

    @Test("a read with no timeline records nothing, and events past the bound are only counted")
    func boundedAndInert() throws {
        ReadTimeline.mark("outside")       // no recorder: no-op
        ReadTimeline.tick()
        #expect(ReadTimeline.beginWalk("outside") == nil)
        let timeline = ReadTimeline(startNs: 0)
        for i in 0..<(ReadTimeline.maxEvents + 5) { timeline.record("p\(i)", atNs: UInt64(i)) }
        let snap = timeline.snapshot(cutoffNs: 1_000)
        #expect((snap["phases"] as? [[Any]])?.count == ReadTimeline.maxEvents)
        #expect(snap["phases_dropped"] as? Int == 5)
    }

    @Test("a holding records the label of the task that entered")
    func ownerLabel() {
        let occupancy = AXActorOccupancy()
        let request = occupancy.enter("transport.get_state", nowNs: 10)
        let poller = AXActorOccupancy.$owner.withValue("poller") {
            occupancy.enter("track.read_track_states", nowNs: 20)
        }
        occupancy.exit(poller, nowNs: 30)
        occupancy.exit(request, nowNs: 40)
        let holds = occupancy.holds(startedAtOrBefore: 100)
        #expect(holds.map(\.owner).sorted() == ["poller", "request"])
        #expect(holds.first { $0.operation == "track.read_track_states" }?.owner == "poller")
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
        let body = try #require(sharedJSONObject(try requireText(result)))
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

private func requireText(_ result: ReadResource.Result) throws -> String {
    try #require(result.contents.first?.text)
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

private final class RefreshHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Task<Void, Never>?
    var task: Task<Void, Never>? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class OwnerLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ owner: String) { lock.withLock { stored.append(owner) } }
    var values: [String] { lock.withLock { stored } }
}

/// Captures `Log` output at info level for one test and restores the previous sink and level.
private final class LogCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var captured: [String] = []
    private let previousOutput = Log.output
    private let previousLevel = Log.minLevel

    init() {
        Log.setLevel(.info)
        Log.output = { [self] line in lock.withLock { captured.append(line) } }
    }

    var lines: [String] { lock.withLock { captured } }

    func restore() {
        Log.output = previousOutput
        Log.setLevel(previousLevel)
    }
}

private struct CensusFixture {
    let builder = FakeAXRuntimeBuilder()
    let app: AXUIElement
    let window: AXUIElement

    init() {
        app = builder.element(156_900)
        window = builder.element(156_901)
        let bar = builder.element(156_902)
        builder.setRole(window, kAXWindowRole as String)
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setRole(bar, kAXGroupRole as String)
        builder.setAttribute(bar, kAXDescriptionAttribute as String, "Control Bar")
        var controls: [AXUIElement] = []
        for (offset, label) in ["Play", "Record"].enumerated() {
            let control = builder.element(156_910 + offset)
            builder.setRole(control, kAXCheckBoxRole as String)
            builder.setAttribute(control, kAXDescriptionAttribute as String, label)
            builder.setAttribute(control, kAXValueAttribute as String, 0)
            builder.setChildren(control, [])
            controls.append(control)
        }
        builder.setChildren(bar, controls)
        var rows: [AXUIElement] = []
        for index in 0..<10 {
            let row = builder.element(156_920 + index)
            builder.setRole(row, kAXGroupRole as String)
            builder.setChildren(row, [])
            rows.append(row)
        }
        builder.setChildren(window, [bar] + rows)
    }

    /// The production shape: a batched multiple-attribute reader beside the scalar reads. With
    /// `failing`, every batched read fails, which sends the census to its scalar retry.
    func batchedRuntime(failing: Bool) -> AXHelpers.Runtime {
        let base = builder.makeLogicRuntime(appElement: app,
            setAttributeHandler: { _, _, _ in false }, performActionHandler: { _, _ in false }).ax
        return AXHelpers.Runtime(axApp: base.axApp, attributeValue: base.attributeValue,
            attributeIsSettable: base.attributeIsSettable, setAttributeValue: base.setAttributeValue,
            children: base.children, performAction: base.performAction, childCount: base.childCount,
            childrenResult: base.childrenResult, attributeValueResult: base.attributeValueResult,
            attributeValuesResult: { node, attributes in
                if failing { return .failure(AXHelpers.AXStatusError(raw: AXError.cannotComplete.rawValue)) }
                return .success(attributes.map { attribute in
                    if attribute == kAXChildrenAttribute as String { return base.children(node) as NSArray }
                    return base.attributeValue(node, attribute) ?? NSNull()
                })
            })
    }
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

/// A channel whose every route is a double. `logicRuntime` is a fake with no Logic process, so an
/// operation that reads Logic through it (the tempo read) fails at once instead of touching a real
/// Logic on the test host.
private func makeRuntime(
    mixerStates: @escaping @Sendable (@escaping @Sendable () -> Bool) -> (states: [ChannelStripState]?, yielded: Bool),
    trackStatesStopping: (@Sendable (@escaping @Sendable () -> Bool) -> (states: [TrackState]?, yielded: Bool))? = nil,
    tracks: @escaping @Sendable () -> ChannelResult = { .success("[]") },
    selectTrack: @escaping @Sendable ([String: String]) async -> ChannelResult = { _ in .success("{}") }
) -> AccessibilityChannel.Runtime {
    AccessibilityChannel.Runtime(
        isTrusted: { true },
        isLogicProRunning: { true },
        appRoot: { nil },
        transportState: { .success("{}") },
        toggleTransportButton: { _ in .success("{}") },
        setTempo: { _ in .success("{}") },
        setCycleRange: { _ in .success("{}") },
        tracks: tracks,
        trackStates: { nil },
        trackStatesStopping: trackStatesStopping,
        selectedTrack: { .success("{}") },
        selectTrack: selectTrack,
        setTrackToggle: { _, _ in .success("{}") },
        renameTrack: { _ in .success("{}") },
        mixerState: { .success("{}") },
        mixerStates: mixerStates,
        channelStrip: { _ in .success("{}") },
        setMixerValue: { _, _ in .success("{}") },
        projectInfo: { .success("{}") },
        logicRuntime: FakeAXRuntimeBuilder().makeLogicRuntime(pid: nil)
    )
}
