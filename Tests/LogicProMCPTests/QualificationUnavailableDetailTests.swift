import Foundation
import Testing
@testable import LogicProMCP

/// #373 — an `operationUnavailable` deferral must say what the operation said.
///
/// The detail this replaces asserted one cause for every read-only shortfall: that the probe sends
/// `[:]` and the operation refused for want of a parameter. Measured 2026-08-24, that is false for
/// the two operations it most needed to describe — `tracks.list_library` takes no parameters at all
/// and names a Library-panel precondition. The attestation was sending its reader to check
/// parameters that do not exist, while the operation had already named its precondition.
@Suite("QualificationUnavailableDetail")
struct QualificationUnavailableDetailTests {

    @Test("the measured refusal is quoted, code and precondition both")
    func measuredRefusalIsQuoted() {
        let detail = QualificationOperationResult.unavailableDetail(
            error: HonestContract.FailureError.libraryPanelUnavailable.rawValue,
            hint: AccessibilityChannel.libraryListPanelUnavailableHint)
        #expect(detail.contains("library_panel_unavailable"))
        #expect(detail.contains(AccessibilityChannel.libraryListPanelUnavailableHint))
        // The claim the old text made, which was wrong for this operation.
        #expect(!detail.contains("parameter"))
    }

    @Test("a refusal that named nothing says so rather than borrowing a cause")
    func silentRefusalStatesItsSilence() {
        let detail = QualificationOperationResult.unavailableDetail(error: String?.none, hint: String?.none)
        #expect(detail.contains("neither an error code nor a precondition"))
    }

    @Test("half an answer is reported as half, not completed by guesswork")
    func partialRefusalsAreNotFilledIn() {
        let codeOnly = QualificationOperationResult.unavailableDetail(
            error: "invalid_params", hint: String?.none)
        #expect(codeOnly.contains("invalid_params"))
        #expect(codeOnly.contains("named no precondition"))

        let hintOnly = QualificationOperationResult.unavailableDetail(
            error: String?.none, hint: AccessibilityChannel.pluginWindowUnavailableHint)
        #expect(hintOnly.contains(AccessibilityChannel.pluginWindowUnavailableHint))
        #expect(!hintOnly.contains("Open an instrument plugin window first."))
        #expect(!hintOnly.contains("refused with"))
    }

    @Test("whitespace-only fields count as absent, not as a quoted empty reason")
    func blankFieldsAreTreatedAsAbsent() {
        // A trailing-newline hint would otherwise render as `refused with `x`: ` — a colon
        // introducing nothing, which reads as a truncated message rather than a missing one.
        let detail = QualificationOperationResult.unavailableDetail(error: "  ", hint: "\n ")
        #expect(detail.contains("neither an error code nor a precondition"))
    }

    @Test("a refusal's own phase and observation are quoted, and the refusal stays a failure")
    func refusalPhaseAndObservationAreQuoted() throws {
        let detail = QualificationOperationResult.unavailableDetail(
            error: "plugin_view_not_confirmed", hint: String?.none,
            phase: "entry_view_not_confirmed", observed: "the entry view was not confirmed")
        #expect(detail.contains("plugin_view_not_confirmed"))
        #expect(detail.contains("entry_view_not_confirmed"))
        #expect(detail.contains("the entry view was not confirmed"))
        #expect(detail.contains("named no precondition"))

        let body = #"{"error":"plugin_view_not_confirmed","plugin_view_switch_phase":"entry_view_not_confirmed","what_was_observed":"the entry view was not confirmed","state":"C"}"#
        let result = QualificationOperationResult(
            operationID: "plugins.get_param_verified", tool: "logic_plugins",
            command: "get_param_verified", mutability: .readOnly, requestID: "1",
            responseData: Data(body.utf8), isError: true, state: "C",
            error: "plugin_view_not_confirmed", hint: nil, writeAttempted: false,
            readbackSource: "logic://x", readbackRequestID: "2", readbackData: Data("{}".utf8), failureReason: nil)
        #expect(result.refusalPhase == "entry_view_not_confirmed")
        #expect(result.liveGateDisposition == .failed)
        let reason = try #require(result.liveGateFailureReason)
        #expect(reason.contains("entry_view_not_confirmed"))
    }

    /// Native batch qualification logged "named no precondition" for an Event List refusal that
    /// carried its cause only in `reason`. The reason is quoted; the refusal stays a failure,
    /// because on the qualification fixture the Event List is readable (an Event List setup
    /// refusal there is a reader defect, not an environment the gate should excuse).
    @Test("an Event List refusal names its reason and stays a failure", arguments: [
        "event_list_tab_not_selected", "event_list_at_region_level", "event_list_columns_unavailable",
        "event_list_filters_incomplete", "event_list_notes_hidden", "event_list_observation_unavailable",
    ])
    func eventListRefusalNamesReason(code: String) throws {
        let body = #"{"success":false,"state":"C","error":"selected_region_event_read_unavailable","reason":"\#(code)","write_attempted":false,"row_selection_write_attempted":false,"row_selection_restored":false}"#
        let result = QualificationOperationResult(
            operationID: OperationID.midiReadSelectedRegionEvents.rawValue, tool: "logic_midi",
            command: "read_selected_region_events", mutability: .readOnly, requestID: "1",
            responseData: Data(body.utf8), isError: true, state: "C",
            error: "selected_region_event_read_unavailable", hint: nil, reason: code,
            writeAttempted: false, rowSelectionWriteAttempted: false, rowSelectionRestored: false,
            readbackSource: "logic://x", readbackRequestID: "2", readbackData: Data("{}".utf8), failureReason: nil)
        #expect(result.liveGateUnmetOperationPrecondition == nil)
        #expect(result.liveGateDisposition == .failed)
        let failure = try #require(result.liveGateFailureReason)
        #expect(failure.contains("[reason `\(code)`]"))
        #expect(!failure.contains("named no precondition"))
    }
}
