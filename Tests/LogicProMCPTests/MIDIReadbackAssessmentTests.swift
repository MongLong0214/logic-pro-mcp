import Foundation
import Testing
@testable import LogicProMCP

// Assessment tests. The whole suite depends on the debug-only
// `FAULT_TEST_SEAM` proven proofs + registry mint, because a release
// build has NO way to construct a proven proof (that is precisely the absolute
// guarantee: production cannot reach `complete:true`). Under the seam we can mint
// proven proofs to exercise the happy path and, by removing exactly one gate at
// a time, assert each fail-closed branch (RED-on-removal).
#if FAULT_TEST_SEAM
@Suite struct MIDIReadbackAssessmentTests {
    // MARK: fixture

    static let region = MIDIRegionReference(
        targetRef: TargetReference(rawValue: "trk_assess"),
        regionIndex: 0
    )
    static let identity = ResolvedRegionIdentity(name: "R1", ordinal: 0, startTick: 0)
    static let posCol = AXColumnID(id: "c3")
    static let chCol = AXColumnID(id: "c5")
    static let pitchCol = AXColumnID(id: "c6")
    static let velCol = AXColumnID(id: "c7")
    static let lenCol = AXColumnID(id: "c8")

    static func noteRow(
        pitch: Double = 60,
        velocity: String = "100",
        channel: Double = 1,
        position: [Double] = [1, 1, 1, 1],
        length: [Double] = [0, 1, 0, 0]
    ) -> RawEventRow {
        [
            posCol: RawCell(groupSliderValues: position),
            chCol: RawCell(sliderValue: channel),
            pitchCol: RawCell(sliderValue: pitch, valueDescription: "C3"),
            velCol: RawCell(valueDescription: velocity),
            lenCol: RawCell(groupSliderValues: length),
        ]
    }

    static func roles() -> [ColumnRole: AXColumnID] {
        [.position: posCol, .channel: chCol, .pitch: pitchCol, .velocity: velCol, .length: lenCol]
    }

    /// The complete, well-formed filter control set — the eight event-type checkboxes
    /// the Event pane actually exposes (#495, measured live 2026-08-10). Individual
    /// tests override one control to exercise a case.
    static func completeFilter(
        noteEvents: Bool = true,
        programChange: Bool = true,
        pitchBend: Bool = true,
        controller: Bool = true,
        aftertouch: Bool = true,
        polyAftertouch: Bool = true,
        systemExclusive: Bool = true,
        additionalInfo: Bool = false
    ) -> FilterEvidence {
        FilterEvidence(checkboxes: [
            .init(id: "noteEvents", checked: noteEvents),
            .init(id: "programChange", checked: programChange),
            .init(id: "pitchBend", checked: pitchBend),
            .init(id: "controller", checked: controller),
            .init(id: "aftertouch", checked: aftertouch),
            .init(id: "polyAftertouch", checked: polyAftertouch),
            .init(id: "systemExclusive", checked: systemExclusive),
            .init(id: "additionalInfo", checked: additionalInfo),
        ])
    }

    /// Fully-proven single-note evidence; every argument overridable so a test
    /// can knock out exactly one gate.
    static func evidence(
        requestedRegion: MIDIRegionReference = region,
        resolved: RegistryResolvedIdentityProof? = nil,
        observed: ObservedRegionIdentityProof = .proven(identity),
        epochBefore: UInt64 = 1,
        epochAfter: UInt64 = 1,
        ppq: Int = 480,
        binding: ColumnBinding = .headerIdentity(.proven(roles())),
        filter: FilterEvidence = MIDIReadbackAssessmentTests.completeFilter(),
        countText: String = "1 Events",
        countProof: CountSemanticsProof = .provenAllEventsInRegion,
        keys: [RowKey] = [RowKey(index: 0)],
        passA: [RowKey: RawEventRow] = [RowKey(index: 0): noteRow()],
        passB: [RowKey: RawEventRow]? = nil,
        exhaustion: HarvestExhaustionProof = .proven,
        timing: TimingEvidence = .proven,
        calibration: CalibrationTriple? = CalibrationTriple(pitch: 60, velocity: 100, startTickValue: 1),
        logicBuild: LogicBuildIdentity = .observed(version: "12.3", build: "6674")
    ) -> EventListReadbackEvidence {
        EventListReadbackEvidence(
            variant: .desktop,
            logicBuild: logicBuild,
            requestedRegion: requestedRegion,
            resolvedIdentity: resolved ?? RegionIdentityRegistrySeam.mint(boundRegion: region, identity: identity),
            observedRegion: observed,
            projectEpochBefore: epochBefore,
            projectEpochAfter: epochAfter,
            ppq: ppq,
            columnBinding: binding,
            filter: filter,
            itemCount: ItemCountEvidence(rawCountText: countText, semanticsProof: countProof),
            harvest: RowHarvest(
                orderedRowKeys: keys,
                passA: passA,
                passB: passB ?? passA,
                exhaustion: exhaustion
            ),
            timing: timing,
            calibration: calibration
        )
    }

    // MARK: happy paths

    @Test func fullyProvenEvidenceIsComplete() {
        let snap = assessReadback(Self.evidence())
        #expect(snap.complete)
        #expect(snap.notes.count == 1)
        #expect(snap.notes.first?.pitch == 60)
        #expect(snap.notes.first?.velocity == 100)
        #expect(snap.notes.first?.channel == 1)
    }

