import CryptoKit
import Foundation

/// Local scoring contract. Freeze without any candidate paths, then reuse
/// the resulting digest for every trial, including both post-reopen passes.
public enum ScoreMeasurement {
    public static let version = "instrumental-v1"

    static let strictVersion = version + "+issue1750"

    public enum Failure: String, Error, Sendable {
        case invalidPCM = "invalid_pcm"
        case incomplete = "incomplete_output"
        case clipped = "clipped_output"
        case invalidMeasurement = "invalid_measurement"
        case unresolved = "reference_unresolved"
        case changed = "reference_changed"
        case floor = "measurement_floor"
        case resource = "resource_exhausted"
    }

    public enum ReferenceClass: String, Codable, Sendable {
        case original = "matched_original"
        case sum = "matched_stem_sum"
        case separation = "matched_separation"
    }

    public struct Input: Sendable {
        public let id: String
        public let file: URL
        public let tonal: Bool

        public init(id: String, file: URL, tonal: Bool) {
            self.id = id
            self.file = file
            self.tonal = tonal
        }
    }

    public struct Reference: Codable, Sendable {
        public struct Track: Codable, Sendable {
            public let id: String
            public let hash: String
            public let pcmHash: String
            public let tonal: Bool
            public let sampleRate, frames: Int
        }
        public let scorerVersion: String
        public let sourceDigest: String
        public let referenceClass: ReferenceClass
        public let boundaries: [Int]
        public let latencyFrames: Int
        public let mix: Track
        public let stems: [Track]

