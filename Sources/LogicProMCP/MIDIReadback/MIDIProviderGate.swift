struct MIDIProviderQualification: Codable, Equatable, Sendable {
    let provenance: MIDIReadbackProvenance
    let qualified: Bool
    let requiredProofs: [String]
}

struct QualifiedProviderRegistry: Sendable {
    // Release support is scoped to exact Desktop version/build pairs. Locale
    // tables and the live read still have to prove the observed event fields.
    private static let eventListReceipts: Set<[String]> = [
        ["13.0", "7801"],
    ]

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
        guard Self.eventListReceipts.contains([version, build]) else { return Self.unqualifiedCandidates }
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
