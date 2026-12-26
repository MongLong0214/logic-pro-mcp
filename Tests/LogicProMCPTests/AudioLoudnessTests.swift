import AVFoundation
import Foundation
import Testing
@testable import LogicProMCP

/// Synthetic-signal checks of the ITU-R BS.1770-4 / EBU R128 measurement. Every signal is
/// generated here and written to a temporary WAV; no external fixture.
private func writeSignal(
    sampleRate: Double,
    seconds: Double,
    channels: AVAudioChannelCount = 2,
    sample: (Int, Int) -> Float
) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("logicpromcp-loudness-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let url = dir.appendingPathComponent("signal.wav")
    let format: AVAudioFormat
    if channels > 2 {
        // Multichannel formats need an explicit layout (5.1: L R C LFE Ls Rs).
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A)!
        format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channelLayout: layout)
    } else {
        format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)!
    }
    let frames = AVAudioFrameCount((sampleRate * seconds).rounded())
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    let data = buffer.floatChannelData!
    for channel in 0..<Int(channels) {
        for frame in 0..<Int(frames) { data[channel][frame] = sample(channel, frame) }
    }
    try file.write(from: buffer)
    return url
}

private func measure(_ url: URL) -> AudioAnalyzer.Result {
    var policy = AudioAnalyzer.AnalysisPolicy.default
    policy.nearSilenceThresholdDbfs = -120
    policy.maximumSilenceRatio = 1.0
    return AudioAnalyzer.analyzeFile(path: url.path, policy: policy)
}

private func amplitude(_ dbfs: Double) -> Double { pow(10.0, dbfs / 20.0) }

@Test(arguments: [44_100.0, 48_000.0, 96_000.0])
func testLoudnessStereoSine997HzMinus23Dbfs(sampleRate: Double) throws {
    let amp = amplitude(-23.0)
    let url = try writeSignal(sampleRate: sampleRate, seconds: 20) { _, n in
        Float(amp * sin(2.0 * Double.pi * 997.0 * Double(n) / sampleRate))
    }
    let result = measure(url)
    let loudness = try #require(result.loudness)
    let integrated = try #require(loudness.integratedLufs)
    #expect(abs(integrated - (-23.0)) < 0.1)
    #expect(loudness.complete)
    #expect(loudness.integratedUnavailableReason == nil)
    #expect(loudness.gatedBlockCount > 0)
    // Stationary tone: LRA ~ 0, maxima match the integrated value.
    #expect(abs(try #require(loudness.loudnessRangeLu)) < 0.1)
    #expect(abs(try #require(loudness.momentaryMaxLufs) - (-23.0)) < 0.2)
    #expect(abs(try #require(loudness.shortTermMaxLufs) - (-23.0)) < 0.2)
    #expect(abs(try #require(loudness.truePeakDbtp) - (-23.0)) < 0.2)
    // Compatibility fields keep their meaning.
    #expect(result.loudnessMethod == "rms_estimate")
    #expect(result.loudnessEstimateLufs == result.rmsDbfs)
    #expect(result.truePeakDbfs == loudness.truePeakDbtp)
}

@Test func testLoudnessFullScaleSineReferenceValues() throws {
    // BS.1770: a 997 Hz full-scale sine on ONE channel reads -3.01 LUFS; on two identical
    // channels 0.0 LUFS (channel energies add).
    let one = try writeSignal(sampleRate: 48_000, seconds: 10, channels: 1) { _, n in
        Float(sin(2.0 * Double.pi * 997.0 * Double(n) / 48_000.0))
    }
    let two = try writeSignal(sampleRate: 48_000, seconds: 10) { _, n in
        Float(sin(2.0 * Double.pi * 997.0 * Double(n) / 48_000.0))
    }
    let oneLufs = try #require(measure(one).loudness?.integratedLufs)
    let twoLufs = try #require(measure(two).loudness?.integratedLufs)
    #expect(abs(oneLufs - (-3.01)) < 0.1)
    #expect(abs(twoLufs - 0.0) < 0.1)
}

