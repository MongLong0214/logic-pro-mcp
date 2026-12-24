import AVFoundation
import Foundation
import MCP
import Testing
@testable import LogicProMCP

@Suite("#299 C4, #955 B4: advice from a recording")
struct Issue299CompressorAdviceTests {
    /// Blocks of 10 ms at a level in dBFS; the peak stands `crest` dB above it.
    private func analysis(_ levels: [Double], crest: Double = 3) -> DynamicsAnalysis {
        DynamicsAnalysis(blocks: levels.map { (power: pow(10, $0 / 10), peak: pow(10, ($0 + crest) / 20)) }, artifactFingerprint: "sha256:x")
    }

    private func value(_ advice: CompressorRecommendation, _ key: String) -> Double? {
        if case .number(let value)? = advice.changes.first(where: { $0.param == key })?.value { value } else { nil }
    }

    @Test("a take that swings between two levels gets a threshold between them and at most 6 dB of reduction")
    func swinging() throws {
        let advice = CompressorRecommendation(analysis((0..<1_200).map { (index: Int) -> Double in (index / 60) % 2 == 0 ? -30 : -14 }))
        #expect(advice.noSafeRecommendation == nil)
        let ratio = try #require(value(advice, "ratio"))
        #expect(abs(ratio - 4) < 0.15)
        let threshold = try #require(value(advice, "threshold"))
        #expect(threshold > -30 && threshold < -14)
        #expect(try #require(advice.expectedReductionDb) == CompressorRecommendation.largestReductionDb)
        #expect(advice.confidence == 1)
        #expect(!advice.changes.contains { $0.param == "auto_release" })
        let mentionsUnknown = try #require(advice.autoReleaseNote?.contains("unknown"))
        #expect(mentionsUnknown)
        #expect(!advice.changes.contains { $0.param == "auto_gain" })
        #expect(advice.autoGainNote != nil)
        let mentionsManualOffset = try #require(advice.changes.first { $0.param == "makeup" }?.reason.contains("manual offset"))
        #expect(mentionsManualOffset)
        #expect(advice.changes.allSatisfy { !$0.reason.isEmpty && !$0.unit.isEmpty })
    }

