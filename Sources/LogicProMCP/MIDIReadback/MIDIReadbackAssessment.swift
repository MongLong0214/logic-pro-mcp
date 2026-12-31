import Foundation

// The single pure chokepoint that decides whether an Event-List readback is
// complete enough to be trusted as a completeness-proven readback. It re-computes
// EVERY gate from the raw evidence or sealed proofs; it never trusts a caller
// conclusion. (This rollout does not verify against an independent source or
// report a match — see the completeness-gated `diffRegions` for the only delta.)
//
// Mint discipline: a `complete` verdict wraps `CompleteProof`, whose
// initializer is fileprivate to THIS file, and `assessReadback` is its ONLY mint
// site. No other production file can construct completeness; Codable can never
// rehydrate it (see `CompletenessVerdict`'s decoder in MIDINoteReadback.swift).

/// Closed set of reasons a readback is not complete — one per predicate, so each
/// fail-closed branch is individually testable.
enum PartialReason: Equatable, Sendable {
    case unboundIdentity
    case wrongRegion
    case invalidPPQ
    case filterEvidenceIncomplete
    case filterNotAllNotes
    case countIndependenceUnproven
    case countMismatch
    case harvestNotContiguous
    case harvestContentUnstable
    case harvestNotExhaustive
    case columnUnresolved
    case calibrationNotDistinct
    case rowParseFailed(RowKey)
    case timingUnproven
    case epochChanged
    /// The reading could not say which Logic build produced it.
    ///
    /// `MIDIProviderGate` lists "Logic version drift detection" among this provider's required
    /// proofs, and until 2026-09-13 the assessment had no case for it — every other listed proof
    /// was here and this one was not. Refusing on an unreadable build is the half that can be
    /// enforced from inside a single reading: whether the build MOVED is a comparison across
    /// readings, and a reading that cannot name its own build cannot take part in it.
    case logicBuildUnreadable
    case emptyNotProven
    case mapsUnpopulated
    case decodedNotReassessed
}

/// Sealed completeness token. `.complete`'s payload can only be minted by
/// `assessReadback` (fileprivate initializer, this file).
enum CompletenessVerdict: Equatable, Sendable {
    case complete(CompleteProof)
    case incomplete(PartialReason)

    // No case-only `isComplete`: completeness is meaningful only against the
    // payload it certifies, so it is checked exclusively by
    // `MIDIRegionNoteSnapshot.complete` (which recomputes the sealed binding). A
    // verdict-only boolean would bypass that binding and is deliberately absent.
    var partialReason: PartialReason? {
        if case let .incomplete(reason) = self { return reason }
        return nil
    }
}

struct CompleteProof: Equatable, Sendable {
    /// Binds this completeness proof to the exact notes+PPQ it certifies, so it
    /// cannot be re-paired with a foreign note payload.
    let contentBinding: String
    fileprivate init(contentBinding: String) { self.contentBinding = contentBinding }

    #if FAULT_TEST_SEAM
    /// Test-only mint. Compiled solely under `FAULT_TEST_SEAM`; a
    /// release binary has no path to this. A test seam, not a security boundary.
    static func makeForTesting(contentBinding: String) -> CompleteProof {
        CompleteProof(contentBinding: contentBinding)
    }
    #endif
}

// MARK: - Assessment

/// Pure assessment: interpret the evidence and produce a snapshot whose note
/// completeness is `.complete` only if every completeness predicate holds. On any failure
/// the snapshot is incomplete with an empty note list (never notes with
/// unproven ticks — a zero-duration note would canonicalize away and could
/// masquerade as a proven-empty region).
func assessReadback(_ evidence: EventListReadbackEvidence) -> MIDIRegionNoteSnapshot {
    let outcome = evaluate(evidence)
    // Identity the proof certifies. Computed once and used for BOTH the binding
    // and the snapshot's stored fields, so `complete`'s recomputation always
    // matches a genuine mint but never a proof transplanted onto a foreign
    // envelope.
    let region = evidence.requestedRegion
    let epoch = evidence.projectEpochAfter
    let provenance: MIDIReadbackProvenance = .eventListAX
    let pipelineID = MIDIRegionNoteSnapshot.eventListConversionID
    let verdict: CompletenessVerdict
    let notes: [MIDINoteEvent]
    switch outcome {
    case let .complete(parsedNotes):
        verdict = .complete(CompleteProof(
            contentBinding: midiSnapshotCompletenessBinding(
                regionReference: region,
                projectEpoch: epoch,
                provenance: provenance,
                conversionPipelineID: pipelineID,
                notes: parsedNotes,
                ppq: evidence.ppq
            )
        ))
        notes = parsedNotes
    case let .incomplete(reason):
        verdict = .incomplete(reason)
        notes = []
    }
    return MIDIRegionNoteSnapshot(
        regionReference: region,
        projectEpoch: epoch,
        noteCompleteness: verdict,
        provenance: provenance,
        ppq: evidence.ppq,
        notes: notes,
        tempoMap: [],
        timeSignatures: [],
        conversionPipelineID: pipelineID
    )
}

