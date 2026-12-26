func isReferenceCurrent(
    _ ref: FlexPitchNoteReference,
    currentAnalysisGeneration: UInt64
) -> Bool {
    ref.analysisGeneration == currentAnalysisGeneration
}

func staleReferences(
    _ refs: [FlexPitchNoteReference],
    currentAnalysisGeneration: UInt64
) -> [FlexPitchNoteReference] {
    refs.filter { !isReferenceCurrent($0, currentAnalysisGeneration: currentAnalysisGeneration) }
}

extension LogicProjectData {
    /// Names a saved observation only. Content equality cannot establish that
    /// Logic did not rerun analysis and save identical bytes.
    func savedFlexRegion(_ region: RegionEntry) -> TargetReference {
        TargetReference(rawValue: "flex_\(OfflineOrganize.sha256(bytes))_\(region.entryHead)")
    }

    func savedFlexReference(_ region: TargetReference, note: FlexNote) -> String {
        let digest = OfflineOrganize.sha256(Array(bytes[note.at..<(note.at + FlexLayout.block)]))
        return "\(region.rawValue)_\(note.frame)_\(digest)"
    }
}
