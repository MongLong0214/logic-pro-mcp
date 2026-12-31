import Foundation

/// One isolated note in two verified 48 kHz project bounces. All positions
/// below are sample frames relative to the start of the region.
struct FlexNoteSound {
    struct Audio: Sendable {
        let left, right: [Float]
        let region: Int
    }

    enum Change {
        case gain(Double)
        case timing
        case boundary(split: Bool, at: Int)
        case vibrato(from: Double, to: Double)
        case drift(start: Bool, by: Double)
    }

    let before, after: Range<Int>
    let change: Change
    var othersBefore: [Range<Int>] = []
    var othersAfter: [Range<Int>] = []
    var movement: (start: Double, end: Double)? = nil

    static func plan(_ op: OfflineProjectEditor.Operation, proof: FlexPitchProof,
                     original: LogicProjectData, edited: LogicProjectData) -> Self? {
        guard let tempo = original.tempo(), tempo.eventCount == 1, tempo.bpm.isFinite, tempo.bpm >= 1 else { return nil }
        let scale = 48000 * 60 / (960 * tempo.bpm)
        func notes(_ data: LogicProjectData) -> [LogicProjectData.FlexNote]? {
            guard let region = try? data.regionEntry(proof.region) else { return nil }
            let notes = data.flexNotes(entryHead: region.entryHead, regionStart: region.start)
            return data.flexAnalysisIssue(region, notes: notes) == nil ? notes : nil
        }
        func span(_ data: LogicProjectData, _ n: LogicProjectData.FlexNote) -> Range<Int>? {
            let next = n.at + LogicProjectData.FlexLayout.block
            func tick(_ at: Int) -> Double {
                let whole = Int32(bitPattern: UInt32(LogicProjectData.u32(data.bytes, at + 12)))
                return Double(whole) + Double(LogicProjectData.u16(data.bytes, at + 10)) / 65536
            }
            let start = tick(n.at), frames = LogicProjectData.u32(data.bytes, next) - n.frame
            let end = start + (tick(next) - start) * Double(n.frames) / Double(frames)
            guard let lo = Int(exactly: (start * scale).rounded()), let hi = Int(exactly: (end * scale).rounded()),
                  lo >= 0, hi > lo, hi <= 2_880_000 else { return nil }
            return lo..<hi
        }
        let i = proof.number - 1
        guard let old = notes(original), let new = notes(edited),
              old.indices.contains(i), new.indices.contains(i) else { return nil }
        let oldSpans = old.compactMap { span(original, $0) }
        let newSpans = new.compactMap { span(edited, $0) }
        guard oldSpans.count == old.count, newSpans.count == new.count else { return nil }
        let x = old[i], y = new[i], a = oldSpans[i], b = newSpans[i]
        func others(_ spans: [Range<Int>], pair: Bool = false) -> [Range<Int>] {
            spans.indices.compactMap { $0 == i || (pair && $0 == i + 1) ? nil : spans[$0] }
        }
        let change: Change
        var requested: (start: Double, end: Double)? = nil
        switch op {
        case let .timeline(.flexNotes(_, _, _, changes)) where changes.count == 1:
            switch changes[0] {
            case .gain: change = .gain(y.gain - x.gain)
            case .vibrato: change = .vibrato(from: 1 + x.vibrato, to: 1 + y.vibrato)
            case .driftIn: change = .drift(start: true, by: y.driftIn - x.driftIn)
            case .driftOut: change = .drift(start: false, by: y.driftOut - x.driftOut)
            default: return nil
            }
        case let .timeline(.flexTiming(_, _, edit)):
            switch edit {
            case .split, .merge:
                let split: Bool
                if case .split = edit { split = true } else { split = false }
                let first = split ? b : a
                let spans = split ? newSpans : oldSpans
                guard spans.indices.contains(i + 1) else { return nil }
                let second = spans[i + 1]
                guard abs(first.upperBound - second.lowerBound) <= 2, first.lowerBound < second.upperBound else { return nil }
                let pair = first.lowerBound..<second.upperBound
                return Self(before: split ? a : pair, after: split ? pair : b,
                            change: .boundary(split: split, at: second.lowerBound),
                            othersBefore: others(oldSpans, pair: !split), othersAfter: others(newSpans, pair: split))
            case .move(let ticks): requested = (Double(ticks) * scale, Double(ticks) * scale)
            case .start(let ticks): requested = (Double(ticks) * scale, 0)
            case .end(let ticks): requested = (0, Double(ticks) * scale)
            }
            change = .timing
        default: return nil
        }
        return Self(before: a, after: b, change: change, othersBefore: others(oldSpans), othersAfter: others(newSpans),
                    movement: requested)
    }

