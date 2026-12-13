import Foundation
import Testing
@testable import LogicProMCP

private final class FakeClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = ContinuousClock.now
    let start: ContinuousClock.Instant
    init() { start = current }
    var now: ContinuousClock.Instant { lock.withLock { current } }
    func advance(ms: Int) { lock.withLock { current = current.advanced(by: .milliseconds(ms)) } }
}

/// Runs a poll loop where each sample (read + sleep) costs `sampleMs` of clock
/// time. Returns the offset (ms) at which each sample started.
private func sampleStarts(timeoutMs: Int, intervalMs: Int, sampleMs: Int, deadlineMs: Int? = nil) -> [Int] {
    let clock = FakeClock()
    var budget = SettleBudget(
        timeoutMs: timeoutMs, intervalMs: intervalMs,
        deadline: deadlineMs.map { clock.start.advanced(by: .milliseconds($0)) },
        now: { clock.now })
    var starts: [Int] = []
    repeat {
        starts.append(starts.count * sampleMs)
        clock.advance(ms: sampleMs)
    } while budget.another() && starts.count < 10_000
    return starts
}

@Test func settleBudgetFastReadsEndAtTheTimeout() {
    // Read + sleep = 10 ms against a 100 ms timeout: same as a wall-clock loop.
    let starts = sampleStarts(timeoutMs: 100, intervalMs: 10, sampleMs: 10)
    #expect(starts == Array(stride(from: 0, to: 100, by: 10)))
}

@Test func settleBudgetSlowReadsEndAfterMinSamplesNotTimeoutOverInterval() {
    // Each sample costs 100 ms (loaded): the timeout passes after the first,
    // the loop still takes the minimum, and not 100 / 10 = 10 samples.
    let starts = sampleStarts(timeoutMs: 100, intervalMs: 10, sampleMs: 100)
    #expect(starts.count == SettleBudget.defaultMinSamples)
}

@Test func settleBudgetNeverStartsASampleThatWouldCrossTheOuterDeadline() {
    // The hard deadline beats both the timeout and the minimum sample count.
    let slow = sampleStarts(timeoutMs: 1_000, intervalMs: 10, sampleMs: 100, deadlineMs: 150)
    #expect(slow == [0, 100])
    let fast = sampleStarts(timeoutMs: 1_000, intervalMs: 10, sampleMs: 10, deadlineMs: 55)
    #expect(fast == [0, 10, 20, 30, 40])
    #expect(fast.allSatisfy { $0 + 10 < 55 })
}

@Test func settleBudgetZeroTimeoutTakesExactlyOneSample() {
    #expect(sampleStarts(timeoutMs: 0, intervalMs: 0, sampleMs: 100) == [0])
}
