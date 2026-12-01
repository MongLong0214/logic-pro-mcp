import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// Returns scripted (monotonic ns, Logic CPU ns) samples in order, then repeats the last one.
final class ScriptedCPUSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [LogicCPUObserver.Sample?]
    private var calls = 0

    init(_ samples: [(UInt64, UInt64)], pid: pid_t = 4242) {
        self.samples = samples.map { LogicCPUObserver.Sample(timeNs: $0.0, cpuNs: $0.1, pid: pid, processStartNs: 1) }
    }

    init(samples: [LogicCPUObserver.Sample?]) {
        self.samples = samples
    }

    /// Scripted samples in order; the last one repeats. A nil entry is a failed read.
    func next() -> LogicCPUObserver.Sample? {
        lock.lock()
        defer { lock.unlock() }
        calls += 1
        return samples.count > 1 ? samples.removeFirst() : samples.first ?? nil
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    /// An observer whose last poller cycle ended 1 s before the request, with Logic at
    /// `before` % over that second and `atDeadline` % from arrival to the deadline 1 s later.
    static func observer(before: Double, atDeadline: Double) -> LogicCPUObserver {
        let second: UInt64 = 1_000_000_000
        let beforeNs = UInt64((before * 1e7).rounded())
        let duringNs = UInt64((atDeadline * 1e7).rounded())
        let sampler = ScriptedCPUSampler([
            (0, 0),                                              // poller cycle begins
            (second, 0),                                         // poller cycle ends
            (2 * second, beforeNs),                              // request arrives
            (3 * second, beforeNs + duringNs),                   // deadline fires
        ])
        let observer = LogicCPUObserver(sampler: { sampler.next() })
        observer.beginBackgroundWork()
        observer.endBackgroundWork()
        return observer
    }
}

/// #1565 retest: Logic read 3.4 % with no read running and 50-61 % only while the server read;
/// the timeout reply's single sample (102.9 %) was taken during the read.
@Suite("#1565 CPU baseline before the read")
struct Issue1565CPUBaselineTests {
    private func body(_ result: ReadResource.Result) throws -> [String: Any] {
        try #require(sharedJSONObject(sharedResourceText(result)))
    }

    @Test("an idle baseline with a busy deadline figure names no CPU cause (reporter: 3.4 % / 102.9 %)")
    func idleBaselineBusyDeadline() async throws {
        let result = try await LogicProServer.runResourceReadWithDeadline(
            uri: "logic://transport/state", deadlineOverride: 0.05,
            livenessProbe: { LogicLiveness(windowOnScreen: true) },
            cpuObserver: ScriptedCPUSampler.observer(before: 3.4, atDeadline: 102.9)
        ) {
            try? await Task.sleep(nanoseconds: 400_000_000)
            return ReadResource.Result(contents: [])
        }
        let reply = try body(result)
        #expect(reply["logic_cpu_percent_before_read"] as? Double == 3.4)
        #expect(reply["logic_cpu_percent_at_deadline"] as? Double == 102.9)
        #expect(reply["likely_causes"] == nil)
    }

    @Test("a saturated baseline is the CPU cause, whatever the deadline figure")
    func saturatedBaselineIsTheCause() async throws {
        let result = try await LogicProServer.runResourceReadWithDeadline(
            uri: "logic://transport/state", deadlineOverride: 0.05,
            livenessProbe: { LogicLiveness(windowOnScreen: true) },
            cpuObserver: ScriptedCPUSampler.observer(before: 97.4, atDeadline: 40)
        ) {
            try? await Task.sleep(nanoseconds: 400_000_000)
            return ReadResource.Result(contents: [])
        }
        let reply = try body(result)
        #expect(reply["likely_causes"] as? [String] == [LogicLivenessProbe.saturatedMessage])
    }

    @Test("a tool-call timeout reports both figures and uses the baseline")
    func toolTimeoutUsesBaseline() async throws {
        let result = await LogicProServer.runWithDeadline(
            tool: "logic_transport", command: "get_state", deadlineOverride: 0.05,
            livenessProbe: { LogicLiveness(windowOnScreen: true) },
            cpuObserver: ScriptedCPUSampler.observer(before: 3.4, atDeadline: 102.9)
        ) {
            try? await Task.sleep(nanoseconds: 400_000_000)
            return toolTextResult("late")
        }
        let reply = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(reply["logic_cpu_percent_before_read"] as? Double == 3.4)
        #expect(reply["logic_cpu_percent_at_deadline"] as? Double == 102.9)
        #expect(reply["likely_causes"] == nil)
    }

