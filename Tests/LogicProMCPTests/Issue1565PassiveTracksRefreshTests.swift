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
