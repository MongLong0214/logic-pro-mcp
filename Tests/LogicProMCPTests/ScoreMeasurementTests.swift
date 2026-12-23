import AVFoundation
import Foundation
import Testing
@testable import LogicProMCP

@Suite(.serialized)
struct ScoreMeasurementTests {
    typealias Measure = ScoreMeasurement
    typealias Samples = ScorePCM.Block

    private func signal(_ frames: Int = 48_000, hz: Double = 440, harmonic: Int = 3,
                        gain: Double = 0.15, delay: Int = 0, pan: Double = 0.5) -> Samples {
        var x = ScorePCM.empty(frames)
        for i in 0..<frames {
            let t = (i - delay) % 24_000 - 4800
            guard t >= 0, t < 14_400 else { continue }
            let phase = 2 * Double.pi * hz * Double(t) / 48_000
            let envelope = min(1, Double(min(t, 14_400-t)) / 240)
            x[0][i] = gain * envelope * (sin(phase) + 0.4 * sin(Double(harmonic) * phase))
            x[1][i] = pan * x[0][i]
        }
        return x
    }

    private func pcm(_ samples: Samples, rate: Int = 48_000) -> ScorePCM {
        ScorePCM(rate: rate, count: samples[0].count) { range in
            var buffer = ScorePCM.empty(range.count)
            let lo = max(0, range.lowerBound), hi = min(range.upperBound, samples[0].count)
            if hi > lo {
                for ch in 0..<2 {
                    buffer[ch].replaceSubrange((lo - range.lowerBound)..<(hi - range.lowerBound),
                                               with: samples[ch][lo..<hi])
                }
            }
            return buffer
        }
    }

    private func compare(_ r: Samples, _ y: Samples, stem: Bool = false,
                         bars: [Int] = [0, 24_000, 48_000], issue1750: Bool = false) throws -> Measure.Comparison {
        try ScoreComparison.compare(pcm(r), pcm(y),
            binding: .init(id: "part", hash: "fixture", pcmHash: "fixture", tonal: stem, sampleRate: 48_000, frames: r[0].count),
            mix: !stem, bars: bars, hash: "candidate", issue1750: issue1750)
    }

