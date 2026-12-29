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

    static func plan(_ op: OfflineProjectEditor.Operation, proof: FlexPitchProof,
                     original: LogicProjectData, edited: LogicProjectData) -> Self? {
        guard let tempo = original.tempo(), tempo.eventCount == 1, tempo.bpm.isFinite, tempo.bpm >= 1 else { return nil }
        let scale = 48000 * 60 / (960 * tempo.bpm)
        func span(_ data: LogicProjectData, _ index: Int) -> (LogicProjectData.FlexNote, Range<Int>)? {
            guard let region = try? data.regionEntry(proof.region) else { return nil }
            let notes = data.flexNotes(entryHead: region.entryHead, regionStart: region.start)
            guard notes.indices.contains(index), data.flexAnalysisIssue(region, notes: notes) == nil else { return nil }
            let n = notes[index], next = n.at + LogicProjectData.FlexLayout.block
            func tick(_ at: Int) -> Double {
                let whole = Int32(bitPattern: UInt32(LogicProjectData.u32(data.bytes, at + 12)))
                return Double(whole) + Double(LogicProjectData.u16(data.bytes, at + 10)) / 65536
            }
            let start = tick(n.at), frames = LogicProjectData.u32(data.bytes, next) - n.frame
            let end = start + (tick(next) - start) * Double(n.frames) / Double(frames)
            guard let lo = Int(exactly: (start * scale).rounded()), let hi = Int(exactly: (end * scale).rounded()),
                  lo >= 0, hi > lo, hi <= 2_880_000 else { return nil }
            return (n, lo..<hi)
        }
        let i = proof.number - 1
        guard let (x, a) = span(original, i), let (y, b) = span(edited, i) else { return nil }
        let change: Change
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
                guard let (_, second) = span(split ? edited : original, i + 1),
                      abs(first.upperBound - second.lowerBound) <= 2, first.lowerBound < second.upperBound else { return nil }
                let pair = first.lowerBound..<second.upperBound
                return Self(before: split ? a : pair, after: split ? pair : b,
                            change: .boundary(split: split, at: second.lowerBound))
            default: change = .timing
            }
        default: return nil
        }
        return Self(before: a, after: b, change: change)
    }

    struct Reading {
        let edges: Range<Int>
        let level: Double
        let pitch: [Double]
    }

    // Look beyond both edges, including silence. Never substitute a saved
    // marker for an acoustic edge. Require one continuous voiced interior.
    static func measure(_ samples: [Float], near span: Range<Int>) -> Reading? {
        let lo = max(0, span.lowerBound - 1920), hi = min(samples.count, span.upperBound + 1920)
        guard lo < hi, span.count >= 7680, span.count <= 480000 else { return nil }
        let search = samples[lo..<hi]
        guard search.allSatisfy({ $0.isFinite && abs($0) < 1 }),
              let first = search.firstIndex(where: { abs($0) > 0.005 }),
              let last = search.lastIndex(where: { abs($0) > 0.005 }),
              first > lo, last + 1 < hi, last - first >= 6720 else { return nil }
        let edges = first..<(last + 1)
        let power = samples[edges].reduce(0.0) { $0 + Double($1) * Double($1) }
        var course = [Double]()
        // 30 ms windows at a 5 ms hop. Anchor both courses to the same
        // saved time grid so a different attack cannot shift a vibrato cycle.
        for center in stride(from: span.lowerBound + 1680, through: span.upperBound - 1680, by: 240) {
            guard !Task.isCancelled, center - 720 >= first, center + 720 <= last + 1,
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
        func reading(_ audio: Audio, _ span: Range<Int>) -> Reading? {
            let range = (audio.region + span.lowerBound)..<(audio.region + span.upperBound)
            guard range.upperBound <= audio.left.count,
                  range.allSatisfy({ abs(audio.left[$0] - audio.right[$0]) < 0.0001 }),
                  let r = Self.measure(audio.left, near: range) else { return nil }
            let edges = (r.edges.lowerBound - audio.region)..<(r.edges.upperBound - audio.region)
            return Reading(edges: edges, level: r.level, pitch: r.pitch)
        }
        guard a.region >= 0, a.region + max(before.upperBound, after.upperBound) <= a.left.count else { return nil }
        for i in a.left.indices {
            let frame = i - a.region
            if before.contains(frame) || after.contains(frame) {
                if case .timing = change {
                    // Outside the possible acoustic edges (10 ms), the other
                    // bounce must be silent on both channels.
                    if frame < before.lowerBound - 480 || frame >= before.upperBound + 480 {
                        guard abs(a.left[i]) <= 0.005, abs(a.right[i]) <= 0.005 else { throw mismatch }
                    }
                    if frame < after.lowerBound - 480 || frame >= after.upperBound + 480 {
                        guard abs(b.left[i]) <= 0.005, abs(b.right[i]) <= 0.005 else { throw mismatch }
                    }
                }
                continue
            }
            guard a.left[i] == b.left[i], a.right[i] == b.right[i] else { throw mismatch }
        }
        guard let x = reading(a, before), let y = reading(b, after) else { return nil }
        func close(_ measured: Range<Int>, _ expected: Range<Int>) -> Bool {
            abs(measured.lowerBound - expected.lowerBound) <= 480 && abs(measured.upperBound - expected.upperBound) <= 480
        }
        guard close(x.edges, before), close(y.edges, after),
              abs((y.edges.lowerBound - x.edges.lowerBound) - (after.lowerBound - before.lowerBound)) <= 480,
              abs((y.edges.upperBound - x.edges.upperBound) - (after.upperBound - before.upperBound)) <= 480 else { throw mismatch }
        var result: [String: Any] = ["before_frames": [x.edges.lowerBound, x.edges.upperBound],
                                     "after_frames": [y.edges.lowerBound, y.edges.upperBound], "sample_rate": 48000]
        switch change {
        case .gain(let db):
            guard abs(db) > 0.5 else { return nil }
            guard abs(y.level - x.level - db) <= 0.5 else { throw mismatch }
            result["before_dbfs"] = x.level
            result["after_dbfs"] = y.level
            result["delta_db"] = y.level - x.level
        case .timing:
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
            guard abs(cut - at) <= 480 else { throw mismatch }
            for (i, pitch) in pair.enumerated() where abs(i-index) > 3 {
                guard abs(pitch - (i < index ? left : right)) <= 0.15 else { throw mismatch }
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
                for (p, q) in zip(source, target) {
                    guard abs(q - mean - (p - mean) * ratio) <= 0.15 else { throw mismatch }
                }
            } else if case let .drift(start, by) = change {
                // Test the signed excursion at the requested end and its
                // return to the unaffected end without fitting a curve.
                guard abs(by) > 0.15 else { return nil }
                let course = start ? delta : Array(delta.reversed())
                guard abs(course[0] - by) <= 0.15, abs(course[course.count - 1]) <= 0.15 else { throw mismatch }
                var closest = abs(by)
                for d in course {
                    guard (by > 0 ? d : -d) >= -0.15, abs(d) <= closest + 0.15 else { throw mismatch }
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
