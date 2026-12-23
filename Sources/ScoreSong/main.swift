import Foundation
import LogicProMCP

/// Offline only. Freeze one instrumental reference for both reopened renders.
private struct Job: Decodable {
    struct Track: Decodable {
        let id, path: String
        let tonal: Bool
        var input: ScoreMeasurement.Input {
            .init(id: id, file: URL(fileURLWithPath: path), tonal: tonal)
        }
    }

    let sourceDigest: String
    let boundaries: [Int]
    let mix: Track
    let stems: [Track]
    let runs: [[String: String]]

    func measure() throws -> [ScoreMeasurement.Report] {
        guard runs.count == 2 else { throw ScoreMeasurement.Failure.incomplete }
        let reference = try ScoreMeasurement.freeze(
            sourceDigest: sourceDigest, referenceClass: .sum, boundaries: boundaries,
            latencyFrames: 0, mix: mix.input, stems: stems.map(\.input), issue1750: true)
        let digest = try reference.digest()
        let sources = Dictionary(uniqueKeysWithValues: ([mix] + stems).map { ($0.id, $0.input.file) })
        return try runs.map { run in
            try ScoreMeasurement.measure(reference, digest: digest, sources: sources,
                                         renders: run.mapValues { URL(fileURLWithPath: $0) })
        }
    }
}

do {
    let job = try JSONDecoder().decode(Job.self, from: FileHandle.standardInput.readDataToEndOfFile())
    FileHandle.standardOutput.write(try JSONEncoder().encode(job.measure()))
} catch let failure as ScoreMeasurement.Failure {
    FileHandle.standardOutput.write(try JSONEncoder().encode(["error": failure.rawValue]))
}