    private func write(_ samples: Samples, to url: URL, rate: Double = 48_000) throws {
        let fmt = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        var settings = fmt.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let count = AVAudioFrameCount(samples[0].count)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: count))
        buffer.frameLength = count
        let data = try #require(buffer.floatChannelData)
        for ch in 0..<2 {
            for i in samples[ch].indices { data[ch][i] = Float(samples[ch][i]) }
        }
        try file.write(from: buffer)
    }

    @Test func independentStandards() throws {
        // EBU Tech 3341 (2023), Table 1, cases 1–4, 15–17.
        let programmes: [[(Int, Double)]] = [
            [(20, -23)], [(20, -33)], [(10, -36), (60, -23), (10, -36)],
            [(10, -72), (10, -36), (60, -23), (10, -36), (10, -72)]
        ]
        for (index, programme) in programmes.enumerated() {
            let length = programme.reduce(0) { $0 + $1.0 * 48_000 }
            var meter = ScoreLoudness(count: length, boundaries: [0, length])
            for (seconds, db) in programme {
                let gain = pow(10, db / 20)
                let sine = (0..<48_000).map { gain * sin(Double($0) * .pi / 24) }
                for _ in 0..<seconds { meter.consume([sine, sine]) }
            }
            let result = try meter.result()
            print("EBU \(index+1) integrated \(result.integrated) LUFS")
            #expect(abs(result.integrated - (index == 1 ? -33 : -23)) <= 0.1)
            #expect(!result.ungated)
            if index < 2 { #expect(abs(result.local[0] - result.integrated) <= 0.1) }
        }
        let peaks: [(Double, Double)] = [(4, 0), (4, 45), (6, 60)]
        for (period, degrees) in peaks {
            var meter = ScoreLoudness(count: 48_000, boundaries: [0, 48_000])
            var tone = [Double](repeating: 0, count: 48_000)
            let phase = Double.pi * degrees / 180.0
            let step = 2.0 * Double.pi / period
            for i in tone.indices {
                let edge = Double(min(i, 47_999 - i))
                let taper = min(1.0, edge / 480.0)
                tone[i] = 0.5 * taper * sin(Double(i) * step + phase)
            }
            meter.consume([tone, tone])
            let peak = try meter.result().truePeak
            print("EBU fs/\(period) phase \(degrees) peak \(peak) dBTP")
            #expect((-6.4 ... -5.8).contains(peak))
        }
    }

    @Test func knownErrors() throws {
        let r = signal()
        let identity = try compare(r, r, stem: true)
        #expect(identity.pass)
        #expect(identity.bars.allSatisfy { $0.shortDB == 0 && $0.longDB == 0 && $0.pitchCents == 0 })
        #expect(identity.bars.allSatisfy { $0.matchedAttacks == 1 && $0.onsetF1 == 1 })
        let gain = try compare(r, signal(gain: 0.15 * pow(10, 3.0/20)))
        print("gain \(gain.bars[0]) integrated \(gain.integratedLU) peak \(gain.peakDB)")
        #expect(!gain.pass)
        #expect(gain.failed.contains("integrated_lu") && gain.failed.contains("true_peak_db"))
        for bar in gain.bars {
            #expect(abs((bar.shortDB ?? 0) - 3) < 0.001)
            #expect(abs((bar.longDB ?? 0) - 3) < 0.001)
            #expect(abs((bar.levelLU ?? 0) - 3) < 0.001)
            #expect(bar.failed.contains("level_lu"))
        }
        let late = try compare(r, signal(delay: 1680))
        print("shift \(late.bars[0])")
        #expect(late.bars.allSatisfy { $0.failed.contains("onset_f1") && $0.onsetF1 == 0 })
        let drift = try compare(r, signal(delay: 720))
        #expect(drift.bars[0].failed.contains("timing_ms"))
        #expect(drift.bars[0].timingMS == 15)
        let timbre = try compare(r, signal(harmonic: 2), stem: true)
        #expect(timbre.bars[0].failed.contains("missing_partial"))
        #expect(timbre.bars[0].failed.contains("long_db"))
        #expect(abs(timbre.integratedLU) < 0.5)
        let compensated = signal(harmonic: 2, gain: 0.15 * pow(10, (timbre.referenceLUFS - timbre.candidateLUFS) / 20))
        let adjusted = try compare(r, compensated, stem: true)
        #expect(adjusted.integratedLU < 0.001 && !adjusted.pass)
        #expect(adjusted.bars[0].failed.contains("missing_partial"))
        let pitch = try compare(r, signal(hz: 440 * exp2(25.0/1200)), stem: true)
        print("pitch \(pitch.bars[0]) timbre \(timbre.bars[0])")
        #expect(pitch.bars.allSatisfy { $0.failed.contains("pitch_cents") })
        #expect(abs((pitch.bars[0].pitchCents ?? 0) - 25) < 1)
        let swapped = try compare(r, [r[1], r[0]])
        #expect(swapped.bars[0].failed.contains("balance_db"))
        let inverted = try compare(r, [r[0], r[1].map { -$0 }])
        #expect(inverted.bars[0].failed.contains("correlation"))
        let left = signal(pan: 0)
        let oneSided = try compare(left, left)
        #expect(oneSided.pass && oneSided.bars[0].correlation == nil)
        #expect(try compare(left, r).bars[0].failed.contains("channel_silence"))
        #expect(try compare(left, [left[1], left[0]]).bars[0].failed.contains("channel_silence"))
    }

    @Test func strictPublicationRejectsGainAndAnyLengthChange() throws {
        let r = signal()
        #expect(try compare(r, r, issue1750: true).pass)
        let gain = try compare(r, signal(gain: 0.21), issue1750: true)
        #expect(gain.failed.contains("integrated_lu") && gain.failed.contains("true_peak_db"))
        for frames in [47_999, 48_001] {
            #expect(throws: Measure.Failure.incomplete) {
                try compare(r, signal(frames), issue1750: true)
            }
        }
        // Frozen v1 jobs still evaluate a quiet tail.
        #expect(try compare(r, signal(48_001)).pass)
    }

    @Test func strictSilenceAndUnmatchedTiming() throws {
        let r = signal()
        let absent = ScorePCM.empty(48_000)
        for (a, b) in [(r, absent), (signal(delay: 1680), r)] {
            let result = try compare(a, b, issue1750: true)
            #expect(result.bars.allSatisfy { $0.failed.contains("timing_ms") })
        }
        let steady = (0..<48_000).map { 0.1 * sin(Double($0) * .pi / 24) }
        let both = [steady, steady]
        let same = try compare(both, both, issue1750: true)
        #expect(same.bars[1].matchedAttacks == 0 && same.bars[1].failed.isEmpty)
        // 0.002 peak, RMS ~ -91 dBFS over 100 ms.
        var spike = r
        spike[0][123] = 0.002
        #expect(try compare(spike, spike, issue1750: true).bars[0].failed.contains("silence"))
        var leak = absent[0]
        for i in 0..<4800 { leak[i] = 0.0003 }
        let side = try compare([steady, absent[0]], [steady, leak], issue1750: true)
        #expect(side.bars[0].failed.contains("extra_channel_sound"))
    }

    @Test func gapsTailsAndSilence() throws {
        let r = signal()
        var click = r
        click[0][123] = 0.002
        #expect(try compare(r, click).bars[0].failed.contains("silence"))
        let tail = [r[0] + [0, 0.002], r[1] + [0, 0]]
        #expect(try compare(r, tail).bars[1].failed.contains("tail"))
        let silent = ScorePCM.empty(48_000)
        let silence = try compare(silent, silent)
        #expect(silence.ungated && silence.bars[0].onsetF1 == 1 && silence.bars[0].silent)
        let missing = try compare(signal(gain: 0.002), silent, stem: true)
        #expect(!missing.pass && missing.bars[0].failed.contains("onset_f1"))
        #expect(missing.bars[0].missingPartials > 0)
        #expect(throws: Measure.Failure.incomplete) { try compare(r, ScorePCM.empty(47_999)) }
        let short = try compare(r, r, bars: [0, 2400, 6000, 48_000])
        #expect(short.pass && short.bars[1].levelLU == 0)
    }

    @Test func isolatedBarCannotHideInAverage() throws {
        let boundaries = (0...96).map { $0 * 24_000 }
        let r = signal(96 * 24_000)
        var y = r
        for ch in 0..<2 {
            for i in boundaries[60]..<boundaries[61] { y[ch][i] = 0 }
        }
        let result = try compare(r, y, bars: boundaries)
        let failed = result.bars.filter { !$0.failed.isEmpty }.map(\.number)
        print("96 bars, failed \(failed), global LU error \(result.integratedLU)")
        #expect(!result.pass && result.failed.isEmpty)
        // The first 400 ms observation centred in bar 62 still contains
        // 100 ms of the missing note from 61. Never reset windows at bar lines.
        #expect(failed == [61, 62])
        #expect(result.bars[61].failed == ["level_lu"])
        print("boundary level error \(result.bars[61].levelLU ?? -1) LU")

        // Move the same missing note inside a bar, away from both boundaries.
        let isolated = (0...96).map { $0 * 48_000 }
        let long = signal(96 * 48_000)
        var omission = long
        for ch in 0..<2 {
            for i in isolated[60]..<(isolated[60] + 24_000) { omission[ch][i] = 0 }
        }
        let score = try compare(long, omission, bars: isolated)
        let wrong = score.bars.filter { !$0.failed.isEmpty }.map(\.number)
        print("isolated 96 bars, failed \(wrong), global LU error \(score.integratedLU)")
        #expect(!score.pass && score.failed.isEmpty)
        #expect(wrong == [61])
        #expect(score.bars[60].failed.contains("onset_f1"))
    }

    @Test func assignmentAndConversion() throws {
        let pairs = ScoreEvents.match([0, 30, 60], [16, 40], limit: 20)
        #expect(pairs.map { $0.0 } == [0, 1])
        let closest = ScoreEvents.match([0, 30], [17], limit: 20)
        #expect(closest.first?.0 == 1)
        #expect(ScoreEvents.p95((1...20).map(Double.init)) == 19)
        var impulse = ScorePCM.empty(44_100)
        impulse[0][22_050] = 0.5
        let converted = try pcm(impulse, rate: 44_100).converted()
        let center = try converted.read(23_980..<24_020)
        #expect(converted.count == 48_000)
        #expect(center[0].firstIndex(of: center[0].max()!) == 20)
        #expect(center[1].allSatisfy { $0 == 0 })
        #expect(try converted.read(24_000..<24_020)[0] == Array(center[0].suffix(20)))
        let padded = pcm([[0.5, 0.4, 0.3], [0, 0, 0]])
        #expect(try padded.dropping(1).read(-1..<2)[0] == [0, 0.4, 0.3])
    }

    @Test func transientAndBoundary() throws {
        let length = 8 * 48_000
        let r = signal(length)
        var y = r
        for i in 9600..<10_800 {
            let envelope = min(1, Double(min(i - 9600, 10_800 - i)) / 120)
            for ch in 0..<2 { y[ch][i] *= 1 + 2.6 * envelope }
        }
        let bar = try compare(r, y, bars: [0, length]).bars[0]
        print("transient short \(bar.shortDB ?? -1) worst 100 ms \(bar.worst100msDB ?? -1)")
        #expect(bar.failed.contains("worst_100ms_db"))
        #expect((bar.shortDB ?? 100) < 2)

        var reference = ScoreAttacks(), candidate = ScoreAttacks()
        let bands = Array(repeating: 1.0, count: 118)
        let zero = Array(repeating: 0.0, count: 118)
        for frame in 0..<100 {
            reference.observe(frame >= 49 ? bands : zero)
            candidate.observe(frame >= 51 ? bands : zero)
        }
        var bars = [Measure.Bar(number: 1), Measure.Bar(number: 2)]
        reference.compare(to: candidate, boundaries: [0, 12_000, 24_000], bars: &bars)
        #expect(bars[0].matchedAttacks == 1 && bars[0].timingMS == 10)
        #expect(bars[1].extraAttacks.isEmpty && bars[1].onsetF1 == 1)
    }

    @Test func frozenFileContract() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mix = dir.appendingPathComponent("mix.wav")
        let quiet = dir.appendingPathComponent("quiet.wav")
        let candidate = dir.appendingPathComponent("candidate.wav")
        try write(signal(), to: mix)
        try write(signal(gain: 0.003), to: quiet)
        let sources = ["M": mix, "S": quiet]
        let reference = try Measure.freeze(sourceDigest: "revision-1", referenceClass: .sum,
            boundaries: [0, 24_000, 48_000], latencyFrames: 0,
            mix: .init(id: "M", file: mix, tonal: false), stems: [.init(id: "S", file: quiet, tonal: true)])
        #expect(reference.mix.pcmHash.count == 64)
        #expect(reference.mix.pcmHash != reference.stems[0].pcmHash)
        let digest = try reference.digest()
        let data = try JSONEncoder().encode(reference)
        let decoded = try JSONDecoder().decode(Measure.Reference.self, from: data)
        let result = try Measure.measure(decoded, digest: digest, sources: sources, renders: sources)
        #expect(result.pass && result.referenceClass == .sum)
        #expect(result.comparisons.count == 2)
        #expect(result.comparisons.allSatisfy { $0.peakDB == 0 && $0.integratedLU == 0 })
        #expect(try JSONEncoder().encode(result).count > 0)
        #expect(throws: Measure.Failure.changed) {
            try Measure.measure(decoded, digest: digest + "0", sources: sources, renders: sources)
        }
        #expect(throws: Measure.Failure.incomplete) {
            try Measure.measure(decoded, digest: digest, sources: sources, renders: ["M": mix])
        }
        func measured() throws -> Measure.Report {
            try Measure.measure(decoded, digest: digest, sources: sources, renders: ["M": mix, "S": candidate])
        }
        var partial = signal(gain: 0.003)
        for ch in 0..<2 {
            for i in 24_000..<48_000 { partial[ch][i] = 0 }
        }
        try write(partial, to: candidate)
        let missing = try measured()
        print("quiet stem, worst \(missing.worstPart) bar \(missing.worstBar), pass \(missing.pass)")
        #expect(!missing.pass && missing.comparisons[0].pass)
        #expect(missing.worstPart == "S" && missing.worstBar == 2)
        try write(signal(47_999), to: candidate)
        #expect(throws: Measure.Failure.incomplete) { try measured() }
        partial[0][3200] = 1
        try write(partial, to: candidate)
        #expect(throws: Measure.Failure.clipped) { try measured() }
        partial[0][3200] = .nan
        try write(partial, to: candidate)
        #expect(throws: Measure.Failure.invalidPCM) { try measured() }
        try write(signal(gain: 0.004), to: quiet)
        #expect(throws: Measure.Failure.changed) { try measured() }
    }
}