@Test func testLoudnessTruePeakExceedsSamplePeak() throws {
    // fs/4 sine phase-shifted 45 degrees: every sample is +-0.707 of the real crest.
    let url = try writeSignal(sampleRate: 48_000, seconds: 2) { _, n in
        Float(sin(Double.pi / 2.0 * Double(n) + Double.pi / 4.0))
    }
    let result = measure(url)
    let loudness = try #require(result.loudness)
    #expect(abs(result.peakDbfs - (-3.0103)) < 0.2)
    #expect(abs(try #require(loudness.truePeakDbtp) - 0.0) < 0.2)
    #expect(try #require(loudness.truePeakDbtp) >= result.peakDbfs)
    #expect(loudness.truePeakOversampling == 4)
    #expect(result.truePeakDbfs == loudness.truePeakDbtp)
}

@Test func testLoudnessTruePeakOversamplingFactorFollowsSampleRate() throws {
    let at96 = try writeSignal(sampleRate: 96_000, seconds: 1) { _, n in
        Float(0.5 * sin(2.0 * Double.pi * 1000.0 * Double(n) / 96_000.0))
    }
    #expect(measure(at96).loudness?.truePeakOversampling == 2)
}

@Test func testLoudnessSilenceHasNilIntegratedWithReason() throws {
    let url = try writeSignal(sampleRate: 48_000, seconds: 5) { _, _ in 0 }
    let result = measure(url)
    let loudness = try #require(result.loudness)
    #expect(loudness.integratedLufs == nil)
    #expect(loudness.integratedUnavailableReason == "silent_below_absolute_gate_minus_70_lufs")
    #expect(loudness.loudnessRangeLu == nil)
    #expect(loudness.loudnessRangeUnavailableReason != nil)
    #expect(loudness.momentaryMaxLufs == nil)
    #expect(loudness.truePeakDbtp == nil)
    #expect(loudness.truePeakUnavailableReason == "zero_amplitude")
    #expect(result.peakDbfs == -120)
    let data = try JSONEncoder().encode(result)
    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let nested = try #require(object["loudness"] as? [String: Any])
    #expect(object["true_peak_dbfs"] is NSNull)
    #expect(nested["true_peak_dbtp"] is NSNull)
    #expect(nested["true_peak_unavailable_reason"] as? String == "zero_amplitude")
    #expect(!loudness.complete)
}

@Test func testLoudnessTooShortFileHasNilIntegratedWithReason() throws {
    let url = try writeSignal(sampleRate: 48_000, seconds: 0.2) { _, n in
        Float(0.5 * sin(2.0 * Double.pi * 1000.0 * Double(n) / 48_000.0))
    }
    let loudness = try #require(measure(url).loudness)
    #expect(loudness.integratedLufs == nil)
    #expect(loudness.integratedUnavailableReason == "too_short_for_400ms_block")
    #expect(loudness.loudnessRangeUnavailableReason == "too_short_for_3s_window")
    #expect(loudness.blockCount == 0)
    #expect(try #require(loudness.truePeakDbtp) > -7.0)
}

@Test func testLoudnessRelativeGateIgnoresQuietPassage() throws {
    // 10 s at -20 dBFS followed by 10 s at -50 dBFS: the quiet half sits below the
    // relative gate and must not drag the integrated value down.
    let rate = 48_000.0
    let url = try writeSignal(sampleRate: rate, seconds: 20) { _, n in
        let amp = n < Int(10 * rate) ? amplitude(-20) : amplitude(-50)
        return Float(amp * sin(2.0 * Double.pi * 997.0 * Double(n) / rate))
    }
    let loudness = try #require(measure(url).loudness)
    #expect(abs(try #require(loudness.integratedLufs) - (-20.0)) < 0.1)
    #expect(loudness.gatedBlockCount < loudness.blockCount)
}

