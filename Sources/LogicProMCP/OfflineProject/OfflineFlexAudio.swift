import Accelerate
import AVFoundation
import Foundation

/// The average pitch of a stretch of an audio region's file (#305). Logic measures it again for both
/// halves of a split note and does not correct a wrong one when it opens a project, so a split has
/// to bring it. Within 0.03 semitones of Logic's own values on five notes and four halves.
enum OfflineFlexAudio {
    static let window = 0.03, hop = 0.01, reach = 7.0, clearness: Float = 0.8
    static let mergeWindow = 0.03, mergeHop = 0.005, mergeClearness = 0.7, mergeRange = 28.0...96.0, unvoiced = 69.0

    /// Mean pitch in semitones over the voiced 30 ms frames, looked for within a fifth of `near`; nil without any.
    static func pitch(_ x: [Float], rate: Double, near: Double) -> Double? {
        func period(_ pitch: Double) -> Double { rate / (440 * pow(2, (pitch - 69) / 12)) }
        let low = max(2, Int(period(near + reach))), high = Int(period(near - reach)) + 1
        let frame = max(Int(window * rate), 2 * high), body = frame - high, step = max(1, Int(hop * rate))
        guard x.count >= frame, high > low + 2 else { return nil }
        var sum = 0.0, count = 0
        x.withUnsafeBufferPointer { p in
            guard let base = p.baseAddress else { return }
            func dot(_ a: Int, _ b: Int) -> Float {
                var out: Float = 0
                vDSP_dotpr(base + a, 1, base + b, 1, &out, vDSP_Length(body))
                return out
            }
            for at in stride(from: 0, through: x.count - frame, by: step) {
                let own = dot(at, at)
                guard own / Float(body) > 1e-6 else { continue }
                let r = (low...high).map { lag in 2 * dot(at, at + lag) / (own + dot(at + lag, at + lag) + 1e-12) }
                guard let k = (1..<(r.count - 1)).max(by: { r[$0] < r[$1] }), r[k] >= clearness else { continue }
                let bend = Double(r[k - 1] - 2 * r[k] + r[k + 1]), shift = bend == 0 ? 0 : Double(r[k - 1] - r[k + 1]) / (2 * bend)
                sum += 69 + 12 * log2(rate / (Double(low + k) + shift) / 440)
                count += 1
            }
        }
        return count > 0 ? sum / Double(count) : nil
    }

    /// Frozen merge_method.py. Measure only the selected centres, using real audio on either
    /// side when available. An unvoiced centre contributes 69 to the whole-span mean.
    static func mergedPitch(_ x: [Float], rate: Double, span: Range<Int>? = nil, stepSeconds: Double = mergeHop) -> Double? {
        let centres = span ?? x.indices
        guard !centres.isEmpty, centres.lowerBound >= 0, centres.upperBound <= x.count else { return nil }
        func period(_ pitch: Double) -> Double { rate / (440 * pow(2, (pitch - 69) / 12)) }
        let low = max(2, Int(period(mergeRange.upperBound))), high = Int(period(mergeRange.lowerBound)) + 1
        let body = Int(mergeWindow * rate), pad = body + high + 4, step = max(1, Int((stepSeconds * rate).rounded(.toNearestOrEven)))
        guard !x.isEmpty, body > 0, high > low + 2 else { return nil }
        let z = [Double](repeating: 0, count: pad) + x.map(Double.init) + [Double](repeating: 0, count: pad)
        var energy = [0.0]
        energy.reserveCapacity(z.count + 1)
        for v in z { energy.append(energy[energy.count - 1] + v * v) }
        func power(_ at: Int) -> Double { energy[at + body] - energy[at] }
        var sum = 0.0, count = 0
        z.withUnsafeBufferPointer { p in
            guard let base = p.baseAddress else { return }
            for middle in stride(from: pad + centres.lowerBound, to: pad + centres.upperBound, by: step) {
                let at = middle - body / 2
                count += 1
                sum += unvoiced
                guard power(at) / Double(body) >= 1e-6 else { continue }
                // Both windows of a lag lie evenly around the moment, so the range of lags does not matter.
                let r = (1...high).map { lag -> Double in
                    let i = at - lag / 2, j = i + lag
                    var product: Double = 0
                    vDSP_dotprD(base + i, 1, base + j, 1, &product, vDSP_Length(body))
                    return 2 * product / (power(i) + power(j) + 1e-12)
                }
                guard let drop = r.firstIndex(where: { $0 < 0 }), drop < r.count - 2 else { continue }
                let peaks = (max(drop, 1)..<(r.count - 1)).filter { i in
                    r[i] > 0 && r[i] >= r[i - 1] && r[i] > r[i + 1]
                }
                guard let best = peaks.map({ r[$0] }).max(), best >= mergeClearness,
                      let k = peaks.first(where: { r[$0] >= 0.9 * best }), k + 1 >= low else { continue }
                let bend = r[k - 1] - 2 * r[k] + r[k + 1], shift = bend == 0 ? 0 : (r[k - 1] - r[k + 1]) / (2 * bend)
                sum += 69 + 12 * log2(rate / (Double(k + 1) + shift) / 440) - unvoiced
            }
        }
        return sum / Double(count)
    }

