import Darwin
import Foundation

enum MixerSettle {
    /// A 2 ms usleep between fader samples can be coalesced to about 9 ms.
    /// Use a one-shot timer for only these short waits. The readback still
    /// needs the full interval even if the timer cannot be armed or is interrupted.
    static func waitForFaderSample(
        _ microseconds: UInt32,
        now: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        makeQueue: () -> Int32 = { kqueue() },
        timer: (Int32, UInt32) -> Bool = waitOnce,
        fallback: (UInt32) -> Void = { usleep($0) }
    ) {
        let deadline = now() + UInt64(microseconds) * 1_000
        let queue = makeQueue()
        if queue >= 0 {
            defer { close(queue) }
            if timer(queue, microseconds), now() >= deadline { return }
        }
        // Both kevent and the fallback sleep can return early. Only time
        // actually elapsed on the monotonic clock counts toward this sample.
        while true {
            let current = now()
            guard current < deadline else { return }
            fallback(UInt32((deadline - current + 999) / 1_000))
        }
    }

    private static func waitOnce(_ queue: Int32, _ microseconds: UInt32) -> Bool {
        var timer = kevent64_s()
        timer.filter = Int16(EVFILT_TIMER)
        timer.flags = UInt16(EV_ADD | EV_ONESHOT)
        timer.fflags = UInt32(NOTE_USECONDS | NOTE_CRITICAL)
        timer.data = Int64(microseconds)
        var event = kevent64_s()
        var timeout = timespec(tv_sec: 0, tv_nsec: 25_000_000)
        return kevent64(queue, &timer, 1, &event, 1, 0, &timeout) == 1
            && event.filter == timer.filter && event.flags & UInt16(EV_ERROR) == 0
    }

    /// Read `read()` now; while it still equals `previous`, wait `step` and read again, for at most
    /// `bound` of waiting. A value that differs from `previous` is not believed on first sight: it
    /// is accepted only when the next read, one `step` later, returns the same value, because a
    /// slider can pass through the requested value on its way to another one. While it keeps
    /// changing the poll continues up to `bound`, then returns the last value read (at least one
    /// confirming read is always made). A nil read returns nil; an unchanged value is returned once
    /// the bound is spent, and the caller's own stagnation handling decides what that means.
    static func read(
        after previous: Double?,
        step: UInt32 = 2_000,
        bound: UInt32 = 25_000,
        sleep: (UInt32) -> Void = { usleep($0) },
        read: () -> Double?
    ) -> Double? {
        sample(after: previous, step: step, bound: bound, sleep: sleep, read: read).value
    }

    /// A last observation is useful to the ordinary nudge loop. Only two
    /// equal samples of a changed value establish a measured step.
    static func sample(
        after previous: Double?,
        step: UInt32 = 2_000,
        bound: UInt32 = 25_000,
        sleep: (UInt32) -> Void,
        read: () -> Double?
    ) -> (value: Double?, confirmedMovement: Bool) {
        var waited: UInt32 = 0
        var latest = read()
        while let value = latest, value == previous, waited < bound {
            sleep(step)
            waited += step
            latest = read()
        }
        guard var candidate = latest, candidate != previous else { return (latest, false) }
        while true {
            sleep(step)
            waited += step
            guard let next = read() else { return (candidate, false) }
            if next == candidate { return (next, true) }
            candidate = next
            if waited >= bound { return (candidate, false) }
        }
    }
}
