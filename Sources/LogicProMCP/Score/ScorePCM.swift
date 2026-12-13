import Accelerate
import AudioToolbox
import AVFoundation
import Foundation

/// Stereo, planar Float64. Every read uses absolute coordinates, including FIR
/// phase. Only the ends of the recording (never a bar or block) are zero padded.
struct ScorePCM {
    typealias Block = [[Double]]
    let rate: Int
    let count: Int
    let read: (Range<Int>) throws -> Block

    static func open(_ bytes: NSData, candidate: Bool) throws -> ScorePCM {
        let file = try MemoryAudioFile(bytes)
        let description = file.description
        let rate = description.mSampleRate
        guard description.mFormatID == kAudioFormatLinearPCM, description.mChannelsPerFrame == 2,
              (8_000...192_000).contains(rate), rate.rounded() == rate,
              file.length > 0, Double(file.length) <= rate * 7200,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat64, sampleRate: rate,
                                         channels: 2, interleaved: false)
        else { throw ScoreMeasurement.Failure.invalidPCM }
        try file.setFormat(format)
        let floating = description.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let rail = floating ? 1.0 : 1 - exp2(1 - Double(description.mBitsPerChannel))
        let count = Int(file.length)
        return ScorePCM(rate: Int(rate), count: count) { range in
            let start = max(0, range.lowerBound)
            let end = min(count, range.upperBound)
            var result = Self.empty(range.count)
            guard end > start else { return result }
            let size = AVAudioFrameCount(end - start)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: size)
            else { throw ScoreMeasurement.Failure.invalidPCM }
            try file.read(into: buffer, start: start, count: size)
            guard buffer.frameLength == size else {
                throw ScoreMeasurement.Failure.incomplete
            }
            let buffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            guard buffers.count == 2 else { throw ScoreMeasurement.Failure.invalidPCM }
            for ch in 0..<2 {
                guard let data = buffers[ch].mData, Int(buffers[ch].mDataByteSize) >= Int(size) * MemoryLayout<Double>.size
                else { throw ScoreMeasurement.Failure.invalidPCM }
                let samples = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Double.self), count: Int(size))
                for x in samples {
                    guard x.isFinite, abs(x) <= 1 else { throw ScoreMeasurement.Failure.invalidPCM }
                    if candidate && (x >= rail || x <= -1) { throw ScoreMeasurement.Failure.clipped }
                }
                let offset = start - range.lowerBound
                result[ch].replaceSubrange(offset..<(offset + Int(size)), with: samples)
            }
            return result
        }
    }

    static func empty(_ n: Int) -> Block {
        Array(repeating: Array(repeating: 0, count: n), count: 2)
    }

    /// Check native samples before either resampling or removing latency.
    /// Even samples outside the retained output range must be finite and unclipped.
    func validateAllFrames() throws {
        for start in stride(from: 0, to: count, by: 48_000) {
            try Task.checkCancellation()
            _ = try read(start..<min(count, start + 48_000))
        }
    }

    /// No delay search. The host has already measured the output chain.
    func dropping(_ frames: Int) throws -> ScorePCM {
        guard frames >= 0, frames < count else { throw ScoreMeasurement.Failure.incomplete }
        return ScorePCM(rate: rate, count: count - frames) { range in
            var samples = try read((range.lowerBound + frames)..<(range.upperBound + frames))
            let prefix = min(range.count, max(0, -range.lowerBound))
            if prefix > 0 {
                for ch in 0..<2 { samples[ch].replaceSubrange(0..<prefix, with: repeatElement(0, count: prefix)) }
            }
            return samples
        }
    }

    func converted(to target: Int = 48_000) throws -> ScorePCM {
        guard rate != target else { return self }
        let fir = try Polyphase(input: rate, output: target)
        let length = (count * target + rate - 1) / rate
        return ScorePCM(rate: target, count: length) { range in
            let lo = max(0, range.lowerBound)
            let hi = min(length, range.upperBound)
            var result = Self.empty(range.count)
            guard hi > lo else { return result }
            let start = lo * fir.down / fir.up - fir.radius
            let end = (hi - 1) * fir.down / fir.up + fir.radius + 1
            let source = try read(start..<end)
            for channel in 0..<2 {
                source[channel].withUnsafeBufferPointer { input in
                    result[channel].withUnsafeMutableBufferPointer { output in
                        fir.weights.withUnsafeBufferPointer { taps in
                            for index in lo..<hi {
                                let position = index * fir.down
                                let offset = position / fir.up - fir.radius - start
                                let phase = position % fir.up
                                vDSP_dotprD(input.baseAddress! + offset, 1,
                                            taps.baseAddress! + phase * fir.width, 1,
                                            output.baseAddress! + (index - range.lowerBound),
                                            vDSP_Length(fir.width))
                            }
                        }
                    }
                }
            }
            return result
        }
    }

    /// Independent encoding-only control for the 44.1 kHz 24-bit output path.
    func control() throws -> ScorePCM {
        let low = try converted(to: 44_100)
        let quantized = ScorePCM(rate: low.rate, count: low.count) { range in
            try low.read(range).map { channel in
                channel.map { min(8_388_607, max(-8_388_608, ($0 * 8_388_608).rounded())) / 8_388_608 }
            }
        }
        let restored = try quantized.converted()
        return ScorePCM(rate: rate, count: count) { range in
            var values = try restored.read(range)
            if range.upperBound > count {
                let start = max(0, count - range.lowerBound)
                for ch in 0..<2 {
                    values[ch].replaceSubrange(start..., with: repeatElement(0, count: range.count - start))
                }
            }
            return values
        }
    }
}

