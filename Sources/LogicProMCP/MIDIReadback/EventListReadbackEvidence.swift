import Foundation

// Evidence schema for the Event-List MIDI note readback candidate, behind the
// default-off `FeatureFlags.adr010MidiReadback` flag. This file defines the INPUT
// the pure assessment function (`assessReadback`) consumes. Nothing here observes
// Logic; a later live path populates this evidence from Accessibility.
//
// Invariant: the assessment re-computes every completeness gate from raw
// observations or sealed proofs — no caller-asserted conclusion is trusted. The
// proofs that require live observation ship with NO production-constructible
// "proven" case: their proven variant exists only under the debug-only
// `FAULT_TEST_SEAM` compilation condition, so a release build cannot
// satisfy the completeness predicate at all (no complete snapshot is produced in
// a release build).

// MARK: - Raw observed rows

/// Opaque identifier for an Event-List column, as reported by Accessibility.
struct AXColumnID: Hashable, Sendable {
    let id: String
}

/// One raw cell of an Event-List row. A cell is either a single data-entry
/// slider (pitch as a raw MIDI integer, channel, velocity via its value
/// description) or a group of sliders (position / length as bar:beat:div:tick).
/// Only the raw observable is carried; interpretation happens in the chokepoint.
struct RawCell: Hashable, Sendable {
    let sliderValue: Double?
    let valueDescription: String?
    let groupSliderValues: [Double]?
    let displayedGroup: [Int64]?

    // Preserve the integer fields for both observation formats. Only bridge
    // to the assessment's floating-point inputs when every field is exact.
    init(valueDescription: String?, displayedGroup: [Int64]?) {
        self.valueDescription = valueDescription
        self.displayedGroup = displayedGroup
        sliderValue = nil
        groupSliderValues = displayedGroup.flatMap { group in
            let values = group.compactMap { Double(exactly: $0) }
            return values.count == group.count ? values : nil
        }
    }

    var reportedGroupValues: [NSNumber]? {
        if let displayedGroup { return displayedGroup.map { NSNumber(value: $0) } }
        return groupSliderValues?.map { NSNumber(value: $0) }
    }

    init(sliderValue: Double? = nil, valueDescription: String? = nil, groupSliderValues: [Double]? = nil) {
        self.sliderValue = sliderValue
        self.valueDescription = valueDescription
        self.groupSliderValues = groupSliderValues
        displayedGroup = nil
    }
}

/// A raw Event-List row keyed by column. Structural equality is the canonical
/// digest the chokepoint uses for the two-pass stability check.
typealias RawEventRow = [AXColumnID: RawCell]

/// Stable ordinal key of a materialized row. Contiguity is defined by the
/// integer successor relation, so a coverage gap under lazy virtualization is
/// detectable (non-vacuous).
struct RowKey: Hashable, Comparable, Sendable {
    let index: Int
    static func < (lhs: RowKey, rhs: RowKey) -> Bool { lhs.index < rhs.index }
}

// MARK: - Column identity binding

/// Note-field column roles. There is no event-type role: note-only membership
/// of the harvested rows is guaranteed by the filter proof (all note events
/// visible, no scoping filter), not by a per-row type re-check.
enum ColumnRole: Hashable, Sendable {
    case position, channel, pitch, velocity, length
}

/// Column binding by stable identity. Arity-only matching is intentionally not
/// representable here. The proven variant carries the live AX column ids and is
/// debug-seam-only, so a release build cannot bind columns.
enum HeaderIdentityProof: Sendable {
    case unproven
    #if FAULT_TEST_SEAM
    case proven([ColumnRole: AXColumnID])
    #endif

    var roles: [ColumnRole: AXColumnID]? {
        #if FAULT_TEST_SEAM
        if case let .proven(map) = self { return map }
        #endif
        return nil
    }
}

enum ColumnBinding: Sendable {
    case headerIdentity(HeaderIdentityProof)
    case unresolved
}

/// Three mutually-distinct values drawn from EXISTING notes, used by the
/// chokepoint to re-derive column uniqueness against the harvested rows. Values
/// are raw; the chokepoint checks each resolves to exactly one column.
struct CalibrationTriple: Sendable {
    let pitch: Double
    let velocity: Double
    // The first displayed position field can exceed binary64 integer precision.
    let startTickValue: Int64
}

