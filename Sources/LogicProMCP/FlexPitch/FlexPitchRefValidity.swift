import Foundation
import os

// An ordinal in a closed-project request names the note in the last saved
// observation of that path. Eviction requires another read, never a fallback.
enum FlexPitchSavedReads {
    private static let readings = OSAllocatedUnfairLock(initialState: [String: String]())

    static func remember(_ url: URL, data: LogicProjectData) {
        let digest = OfflineOrganize.sha256(data.bytes)
        readings.withLock { entries in
            if entries.count >= 128, entries[url.path] == nil, let first = entries.keys.first {
                entries[first] = nil
            }
            entries[url.path] = digest
        }
    }

    static func matches(_ url: URL, digest: String) -> Bool {
        readings.withLock { $0[url.path] == digest }
    }
}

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