extension ScoreMeasurementTests {
    @Test func silenceRequiresBothRMSAndPeakOnBothInputs() throws {
        var click = signal()
        click[0][123] = 0.002
        #expect(try compare(click, click).pass)
        var rightClick = signal(pan: 0)
        rightClick[1][123] = 0.002
        #expect(try compare(rightClick, rightClick).pass)
        var spike = ScorePCM.empty(48_000)
        spike[0][12_000] = 0.015
        let bar = try compare(spike, spike).bars[0]
        #expect(!bar.silent && !bar.failed.contains("silence"))
        #expect(try compare(signal(), click).bars[0].failed.contains("silence"))
    }

    @Test func pickupGetsARequiredTransientObservation() throws {
        let r = signal(delay: -6000)
        let result = try compare(r, r, bars: [0, 1200, 48_000])
        #expect(result.pass && !result.bars[0].silent)
        #expect(result.bars[0].worst100msDB == 0)
    }

    @Test func silentImpulsesNeverConsumePartialBudget() throws {
        var r = signal()
        for ch in 0..<2 {
            for i in 0..<24_000 { r[ch][i] = 0 }
        }
        var y = r
        y[0][9952] = 0.00001
        y[0][14_048] = 0.00001
        let result = try compare(r, y, stem: true)
        #expect(result.pass && result.bars[0].silent)
        #expect(result.bars[0].pitchCents == nil && result.bars[1].pitchCents == 0)
    }

