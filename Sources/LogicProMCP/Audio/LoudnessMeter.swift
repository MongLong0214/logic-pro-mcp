import Accelerate
import AVFoundation
import Foundation

extension AudioAnalyzer {
    /// ITU-R BS.1770-4 / EBU R128 loudness measurement, reported under `loudness` in
    /// the analyze_file result. Unavailable values are `null` (never -inf, never an
    /// invented 0); the integrated loudness and the range come with an explicit reason.
    struct Loudness: Codable, Equatable, Sendable {
        let method: String
        let integratedLufs: Double?
        let integratedUnavailableReason: String?
        let loudnessRangeLu: Double?
        let loudnessRangeUnavailableReason: String?
        let truePeakDbtp: Double?
        let truePeakUnavailableReason: String?
        let truePeakOversampling: Int
        let momentaryMaxLufs: Double?
        let shortTermMaxLufs: Double?
        let blockCount: Int
        let gatedBlockCount: Int
        let complete: Bool

        enum CodingKeys: String, CodingKey {
            case method
            case integratedLufs = "integrated_lufs"
            case integratedUnavailableReason = "integrated_unavailable_reason"
            case loudnessRangeLu = "loudness_range_lu"
            case loudnessRangeUnavailableReason = "loudness_range_unavailable_reason"
            case truePeakDbtp = "true_peak_dbtp"
            case truePeakUnavailableReason = "true_peak_unavailable_reason"
            case truePeakOversampling = "true_peak_oversampling"
            case momentaryMaxLufs = "momentary_max_lufs"
            case shortTermMaxLufs = "short_term_max_lufs"
            case blockCount = "block_count"
            case gatedBlockCount = "gated_block_count"
            case complete
        }

        /// Explicit `null` for unavailable values so clients can tell "not measurable"
        /// from "field missing".
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(method, forKey: .method)
            try c.encode(integratedLufs, forKey: .integratedLufs)
            try c.encode(integratedUnavailableReason, forKey: .integratedUnavailableReason)
            try c.encode(loudnessRangeLu, forKey: .loudnessRangeLu)
            try c.encode(loudnessRangeUnavailableReason, forKey: .loudnessRangeUnavailableReason)
            try c.encode(truePeakDbtp, forKey: .truePeakDbtp)
            try c.encode(truePeakUnavailableReason, forKey: .truePeakUnavailableReason)
            try c.encode(truePeakOversampling, forKey: .truePeakOversampling)
            try c.encode(momentaryMaxLufs, forKey: .momentaryMaxLufs)
            try c.encode(shortTermMaxLufs, forKey: .shortTermMaxLufs)
            try c.encode(blockCount, forKey: .blockCount)
            try c.encode(gatedBlockCount, forKey: .gatedBlockCount)
            try c.encode(complete, forKey: .complete)
        }
    }
}

/// Streaming BS.1770-4 meter (pure Swift + vDSP, no external process).
///
/// - K-weighting: high-shelf pre-filter then RLB high-pass, coefficients computed for the
///   real sample rate (bilinear-transform formulas used by libebur128 / pyloudnorm).
/// - Energy is stored per 100 ms hop; 400 ms momentary blocks (75 % overlap), 3 s short-term
///   windows and the gates are derived from the hop energies at `finish()`.
/// - Channel weights follow the file's own channel labels: LFE 0, the surround pair 1.41 (the side
///   pair when there are two), all others 1.0. Without usable labels a 6-channel file is read as L R C LFE Ls Rs and a 5-channel file
///   as L R C Ls Rs, and any other count weighs every channel 1.0.
/// - True peak: polyphase windowed-sinc (Kaiser, 16 taps per phase) interpolation, x4 up
///   to 50 kHz, x2 up to 100 kHz, none above. Never below the sample peak, and
///   still tracked when the loudness itself is refused.
///
/// `ScoreLoudness` stays separate: it is fixed to 48 kHz stereo and to a known length, and its
/// readings back frozen score comparisons. This one takes any file `analyze_file` can decode and
/// adds the loudness range; a test holds the two to the same integrated value.
struct LoudnessMeter {
    static let absoluteGateLufs = -70.0
    static let relativeGateLu = -10.0
    static let rangeRelativeGateLu = -20.0
    static let hopsPerBlock = 4
    static let hopsPerShortTerm = 30
    static let truePeakTapsPerPhase = 16
    static let truePeakKaiserBeta = 5.0

    struct Coefficients {
        var b0 = 0.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    }

