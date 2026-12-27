import CryptoKit
import Foundation

/// Brackets the release-reachable, observation-only Event List probe with two complete reads of
/// the exact selected-region set. Only the provider can upgrade the raw observation.
enum SelectedRegionEventListReader {
    struct RegionIdentity: Equatable, Sendable {
        let name: String
        let trackIndex: Int
        let startBar: Int
        let endBar: Int
        let kind: String

        // Match the Event List path's byte-exact name check on every renewal.
        // Swift String equality would hide a change in Unicode normalization.
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.name.utf8.elementsEqual(rhs.name.utf8)
                && lhs.trackIndex == rhs.trackIndex
                && lhs.startBar == rhs.startBar && lhs.endBar == rhs.endBar
                && lhs.kind == rhs.kind
        }
    }

    struct SelectionObservation: Equatable, Sendable {
        let scopeComplete: Bool
        let selected: [RegionIdentity]
    }

    enum PartialReason: String, Equatable, Sendable {
        case identityTimingAndTraversalUnproven = "identity_timing_and_traversal_unproven"
    }

    struct CanonicalRead: Equatable, Sendable {
        let snapshot: MIDIRegionNoteSnapshot
        let origin: Int64
        let divisions: Int64?
        let version: String
        let build: String
        let locale: String
    }

    struct PartialRead: Equatable, Sendable {
        var soleSelectedIndex: Int?
        var canonical: CanonicalRead?
        var canonicalUnavailable: String?
        var candidate: CanonicalRead?
        var reusable = false
        var comparison: RegionMatchVerdict?
        /// A raw observation is distinct from a resolved region with known canonical timing.
        var binding: RegistryResolvedIdentityProof?
        let selectedRegionObservation: RegionIdentity
        let rawRows: [RawEventRow]
        let liveHeaderTitles: [String]
        let rawItemCountText: String
        let rawRegionPath: String
        let observedRowsContentStable: Bool
        var canonicalNotesComplete: Bool {
            guard let canonical, let binding, observedRowsContentStable, rowSelectionRestored,
                  canonical.snapshot.complete, canonical.snapshot.regionReference == binding.boundRegion,
                  canonical.snapshot.notes.count == rawRows.count,
                  binding.identity.name.utf8.elementsEqual(rawRegionPath.utf8),
                  selectedRegionObservation.name.utf8.elementsEqual(rawRegionPath.utf8),
                  binding.identity.startTick == canonical.origin else { return false }
            return true
        }
        let partialReason: PartialReason
        let writeAttempted: Bool
        let rowSelectionWriteAttempted: Bool
        let rowSelectionRestored: Bool
        let visibleRowsAfterRead: EventListReadbackCollector.VisibleRowsAfterRead

        init(
            selectedRegionObservation: RegionIdentity,
            rawRows: [RawEventRow],
            liveHeaderTitles: [String],
            rawItemCountText: String,
            rawRegionPath: String,
            observedRowsContentStable: Bool,
            canonicalNotesComplete _: Bool,
            partialReason: PartialReason,
            writeAttempted: Bool,
            rowSelectionWriteAttempted: Bool? = nil,
            rowSelectionRestored: Bool? = nil,
            visibleRowsAfterRead: EventListReadbackCollector.VisibleRowsAfterRead = .unknown
        ) {
            self.selectedRegionObservation = selectedRegionObservation
            self.rawRows = rawRows
            self.liveHeaderTitles = liveHeaderTitles
            self.rawItemCountText = rawItemCountText
            self.rawRegionPath = rawRegionPath
            self.observedRowsContentStable = observedRowsContentStable
            self.partialReason = partialReason
            self.writeAttempted = writeAttempted
            self.rowSelectionWriteAttempted = rowSelectionWriteAttempted ?? writeAttempted
            self.rowSelectionRestored = rowSelectionRestored ?? !writeAttempted
            self.visibleRowsAfterRead = visibleRowsAfterRead
        }
    }

    enum SelectionEvidence: String, Sendable {
        case headers = "The Arrange track headers could not be read."
        case stackState = "Check the track stack disclosures. Their expanded state could not be read."
        case regionKind = "The selected region’s kind is unknown. Show its track in the Mixer and check that the track name is unique."
        case regionDetails = "Logic did not expose the details needed to identify every Arrange region."
    }

    enum Refusal: Error, Equatable, Sendable {
        case staleReference
        case selectionUnreadable
        case selectionScopeIncomplete
        case selectionGap(SavedTrackRail.Gap)
        case selectionEvidence(SelectionEvidence)
        /// The whole arrangement was read, and no region in it reads as selected. Only a COMPLETE,
        /// readable scope with zero selected regions says this; an unreadable or partial read
        /// never does.
        case noRegionSelected
        case selectedRegionCount(Int)
        case selectionChanged
        case regionBindingUnavailable
        case eventListContextChanged
        case noteEventsHidden
        case eventListFiltersIncomplete
        case eventListColumnsUnavailable
        case eventListAtRegionLevel
        case eventListTabNotSelected
        case eventRowsChanged
        case eventListObservationUnavailable
    }

    struct ReadAttemptFailure: Error {
        let refusal: Refusal
        let rowSelectionWriteAttempted: Bool
        let rowSelectionRestored: Bool
        var visibleRowsAfterRead: EventListReadbackCollector.VisibleRowsAfterRead = .unknown
    }

    static func readProduction(
        runtime: AXLogicProElements.Runtime = .production
    ) throws -> PartialRead {
        let observation = try SelectedMIDIRegion.read(runtime: runtime)
        var result = observation.read
        result.binding = observation.binding
        return result
    }

    static func collect(
        target: SelectedMIDIRegion?, runtime: AXLogicProElements.Runtime
    ) -> EventListReadbackCollector.PartialProbeAttempt {
        EventListReadbackCollector.observeHarvestedNoteTable(runtime: runtime, target: target)
    }

    static func read(
        selection: () throws -> SelectionObservation,
        collect: () throws -> EventListReadbackCollector.ProbeObservation
    ) throws -> PartialRead {
        let before = try selection()
        guard before.scopeComplete else { throw Refusal.selectionScopeIncomplete }
        if before.selected.isEmpty { throw Refusal.noRegionSelected }
        guard before.selected.count == 1, let region = before.selected.first else {
            throw Refusal.selectedRegionCount(before.selected.count)
        }

        let observation = try collect()

        let after = try selection()
        guard after.scopeComplete else { throw Refusal.selectionScopeIncomplete }
        guard after.selected == [region] else { throw Refusal.selectionChanged }
        guard observation.rows == observation.verificationRows else {
            throw Refusal.eventRowsChanged
        }

        return PartialRead(
            selectedRegionObservation: region,
            rawRows: observation.rows,
            liveHeaderTitles: observation.liveHeaderTitles,
            rawItemCountText: observation.rawItemCountText,
            rawRegionPath: observation.rawRegionPath,
            observedRowsContentStable: true,
            canonicalNotesComplete: false,
            partialReason: .identityTimingAndTraversalUnproven,
            writeAttempted: false,
            rowSelectionWriteAttempted: false,
            rowSelectionRestored: true
        )
    }

    /// Production partial read. The Arrange selection is read after the collection attempt even
    /// when Event List harvesting failed, so selection drift cannot be hidden by the earlier error.
    static func read(
        selection: () throws -> SelectionObservation,
        collectAttempt: () -> EventListReadbackCollector.PartialProbeAttempt
    ) throws -> PartialRead {
        let before = try selection()
        guard before.scopeComplete else { throw Refusal.selectionScopeIncomplete }
        if before.selected.isEmpty { throw Refusal.noRegionSelected }
        guard before.selected.count == 1, let region = before.selected.first else {
            throw Refusal.selectedRegionCount(before.selected.count)
        }

        let attempt = collectAttempt()
        let after: SelectionObservation
        do {
            after = try selection()
        } catch {
            throw ReadAttemptFailure(
                refusal: (error as? Refusal) ?? .selectionUnreadable,
                rowSelectionWriteAttempted: attempt.rowSelectionWriteAttempted,
                rowSelectionRestored: attempt.rowSelectionRestored
            )
        }
        guard after.scopeComplete else {
            throw ReadAttemptFailure(
                refusal: .selectionScopeIncomplete,
                rowSelectionWriteAttempted: attempt.rowSelectionWriteAttempted,
                rowSelectionRestored: attempt.rowSelectionRestored
            )
        }
        guard after.selected == [region] else {
            throw ReadAttemptFailure(
                refusal: .selectionChanged,
                rowSelectionWriteAttempted: attempt.rowSelectionWriteAttempted,
                rowSelectionRestored: attempt.rowSelectionRestored
            )
        }

        // Only report the measured viewport after confirming the same Arrange selection.
        func failedHarvest(_ refusal: Refusal) -> ReadAttemptFailure {
            ReadAttemptFailure(
                refusal: refusal,
                rowSelectionWriteAttempted: attempt.rowSelectionWriteAttempted,
                rowSelectionRestored: attempt.rowSelectionRestored,
                visibleRowsAfterRead: attempt.visibleRowsAfterRead
            )
        }

        let observation: EventListReadbackCollector.ProbeObservation
        do {
            observation = try attempt.result.get()
        } catch EventListReadbackCollector.WindowStitchRefusal.overlapChanged,
                EventListReadbackCollector.WindowStitchRefusal.passDrift {
            throw failedHarvest(.eventRowsChanged)
        } catch EventListProbeRefusal.eventTabNotSelected {
            throw failedHarvest(.eventListTabNotSelected)
        } catch EventListReadbackCollectorError.paneAtRegionLevel {
            throw failedHarvest(.eventListAtRegionLevel)
        } catch EventListReadbackCollectorError.headerUnavailable,
                EventListReadbackCollectorError.headerSortButtonsUnavailable,
                EventListReadbackCollectorError.headerMismatch {
            throw failedHarvest(.eventListColumnsUnavailable)
        } catch EventListReadbackCollectorError.filterEvidenceIncomplete {
            throw failedHarvest(.eventListFiltersIncomplete)
        } catch EventListReadbackCollectorError.noteEventsHidden {
            throw failedHarvest(.noteEventsHidden)
        } catch EventListReadbackCollectorError.contextChanged {
            throw failedHarvest(.eventListContextChanged)
        } catch {
            throw failedHarvest(.eventListObservationUnavailable)
        }
        guard observation.rows == observation.verificationRows else {
            throw failedHarvest(.eventRowsChanged)
        }

        return PartialRead(
            selectedRegionObservation: region,
            rawRows: observation.rows,
            liveHeaderTitles: observation.liveHeaderTitles,
            rawItemCountText: observation.rawItemCountText,
            rawRegionPath: observation.rawRegionPath,
            observedRowsContentStable: true,
            canonicalNotesComplete: false,
            partialReason: .identityTimingAndTraversalUnproven,
            writeAttempted: attempt.rowSelectionWriteAttempted,
            rowSelectionWriteAttempted: attempt.rowSelectionWriteAttempted,
            rowSelectionRestored: attempt.rowSelectionRestored,
            visibleRowsAfterRead: attempt.visibleRowsAfterRead
        )
    }

    static func responseJSON(_ result: PartialRead) -> String {
        let rows = result.rawRows.map { row in
            row.reduce(into: [String: Any]()) { output, entry in
                var cell: [String: Any] = [:]
                if let value = entry.value.sliderValue { cell["slider_value"] = value }
                if let description = entry.value.valueDescription {
                    cell["value_description"] = description
                }
                if let values = entry.value.reportedGroupValues {
                    cell["group_slider_values"] = values
                }
                output[entry.key.id] = cell
            }
        }
        var response: [String: Any] = [
            "success": true,
            "verified": false,
            "state": "B",
            "reason": result.partialReason.rawValue,
            "scope": "selected_region_and_unbound_event_list_observation",
            "selected_region_observation": [
                "name": result.selectedRegionObservation.name,
                "track_index": result.selectedRegionObservation.trackIndex,
                "start_bar": result.selectedRegionObservation.startBar,
                "end_bar": result.selectedRegionObservation.endBar,
                "kind": result.selectedRegionObservation.kind,
            ],
            "raw_rows": rows,
            "live_header_titles": result.liveHeaderTitles,
            "event_list_item_count_text": result.rawItemCountText,
            "event_list_region_path": result.rawRegionPath,
            "observed_rows_content_stable": result.observedRowsContentStable,
            "event_list_owner_proven": false,
            "canonical_notes_complete": result.canonicalNotesComplete,
            "write_attempted": result.writeAttempted,
            "row_selection_write_attempted": result.rowSelectionWriteAttempted,
            "row_selection_restored": result.rowSelectionRestored,
            "visible_rows_after_read": result.visibleRowsAfterRead.rawValue,
        ]
        let flags = [AXLocalePolicy.eventListColumnL.canonical, AXLocalePolicy.eventListColumnM.canonical]
        let unavailable = rows.enumerated().compactMap { index, row -> [String: Any]? in
            let columns = flags.filter { row[$0] == nil }
            return columns.isEmpty ? nil : ["row_index": index, "columns": columns]
        }
        if !unavailable.isEmpty { response["unavailable_event_flags"] = unavailable }
        if let reason = result.canonicalUnavailable, !result.canonicalNotesComplete {
            response["canonical_notes_unavailable"] = reason
        }
        if let binding = result.binding {
            response["scope"] = "selected_region_event_list_observation"
            response["reason"] = "timing_and_traversal_unproven"
            response["event_list_owner_proven"] = true
            response["region_ref"] = binding.boundRegion.targetRef.rawValue
            response["region_ref_scope"] = result.reusable ? "session_project" : "observation_only"
        }
        // The qualification probe compares a fingerprint against its own fixture.
        // Unqualified observations never publish canonical notes or a verified result.
        if let candidate = result.candidate {
            let lines = candidate.snapshot.notes.map { note in
                "\(note.startTicks),\(note.durationTicks),\(note.pitch),\(note.velocity),\(note.channel)"
            }.sorted().joined(separator: ";")
            let data = Data("\(candidate.snapshot.ppq)|\(candidate.origin)|\(lines)".utf8)
            response["qualification_hint"] = "Unmeasured Event List build. Incorrect note timing could change the wrong notes. Run probe_302.py --qualify on Desktop in en-US and ko-KR."
            response["qualification_sha256"] = Data(SHA256.hash(data: data)).base64EncodedString()
            response["logic_version"] = candidate.version
            response["logic_build"] = candidate.build
            response["logic_ui_locale"] = candidate.locale
        }
        if let comparison = result.comparison {
            guard result.canonicalNotesComplete || result.candidate != nil else {
                response["sequence_comparison"] = "incomplete_cannot_verify"
                return HonestContract.jsonString(response)
            }
            let field = result.candidate == nil ? "sequence_comparison" : "qualification_comparison"
            switch comparison {
            case .match: response[field] = "match"
            case .mismatch: response[field] = "sequence_mismatch"
            case .incompleteCannotVerify: response[field] = "incomplete_cannot_verify"
            }
        }
        if let canonical = result.canonical, result.canonicalNotesComplete {
            response["reason"] = "complete_note_observation"
            response["ppq"] = canonical.snapshot.ppq
            response["origin_ticks_from_bar_one"] = canonical.origin
            response["meter"] = "4/4"
            if let divisions = canonical.divisions { response["divisions_per_beat"] = divisions }
            response["logic_version"] = canonical.version
            response["logic_build"] = canonical.build
            response["logic_ui_locale"] = canonical.locale
            response["notes"] = canonical.snapshot.notes.map { note -> [String: Any] in
                ["pitch": note.pitch, "velocity": note.velocity, "channel": note.channel,
                 "start_ticks": note.startTicks, "duration_ticks": note.durationTicks]
            }
        }
        return HonestContract.jsonString(response)
    }

    static func refusalJSON(_ error: Error) -> String {
        let attemptFailure = error as? ReadAttemptFailure
        let reportedError: Error = attemptFailure?.refusal ?? error
        let reason: String
        switch reportedError {
        case let failure as SelectedMIDIRegion.ReferenceFailure:
            reason = failure.rawValue
        case Refusal.staleReference:
            reason = "stale_region_ref"
        case Refusal.selectionUnreadable:
            reason = "selection_unreadable"
        case Refusal.selectionScopeIncomplete, Refusal.selectionGap, Refusal.selectionEvidence:
            reason = "selection_scope_incomplete"
        case Refusal.noRegionSelected:
            reason = "no_region_selected"
        case Refusal.selectedRegionCount:
            reason = "selected_region_count_not_one"
        case Refusal.selectionChanged:
            reason = "selection_changed_during_collection"
        case Refusal.regionBindingUnavailable:
            reason = "selected_region_binding_unavailable"
        case Refusal.eventListTabNotSelected:
            reason = "event_list_tab_not_selected"
        case Refusal.eventListAtRegionLevel:
            reason = "event_list_at_region_level"
        case Refusal.eventListColumnsUnavailable:
            reason = "event_list_columns_unavailable"
        case Refusal.eventListFiltersIncomplete:
            reason = "event_list_filters_incomplete"
        case Refusal.noteEventsHidden:
            reason = "event_list_notes_hidden"
        case Refusal.eventListContextChanged:
            reason = "event_list_context_changed"
        case Refusal.eventRowsChanged:
            reason = "event_rows_changed_during_collection"
        case Refusal.eventListObservationUnavailable:
            reason = "event_list_observation_unavailable"
        default:
            reason = "event_list_observation_unavailable"
        }
        var response: [String: Any] = [
            "success": false,
            "state": "C",
            "error": "selected_region_event_read_unavailable",
            "reason": reason,
            "terminal": true,
            "terminal_scope": "mcp_request_only",
            "human_intervention_required": false,
            "human_intervention_requests": 0,
            "human_dependent_transitions": 0,
            "safe_to_retry": false,
            "write_attempted": attemptFailure?.rowSelectionWriteAttempted ?? false,
            "row_selection_write_attempted": attemptFailure?.rowSelectionWriteAttempted ?? false,
            "row_selection_restored": attemptFailure?.rowSelectionRestored ?? false,
            "visible_rows_after_read": (attemptFailure?.visibleRowsAfterRead ?? .unknown).rawValue,
        ]
        switch reportedError {
        case SelectedMIDIRegion.ReferenceFailure.stale, Refusal.staleReference:
            response["next_step"] = "Select the intended region and obtain a new region_ref."
        case SelectedMIDIRegion.ReferenceFailure.sequence:
            response["next_step"] = "Use the sequence_ref issued for this region by record_sequence."
        case Refusal.selectionEvidence(let evidence): response["next_step"] = evidence.rawValue
        case Refusal.selectionGap(.timeline):
            response["selection_gap"] = "no_selected_item_on_scrollable_timeline"
            response["next_step"] = "No selected Arrange region was observed. Select the MIDI region itself, or fit the timeline horizontally to verify an empty selection."
        case Refusal.selectionGap(let gap): response["next_step"] = gap.rawValue
        case Refusal.selectionScopeIncomplete: response["next_step"] = "Check that all track lanes and region selections are readable."
        case Refusal.noRegionSelected:
            response["next_step"] = "No region is selected. Select one MIDI region in Arrange."
        case Refusal.selectedRegionCount(let count):
            response["selected_count"] = count
            response["next_step"] = "\(count) regions are selected. Keep only one MIDI region selected."
        case Refusal.regionBindingUnavailable:
            response["next_step"] = "Select one MIDI region with a unique name in the project. Open the Event tab in List Editors for that region. The Event List path alone cannot distinguish two regions with the same name."
        case Refusal.selectionUnreadable:
            response["next_step"] = "Check that the Arrange lane selections and region flags agree."
        case Refusal.eventListTabNotSelected:
            response["next_step"] = "Open the Event List tab for the selected MIDI region."
        case Refusal.eventListAtRegionLevel:
            response["next_step"] = "Enter the selected MIDI region in the Event List to show its events."
        default: break
        }
        return HonestContract.jsonString(response)
    }
}