// MARK: - Region identity

/// The registry's resolution of a `MIDIRegionReference` into the field set the
/// observed identity also exposes. Minted ONLY inside `RegionIdentityRegistry`
/// (see that file); its initializer is fileprivate there so a caller cannot
/// forge a proof binding an arbitrary identity to an arbitrary region.
struct ResolvedRegionIdentity: Equatable, Sendable {
    let name: String
    let ordinal: Int
    // A region identity alone supplies no tick-accurate origin.
    let startTick: Int64?
}

/// What Logic ACTUALLY reported for the selected region. Proven variant is
/// debug-seam-only → region-match is unsatisfiable in a release build.
enum ObservedRegionIdentityProof: Sendable {
    case unproven
    #if FAULT_TEST_SEAM
    case proven(ResolvedRegionIdentity)
    #endif

    var identity: ResolvedRegionIdentity? {
        #if FAULT_TEST_SEAM
        if case let .proven(value) = self { return value }
        #endif
        return nil
    }
}

// MARK: - Filter, count, harvest, timing

/// The known, complete set of Event-List filter controls the assessment must
/// see accounted for. Completeness is checked against this set: a missing,
/// duplicated, or unrecognized control makes the filter evidence incomplete
/// (fail-closed) rather than silently assuming an unseen control is "off".
///
/// #495 — this list is the set Logic actually exposes, measured live 2026-08-10 by
/// enumerating every `AXCheckBox` in the Event pane. The earlier list named
/// `channel`, `scope` and `takeFolder`, none of which exist as filter controls: the
/// pane has eight event-type checkboxes and nothing else. A collector reporting the
/// real surface was therefore rejected as incomplete, and the only way to satisfy the
/// old list was to fabricate ids — the exact failure this check exists to prevent.
///
/// Scope is NOT represented here, deliberately. It is not a checkbox, and the
/// assessment already binds scope through region identity (`resolvedIdentity` /
/// `observedRegion`), which is a stronger check than a toggle would be. Encoding it
/// twice would let a weak signal stand in for the strong one.
///
/// Three further checkboxes share the pane and are NOT filters — `Catch Playhead`,
/// `MIDI In`, `MIDI Out` — so a collector must enumerate by audited title, not by role.
enum FilterControlID: String, CaseIterable, Sendable {
    /// `Notes` — the only one whose state can hide a note event.
    case noteEvents
    case programChange
    case pitchBend
    case controller
    case aftertouch
    case polyAftertouch
    case systemExclusive
    case additionalInfo
}

/// Raw Event-List filter checkbox states. The chokepoint DERIVES whether all
/// note events are visible with no hiding/scoping filter — it does not accept a
/// pre-computed boolean, and it requires the COMPLETE control set (every
/// `FilterControlID` present exactly once, no unknown ids) so a partial
/// observation that omitted an active filter cannot pass.
struct FilterEvidence: Sendable {
    struct Checkbox: Sendable {
        let id: String
        let checked: Bool
    }
    let checkboxes: [Checkbox]
}

/// What the Event-List "N Events" count actually counts. Proven variant
/// is debug-seam-only, so the count can never be treated
/// as an all-events-in-region oracle in a release build.
enum CountSemanticsProof: Sendable {
    case unproven
    #if FAULT_TEST_SEAM
    case provenAllEventsInRegion
    #endif

    var isAllEventsInRegion: Bool {
        #if FAULT_TEST_SEAM
        if case .provenAllEventsInRegion = self { return true }
        #endif
        return false
    }
}

struct ItemCountEvidence: Sendable {
    let rawCountText: String
    let semanticsProof: CountSemanticsProof
}

/// Proof that the whole Event-List table was scrolled/materialized. Live-only →
/// debug-seam-only proven variant.
enum HarvestExhaustionProof: Sendable {
    case unproven
    #if FAULT_TEST_SEAM
    case proven
    #endif

    var isProven: Bool {
        #if FAULT_TEST_SEAM
        if case .proven = self { return true }
        #endif
        return false
    }
}