    private func withFiles(latency: Int = 0,
                           _ check: (Measure.Reference, URL, URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = dir.appendingPathComponent("original.wav")
        let bounce = dir.appendingPathComponent("bounce.wav")
        try write(signal(), to: original)
        let reference = try Measure.freeze(sourceDigest: "solo", referenceClass: .original,
            boundaries: [0, 24_000, 48_000], latencyFrames: latency,
            mix: .init(id: "M", file: original, tonal: false), stems: [.init(id: "S", file: original, tonal: true)])
        try check(reference, original, bounce)
    }

    private func trial(_ reference: Measure.Reference, _ source: URL, _ render: URL) throws -> Measure.Report {
        try Measure.measure(reference, digest: reference.digest(), sources: ["M": source, "S": source],
                            renders: ["M": render, "S": render])
    }

    @Test func nativeValidationIncludesCompensatedLatency() throws {
        try withFiles(latency: 8192) { reference, source, bounce in
            var samples = signal().map { Array(repeating: 0.0, count: 8192) + $0 }
            try write(samples, to: bounce)
            #expect(try trial(reference, source, bounce).pass)
            samples[0][0] = 1
            try write(samples, to: bounce)
            #expect(throws: Measure.Failure.clipped) { try trial(reference, source, bounce) }
            samples[0][0] = .nan
            try write(samples, to: bounce)
            #expect(throws: Measure.Failure.invalidPCM) { try trial(reference, source, bounce) }
        }
    }

    @Test func frozenDecodedHashMustMatch() throws {
        try withFiles { reference, source, _ in
            let encoded = String(decoding: try JSONEncoder().encode(reference), as: UTF8.self)
            let altered = encoded.replacingOccurrences(of: reference.mix.pcmHash, with: String(repeating: "a", count: 64))
            let forged = try JSONDecoder().decode(Measure.Reference.self, from: Data(altered.utf8))
            #expect(throws: Measure.Failure.changed) { try trial(forged, source, source) }
        }
    }

    @Test func missingTrailingSpaceURLCannotSelectNeighbor() throws {
        try withFiles { reference, source, _ in
            let missing = URL(fileURLWithPath: source.path + " ")
            #expect(throws: Measure.Failure.invalidPCM) { try trial(reference, source, missing) }
            #expect(throws: Measure.Failure.invalidPCM) { try trial(reference, missing, source) }
            #expect(throws: Measure.Failure.invalidPCM) {
                try Measure.freeze(sourceDigest: "solo", referenceClass: .original,
                    boundaries: [0, 48_000], latencyFrames: 0,
                    mix: .init(id: "M", file: missing, tonal: false),
                    stems: [.init(id: "S", file: source, tonal: true)])
            }
        }
    }