        public func digest() throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return ScoreMeasurement.hex(SHA256.hash(data: try encoder.encode(self)))
        }
    }

    public struct Bar: Codable, Sendable {
        public let number: Int
        public var silent = false
        public var shortDB, longDB, worst100msDB, levelLU: Double?
        public var balanceDB, correlation, pitchCents: Double?
        public var missingPartials = 0
        public var matchedAttacks = 0
        public var missingAttacks = [Int]()
        public var extraAttacks = [Int]()
        public var onsetF1 = 1.0
        public var timingMS = 0.0
        public var failed = [String]()
        public var worstRatio = 0.0

        mutating func reject(_ name: String) {
            if !failed.contains(name) { failed.append(name) }
        }

        mutating func check(_ name: String, _ error: Double?, _ limit: Double) {
            guard let error, error.isFinite else { reject("invalid_measurement"); return }
            worstRatio = max(worstRatio, error / limit)
            if error > limit { reject(name) }
        }
    }

    public struct Comparison: Codable, Sendable {
        public let id, renderHash: String
        public let referenceLUFS, candidateLUFS, integratedLU: Double
        public let referenceDBTP, candidateDBTP, peakDB: Double
        public let ungated: Bool
        public let bars: [Bar]
        public let failed: [String]
        public let worstRatio: Double
        public var pass: Bool { failed.isEmpty && bars.allSatisfy { $0.failed.isEmpty } }
    }

    public struct Report: Codable, Sendable {
        public let referenceHash, scorerVersion: String
        public let referenceClass: ReferenceClass
        public let pass: Bool
        public let failureCode: String?
        public let worstPart: String
        public let worstBar: Int
        public let comparisons: [Comparison]
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Native-rate channel samples, block-planar in 48,000-frame chunks.
    /// The file hash also binds all container metadata.
    private static func decodedHash(_ source: ScorePCM) throws -> String {
        var digest = SHA256()
        for start in stride(from: 0, to: source.count, by: 48_000) {
            try Task.checkCancellation()
            for channel in try source.read(start..<min(start + 48_000, source.count)) {
                channel.withUnsafeBytes { digest.update(bufferPointer: $0) }
            }
        }
        return hex(digest.finalize())
    }

    private static func validate(sourceDigest: String, latency: Int, bars: [Int],
                                 tonalMix: Bool, ids: [String]) throws {
        guard ids.count <= 256, bars.count <= 100_000,
              bars.count * ids.count <= 500_000 else { throw Failure.resource }
        guard !sourceDigest.isEmpty, latency >= 0, ids.count > 1, !tonalMix,
              Set(ids).count == ids.count, ids.allSatisfy({ !$0.isEmpty }),
              bars.count > 1, bars.first == 0, bars.last! <= 7200 * 48_000,
              zip(bars, bars.dropFirst()).allSatisfy({ $0 < $1 }) else { throw Failure.unresolved }
    }

    /// The source digest binds the provider revision and provenance manifest.
    /// Boundaries include frame zero and the exclusive end on the 48 kHz clock.
    public static func freeze(sourceDigest: String, referenceClass: ReferenceClass, boundaries: [Int],
                              latencyFrames: Int, mix: Input, stems: [Input]) throws -> Reference {
        try freeze(sourceDigest: sourceDigest, referenceClass: referenceClass, boundaries: boundaries,
                   latencyFrames: latencyFrames, mix: mix, stems: stems, issue1750: false)
    }

    package static func freeze(sourceDigest: String, referenceClass: ReferenceClass, boundaries: [Int],
                               latencyFrames: Int, mix: Input, stems: [Input], issue1750: Bool) throws -> Reference {
        try validate(sourceDigest: sourceDigest, latency: latencyFrames, bars: boundaries,
                     tonalMix: mix.tonal, ids: [mix.id] + stems.map(\.id))
        let ordered = stems.sorted { $0.id < $1.id }
        var names = [ScoreSnapshot.Binding]()
        func track(_ input: Input) throws -> Reference.Track {
            let file = try ScoreSnapshot(input.file)
            let source = try file.decode(candidate: false)
            let pcm = try source.converted()
            guard pcm.count == boundaries.last else { throw Failure.unresolved }
            let binding = try Reference.Track(id: input.id, hash: file.hash(), pcmHash: decodedHash(source),
                                              tonal: input.tonal, sampleRate: source.rate, frames: source.count)
            let control = try ScoreComparison.compare(pcm, pcm.control(), binding: binding,
                                                      mix: binding.id == mix.id, bars: boundaries, hash: "",
                                                      issue1750: issue1750)
            try file.verify()
            guard control.bars.contains(where: { !$0.silent }) else { throw Failure.unresolved }
            guard control.pass else { throw Failure.floor }
            names.append(file.binding)
            return binding
        }
        let reference = try Reference(
            scorerVersion: issue1750 ? strictVersion : version, sourceDigest: sourceDigest, referenceClass: referenceClass,
            boundaries: boundaries, latencyFrames: latencyFrames, mix: track(mix),
            stems: ordered.map(track))
        for name in names { try name.verifyPath() }
        return reference
    }

    public static func measure(_ reference: Reference, digest: String, sources: [String: URL],
                               renders: [String: URL]) throws -> Report {
        let strict = reference.scorerVersion == strictVersion
        guard strict || reference.scorerVersion == version else { throw Failure.unresolved }
        let tracks = [reference.mix] + reference.stems
        try validate(sourceDigest: reference.sourceDigest, latency: reference.latencyFrames,
                     bars: reference.boundaries, tonalMix: reference.mix.tonal, ids: tracks.map(\.id))
        guard try reference.digest() == digest else { throw Failure.changed }
        let ids = Set(tracks.map(\.id))
        guard ids == Set(sources.keys), ids == Set(renders.keys) else { throw Failure.incomplete }
        var results = [Comparison]()
        var names = [ScoreSnapshot.Binding]()
        for binding in tracks {
            let file = try ScoreSnapshot(sources[binding.id]!)
            let render = try ScoreSnapshot(renders[binding.id]!)
            guard try file.hash() == binding.hash else { throw Failure.changed }
            let fingerprint = try render.hash()
            let source = try file.decode(candidate: false)
            guard source.rate == binding.sampleRate, source.count == binding.frames,
                  try decodedHash(source) == binding.pcmHash else { throw Failure.changed }
            let pcm = try source.converted()
            let native = try render.decode(candidate: true)
            try native.validateAllFrames()
            let y = try native.converted().dropping(reference.latencyFrames)
            guard pcm.count == reference.boundaries.last, y.count >= pcm.count else { throw Failure.incomplete }
            let result = try ScoreComparison.compare(pcm, y, binding: binding, mix: binding.id == reference.mix.id,
                                                     bars: reference.boundaries, hash: fingerprint, issue1750: strict)
            try file.verify()
            try render.verify()
            names += [file.binding, render.binding]
            results.append(result)
        }
        for name in names { try name.verifyPath() }
        let pass = results.allSatisfy(\.pass)
        let invalid = results.contains { $0.bars.contains { $0.failed.contains("invalid_measurement") } }
        let worst = results.flatMap { track in
            track.bars.map { bar in (track, bar) }
        }.max { a, b in
            func priority(_ track: Comparison, _ bar: Bar) -> (Int, Double) {
                let structural = bar.failed.contains { structuralFailures.contains($0) }
                let severity = structural ? 3 : !bar.failed.isEmpty ? 2 : !track.failed.isEmpty ? 1 : 0
                return (severity, severity == 1 ? track.worstRatio : bar.worstRatio)
            }
            return priority(a.0, a.1) < priority(b.0, b.1)
        }!
        return Report(referenceHash: digest, scorerVersion: reference.scorerVersion, referenceClass: reference.referenceClass,
                      pass: pass, failureCode: pass ? nil : (invalid ? "invalid_measurement" : "fidelity_unmet"),
                      worstPart: worst.0.id, worstBar: worst.1.number, comparisons: results)
    }

    private static let structuralFailures: Set<String> = [
        "invalid_measurement", "missing_partial", "silence", "channel_silence", "extra_channel_sound", "tail", "clipped"
    ]
}
