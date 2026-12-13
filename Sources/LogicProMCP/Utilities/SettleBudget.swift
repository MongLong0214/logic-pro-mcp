import Foundation

/// Ends a fixed-interval settle/poll loop when its wall-clock timeout has
/// passed AND at least `minSamples` fresh samples were taken. Normal timing is
/// unchanged. When the process is loaded and each sleep or read overruns, the
/// loop still gets a minimum number of looks instead of giving up after one.
/// The operation deadline and any explicit `deadline` are hard stops: no
/// sample is allowed whose following sleep would cross them.
struct SettleBudget {
    /// Lets tests run a loop as if its wall-clock timeout had already passed,
    /// i.e. the worst loaded case, so only `minSamples` keeps it going.
    @TaskLocal static var assumeTimeoutElapsed = false

    /// 3 is the smallest count the delayed native Mixer Hide needs: with 2,
    /// the worst-case-load variant of the #971 restore test reports
    /// `mixer_restoration_unverified` (the original flake). A transient AX read
    /// failure needs 2: the failed read, then the fresh read that recovers it.
    static let defaultMinSamples = 3

    private let now: @Sendable () -> ContinuousClock.Instant
    private let timeoutEnd: ContinuousClock.Instant
    private let interval: Duration
    private let minSamples: Int
    private let hardDeadline: ContinuousClock.Instant?
    private var taken = 0

    init(
        timeoutMs: Int, intervalMs: Int, minSamples: Int = SettleBudget.defaultMinSamples,
        deadline: ContinuousClock.Instant? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        let start = now()
        self.now = now
        timeoutEnd = start.advanced(by: .milliseconds(timeoutMs))
        interval = .milliseconds(max(0, intervalMs))
        // A zero timeout asks for exactly one look (e.g. `.immediate` test timing).
        self.minSamples = timeoutMs > 0 ? minSamples : 1
        hardDeadline = [OperationTraceContext.current?.deadline, deadline].compactMap { $0 }.min()
    }

    init(seconds: TimeInterval, intervalSeconds: TimeInterval, deadline: Date? = nil) {
        self.init(
            timeoutMs: Int((seconds * 1000).rounded()), intervalMs: Int((intervalSeconds * 1000).rounded()),
            deadline: deadline.map { ContinuousClock.now.advanced(by: .seconds($0.timeIntervalSinceNow)) })
    }

    /// False once the current operation's deadline has passed: observe nothing
    /// and act on nothing after it.
    static func withinOperationDeadline() -> Bool {
        guard let deadline = OperationTraceContext.current?.deadline else { return true }
        return ContinuousClock.now < deadline
    }

    /// Records one sample; true while another sample is allowed.
    mutating func another() -> Bool {
        taken += 1
        let current = now()
        if let hardDeadline, current.advanced(by: interval) >= hardDeadline { return false }
        let timedOut = Self.assumeTimeoutElapsed || current >= timeoutEnd
        return !(timedOut && taken >= minSamples)
    }
}
