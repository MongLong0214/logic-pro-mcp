import Foundation

enum ScoreComparison {
    typealias Bar = ScoreMeasurement.Bar

    private struct Accumulator {
        var short = ScoreDistance()
        var long = ScoreDistance()
        var worst: Double?
        var r = Stereo()
        var y = Stereo()
        var levels = [Double]()
    }

    static func compare(_ reference: ScorePCM, _ candidate: ScorePCM,
                        binding: ScoreMeasurement.Reference.Track, mix: Bool,
                        bars boundaries: [Int], hash: String) throws -> ScoreMeasurement.Comparison {
        let length = reference.count
        guard reference.rate == 48_000, candidate.rate == reference.rate, candidate.count >= length,
              boundaries.first == 0, boundaries.last == length,
              zip(boundaries, boundaries.dropFirst()).allSatisfy({ $0 < $1 }) else {
            throw ScoreMeasurement.Failure.incomplete
        }
        var bars = (1..<boundaries.count).map { Bar(number: $0) }
        var stats = Array(repeating: Accumulator(), count: bars.count)
        let short = try ScoreSpectrum(1024)
        let long = try ScoreSpectrum(8192)
        var rLoudness = ScoreLoudness(count: length, boundaries: boundaries)
        var yLoudness = ScoreLoudness(count: candidate.count, boundaries: boundaries)
        var rAttacks = ScoreAttacks(), yAttacks = ScoreAttacks()
        var partials = ScorePartials(count: bars.count)
        var rolling = [ScoreDistance]()
        var bar = 0, transientBar = 0, segment = 0, silentBar = 0
        var nextTail = length
        let pad = 4096
        for start in stride(from: 0, to: candidate.count, by: 48_000) {
            try Task.checkCancellation()
            let end = min(start + 48_000, candidate.count)
            let refEnd = min(end, length)
            let region = (start - pad)..<(end + 4800)
            let r = try reference.read(region), y = try candidate.read(region)
            yLoudness.consume(y.map { Array($0[pad..<(pad + end - start)]) })
            if start < length {
                rLoudness.consume(r.map { Array($0[pad..<(pad + refEnd - start)]) })
            }

            var position = start
            while position < refEnd {
                while position >= boundaries[segment+1] { segment += 1 }
                let stop = min(refEnd, boundaries[segment+1])
                let range = (position - start + pad)..<(stop - start + pad)
                stats[segment].r.add(r, range)
                stats[segment].y.add(y, range)
                position = stop
            }

            for frame in stride(from: start, to: refEnd, by: 1200) {
                let offset = frame - start + pad
                let size = min(length - frame, 4800)
                let range = offset..<(offset + size)
                let center = frame + size / 2
                while center >= boundaries[silentBar+1] { silentBar += 1 }
                let ref = Stereo(r, range), rendered = Stereo(y, range)
                if ref.quiet && !rendered.silent { bars[silentBar].reject("silence") }

            }
            // Anchor extra silence at the precise end even for a partial final hop.
            while nextTail < end {
                let offset = nextTail - start + pad
                let size = min(candidate.count - nextTail, 4800)
                if !Stereo(y, offset..<(offset + size)).silent { bars[bars.count-1].reject("tail") }
                nextTail += 1200
            }

            for frame in stride(from: start, to: refEnd, by: 240) {
                while frame >= boundaries[bar+1] { bar += 1 }
                let offset = frame - start + pad
                let a = short.frame(r, center: offset, tonal: false)
                let b = short.frame(y, center: offset, tonal: false)
                let distance = ScoreDistance.compare(a.bands, b.bands)
                stats[bar].short.add(distance)
                rAttacks.observe(a.bands)
                yAttacks.observe(b.bands)

                rolling.append(distance)
                if rolling.count == 20 || (length < 4800 && frame + 240 >= length) {
                    let center = max(0, frame - 240 * (rolling.count - 1) + 120 * rolling.count)
                    while transientBar+1 < bars.count && center >= boundaries[transientBar+1] { transientBar += 1 }
                    var combined = ScoreDistance()
                    for hop in rolling { combined.add(hop) }
                    if let db = combined.db {
                        stats[transientBar].worst = max(stats[transientBar].worst ?? 0, db)
                    }
                    rolling.removeFirst(min(5, rolling.count))
                }
                let c = long.frame(r, center: offset, tonal: binding.tonal)
                let d = long.frame(y, center: offset, tonal: binding.tonal)
                stats[bar].long.add(ScoreDistance.compare(c.bands, d.bands))
                if binding.tonal { try partials.observe(c.peaks, d.peaks, bar: bar) }
            }
        }

        let r = try rLoudness.result(), y = try yLoudness.result()
        var levelBar = 0
        for (i, center) in rLoudness.centers.enumerated() {
            while center >= boundaries[levelBar+1] { levelBar += 1 }
            stats[levelBar].levels.append(abs(r.local[i] - y.local[i]))
        }
        rAttacks.compare(to: yAttacks, boundaries: boundaries, bars: &bars)
        partials.finish(&bars)
        for i in bars.indices { evaluate(&bars[i], stats[i], mix: mix) }
        let loudness = abs(r.integrated - y.integrated)
        let peak = abs(r.truePeak - y.truePeak)
        var failures = [String]()
        guard loudness.isFinite, peak.isFinite else { throw ScoreMeasurement.Failure.invalidMeasurement }
        if r.ungated != y.ungated { failures.append("loudness_gate") }
        let integratedLimit = mix ? 0.5 : 1
        let peakLimit = mix ? 1 : 1.5
        if loudness > integratedLimit { failures.append("integrated_lu") }
        if peak > peakLimit { failures.append("true_peak_db") }
        return .init(id: binding.id, renderHash: hash, referenceLUFS: r.integrated, candidateLUFS: y.integrated,
                     integratedLU: loudness, referenceDBTP: r.truePeak, candidateDBTP: y.truePeak,
                     peakDB: peak, ungated: r.ungated && y.ungated, bars: bars, failed: failures,
                     worstRatio: max(loudness / integratedLimit, peak / peakLimit))
    }

