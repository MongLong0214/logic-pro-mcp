import AVFoundation
import CryptoKit
import Foundation

/// #299 C4: how the level of one recording moves, and the Compressor settings that follow from it.
/// Measures in 10 ms blocks; everything 40 dB below the loudest block, or under -60 dBFS, is a pause.
struct DynamicsAnalysis: Codable, Equatable, Sendable {
    let artifactFingerprint: String
    let durationSeconds: Double
    let activeSeconds: Double
    let peakDbfs: Double
    /// Level of the 50 ms windows that are not pauses: tenth, fiftieth and ninety-fifth percentile.
    let quietLevelDbfs: Double
    let middleLevelDbfs: Double
    let loudLevelDbfs: Double
    /// Loud minus quiet level.
    let levelRangeDb: Double
    /// Peak minus the RMS level of the parts that are not pauses.
    let crestDb: Double
    let onsetsPerSecond: Double
    /// Middle distance between two onsets; nil with fewer than four.
    let onsetSpacingMs: Double?

    static let blockSeconds = 0.01
    static let pauseBelowLoudestDb = 40.0
    static let pauseFloorDbfs = -60.0
    static let onsetRiseDb = 9.0

    /// `blocks`: mean square and peak of each 10 ms block, over all channels.
    init(blocks: [(power: Double, peak: Double)], artifactFingerprint: String) {
        func db(_ power: Double) -> Double { power > 0 ? max(-160, 10 * log10(power)) : -160 }
        func percentile(_ sorted: [Double], _ part: Double) -> Double {
            sorted.isEmpty ? -160 : sorted[min(sorted.count - 1, Int((part * Double(sorted.count - 1)).rounded()))]
        }
        let levels = blocks.map { db($0.power) }
        let gate = max(Self.pauseFloorDbfs, (levels.max() ?? -160) - Self.pauseBelowLoudestDb)
        let active = blocks.indices.filter { levels[$0] > gate }
        var windows: [Double] = []
        for start in stride(from: 0, to: max(0, blocks.count - 4), by: 5) {
            let level = db(blocks[start..<start + 5].reduce(0) { $0 + $1.power } / 5)
            if level > gate { windows.append(level) }
        }
        windows.sort()
        var onsets: [Int] = []
        for index in blocks.indices where index >= 3 && levels[index] > gate {
            let earlier = max(gate, levels[(index - 3)..<index].min() ?? -160)
            if levels[index] - earlier >= Self.onsetRiseDb, index - (onsets.last ?? -100) >= 5 { onsets.append(index) }
        }
        let spacing = zip(onsets.dropFirst(), onsets).map { Double($0 - $1) * Self.blockSeconds * 1_000 }.sorted()
        let peak = blocks.map(\.peak).max() ?? 0
        let mean = active.isEmpty ? 0 : active.reduce(0) { $0 + blocks[$1].power } / Double(active.count)
        func tenth(_ value: Double) -> Double { (value * 10).rounded() / 10 }
        self.artifactFingerprint = artifactFingerprint
        durationSeconds = tenth(Double(blocks.count) * Self.blockSeconds)
        activeSeconds = tenth(Double(active.count) * Self.blockSeconds)
        peakDbfs = tenth(db(peak * peak))
        quietLevelDbfs = tenth(percentile(windows, 0.10))
        middleLevelDbfs = tenth(percentile(windows, 0.50))
        loudLevelDbfs = tenth(percentile(windows, 0.95))
        levelRangeDb = tenth(percentile(windows, 0.95) - percentile(windows, 0.10))
        crestDb = tenth(db(peak * peak) - db(mean))
        onsetsPerSecond = active.isEmpty ? 0 : (Double(onsets.count) / (Double(active.count) * Self.blockSeconds) * 100).rounded() / 100
        onsetSpacingMs = spacing.count >= 3 ? spacing[spacing.count / 2].rounded() : nil
    }

    private static func fingerprint(_ url: URL) throws -> String {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw AudioAnalyzer.AnalysisError.missingFile }
        defer { try? handle.close() }
        var hash = SHA256()
        while let part = try handle.read(upToCount: 1 << 20), !part.isEmpty { hash.update(data: part) }
        return "sha256:" + hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The advice is bound to the content that was measured: it is hashed before and after.
    static func analyzeFile(url: URL, policy: AudioAnalyzer.AnalysisPolicy = .default) throws -> DynamicsAnalysis {
        let content = try fingerprint(url)
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch { throw AudioAnalyzer.AnalysisError.decoderError(error.localizedDescription) }
        let format = file.processingFormat, channels = Int(format.channelCount)
        let length = max(1, Int((format.sampleRate * blockSeconds).rounded()))
        if let most = policy.maximumInputDurationSeconds, Double(file.length) / format.sampleRate > most {
            throw AudioAnalyzer.AnalysisError.analysisLimitExceeded("the recording is longer than \(Int(most)) s")
        }
        guard channels > 0, file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(length * 100)) else {
            throw AudioAnalyzer.AnalysisError.zeroLengthFile
        }
        var blocks: [(power: Double, peak: Double)] = []
        var power = 0.0, peak = 0.0, filled = 0
        while file.framePosition < file.length {
            do { try file.read(into: buffer, frameCount: AVAudioFrameCount(min(Int64(buffer.frameCapacity), file.length - file.framePosition))) }
            catch { throw AudioAnalyzer.AnalysisError.decoderError(error.localizedDescription) }
            guard buffer.frameLength > 0, let data = buffer.floatChannelData else { break }
            for frame in 0..<Int(buffer.frameLength) {
                for channel in 0..<channels {
                    let sample = Double(data[channel][frame])
                    power += sample * sample
                    peak = max(peak, abs(sample))
                }
                filled += 1
                if filled == length {
                    blocks.append((power / Double(length * channels), peak))
                    power = 0; peak = 0; filled = 0
                }
            }
        }
        guard file.framePosition == file.length, try fingerprint(url) == content else {
            throw AudioAnalyzer.AnalysisError.decoderError("the recording was not read whole, or changed meanwhile")
        }
        guard !blocks.isEmpty, blocks.allSatisfy({ $0.power.isFinite && $0.peak.isFinite }) else {
            throw AudioAnalyzer.AnalysisError.decoderError("no whole 10 ms of finite audio")
        }
        return DynamicsAnalysis(blocks: blocks, artifactFingerprint: content)
    }
}