/// Core Audio calls these two read-only callbacks for the lifetime of the
/// decoder. Its closure retains the owner even after ScoreSnapshot is gone.
private final class MemoryAudioFile {
    private let bytes: NSData
    private let source: AudioFileID
    private let decoder: ExtAudioFileRef
    let description: AudioStreamBasicDescription
    let length: Int64

    init(_ bytes: NSData) throws {
        self.bytes = bytes
        let context = Unmanaged.passUnretained(bytes).toOpaque()
        var handle: AudioFileID?
        let status = AudioFileOpenWithCallbacks(context, { raw, position, requested, output, actual in
            let data = Unmanaged<NSData>.fromOpaque(raw).takeUnretainedValue()
            actual.pointee = 0
            guard position >= 0 else { return kAudioFilePositionError }
            guard position < data.length else { return noErr }
            let n = min(Int(requested), data.length - Int(position))
            output.copyMemory(from: data.bytes.advanced(by: Int(position)), byteCount: n)
            actual.pointee = UInt32(n)
            return noErr
        }, nil, { raw in
            Int64(Unmanaged<NSData>.fromOpaque(raw).takeUnretainedValue().length)
        }, nil, 0, &handle)
        guard status == noErr, let source = handle else { throw ScoreMeasurement.Failure.invalidPCM }
        var wrapped: ExtAudioFileRef?
        guard ExtAudioFileWrapAudioFileID(source, false, &wrapped) == noErr, let decoder = wrapped else {
            AudioFileClose(source)
            throw ScoreMeasurement.Failure.invalidPCM
        }
        var info = AudioStreamBasicDescription()
        var frames: Int64 = 0
        var formatSize = UInt32(MemoryLayout.size(ofValue: info))
        var lengthSize = UInt32(MemoryLayout.size(ofValue: frames))
        guard ExtAudioFileGetProperty(decoder, kExtAudioFileProperty_FileDataFormat,
                                      &formatSize, &info) == noErr,
              ExtAudioFileGetProperty(decoder, kExtAudioFileProperty_FileLengthFrames,
                                      &lengthSize, &frames) == noErr else {
            ExtAudioFileDispose(decoder)
            AudioFileClose(source)
            throw ScoreMeasurement.Failure.invalidPCM
        }
        self.source = source
        self.decoder = decoder
        description = info
        length = frames
    }

    deinit {
        ExtAudioFileDispose(decoder)
        AudioFileClose(source)
    }

    func setFormat(_ format: AVAudioFormat) throws {
        let size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard ExtAudioFileSetProperty(decoder, kExtAudioFileProperty_ClientDataFormat,
                                      size, format.streamDescription) == noErr
        else { throw ScoreMeasurement.Failure.invalidPCM }
    }

    func read(into buffer: AVAudioPCMBuffer, start: Int, count: UInt32) throws {
        buffer.frameLength = count
        var frames = count
        guard ExtAudioFileSeek(decoder, Int64(start)) == noErr,
              ExtAudioFileRead(decoder, &frames, buffer.mutableAudioBufferList) == noErr,
              frames == count else { throw ScoreMeasurement.Failure.incomplete }
    }
}

private struct Polyphase {
    let up, down, radius, width: Int
    let weights: [Double]

    init(input: Int, output: Int) throws {
        var a = input, b = output
        while b != 0 { (a, b) = (b, a % b) }
        let u = output / a, d = input / a
        let m = max(u, d)
        guard m <= 192_000 else { throw ScoreMeasurement.Failure.invalidPCM }
        up = u
        down = d
        radius = (10 * m + u - 1) / u
        width = 2 * radius + 1
        // 20m+1 symmetric Kaiser-windowed sinc. Index from the filter
        // centre to compensate the entire delay, including fractional phases.
        let denominator = Self.i0(9)
        var taps = [Double]()
        taps.reserveCapacity(u * width)
        for phase in 0..<u {
            for i in -radius...radius {
                let k = i * u - phase
                guard abs(k) <= 10 * m else { taps.append(0); continue }
                let x = Double(k) / Double(m)
                let sinc = k == 0 ? 1 : sin(.pi * x) / (.pi * x)
                let window = Self.i0(9 * sqrt(max(0, 1 - x * x / 100))) / denominator
                taps.append(sinc * window * Double(u) / Double(m))
            }
        }
        weights = taps
    }

    private static func i0(_ x: Double) -> Double {
        var sum = 1.0, term = 1.0
        for i in 1...32 {
            term *= x * x / (4 * Double(i * i))
            sum += term
            if term < sum * 1e-16 { break }
        }
        return sum
    }
}
