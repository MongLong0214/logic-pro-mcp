import AVFoundation
import Foundation
import Testing
@testable import LogicProMCP

/// #1695: the bounce result's PCM properties come from the file header. These files are made by
/// `afconvert`, a different writer than the reader under test, so a reader that echoed its own
/// assumptions could not pass.
@Suite("PCMFileHeader")
struct PCMFileHeaderTests {
    private static func workDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pcm-header-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 0.5 s stereo 44.1 kHz 16-bit sine, written by AVAudioFile.
    private static func source(in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("src.wav")
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: false))
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames: AVAudioFrameCount = 22_050
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for ch in 0..<2 {
            let data = try #require(buffer.floatChannelData?[ch])
            for i in 0..<Int(frames) { data[i] = Float(sin(Double(i) * 2 * .pi * 440 / 44_100) * 0.5) }
        }
        try file.write(from: buffer)
        return url
    }

    private static func afconvert(_ src: URL, _ dst: URL, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        p.arguments = args + [src.path, dst.path]
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0)
    }

    struct Case: Sendable, CustomStringConvertible {
        let name: String; let args: [String]; let type: String; let depth: String; let rate: Double
        var description: String { name }
    }

    static let cases: [Case] = [
        Case(name: "a.wav", args: ["-f", "WAVE", "-d", "LEI24@48000"], type: "wav", depth: "24", rate: 48_000),
        Case(name: "b.aif", args: ["-f", "AIFF", "-d", "BEI16@44100"], type: "aiff", depth: "16", rate: 44_100),
        Case(name: "c.caf", args: ["-f", "caff", "-d", "LEF32@96000"], type: "caf", depth: "32f", rate: 96_000),
        Case(name: "d.wav", args: ["-f", "WAVE", "-d", "LEF32@88200"], type: "wav", depth: "32f", rate: 88_200),
        Case(name: "e.aif", args: ["-f", "AIFC", "-d", "BEI24@96000"], type: "aiff", depth: "24", rate: 96_000),
    ]

    @Test(arguments: cases)
    func readsPCMPropertiesFromTheHeader(_ c: Case) throws {
        let dir = try Self.workDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dst = dir.appendingPathComponent(c.name)
        try Self.afconvert(try Self.source(in: dir), dst, c.args)
        let header = try PCMFileHeader.read(path: dst.path).get()
        #expect(header.fileType == c.type)
        #expect(header.bitDepth == c.depth)
        #expect(header.sampleRate == c.rate)
        #expect(header.channelCount == 2)
        #expect(abs(header.durationSeconds - 0.5) < 0.01)
    }

    @Test func truncatedFileIsRefused() throws {
        let dir = try Self.workDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dst = dir.appendingPathComponent("t.aif")
        try Self.afconvert(try Self.source(in: dir), dst, ["-f", "AIFF", "-d", "BEI16@44100"])
        let handle = try FileHandle(forWritingTo: dst)
        let size = try handle.seekToEnd()
        try handle.truncate(atOffset: size - 1000)
        try handle.close()
        guard case .failure(let error) = PCMFileHeader.read(path: dst.path) else {
            Issue.record("a truncated file read as complete"); return
        }
        if case .truncated = error {} else if case .unreadable = error {} else { Issue.record("unexpected \(error)") }
    }

    @Test func compressedAudioIsNotPCM() throws {
        let dir = try Self.workDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let dst = dir.appendingPathComponent("x.caf")
        try Self.afconvert(try Self.source(in: dir), dst, ["-f", "caff", "-d", "aac"])
        guard case .failure(.notLinearPCM) = PCMFileHeader.read(path: dst.path) else {
            Issue.record("AAC reported as PCM"); return
        }
    }

    @Test func missingFileIsUnreadable() {
        guard case .failure(.unreadable) = PCMFileHeader.read(path: "/nonexistent/\(UUID().uuidString).wav") else {
            Issue.record("missing file read"); return
        }
    }
}
