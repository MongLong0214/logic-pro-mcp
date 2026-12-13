import Foundation

/// Bounds a settle/poll loop by sample count instead of wall-clock elapsed time.
/// Under load each fixed sleep can overrun, and a wall-clock cap then gives up
/// after one or two samples even though the UI settled on the next one. The
/// operation deadline, when present, still caps total time.
struct SettleBudget {
    private let samples: Int
    private var taken = 0
    private let deadline: ContinuousClock.Instant?

    init(timeoutMs: Int, intervalMs: Int) {
        samples = max(1, timeoutMs / max(1, intervalMs))
        deadline = OperationTraceContext.current?.deadline
    }

    init(seconds: TimeInterval, intervalSeconds: TimeInterval) {
        self.init(timeoutMs: Int((seconds * 1000).rounded()), intervalMs: Int((intervalSeconds * 1000).rounded()))
    }

    /// Records one sample; true while another sample is allowed.
    mutating func another() -> Bool {
        taken += 1
        guard taken < samples else { return false }
        guard let deadline else { return true }
        return ContinuousClock.now < deadline
    }
}