    private let shelf: Coefficients
    private let highPass: Coefficients
    private let weights: [Double]
    private let channelCount: Int
    private let rate: Double
    /// Filter state per channel: [shelf z1, shelf z2, highpass z1, highpass z2].
    private var state: [Double]
    private var hopAccumulator = 0.0
    // Keep only the last 3 s of per-frame prefix sums for the 10 ms maxima and
    // the exact EOF window. The gates retain their original summation order.
    private var recent: [Double]
    private var totalEnergy = 0.0
    private var framesSeen = 0
    private var tick = 1
    private var nextTick: Int
    private var momentaryPower = 0.0
    private var shortTermPower = 0.0
    private(set) var hopEnergies: [Double] = []
    /// Set when the loudness is refused or stopped (unsupported sample rate, too long); its fields
    /// are then null with this reason. The peak goes on.
    private(set) var unavailableReason: String?
    /// 4 hours of 100 ms hops: the meter keeps one Double per hop, so a caller that raises the
    /// analyzer's duration/frame bounds cannot make it allocate without limit.
    static let defaultMaxHops = 144_000
    private let maxHops: Int
    static let supportedSampleRates: ClosedRange<Double> = 8_000...768_000

    /// A NaN or Inf sample counts as 0, so a file that holds one is never `complete`.
    private(set) var sawNonFinite = false

    // True peak
    let oversampling: Int
    private var kernels: [[Float]] = []
    private var carry: [[Float]]
    private var samplePeak: Float = 0
    private var interpolatedPeak: Float = 0

    init(
        sampleRate: Double,
        channelCount: Int,
        channelLayout: AVAudioChannelLayout? = nil,
        maxHops: Int = Self.defaultMaxHops
    ) {
        self.maxHops = maxHops
        self.channelCount = channelCount
        // The K-filter shelf (f0 1682 Hz) is unstable below ~3.4 kHz and a tiny rate makes one
        // hop per sample; an infinite or huge rate overflows Int. Such rates are refused and the
        // filters are built for 48 kHz only so the arithmetic stays finite.
        let supported = sampleRate.isFinite && Self.supportedSampleRates.contains(sampleRate)
        let rate = supported ? sampleRate : 48_000
        if !supported { self.unavailableReason = "unsupported_sample_rate" }
        self.rate = rate
        self.nextTick = Int((rate / 100).rounded())
        self.recent = [Double](repeating: 0, count: Int(ceil(rate * 3)) + 2)
        self.shelf = Self.shelfCoefficients(sampleRate: rate)
        self.highPass = Self.highPassCoefficients(sampleRate: rate)
        self.weights = Self.channelWeights(channelCount: channelCount, layout: channelLayout)
        self.state = [Double](repeating: 0, count: 4 * channelCount)
        self.oversampling = sampleRate <= 50_000 ? 4 : (sampleRate <= 100_000 ? 2 : 1)
        self.carry = [[Float]](
            repeating: [Float](repeating: 0, count: Self.truePeakTapsPerPhase - 1),
            count: channelCount
        )
        if oversampling > 1 {
            kernels = Self.interpolationKernels(
                factor: oversampling,
                taps: Self.truePeakTapsPerPhase,
                beta: Self.truePeakKaiserBeta
            )
        }
    }

    // MARK: Coefficients

    static func shelfCoefficients(sampleRate fs: Double) -> Coefficients {
        let f0 = 1681.974450955533
        let gainDb = 3.999843853973347
        let q = 0.7071752369554196
        let k = tan(Double.pi * f0 / fs)
        let vh = pow(10.0, gainDb / 20.0)
        let vb = pow(vh, 0.4996667741545416)
        let a0 = 1.0 + k / q + k * k
        return Coefficients(
            b0: (vh + vb * k / q + k * k) / a0,
            b1: 2.0 * (k * k - vh) / a0,
            b2: (vh - vb * k / q + k * k) / a0,
            a1: 2.0 * (k * k - 1.0) / a0,
            a2: (1.0 - k / q + k * k) / a0
        )
    }

    static func highPassCoefficients(sampleRate fs: Double) -> Coefficients {
        let f0 = 38.13547087602444
        let q = 0.5003270373238773
        let k = tan(Double.pi * f0 / fs)
        let a0 = 1.0 + k / q + k * k
        return Coefficients(
            b0: 1.0, b1: -2.0, b2: 1.0,
            a1: 2.0 * (k * k - 1.0) / a0,
            a2: (1.0 - k / q + k * k) / a0
        )
    }