    struct Reading {
        let edges: Range<Int>
        let level: Double
        let pitch: [Double]
    }

    // One 24-bit quantization step per channel.
    private static func quietFrame(_ left: Float, _ right: Float, steps: Float = 1) -> Bool {
        max(abs(left), abs(right)) <= steps / 8388608
    }

    // One millisecond of stereo silence separates islands. A zero crossing
    // alone cannot end a tone, and the end of the bounce proves nothing.
    private static func island(_ samples: [Float], near span: Range<Int>, right: [Float]? = nil) -> Range<Int>? {
        let other = right ?? samples
        guard samples.count == other.count, span.lowerBound >= 0, span.upperBound <= samples.count,
              (7680...480000).contains(span.count) else { return nil }
        let center = span.lowerBound + span.count / 2
        func edge(_ step: Int) -> Int? {
            var quiet = 0, i = center
            while samples.indices.contains(i) {
                quiet = quietFrame(samples[i], other[i]) ? quiet + 1 : 0
                if quiet == 48 { return i - step * quiet }
                i += step
            }
            return nil
        }
        guard let first = edge(-1), let last = edge(1), last >= first else { return nil }
        return first..<(last + 1)
    }

    static func measure(_ samples: [Float], near span: Range<Int>, right: [Float]? = nil) -> Reading? {
        guard let edges = island(samples, near: span, right: right), edges.count > 6720 else { return nil }
        guard samples[edges].allSatisfy({ $0.isFinite && abs($0) < 1 }) else { return nil }
        let power = samples[edges].reduce(0.0) { $0 + Double($1) * Double($1) }
        var course = [Double]()
        // 30 ms windows at a 5 ms hop. Anchor both courses to the same
        // saved time grid so a different attack cannot shift a vibrato cycle.
        for center in stride(from: span.lowerBound + 1680, through: span.upperBound - 1680, by: 240) {
            guard !Task.isCancelled, center - 720 >= edges.lowerBound, center + 720 <= edges.upperBound,
                  let tone = FlexPitchTone.window(samples[(center-720)..<(center+720)].map(Double.init), rate: 48000)
            else { return nil }
            course.append(69 + 12 * log2(tone.hz / 440))
        }
        return Reading(edges: edges, level: 10 * log10(power / Double(edges.count)), pitch: course)
    }

