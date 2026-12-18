// Fixed offline graph for identification stress tests and bounded stock effect trials.
import AVFoundation
import Foundation

enum Problem: Error { case arguments, render }
let args = CommandLine.arguments
let format = AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 2)!

func apply(_ path: String, _ gain: Float, _ mix: Float, _ threshold: Float) throws {
    let source = try Data(contentsOf: URL(fileURLWithPath: path))
    guard source.count % 4 == 0, source.count > 0, source.count < 441000*4 else { throw Problem.arguments }
    let count = source.count/4
    let engine = AVAudioEngine()
    let player = AVAudioPlayerNode()
    let shelf = AVAudioUnitEQ(numberOfBands: 1)
    let room = AVAudioUnitReverb()
    let comp = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_DynamicsProcessor,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
    let chain: [AVAudioNode] = [player, shelf, comp, room]
    for node in chain { engine.attach(node) }
    for (a, b) in zip(chain, Array(chain.dropFirst())+[engine.mainMixerNode]) {
        engine.connect(a, to: b, format: format)
    }
    shelf.bands[0].filterType = .highShelf
    shelf.bands[0].frequency = 3200
    shelf.bands[0].gain = gain
    shelf.bands[0].bypass = gain == 0
    room.loadFactoryPreset(.mediumHall)
    room.wetDryMix = mix
    room.bypass = mix == 0
    comp.bypass = threshold == 0
    guard AudioUnitSetParameter(comp.audioUnit, kDynamicsProcessorParam_Threshold,
                                kAudioUnitScope_Global, 0, threshold, 0) == noErr else { throw Problem.arguments }
    let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
    input.frameLength = input.frameCapacity
    for ch in 0..<2 {
        source.copyBytes(to: UnsafeMutableRawBufferPointer(start: input.floatChannelData![ch], count: source.count))
    }
    try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
    player.scheduleBuffer(input)
    try engine.start()
    player.play()
    defer { player.stop(); engine.stop() }
    let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512)!
    var result = [Float](repeating: 0, count: count)
    for start in stride(from: 0, to: count, by: 512) {
        let length = min(512, count-start)
        guard try engine.renderOffline(AVAudioFrameCount(length), to: buf) == .success,
              Int(buf.frameLength) == length, let data = buf.floatChannelData else { throw Problem.render }
        for i in 0..<length { result[start+i] = 0.5*(data[0][i]+data[1][i]) }
    }
    try result.withUnsafeBytes { try FileHandle.standardOutput.write(contentsOf: Data($0)) }
}

do {
    guard args.count == 5, let gain = Float(args[2]), let mix = Float(args[3]), let threshold = Float(args[4])
    else { throw Problem.arguments }
    try apply(args[1], gain, mix, threshold)
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
