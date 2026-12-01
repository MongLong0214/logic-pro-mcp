import ApplicationServices
import Darwin
import Foundation

/// Two cheap, bounded facts about Logic that explain most "every live operation times out"
/// reports (#1565), so a timeout reply and `doctor` can name the likely cause and the fix
/// instead of only saying that 25 seconds passed.
struct LogicLiveness: Sendable, Equatable {
    /// Whether one of Logic's ordinary windows is on screen on the current Space. nil: not probed.
    var windowOnScreen: Bool?
    /// Logic's CPU over the sample window, in percent of one core. nil: not probed. In a timeout
    /// reply (`duringRead`) this is the sample taken when the deadline fired.
    var cpuPercent: Double?
    /// #1565: Logic's CPU over the window before the request arrived, in which none of this
    /// server's work ran (`LogicCPUObserver`). Only meaningful with `duringRead`.
    var cpuPercentBeforeRead: Double?
    /// Why `cpuPercentBeforeRead` is nil (`LogicCPUObserver.Arrival.baselineReason`).
    var cpuPercentBeforeReadReason: String?
    /// Why the at-deadline figure is nil in a timeout reply.
    var cpuPercentAtDeadlineReason: String?
    /// The Logic process the window reading describes (#1565: the CPU figures must name the same).
    var pid: pid_t?
    /// #1565: `cpuPercent` was sampled while this server's own read or call was still running, so
    /// it includes that read's cost (measured: Logic 3.4 % idle, 50-61 % only during the read).
    var duringRead = false

    static let unavailable = LogicLiveness()

    var windowOffSpace: Bool { windowOnScreen == false }
    /// The CPU reading a cause may rest on: the baseline when a read was running, never the
    /// deadline sample, which measures the read itself.
    var causeCPUPercent: Double? { duringRead ? cpuPercentBeforeRead : cpuPercent }
    var mainThreadSaturated: Bool { (causeCPUPercent ?? 0) > LogicLivenessProbe.saturatedCPUPercent }

    /// The deadline-time reading of a read or call that arrived as `arrival`. With an observer,
    /// the at-deadline figure is Logic's CPU from arrival to now, from the same cumulative counter;
    /// without one (unit tests) the probe's own figure stands.
    ///
    /// Both CPU figures must describe the process the window reading describes: a figure from
    /// another Logic process (a second variant made frontmost, a relaunch) is nil with a reason.
    func atDeadline(arrival: LogicCPUObserver.Arrival?, observer: LogicCPUObserver?) -> LogicLiveness {
        var out = self
        out.duringRead = true
        out.cpuPercentBeforeRead = arrival?.baselinePercent
        out.cpuPercentBeforeReadReason = arrival == nil ? "not_observed" : arrival?.baselineReason
        guard let observer else { return out }
        out.cpuPercent = nil
        let deadline = observer.sampleNow()
        if let windowPid = pid, let arrivalPid = arrival?.sample?.pid, arrivalPid != windowPid {
            out.cpuPercentBeforeRead = nil
            out.cpuPercentBeforeReadReason = "window_and_cpu_process_differ"
        }
        // The baseline describes the process seen at arrival. If the deadline cannot find that
        // same process instance (Logic quit, or relaunched under any pid), neither figure
        // describes the Logic the reply is about, so both are null and no CPU cause is named.
        func invalidateBoth(_ reason: String) {
            out.cpuPercentAtDeadlineReason = reason
            out.cpuPercentBeforeRead = nil
            out.cpuPercentBeforeReadReason = reason
        }
        guard let start = arrival?.sample else {
            out.cpuPercentAtDeadlineReason = "logic_cpu_unreadable"
            return out
        }
        guard let deadline else {
            invalidateBoth("logic_cpu_unreadable_at_deadline")
            return out
        }
        if let windowPid = pid, deadline.pid != windowPid {
            invalidateBoth("window_and_cpu_process_differ")
        } else if !deadline.sameProcess(as: start) {
            invalidateBoth("logic_process_changed")
        } else {
            out.cpuPercent = LogicCPUObserver.percent(since: start, to: deadline)
        }
        return out
    }

    /// The likely causes, each already phrased with its fix.
    var likelyCauses: [String] { likelyCauses(measured: nil) }

    /// #1565: `measured` is what the timed-out read's own timeline says the time went to
    /// (`ReadTimeline.measuredCause`). It comes first, before the off-Space and CPU readings. With
    /// a measured cause, the CPU reading is reported without the Browser hint, since nothing here
    /// observes the Browser panel. In a timeout reply the CPU cause rests on the baseline taken
    /// before the read began (`causeCPUPercent`).
    func likelyCauses(measured: String?) -> [String] {
        var causes: [String] = []
        if let measured { causes.append(measured) }
        if windowOffSpace { causes.append(LogicLivenessProbe.windowOffSpaceMessage) }
        if mainThreadSaturated {
            if measured == nil {
                causes.append(LogicLivenessProbe.saturatedMessage)
            } else {
                causes.append(LogicLivenessProbe.busyMessage(cpuPercent: causeCPUPercent ?? 0))
            }
        }
        return causes
    }

