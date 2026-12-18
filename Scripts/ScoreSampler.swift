// Offline-only standard Apple Sampler. Input rows are absolute frame, key and velocity.
import AVFoundation
import Foundation

let args = CommandLine.arguments
let rate = 44100.0
let engine = AVAudioEngine()
let sampler = AVAudioUnitSampler()
let room = AVAudioUnitReverb()
let eq = AVAudioUnitEQ(numberOfBands: 1)
let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
let program = UInt8(args[1])!
let kit = args[2] == "drums"
let url = URL(fileURLWithPath: args[3])
let destination = URL(fileURLWithPath: args[4])
precondition(!FileManager.default.fileExists(atPath: destination.path))
for node in [sampler, eq, room] as [AVAudioNode] { engine.attach(node) }
engine.connect(sampler, to: eq, format: format)
engine.connect(eq, to: room, format: format)
engine.connect(room, to: engine.mainMixerNode, format: format)
room.loadFactoryPreset(.mediumHall)
room.wetDryMix = Float(args[5])!
eq.bands[0].filterType = .highShelf
eq.bands[0].frequency = 3200
eq.bands[0].gain = 2
eq.bands[0].bypass = false
try sampler.loadSoundBankInstrument(at: url, program: program, bankMSB: kit ? 120 : 121, bankLSB: 0)
try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
try engine.start()
let output = try AVAudioFile(forWriting: destination, settings: format.settings)
let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024)!
while let line = readLine() {
    let event = line.split(separator: " ").map { Int($0)! }
    let frame = Int64(event[0])
    precondition(frame >= engine.manualRenderingSampleTime)
    while engine.manualRenderingSampleTime < frame {
        let count = AVAudioFrameCount(min(1024, frame - engine.manualRenderingSampleTime))
        let status = try engine.renderOffline(count, to: buffer)
        guard status == .success && buffer.frameLength == count else { fatalError("Incomplete offline render") }
        try output.write(from: buffer)
    }
    if event[1] < 0 { break }
    let key = UInt8(event[1])
    if event[2] > 0 {
        sampler.startNote(key, withVelocity: UInt8(event[2]), onChannel: 0)
    } else {
        sampler.stopNote(key, onChannel: 0)
    }
}
engine.stop()
output.close()
