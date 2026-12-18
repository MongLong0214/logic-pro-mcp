// Feed mono 16 kHz float32 windows to a paired mel frontend and audio encoder.
import CoreML
import Foundation

enum EmbeddingError: Error { case arguments, window, spectrum, embedding }

func predict(_ model: MLModel, _ input: MLMultiArray, _ key: String, _ result: String) throws -> MLMultiArray {
    let features = try MLDictionaryFeatureProvider(dictionary: [key: MLFeatureValue(multiArray: input)])
    guard let output = try model.prediction(from: features).featureValue(for: result)?.multiArrayValue
    else { throw EmbeddingError.embedding }
    return output
}

func encode(_ samples: Data, frontend: MLModel, encoder: MLModel) throws -> Data {
    let audio = try MLMultiArray(shape: [1, 160000], dataType: .float32)
    guard samples.count == 160000 * MemoryLayout<Float>.size, audio.strides.last?.intValue == 1
    else { throw EmbeddingError.window }
    samples.copyBytes(to: audio.dataPointer.assumingMemoryBound(to: UInt8.self), count: samples.count)
    let mel = try predict(frontend, audio, "waveform", "melspec")
    guard mel.shape.map({ $0.intValue }) == [1, 128, 997], mel.dataType == .float32
    else { throw EmbeddingError.spectrum }
    let spec = try MLMultiArray(shape: [1, 997, 128], dataType: .float16)
    let src = mel.dataPointer.assumingMemoryBound(to: Float.self)
    let dst = spec.dataPointer.assumingMemoryBound(to: Float16.self)
    let a = mel.strides.map { $0.intValue }
    let b = spec.strides.map { $0.intValue }
    for t in 0..<997 {
        for band in 0..<128 {
            dst[t * b[1] + band * b[2]] = Float16(src[band * a[1] + t * a[2]])
        }
    }
    let result = try predict(encoder, spec, "specgram", "embedding")
    guard result.shape.map({ $0.intValue }) == [1, 512] else { throw EmbeddingError.embedding }
    let floats = (0..<512).map { result[$0].floatValue }
    guard floats.allSatisfy({ $0.isFinite }), floats.contains(where: { $0 != 0 })
    else { throw EmbeddingError.embedding }
    return floats.withUnsafeBytes { Data($0) }
}

func run() throws {
    let args = CommandLine.arguments
    guard args.count == 3 else { throw EmbeddingError.arguments }
    let config = MLModelConfiguration()
    config.computeUnits = .cpuOnly
    let frontend = try MLModel(contentsOf: URL(fileURLWithPath: args[1]), configuration: config)
    let encoder = try MLModel(contentsOf: URL(fileURLWithPath: args[2]), configuration: config)
    let input = FileHandle.standardInput
    while true {
        var frame = Data()
        while frame.count < 640000 {
            guard let chunk = try input.read(upToCount: 640000 - frame.count), !chunk.isEmpty else {
                if frame.isEmpty { return }
                throw EmbeddingError.window
            }
            frame.append(chunk)
        }
        try autoreleasepool {
            let vector = try encode(frame, frontend: frontend, encoder: encoder)
            try FileHandle.standardOutput.write(contentsOf: vector)
        }
    }
}

do {
    try run()
} catch {
    FileHandle.standardError.write(Data("Embedding failed: \(error)\n".utf8))
    exit(1)
}