@Test func testLoudnessRangeOfTwoLevels() throws {
    // 6 s at -20 dBFS then 6 s at -30 dBFS: LRA = P95 - P10 = 10 LU.
    let rate = 48_000.0
    let url = try writeSignal(sampleRate: rate, seconds: 12) { _, n in
        let amp = n < Int(6 * rate) ? amplitude(-20) : amplitude(-30)
        return Float(amp * sin(2.0 * Double.pi * 997.0 * Double(n) / rate))
    }
    let loudness = try #require(measure(url).loudness)
    #expect(abs(try #require(loudness.loudnessRangeLu) - 10.0) < 0.3)
}

@Test func testLoudnessFivePointOneExcludesLFE() throws {
    // Tone on the LFE channel only: excluded from the measurement -> silent.
    let url = try writeSignal(sampleRate: 48_000, seconds: 2, channels: 6) { channel, n in
        channel == 3 ? Float(0.5 * sin(2.0 * Double.pi * 100.0 * Double(n) / 48_000.0)) : 0
    }
    let loudness = try #require(measure(url).loudness)
    #expect(loudness.integratedLufs == nil)
}

@Test func testLoudnessFivePointOneWeighsSurrounds() throws {
    // One tone on L, then the same tone on Ls: 10 log10(1.41) = 1.49 LU louder.
    func integrated(on active: Int) throws -> Double {
        let url = try writeSignal(sampleRate: 48_000, seconds: 2, channels: 6) { channel, n in
            channel == active ? Float(0.1 * sin(2.0 * Double.pi * 997.0 * Double(n) / 48_000.0)) : 0
        }
        return try #require(measure(url).loudness?.integratedLufs)
    }
    #expect(abs(try integrated(on: 4) - (try integrated(on: 0)) - 1.492) < 0.01)
}

@Test func testLoudnessFilterCoefficientsFollowSampleRate() {
    // Stage 1 at 48 kHz: values published in BS.1770-4 Table 1.
    let c = LoudnessMeter.shelfCoefficients(sampleRate: 48_000)
    #expect(abs(c.b0 - 1.53512485958697) < 1e-9)
    #expect(abs(c.b1 - (-2.69169618940638)) < 1e-9)
    #expect(abs(c.a1 - (-1.69065929318241)) < 1e-9)
    #expect(abs(c.a2 - 0.73248077421585) < 1e-9)
    #expect(abs(c.b2 - 1.198392810853) < 1e-9)
    let h = LoudnessMeter.highPassCoefficients(sampleRate: 48_000)
    #expect(h.b0 == 1 && h.b1 == -2 && h.b2 == 1)
    #expect(abs(h.a1 - (-1.990047454834)) < 1e-9)
    #expect(abs(h.a2 - 0.990072250366) < 1e-9)
    let c96 = LoudnessMeter.shelfCoefficients(sampleRate: 96_000)
    #expect(abs(c96.a1 - c.a1) > 0.1)
}

@Test func testLoudnessAgreesWithScoreLoudness() throws {
    // The two meters in this module must give one integrated value for one signal: 48 kHz
    // stereo, different channels, a level step for the gates.
    let count = 12 * 48_000
    func sample(_ channel: Int, _ n: Int) -> Double {
        let gain = n < count / 2 ? 0.2 : 0.02
        let t = Double(n) / 48_000.0
        return gain * (sin(2 * .pi * 80 * t) + 0.5 * sin(2 * .pi * (channel == 0 ? 1_200 : 5_000) * t))
    }
    let url = try writeSignal(sampleRate: 48_000, seconds: 12) { Float(sample($0, $1)) }
    let integrated = try #require(measure(url).loudness?.integratedLufs)
    var score = ScoreLoudness(count: count, boundaries: [0, count])
    score.consume([(0..<count).map { sample(0, $0) }, (0..<count).map { sample(1, $0) }])
    #expect(abs(integrated - (try score.result().integrated)) < 0.01)
}