    func compare(_ a: Audio, _ b: Audio) throws -> [String: Any]? {
        let mismatch = LogicProjectData.Failure.outOfRange("Flex bounce disagrees with the edit or changed outside the note")
        guard a.region == b.region, a.left.count == b.left.count, a.right.count == a.left.count,
              b.right.count == b.left.count else { throw mismatch }
        func reading(_ audio: Audio, _ span: Range<Int>, _ others: [Range<Int>]) -> Reading? {
            let range = (audio.region + span.lowerBound)..<(audio.region + span.upperBound)
            guard let r = Self.measure(audio.left, near: range, right: audio.right) else { return nil }
            let edges = (r.edges.lowerBound - audio.region)..<(r.edges.upperBound - audio.region)
            guard !others.contains(where: { $0.overlaps(edges) }) else { return nil }
            return Reading(edges: edges, level: r.level, pitch: r.pitch)
        }
        guard a.region >= 0, a.region + max(before.upperBound, after.upperBound) <= a.left.count,
              let x = reading(a, before, othersBefore), let y = reading(b, after, othersAfter) else { return nil }
        guard othersBefore.count == othersAfter.count else { throw mismatch }
        let targetNumber = 1 + othersBefore.filter { $0.lowerBound < before.lowerBound }.count
        func check(_ number: Int, _ delta: Double, _ limit: Double, _ unit: String) throws {
            if abs(delta) > limit {
                throw LogicProjectData.Failure.outOfRange("Flex note \(number) differs by \(delta) \(unit)")
            }
        }
        func bounds(_ audio: Audio, _ r: Range<Int>) -> Range<Int>? {
            let grid = (audio.region + r.lowerBound)..<(audio.region + r.upperBound)
            return Self.island(audio.left, near: grid, right: audio.right)
        }
        var islands = [(x.edges, y.edges)]
        let prefix = min(x.edges.lowerBound, y.edges.lowerBound)
        let exactPrefix: Bool
        switch change {
        case .gain, .vibrato: exactPrefix = true
        default: exactPrefix = false
        }
        // Compare absolute attacks before sampling pitch. A late attack can
        // otherwise miss the first pitch window and be reported as unread.
        for (index, span) in othersBefore.enumerated() {
            let later = othersAfter[index]
            var number = index + 1
            if span.lowerBound > before.lowerBound {
                number += 1
                if case .boundary(false, _) = change { number += 1 }
            }
            guard let u = bounds(a, span), let v = bounds(b, later) else { return nil }
            try check(number, Double(v.lowerBound - u.lowerBound), 480, "frames at start")
            try check(number, Double(v.upperBound - u.upperBound), 480, "frames at end")
            try check(number, Double(later.lowerBound - span.lowerBound), 480, "saved frames at start")
            try check(number, Double(later.upperBound - span.upperBound), 480, "saved frames at end")
            guard let old = reading(a, span, [before]), let new = reading(b, span, [after]),
                  old.pitch.count == new.pitch.count else { return nil }
            try check(number, new.level - old.level, 0.5, "dB")
            for (p, q) in zip(old.pitch, new.pitch) { try check(number, q - p, 0.15, "semitones") }
            islands.append((old.edges, new.edges))
        }
        // Mark each bounce separately so a disappearing attack must become
        // silence. No extra sound is allowed in a gap or beyond the last note.
        var mask = [UInt8](repeating: 0, count: a.left.count)
        for (old, new) in islands {
            for (audio, range, bit) in [(a, old, UInt8(1)), (b, new, UInt8(2))] {
                let lo = audio.region + range.lowerBound, hi = audio.region + range.upperBound
                // A single-channel sample cannot extend a mono note.
                for i in [lo, hi - 1] {
                    guard audio.left[i] != 0, audio.right[i] != 0 else { throw mismatch }
                }
                for i in lo..<hi {
                    guard mask[i] & bit == 0, abs(audio.left[i] - audio.right[i]) < 0.0001 else { return nil }
                    mask[i] |= bit
                }
                for i in max(0, lo - 480)..<lo { mask[i] |= 4 }
                for i in hi..<min(mask.count, hi + 480) { mask[i] |= 4 }
            }
        }
        for i in a.left.indices {
            let same = a.left[i].bitPattern == b.left[i].bitPattern && a.right[i].bitPattern == b.right[i].bitPattern
            if same && mask[i] & 3 == 0 { continue }
            if !same && exactPrefix && i < a.region + prefix {
                throw LogicProjectData.Failure.outOfRange("Flex PCM changed before the note at frame \(i)")
            }
            switch mask[i] & 3 {
            case 1: guard Self.quietFrame(b.left[i], b.right[i]) else { throw mismatch }
            case 2: guard Self.quietFrame(a.left[i], a.right[i]) else { throw mismatch }
            case 0:
                guard mask[i] & 4 != 0, a.left[i] == a.right[i], b.left[i] == b.right[i],
                      // Logic draws a note's edge anew: 13 frames of -100 dBFS came 161 frames before an attack (#305).
                      // Where the edge itself may lie, less than one 16-bit step is no other sound.
                      Self.quietFrame(a.left[i], a.right[i], steps: 256), Self.quietFrame(b.left[i], b.right[i], steps: 256) else {
                    throw LogicProjectData.Failure.outOfRange("Flex PCM changed outside notes at frame \(i)")
                }
            default: break
            }
        }
        let startDelta = Double(y.edges.lowerBound - x.edges.lowerBound)
        let endDelta = Double(y.edges.upperBound - x.edges.upperBound)
        try check(targetNumber, startDelta - Double(after.lowerBound - before.lowerBound), 480, "frames at start")
        try check(targetNumber, endDelta - Double(after.upperBound - before.upperBound), 480, "frames at end")
        var result: [String: Any] = ["before_frames": [x.edges.lowerBound, x.edges.upperBound],
                                     "after_frames": [y.edges.lowerBound, y.edges.upperBound], "sample_rate": 48000]
        switch change {
        case .gain(let db):
            guard abs(db) > 0.5 else { return nil }
            try check(targetNumber, y.level - x.level - db, 0.5, "dB from requested gain")
            result["before_dbfs"] = x.level
            result["after_dbfs"] = y.level
            result["delta_db"] = y.level - x.level
        case .timing:
            if let movement {
                try check(targetNumber, startDelta - movement.start, 480, "frames from requested start")
                try check(targetNumber, endDelta - movement.end, 480, "frames from requested end")
            }
            guard max(abs(before.lowerBound - after.lowerBound), abs(before.upperBound - after.upperBound)) > 480
            else { return nil }
        case .boundary(let split, let at):
            // A split of an unchanged sustained tone is inaudible. Require a
            // pitch step in the pair and a continuous pitch in the single note.
            let pair = split ? y.pitch : x.pitch, single = split ? x.pitch : y.pitch
            let left = pair.prefix(6).reduce(0, +) / 6, right = pair.suffix(6).reduce(0, +) / 6
            guard abs(right - left) > 0.3, let low = single.min(), let high = single.max(),
                  high - low <= 0.15, abs(single[0] - left) <= 0.15,
                  let index = pair.firstIndex(where: { abs($0 - right) < abs($0 - left) }) else { return nil }
            let cut = (split ? after : before).lowerBound + 1680 + 240 * index
            try check(targetNumber, Double(cut - at), 480, "frames at boundary")
            for (i, pitch) in pair.enumerated() where abs(i-index) > 3 {
                try check(targetNumber, pitch - (i < index ? left : right), 0.15, "semitones at boundary")
            }
            result["boundary_frame"] = cut
        case .vibrato, .drift:
            guard x.pitch.count == y.pitch.count else { return nil }
            let delta = zip(y.pitch, x.pitch).map { $0 - $1 }
            if case let .vibrato(from, to) = change {
                let source = from >= to ? x.pitch : y.pitch, target = from >= to ? y.pitch : x.pitch
                guard max(from, to) > 0 else { return nil }
                let ratio = min(from, to) / max(from, to)
                let mean = source.reduce(0, +) / Double(source.count)
                guard source.contains(where: { abs(($0 - mean) * (1 - ratio)) > 0.15 }) else { return nil }
                // Logic scales its own pitch curve, which was measured 7.5 ms behind the sound (#305): the
                // change may lie as far off in time as an edge may, 480 frames, and must fit everywhere then.
                let last = source.count - 1
                func error(late: Double) -> Double {
                    target.indices.map { i in
                        let x = min(max(Double(i) - late / 240, 0), Double(last))
                        let j = min(Int(x), last - 1)
                        let curve = source[j] + (x - Double(j)) * (source[j + 1] - source[j])
                        return abs(target[i] - (source[i] - (curve - mean) * (1 - ratio)))
                    }.max() ?? 0
                }
                guard last > 0 else { return nil }
                let left = stride(from: -480.0, through: 480, by: 60).map(error(late:)).min() ?? 0
                try check(targetNumber, left, 0.15, "semitones from requested vibrato")
            } else if case let .drift(start, by) = change {
                // Test the signed excursion at the requested end and its
                // return to the unaffected end without fitting a curve.
                guard abs(by) > 0.15 else { return nil }
                let course = start ? delta : Array(delta.reversed())
                try check(targetNumber, course[0] - by, 0.15, "semitones from requested drift")
                try check(targetNumber, course[course.count - 1], 0.15, "semitones at opposite edge")
                var closest = abs(by)
                for d in course {
                    try check(targetNumber, max(0, by > 0 ? -d : d, abs(d) - closest), 0.15, "semitones off drift course")
                    closest = min(closest, abs(d))
                }
            }
            result["before_pitch"] = x.pitch
            result["after_pitch"] = y.pitch
            result["hop_frames"] = 240
            result["first_center_frames"] = 1680
        }
        return result
    }
}