    @Test("a window holding another read of ours gives no baseline, with a reason")
    func ownWorkInWindowHasNoBaseline() {
        let second: UInt64 = 1_000_000_000
        let sampler = ScriptedCPUSampler([(0, 0), (second, 0), (2 * second, 0), (3 * second, 0)])
        let observer = LogicCPUObserver(sampler: { sampler.next() })
        observer.beginBackgroundWork()
        observer.endBackgroundWork()
        let first = observer.arrive()
        #expect(first.baselinePercent == 0)
        let overlapping = observer.arrive()  // the first request is still in flight
        #expect(overlapping.baselinePercent == nil)
        #expect(overlapping.baselineReason == "own_work_in_window")
    }

    @Test("a window shorter than 200 ms gives no baseline, with a reason")
    func shortWindowHasNoBaseline() {
        let sampler = ScriptedCPUSampler([(0, 0), (1_000_000_000, 0), (1_100_000_000, 0)])
        let observer = LogicCPUObserver(sampler: { sampler.next() })
        observer.beginBackgroundWork()
        observer.endBackgroundWork()
        let arrival = observer.arrive()
        #expect(arrival.baselinePercent == nil)
        #expect(arrival.baselineReason == "window_too_short")
    }

    @Test("a missing baseline is null with its reason in the reply")
    func missingBaselineIsNullWithReason() async throws {
        let observer = LogicCPUObserver(sampler: { LogicCPUObserver.Sample(timeNs: 5, cpuNs: 5) })
        let result = try await LogicProServer.runResourceReadWithDeadline(
            uri: "logic://transport/state", deadlineOverride: 0.05,
            livenessProbe: { LogicLiveness(windowOnScreen: true) },
            cpuObserver: observer
        ) {
            try? await Task.sleep(nanoseconds: 400_000_000)
            return ReadResource.Result(contents: [])
        }
        let reply = try body(result)
        #expect(reply["logic_cpu_percent_before_read"] is NSNull)
        #expect(reply["logic_cpu_percent_before_read_reason"] as? String == "no_prior_observation")
    }

    /// `arrive()` and `complete()` are synchronous functions, so the request path cannot await a
    /// timer for them. A fast read reads the counter exactly twice (arrival, end) and never at a
    /// deadline. Latency itself is measured live, not here.
    @Test("a fast read reads the counter once at arrival and once at the end, and never waits")
    func fastReadReadsTheCounterTwice() async throws {
        let sampler = ScriptedCPUSampler([(0, 0), (1_000_000_000, 0), (2_000_000_000, 0), (3_000_000_000, 0)])
        let observer = LogicCPUObserver(sampler: { sampler.next() })
        let probeCalls = ProbeCounter()
        _ = try await LogicProServer.runResourceReadWithDeadline(
            uri: "logic://tracks", deadlineOverride: 5,
            livenessProbe: { probeCalls.bump(); return LogicLiveness(windowOnScreen: true) },
            cpuObserver: observer
        ) {
            ReadResource.Result(contents: [])
        }
        // The work task's end runs `complete()` after the reply resumes; wait for it by count.
        // Bounded: at most 5000 steps of 1 ms, no clock read.
        for _ in 0..<5_000 where sampler.callCount < 2 && !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(sampler.callCount == 2)
        #expect(probeCalls.value == 0)
    }

    @Test("a failed end sample keeps the window dirty: no baseline from unaccounted work")
    func failedCompletionSampleKeepsWindowDirty() {
        let second: UInt64 = 1_000_000_000
        let sample = { (t: UInt64, c: UInt64) in LogicCPUObserver.Sample(timeNs: t, cpuNs: c, pid: 7, processStartNs: 1) }
        // Arrive at 0; the request burns 0.9 s of Logic CPU; its end sample fails; next arrival at 1 s.
        let sampler = ScriptedCPUSampler(samples: [sample(0, 0), nil, sample(second, 900_000_000)])
        let observer = LogicCPUObserver(sampler: { sampler.next() })
        _ = observer.arrive()
        observer.complete()
        let next = observer.arrive()
        #expect(next.baselinePercent == nil)
        #expect(next.baselineReason == "own_work_in_window")
    }

