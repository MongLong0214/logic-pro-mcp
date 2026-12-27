import CryptoKit
import Foundation

/// Independent-source class of an expected sequence (provenance taxonomy). The cases
/// are distinct and non-interchangeable, and are distinct from the OBSERVED conversion
/// (`MIDIReadbackProvenance.eventListAX`); an expected/manifest is never the observed.
enum IndependentExpectedRoot: String, Sendable, Equatable {
    case authoredIntent    // write-oracle: pre-authored write intent (import / record_sequence)
    case controlledExport  // dual-observation: a distinct Logic→notes surface
}

enum RegionMatchVerdict: Equatable, Sendable {
    case match
    case mismatch(added: [MIDINoteEvent], removed: [MIDINoteEvent])
    case incompleteCannotVerify(reason: String)
}

/// Only a pre-write commitment re-bound to its physical result grants positive verification.
enum IndependentExpectedProof: Sendable {
    case unproven
    case transform(CommittedNoteEdit)
    case recorded(SelectedMIDIRegion.BoundIntent)
    #if FAULT_TEST_SEAM
    case testFixture(CallerTrustedFixture)
    #endif

    var independentPayload: (
        root: IndependentExpectedRoot, rootID: String, region: MIDIRegionReference,
        notes: [MIDINoteEvent], ppq: Int, contentBinding: String
    )? {
        if case let .transform(commit) = self {
            let edit = commit.edit
            return (.authoredIntent, commit.id, edit.plan.regionRef, edit.expected,
                    edit.plan.beforeSnapshot.ppq, commit.digest)
        }
        if case let .recorded(bound) = self {
            let intent = bound.intent
            guard Data(SHA256.hash(data: intent.artifact)) == intent.artifactDigest else { return nil }
            return (.authoredIntent, intent.id, bound.reference, intent.notes, 480, intent.digest)
        }
        #if FAULT_TEST_SEAM
        if case let .testFixture(s) = self {
            return (s.root, s.rootID, s.region, s.expectedNotes, s.expectedPPQ, s.contentBinding)
        }
        #endif
        return nil
    }
}

#if FAULT_TEST_SEAM
/// Opaque payload: the initializer is fileprivate to THIS file, so no other file
/// (including a `@testable` importer, which does not open `fileprivate`) can construct
/// one. The seam makers in `IndependentExpectedSeam` below are the only source; R2
/// replaces that seam with a live ingestion boundary that decodes the notes from the
/// independent source itself.
struct CallerTrustedFixture: Sendable, Equatable {
    let root: IndependentExpectedRoot
    let rootID: String
    fileprivate let region: MIDIRegionReference
    fileprivate let expectedNotes: [MIDINoteEvent]
    fileprivate let expectedPPQ: Int
    fileprivate let contentBinding: String

    fileprivate init(
        root: IndependentExpectedRoot, rootID: String,
        region: MIDIRegionReference, notes: [MIDINoteEvent], ppq: Int
    ) {
        self.root = root
        self.rootID = rootID
        self.region = region
        self.expectedNotes = notes
        self.expectedPPQ = ppq
        self.contentBinding = midiRegionNoteDigest(notes, ppq: ppq)
    }

    /// Seam-only corruption init: sets `contentBinding` to an arbitrary override
    /// (bypassing the co-computed digest) so a test can forge a content-binding
    /// mismatch. Used ONLY by `makeCorruptedTestFixture`.
    fileprivate init(
        root: IndependentExpectedRoot, rootID: String,
        region: MIDIRegionReference, notes: [MIDINoteEvent], ppq: Int, overrideDigest: String
    ) {
        self.root = root
        self.rootID = rootID
        self.region = region
        self.expectedNotes = notes
        self.expectedPPQ = ppq
        self.contentBinding = overrideDigest
    }
}