    @Test func thousandRowsPreserveOverlappingPairsAndSingleOccurrenceEdits() throws {
        let keys = (0..<1_000).map { RowKey(index: $0) }
        var rows: [RowKey: RawEventRow] = [:]
        var expected: [MIDINoteEvent] = []
        for key in keys {
            let tick = key.index / 2
            rows[key] = Self.noteRow(position: [1, 0, 0, Double(tick)], length: [0, 4, 0, 0])
            expected.append(MIDINoteEvent(
                pitch: 60, startTicks: Int64(tick + 1), durationTicks: 4, velocity: 100, channel: 1
            ))
        }
        let before = assessReadback(Self.evidence(countText: "1000 Events", keys: keys, passA: rows))
        try #require(before.complete)
        #expect(before.notes == expected)
        for count in ["1,000 Events", "1000개의 이벤트", " 1,000개의 이벤트 "] {
            let localized = assessReadback(Self.evidence(countText: count, keys: keys, passA: rows))
            #expect(localized.complete && localized.notes == expected, "count = \(count)")
        }
        for count in ["10,00 Events", "1,000 of 2,000", "1,000개 중 999개", "1,000abc", "0,1000 Events",
                      "1,000개abc", "1,000…", "1,000개 ２"] {
            let invalid = assessReadback(Self.evidence(countText: count, keys: keys, passA: rows))
            #expect(invalid.noteCompleteness.partialReason == .countMismatch, "count = \(count)")
        }

        rows[keys[0]]?[Self.velCol] = RawCell(valueDescription: "99")
        rows[keys[501]]?[Self.chCol] = RawCell(sliderValue: 2)
        rows[keys[999]]?[Self.lenCol] = RawCell(groupSliderValues: [0, 5, 0, 0])
        let after = assessReadback(Self.evidence(countText: "1000 Events", keys: keys, passA: rows))
        try #require(after.complete)
        let delta = try #require(diffRegions(before: before, after: after))
        #expect(delta.removed == [expected[0], expected[501], expected[999]])
        #expect(delta.added == [
            MIDINoteEvent(pitch: 60, startTicks: 1, durationTicks: 4, velocity: 99, channel: 1),
            MIDINoteEvent(pitch: 60, startTicks: 251, durationTicks: 4, velocity: 100, channel: 2),
            MIDINoteEvent(pitch: 60, startTicks: 500, durationTicks: 5, velocity: 100, channel: 1),
        ])
    }

    @Test func verifiedEmptyIsComplete() {
        let snap = assessReadback(Self.evidence(
            countText: "0 Events",
            keys: [],
            passA: [:]
        ))
        #expect(snap.complete)
        #expect(snap.notes.isEmpty)
    }

    // MARK: absolute guarantee — no proven proof ⇒ never complete

    @Test func unprovenObservedRegionCannotComplete() {
        let snap = assessReadback(Self.evidence(observed: .unproven))
        #expect(!snap.complete)
        #expect(snap.noteCompleteness.partialReason == .wrongRegion)
    }

    @Test func unprovenTimingCannotComplete() {
        let snap = assessReadback(Self.evidence(timing: .unproven))
        #expect(!snap.complete)
        #expect(snap.noteCompleteness.partialReason == .timingUnproven)
    }

    @Test func emptyHarvestWithoutTimingCannotJustifyNoteChanges() {
        let empty = assessReadback(Self.evidence(
            countText: "0 Events", keys: [], passA: [:], timing: .unproven, calibration: nil
        ))
        let populated = assessReadback(Self.evidence())
        #expect(!empty.complete)
        #expect(empty.noteCompleteness.partialReason == .timingUnproven)
        #expect(diffRegions(before: empty, after: populated) == nil)
        #expect(diffRegions(before: populated, after: empty) == nil)
    }

    @Test func unprovenExhaustionCannotComplete() {
        let snap = assessReadback(Self.evidence(exhaustion: .unproven))
        #expect(!snap.complete)
        #expect(snap.noteCompleteness.partialReason == .harvestNotExhaustive)
    }

    @Test func unprovenCountSemanticsCannotComplete() {
        let snap = assessReadback(Self.evidence(countProof: .unproven))
        #expect(!snap.complete)
        #expect(snap.noteCompleteness.partialReason == .countIndependenceUnproven)
    }

    @Test func unresolvedColumnsCannotComplete() {
        let snap = assessReadback(Self.evidence(binding: .unresolved))
        #expect(!snap.complete)
        #expect(snap.noteCompleteness.partialReason == .columnUnresolved)
    }

    @Test func unprovenHeaderIdentityCannotComplete() {
        let snap = assessReadback(Self.evidence(binding: .headerIdentity(.unproven)))
        #expect(!snap.complete)
        #expect(snap.noteCompleteness.partialReason == .columnUnresolved)
    }

    // MARK: per-predicate RED-on-removal

    @Test func unboundIdentityRejected() {
        let otherRegion = MIDIRegionReference(
            targetRef: TargetReference(rawValue: "trk_other"), regionIndex: 9
        )
        let forged = RegionIdentityRegistrySeam.mint(boundRegion: otherRegion, identity: Self.identity)
        let snap = assessReadback(Self.evidence(resolved: forged))
        #expect(snap.noteCompleteness.partialReason == .unboundIdentity)
    }

    @Test(arguments: [false, true])
    func regionBindingRequiresConsistentOrdinalAndExactName(empty: Bool) {
        func read(index: Int?, ordinal: Int, observedName: String = "Café") -> MIDIRegionNoteSnapshot {
            let request = MIDIRegionReference(targetRef: Self.region.targetRef, regionIndex: index)
            let resolved = ResolvedRegionIdentity(name: "Café", ordinal: ordinal, startTick: 0)
            let observed = ResolvedRegionIdentity(name: observedName, ordinal: ordinal, startTick: 0)
            let key = RowKey(index: 0)
            return assessReadback(Self.evidence(
                requestedRegion: request,
                resolved: RegionIdentityRegistrySeam.mint(boundRegion: request, identity: resolved),
                observed: .proven(observed),
                countText: empty ? "0 Events" : "1 Event",
                keys: empty ? [] : [key], passA: empty ? [:] : [key: Self.noteRow()]
            ))
        }

        #expect(read(index: 2, ordinal: 2).complete)
        #expect(read(index: nil, ordinal: 2).complete)
        #expect(read(index: 1, ordinal: 2).noteCompleteness.partialReason == .unboundIdentity)
        #expect(read(index: nil, ordinal: -1).noteCompleteness.partialReason == .unboundIdentity)
        let renamed = read(index: 2, ordinal: 2, observedName: "Cafe\u{301}")
        #expect(renamed.noteCompleteness.partialReason == .wrongRegion)
    }

    @Test func resolvedIdentityCannotSupplyAnAssumedTickOrigin() {
        let identity = ResolvedRegionIdentity(name: "R1", ordinal: 0, startTick: nil)
        let proof = RegionIdentityRegistrySeam.mint(boundRegion: Self.region, identity: identity)
        let snap = assessReadback(Self.evidence(resolved: proof, observed: .proven(identity)))
        #expect(!snap.complete)
        #expect(snap.noteCompleteness.partialReason == .timingUnproven)
    }

    @Test func mismatchedObservedIdentityRejected() {
        let snap = assessReadback(Self.evidence(
            observed: .proven(ResolvedRegionIdentity(name: "DIFFERENT", ordinal: 0, startTick: 0))
        ))
        #expect(snap.noteCompleteness.partialReason == .wrongRegion)
    }

    @Test func filterHidingNotesRejected() {
        let snap = assessReadback(Self.evidence(filter: Self.completeFilter(noteEvents: false)))
        #expect(snap.noteCompleteness.partialReason == .filterNotAllNotes)
    }

    // `scopeFilterActiveRejected` is retired, not dropped. It asserted that an active
    // `scope` filter makes the readback filtered — but the Event pane has no scope
    // checkbox (#495, measured), so the test exercised a control that does not exist and
    // could never fire against a faithful collector.
    //
    // The concern it protected — the list showing something other than the region the
    // caller named — is carried by the region-identity predicates, and that coverage was
    // checked rather than assumed: neutralising the `observed == resolvedIdentity`
    // comparison makes `mismatchedObservedIdentityRejected` fail. That is a stronger
    // check than a toggle, because it compares two independently obtained identities
    // instead of trusting a boolean.

    /// #495 — the enum must describe the controls Logic actually shows.
    ///
    /// Measured live 2026-08-10: the Event pane exposes eight event-type checkboxes —
    /// Notes, Progr. Change, Pitch Bend, Controller, Aftertouch, Poly Aftertouch,
    /// Syst. Exclusive, Additional Info — and no channel, scope or take-folder filter.
    /// A collector that reports what it sees must be accepted; today it is rejected as
    /// incomplete, and the only way to pass is to invent ids for controls that are not there.
    @Test func filterAcceptsTheControlSetLogicActuallyExposes() {
        let snap = assessReadback(Self.evidence(filter: FilterEvidence(checkboxes: [
            .init(id: "noteEvents", checked: true),
            .init(id: "programChange", checked: true),
            .init(id: "pitchBend", checked: true),
            .init(id: "controller", checked: true),
            .init(id: "aftertouch", checked: true),
            .init(id: "polyAftertouch", checked: true),
            .init(id: "systemExclusive", checked: true),
            .init(id: "additionalInfo", checked: false),
        ])))
        #expect(snap.noteCompleteness.partialReason != .filterEvidenceIncomplete)
    }

    /// The other seven filters govern event classes that are not notes, so their state
    /// cannot make a note readback "filtered" — only Notes being off can.
    @Test func filterOtherEventTypesOffDoesNotHideNotes() {
        let snap = assessReadback(Self.evidence(filter: FilterEvidence(checkboxes: [
            .init(id: "noteEvents", checked: true),
            .init(id: "programChange", checked: false),
            .init(id: "pitchBend", checked: false),
            .init(id: "controller", checked: false),
            .init(id: "aftertouch", checked: false),
            .init(id: "polyAftertouch", checked: false),
            .init(id: "systemExclusive", checked: false),
            .init(id: "additionalInfo", checked: false),
        ])))
        #expect(snap.noteCompleteness.partialReason != .filterNotAllNotes)
        #expect(snap.noteCompleteness.partialReason != .filterEvidenceIncomplete)
    }

    /// Notes off is the one filter state that does hide notes.
    @Test func filterNotesOffIsStillFiltered() {
        let snap = assessReadback(Self.evidence(filter: FilterEvidence(checkboxes: [
            .init(id: "noteEvents", checked: false),
            .init(id: "programChange", checked: true),
            .init(id: "pitchBend", checked: true),
            .init(id: "controller", checked: true),
            .init(id: "aftertouch", checked: true),
            .init(id: "polyAftertouch", checked: true),
            .init(id: "systemExclusive", checked: true),
            .init(id: "additionalInfo", checked: false),
        ])))
        #expect(snap.noteCompleteness.partialReason == .filterNotAllNotes)
    }

    /// One control of the eight omitted. Every id present IS recognised, so this
    /// exercises the missing-control rule rather than the unknown-id rule.
    @Test func filterMissingControlRejected() {
        let snap = assessReadback(Self.evidence(filter: FilterEvidence(checkboxes: [
            .init(id: "noteEvents", checked: true),
            .init(id: "programChange", checked: true),
            .init(id: "pitchBend", checked: true),
            .init(id: "controller", checked: true),
            .init(id: "aftertouch", checked: true),
            .init(id: "polyAftertouch", checked: true),
            .init(id: "systemExclusive", checked: true),
            // additionalInfo omitted → incomplete
        ])))
        #expect(snap.noteCompleteness.partialReason == .filterEvidenceIncomplete)
    }

    @Test func filterDuplicateControlRejected() {
        let snap = assessReadback(Self.evidence(filter: FilterEvidence(checkboxes: [
            .init(id: "noteEvents", checked: true),
            .init(id: "noteEvents", checked: true),
            .init(id: "programChange", checked: true),
            .init(id: "pitchBend", checked: true),
            .init(id: "controller", checked: true),
            .init(id: "aftertouch", checked: true),
            .init(id: "polyAftertouch", checked: true),
            .init(id: "systemExclusive", checked: true),
            .init(id: "additionalInfo", checked: false),
        ])))
        #expect(snap.noteCompleteness.partialReason == .filterEvidenceIncomplete)
    }

    @Test func filterUnknownControlRejected() {
        let snap = assessReadback(Self.evidence(filter: FilterEvidence(checkboxes: [
            .init(id: "noteEvents", checked: true),
            .init(id: "programChange", checked: true),
            .init(id: "pitchBend", checked: true),
            .init(id: "controller", checked: true),
            .init(id: "aftertouch", checked: true),
            .init(id: "polyAftertouch", checked: true),
            .init(id: "systemExclusive", checked: true),
            .init(id: "additionalInfo", checked: false),
            .init(id: "mysteryControl", checked: false),
        ])))
        #expect(snap.noteCompleteness.partialReason == .filterEvidenceIncomplete)
    }

    @Test func invalidPPQRejected() {
        let snap = assessReadback(Self.evidence(ppq: 0))
        #expect(snap.noteCompleteness.partialReason == .invalidPPQ)
    }

    @Test func equalPitchAndVelocityRequireUniqueTypedColumns() throws {
        let calibration = CalibrationTriple(pitch: 60, velocity: 60, startTickValue: 1)
        var row = Self.noteRow(velocity: "60", length: [0, 240, 0, 0])
        func snapshot(_ row: RawEventRow) -> MIDIRegionNoteSnapshot {
            assessReadback(Self.evidence(passA: [RowKey(index: 0): row], calibration: calibration))
        }
        let result = snapshot(row)
        #expect(result.complete)
        #expect(result.notes.first?.velocity == 60)
        let expected = try RegionIdentityRegistrySeam.recording([
            .init(pitch: 60, offsetTicks: 4, durationTicks: 240, velocity: 91, channel: 0)
        ], region: Self.region)
        let original = MIDINoteEvent(pitch: 60, startTicks: 4, durationTicks: 240, velocity: 91, channel: 1)
        #expect(verifyRegion(observed: result, expected: expected) == .mismatch(added: result.notes, removed: [original]))
        row[Self.pitchCol] = RawCell(sliderValue: 60, valueDescription: "60")
        #expect(!snapshot(row).complete)
    }

    @Test func calibrationNotDistinctRejected() {
        let snap = assessReadback(Self.evidence(
            calibration: CalibrationTriple(pitch: 60, velocity: 60, startTickValue: 1)
        ))
        #expect(snap.noteCompleteness.partialReason == .calibrationNotDistinct)
    }

    @Test func fractionalPitchRejected() {
        guard case .rowParseFailed = rowParseOutcome(bad: Self.noteRow(pitch: 60.5)) else {
            Issue.record("Expected rowParseFailed for fractional pitch")
            return
        }
    }

    @Test func nonFinitePitchRejected() {
        guard case .rowParseFailed = rowParseOutcome(bad: Self.noteRow(pitch: .infinity)) else {
            Issue.record("Expected rowParseFailed for non-finite pitch")
            return
        }
    }

    @Test func mapDimensionsAreUnpopulated() {
        let snap = assessReadback(Self.evidence())
        #expect(snap.complete)
        #expect(snap.tempoMapCompleteness == .incomplete(.mapsUnpopulated))
        #expect(snap.timeSignatureCompleteness == .incomplete(.mapsUnpopulated))
    }

    @Test func countMismatchRejected() {
        let snap = assessReadback(Self.evidence(countText: "2 Events"))
        #expect(snap.noteCompleteness.partialReason == .countMismatch)
    }

    /// The provider's required proofs list "Logic version drift detection", and until 2026-09-13
    /// the assessment had no case for it — every other listed proof was a `PartialReason` and this
    /// one was not. A reading that cannot name the build it came from cannot be compared with the
    /// reading that established the AX shape it relies on.
    @Test func aReadingThatCannotNameItsLogicBuildIsRejected() {
        let snap = assessReadback(Self.evidence(logicBuild: .unreadable))
        #expect(snap.noteCompleteness.partialReason == .logicBuildUnreadable)
    }

    /// The control the case above needs. Without it a guard that rejected EVERYTHING would look
    /// identical to one that works, and the surrounding suite would still be green.
    @Test func aReadingThatNamesItsLogicBuildIsNotRejectedForThat() {
        let snap = assessReadback(Self.evidence())
        #expect(snap.noteCompleteness.partialReason != .logicBuildUnreadable)
    }

    @Test func epochChangeRejected() {
        let snap = assessReadback(Self.evidence(epochBefore: 1, epochAfter: 2))
        #expect(snap.noteCompleteness.partialReason == .epochChanged)
    }

    @Test func harvestGapRejected() {
        let rowA = Self.noteRow()
        let snap = assessReadback(Self.evidence(
            countText: "2 Events",
            keys: [RowKey(index: 0), RowKey(index: 2)],
            passA: [RowKey(index: 0): rowA, RowKey(index: 2): rowA]
        ))
        #expect(snap.noteCompleteness.partialReason == .harvestNotContiguous)
    }

    @Test func harvestContentInstabilityRejected() {
        let rowA = Self.noteRow(pitch: 60)
        let rowB = Self.noteRow(pitch: 61)
        let snap = assessReadback(Self.evidence(
            passA: [RowKey(index: 0): rowA],
            passB: [RowKey(index: 0): rowB]
        ))
        #expect(snap.noteCompleteness.partialReason == .harvestContentUnstable)
    }

    // Row-parse tests use a two-row fixture: row 0 is a valid note that anchors
    // the calibration column binding, and row 1 carries the bad field — so the
    // failure is isolated to row parsing (not column resolution).
    private func rowParseOutcome(bad: RawEventRow) -> PartialReason? {
        let snap = assessReadback(Self.evidence(
            countText: "2 Events",
            keys: [RowKey(index: 0), RowKey(index: 1)],
            passA: [RowKey(index: 0): Self.noteRow(), RowKey(index: 1): bad]
        ))
        return snap.noteCompleteness.partialReason
    }

    @Test func outOfRangePitchRejected() {
        guard case .rowParseFailed = rowParseOutcome(bad: Self.noteRow(pitch: 200)) else {
            Issue.record("Expected rowParseFailed for out-of-range pitch")
            return
        }
    }

    @Test func nonNumericVelocityRejected() {
        guard case .rowParseFailed = rowParseOutcome(bad: Self.noteRow(velocity: "loud")) else {
            Issue.record("Expected rowParseFailed for non-numeric velocity")
            return
        }
    }

    @Test func zeroVelocityRejected() {
        guard case .rowParseFailed = rowParseOutcome(bad: Self.noteRow(velocity: "0")) else {
            Issue.record("Expected rowParseFailed for zero velocity")
            return
        }
    }

    // MARK: fail-closed hardening (channel required, no column aliasing, robust count)

    @Test func missingChannelColumnRejected() {
        var r = Self.roles()
        r[.channel] = nil
        let snap = assessReadback(Self.evidence(binding: .headerIdentity(.proven(r))))
        #expect(snap.noteCompleteness.partialReason == .columnUnresolved)
    }

    @Test func aliasedLengthColumnRejected() {
        var r = Self.roles()
        r[.length] = Self.posCol
        let snap = assessReadback(Self.evidence(binding: .headerIdentity(.proven(r))))
        #expect(snap.noteCompleteness.partialReason == .columnUnresolved)
    }

    @Test func missingChannelValueRejected() {
        var row = Self.noteRow()
        row[Self.chCol] = RawCell(sliderValue: nil)
        let snap = assessReadback(Self.evidence(passA: [RowKey(index: 0): row]))
        guard case .rowParseFailed = snap.noteCompleteness.partialReason else {
            Issue.record("Expected rowParseFailed for missing channel value")
            return
        }
    }

    @Test func groupedThousandsCountRejected() {
        // "1,234 Events" must parse as 1234, not truncate to 1 → mismatch with 1 row.
        let snap = assessReadback(Self.evidence(countText: "1,234 Events"))
        #expect(snap.noteCompleteness.partialReason == .countMismatch)
    }

    @Test func malformedCountRejected() {
        let snap = assessReadback(Self.evidence(countText: "12abc"))
        #expect(snap.noteCompleteness.partialReason == .countMismatch)
    }

    @Test func leadingCommaCountRejected() {
        let snap = assessReadback(Self.evidence(countText: ",5 Events"))
        #expect(snap.noteCompleteness.partialReason == .countMismatch)
    }

    @Test func spaceGroupedCountRejected() {
        // "1 234 Events" must not be truncated to "1" and spuriously match a
        // single harvested row.
        let snap = assessReadback(Self.evidence(countText: "1 234 Events"))
        #expect(snap.noteCompleteness.partialReason == .countMismatch)
    }

    @Test func verifiedEmptyRejectsIncompleteColumns() {
        var r = Self.roles()
        r[.length] = nil
        let snap = assessReadback(Self.evidence(
            binding: .headerIdentity(.proven(r)), countText: "0 Events", keys: [], passA: [:]
        ))
        #expect(snap.noteCompleteness.partialReason == .emptyNotProven)
    }

    // MARK: cell-shape XOR (a cell carries exactly one numeric shape for its role)

    @Test func dualPopulatedChannelCellRejected() {
        // A channel cell that ALSO carries a group shape is structurally ambiguous.
        // The group first-value (9) differs from the calibrated start (1) so column
        // resolution is unaffected — the failure is isolated to the parse guard.
        var bad = Self.noteRow()
        bad[Self.chCol] = RawCell(sliderValue: 1, groupSliderValues: [9, 9, 9, 9])
        expectRowParseFail(bad, "dual-populated channel cell (scalar + group)")
    }

    @Test func dualPopulatedLengthCellRejected() {
        var bad = Self.noteRow()
        bad[Self.lenCol] = RawCell(sliderValue: 5, groupSliderValues: [0, 1, 0, 0])
        expectRowParseFail(bad, "dual-populated length cell (group + scalar)")
    }

    @Test func dualPopulatedRoleSwapRejected() {
        // The full attack: channel and length cells each expose BOTH shapes and
        // their roles are swapped, so each swapped role would find a wrong-kind
        // value. Pitch/velocity/position calibration is kept honest, so column
        // resolution passes; the XOR invariant rejects the dual cells at parse.
        let swapped: [ColumnRole: AXColumnID] = [
            .position: Self.posCol, .pitch: Self.pitchCol, .velocity: Self.velCol,
            .channel: Self.lenCol, .length: Self.chCol,
        ]
        var row = Self.noteRow()
        row[Self.chCol] = RawCell(sliderValue: 1, groupSliderValues: [0, 1, 0, 0])
        row[Self.lenCol] = RawCell(sliderValue: 1, groupSliderValues: [0, 1, 0, 0])
        let snap = assessReadback(Self.evidence(
            binding: .headerIdentity(.proven(swapped)),
            passA: [RowKey(index: 0): row]
        ))
        guard case .incomplete = snap.noteCompleteness else {
            Issue.record("Dual-populated swapped channel/length cells must not complete")
            return
        }
    }

    // The XOR guard applies to every role, not just channel/length. The injected
    // off-shape value uses a group first-value (9) that differs from the calibrated
    // start (1), so column resolution is unaffected and the parse guard is isolated.
    @Test func dualPopulatedPitchCellRejected() {
        var bad = Self.noteRow()
        bad[Self.pitchCol] = RawCell(sliderValue: 60, valueDescription: "C3", groupSliderValues: [9, 9, 9, 9])
        expectRowParseFail(bad, "dual-populated pitch cell (scalar + group)")
    }

    @Test func dualPopulatedVelocityCellRejected() {
        var bad = Self.noteRow()
        bad[Self.velCol] = RawCell(valueDescription: "100", groupSliderValues: [9, 9, 9, 9])
        expectRowParseFail(bad, "dual-populated velocity cell (description + group)")
    }

    @Test func dualPopulatedPositionCellRejected() {
        var bad = Self.noteRow()
        bad[Self.posCol] = RawCell(sliderValue: 5, groupSliderValues: [1, 1, 1, 1])
        expectRowParseFail(bad, "dual-populated position cell (group + scalar)")
    }

    // MARK: numeric / tick boundary matrix (one RED per claimed boundary)

    private func expectRowParseFail(_ bad: RawEventRow, _ label: String) {
        guard case .rowParseFailed = rowParseOutcome(bad: bad) else {
            Issue.record("Expected rowParseFailed for \(label)")
            return
        }
    }

    @Test func fractionalChannelRejected() { expectRowParseFail(Self.noteRow(channel: 1.5), "fractional channel") }
    @Test func nonFiniteChannelRejected() { expectRowParseFail(Self.noteRow(channel: .infinity), "non-finite channel") }
    @Test func extremeChannelRejected() { expectRowParseFail(Self.noteRow(channel: 1.0e20), "extreme channel") }
    @Test func nonFinitePositionRejected() {
        expectRowParseFail(Self.noteRow(position: [.infinity, 0, 0, 0]), "non-finite position")
    }
    @Test func extremePositionRejected() {
        expectRowParseFail(Self.noteRow(position: [1.0e20, 0, 0, 0]), "extreme position")
    }
    @Test func fractionalPositionRejected() {
        expectRowParseFail(Self.noteRow(position: [1.5, 1, 1, 1]), "fractional position segment")
    }
    @Test func nonFiniteLengthRejected() {
        expectRowParseFail(Self.noteRow(length: [.nan, 1, 0, 0]), "non-finite length")
    }
    @Test func extremeLengthRejected() {
        expectRowParseFail(Self.noteRow(length: [1.0e20, 0, 0, 0]), "extreme length")
    }

    @Test func fractionalLengthRejected() {
        expectRowParseFail(Self.noteRow(length: [0, 1.5, 0, 0]), "fractional length segment")
    }
    @Test func displayedTimingKeepsExactIntegerFieldsThroughAssessment() {
        let large: Int64 = 9_007_199_254_740_993
        var row = Self.noteRow()
        row[Self.posCol] = RawCell(valueDescription: nil, displayedGroup: [1, 0, 0, large])
        row[Self.lenCol] = RawCell(valueDescription: nil, displayedGroup: [0, 0, 0, large])
        let rows = [RowKey(index: 0): row]
        let snap = assessReadback(Self.evidence(passA: rows))
        #expect(snap.complete)
        #expect(snap.notes.first?.startTicks == large + 1)
        #expect(snap.notes.first?.durationTicks == large)
        #expect(assessReadback(Self.evidence(passA: rows, timing: .unproven))
            .noteCompleteness.partialReason == .timingUnproven)
    }

    @Test func calibrationDistinguishesAdjacentDisplayedBarsAboveDoublePrecision() {
        let calibration = CalibrationTriple(pitch: 60, velocity: 100, startTickValue: 9_007_199_254_740_993)
        let bar: Int64 = 9_007_199_254_740_993
        for observed in [bar - 1, bar] {
            var row = Self.noteRow()
            row[Self.posCol] = RawCell(valueDescription: nil, displayedGroup: [observed, 1, 1, 1])
            row[Self.lenCol] = RawCell(valueDescription: nil, displayedGroup: [0, 0, 0, 1])
            let snap = assessReadback(Self.evidence(
                ppq: 480, passA: [RowKey(index: 0): row],
                timing: .fixedMeter(ppq: 480, beats: 1, denominator: 4, divisions: 4),
                calibration: calibration
            ))
            if observed == bar {
                #expect(snap.complete)
                #expect(snap.notes.first?.startTicks == (bar - 1) * 480)
            } else {
                #expect(snap.noteCompleteness.partialReason == .columnUnresolved)
            }
        }
    }

    @Test func displayedTimingRejectsOverflowAndAmbiguousCalibration() {
        var row = Self.noteRow()
        row[Self.lenCol] = RawCell(valueDescription: nil, displayedGroup: [0, Int64.max, 1, 0])
        expectRowParseFail(row, "displayed length sum overflow")
        row[Self.lenCol] = RawCell(valueDescription: nil, displayedGroup: [1, 0, 0, 9_007_199_254_740_993])
        let snap = assessReadback(Self.evidence(passA: [RowKey(index: 0): row]))
        #expect(snap.noteCompleteness.partialReason == .columnUnresolved)
    }

    @Test func tickSumOverflowRejected() {
        expectRowParseFail(Self.noteRow(position: [9.0e18, 9.0e18, 0, 0]), "tick-sum overflow")
    }

    static let sixEight = TimingEvidence.fixedMeter(ppq: 480, beats: 6, denominator: 8, divisions: 2)

    @Test func fixedMeterPreservesLargeBarsAndRejectsOverflow() {
        for bar: Int64 in [9_007_199_254_740_993, .max] {
            var row = Self.noteRow()
            row[Self.posCol] = RawCell(valueDescription: nil, displayedGroup: [1, 1, 1, 1])
            row[Self.lenCol] = RawCell(valueDescription: nil, displayedGroup: [bar, 0, 0, 0])
            let key = RowKey(index: 0)
            let snap = assessReadback(Self.evidence(
                passA: [key: row], timing: .fixedMeter(ppq: 480, beats: 1, denominator: 4, divisions: 4)
            ))
            if bar == .max {
                #expect(snap.noteCompleteness.partialReason == .rowParseFailed(key))
            } else {
                #expect(snap.notes.first?.durationTicks == bar * 480)
                #expect(snap.notes.first?.startTicks == 0)
            }
        }
    }

    @Test func fixedMeterRequiresExactCalibrationEvenForEmptyRegions() {
        for timing in [
            Self.sixEight,
            .fixedMeter(ppq: 481, beats: 6, denominator: 8, divisions: 2),
            .fixedMeter(ppq: 481, beats: 4, denominator: 4, divisions: 2),
            .fixedMeter(ppq: 481, beats: 4, denominator: 4, divisions: 0)
        ] {
            let snap = assessReadback(Self.evidence(
                ppq: 481, countText: "0", keys: [], passA: [:], timing: timing
            ))
            #expect(snap.noteCompleteness.partialReason == .timingUnproven)
        }
    }

    @Test func fixedMeterUsesOneBasedPositionAndZeroBasedLength() {
        // Six eighth notes per bar, two divisions per beat, 480 ticks per quarter.
        let origin = ResolvedRegionIdentity(name: "R1", ordinal: 0, startTick: 1440)
        let key = RowKey(index: 0)
        var row = Self.noteRow()
        row[Self.posCol] = RawCell(valueDescription: nil, displayedGroup: [2, 3, 2, 8])
        row[Self.lenCol] = RawCell(valueDescription: nil, displayedGroup: [1, 1, 1, 7])
        let snap = assessReadback(Self.evidence(
            resolved: RegionIdentityRegistrySeam.mint(boundRegion: Self.region, identity: origin),
            observed: .proven(origin), passA: [key: row], timing: Self.sixEight,
            calibration: CalibrationTriple(pitch: 60, velocity: 100, startTickValue: 2)
        ))
        #expect(snap.complete)
        #expect(snap.notes.first?.startTicks == 607)
        #expect(snap.notes.first?.durationTicks == 1807)
    }

    @Test func fixedMeterRejectsOutOfRangeFields() {
        for fields: [Int64] in [[1, 0, 1, 1], [1, 7, 1, 1], [1, 1, 3, 1], [1, 1, 1, 121]] {
            var row = Self.noteRow()
            row[Self.posCol] = RawCell(valueDescription: nil, displayedGroup: fields)
            row[Self.lenCol] = RawCell(valueDescription: nil, displayedGroup: [0, 1, 0, 0])
            let key = RowKey(index: 0)
            let snap = assessReadback(Self.evidence(passA: [key: row], timing: Self.sixEight))
            #expect(snap.noteCompleteness.partialReason == .rowParseFailed(key))
        }
    }

    @Test func regionOriginCannotHideAnOverflowingAbsoluteEnd() {
        let origin = ResolvedRegionIdentity(name: "R1", ordinal: 0, startTick: Int64.max - 2)
        let key = RowKey(index: 0)
        for endOverflow in [false, true] {
            var row = Self.noteRow()
            let tail = endOverflow ? Int64.max - 1 : Int64.max - 2
            row[Self.posCol] = RawCell(valueDescription: nil, displayedGroup: [1, 0, 0, tail])
            let snap = assessReadback(Self.evidence(
                resolved: RegionIdentityRegistrySeam.mint(boundRegion: Self.region, identity: origin),
                observed: .proven(origin),
                passA: [key: row]
            ))
            if endOverflow {
                #expect(snap.noteCompleteness.partialReason == .rowParseFailed(key))
            } else {
                #expect(snap.complete)
                #expect(snap.notes.first?.startTicks == 1)
            }
        }
    }

    @Test func relativeNoteEndMustFitEvenWhenItsStartFits() {
        // The fixture starts at tick four and lasts one tick.
        for offset: Int64 in [5, 6] {
            let origin = ResolvedRegionIdentity(name: "R1", ordinal: 0, startTick: Int64.min + offset)
            let snap = assessReadback(Self.evidence(
                resolved: RegionIdentityRegistrySeam.mint(boundRegion: Self.region, identity: origin),
                observed: .proven(origin)
            ))
            if offset == 6 {
                #expect(snap.complete)
                #expect(snap.notes.first?.startTicks == Int64.max - 1)
            } else {
                #expect(snap.noteCompleteness.partialReason == .rowParseFailed(RowKey(index: 0)))
            }
        }
    }

    @Test func nonRepresentableTimingGroupStillDisqualifiesVelocity() {
        var row = Self.noteRow()
        row[Self.velCol] = RawCell(valueDescription: "100", displayedGroup: [Int64.max, 0, 0, 0])
        expectRowParseFail(row, "integer group on a velocity cell with no exact floating-point bridge")
    }

    @Test func tickSubtractionOverflowRejected() {
        // Region start at Int64.min makes every row's region-relative subtraction
        // overflow; the row must fail rather than trap.
        let minStart = ResolvedRegionIdentity(name: "R1", ordinal: 0, startTick: Int64.min)
        let snap = assessReadback(Self.evidence(
            resolved: RegionIdentityRegistrySeam.mint(boundRegion: Self.region, identity: minStart),
            observed: .proven(minStart)
        ))
        guard case .rowParseFailed = snap.noteCompleteness.partialReason else {
            Issue.record("Expected rowParseFailed for tick subtraction overflow")
            return
        }
    }

    @Test func doubleCommaCountRejected() {
        #expect(assessReadback(Self.evidence(countText: "1,,0 Events")).noteCompleteness.partialReason == .countMismatch)
    }
    @Test func trailingCommaCountRejected() {
        #expect(assessReadback(Self.evidence(countText: "10, Events")).noteCompleteness.partialReason == .countMismatch)
    }
    @Test func interiorBadGroupingCountRejected() {
        #expect(assessReadback(Self.evidence(countText: "1,00 Events")).noteCompleteness.partialReason == .countMismatch)
    }
    @Test func nbspGroupedCountRejected() {
        #expect(assessReadback(Self.evidence(countText: "1\u{00A0}234 Events")).noteCompleteness.partialReason == .countMismatch)
    }

    // MARK: correctness-hardening (payload binding, overflow, swap, span)

    @Test func ppqScaleOverflowRejected() {
        // Scaling a near-Int64.max tick from ppq 1 to 480 multiplies by 480 → Int64
        // overflow → normalizePPQ (used by diffRegions) must fail closed (nil),
        // never fall back to unscaled ticks.
        let hugeNote = MIDINoteEvent(
            pitch: 60, startTicks: Int64.max, durationTicks: 1, velocity: 100, channel: 1
        )
        if normalizePPQ([hugeNote], from: 1, to: 480) != nil {
            Issue.record("normalizePPQ must fail closed on PPQ scale overflow")
        }
    }

    @Test func tickPrecisionPreservedNear2p53() {
        // Position group [2^53, 1, 0, 0] must sum to 2^53 + 1 (Int64), not lose the
        // +1 (which a Double accumulator would).
        let twoTo53 = 9_007_199_254_740_992.0
        let snap = assessReadback(Self.evidence(
            passA: [RowKey(index: 0): Self.noteRow(position: [twoTo53, 1, 0, 0])],
            calibration: CalibrationTriple(pitch: 60, velocity: 100, startTickValue: Int64(twoTo53))
        ))
        #expect(snap.complete)
        #expect(snap.notes.first?.startTicks == 9_007_199_254_740_993)  // 2^53 + 1
    }

    @Test func channelLengthRoleSwapRejected() {
        var r = Self.roles()
        let ch = r[.channel]
        r[.channel] = r[.length]
        r[.length] = ch
        // channel role now points to the length (group) column → no single slider
        // value → the row fails to parse (structural pin), never completes wrong.
        let snap = assessReadback(Self.evidence(binding: .headerIdentity(.proven(r))))
        guard case .rowParseFailed = snap.noteCompleteness.partialReason else {
            Issue.record("Expected rowParseFailed for channel/length role swap")
            return
        }
    }

    @Test func harvestMidWindowRejected() {
        // A contiguous window NOT anchored at row 0 is not proven to be the full table.
        let snap = assessReadback(Self.evidence(
            keys: [RowKey(index: 5)],
            passA: [RowKey(index: 5): Self.noteRow()]
        ))
        #expect(snap.noteCompleteness.partialReason == .harvestNotContiguous)
    }

    // MARK: Codable is display-only — decode forces incomplete

    @Test func decodedSnapshotIsUntrustedIncomplete() throws {
        let complete = assessReadback(Self.evidence())
        #expect(complete.complete)
        let data = try JSONEncoder().encode(complete)
        let decoded = try JSONDecoder().decode(MIDIRegionNoteSnapshot.self, from: data)
        #expect(!decoded.complete)
        #expect(decoded.noteCompleteness.partialReason == .decodedNotReassessed)
    }
}
#endif
