import Foundation

struct MIDIProviderQualification: Codable, Equatable, Sendable {
    let provenance: MIDIReadbackProvenance
    let qualified: Bool
    let requiredProofs: [String]
}

struct QualifiedProviderRegistry: Sendable {
    struct Receipt: Decodable {
        struct Run: Decodable {
            let measuredAt: String
            let proofs: Set<String>
        }
        let version, build, measurement: String
        let runs: [String: Run]

        static let required: Set<String> = [
            "second-owner", "authored-match", "manual-velocity-mismatch", "unknown-sequence",
            "wrong-owner", "wrong-sequence", "selected-owner", "relative-ticks", "1000-overlapping-duplicates",
            "ordinary-read", "exact-reference", "ui-restored", "privacy", "build-locale", "empty-selection",
            "cleanup", "candidate-authored-match", "candidate-manual-velocity-mismatch", "candidate-1000"
        ]

        func covers(version: String, build: String) -> Bool {
            guard self.version == version, self.build == build, measurement == "desktop-event-list" else { return false }
            return ["en-US", "ko-KR"].allSatisfy { locale in
                guard let run = runs[locale], Self.required.isSubset(of: run.proofs),
                      let date = ISO8601DateFormatter().date(from: run.measuredAt) else { return false }
                return date <= Date()
            }
        }

        static func installed() -> Receipt? {
            let url = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/LogicProMCP/event-list.json")
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(Self.self, from: data)
        }
    }

    /// Hosts on which probe_302.py --qualify passed in English and Korean. A new build enters here with its run.
    private static let measuredHosts = [("13.0", "7801"), ("13.0.1", "7801.111.1")]

    var receipt: Receipt? = Receipt.installed()

    func publicProvider(version: String = "", build: String = "") -> MIDIReadbackProvenance? {
        qualificationStatuses(version: version, build: build).first { $0.qualified }?.provenance
    }

    func permitsEventList(version: String, build: String, locale _: String) -> Bool {
        publicProvider(version: version, build: build) == .eventListAX
    }

    func candidateProvenances() -> [MIDIReadbackProvenance] {
        qualificationStatuses().map(\.provenance)
    }

    func qualificationStatuses(version: String = "", build: String = "") -> [MIDIProviderQualification] {
        guard LogicProSupport.usesLogic13Behavior(version), !build.isEmpty, build != "unknown",
              Self.measuredHosts.contains(where: { $0 == (version, build) }) || receipt?.covers(version: version, build: build) == true else {
            return Self.unqualifiedCandidates
        }
        return Self.unqualifiedCandidates.map { candidate in
            guard candidate.provenance == .eventListAX else { return candidate }
            return MIDIProviderQualification(provenance: .eventListAX, qualified: true,
                                             requiredProofs: candidate.requiredProofs)
        }
    }

    private static let unqualifiedCandidates = [
        MIDIProviderQualification(
            provenance: .eventListAX,
            qualified: false,
            requiredProofs: [
                "selected region identity",
                "column identity binding",
                "complete filter checkbox evidence",
                "count semantics (all events in region)",
                "contiguous harvest with stable cell content",
                "first and last row plus count/end completeness",
                "position and length raw-tick and SMF display-format invariance",
                "mid-scan project stability",
                "English and Korean locale coverage",
                "Desktop variant coverage",
                "Logic version drift detection",
            ]
        ),
        MIDIProviderQualification(
            provenance: .controlledSMFExport,
            qualified: false,
            requiredProofs: [
                "selected region identity",
                "random private temporary destination",
                "symlink and traversal rejection",
                "export UI mutation restoration",
                "complete SMF parse",
                "Logic version drift detection",
            ]
        ),
        MIDIProviderQualification(
            provenance: .projectPackageParser,
            qualified: false,
            requiredProofs: [
                "project format stability spike",
                "selected region identity",
                "complete note extraction",
                "cross-version drift detection",
            ]
        ),
        MIDIProviderQualification(
            provenance: .playbackCapture,
            qualified: false,
            requiredProofs: [
                "selected region playback identity",
                "capture completeness",
                "documented secondary-provenance limitation",
                "proof that rendered behavior is not claimed as original region data",
            ]
        ),
    ]
}