private enum AssessmentOutcome {
    case complete([MIDINoteEvent])
    case incomplete(PartialReason)
}

private func evaluate(_ e: EventListReadbackEvidence) -> AssessmentOutcome {
    // --- Common predicates (both notes-bearing and proven-empty) ---

    // Region identity: the proof must bind the SAME query, then its resolved
    // identity must field-match the independently observed identity.
    let resolved = e.resolvedIdentity.identity
    guard e.resolvedIdentity.boundRegion == e.requestedRegion,
          resolved.ordinal >= 0,
          e.requestedRegion.regionIndex == nil || e.requestedRegion.regionIndex == resolved.ordinal else {
        return .incomplete(.unboundIdentity)
    }
    guard let observed = e.observedRegion.identity,
          observed.ordinal == resolved.ordinal, observed.startTick == resolved.startTick,
          // Match the collector's exact path check even for canonically equivalent names.
          observed.name.utf8.elementsEqual(resolved.name.utf8) else {
        return .incomplete(.wrongRegion)
    }

    guard let origin = observed.startTick else { return .incomplete(.timingUnproven) }
    guard e.ppq > 0 else {
        return .incomplete(.invalidPPQ)
    }

    switch filterCompleteness(e.filter) {
    case .incomplete:
        return .incomplete(.filterEvidenceIncomplete)
    case .filtered:
        return .incomplete(.filterNotAllNotes)
    case .allNotesVisible:
        break
    }
    guard e.itemCount.semanticsProof.isAllEventsInRegion else {
        return .incomplete(.countIndependenceUnproven)
    }
    guard e.projectEpochBefore == e.projectEpochAfter else {
        return .incomplete(.epochChanged)
    }
    // Before the harvest is judged: a reading that cannot name its build cannot be compared with
    // the reading that established this AX shape, so nothing downstream can be trusted to still
    // apply. Placed beside the epoch guard because both ask the same kind of question — is this
    // reading about the thing the proof was taken on.
    guard e.logicBuild.isObserved else {
        return .incomplete(.logicBuildUnreadable)
    }
    guard harvestKeysContiguous(e.harvest) else {
        return .incomplete(.harvestNotContiguous)
    }
    if firstUnstableKey(e.harvest) != nil {
        return .incomplete(.harvestContentUnstable)
    }
    guard e.harvest.exhaustion.isProven else {
        return .incomplete(.harvestNotExhaustive)
    }

    // Empty snapshots can drive a diff against a populated region, so
    // both sides must establish their timing basis before comparison.
    guard let conversion = e.timing.conversion(for: e.ppq) else {
        return .incomplete(.timingUnproven)
    }

    // --- Branch: notes-bearing vs proven-empty ---
    if e.harvest.passA.isEmpty {
        // Proven-empty branch: full column identity (so the columns are proven
        // identifiable, not a degenerate empty proof) + parsed count == 0.
        guard let roles = e.columnBinding.headerRoles,
              fieldColumnsPresentAndDistinct(roles) else {
            return .incomplete(.emptyNotProven)
        }
        guard let count = parseCount(e.itemCount.rawCountText), count == 0 else {
            return .incomplete(.emptyNotProven)
        }
        return .complete([])
    }

    // Notes-bearing branch.
    guard let roles = e.columnBinding.headerRoles, let calibration = e.calibration else {
        return .incomplete(.columnUnresolved)
    }
    // Pitch uses AXValue and velocity uses AXValueDescription. Equal numbers
    // are safe only if each attribute uniquely identifies its own bound column.
    let unique = columnsUniquelyResolve(roles: roles, calibration: calibration, rows: Array(e.harvest.passA.values))
    guard calibration.pitch != calibration.velocity || unique,
          Int64(exactly: calibration.pitch) != calibration.startTickValue,
          Int64(exactly: calibration.velocity) != calibration.startTickValue else {
        return .incomplete(.calibrationNotDistinct)
    }
    guard unique else {
        return .incomplete(.columnUnresolved)
    }

    // Parse every row; any failure fails the whole scan.
    var parsed: [MIDINoteEvent] = []
    for key in e.harvest.orderedRowKeys {
        guard let row = e.harvest.passA[key] else {
            return .incomplete(.harvestNotContiguous)
        }
        switch parseNote(row: row, roles: roles, regionStartTick: origin, conversion: conversion) {
        case let .some(note):
            parsed.append(note)
        case .none:
            return .incomplete(.rowParseFailed(key))
        }
    }

    // Count oracle: derived note count must equal the independent AX count.
    guard let count = parseCount(e.itemCount.rawCountText), count == parsed.count else {
        return .incomplete(.countMismatch)
    }

    return .complete(parsed)
}

