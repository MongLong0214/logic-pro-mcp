@preconcurrency import ApplicationServices
import Foundation

extension AccessibilityChannel {
    /// A fader, pan or send knob: where it stands and what Logic writes beside it.
    struct SliderReading: Equatable {
        let raw: Double
        let text: String?
    }

    enum SliderStepResult: Equatable {
        /// It stands on the target.
        case reached(SliderReading)
        /// The target lies between two of Logic's steps; it stands on this one of the two.
        case nearest(SliderReading, other: SliderReading)
        /// It moved no further, did not read, or is no longer the caller's; the last reading, if any.
        case stopped(SliderReading?)

        var neighbours: [String]? {
            guard case .nearest(let a, let b) = self,
                  let x = a.text.flatMap(AccessibilityChannel.level),
                  let y = b.text.flatMap(AccessibilityChannel.level) else { return nil }
            return [x, y].sorted().map(AccessibilityChannel.levelText)
        }
    }

    /// Moves one slider to a target with the two moves Logic gives it: AXIncrement and AXDecrement are
    /// ten steps, an AXValue write is one step toward the value written (LB-77, LB-85). `distance` is
    /// how far a reading lies below the target, 0 on it, negative above. The answers of the presses are
    /// not used; each next move waits for the reading of the one before.
    static func stepSlider(
        _ slider: AXUIElement, runtime: AXHelpers.Runtime, isCurrent: () -> Bool,
        expectedStart: SliderReading? = nil, verifyLevel: Bool = true, sendTarget: Double? = nil,
        willMove: () -> Void = {}, distance: (SliderReading) -> Double?,
        wait: () -> Void = { usleep(2_000) }, polls: Int = 250,
        sampleDelay: () -> Void = { usleep(50_000) }
    ) -> SliderStepResult {
        func read() -> SliderReading? {
            guard let raw = AXValueExtractors.extractSliderValue(slider, runtime: runtime), raw.isFinite else { return nil }
            return .init(raw: raw, text: AXValueExtractors.extractValueDescription(slider, runtime: runtime))
        }
        /// The reading after a move, or the old one when nothing moved.
        func firstMovement(after old: SliderReading) -> SliderReading {
            for _ in 0..<polls {
                if let now = read(), now.raw != old.raw { return now }
                wait()
            }
            return old
        }
        // A changed raw value is enough to continue travelling. At the destination
        // require the *pair* to hold for 300 ms, restarting on any change.
        func held(_ candidate: SliderReading) -> SliderReading? {
            var last = candidate, consecutive = 0
            for _ in 0..<20 {
                sampleDelay()
                guard let sample = read() else { return nil }
                consecutive = sample == last ? consecutive + 1 : 0
                last = sample
                if consecutive == 6 { return last }
            }
            return nil
        }
        guard let range = AXValueExtractors.extractSliderRange(slider, runtime: runtime), range.max > range.min,
              var now = read(), expectedStart == nil || expectedStart == now, var left = distance(now) else { return .stopped(nil) }
        // LB-107 measured 0 dB at this raw send value. AXValue normally
        // moves just one step, but even a direct set must not ask for boost.
        let upper = sendTarget.map { $0 <= 0 ? min(range.max, 1_509_949_696) : range.max } ?? range.max

        // An offset can survive every 1 dB step (e.g. -12.1 to -11.1).
        // Only a bracket with BOTH ends off the measured send scale qualifies.
        // This is a terminal branch, so a second miss cannot start another trip.
        func realignSend(_ start: SliderReading, other: SliderReading) -> SliderStepResult? {
            guard let target = sendTarget, target.isFinite, target <= -6,
                  LevelScale.send.neighbours(of: target).isEmpty,
                  let a = start.text.flatMap(level), let b = other.text.flatMap(level),
                  min(a, b) < target, target < max(a, b),
                  !LevelScale.send.neighbours(of: a).isEmpty,
                  !LevelScale.send.neighbours(of: b).isEmpty else { return nil }

            var point = start, db = a, ascending = true
            // Fewer than 70 measured steps from the bottom to the fine band,
            // plus margin for crossing the boundary and returning.
            for _ in 0..<160 {
                if ascending && db > -6 {
                    guard db <= 0, LevelScale.send.neighbours(of: db).isEmpty,
                          held(point) == point else { return .stopped(point) }
                    ascending = false
                }
                guard isCurrent(), read() == point else { return .stopped(nil) }
                willMove()
                _ = AXHelpers.setAttribute(slider, kAXValueAttribute as String,
                                           NSNumber(value: ascending ? upper : range.min), runtime: runtime)
                let next = firstMovement(after: point)
                guard let value = next.text.flatMap(level), value <= 0,
                      (ascending ? value > db : value < db) else { return .stopped(next) }
                if !ascending && value <= target {
                    guard let final = held(next), let actual = final.text.flatMap(level),
                          isCurrent(), read() == final else { return .stopped(nil) }
                    if actual == target { return .reached(final) }
                    if actual < target { return .nearest(final, other: point) }
                    return .stopped(final)
                }
                (point, db) = (next, value)
            }
            return .stopped(point)
        }

        var coarse = true
        for move in 0..<80 {
            if left == 0 {
                if !verifyLevel { return .reached(now) }
                guard let stable = held(now), let gap = distance(stable), isCurrent(), read() == stable else {
                    return .stopped(nil)
                }
                if gap == 0 { return .reached(stable) }
                // Correct at most a tenth of a dB once, only after our own move.
                guard move > 0, abs(gap) <= 0.100001 else { return .stopped(stable) }
                willMove()
                _ = AXHelpers.setAttribute(slider, kAXValueAttribute as String,
                                           NSNumber(value: gap > 0 ? upper : range.min), runtime: runtime)
                guard let final = held(firstMovement(after: stable)), let remaining = distance(final),
                      isCurrent(), read() == final else { return .stopped(nil) }
                if remaining == 0 { return .reached(final) }
                if (remaining > 0) != (gap > 0) {
                    return realignSend(final, other: stable) ?? .nearest(final, other: stable)
                }
                return .stopped(final)
            }
            guard isCurrent() else { return .stopped(now) }
            willMove()
            let up = left > 0
            if up, let sendTarget, sendTarget <= 0, let db = now.text.flatMap(level), db >= -1 {
                coarse = false
            }
            if coarse {
                _ = AXHelpers.performAction(slider, up ? kAXIncrementAction : kAXDecrementAction, runtime: runtime)
            } else {
                _ = AXHelpers.setAttribute(slider, kAXValueAttribute as String,
                                           NSNumber(value: up ? upper : range.min), runtime: runtime)
            }
            let next = firstMovement(after: now)
            guard next != now, let nextLeft = distance(next) else {
                // At a rail ten steps do not fit; single steps may.
                if next == now, coarse { coarse = false; continue }
                return .stopped(next)
            }
            let crossed = (nextLeft > 0) != up && nextLeft != 0
            if crossed, !coarse {
                guard held(next) == next else { return .stopped(nil) }
                if let recovered = realignSend(next, other: now) { return recovered }
                if abs(nextLeft) <= abs(left) { return .nearest(next, other: now) }
                guard isCurrent() else { return .stopped(next) }
                _ = AXHelpers.setAttribute(slider, kAXValueAttribute as String,
                                           NSNumber(value: up ? range.min : upper), runtime: runtime)
                let back = firstMovement(after: next)
                return back == now && held(back) == back ? .nearest(back, other: next) : .stopped(back)
            }
            if crossed { coarse = false }
            (now, left) = (next, nextLeft)
        }
        return .stopped(now)
    }