    static func channelWeights(channelCount: Int, layout: AVAudioChannelLayout?) -> [Double] {
        let labels = layout.map(channelLabels) ?? []
        let unusable: Set<AudioChannelLabel> = [kAudioChannelLabel_Unknown, kAudioChannelLabel_Unused]
        if labels.contains(where: { !unusable.contains($0) }) {
            // A 5.1 WAV may label its only surround pair as rear: it is then the 110 degree pair.
            // Next to a side pair (7.1) the rear pair is behind 120 degrees and counts 1.0.
            let hasDirectPair = labels.contains(kAudioChannelLabel_LeftSurroundDirect)
                || labels.contains(kAudioChannelLabel_RightSurroundDirect)
            let hasSidePair = hasDirectPair || labels.contains(kAudioChannelLabel_LeftSurround)
                || labels.contains(kAudioChannelLabel_RightSurround)
                || labels.contains(kAudioChannelLabel_LeftSideSurround)
                || labels.contains(kAudioChannelLabel_RightSideSurround)
            return (0..<channelCount).map { index in
                guard index < labels.count else { return 1.0 }
                let label = labels[index]
                switch label {
                case kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LFE2, kAudioChannelLabel_LFE3:
                    return 0.0
                case kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround:
                    // A WAVE 7.1 bitmap uses the direct pair for the sides.
                    return hasDirectPair ? 1.0 : 1.41
                case kAudioChannelLabel_LeftSurroundDirect, kAudioChannelLabel_RightSurroundDirect,
                     kAudioChannelLabel_LeftSideSurround, kAudioChannelLabel_RightSideSurround:
                    return 1.41
                case kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight:
                    return hasSidePair ? 1.0 : 1.41
                default:
                    return 1.0
                }
            }
        }
        switch channelCount {
        case 6: return [1.0, 1.0, 1.0, 0.0, 1.41, 1.41]
        case 5: return [1.0, 1.0, 1.0, 1.41, 1.41]
        default: return [Double](repeating: 1.0, count: channelCount)
        }
    }