// MARK: - Pure helpers

private enum FilterAssessment {
    /// The control set is not a complete, unambiguous observation.
    case incomplete
    /// A scoping filter is active (or note events are hidden).
    case filtered
    /// All note events visible, no scoping filter active.
    case allNotesVisible
}

/// Assess filter state against the KNOWN complete control set. Fail-closed on an
/// incomplete observation: every `FilterControlID` must appear exactly once and
/// no unrecognized control ids are allowed, so an omitted (thus unseen) scope
/// control cannot be silently treated as "off". Derived purely from the raw
/// checkbox states — never a caller-supplied boolean.
private func filterCompleteness(_ filter: FilterEvidence) -> FilterAssessment {
    var seen: [FilterControlID: Bool] = [:]
    for box in filter.checkboxes {
        guard let control = FilterControlID(rawValue: box.id) else { return .incomplete }
        if seen[control] != nil { return .incomplete }
        seen[control] = box.checked
    }
    for control in FilterControlID.allCases where seen[control] == nil {
        return .incomplete
    }
    // #495 — only `Notes` governs whether note events are shown. The other seven
    // control event classes that are not notes, so their state cannot hide a note and
    // must not be read as a scoping filter. They are still REQUIRED to be observed:
    // a collector that cannot see the whole control set has not established that the
    // one control it does care about is the only one that matters.
    guard seen[.noteEvents] == true else { return .filtered }
    return .allNotesVisible
}

private func harvestKeysContiguous(_ harvest: RowHarvest) -> Bool {
    let keys = harvest.orderedRowKeys
    let keySet = Set(keys)
    guard keySet.count == keys.count else { return false }
    guard keySet == Set(harvest.passA.keys), keySet == Set(harvest.passB.keys) else { return false }
    guard keys == keys.sorted() else { return false }
    // The span must be anchored at the table's first row (index 0), so a
    // contiguous MID-window cannot pass as the full table.
    if let first = keys.first, first.index != 0 { return false }
    for i in 1..<max(keys.count, 1) where keys.count > 1 {
        if keys[i].index != keys[i - 1].index + 1 { return false }
    }
    return true
}

/// Returns the first key whose two harvested passes disagree (canonical digest =
/// structural equality), or nil if every row is stable.
private func firstUnstableKey(_ harvest: RowHarvest) -> RowKey? {
    for key in harvest.orderedRowKeys {
        if harvest.passA[key] != harvest.passB[key] { return key }
    }
    return nil
}

/// All five note-field columns must be present and bound to distinct columns.
private func fieldColumnsPresentAndDistinct(_ roles: [ColumnRole: AXColumnID]) -> Bool {
    guard let pitchCol = roles[.pitch],
          let velCol = roles[.velocity],
          let posCol = roles[.position],
          let chCol = roles[.channel],
          let lenCol = roles[.length] else { return false }
    return Set([pitchCol, velCol, posCol, chCol, lenCol]).count == 5
}

