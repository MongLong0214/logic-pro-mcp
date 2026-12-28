import AVFoundation
import Foundation
import Testing
@testable import LogicProMCP

@Suite("BS.1770 meter guards")
struct LoudnessMeterGuardTests {
    private func feed(_ meter: inout LoudnessMeter, channels: [[Float]]) {
        var pointers = channels.map { channel -> UnsafeMutablePointer<Float> in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: channel.count)
            p.initialize(from: channel, count: channel.count)
            return p
        }
        pointers.withUnsafeBufferPointer { buffer in
            meter.process(buffer.baseAddress!, frames: channels[0].count)
        }
        for p in pointers { p.deallocate() }
        pointers.removeAll()
    }

    @Test("A sample rate outside 8-768 kHz yields null loudness with a reason, never a crash")
    func unsupportedSampleRates() {
        for rate in [1.0, 4_000.0, 1_000_000.0, .infinity, .nan] {
            var meter = LoudnessMeter(sampleRate: rate, channelCount: 1)
            feed(&meter, channels: [[Float](repeating: 0.5, count: 4_000)])
            let result = meter.finish(truncated: false)
            #expect(result.integratedLufs == nil)
            #expect(result.integratedUnavailableReason == "unsupported_sample_rate")
            #expect(abs(result.truePeakDbtp - (-6.02)) < 1.5)
            #expect(result.truePeakDbtp >= -6.021)
            #expect(!result.complete)
        }
    }

    @Test("An infinite sample does not hide the block's finite peak")
    func infiniteSampleKeepsFinitePeak() {
        var meter = LoudnessMeter(sampleRate: 48_000, channelCount: 1)
        var samples = [Float](repeating: 0, count: 4_800)
        samples[10] = .infinity
        samples[20] = 0.5
        feed(&meter, channels: [samples])
        let result = meter.finish(truncated: false)
        #expect(result.truePeakDbtp > -6.5)
        #expect(result.truePeakDbtp.isFinite)
        #expect(!result.complete)
    }

    @Test("A NaN sample leaves the measurement incomplete")
    func nanSampleIsNotComplete() {
        var samples = (0..<48_000).map { Float(0.5 * sin(Double($0) * 0.13)) }
        var clean = LoudnessMeter(sampleRate: 48_000, channelCount: 1)
        feed(&clean, channels: [samples])
        #expect(clean.finish(truncated: false).complete)
        samples[24_000] = .nan
        var meter = LoudnessMeter(sampleRate: 48_000, channelCount: 1)
        feed(&meter, channels: [samples])
        let result = meter.finish(truncated: false)
        #expect(result.integratedLufs != nil)
        #expect(!result.complete)
    }

    @Test("A truncated file is measured but not complete")
    func truncatedIsNotComplete() {
        var meter = LoudnessMeter(sampleRate: 48_000, channelCount: 1)
        feed(&meter, channels: [(0..<48_000).map { Float(0.5 * sin(Double($0) * 0.13)) }])
        let result = meter.finish(truncated: true)
        #expect(result.integratedLufs != nil)
        #expect(!result.complete)
    }

    @Test("Past the length bound the loudness is refused and the peak still follows the file")
    func tooLongKeepsThePeak() {
        var meter = LoudnessMeter(sampleRate: 48_000, channelCount: 1, maxHops: 10)
        feed(&meter, channels: [[Float](repeating: 0.1, count: 48_000)])
        feed(&meter, channels: [[Float](repeating: 0.5, count: 4_800)])
        let result = meter.finish(truncated: false)
        #expect(result.integratedLufs == nil)
        #expect(result.integratedUnavailableReason == "too_long_for_loudness")
        #expect(result.loudnessRangeUnavailableReason == "too_long_for_loudness")
        #expect(result.truePeakDbtp >= -6.021)
    }

    @Test("Channel weights follow the layout's labels, not the channel position")
    func weightsFollowLabels() {
        func weights(_ tag: AudioChannelLayoutTag, _ count: Int) -> [Double] {
            LoudnessMeter.channelWeights(channelCount: count, layout: AVAudioChannelLayout(layoutTag: tag))
        }
        // L R C LFE Ls Rs, then the AAC order C L R Ls Rs LFE.
        #expect(weights(kAudioChannelLayoutTag_MPEG_5_1_A, 6) == [1, 1, 1, 0, 1.41, 1.41])
        #expect(weights(kAudioChannelLayoutTag_MPEG_5_1_D, 6) == [1, 1, 1, 1.41, 1.41, 0])
        // A 5.1 WAV with back channels (mask 0x3F), then 7.1 with side and rear pairs.
        #expect(weights(kAudioChannelLayoutTag_WAVE_5_1_B, 6) == [1, 1, 1, 0, 1.41, 1.41])
        #expect(weights(kAudioChannelLayoutTag_WAVE_7_1, 8).filter { $0 == 1.41 }.count == 2)
        #expect(weights(kAudioChannelLayoutTag_WAVE_7_1, 8).filter { $0 == 0 }.count == 1)
        #expect(weights(kAudioChannelLayoutTag_Stereo, 2) == [1, 1])
        #expect(LoudnessMeter.channelWeights(channelCount: 6, layout: nil) == [1, 1, 1, 0, 1.41, 1.41])
    }

    @Test("Unavailable values are explicit nulls in the JSON")
    func unavailableValuesAreNull() throws {
        var meter = LoudnessMeter(sampleRate: 48_000, channelCount: 1)
        feed(&meter, channels: [[Float](repeating: 0.5, count: 4_800)])
        let data = try JSONEncoder().encode(meter.finish(truncated: false))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["integrated_lufs", "loudness_range_lu", "momentary_max_lufs", "short_term_max_lufs"] {
            #expect(object[key] is NSNull, "\(key)")
        }
    }
}