    /// The layout's labels in channel order; a layout given as a tag or bitmap is expanded by Core Audio.
    private static func channelLabels(_ layout: AVAudioChannelLayout) -> [AudioChannelLabel] {
        func labels(_ pointer: UnsafePointer<AudioChannelLayout>) -> [AudioChannelLabel] {
            // mChannelDescriptions is a C trailing array: read it from the raw layout.
            guard let offset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions) else { return [] }
            let first = (UnsafeRawPointer(pointer) + offset).assumingMemoryBound(to: AudioChannelDescription.self)
            return (0..<Int(pointer.pointee.mNumberChannelDescriptions)).map { first[$0].mChannelLabel }
        }
        let tag = layout.layoutTag
        if tag == kAudioChannelLayoutTag_UseChannelDescriptions { return labels(layout.layout) }
        let bitmap = tag == kAudioChannelLayoutTag_UseChannelBitmap
        let property = bitmap ? kAudioFormatProperty_ChannelLayoutForBitmap : kAudioFormatProperty_ChannelLayoutForTag
        var specifier = bitmap ? layout.layout.pointee.mChannelBitmap.rawValue : tag
        let specifierSize = UInt32(MemoryLayout.size(ofValue: specifier))
        var size: UInt32 = 0
        guard AudioFormatGetPropertyInfo(
            property, specifierSize, &specifier, &size
        ) == noErr, size >= UInt32(MemoryLayout<AudioChannelLayout>.size) else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size), alignment: MemoryLayout<AudioChannelLayout>.alignment
        )
        defer { raw.deallocate() }
        guard AudioFormatGetProperty(
            property, specifierSize, &specifier, &size, raw
        ) == noErr else { return [] }
        return labels(raw.assumingMemoryBound(to: AudioChannelLayout.self))
    }

    /// Kernels for phases 1..<factor (phase 0 is the sample itself), indexed by phase.
    /// Each is a correlation kernel over `taps` consecutive input samples starting
    /// `taps/2 - 1` samples before the interpolation base sample.
    static func interpolationKernels(factor: Int, taps: Int, beta: Double) -> [[Float]] {
        let half = taps / 2
        func besselI0(_ x: Double) -> Double {
            var sum = 1.0, term = 1.0, k = 1.0
            while term > 1e-14 * sum {
                term *= (x / (2.0 * k)) * (x / (2.0 * k))
                sum += term
                k += 1
            }
            return sum
        }
        let norm = besselI0(beta)
        var result: [[Float]] = [[]]
        for phase in 1..<factor {
            let fraction = Double(phase) / Double(factor)
            var coefficients: [Double] = []
            for j in (-half + 1)...half {
                let t = Double(j) - fraction
                let sinc = t == 0 ? 1.0 : sin(Double.pi * t) / (Double.pi * t)
                let u = t / Double(half)
                let window = besselI0(beta * sqrt(max(0.0, 1.0 - u * u))) / norm
                coefficients.append(sinc * window)
            }
            let sum = coefficients.reduce(0, +)
            result.append(coefficients.map { Float($0 / sum) })
        }
        return result
    }

    // MARK: Streaming

    mutating func process(_ channelData: UnsafePointer<UnsafeMutablePointer<Float>>, frames: Int) {
        guard frames > 0 else { return }
        for channel in 0..<channelCount {
            trackPeaks(channel: channel, samples: channelData[channel], frames: frames)
        }
        guard unavailableReason == nil else { return }
        let shelf = self.shelf
        let highPass = self.highPass
        for frame in 0..<frames {
            var weighted = 0.0
            for channel in 0..<channelCount {
                let weight = weights[channel]
                if weight == 0 { continue }
                var x = Double(channelData[channel][frame])
                if !x.isFinite { x = 0 }
                let base = 4 * channel
                var y = shelf.b0 * x + state[base]
                state[base] = shelf.b1 * x - shelf.a1 * y + state[base + 1]
                state[base + 1] = shelf.b2 * x - shelf.a2 * y
                x = y
                y = highPass.b0 * x + state[base + 2]
                state[base + 2] = highPass.b1 * x - highPass.a1 * y + state[base + 3]
                state[base + 3] = highPass.b2 * x - highPass.a2 * y
                weighted += weight * y * y
            }
            hopAccumulator += weighted
            totalEnergy += weighted
            framesSeen += 1
            recent[framesSeen % recent.count] = totalEnergy
            if framesSeen == nextTick {
                if tick % 10 == 0 {
                    guard hopEnergies.count < maxHops else {
                        unavailableReason = "too_long_for_loudness"
                        hopEnergies = []
                        return
                    }
                    hopEnergies.append(hopAccumulator)
                    hopAccumulator = 0
                }
                updateMaxima(endTick: tick)
                tick += 1
                nextTick = position(tick)
            }
        }
    }

    private func position(_ ticks: Int) -> Int {
        Int((Double(ticks) * rate / 100).rounded())
    }

    private mutating func updateMaxima(endTick: Int?) {
        func power(_ ticks: Int) -> Double {
            let start = endTick.map { position($0 - ticks) } ?? (framesSeen - position(ticks))
            guard start >= 0 else { return 0 }
            let energy = totalEnergy - recent[start % recent.count]
            return energy / Double(framesSeen - start)
        }
        momentaryPower = max(momentaryPower, power(40))
        shortTermPower = max(shortTermPower, power(300))
    }

    private mutating func trackPeaks(channel: Int, samples: UnsafePointer<Float>, frames: Int) {
        var peak: Float = 0
        // One plain pass: vDSP_maxmgv does not promise to surface a NaN.
        for i in 0..<frames {
            if samples[i].isFinite { peak = max(peak, abs(samples[i])) } else { sawNonFinite = true }
        }
        samplePeak = max(samplePeak, peak)
        guard oversampling > 1 else { return }
        interpolate(channel: channel, input: UnsafeBufferPointer(start: samples, count: frames))
    }

    /// Feeds `input` through the polyphase interpolator. Output i is centred on
    /// stream sample (chunkStart - taps/2 + i): the filter lags by taps/2 samples, so
    /// `finish()` flushes taps/2 zeros to cover the tail.
    private mutating func interpolate(channel: Int, input: UnsafeBufferPointer<Float>) {
        let taps = Self.truePeakTapsPerPhase
        let frames = input.count
        var buffer = carry[channel]
        buffer.reserveCapacity(taps - 1 + frames)
        for value in input { buffer.append(value.isFinite ? value : 0) }
        var output = [Float](repeating: 0, count: frames)
        for phase in 1..<oversampling {
            kernels[phase].withUnsafeBufferPointer { kernel in
                buffer.withUnsafeBufferPointer { source in
                    vDSP_conv(
                        source.baseAddress!, 1, kernel.baseAddress!, 1,
                        &output, 1, vDSP_Length(frames), vDSP_Length(taps)
                    )
                }
            }
            var peak: Float = 0
            vDSP_maxmgv(output, 1, &peak, vDSP_Length(frames))
            if peak.isFinite { interpolatedPeak = max(interpolatedPeak, peak) }
        }
        carry[channel] = Array(buffer.suffix(taps - 1))
    }

    private mutating func flushInterpolator() {
        guard oversampling > 1 else { return }
        let zeros = [Float](repeating: 0, count: Self.truePeakTapsPerPhase / 2)
        for channel in 0..<channelCount {
            zeros.withUnsafeBufferPointer { interpolate(channel: channel, input: $0) }
        }
    }

    // MARK: Results

    private static func lufs(_ meanSquare: Double) -> Double? {
        guard meanSquare > 0, meanSquare.isFinite else { return nil }
        return -0.691 + 10.0 * log10(meanSquare)
    }

    /// Percentile as libebur128: index = round((n - 1) * p) in the sorted loudness list.
    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        sorted[Int(Double(sorted.count - 1) * p + 0.5)]
    }

    mutating func finish(truncated: Bool) -> AudioAnalyzer.Loudness {
        flushInterpolator()
        let hops = hopEnergies
        var prefix = [Double](repeating: 0, count: hops.count + 1)
        for (i, e) in hops.enumerated() { prefix[i + 1] = prefix[i] + e }
        func windowEnergies(hopsPerWindow: Int) -> [Double] {
            guard hops.count >= hopsPerWindow else { return [] }
            var out: [Double] = []
            var end = hopsPerWindow
            while end <= hops.count {
                let samplesPerWindow = Double(position(end * 10) - position((end - hopsPerWindow) * 10))
                out.append(max(0, prefix[end] - prefix[end - hopsPerWindow]) / samplesPerWindow)
                end += 1
            }
            return out
        }

        let blocks = windowEnergies(hopsPerWindow: Self.hopsPerBlock)
        let shortTerm = windowEnergies(hopsPerWindow: Self.hopsPerShortTerm)

        // Integrated loudness: absolute gate, then relative gate.
        var integrated: Double?
        var integratedReason: String?
        var gatedCount = 0
        if blocks.isEmpty {
            integratedReason = unavailableReason ?? "too_short_for_400ms_block"
        } else {
            let absGated = blocks.filter { (Self.lufs($0) ?? -.infinity) > Self.absoluteGateLufs }
            if absGated.isEmpty {
                integratedReason = "silent_below_absolute_gate_minus_70_lufs"
            } else {
                // The loudest block is above this gate, so `gated` is never empty.
                let gate = absGated.reduce(0, +) / Double(absGated.count) * pow(10.0, Self.relativeGateLu / 10.0)
                let gated = absGated.filter { $0 > gate }
                gatedCount = gated.count
                integrated = Self.lufs(gated.reduce(0, +) / Double(gated.count))
            }
        }

        // Loudness range (EBU Tech 3342), over the 3 s windows every 100 ms.
        var range: Double?
        var rangeReason: String?
        if shortTerm.isEmpty {
            rangeReason = unavailableReason ?? "too_short_for_3s_window"
        } else {
            let absGated = shortTerm.filter { (Self.lufs($0) ?? -.infinity) > Self.absoluteGateLufs }
            if absGated.isEmpty {
                rangeReason = "silent_below_absolute_gate_minus_70_lufs"
            } else {
                let gate = absGated.reduce(0, +) / Double(absGated.count) * pow(10.0, Self.rangeRelativeGateLu / 10.0)
                let levels = absGated.filter { $0 > gate }.compactMap { Self.lufs($0) }.sorted()
                range = Self.percentile(levels, 0.95) - Self.percentile(levels, 0.10)
            }
        }

        if unavailableReason == nil { updateMaxima(endTick: nil) }
        let momentaryMax = unavailableReason == nil ? Self.lufs(momentaryPower) : nil
        let shortTermMax = unavailableReason == nil ? Self.lufs(shortTermPower) : nil
        let overallPeak = max(samplePeak, interpolatedPeak)
        let truePeak = overallPeak > 0 ? 20.0 * log10(Double(overallPeak)) : nil

        func r(_ v: Double?) -> Double? {
            guard let v, v.isFinite else { return nil }
            return (v * 1000.0).rounded() / 1000.0
        }
        return AudioAnalyzer.Loudness(
            method: "itu_r_bs1770_4",
            integratedLufs: r(integrated),
            integratedUnavailableReason: integratedReason,
            loudnessRangeLu: r(range),
            loudnessRangeUnavailableReason: rangeReason,
            truePeakDbtp: r(truePeak),
            truePeakUnavailableReason: truePeak == nil ? "zero_amplitude" : nil,
            truePeakOversampling: oversampling,
            momentaryMaxLufs: r(momentaryMax),
            shortTermMaxLufs: r(shortTermMax),
            blockCount: blocks.count,
            gatedBlockCount: gatedCount,
            complete: integrated != nil && !truncated && !sawNonFinite
        )
    }
}