private func columnsUniquelyResolve(
    roles: [ColumnRole: AXColumnID],
    calibration: CalibrationTriple,
    rows: [RawEventRow]
) -> Bool {
    // Every note field must be bound to a DISTINCT column (no role may alias
    // another — e.g. length aliased to position would yield systematically wrong
    // durations while still "resolving").
    guard fieldColumnsPresentAndDistinct(roles),
          let pitchCol = roles[.pitch],
          let velCol = roles[.velocity],
          let posCol = roles[.position] else { return false }
    // Each calibration value must resolve to exactly one column across the rows.
    func uniqueColumn(matching: (RawCell) -> Bool) -> AXColumnID? {
        var found: Set<AXColumnID> = []
        for row in rows {
            for (col, cell) in row where matching(cell) {
                found.insert(col)
            }
        }
        return found.count == 1 ? found.first : nil
    }
    let pitchResolved = uniqueColumn { $0.sliderValue == calibration.pitch }
    let velResolved = uniqueColumn { $0.valueDescription.flatMap(Double.init) == calibration.velocity }
    let startResolved = uniqueColumn { cell in
        let first = cell.displayedGroup?.first
            ?? cell.groupSliderValues?.first.flatMap { Int64(exactly: $0) }
        return first == calibration.startTickValue
    }
    return pitchResolved == pitchCol && velResolved == velCol && startResolved == posCol
}

/// Parse a single row into a note. Pitch is the raw slider integer (locale
/// independent); velocity is parsed from the value description string; position
/// and length are bar:beat:div:tick slider groups converted to region-relative
/// ticks. Any out-of-range / non-numeric field fails (returns nil).
private func parseNote(
    row: RawEventRow,
    roles: [ColumnRole: AXColumnID],
    regionStartTick: Int64,
    conversion: EventTimeConversion
) -> MIDINoteEvent? {
    // Cell-shape XOR: a cell carries EXACTLY the numeric shape its role family
    // uses — scalar roles (pitch/velocity/channel) a `sliderValue` and NO group;
    // group roles (position/length) a timing group and NO scalar. A cell
    // exposing both shapes is structurally ambiguous; rejecting it stops a
    // dual-populated cell from satisfying a swapped role with the wrong value
    // (channel and length are not calibration-pinned, so without this a
    // dual-populated channel↔length swap would parse silently to wrong data).
    // `valueDescription` is orthogonal (velocity reads it) and not constrained.

    // Pitch is the raw slider value: it must be a finite, exact integer in range
    // (a fractional, non-finite, or overflowing value fails rather than rounding
    // or trapping in the Double→Int conversion).
    guard let pitchCol = roles[.pitch], let pitchCell = row[pitchCol],
          pitchCell.groupSliderValues == nil,
          let pitchRaw = pitchCell.sliderValue,
          let pitchInt = exactIntInRange(pitchRaw, 0...127) else { return nil }

    // A displayed timing group is still a group when it cannot be bridged
    // exactly to Double. Its description alone cannot establish velocity.
    guard let velCol = roles[.velocity], let velCell = row[velCol],
          velCell.displayedGroup == nil, velCell.groupSliderValues == nil,
          let velString = velCell.valueDescription,
          let velInt = Int(velString), (1...127).contains(velInt) else { return nil }

    // Channel is required, never invented: a missing channel column or value
    // fails the row (fail-closed) rather than defaulting to a guessed channel.
    guard let chCol = roles[.channel], let chCell = row[chCol],
          chCell.groupSliderValues == nil, let chRaw = chCell.sliderValue,
          let channelInt = exactIntInRange(chRaw, 1...16) else { return nil }

    guard let posCol = roles[.position], let posCell = row[posCol],
          posCell.sliderValue == nil,
          let start = conversion.ticks(posCell, position: true) else { return nil }
    guard let lenCol = roles[.length], let lenCell = row[lenCol],
          lenCell.sliderValue == nil,
          let duration = conversion.ticks(lenCell, position: false) else { return nil }

    // Subtracting a positive region origin can hide an overflowing project end.
    guard duration > 0, !start.addingReportingOverflow(duration).overflow else { return nil }
    let (relativeStart, overflow) = start.subtractingReportingOverflow(regionStartTick)
    guard !overflow, relativeStart >= 0,
          !relativeStart.addingReportingOverflow(duration).overflow else { return nil }

    return MIDINoteEvent(
        pitch: UInt8(pitchInt),
        startTicks: relativeStart,
        durationTicks: duration,
        velocity: UInt8(velInt),
        channel: UInt8(channelInt)
    )
}

/// A finite, exact (non-fractional) integer within `range`. Rejects NaN/inf and
/// values outside the range's Double bounds before any Int conversion, so the
/// Double→Int conversion can never trap.
private func exactIntInRange(_ raw: Double, _ range: ClosedRange<Int>) -> Int? {
    guard raw.isFinite, raw == raw.rounded() else { return nil }
    guard raw >= Double(range.lowerBound), raw <= Double(range.upperBound) else { return nil }
    let value = Int(raw)
    return range.contains(value) ? value : nil
}