/// Two independent read passes of the keyed raw rows. The chokepoint computes
/// and compares the canonical digest (structural equality) itself — no
/// caller-supplied stability flag.
struct RowHarvest: Sendable {
    let orderedRowKeys: [RowKey]
    let passA: [RowKey: RawEventRow]
    let passB: [RowKey: RawEventRow]
    let exhaustion: HarvestExhaustionProof
}

/// BBT→tick conversion inputs. Region-relative frame; PPQ is
/// tempo-independent. The proven variant is added only after the conversion is
/// validated against independent ground truth → debug-seam-only for now.
enum TimingEvidence: Sendable {
    case unproven
    #if FAULT_TEST_SEAM
    case proven
    case fixedMeter(ppq: Int, beats: Int64, denominator: Int64, divisions: Int64)
    #endif

    func conversion(for ppq: Int) -> EventTimeConversion? {
        #if FAULT_TEST_SEAM
        switch self {
        case .unproven: return nil
        case .proven: return .tickContributions
        case let .fixedMeter(sourcePPQ, beats, denominator, divisions):
            guard sourcePPQ == ppq, ppq > 0, beats > 0, divisions > 0,
                  denominator > 0, denominator.nonzeroBitCount == 1 else { return nil }
            let (whole, overflow) = Int64(ppq).multipliedReportingOverflow(by: 4)
            guard !overflow, whole.isMultiple(of: denominator) else { return nil }
            let beat = whole / denominator
            guard beat.isMultiple(of: divisions) else { return nil }
            return .fixedMeter(beats: beats, divisions: divisions, ticks: beat / divisions)
        }
        #else
        return nil
        #endif
    }
}

/// Fixed meter throughout the observation, bar one at project tick zero.
/// Only synthetic evidence can select a conversion until live calibration exists.
enum EventTimeConversion {
    case tickContributions
    case fixedMeter(beats: Int64, divisions: Int64, ticks: Int64)
}

// MARK: - Evidence package

/// Which Logic BUILD a reading came from.
///
/// The same argument the `variant` field carries, applied to the axis that moves far more often.
/// This provider's required proofs list "Logic version drift detection", and the assessment had no
/// case for it at all — measured 2026-09-13, every other listed proof existed as a `PartialReason`
/// and this one did not. A reading whose AX shape was established on one build is not established
/// on the next.
///
/// Version AND build, because the marketing version does not move on every update — this
/// repository already says so where it explains the observation records' host block: "Logic ships
/// updates that keep the marketing version and move the build, so version alone cannot detect
/// drift".
///
/// `.unreadable` is carried rather than guessed, for the same reason `variant` carries `.unknown`:
/// a reading taken when the bundle could not be interrogated is still a reading, and saying so is
/// what stops it being filed under a build it may not have come from.
enum LogicBuildIdentity: Equatable, Sendable {
    case observed(version: String, build: String)
    case unreadable

    var isObserved: Bool {
        if case .observed = self { return true }
        return false
    }
}

struct EventListReadbackEvidence: Sendable {
    /// Which Logic product this reading came from.
    ///
    /// `MIDIProviderGate` requires "Desktop variant coverage" of this provider, and qualification is
    /// judged per axis — variant crossed with locale, profile, cache state and fixture. Evidence that
    /// does not say which product produced it cannot be placed on that grid, so a desktop reading
    /// could be counted as covering Creator Studio, whose Event List this project has never observed.
    /// `.unknown` is carried rather than guessed: a reading from an unrecognised bundle identifier is
    /// still a reading, and saying so is what stops it from being filed under a product it did not
    /// come from.
    let variant: LogicProVariant
    /// The build this reading came from. See `LogicBuildIdentity`.
    let logicBuild: LogicBuildIdentity
    let requestedRegion: MIDIRegionReference
    let resolvedIdentity: RegistryResolvedIdentityProof
    let observedRegion: ObservedRegionIdentityProof
    let projectEpochBefore: UInt64
    let projectEpochAfter: UInt64
    let ppq: Int
    let columnBinding: ColumnBinding
    let filter: FilterEvidence
    let itemCount: ItemCountEvidence
    let harvest: RowHarvest
    let timing: TimingEvidence
    let calibration: CalibrationTriple?
}