    /// Wire fields for a reply: what was measured, and the causes if any.
    var fields: [String: Any] { fields(measured: nil) }

    func fields(measured: String?) -> [String: Any] {
        var out: [String: Any] = [:]
        if let windowOnScreen { out["logic_window_on_screen"] = windowOnScreen }
        if duringRead {
            // Both readings, named for when they were taken; a missing one is null, not absent.
            out["logic_cpu_percent_before_read"] = cpuPercentBeforeRead.map(Self.rounded) ?? NSNull()
            if cpuPercentBeforeRead == nil, let cpuPercentBeforeReadReason {
                out["logic_cpu_percent_before_read_reason"] = cpuPercentBeforeReadReason
            }
            out["logic_cpu_percent_at_deadline"] = cpuPercent.map(Self.rounded) ?? NSNull()
            if cpuPercent == nil, let cpuPercentAtDeadlineReason {
                out["logic_cpu_percent_at_deadline_reason"] = cpuPercentAtDeadlineReason
            }
        } else if let cpuPercent {
            out["logic_cpu_percent"] = Self.rounded(cpuPercent)
        }
        let causes = likelyCauses(measured: measured)
        if !causes.isEmpty { out["likely_causes"] = causes }
        return out
    }

    static func rounded(_ percent: Double) -> Double { (percent * 10).rounded() / 10 }
}

enum LogicLivenessProbe {
    /// Process CPU above this share of one core is treated as a saturated main thread.
    static let saturatedCPUPercent = 85.0
    /// Two CPU samples this far apart; the whole probe stays under 300 ms.
    static let sampleIntervalSeconds = 0.2

    static let windowOffSpaceMessage =
        "Logic's window isn't on this desktop/Space — move Logic to the same desktop as the app running the server"
    static let saturatedMessage =
        "Logic's main thread is saturated (often the Logic 13 Browser panel is open) — close the Browser"

    /// The CPU reading when the read's timeline already names the cause (#1565). It states the
    /// number and when it was taken, and names no panel.
    static func busyMessage(cpuPercent: Double) -> String {
        "Logic's main thread was busy (\(LogicLiveness.rounded(cpuPercent))% of one core) before this request started"
    }

    /// #1565: the deadline probe for a request. Window only: the CPU figures come from
    /// `LogicCPUObserver`, so the timeout reply does not wait for a CPU sample either.
    static func liveWindowOnly() -> LogicLiveness {
        guard let pid = ProcessUtils.Runtime.production.logicProPID() else { return .unavailable }
        let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]]
        var liveness = LogicLiveness(windowOnScreen: windows.map { hasOnScreenWindow(pid: pid, in: $0) })
        liveness.pid = pid
        return liveness
    }

    /// Probe the running Logic. Never launches a subprocess and never touches Logic's AX tree.
    static func live() -> LogicLiveness {
        guard let pid = ProcessUtils.Runtime.production.logicProPID() else { return .unavailable }
        let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]]
        return LogicLiveness(
            windowOnScreen: windows.map { hasOnScreenWindow(pid: pid, in: $0) },
            cpuPercent: cpuPercent(pid: pid, interval: sampleIntervalSeconds)
        )
    }

    /// True when `pid` owns at least one non-empty, ordinary (layer 0) window in an on-screen list.
    static func hasOnScreenWindow(pid: pid_t, in windows: [[String: Any]]) -> Bool {
        windows.contains { info in
            guard ProcessUtils.pidValue(from: info[kCGWindowOwnerPID as String]) == pid,
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0 == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let width = (bounds["Width"] as? NSNumber)?.doubleValue,
                  let height = (bounds["Height"] as? NSNumber)?.doubleValue else { return false }
            return width > 0 && height > 0
        }
    }

    /// CPU time consumed over `elapsedSeconds`, as a percentage of one core.
    static func cpuPercent(cpuSecondsBefore: Double, cpuSecondsAfter: Double, elapsedSeconds: Double) -> Double? {
        guard elapsedSeconds > 0, cpuSecondsAfter >= cpuSecondsBefore else { return nil }
        return (cpuSecondsAfter - cpuSecondsBefore) / elapsedSeconds * 100
    }

    private static func cpuPercent(pid: pid_t, interval: TimeInterval) -> Double? {
        guard let before = totalCPUSeconds(pid: pid) else { return nil }
        let start = DispatchTime.now().uptimeNanoseconds
        Thread.sleep(forTimeInterval: interval)
        guard let after = totalCPUSeconds(pid: pid) else { return nil }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        return cpuPercent(cpuSecondsBefore: before, cpuSecondsAfter: after, elapsedSeconds: elapsed)
    }

    /// User + system CPU time of `pid` from `proc_pidinfo`, converted from Mach time units.
    private static func totalCPUSeconds(pid: pid_t) -> Double? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
        var timebase = mach_timebase_info_data_t()
        guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom != 0 else { return nil }
        let ticks = Double(info.pti_total_user &+ info.pti_total_system)
        return ticks * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }
}