extension EventTimeConversion {
    func ticks(_ cell: RawCell, position: Bool) -> Int64? {
        switch self {
        case let .fixedMeter(beats, divisions, ticks):
            // Positions start at 1 1 1 1. Lengths count elapsed units from zero.
            guard let fields = cell.displayedGroup, fields.count == 4 else { return nil }
            let base: Int64 = position ? 1 : 0
            guard fields.allSatisfy({ $0 >= base }) else { return nil }
            var total = fields[0] - base
            for (field, radix) in zip(fields.dropFirst(), [beats, divisions, ticks]) {
                let digit = field - base
                let (scaled, overflow) = total.multipliedReportingOverflow(by: radix)
                let (sum, carry) = scaled.addingReportingOverflow(digit)
                guard digit < radix, !overflow, !carry else { return nil }
                total = sum
            }
            return total
        case .emptyRegion: return nil
        case .tickContributions:
            return syntheticTicks(cell)
        }
    }
}

private func syntheticTicks(_ cell: RawCell) -> Int64? {
    let fields: [Int64]
    if let displayed = cell.displayedGroup {
        fields = displayed
    } else {
        // Legacy floating-point observations cannot establish precision
        // beyond 2^53. Never round a fractional contribution.
        guard let values = cell.groupSliderValues, values.count == 4,
              values.allSatisfy({ abs($0) <= 9_007_199_254_740_992 }) else { return nil }
        fields = values.compactMap { Int64(exactly: $0) }
    }
    guard fields.count == 4 else { return nil }
    var total: Int64 = 0
    for field in fields {
        let (next, overflow) = total.addingReportingOverflow(field)
        guard !overflow else { return nil }
        total = next
    }
    return total
}

private func parseCount(_ text: String) -> Int? {
    // The independent count can include comma grouping or an attached
    // counter word. As in the marker list, the count witness establishes
    // the unit. Parse only the number and reject any competing digits.
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let token = trimmed.prefix { ($0.isASCII && $0.isNumber) || $0 == "," }
    let rest = trimmed[token.endIndex...]
    let counter = rest.prefix { !$0.isASCII && $0.isLetter }
    let suffix = rest[counter.endIndex...]
    guard !token.isEmpty,
          suffix.isEmpty || suffix.first?.isWhitespace == true,
          !rest.contains(where: \.isNumber) else { return nil }

    let groups = token.split(separator: ",", omittingEmptySubsequences: false)
    guard groups.count > 1 else { return Int(token) }
    guard (1...3).contains(groups[0].count), groups[0].first != "0",
          groups.dropFirst().allSatisfy({ $0.count == 3 }) else { return nil }
    return Int(groups.joined())
}

private extension ColumnBinding {
    var headerRoles: [ColumnRole: AXColumnID]? {
        if case let .headerIdentity(proof) = self { return proof.roles }
        return nil
    }
}

/// A saved placement supplies the origin, never the returned events. Validate
/// the display grid against every occurrence, including identical overlaps.
/// Restrict this conversion to a single, explicit 4/4 meter.
struct SavedEventTiming: Sendable {
    static let roles: [ColumnRole: AXColumnID] = [
        .position: .init(id: AXLocalePolicy.eventListColumnPosition.canonical),
        .length: .init(id: AXLocalePolicy.eventListColumnLengthInfo.canonical),
        .pitch: .init(id: AXLocalePolicy.eventListColumnNumber.canonical),
        .velocity: .init(id: AXLocalePolicy.eventListColumnValue.canonical),
        .channel: .init(id: AXLocalePolicy.eventListColumnChannel.canonical)
    ]
    let divisions: Int64?
    let calibration: CalibrationTriple?
    var conversion: EventTimeConversion {
        guard let divisions else { return .emptyRegion }
        return .fixedMeter(beats: 4, divisions: divisions, ticks: Int64(LogicProjectData.Regions.ppq) / divisions)
    }

    static func eventCountMatches(_ text: String, total: Int, locale: String) -> Bool {
        #if DEBUG
        LanguageTrace.parses("eventCount", text)
        #endif
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = value.prefix { ($0.isASCII && $0.isNumber) || $0 == "," }
        guard !digits.isEmpty, parseCount(value) == total else { return false }
        return AXLocalePolicy.countsEvents(value.dropFirst(digits.count), locale: locale, total: total)
    }