    @Test func distinctTrailingSpaceURLCannotSelectNeighbor() throws {
        try withFiles { reference, source, _ in
            let other = URL(fileURLWithPath: source.path + " ")
            try Data("different".utf8).write(to: other)
            #expect(throws: Measure.Failure.invalidPCM) { try trial(reference, source, other) }
        }
    }
}

extension ScoreMeasurementTests {
    @Test func snapshotRejectsPathSwapDuringDecodeAndInPlaceEdits() throws {
        try withFiles { _, source, bounce in
            let fm = FileManager.default
            try write(signal(hz: 330), to: bounce)
            let original = try ScoreSnapshot(source)
            let first = try original.hash()
            let pcm = try original.decode(candidate: false)
            let expected = try pcm.read(4800..<5800)
            let backup = source.deletingLastPathComponent().appendingPathComponent("held.wav")
            try fm.moveItem(at: source, to: backup)
            try fm.moveItem(at: bounce, to: source)
            #expect(try pcm.read(4800..<5800) == expected)
            #expect(throws: Measure.Failure.changed) { try original.verify() }
            #expect(throws: Measure.Failure.changed) { try original.decode(candidate: false) }
            try fm.moveItem(at: source, to: bounce)
            try fm.moveItem(at: backup, to: source)
            #expect(throws: Measure.Failure.changed) { try original.verify() }

            let held = try ScoreSnapshot(source)
            #expect(try held.hash() == first)
            let handle = try FileHandle(forWritingTo: source)
            let end = try handle.seekToEnd()
            try handle.seek(toOffset: end - 4)
            try handle.write(contentsOf: Data([1, 0, 0, 0]))
            try handle.close()
            #expect(throws: Measure.Failure.changed) { try held.hash() }
            #expect(throws: Measure.Failure.changed) { try held.binding.verifyPath() }
        }
    }
}