private func measureSteps(_ levels: [Double], secondsPerStep: Int) throws -> AudioAnalyzer.Loudness {
    let gains = levels.map(amplitude)
    let period = (0..<48).map { sin(2 * Double.pi * Double($0) / 48) }
    let url = try writeSignal(sampleRate: 48_000, seconds: Double(levels.count * secondsPerStep)) { _, n in
        Float(gains[n / (48_000 * secondsPerStep)] * period[n % 48])
    }
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    return try #require(measure(url).loudness)
}

@Test func testLoudnessEBU3341Case1() throws {
    let reading = try measureSteps([-23], secondsPerStep: 20)
    #expect(reading.blockCount == 197)
    #expect(reading.gatedBlockCount == 197)
    #expect(reading.integratedLufs == -22.993)
    #expect(abs(try #require(reading.momentaryMaxLufs) + 23) < 0.1)
    #expect(abs(try #require(reading.shortTermMaxLufs) + 23) < 0.1)
}

@Test func testLoudnessEBU3341Case4() throws {
    let levels = [-72.0, -36] + Array(repeating: -23.0, count: 6) + [-36, -72]
    let reading = try measureSteps(levels, secondsPerStep: 10)
    #expect(reading.blockCount == 997)
    #expect(reading.gatedBlockCount == 603)
    #expect(abs(try #require(reading.integratedLufs) + 23) < 0.1)
}

@Test func testLoudnessEBU3342Case4() throws {
    let reading = try measureSteps([-50, -35, -20, -35, -50], secondsPerStep: 20)
    #expect(abs(try #require(reading.loudnessRangeLu) - 15) < 1)
}

@Test func testLoudnessRangeRejectsExtremePercentiles() throws {
    // The first and last windows reach the extremes, but fewer than 5% do so.
    let levels = [-34.0] + Array(repeating: -24.0, count: 24) + [-14]
    let reading = try measureSteps(levels, secondsPerStep: 3)
    #expect(abs(try #require(reading.loudnessRangeLu)) < 0.01)
}

@Test func testLoudnessEBU3341Case13() throws {
    let gain = amplitude(-23)
    let url = try writeSignal(sampleRate: 48_000, seconds: 1.44) { _, n in
        guard (1920..<21120).contains(n) else { return 0 }
        return Float(gain * sin(2 * Double.pi * Double(n) / 48))
    }
    let reading = try #require(measure(url).loudness)
    #expect(abs(try #require(reading.momentaryMaxLufs) + 23) < 0.1)
    #expect(reading.blockCount == 11)
}

@Test func testLoudnessEBU3341Case16() throws {
    let url = try writeSignal(sampleRate: 48_000, seconds: 1) { _, n in
        let taper = min(1.0, Double(min(n, 47_999 - n)) / 480)
        return Float(0.5 * taper * sin(Double.pi * (Double(n) / 2 + 0.25)))
    }
    let result = measure(url)
    #expect(abs(result.peakDbfs + 9.031) < 0.01)
    #expect(abs(try #require(result.truePeakDbfs) + 6.021) < 0.1)
}

@Test func testLoudnessFiniteAbsoluteGateAndQuietPeak() throws {
    let below = try measureSteps([-70.1], secondsPerStep: 1)
    #expect(below.integratedUnavailableReason == "silent_below_absolute_gate_minus_70_lufs")
    #expect(below.gatedBlockCount == 0)
    let above = try measureSteps([-69.9], secondsPerStep: 1)
    #expect(above.gatedBlockCount == 7)
    let quiet = try measureSteps([-140], secondsPerStep: 1)
    #expect(abs(try #require(quiet.truePeakDbtp) + 140) < 0.1)
    #expect(quiet.truePeakUnavailableReason == nil)
}
