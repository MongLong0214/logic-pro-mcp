import Darwin
import Foundation

/// #1565: Logic's CPU around this server's own work, without waiting for a sample.
///
/// A timeout reply used to sample Logic's CPU when the deadline fired, while the server's own read
/// was still running, and blamed that load on the user (measured: Logic at 3.4 % idle, 50-61 % only
/// during the read). This keeps one process-wide observation of Logic's cumulative CPU time and
/// derives rates from differences between observations, so nothing on the request path sleeps.
///
/// - Every request calls `arrive()` before its work touches Logic and `complete()` when the work
///   ends (not when its deadline fires: abandoned work still loads Logic). Background poller cycles
///   call `beginBackgroundWork()` and `endBackgroundWork()`.
/// - The baseline at arrival is the rate since the last observation, and only when that window
///   is at least `minimumWindowNs` long and none of this server's work ran inside it. Otherwise it
///   is nil with a reason.
final class LogicCPUObserver: @unchecked Sendable {
    /// Monotonic time and Logic's cumulative CPU time (user + system), both in nanoseconds, and
    /// the process they were read from: pid plus its start time, so a relaunched Logic that reuses
    /// nothing of the old counter is never compared with it.
    struct Sample: Sendable, Equatable {
        var timeNs: UInt64
        var cpuNs: UInt64
        var pid: pid_t = 0
        var processStartNs: UInt64 = 0

        func sameProcess(as other: Sample) -> Bool {
            pid == other.pid && processStartNs == other.processStartNs
        }
    }

    struct Arrival: Sendable {
        let sample: Sample?
        let baselinePercent: Double?
        /// Why `baselinePercent` is nil; nil when it is present.
        let baselineReason: String?
    }

    /// Shorter windows say little about an average rate.
    static let minimumWindowNs: UInt64 = 200_000_000

    static let shared = LogicCPUObserver(sampler: LogicCPUObserver.sampleLogic)

    private let sampler: @Sendable () -> Sample?
    private let lock = NSLock()
    private var last: Sample?
    private var inFlight = 0
    /// Some of this server's work ran since `last`, or a sample that would have closed such work
    /// failed. Cleared only by a successful sample taken with no work of ours running.
    private var ownWorkSinceLast = false

    init(sampler: @escaping @Sendable () -> Sample?) {
        self.sampler = sampler
    }

    /// Request arrival: the baseline since the last observation, then this request counts as work.
    /// Samples are taken under the lock, so observations are published in the order they were
    /// taken and no older sample can replace a newer one.
    func arrive() -> Arrival {
        lock.lock()
        defer { lock.unlock() }
        let now = sampler()
        let arrival: Arrival
        if let now {
            if let last {
                if !now.sameProcess(as: last) {
                    arrival = Arrival(sample: now, baselinePercent: nil, baselineReason: "logic_process_changed")
                } else if ownWorkSinceLast || inFlight > 0 {
                    arrival = Arrival(sample: now, baselinePercent: nil, baselineReason: "own_work_in_window")
                } else if now.timeNs < last.timeNs || now.timeNs - last.timeNs < Self.minimumWindowNs {
                    arrival = Arrival(sample: now, baselinePercent: nil, baselineReason: "window_too_short")
                } else {
                    arrival = Arrival(
                        sample: now, baselinePercent: Self.percent(from: last, to: now), baselineReason: nil
                    )
                }
            } else {
                arrival = Arrival(sample: now, baselinePercent: nil, baselineReason: "no_prior_observation")
            }
            last = now
        } else {
            arrival = Arrival(sample: nil, baselinePercent: nil, baselineReason: "logic_cpu_unreadable")
        }
        inFlight += 1
        ownWorkSinceLast = true
        return arrival
    }

    /// The request's work ended (finished, or abandoned work that has now returned).
    func complete() { endWork() }

    func beginBackgroundWork() {
        lock.lock()
        defer { lock.unlock() }
        if let now = sampler() { last = now }
        inFlight += 1
        ownWorkSinceLast = true
    }

    func endBackgroundWork() { endWork() }

    /// A sample now, for the deadline figure. Nil when Logic's counter does not read.
    func sampleNow() -> Sample? {
        lock.lock()
        defer { lock.unlock() }
        return sampler()
    }

    /// Logic's CPU from `arrival` to `now` (this request's own work included); nil across a
    /// process change.
    static func percent(since arrival: Sample?, to now: Sample?) -> Double? {
        guard let arrival, let now, now.sameProcess(as: arrival) else { return nil }
        return percent(from: arrival, to: now)
    }

    private func endWork() {
        lock.lock()
        defer { lock.unlock() }
        inFlight = max(0, inFlight - 1)
        guard let now = sampler() else {
            // The work's CPU is unaccounted for: the window stays dirty until a later sample.
            ownWorkSinceLast = true
            return
        }
        last = now
        // The window that starts now is clean only if nothing else of ours is still running.
        ownWorkSinceLast = inFlight > 0
    }

    static func percent(from start: Sample, to end: Sample) -> Double? {
        guard start.sameProcess(as: end), end.timeNs > start.timeNs, end.cpuNs >= start.cpuNs else { return nil }
        return Double(end.cpuNs - start.cpuNs) / Double(end.timeNs - start.timeNs) * 100
    }

    // MARK: - Production sampler

    /// Resolves Logic with the same resolver as the window probe (`ProcessUtils.Runtime
    /// .production.logicProPID`, frontmost variant first) on every observation, then one
    /// `proc_pid_rusage` and one `proc_pidinfo` call. No subprocess, no AX, no sleep.
    @Sendable static func sampleLogic() -> Sample? {
        guard let pid = ProcessUtils.Runtime.production.logicProPID() else { return nil }
        return sample(pid: pid)
    }

    static func sample(pid: pid_t) -> Sample? {
        var info = rusage_info_v2()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
            }
        }
        guard status == 0 else { return nil }
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size else { return nil }
        // ri_user_time / ri_system_time are in Mach absolute time units.
        var timebase = mach_timebase_info_data_t()
        guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom != 0 else { return nil }
        let ticks = info.ri_user_time &+ info.ri_system_time
        return Sample(
            timeNs: DispatchTime.now().uptimeNanoseconds,
            cpuNs: ticks &* UInt64(timebase.numer) / UInt64(timebase.denom),
            pid: pid,
            processStartNs: bsd.pbi_start_tvsec &* 1_000_000_000 &+ bsd.pbi_start_tvusec &* 1_000
        )
    }
}
