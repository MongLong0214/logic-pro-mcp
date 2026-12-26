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
    func unsupportedSampleRates() throws {
        for rate in [1.0, 4_000.0, 1_000_000.0, .infinity, .nan] {
            var meter = LoudnessMeter(sampleRate: rate, channelCount: 1)
            feed(&meter, channels: [[Float](repeating: 0.5, count: 4_000)])
            let result = meter.finish(truncated: false)
            #expect(result.integratedLufs == nil)
            #expect(result.integratedUnavailableReason == "unsupported_sample_rate")
            #expect(abs(try #require(result.truePeakDbtp) - (-6.02)) < 1.5)
            #expect(try #require(result.truePeakDbtp) >= -6.021)
            #expect(!result.complete)
        }
    }

    @Test("An infinite sample does not hide the block's finite peak")
    func infiniteSampleKeepsFinitePeak() throws {
        var meter = LoudnessMeter(sampleRate: 48_000, channelCount: 1)
        var samples = [Float](repeating: 0, count: 4_800)
        samples[10] = .infinity
        samples[20] = 0.5
        feed(&meter, channels: [samples])
        let result = meter.finish(truncated: false)
        #expect(try #require(result.truePeakDbtp) > -6.5)
        #expect(try #require(result.truePeakDbtp).isFinite)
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
    func tooLongKeepsThePeak() throws {
        var meter = LoudnessMeter(sampleRate: 48_000, channelCount: 1, maxHops: 10)
        feed(&meter, channels: [[Float](repeating: 0.1, count: 48_000)])
        feed(&meter, channels: [[Float](repeating: 0.5, count: 4_800)])
        let result = meter.finish(truncated: false)
        #expect(result.integratedLufs == nil)
        #expect(result.integratedUnavailableReason == "too_long_for_loudness")
        #expect(result.loudnessRangeUnavailableReason == "too_long_for_loudness")
        #expect(try #require(result.truePeakDbtp) >= -6.021)
    }

    @Test("The hop cap applies to complete hops regardless of chunk boundaries")
    func hopLimitAcrossChunks() {
        let samples = [Float](repeating: 0.1, count: 48_000) + [Float](repeating: 0.5, count: 4_800)
        for count in [48_000, 52_799, 52_800] {
            var whole = LoudnessMeter(sampleRate: 48_000, channelCount: 1, maxHops: 10)
            var split = whole
            feed(&whole, channels: [Array(samples.prefix(count))])
            feed(&split, channels: [Array(samples.prefix(48_000))])
            if count > 48_000 { feed(&split, channels: [Array(samples[48_000..<count])]) }
            let result = whole.finish(truncated: false)
            let chunked = split.finish(truncated: false)
            #expect(result == chunked)
            #expect((count < 52_800) ? result.complete : !result.complete)
            if count == 52_800 {
                #expect(result.momentaryMaxLufs == nil)
                #expect(result.integratedUnavailableReason == "too_long_for_loudness")
            }
        }
    }

    @Test("11,025 Hz hops alternate between 1,103 and 1,102 frames")
    func roundedHopEnds() throws {
        // An isolated impulse on each hop's last frame contributes only its first
        // output there. At 11,025 Hz the shelf b0 is 1.3865361929457163, RLB b0 is 1.
        let energy = pow(0.5 * 1.3865361929457163, 2.0)
        for (index, end) in [1103, 2205, 3308, 4410].enumerated() {
            var probe = LoudnessMeter(sampleRate: 11_025, channelCount: 1)
            feed(&probe, channels: [[Float](repeating: 0, count: end - 1)])
            #expect(probe.hopEnergies == [Double](repeating: 0, count: index))
            feed(&probe, channels: [[0.5]])
            try #require(probe.hopEnergies.count == index + 1)
            #expect(abs(probe.hopEnergies[index] - energy) < 1e-12)
            if end == 4410 {
                let block = probe.finish(truncated: false)
                #expect(block.integratedLufs == -40.317)
            }
        }

        var meter = LoudnessMeter(sampleRate: 11_025, channelCount: 1)
        let samples = (0..<33_075).map { Float(0.5 * sin(Double($0) * 0.57)) }
        feed(&meter, channels: [Array(samples.prefix(4410))])
        var first = meter
        let reading = first.finish(truncated: false)
        #expect(reading.blockCount == 1)
        let power = first.hopEnergies.reduce(0, +) / 4410
        let expected = -0.691 + 10 * log10(power)
        #expect(abs(try #require(reading.integratedLufs) - expected) <= 0.0005)
        feed(&meter, channels: [Array(samples.dropFirst(4410))])
        let full = meter.finish(truncated: false)
        #expect(full.blockCount == 27)
        #expect(full.loudnessRangeLu == 0)
        #expect(full.shortTermMaxLufs != nil)
    }

    @Test("Only the 40 ms offset short-term window catches both bursts")
    func shortTermGrid() throws {
        var samples = [Float](repeating: 0, count: 153_600)
        samples[1920] = 0.5
        samples[1920 + 144_000 - 240] = 0.5
        var meter = LoudnessMeter(sampleRate: 48_000, channelCount: 1)
        feed(&meter, channels: [samples])
        let reading = meter.finish(truncated: false)
        let loudest = try #require(reading.shortTermMaxLufs)
        let single = -0.691 + 10 * log10(meter.hopEnergies[0] / 144_000)
        #expect(abs(loudest - single - 3.0103) < 0.01)
    }

    @Test("Only a 30 ms start catches both impulses on the 10 ms grid")
    func tenMillisecondGrid() {
        // Direct-form response of the published 48 kHz biquads to two 0.5
        // impulses, one at the start and one 240 frames before the window ends.
        for length in [19_200, 144_000] {
            var samples = [Float](repeating: 0, count: length + 4800)
            samples[1440] = 0.5
            samples[1440 + length - 240] = 0.5
            var meter = LoudnessMeter(sampleRate: 48_000, channelCount: 1)
            feed(&meter, channels: [samples])
            let reading = meter.finish(truncated: false)
            if length == 19_200 {
                #expect(reading.momentaryMaxLufs == -42.705)
            } else {
                #expect(reading.shortTermMaxLufs == -51.456)
            }
        }
    }

    @Test("The last full windows include a crest after the final 10 ms boundary")
    func finalWindows() {
        var meter = LoudnessMeter(sampleRate: 48_000, channelCount: 1)
        feed(&meter, channels: [[Float](repeating: 0, count: 144_000) + [0.5]])
        let reading = meter.finish(truncated: false)
        // Only the first filtered sample fits. Divide (0.5 * 1.535124859587)^2
        // by the full window lengths of 19,200 and 144,000 frames.
        #expect(reading.momentaryMaxLufs == -45.822)
        #expect(reading.shortTermMaxLufs == -54.572)
        #expect(reading.integratedLufs == nil)
        #expect(reading.loudnessRangeLu == nil)
    }

    @Test("An isolated intersample crest survives the chunk carry and EOF flush")
    func isolatedCrest() throws {
        for tail in [0, 32] {
            var meter = LoudnessMeter(sampleRate: 48_000, channelCount: 1)
            feed(&meter, channels: [[Float](repeating: 0, count: 4095) + [0.5]])
            feed(&meter, channels: [[0.5] + [Float](repeating: 0, count: tail)])
            let result = meter.finish(truncated: false)
            let peak = try #require(result.truePeakDbtp)
            #expect(peak > -4.2 && peak < -3.8)
        }
    }

    @Test("A 7.1 WAVE bitmap excludes LFE from loudness while retaining its peak")
    func bitmapLFE() {
        var raw = AudioChannelLayout()
        raw.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelBitmap
        raw.mChannelBitmap = AudioChannelBitmap(rawValue: 0x63F)
        let layout = AVAudioChannelLayout(layout: &raw)
        let weights = LoudnessMeter.channelWeights(channelCount: 8, layout: layout)
        #expect(weights == [1, 1, 1, 0, 1, 1, 1.41, 1.41])
        var meter = LoudnessMeter(sampleRate: 48_000, channelCount: 8, channelLayout: layout)
        var channels = Array(repeating: [Float](repeating: 0, count: 19_200), count: 8)
        channels[3] = (0..<19_200).map { Float(0.5 * sin(Double($0) * 0.013)) }
        feed(&meter, channels: channels)
        let result = meter.finish(truncated: false)
        #expect(result.integratedUnavailableReason == "silent_below_absolute_gate_minus_70_lufs")
        #expect(result.momentaryMaxLufs == nil)
        #expect(result.truePeakDbtp != nil)
    }

    @Test("CICP 15 excludes LFE3 from loudness and still measures its peak")
    func cicp15LFE3() throws {
        let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_CICP_15))
        var channels = Array(repeating: [Float](repeating: 0, count: 19_200), count: 12)
        channels[6] = (0..<19_200).map { Float(0.5 * sin(Double($0) * 0.013)) }
        var meter = LoudnessMeter(sampleRate: 48_000, channelCount: 12, channelLayout: layout)
        feed(&meter, channels: channels)
        let reading = meter.finish(truncated: false)
        #expect(reading.integratedLufs == nil)
        #expect(reading.integratedUnavailableReason == "silent_below_absolute_gate_minus_70_lufs")
        #expect(!reading.complete)
        #expect(reading.truePeakDbtp != nil)
    }

    @Test("CICP 19 weights the explicit side pair and leaves the rear pair at unity")
    func cicp19Surrounds() throws {
        let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_CICP_19))
        let weights = LoudnessMeter.channelWeights(channelCount: 12, layout: layout)
        #expect(weights == [1, 1, 1, 0, 1, 1, 1.41, 1.41, 1, 1, 1, 1])
        func level(_ channel: Int) throws -> Double {
            var channels = Array(repeating: [Float](repeating: 0, count: 19_200), count: 12)
            channels[channel] = (0..<19_200).map { Float(0.5 * sin(Double($0) * 0.13)) }
            var meter = LoudnessMeter(sampleRate: 48_000, channelCount: 12, channelLayout: layout)
            feed(&meter, channels: channels)
            let reading = meter.finish(truncated: false)
            return try #require(reading.integratedLufs)
        }
        let difference = try level(6) - level(4)
        #expect(abs(difference - 1.492) < 0.002)
    }

    @Test("An unknown channel does not erase the AAC surround and LFE positions")
    func partialLabels() throws {
        let labels: [AudioChannelLabel] = [
            kAudioChannelLabel_Unknown, kAudioChannelLabel_Left, kAudioChannelLabel_Right,
            kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround, kAudioChannelLabel_LFEScreen
        ]
        let offset = try #require(MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions))
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: offset + labels.count * MemoryLayout<AudioChannelDescription>.stride,
            alignment: MemoryLayout<AudioChannelLayout>.alignment
        )
        defer { raw.deallocate() }
        let pointer = raw.initializeMemory(as: AudioChannelLayout.self, repeating: AudioChannelLayout(), count: 1)
        pointer.pointee.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions
        pointer.pointee.mNumberChannelDescriptions = UInt32(labels.count)
        let descriptions = (raw + offset).initializeMemory(
            as: AudioChannelDescription.self, repeating: AudioChannelDescription(), count: labels.count
        )
        for (index, label) in labels.enumerated() { descriptions[index].mChannelLabel = label }
        let layout = AVAudioChannelLayout(layout: pointer)
        #expect(LoudnessMeter.channelWeights(channelCount: 6, layout: layout) == [1, 1, 1, 1.41, 1.41, 0])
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
        #expect(weights(kAudioChannelLayoutTag_Stereo, 6) == [1, 1, 1, 1, 1, 1])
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
