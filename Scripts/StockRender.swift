// Offline stock Sampler renderer. The calling process verifies preset and output hashes.
import AVFoundation
import Foundation

struct Trial: Decodable {
    let frames: Int
    let events: [[Int]]
    let isolatedKeyProbe: Bool?
}
enum RenderError: Error { case invalid, incomplete }
let args = CommandLine.arguments
let rate = 22050.0
let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
let engine = AVAudioEngine()
let unit = AVAudioUnitSampler()

func render(_ t: Trial) throws {
    guard (1...441000).contains(t.frames) else { throw RenderError.invalid }
    unit.sendController(120, withValue: 0, onChannel: 0)
    unit.sendController(123, withValue: 0, onChannel: 0)
    unit.reset()
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
    var position = 0
    var mono = [Float](repeating: 0, count: t.frames)
    for e in t.events + [[t.frames, 0, 0]] {
        guard e.count == 3, (position...t.frames).contains(e[0]),
              let key = UInt8(exactly: e[1]), key < 128,
              let velocity = UInt8(exactly: e[2]), velocity < 128 else { throw RenderError.invalid }
        while position < e[0] {
            // Fast offline pulls can yield silent isolated notes on sampled instruments.
            // Pace only coverage probes, keeping their MIDI frame positions intact.
            if t.isolatedKeyProbe == true { Thread.sleep(forTimeInterval: 0.003) }
            let count = min(512, e[0] - position)
            guard try engine.renderOffline(AVAudioFrameCount(count), to: buffer) == .success,
                  Int(buffer.frameLength) == count, let data = buffer.floatChannelData
            else { throw RenderError.incomplete }
            for i in 0..<count {
                mono[position + i] = (data[0][i] + data[1][i]) * 0.5
            }
            position += count
        }
        if velocity > 0 { unit.startNote(key, withVelocity: velocity, onChannel: 0) }
        else { unit.stopNote(key, onChannel: 0) }
    }
    try mono.withUnsafeBytes { try FileHandle.standardOutput.write(contentsOf: Data($0)) }
}

do {
    guard args.count == 3 else { throw RenderError.invalid }
    let trials = try JSONDecoder().decode([Trial].self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
    engine.attach(unit)
    engine.connect(unit, to: engine.mainMixerNode, format: format)
    try unit.loadInstrument(at: URL(fileURLWithPath: args[1]))
    try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
    try engine.start()
    defer { engine.stop() }
    for t in trials { try render(t) }
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