    private static func evaluate(_ bar: inout Bar, _ stats: Accumulator, mix: Bool) {
        let r = stats.r, y = stats.y
        bar.silent = r.quiet
        if bar.silent {
            if !y.silent { bar.reject("silence") }
            return
        }
        bar.shortDB = stats.short.db
        bar.longDB = stats.long.db
        bar.worst100msDB = stats.worst
        bar.levelLU = ScoreEvents.p95(stats.levels)
        bar.check("short_db", bar.shortDB, mix ? 2 : 3)
        bar.check("long_db", bar.longDB, mix ? 2 : 3)
        if let worst = stats.worst { bar.check("worst_100ms_db", worst, mix ? 6 : 8) }
        bar.check("level_lu", bar.levelLU, mix ? 1 : 1.5)
        bar.check("onset_f1", 1 - bar.onsetF1, 1 - (mix ? 0.95 : 0.93))
        bar.check("timing_ms", bar.timingMS, mix ? 10 : 15)
        if bar.missingPartials > 0 { bar.reject("missing_partial") }
        if let cents = bar.pitchCents { bar.check("pitch_cents", cents, 15) }
        if r.quietL != y.quietL || r.quietR != y.quietR {
            bar.reject("channel_silence")
        } else if r.quietL || r.quietR {
            if (r.quietL && y.peakL >= 0.001) || (r.quietR && y.peakR >= 0.001) {
                bar.reject("channel_silence")
            }
        } else {
            bar.balanceDB = abs(r.balance - y.balance)
            if let x = r.correlation, let z = y.correlation { bar.correlation = abs(x - z) }
            bar.check("balance_db", bar.balanceDB, mix ? 1 : 1.5)
            bar.check("correlation", bar.correlation, mix ? 0.10 : 0.15)
        }
    }
}

private struct Stereo {
    var n = 0.0, l = 0.0, r = 0.0, ll = 0.0, rr = 0.0, lr = 0.0
    var peakL = 0.0, peakR = 0.0

    init() {}
    init(_ data: ScorePCM.Block, _ range: Range<Int>) { add(data, range) }

    mutating func add(_ data: ScorePCM.Block, _ range: Range<Int>) {
        let left = data[0], right = data[1]
        for i in range {
            let a = left[i], b = right[i]
            l += a
            r += b
            ll += a * a
            rr += b * b
            lr += a * b
            peakL = max(peakL, abs(a))
            peakR = max(peakR, abs(b))
        }
        n += Double(range.count)
    }

    var quietL: Bool { n > 0 && ll / n < 3.162277660168379e-8 }
    var quietR: Bool { n > 0 && rr / n < 3.162277660168379e-8 }
    var quiet: Bool { quietL && quietR }
    var silent: Bool { quiet && max(peakL, peakR) < 0.001 }
    var balance: Double { 10 * log10(ll / rr) }
    var correlation: Double? {
        let a = ll - l * l / n, b = rr - r * r / n
        guard a > 0, b > 0 else { return nil }
        return (lr - l * r / n) / sqrt(a * b)
    }
}