    @Test("observations are published in the order they were taken")
    func samplesArePublishedInOrder() {
        let second: UInt64 = 1_000_000_000
        // Two requests overlap; each end sample is taken under the observer's lock, so the later
        // end (3 s) starts the window and the arrival at 4 s sees a clean 1 s window at 5 %.
        let sampler = ScriptedCPUSampler([(0, 0), (second, 0), (2 * second, 0), (3 * second, 0), (4 * second, 50_000_000)])
        let observer = LogicCPUObserver(sampler: { sampler.next() })
        _ = observer.arrive()
        _ = observer.arrive()
        observer.complete()
        observer.complete()
        let next = observer.arrive()
        #expect(next.baselinePercent == 5)
    }

    @Test("a relaunched Logic is never compared with the old process's counter")
    func relaunchGivesNoBaseline() {
        let old = LogicCPUObserver.Sample(timeNs: 0, cpuNs: 1_000, pid: 7, processStartNs: 1)
        let relaunched = LogicCPUObserver.Sample(timeNs: 1_000_000_000, cpuNs: 900_000_000, pid: 7, processStartNs: 2)
        let sampler = ScriptedCPUSampler(samples: [old, old, relaunched])
        let observer = LogicCPUObserver(sampler: { sampler.next() })
        observer.beginBackgroundWork()
        observer.endBackgroundWork()
        let arrival = observer.arrive()
        #expect(arrival.baselinePercent == nil)
        #expect(arrival.baselineReason == "logic_process_changed")
        #expect(LogicCPUObserver.percent(from: old, to: relaunched) == nil)
    }

    @Test("CPU figures from another Logic process than the window reading are null with a reason")
    func windowAndCPUProcessMustMatch() async throws {
        let observer = ScriptedCPUSampler.observer(before: 3.4, atDeadline: 102.9)  // pid 4242
        let result = try await LogicProServer.runResourceReadWithDeadline(
            uri: "logic://transport/state", deadlineOverride: 0.05,
            livenessProbe: {
                var liveness = LogicLiveness(windowOnScreen: true)
                liveness.pid = 9_999  // a second variant made frontmost
                return liveness
            },
            cpuObserver: observer
        ) {
            try? await Task.sleep(nanoseconds: 400_000_000)
            return ReadResource.Result(contents: [])
        }
        let reply = try body(result)
        #expect(reply["logic_cpu_percent_before_read"] is NSNull)
        #expect(reply["logic_cpu_percent_before_read_reason"] as? String == "window_and_cpu_process_differ")
        #expect(reply["logic_cpu_percent_at_deadline"] is NSNull)
        #expect(reply["logic_cpu_percent_at_deadline_reason"] as? String == "window_and_cpu_process_differ")
    }

    /// Review (#1672): a 97.4 % baseline from the process seen at arrival must not survive a
    /// deadline that finds a relaunched Logic (same pid, new start) or no Logic at all.
    @Test("a relaunch or quit during the request nulls both figures and names no CPU cause",
          arguments: ["relaunched", "quit"])
    func processGoneAtDeadlineNullsBoth(_ deadlineCase: String) async throws {
        let second: UInt64 = 1_000_000_000
        let sample = { (t: UInt64, c: UInt64, start: UInt64) in
            LogicCPUObserver.Sample(timeNs: t, cpuNs: c, pid: 4242, processStartNs: start)
        }
        let atDeadline: LogicCPUObserver.Sample? = deadlineCase == "relaunched" ? sample(3 * second, 10, 2) : nil
        let sampler = ScriptedCPUSampler(samples: [
            sample(0, 0, 1), sample(second, 0, 1),           // poller cycle
            sample(2 * second, 974_000_000, 1),               // arrival: 97.4 % over the last second
            atDeadline, atDeadline,                           // deadline, completion
        ])
        let observer = LogicCPUObserver(sampler: { sampler.next() })
        observer.beginBackgroundWork()
        observer.endBackgroundWork()
        let result = try await LogicProServer.runResourceReadWithDeadline(
            uri: "logic://transport/state", deadlineOverride: 0.05,
            livenessProbe: { LogicLiveness(windowOnScreen: true) },
            cpuObserver: observer
        ) {
            try? await Task.sleep(nanoseconds: 400_000_000)
            return ReadResource.Result(contents: [])
        }
        let reply = try body(result)
        #expect(reply["logic_cpu_percent_before_read"] is NSNull)
        #expect(reply["logic_cpu_percent_at_deadline"] is NSNull)
        let reason = deadlineCase == "relaunched" ? "logic_process_changed" : "logic_cpu_unreadable_at_deadline"
        #expect(reply["logic_cpu_percent_before_read_reason"] as? String == reason)
        #expect(reply["likely_causes"] == nil)
    }
}

private final class ProbeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
