import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #1565 review: a stale `logic://tracks` read wakes the guarded background loop instead of
/// running its own cycle. It never runs while text is being edited or a mutation holds the AX
/// surface, never queues a second cycle, and leaves nothing queued when its bound expires.
@Suite("#1565 passive tracks refresh", .serialized, .timeLimit(.minutes(1)))
struct Issue1565PassiveTracksRefreshTests {
    typealias Harness = Issue1079PollYieldsToTextEditingTests
    typealias Read = Issue1079PollYieldsToTextEditingTests.Read

    /// A real sleep that counts how often the loop has gone to sleep, i.e. finished a tick.
    private static func countingSleep(_ sleeps: Counter) -> @Sendable (UInt64) async throws -> Void {
        { ns in
            sleeps.bump()
            try await Task.sleep(nanoseconds: ns)
        }
    }

    /// Waits until `condition` holds, for at most 5000 steps of 1 ms (no clock is read), and
    /// records a failure naming `what` if it never does. Stops at once if the test is cancelled.
    @discardableResult
    private static func until(
        _ what: String, _ condition: @Sendable () async -> Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async -> Bool {
        for _ in 0..<5_000 {
            if await condition() { return true }
            if Task.isCancelled { break }
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        Issue.record("gave up waiting for \(what)", sourceLocation: sourceLocation)
        return false
    }

    @Test func closedMixerEndsWaitAfterAttempt() async {
        let log = Harness.ReadLog()
        let sleeps = Counter()
        let poller = Harness.makePoller(log: log, focus: { .notTextEditing },
            mixerState: { .error("closed") }, sleep: Self.countingSleep(sleeps))
        await poller.start()
        await Self.until("initial read", { sleeps.value >= 1 })
        let attempted = await poller.awaitPassiveTracksRefresh(section: .mixer, timeoutNs: 3_000_000_000)
        #expect(attempted)
        #expect(log.count(.mixer) == 2)
        await poller.stop()
    }

    @Test(arguments: [true, false])
    func mixerReadAlreadyInProgress(expires: Bool) async {
        let log = Harness.ReadLog()
        let entered = Flag()
        let release = DispatchSemaphore(value: 0)
        let sleeps = Counter()
        let poller = Harness.makePoller(log: log, focus: { .notTextEditing }, mixerState: {
            if !entered.isSet {
                entered.set()
                release.wait()
            }
            return .success("[]")
        }, sleep: Self.countingSleep(sleeps))
        await poller.start()
        guard await Self.until("Mixer walk", { entered.isSet }) else {
            release.signal()
            await poller.stop()
            return
        }
        if expires {
            let completed = await poller.awaitPassiveTracksRefresh(section: .mixer, timeoutNs: 100_000_000)
            #expect(!completed)
            release.signal()
        } else {
            let waiter = Task { await poller.awaitPassiveTracksRefresh(section: .mixer, timeoutNs: 6_000_000_000) }
            await Self.until("Mixer waiter", { await poller.passiveTracksWaiterCount == 1 })
            release.signal()
            #expect(await waiter.value)
        }
        await Self.until("sleep", { sleeps.value >= 1 })
        #expect(log.count(.mixer) == (expires ? 1 : 2))
        #expect(await poller.passiveTracksWaiterCount == 0)
        await poller.stop()
    }

    @Test(arguments: ["mixer", "mixer/0"])
    func staleProjectAndBothMixerResourcesWaitOnce(first: String) async throws {
        let cache = StateCache()
        let attempts = Counter()
        await cache.updateProject(ProjectInfo(name: "Song", lastUpdated: Date(timeIntervalSinceNow: -7)))
        for path in ["project/info", "project/info", first, "mixer", "mixer/0"] {
            _ = try await ResourceHandlers.read(uri: "logic://" + path, cache: cache, router: ChannelRouter(),
                populateColdTracks: {
                    attempts.bump()
                    await cache.updateProject(ProjectInfo(name: "Song", lastUpdated: Date()))
                }, populateColdMixer: {
                    attempts.bump()
                    await cache.updateChannelStrips([ChannelStripState(trackIndex: 0, levelDB: "-6.0")])
                })
        }
        #expect(attempts.value == 2)
    }

    @Test("a woken loop runs one guarded cycle and the read gets its track commit")
    func wakeRunsOneGuardedCycle() async {
        let log = Harness.ReadLog()
        let sleeps = Counter()
        let poller = Harness.makePoller(log: log, focus: { .notTextEditing }, sleep: Self.countingSleep(sleeps))
        await poller.start()
        guard await Self.until("the start-up cycle to end", { sleeps.value >= 1 }) else { await poller.stop(); return }
        let committed = await poller.awaitPassiveTracksRefresh(timeoutNs: 20_000_000_000)
        #expect(committed)
        #expect(log.count(.window) == 2, "expected the start-up cycle and one woken cycle")
        #expect(await poller.passiveTracksWaiterCount == 0)
        await poller.stop()
    }

    @Test("while a text field is being edited, a woken tick runs no cycle and the read times out")
    func textEditingBlocksTheRefresh() async {
        let log = Harness.ReadLog()
        let poller = Harness.makePoller(
            log: log, focus: { .textEditing(role: kAXTextFieldRole as String, byInsertionPoint: false) },
            sleep: Self.countingSleep(Counter())
        )
        await poller.start()
        guard await Self.until("the first gated tick", { log.count(.focus) >= 1 }) else { await poller.stop(); return }
        let committed = await poller.awaitPassiveTracksRefresh(timeoutNs: 300_000_000)
        #expect(!committed)
        #expect(log.count(.window) == 0, "a cycle ran while a text field held the focus")
        #expect(log.count(.tracks) == 0)
        #expect(await poller.passiveTracksWaiterCount == 0, "the expired waiter stayed queued")
        await poller.stop()
    }

    @Test("while a mutation holds the AX surface, a woken tick runs no cycle")
    func mutationBlocksTheRefresh() async {
        let log = Harness.ReadLog()
        let poller = Harness.makePoller(
            log: log, focus: { .notTextEditing }, mutationInFlight: true, sleep: Self.countingSleep(Counter())
        )
        await poller.start()
        let committed = await poller.awaitPassiveTracksRefresh(timeoutNs: 300_000_000)
        #expect(!committed)
        #expect(log.count(.window) == 0, "a cycle ran while a mutation held the surface")
        await poller.stop()
    }

    @Test("a read during a held cycle queues no second cycle and, once expired, leaves no work behind")
    func heldCycleQueuesNothing() async {
        let log = Harness.ReadLog()
        let entered = Flag()
        let sleeps = Counter()
        let release = DispatchSemaphore(value: 0)
        let poller = Harness.makePoller(
            log: log, focus: { .notTextEditing },
            projectInfo: { read in
                // The harness counts project reads from 1.
                if read == 1 { entered.set(); release.wait() }
                return .error("not under test")
            },
            sleep: Self.countingSleep(sleeps)
        )
        await poller.start()
        guard await Self.until("the start-up cycle to reach its project read", { entered.isSet }) else {
            release.signal(); await poller.stop(); return
        }

        let committed = await poller.awaitPassiveTracksRefresh(timeoutNs: 200_000_000)
        #expect(!committed, "the held cycle had not reached its track walk")
        #expect(await poller.passiveTracksWaiterCount == 0, "the expired waiter stayed queued")

        release.signal()
        await Self.until("the held cycle to end", { sleeps.value >= 1 })
        #expect(log.count(.window) == 1, "a second cycle was queued behind the held one")
        #expect(log.count(.project) == 1)
        await poller.stop()
        #expect(log.count(.window) == 1, "AX work started after the expired read")
    }

    /// Review (#1672): a finished sleep's cleanup must not end the next sleep. Three ticks whose
    /// sleeps simply expire run exactly three cycles.
    @Test("sleeps that expire on their own run one cycle per tick and no more")
    func expiringSleepsRunOneCyclePerTick() async {
        let log = Harness.ReadLog()
        let sleeps = Counter()
        let ended = Flag()
        let poller = Harness.makePoller(log: log, focus: { .notTextEditing }, sleep: { _ in
            sleeps.bump()
            if sleeps.value >= 3 { ended.set(); throw CancellationError() }
            await Task.yield()
        })
        await poller.start()
        await Self.until("the third sleep", { ended.isSet })
        await poller.stop()
        #expect(log.count(.window) == 3, "\(log.count(.window)) cycles ran in 3 ticks")
    }

    @Test("a wake, a stop and a restart leave no waiter and no hang")
    func wakeStopRestart() async {
        let log = Harness.ReadLog()
        let sleeps = Counter()
        let poller = Harness.makePoller(log: log, focus: { .notTextEditing }, sleep: Self.countingSleep(sleeps))
        await poller.start()
        guard await Self.until("the start-up cycle to end", { sleeps.value >= 1 }) else { await poller.stop(); return }
        #expect(await poller.awaitPassiveTracksRefresh(timeoutNs: 20_000_000_000))
        await poller.stop()
        await poller.start()
        guard await Self.until("the restarted loop to sleep", { sleeps.value >= 3 }) else { await poller.stop(); return }
        #expect(await poller.passiveTracksWaiterCount == 0)
        await poller.stop()
        #expect(log.count(.window) == 3, "start-up, woken and restarted cycles only")
    }

    /// Review (#1672): a woken reader must not see new rows with the previous cycle's occlusion.
    @Test("a woken tracks read sees the cycle's occlusion state, not the previous one")
    func wokenReadSeesClearedOcclusion() async {
        let log = Harness.ReadLog()
        let sleeps = Counter()
        let cache = StateCache()
        let poller = Harness.makePoller(
            log: log, focus: { .notTextEditing }, cache: cache, sleep: Self.countingSleep(sleeps)
        )
        await poller.start()
        guard await Self.until("the start-up cycle to end", { sleeps.value >= 1 }) else { await poller.stop(); return }
        await cache.updateAXOccluded(true)   // the previous cycle saw an occluding dialog
        let before = await cache.tracksFetchedAt
        #expect(await poller.awaitPassiveTracksRefresh(timeoutNs: 20_000_000_000))
        let snapshot = await cache.auditSnapshot()
        #expect(snapshot.tracksFetchedAt > before)
        #expect(!snapshot.axOccluded, "new rows were released with the previous cycle's ax_occluded")
        await poller.stop()
    }

    /// The reporter's freeze: a cycle held AFTER its track walk (here at the Mixer read). A read
    /// arriving then gets no second cycle; its wait ends and nothing is left queued.
    @Test("a read during a cycle held after its track walk queues no second cycle")
    func cycleHeldAfterTrackWalk() async {
        let log = Harness.ReadLog()
        let entered = Flag()
        let sleeps = Counter()
        let release = DispatchSemaphore(value: 0)
        let poller = Harness.makePoller(
            log: log, focus: { .notTextEditing },
            mixerState: { entered.set(); release.wait(); return .success("[]") },
            sleep: Self.countingSleep(sleeps)
        )
        await poller.start()
        guard await Self.until("the start-up cycle to reach its Mixer read", { entered.isSet }) else {
            release.signal(); await poller.stop(); return
        }
        #expect(log.count(.tracks) == 1, "the held cycle had already walked the tracks")
        let committed = await poller.awaitPassiveTracksRefresh(timeoutNs: 200_000_000)
        #expect(!committed)
        #expect(await poller.passiveTracksWaiterCount == 0)
        release.signal()
        await Self.until("the held cycle to end", { sleeps.value >= 1 })
        await poller.stop()
        #expect(log.count(.window) == 1, "a second cycle was queued behind the held one")
        #expect(log.count(.tracks) == 1)
    }

    /// Review round 2 (#1672): rows, their timestamp, the document state and the occlusion flag
    /// are one cache transition.
    @Test("a track observation clears occlusion and sets the document in the same cache turn")
    func trackObservationIsOneTransition() async {
        let cache = StateCache()
        await cache.updateTracks([TrackState(id: 0, name: "Old", type: .audio)])
        await cache.updateAXOccluded(true)
        let version = await cache.currentVersion(for: .tracks)
        let applied = await cache.applyTrackObservation([TrackState(id: 0, name: "New", type: .audio)], ifCurrent: version)
        let snapshot = await cache.auditSnapshot()
        #expect(applied)
        #expect(snapshot.tracks.first?.name == "New")
        #expect(!snapshot.axOccluded)
        #expect(await cache.getHasDocument())
    }

    /// Review round 2 (#1672): neither a concurrent `logic://tracks` read nor a waiter whose
    /// wait expires mid-cycle may see the new rows' `fetched_at` with the old `ax_occluded`.
    @Test("no read during a woken cycle pairs the new fetched_at with the old occlusion")
    func concurrentAndExpiringReadsNeverMixOcclusion() async throws {
        let log = Harness.ReadLog()
        let sleeps = Counter()
        let cache = StateCache()
        let poller = Harness.makePoller(
            log: log, focus: { .notTextEditing }, cache: cache, sleep: Self.countingSleep(sleeps)
        )
        await poller.start()
        guard await Self.until("the start-up cycle to end", { sleeps.value >= 1 }) else { await poller.stop(); return }
        await cache.updateAXOccluded(true)
        let oldFetchedAt = await cache.tracksFetchedAt
        let reader = Task { () -> [(newRows: Bool, occluded: Bool)] in
            var seen: [(newRows: Bool, occluded: Bool)] = []
            for _ in 0..<2_000 {
                // A waiter that gives up at once: it reads whatever the cache holds right then.
                _ = await poller.awaitPassiveTracksRefresh(timeoutNs: 1)
                let snapshot = await cache.auditSnapshot()
                seen.append((snapshot.tracksFetchedAt > oldFetchedAt, snapshot.axOccluded))
                if snapshot.tracksFetchedAt > oldFetchedAt && seen.filter({ $0.newRows }).count > 50 { break }
            }
            return seen
        }
        let seen = await reader.value
        await poller.stop()
        #expect(seen.contains { $0.newRows }, "no woken cycle committed during the reads")
        #expect(!seen.contains { $0.newRows && $0.occluded }, "a read saw new rows with the old ax_occluded")
    }

    /// Review round 2 (#1672): a stop and a start that overlap, while the loop's sleep is parked,
    /// end the old loop, start exactly one new one, and never hang.
    @Test("overlapping stop and start with a parked sleep: no hang, one new loop, no extra cycle")
    func overlappingStopAndStart() async {
        let log = Harness.ReadLog()
        let sleeps = Counter()
        let poller = Harness.makePoller(log: log, focus: { .notTextEditing }, sleep: Self.countingSleep(sleeps))
        await poller.start()
        guard await Self.until("the first loop to park in its sleep", { sleeps.value >= 1 }) else { await poller.stop(); return }
        // stop() first; once it has cancelled the loop (and is waiting for it), start() overlaps it.
        let stopDone = Flag()
        let startDone = Flag()
        Task { await poller.stop(); stopDone.set() }
        guard await Self.until("stop to cancel the loop", { !(await poller.isRunning) }) else { return }
        Task { await poller.start(); startDone.set() }
        guard await Self.until("the overlapping stop and start to return", { stopDone.isSet && startDone.isSet }) else { return }
        guard await Self.until("the new loop to park in its sleep", { sleeps.value >= 2 }) else { await poller.stop(); return }
        #expect(await poller.isRunning)
        let stopped = Flag()
        Task { await poller.stop(); stopped.set() }
        await Self.until("the final stop to return", { stopped.isSet })
        #expect(log.count(.window) == 2, "\(log.count(.window)) cycles: expected the first loop's and the new loop's")
    }

    @Test("a poller that is not running answers at once, without a cycle")
    func stoppedPollerAnswersAtOnce() async {
        let log = Harness.ReadLog()
        let poller = Harness.makePoller(log: log, focus: { .notTextEditing }, sleep: Self.countingSleep(Counter()))
        #expect(!(await poller.awaitPassiveTracksRefresh(timeoutNs: 20_000_000_000)))
        #expect(log.count(.window) == 0)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