/// Advice, never a write: `changes` is the list `apply_parameters_verified` takes after the user agreed.
struct CompressorRecommendation: Encodable, Equatable, Sendable {
    let changes: [AdvisedChange]
    let autoReleaseNote: String?
    let autoGainNote: String?
    /// Why there is no advice; nil when there is.
    let noSafeRecommendation: String?
    /// How far a loud passage is turned down by these settings (static curve, no knee).
    let expectedReductionDb: Double?
    /// 0…1: the smaller of how much audio there was (10 s is full) and how far the level range lies above
    /// the 4 dB under which nothing is recommended (12 dB is full).
    let confidence: Double
    let assumptions: [String]
    let analysis: DynamicsAnalysis

    static let largestReductionDb = 6.0

    init(_ analysis: DynamicsAnalysis, circuitType: String? = nil) {
        self.analysis = analysis
        let circuit = OSCParameterTable.CompressorCircuit(circuitType)
        assumptions = ["The threshold is right only if the file is the signal that enters this Compressor: bounce the track with the plug-ins after it bypassed.",
                       "The settings even out the level. Whether that sounds better is for the ear to decide.",
                       "The circuit type stays as it is."]
        func none(_ reason: String) -> (changes: [AdvisedChange], reason: String?, reduction: Double?, confidence: Double) { ([], reason, nil, 0) }
        let made: (changes: [AdvisedChange], reason: String?, reduction: Double?, confidence: Double)
        if analysis.activeSeconds < 1 { made = none("less than one second of audio that is not a pause") }
        else if analysis.loudLevelDbfs < -50 { made = none("the recording is almost silent (loud passages at \(analysis.loudLevelDbfs) dBFS)") }
        else if analysis.levelRangeDb < 4 { made = none("the level moves only \(analysis.levelRangeDb) dB: there is nothing to even out") }
        else {
            let ratio = analysis.levelRangeDb < 8 ? 2.0 : analysis.levelRangeDb < 14 ? 3.0 : 4.0
            // As low as loud passages allow without being turned down too far, and never under the quiet ones.
            let slope = 1 - 1 / ratio
            let threshold = min(0, max(-50, max(analysis.quietLevelDbfs, analysis.loudLevelDbfs - Self.largestReductionDb / slope)))
            let reduction = ((max(0, analysis.loudLevelDbfs - threshold) * slope) * 10).rounded() / 10
            let percussive = analysis.crestDb >= 12 && analysis.onsetsPerSecond >= 1
            let release = min(250, max(40, (analysis.onsetSpacingMs ?? 200) / 2))
            func change(_ key: String, _ value: Double, _ reason: String) -> AdvisedChange {
                let entry = OSCParameterTable.entry(plugin: OSCParameterTable.compressor, param: key)
                return AdvisedChange(param: key, value: .number(entry?.nearest(value) ?? value), unit: entry?.unit ?? "", reason: reason)
            }
            made = ([
                change("ratio", ratio, "loud passages lie \(analysis.levelRangeDb) dB above quiet ones"),
                change("threshold", threshold, "loud passages at \(analysis.loudLevelDbfs) dBFS are turned down by about \(reduction) dB, quiet ones at \(analysis.quietLevelDbfs) dBFS are left alone"),
                change("attack", percussive ? 30 : 10, percussive ? "peaks stand \(analysis.crestDb) dB above the average: the strokes pass before the level is held"
                    : "few sharp strokes (peaks \(analysis.crestDb) dB above the average): the level is held early"),
                change("release", release, analysis.onsetSpacingMs.map { "half of the \(Int($0)) ms between two strokes, so the level is back before the next one" }
                    ?? "no regular strokes: a middle value"),
                AdvisedChange(param: "auto_release", value: .on(false), unit: "boolean", reason: "it is on in a new Compressor and would replace the release time"),
                AdvisedChange(param: "auto_gain", value: .name("Off"), unit: "string", reason: "use manual make-up gain alone so the amount of gain compensation is predictable"),
                change("makeup", reduction / 2, circuit.autoGainNote == nil
                    ? "gives back half of the \(reduction) dB that loud passages lose"
                    : "start with half of the estimated \(reduction) dB reduction as a manual offset, then check loudness with Auto Gain unchanged"),
            ], nil, reduction, ((min(1, analysis.activeSeconds / 10, (analysis.levelRangeDb - 4) / 8)) * 100).rounded() / 100)
        }
        autoReleaseNote = made.changes.isEmpty ? nil : circuit.autoReleaseNote
        autoGainNote = made.changes.isEmpty ? nil : circuit.autoGainNote
        changes = made.changes.filter {
            ($0.param != "auto_release" || circuit.autoReleaseNote == nil)
                && ($0.param != "auto_gain" || circuit.autoGainNote == nil)
        }
        noSafeRecommendation = made.reason
        expectedReductionDb = made.reduction
        confidence = made.confidence
    }
}