/// The seam makers of a testFixture `IndependentExpectedProof` in R1 (debug seam).
/// Stand in for R2's live ingestion boundary; a release build has no maker.
enum IndependentExpectedSeam {
    static func makeTestFixture(
        root: IndependentExpectedRoot, rootID: String,
        region: MIDIRegionReference, notes: [MIDINoteEvent], ppq: Int
    ) -> IndependentExpectedProof {
        .testFixture(CallerTrustedFixture(root: root, rootID: rootID, region: region, notes: notes, ppq: ppq))
    }

    /// Seam-only corrupt maker: forges a fixture whose content binding does NOT match
    /// its own notes/PPQ (via the override init) so a test can exercise the
    /// content-binding integrity guard.
    static func makeCorruptedTestFixture(
        root: IndependentExpectedRoot, rootID: String,
        region: MIDIRegionReference, notes: [MIDINoteEvent], ppq: Int, digest: String
    ) -> IndependentExpectedProof {
        .testFixture(CallerTrustedFixture(root: root, rootID: rootID, region: region, notes: notes, ppq: ppq, overrideDigest: digest))
    }
}
#endif

extension MIDIRegionNoteSnapshot {
    /// A distinct identifier alone cannot prove independence. Only the
    /// Event List conversion is an observed source for this comparison.
    func comparisonSourceRefusal(expectedRootID: String) -> String? {
        guard provenance == .eventListAX, conversionPipelineID == Self.eventListConversionID else {
            return "observed source is not the Event List conversion"
        }
        guard !expectedRootID.isEmpty,
              expectedRootID == expectedRootID.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return "invalid expected root identifier"
        }
        guard expectedRootID != conversionPipelineID else {
            return "expected root shares the observed conversion pipeline"
        }
        return nil
    }
}

/// Verify an OBSERVED complete snapshot against an INDEPENDENT expected proof.
func verifyRegion(observed: MIDIRegionNoteSnapshot, expected: IndependentExpectedProof) -> RegionMatchVerdict {
    guard observed.complete else {
        return .incompleteCannotVerify(reason: "observed readback is not complete")
    }
    guard let independent = expected.independentPayload else {
        return .incompleteCannotVerify(reason: "expected must carry a sealed independent provenance proof")
    }
    if let reason = observed.comparisonSourceRefusal(expectedRootID: independent.rootID) {
        return .incompleteCannotVerify(reason: reason)
    }
    if case let .recorded(bound) = expected, bound.intent.before.project.epoch != observed.projectEpoch {
        return .incompleteCannotVerify(reason: "recording belongs to another project epoch")
    }
    // Region-identity binding.
    guard independent.region == observed.regionReference else {
        return .incompleteCannotVerify(reason: "expected proof is not bound to the observed region")
    }
    // Content-binding integrity (a proof cannot be relabeled onto foreign notes).
    guard independent.contentBinding == midiRegionNoteDigest(independent.notes, ppq: independent.ppq) else {
        return .incompleteCannotVerify(reason: "expected proof content binding is invalid")
    }
    guard observed.ppq > 0, independent.ppq > 0 else {
        return .incompleteCannotVerify(reason: "PPQ must be positive")
    }
    guard observed.notes.allSatisfy(hasValidMIDIFields),
          independent.notes.allSatisfy(hasValidMIDIFields) else {
        return .incompleteCannotVerify(reason: "invalid MIDI fields")
    }
    guard observed.notes.allSatisfy(hasValidComparisonTiming),
          independent.notes.allSatisfy(hasValidComparisonTiming) else {
        return .incompleteCannotVerify(reason: "invalid note timing")
    }
    let actual = comparisonNotes(observed.notes, ppq: observed.ppq)
    guard let normalized = normalizePPQ(independent.notes, from: independent.ppq, to: observed.ppq) else {
        return .incompleteCannotVerify(reason: "PPQ normalization overflow or fractional tick")
    }
    let wanted = comparisonNotes(normalized, ppq: observed.ppq)
    guard actual != wanted else {
        if case .recorded = expected { return .match }
        return .incompleteCannotVerify(reason: "R1 grants no positive match; independent positive verification is R2 live-ingestion")
    }

    let delta = comparisonDelta(expected: wanted, actual: actual)
    return .mismatch(added: delta.added, removed: delta.removed)
}