extension ScoreMeasurementTests {
    @Test func terminalWindowIncludesEveryCompleteSequenceOfTwentyHops() throws {
        for length in [47_999, 48_000] {
            let original = signal(length)
            var rendered = original
            for i in 47_280..<47_760 { rendered[0][i] = (i % 2 == 0 ? 0.3 : -0.3) }
            let result = try compare(original, rendered, bars: [0, length])
            let bar = try #require(result.bars.first)
            #expect((bar.worst100msDB ?? 0) > 6, "length \(length)")
            #expect(bar.failed.contains("worst_100ms_db"), "length \(length)")
        }
    }

    @Test func silentGolayBarCannotExhaustThePartialMatcher() throws {
        var a = [1.0], b = [1.0]
        while a.count < 128 { (a, b) = (a + b, a + b.map { -$0 }) }
        var samples = signal()
        for (ch, code) in [a, b].enumerated() {
            for i in 0..<24_000 { samples[ch][i] = 0 }
            for start in [9888, 13_984] {
                for i in code.indices {
                    let n = start + i - 12_000 + 4096
                    let hann = 0.5 - 0.5 * cos(2 * .pi * Double(n) / 8191)
                    samples[ch][start+i] = code[i] * 0.00043 / hann
                }
            }
            let energy = samples[ch][..<24_000].reduce(0.0) { $0 + $1 * $1 }
            #expect(energy / 24_000 < 3.162277660168379e-8)
            #expect(energy / 4800 > 3.162277660168379e-8)
            #expect(samples[ch][..<24_000].allSatisfy { abs($0) < 0.001 })
        }
        let result = try compare(samples, samples, stem: true)
        #expect(result.pass && result.bars[0].silent && result.bars[0].pitchCents == nil)
        #expect(result.bars[1].pitchCents == 0)
    }

    @Test func deferredDecodeUsesHashedBytesEvenWithEqualMetadata() throws {
        try withFiles { _, source, bounce in
            try write(signal(hz: 330), to: bounce)
            let snapshot = try ScoreSnapshot(source)
            let fingerprint = try snapshot.hash()
            let decoded = try snapshot.decode(candidate: true)
            let range = 35_000..<36_000
            let expected = try ScoreSnapshot(source).decode(candidate: true).read(range)
            let replacement = try Data(contentsOf: bounce)
            let handle = try FileHandle(forWritingTo: source)
            try handle.write(contentsOf: replacement)
            try handle.close()
            // Model a filesystem whose two stat calls round to the same tick.
            // Deliberately avoid asking the real clock to detect this change.
            let changed = try ScoreSnapshot(source)
            var coarse = changed.binding.original
            coarse.st_mtimespec = snapshot.binding.original.st_mtimespec
            coarse.st_ctimespec = snapshot.binding.original.st_ctimespec
            try snapshot.binding.verify(coarse)
            #expect(try changed.hash() != fingerprint)
            #expect(try changed.decode(candidate: true).read(range) != expected)
            let actual = try decoded.read(range)
            #expect(actual == expected)
        }
    }
}