    @Test("Auto Release Off is proposed only for circuits that held it in m-141105")
    func measuredCircuits() throws {
        let take = analysis((0..<600).map { $0 % 100 < 50 ? -30 : -14 })
        let baseline = CompressorRecommendation(take)
        for circuit in ["Platinum Digital", "PltnDigt", "unmeasured"] {
            let advice = CompressorRecommendation(take, circuitType: circuit)
            #expect(advice.changes == baseline.changes)
            let note = try #require(advice.autoReleaseNote)
            #expect(note.contains("On") && note.contains("release time"))
        }
        for circuit in ["Studio VCA", "Studio FET", "Classic VCA", "Vintage VCA", "Vintage FET", "Vintage Opto", "Studio A"] {
            let advice = CompressorRecommendation(take, circuitType: circuit)
            #expect(advice.changes.first { $0.param == "auto_release" }?.value == .on(false))
            let held = circuit != "Vintage FET" && circuit != "Vintage Opto"
            let gain = advice.changes.first { $0.param == "auto_gain" }
            let gainOff = (gain?.value == .name("Off"))
            if held { #expect(gainOff) } else { #expect(!gainOff) }
            let noGainNote = (advice.autoGainNote == nil)
            if held { #expect(noGainNote) } else { #expect(!noGainNote) }
            #expect(value(advice, "makeup") == value(baseline, "makeup"))
            #expect(advice.autoReleaseNote == nil)
        }
    }

    private static let steady: [Double] = Array(repeating: -20, count: 500)
    private static let silent: [Double] = (0..<500).map { (index: Int) -> Double in index % 100 < 50 ? -58 : -52 }
    private static let short: [Double] = (0..<60).map { (index: Int) -> Double in index % 20 < 10 ? -30 : -10 }
    private static let noAdvice: [(levels: [Double], reason: String)] = [
        (steady, "nothing to even out"), (silent, "almost silent"), (short, "less than one second"),
    ]

    @Test("a steady, a silent and a short recording get no advice, with the reason", arguments: noAdvice)
    func refusals(_ levels: [Double], _ reason: String) throws {
        let advice = CompressorRecommendation(analysis(levels))
        #expect(advice.changes.isEmpty)
        let noSafe = try #require(advice.noSafeRecommendation)
        #expect(noSafe.contains(reason), "\(noSafe)")
        #expect(advice.confidence == 0)
    }

    @Test("sharp strokes get a slower attack and a release of half their distance")
    func strokes() {
        // A stroke every 300 ms that falls 2 dB per 10 ms, peaks 14 dB above the level.
        let levels = (0..<600).map { (index: Int) -> Double in -12 - 2 * Double(index % 30) }
        let dynamics = analysis(levels, crest: 14)
        #expect(dynamics.onsetSpacingMs == 300)
        let advice = CompressorRecommendation(dynamics)
        #expect((value(advice, "attack") ?? 0) > 20)
        #expect(abs((value(advice, "release") ?? 0) - 150) < 10)
        let held = (0..<1_200).map { (index: Int) -> Double in (index / 120) % 2 == 0 ? -30 : -14 }
        #expect((value(CompressorRecommendation(analysis(held)), "attack") ?? 99) < 15)
    }

    @Test("the command reads a file, binds the advice to its content and names a missing path")
    func command() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("issue299-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let frames = AVAudioFrameCount(48_000 * 6)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for frame in 0..<Int(frames) {
            let loud = (frame / 24_000) % 2 == 0
            buffer.floatChannelData![0][frame] = Float(sin(Double(frame) * 2 * .pi * 220 / 48_000) * (loud ? 0.4 : 0.05))
        }
        do { try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer) }
        let result = AudioDispatcher.handle(command: "recommend_compressor", params: ["path": .string(url.path)])
        if let flagged = result.isError { #expect(!flagged) }
        let object = try #require(sharedJSONObject(sharedToolText(result)))
        let dynamics = try #require(object["analysis"] as? [String: Any])
        let fingerprint = try #require(dynamics["artifactFingerprint"] as? String)
        #expect(fingerprint.hasPrefix("sha256:"))
        #expect(abs((dynamics["levelRangeDb"] as? Double ?? 0) - 18) < 1)
        #expect((object["changes"] as? [[String: Any]])?.count == 5)
        #expect(object["autoGainNote"] is String)
        #expect(object["autoReleaseNote"] is String)
        let known = AudioDispatcher.handle(command: "recommend_compressor", params: [
            "path": .string(url.path), "circuit_type": .string("Studio VCA")])
        let studio = try #require(sharedJSONObject(sharedToolText(known)))
        #expect((studio["changes"] as? [[String: Any]])?.count == 7)
        #expect(studio["autoReleaseNote"] == nil)
        let missing = AudioDispatcher.handle(command: "recommend_compressor", params: [:])
        let missingFlagged = try #require(missing.isError)
        #expect(missingFlagged)
        #expect(sharedToolText(missing).contains("recommend_compressor requires non-empty string 'path'"))
    }

    @Test("EQ advice: the four strongest cuts, low to high, never deeper than 6 dB, on values Logic shows")
    func equaliser() throws {
        let peaks: [(Double, Double)] = [(3_000, 9), (120, 20), (800, 7), (400, 12), (9_000, 6.5)]
        let bands = peaks.map {
            EQBandRecommendation(centerHz: $0.0, gainDb: -$0.1, q: 4, reason: "resonance_cut", prominenceDb: $0.1, confidence: 1, resolutionLimited: false)
        }
        let advice = ChannelEQAdvice(bands)
        let table = OSCParameterTable.parameters[OSCParameterTable.channelEQ] ?? []
        for change in advice.changes {
            let entry = try #require(table.first { $0.key == change.param })
            let value: Any = switch change.value { case .number(let number): number; case .on(let on): on; case .name(let name): name }
            if case .failure(let refusal) = entry.wanted(value) { Issue.record("\(change.param): \(refusal.detail)") }
        }
        let gains = advice.changes.filter { $0.param.hasSuffix("_gain") }
        #expect(gains.count == 4)
        #expect(gains.allSatisfy { if case .number(let value) = $0.value { value >= -6 && value < 0 } else { false } })
        let note = try #require(advice.note)
        #expect(note.contains("1 weaker"))
        #expect(ChannelEQAdvice([]).changes.isEmpty)
    }

    @Test("every Compressor setting advised is one Logic can show")
    func onLogicsSteps() throws {
        let advice = CompressorRecommendation(analysis((0..<1_200).map { (index: Int) -> Double in (index / 60) % 2 == 0 ? -31.3 : -13.7 }))
        for change in advice.changes {
            let entry = try #require(OSCParameterTable.entry(plugin: OSCParameterTable.compressor, param: change.param))
            let value: Any = switch change.value { case .number(let number): number; case .on(let on): on; case .name(let name): name }
            if case .failure(let refusal) = entry.wanted(value) { Issue.record("\(change.param): \(refusal.detail)") }
        }
    }
}