    // L and M describe editing flags. Their absence is reported separately
    // and must never stand for an unset flag or a missing note field.
    static let flagColumns = [AXLocalePolicy.eventListColumnL.canonical, AXLocalePolicy.eventListColumnM.canonical]
    private static let noteColumns = Set(roles.values.map(\.id)).union([AXLocalePolicy.eventListColumnStatus.canonical])

    static func hasNoteColumns(_ keys: Set<String>) -> Bool {
        keys.subtracting(flagColumns) == noteColumns
    }

    static func canCalibrate(_ rows: [RawEventRow], index: Int, after: MIDINoteEvent) -> Bool {
        guard rows.indices.contains(index), let pitch = roles[.pitch], let velocity = roles[.velocity] else { return false }
        var projected = rows
        projected[index][pitch] = RawCell(sliderValue: Double(after.pitch))
        projected[index][velocity] = RawCell(valueDescription: String(after.velocity))
        guard let triple = calibrationForRows(projected) else { return false }
        return columnsUniquelyResolve(roles: roles, calibration: triple, rows: projected)
    }

    private static func calibrationForRows(_ rows: [RawEventRow]) -> CalibrationTriple? {
        let lengthBars = Set(rows.compactMap { $0[.init(id: AXLocalePolicy.eventListColumnLengthInfo.canonical)]?.displayedGroup?.first })
        var calibration: CalibrationTriple?
        for row in rows {
            guard let bar = row[.init(id: AXLocalePolicy.eventListColumnPosition.canonical)]?.displayedGroup?.first,
                  let pitch = row[.init(id: AXLocalePolicy.eventListColumnNumber.canonical)]?.sliderValue,
                  let velocity = row[.init(id: AXLocalePolicy.eventListColumnValue.canonical)]?.valueDescription.flatMap(Double.init),
                  pitch > 16, Int64(exactly: pitch) != bar,
                  Int64(exactly: velocity) != bar, !lengthBars.contains(bar) else { continue }
            calibration = .init(pitch: pitch, velocity: velocity, startTickValue: bar)
            if pitch != velocity { break }
        }
        return calibration
    }

    static func resolve(_ rows: [RawEventRow], notes: [LogicProjectData.Note], origin: Int64,
                        locale: String) -> Self? {
        let ppq = LogicProjectData.Regions.ppq
        #if DEBUG
        for row in rows {
            let status = row[.init(id: AXLocalePolicy.eventListColumnStatus.canonical)]?.valueDescription
            LanguageTrace.parses("eventListNoteStatus", status ?? "")
        }
        #endif
        guard origin >= 0,
              let noteStatus = AXLocalePolicy.eventListNoteStatus(locale: locale),
              rows.allSatisfy({ row in
                  hasNoteColumns(Set(row.keys.map(\.id))) && row[.init(id: AXLocalePolicy.eventListColumnStatus.canonical)]?.valueDescription
                      == noteStatus
              }) else { return nil }
        if rows.isEmpty {
            return notes.isEmpty ? Self(divisions: nil, calibration: nil) : nil
        }
        let saved = notes.compactMap { note -> MIDINoteEvent? in
            guard note.tick >= LogicProjectData.Regions.barOne, note.length >= 0,
                  note.velocity == 0 || note.length > 0,
                  (0...127).contains(note.pitch), (0...127).contains(note.velocity),
                  (1...16).contains(note.channel) else { return nil }
            return .init(pitch: UInt8(note.pitch), startTicks: Int64(note.tick - LogicProjectData.Regions.barOne),
                         durationTicks: Int64(note.length), velocity: UInt8(note.velocity), channel: UInt8(note.channel))
        }
        guard saved.count == notes.count else { return nil }
        let ordered = comparisonNotes(saved, ppq: ppq)
        guard ordered.count == rows.count else { return nil }
        let calibration = Self.calibrationForRows(rows)
        guard let calibration else { return nil }
        var match: Self?
        for divisor in 1...ppq where ppq.isMultiple(of: divisor) {
            guard !Task.isCancelled else { return nil }
            let candidate = Self(divisions: Int64(divisor), calibration: calibration)
            var parsed = [MIDINoteEvent]()
            for row in rows {
                guard let note = parseNote(row: row, roles: roles, regionStartTick: origin,
                                           conversion: candidate.conversion) else { break }
                parsed.append(note)
            }
            guard parsed.count == rows.count, comparisonNotes(parsed, ppq: ppq) == ordered else { continue }
            guard match == nil else { return nil }
            match = candidate
        }
        return match
    }
}
