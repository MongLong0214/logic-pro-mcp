import Foundation

/// A bounded wait for a value to become readable after a write.
///
/// It replaces a fixed sleep placed in front of a readback: the check runs at once, and the wait
/// is spent only while the check still fails. A check that starts before the bound and finishes
/// after it can cost one more reading. Only a check begun at or after the bound is final.
enum ReadbackPoll {
    struct Timing: Sendable {
        var now: @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }
        var sleep: @Sendable (UInt32) -> Void = { usleep($0) }

        func pause(seconds: TimeInterval) {
            sleep(UInt32((seconds * 1_000_000).rounded(.up)))
        }
    }
    @TaskLocal static var timing = Timing()

    /// Runs `check` now. While it returns false and less than `bound` microseconds of wall time
    /// have passed, sleeps up to `step` and runs it again. Returns true when `check` passes, false
    /// once the bound is spent with the check still failing.
    ///
    /// A continuous value (a slider, a tempo) is not believed on first sight, because it can pass
    /// through the expected value on its way to another one: with `confirm` (the default) a
    /// passing check is accepted only when it passes again one `step` later, and a second failure
    /// resumes the poll. `confirm: false` is for a discrete state (a checkbox, a selection, a
    /// name), where there is no pass-through value and the read is an expensive tree walk that the
    /// confirmation would double; it accepts the first passing check.
    static func until(
        bound: UInt32,
        step: UInt32 = 5_000,
        now: () -> Double = timing.now,
        sleep: (UInt32) -> Void = timing.sleep,
        confirm: Bool = true,
        check: () -> Bool
    ) -> Bool {
        let start = now()
        let boundSeconds = Double(bound) / 1_000_000
        var last = bound == 0
        while true {
            if check() {
                if !confirm { return true }
                sleep(step)
                last = now() - start >= boundSeconds
                if check() { return true }
            }
            if last { return false }
            let remaining = boundSeconds - (now() - start)
            if remaining > 0 {
                sleep(min(step, UInt32((remaining * 1_000_000).rounded(.up))))
            } else if AXHelpers.controlLookupStopped {
                return false
            }
            last = now() - start >= boundSeconds
        }
    }
}