    /// A level as Logic writes it in any of its languages: `-6.0 dB`, `+0.7dB`, `0.0 分貝`, `-95.0`, `-∞`. The
    /// decimal mark and the minus sign can be those of the system region, as in `-6,0`.
    static func level(_ text: String) -> Double? {
        var bare = text.trimmingCharacters(in: .whitespaces)
        for unit in AXLocalePolicy.levelUnit.labels {
            guard let found = bare.range(of: unit, options: [.caseInsensitive, .anchored, .backwards]) else { continue }
            bare = bare[..<found.lowerBound].trimmingCharacters(in: .whitespaces)
            break
        }
        bare = bare.replacingOccurrences(of: "\u{2212}", with: "-").replacingOccurrences(of: ",", with: ".")
        if bare == "-∞" { return -.infinity }
        guard let value = Double(bare), value.isFinite else { return nil }
        return value
    }

    /// The one spelling of a level in requests and answers: Logic's, without `dB` and plus sign.
    static func levelText(_ level: Double) -> String { level == -.infinity ? "-∞" : String(format: "%.1f", level) }

    /// How far `text` lies below `target` in dB; `-∞` is as far as any level can be.
    static func levelDistance(from text: String?, to target: Double) -> Double? {
        guard let level = text.flatMap(level) else { return nil }
        return level == target ? 0 : max(-1_000, min(1_000, target - level))
    }

    /// Logic 13.0's measured scale (LB-107) identifies invalid requests and
    /// off-grid send steps. Only the held control reading establishes success.
    enum LevelScale {
        case fader, send

        /// Every level in tenths of a dB above `-∞`, from -95.0 to +6.0.
        private var tenths: [Int] {
            let bands: [(from: Int, step: Int)] = self == .fader
                ? [(-950, 50), (-600, 20), (-420, 10), (-300, 5), (-180, 2), (-60, 1)]
                : [(-950, 20), (-490, 10), (-60, 1)]
            var all: [Int] = []
            for (index, band) in bands.enumerated() {
                let end = index + 1 < bands.count ? bands[index + 1].from : 61
                all += stride(from: band.from, to: end, by: band.step)
            }
            return all
        }

        /// The steps on either side of a level the control has no step for; empty when it has one.
        func neighbours(of level: Double) -> [String] {
            if level == -.infinity { return [] }
            let all = tenths, wanted = level * 10
            if all.contains(where: { abs(Double($0) - wanted) < 1e-6 }) { return [] }
            let below = all.last { Double($0) < wanted }.map { AccessibilityChannel.levelText(Double($0) / 10) } ?? "-∞"
            let above = all.first { Double($0) > wanted }.map { AccessibilityChannel.levelText(Double($0) / 10) }
            return [below] + (above.map { [$0] } ?? [])
        }
    }

    /// The refusal for a level without a step, or nil. Nothing has moved.
    static func levelBetweenSteps(_ level: Double, on scale: LevelScale, extras: [String: Any]) -> ChannelResult? {
        let steps = scale.neighbours(of: level)
        guard !steps.isEmpty else { return nil }
        return .error(HonestContract.encodeStateC(error: .invalidParams,
            hint: "Logic has no step at \(levelText(level)) dB here; the next ones are " + steps.joined(separator: " and ")
                + ". Nothing was moved.",
            extras: extras.merging(["neighbouring_levels": steps, "write_attempted": false]) { _, new in new }))
    }
}