    /// Logic marks legato transitions even when the analysis leaves a short space (467
    /// frames at 44.1 kHz). The last silent gap starts 441 frames before the tone ends.
    /// Allow 10 ms per boundary, keeping at least
    /// half of even a short gap. Test peak per channel so a transient or opposite phases survive.
    static func checkGap(_ gap: Range<Int>, rate: Double, near: Bool, sample: (Int) -> Float) throws {
        if gap.isEmpty || (near && gap.count <= Int(rate * 0.015)) { return }
        let edge = min(gap.count / 4, Int(rate * 0.010))
        for i in (gap.lowerBound + edge)..<(gap.upperBound - edge) {
            guard abs(sample(i)) < 0.001 else {
                throw LogicProjectData.Failure.outOfRange("flex_merge found sound between the notes. Breath or noise can change the merged pitch by more than 0.1 semitone. Use Logic’s Join tool or edit the notes separately with flex_notes.")
            }
        }
    }

    /// Read the surrounding audio for merge windows, but keep split measurements unpadded.
    static func samples(_ url: URL, start: Int, frames: Int, mergeGap: Range<Int>? = nil, near: Bool = false) throws
        -> (samples: [Float], rate: Double, span: Range<Int>) {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        let margin = mergeGap == nil ? 0 : Int(rate * mergeWindow)
        let first = max(0, start - margin)
        let count = min(Int(file.length), start + frames + margin) - first
        guard start >= 0, frames > 0, count <= Int(UInt32.max), Int64(start + frames) <= file.length,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(count)) else {
            throw LogicProjectData.Failure.outOfRange("the audio file \(url.lastPathComponent) is shorter than the note")
        }
        file.framePosition = AVAudioFramePosition(first)
        try file.read(into: buffer, frameCount: AVAudioFrameCount(count))
        guard let data = buffer.floatChannelData, Int(buffer.frameLength) == count else {
            throw LogicProjectData.Failure.outOfRange("the audio file \(url.lastPathComponent) could not be read")
        }
        let channels = Int(file.processingFormat.channelCount)
        var out = [Float](repeating: 0, count: count)
        let offset = start - first
        for c in 0..<channels {
            if let gap = mergeGap {
                try checkGap(gap, rate: rate, near: near) { data[c][offset + $0] }
            }
            for i in 0..<count { out[i] += data[c][i] / Float(channels) }
        }
        return (out, rate, offset..<(offset + frames))
    }
}

extension LogicProjectData {
    /// The file of an audio region: in the project's own Audio Files folder, else at the path the project records.
    func flexAudioFile(entryHead: Int, project: String?) throws -> (url: URL, offset: Int) {
        guard let region = audioRegionRecord(entryHead: entryHead),
              let file = records.first(where: { $0.tag == Audio.fileTag && Self.u16(bytes, $0.start + Markers.slotAt) == Self.u16(bytes, region.start + Markers.slotAt) }) else {
            throw Failure.outOfRange("the region's audio file is not recorded in a way this editor reads")
        }
        let name = fileName(file), at = fileMagic(file) + Audio.pathAt
        guard at + Audio.folderLength <= file.end, !name.contains("/") else { throw Failure.outOfRange("the region's audio file is not recorded in a way this editor reads") }
        let folder = String(decoding: bytes[at..<(at + Audio.folderLength)].prefix { $0 != 0 }, as: UTF8.self)
        var places = [project.map { URL(fileURLWithPath: $0).appendingPathComponent("Media/Audio Files") }].compactMap { $0 }
        if folder.hasPrefix("/") { places.append(URL(fileURLWithPath: folder)) }
        guard let url = places.map({ $0.appendingPathComponent(name) }).first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw Failure.outOfRange("a split or merge needs audio, and the region's audio file \(name) was not found")
        }
        return (url, Self.u32(bytes, region.payload + Audio.regionOffsetAt))
    }
}
