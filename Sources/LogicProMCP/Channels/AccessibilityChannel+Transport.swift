import ApplicationServices
import AppKit
import Darwin
import Foundation

/// Transport surface: play/stop/record, tempo, cycle range, playhead goto, zoom, and control-bar checkboxes (metronome/count-in).
extension AccessibilityChannel {
    // MARK: - Transport

    /// A cancelled read must neither start another lookup nor publish a partial native reading.
    /// Scope this to reads: mutation recovery may still need to finish its owned cleanup.
    static func transportReadCancellation(operation: String) -> ChannelResult? {
        guard Task.isCancelled,
              operation == "transport.get_state" || operation == "transport.get_tempo" else { return nil }
        return .error(HonestContract.encodeStateC(
            error: .cancelled,
            hint: "The transport read was cancelled; no live state was returned.",
            extras: ["operation": operation, "write_attempted": false,
                     "terminal": true, "terminal_scope": "mcp_request_only"]))
    }

    /// #1565 review: a Control Bar lookup that could not complete is a refusal with its reason,
    /// never "no Control Bar", so no legacy container can answer in its place.
    static func controlBarRefusal(operation: String, reason: String) -> ChannelResult {
        .error(HonestContract.encodeStateC(
            error: .readbackUnavailable,
            hint: "The Control Bar could not be located completely (\(reason)); no transport state was returned.",
            extras: ["operation": operation, "control_bar_refusal": reason, "write_attempted": false]))
    }

    static func defaultGetTransportState(runtime: AXLogicProElements.Runtime = .production) -> ChannelResult {
        // #1565 review: after cancellation no walker below makes another native request.
        let runtime = runtime.stoppingWhenCancelled()
        if let cancelled = transportReadCancellation(operation: "transport.get_state") { return cancelled }
        // ONE resolution of the bar, and ONE collection of its checkboxes, for all four reads.
        //
        // Each `readControlBarCheckboxValue` used to re-resolve the control bar itself, and
        // `getControlBar` walks the whole arrange window eight levels deep over Mach IPC. Four
        // reads therefore paid for four window walks plus four bar walks, on top of the one this
        // function already did — nine recursive AX traversals to read four booleans, and the
        // window grows with the project.
        //
        // Measured 2026-09-13 on a 23-header project: `logic_transport.goto_position` blew its 25s
        // server deadline, and `sample` put 50 of 87 stacks inside `readControlBarCheckboxValue`,
        // under `finalizeGotoPositionResult` — the VERIFY read after the move, not the dialog the
        // operation drives. The route had already been diagnosed as a German locale failure twice;
        // it reproduced identically in English and on the pre-branch binary.
        let resolution = AXLogicProElements.controlBarResolution(runtime: runtime)
        // nil can mean the census stopped for cancellation, not an absent modern bar.
        if let cancelled = transportReadCancellation(operation: "transport.get_state") { return cancelled }
        if case .refused(let reason) = resolution {
            return controlBarRefusal(operation: "transport.get_state", reason: reason)
        }
        let controlBar = resolution.element
        if controlBar == nil { ReadTimeline.mark("transport_bar_fallback") }
        let transport = controlBar ?? AXLogicProElements.getTransportBar(runtime: runtime)
        if let cancelled = transportReadCancellation(operation: "transport.get_state") { return cancelled }
        guard let transport else {
            return .error("Cannot locate transport bar")
        }
        ReadTimeline.mark("transport_extract")
        var state = AXValueExtractors.extractTransportState(from: transport, runtime: runtime.ax)
        if let cancelled = transportReadCancellation(operation: "transport.get_state") { return cancelled }
        // The extractor also sees legacy buttons; only the control-bar checkbox is a
        // reliable metronome observation for this readback.
        state.isMetronomeEnabled = nil
        // No control bar means every one of these reads resolved to nil before, so skipping them
        // leaves the same state — an unreadable bar is not a bar whose controls read false.
        if let controlBar {
            ReadTimeline.mark("control_bar_checkboxes")
            let checkboxes = AXLogicProElements.controlBarCheckboxes(in: controlBar, runtime: runtime)
            if let cancelled = transportReadCancellation(operation: "transport.get_state") { return cancelled }
            // These nonoptional fields must not retain the extractor's false defaults
            // when an observed modern control bar cannot establish Play or Record.
            guard let isPlaying = AXLogicProElements.readControlBarCheckboxValue(
                among: checkboxes, matching: AXLocalePolicy.transportPlayControl, runtime: runtime
            ), let isRecording = AXLogicProElements.readControlBarCheckboxValue(
                among: checkboxes, matching: AXLocalePolicy.transportRecordControl, runtime: runtime
            ) else {
                if let cancelled = transportReadCancellation(operation: "transport.get_state") { return cancelled }
                return .error("Control bar Play or Record state could not be read")
            }
            state.isPlaying = isPlaying
            state.isRecording = isRecording
            if let isCycleEnabled = AXLogicProElements.readControlBarCheckboxValue(
                among: checkboxes, matching: AXLocalePolicy.transportCycleControl, runtime: runtime
            ) {
                state.isCycleEnabled = isCycleEnabled
            }
            let cycleControls = checkboxes.filter {
                AXLocalePolicy.transportCycleControl.matches(AXHelpers.getTitle($0, runtime: runtime.ax), mode: .exactStrict)
                    || AXLocalePolicy.transportCycleControl.matches(AXHelpers.getDescription($0, runtime: runtime.ax), mode: .exactStrict)
            }
            if cycleControls.count == 1,
               AXHelpers.getRole(cycleControls[0], runtime: runtime.ax) == kAXCheckBoxRole as String {
                state.observedCycleEnabled = AXLogicProElements.readControlBarCheckboxValue(
                    among: cycleControls, matching: AXLocalePolicy.transportCycleControl, runtime: runtime)
            }
            if let isMetronomeEnabled = AXLogicProElements.readControlBarCheckboxValue(
                among: checkboxes, matching: AXLocalePolicy.transportMetronomeControl, runtime: runtime
            ) {
                state.isMetronomeEnabled = isMetronomeEnabled
            }
            let countInControls = checkboxes.filter {
                AXLocalePolicy.transportCountInControl.matches(AXHelpers.getTitle($0, runtime: runtime.ax), mode: .exactStrict)
                    || AXLocalePolicy.transportCountInControl.matches(AXHelpers.getDescription($0, runtime: runtime.ax), mode: .exactStrict)
            }
            if countInControls.count == 1,
               AXHelpers.getRole(countInControls[0], runtime: runtime.ax) == kAXCheckBoxRole as String {
                state.isCountInEnabled = AXLogicProElements.readControlBarCheckboxValue(
                    among: countInControls, matching: AXLocalePolicy.transportCountInControl, runtime: runtime)
            }
            ReadTimeline.mark("control_bar_autopunch")
            state.isAutopunchEnabled = observedAutopunchControl(in: controlBar, runtime: runtime)?.value
        }
        if let cancelled = transportReadCancellation(operation: "transport.get_state") { return cancelled }
        return encodeResult(state)
    }

    /// `transport.get_tempo`: the tempo slider's value, or an error when it was not read.
    ///
    /// `transport.get_state` cannot tell a read tempo from an unread one: `TransportState.tempo`
    /// keeps the model's 120 default when no tempo control reads. Pause and play size their
    /// stillness gap from the tempo, and a gap sized from 120 during slow playback calls a moving
    /// playhead still (#1029 review, R-02). So they ask here. This is the slider `set_tempo` finds
    /// and reads back, and an unread tempo is an error, never a number.
    static func defaultGetObservedTempo(runtime: AXLogicProElements.Runtime = .production) -> ChannelResult {
        // #1565 review: after cancellation no walker below makes another native request.
        let runtime = runtime.stoppingWhenCancelled()
        if let cancelled = transportReadCancellation(operation: "transport.get_tempo") { return cancelled }
        ReadTimeline.mark("tempo_slider_find")
        let lookup = AXLogicProElements.tempoSliderLookup(runtime: runtime)
        if let cancelled = transportReadCancellation(operation: "transport.get_tempo") { return cancelled }
        if case .refused(let reason) = lookup {
            return controlBarRefusal(operation: "transport.get_tempo", reason: reason)
        }
        let slider = lookup.element
        guard let slider else {
            return .error("tempo slider not found, so the tempo was not read")
        }
        let tempo = AXValueExtractors.extractSliderValue(slider, runtime: runtime.ax)
        if let cancelled = transportReadCancellation(operation: "transport.get_tempo") { return cancelled }
        guard let tempo, tempo.isFinite, tempo > 0 else {
            return .error("tempo slider found, but its value was not read")
        }
        return encodeResult(["tempo": tempo])
    }

    static func defaultToggleTransportButton(
        named name: String,
        runtime: AXLogicProElements.Runtime = .production,
        mouseRuntime: AXMouseHelper.Runtime = .production
    ) -> ChannelResult {
        // #1677 review (CB-05): a refused Control Bar lookup presses nothing, on any route.
        if case .refused(let reason) = AXLogicProElements.controlBarResolution(runtime: runtime) {
            return controlBarRefusal(operation: "transport.toggle:\(name)", reason: reason)
        }
        // Try the Logic Pro 12 control-bar checkbox first (Korean + English UI).
        // Falls back to legacy toolbar button search.
        // One LabelSet per control, not one Korean string and one English one. The table was
        // `(korean:, english:)` until 2026-09-16, which is why `transport.stop` worked in exactly
        // two languages: on a German Logic it looked for `재생` and `Play` against a checkbox
        // titled `Wiedergabe`, found neither, and fell through to the legacy button search.
        // Three things, not two, and conflating any pair of them is a bug this file has had:
        //   the KEY      the operation's own parameter (`CountIn`, no space)
        //   `labels`     how the control is FOUND, in every language Logic ships
        //   `reportAs`   what the receipt calls it — an API contract since #255 (`Count In`)
        // The old table carried `(korean:, english:)`, where `english` silently did the last two
        // at once. Splitting matching out left reporting on the map key, which is spelled
        // differently, and `issue255CountInMatchesLogic123ControlBarTitle` caught it.
        let controlBarMapping: [String: (labels: AXLocalePolicy.LabelSet,
                                         reportAs: String, desired: Bool?)] = [
            AXLocalePolicy.cycleRangeLabel.canonical:      (AXLocalePolicy.transportCycleControl,     AXLocalePolicy.cycleRangeLabel.canonical,     nil),
            "Metronome":  (AXLocalePolicy.transportMetronomeControl, "Metronome", nil),
            "CountIn":    (AXLocalePolicy.transportCountInControl,   AXLocalePolicy.transportCountInControl.canonical,  nil),
            "Play":       (AXLocalePolicy.transportPlayControl,      "Play",      true),
            "Stop":       (AXLocalePolicy.transportPlayControl,      "Play",      false),
            AXLocalePolicy.transportRecordControl.canonical:     (AXLocalePolicy.transportRecordControl,    AXLocalePolicy.transportRecordControl.canonical,    true),
        ]
        // Stop semantics: clear Record too (else recording continues even after Play=false).
        // Avoids regression where stop() during recording leaves track in armed-record loop.
        var stopRecordPreAction = TransportPreActionReceipt.none
        if name == "Stop" {
            let result = AccessibilityChannel.setControlBarCheckboxValue(
                labels: AXLocalePolicy.transportRecordControl,
                reportAs: AXLocalePolicy.transportRecordControl.canonical,
                desired: false,
                runtime: runtime,
                mouseRuntime: mouseRuntime
            )
            stopRecordPreAction = transportPreActionReceipt(result)
        }
        // #1621: Logic 13's Play checkbox is not a toggle that stops. Pressed while playing it
        // restarts playback from the start position and Play stays on (measured 2026-11-28, ko:
        // the playhead went from bar 15 to bar 12 and kept moving, AXValue stayed 1). The Stop
        // button is a separate AXButton, so Stop presses that one when it is there and Play is on.
        if name == "Stop",
           let result = AccessibilityChannel.pressControlBarStopButton(
               stopRecordPreAction: stopRecordPreAction, runtime: runtime
           ) {
            return result
        }
        if name == "AutoPunch" {
            return AccessibilityChannel.defaultToggleAutopunch(
                runtime: runtime,
                mouseRuntime: mouseRuntime
            )
        }
        if let mapping = controlBarMapping[name] {
            if let desired = mapping.desired {
                // Conditional toggle: only click if current != desired
                if let result = AccessibilityChannel.setControlBarCheckboxValue(
                    labels: mapping.labels,
                    reportAs: mapping.reportAs,
                    desired: desired,
                    runtime: runtime,
                    mouseRuntime: mouseRuntime
                ) {
                    return result
                }
            } else {
                // Unconditional toggle
                if let result = AccessibilityChannel.clickControlBarCheckbox(
                    labels: mapping.labels,
                    reportAs: mapping.reportAs,
                    runtime: runtime,
                    mouseRuntime: mouseRuntime
                ) {
                    return result
                }
            }
        }
        // Legacy fallback: search by role=Button with title/description.
        guard let button = AXLogicProElements.findTransportButton(named: name, runtime: runtime) else {
            var extras = transportLookupDiagnostics(named: name, runtime: runtime)
            extras["button"] = name
            extras["write_attempted"] = stopRecordPreAction.writeAttempted
            extras["safe_to_retry"] = false
            extras["automatic_transport_lookup_exhausted"] = true
            extras["terminal"] = true
            extras["terminal_scope"] = "mcp_request_only"
            extras["human_intervention_required"] = false
            extras["human_intervention_requests"] = 0
            extras["human_dependent_transitions"] = 0
            if stopRecordPreAction.writeAttempted {
                extras["fallback_unsafe"] = true
                extras["record_clear_outcome"] = stopRecordPreAction.applied
                    ? "applied"
                    : "unconfirmed_after_write"
            }
            if stopRecordPreAction.applied {
                extras["record_clear_applied"] = true
            }
            let effect = stopRecordPreAction.writeAttempted
                ? "after the Record clear was attempted; fallback is unsafe"
                : "without a write"
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "transport button '\(name)' not located after automatic transport lookup; operation terminated \(effect)",
                extras: extras
            ))
        }
        guard AXHelpers.performAction(button, kAXPressAction, runtime: runtime.ax) else {
            var extras: [String: Any] = [
                "button": name,
                "action": "axpress",
                "write_attempted": true,
                "safe_to_retry": false,
                "fallback_unsafe": true,
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
            ]
            if stopRecordPreAction.writeAttempted {
                extras["record_clear_outcome"] = stopRecordPreAction.applied
                    ? "applied"
                    : "unconfirmed_after_write"
            }
            if stopRecordPreAction.applied {
                extras["record_clear_applied"] = true
            }
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "AXPress was attempted on transport button '\(name)', but its return value does not prove whether the action landed. Automatic handling terminated without another write.",
                extras: extras
            ))
        }
        return .success(HonestContract.encodeStateB(
            reason: .readbackUnavailable,
            extras: ["button": name, "via": "legacy-axpress"]
        ))
    }

    fileprivate struct TransportPreActionReceipt {
        let writeAttempted: Bool
        let applied: Bool

        static let none = TransportPreActionReceipt(writeAttempted: false, applied: false)
    }

    private static func transportPreActionReceipt(_ result: ChannelResult?) -> TransportPreActionReceipt {
        guard let result,
              let data = result.message.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data),
              let object = raw as? [String: Any] else {
            return .none
        }
        if object["action"] as? String == "no-op" {
            return .none
        }
        if object["write_attempted"] as? Bool == true {
            return TransportPreActionReceipt(writeAttempted: true, applied: false)
        }
        if result.isSuccess, object["action"] as? String != nil {
            return TransportPreActionReceipt(writeAttempted: true, applied: true)
        }
        return .none
    }

    private static func transportLookupDiagnostics(
        named name: String,
        runtime: AXLogicProElements.Runtime
    ) -> [String: Any] {
        let mainWindow = AXLogicProElements.mainWindow(runtime: runtime)
        let windowTitle = mainWindow.flatMap { AXHelpers.getTitle($0, runtime: runtime.ax) } ?? ""
        let controlBar = AXLogicProElements.getControlBar(runtime: runtime)
        let transportBar = AXLogicProElements.getTransportBar(runtime: runtime)
        return [
            "requested_button": name,
            "window_title": windowTitle,
            "control_bar_present": controlBar != nil,
            "transport_bar_present": transportBar != nil,
            "control_bar_checkboxes": controlBar.map {
                transportLandmarkLabels(root: $0, role: kAXCheckBoxRole, runtime: runtime)
            } ?? [],
            "transport_buttons": transportBar.map {
                transportLandmarkLabels(root: $0, role: kAXButtonRole, runtime: runtime)
            } ?? []
        ]
    }

    private static func transportLandmarkLabels(
        root: AXUIElement,
        role: String,
        runtime: AXLogicProElements.Runtime
    ) -> [String] {
        let elements = AXHelpers.findAllDescendants(
            of: root,
            role: role,
            maxDepth: 4,
            runtime: runtime.ax
        )
        var seen = Set<String>()
        var labels: [String] = []
        for element in elements {
            let candidates = [
                AXHelpers.getTitle(element, runtime: runtime.ax),
                AXHelpers.getDescription(element, runtime: runtime.ax),
                AXHelpers.getIdentifier(element, runtime: runtime.ax)
            ]
            for candidate in candidates.compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) }) {
                guard !candidate.isEmpty, seen.insert(candidate).inserted else { continue }
                labels.append(candidate)
                break
            }
            if labels.count >= 12 { break }
        }
        return labels
    }

    /// One modal reading, carrying BOTH what was classified and whether the scan was complete.
    ///
    /// `ModalReconciliation.classify` answers `.none` for an unreadable read — every signal it
    /// takes defaults to false — so a consumer that asks only for the kind cannot tell "nothing is
    /// blocking" from "the scan failed". `ModalSignalRead.modalObservationIsComplete` is the
    /// discriminator the reader provides for exactly this, and its own comment says consumers
    /// needing a clean observation must use it alongside the kind.
    struct ModalObservation: Sendable {
        let kind: ModalReconciliation.BlockingModalKind
        let complete: Bool
        /// Wire name of the source that could not be read; nil on a complete scan.
        var unreadableReason: String? = nil
        /// How many rescans `observeTempoModalAfterWrite` needed before this reading.
        var rescans: Int = 0

        /// True only when a blocker was actually SEEN. An incomplete scan saw nothing, and
        /// reporting it as a blocker would put a sighting in the response that nobody made.
        var observedBlocker: Bool { complete && kind != .none }

        /// What the scan itself did, separate from what it found: `complete` or `unreadable`.
        var scanLabel: String { complete ? "complete" : "unreadable" }

        /// Non-nil when this observation cannot license a verified success: either a blocker is
        /// present, or the scan did not complete and we do not know.
        var refusalLabel: String? {
            if !complete { return "unreadable_modal_scan" }
            guard kind != .none else { return nil }
            return AccessibilityChannel.reconcileKindLabel(kind)
        }
    }

    static func observeTempoModal(
        runtime: AXLogicProElements.Runtime = .production
    ) -> ModalObservation {
        let read = $directSheetChildrenOnly.withValue(true) {
            readModalSignalsAndAlertTarget(runtime: runtime)
        }
        return ModalObservation(
            kind: ModalReconciliation.classify(read.signals),
            complete: read.modalObservationIsComplete,
            unreadableReason: read.unreadableReason?.wireReason
        )
    }

    /// Post-write modal reading. Right after a tempo write Logic intermittently answers one AX
    /// source with an error (measured 2 of 16 set_tempo calls, 2026-12-09), so an INCOMPLETE scan
    /// alone is rescanned a bounded number of times. A seen blocker is returned at once, and only a
    /// complete rescan replaces the first reading; if every rescan is incomplete, the result stays
    /// unreadable.
    static func observeTempoModalAfterWrite(
        attempts: Int = 3,
        delayMicroseconds: UInt32 = 150_000,
        sleep: (UInt32) -> Void = { usleep($0) },
        observe: () -> ModalObservation
    ) -> ModalObservation {
        var reading = observe()
        var rescans = 0
        // Any sighting, even in an incomplete scan, ends the retry: only "saw nothing, could not
        // read everything" is worth asking again.
        while !reading.complete && reading.kind == .none && rescans < attempts {
            rescans += 1
            sleep(delayMicroseconds)
            reading = observe()
        }
        reading.rescans = rescans
        return reading
    }

    static func defaultSetTempo(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production,
        mouseRuntime: AXMouseHelper.Runtime = .production,
        runFallback: @escaping @Sendable (String) -> Bool = runTempoFallbackScript
    ) -> ChannelResult {
        guard let tempoStr = params["bpm"] ?? params["tempo"], let tempoValue = Double(tempoStr) else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "transport.set_tempo requires 'tempo' or 'bpm' (Double)"
            ))
        }
        guard tempoValue >= 5.0 && tempoValue <= 990.0 else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "tempo \(tempoStr) out of slider range (5.0 .. 990.0)",
                extras: ["requested": tempoValue]
            ))
        }

        let baseExtras: [String: Any] = ["requested": tempoValue]

        // WHY A MODAL READ GATES EVERY SUCCESS HERE. Each success branch below verifies by reading
        // the SAME tempo field it just typed into, and a field holding the typed text is not the
        // same fact as Logic having applied it. Measured live 2026-09-14 on Logic 12.3: with TWO
        // tempo events in the project, typing 144 left the field reading 144, the tempo map
        // unchanged at 120 on both rows, and a modal `경고` alert on screen saying
        // "여러 개의 템포 이벤트가 발견되었습니다! 템포를 더 편집하려면 템포 목록 편집기를
        // 사용하십시오." — Logic refused the edit and said so, and this operation answered
        // State A `verified: true`. With ONE tempo event the same call moves the map and raises no
        // alert, so the refusal is specific and observable.
        //
        // THE RULE IS NOT "A MODAL APPEARED BECAUSE OF ME". A first attempt at this gate compared
        // the classified kind before and after the write and refused on a difference, which a
        // review took apart in three places and each one was right: an UNREADABLE scan classifies
        // as `.none` — every signal defaults false — so the original false State A survived
        // whenever the after-read failed; a kind CHANGE (`strayMenu` -> `informationalAlert`) is not
        // evidence that this write caused anything; and one informational alert REPLACED by another
        // compares equal and slips through. Inferring causation from a kind delta cannot be made
        // sound.
        //
        // So the claim is narrowed to one this function can actually support: **State A requires a
        // COMPLETE modal read that is clean.** A blocker present at all — whoever raised it — means
        // the field cannot be read as the project's tempo, and an INCOMPLETE read means we do not
        // know. Both refuse. The before-reading survives only to annotate the response with whether
        // the blocker predates this call, which is useful to a caller and is not load-bearing.
        let modalBeforeWrite: ModalObservation = observeTempoModal(runtime: runtime)

        /// A complete, clean read is the only thing that licenses State A here.
        func tempoSuccess(
            observed firstObserved: Double,
            via: String,
            reread: () -> Double?
        ) -> ChannelResult {
            let after = observeTempoModalAfterWrite { observeTempoModal(runtime: runtime) }
            var observed = firstObserved
            var refusalLabel = after.refusalLabel
            // The value was read before the scan. After a rescan wait it must be read again from
            // the same control and still match, or the wait may have hidden a revert.
            if refusalLabel == nil && after.rescans > 0 {
                if let fresh = reread(), abs(fresh - tempoValue) < 1.0 {
                    observed = fresh
                } else {
                    refusalLabel = "tempo_changed_during_modal_rescan"
                }
            }
            if let refusal = refusalLabel {
                // `readback_lost_after_write`, NOT `ax_write_failed`. A review put it exactly: the
                // stronger code asserts the write itself did not succeed, and that is not what was
                // observed. What was observed is that the write was attempted and the outcome
                // cannot be read — Logic may or may not have applied it. State C keeps the
                // fail-closed posture (`success: false`), which matters more than the distinction
                // between "failed" and "unverified" when a caller might otherwise carry on as
                // though the tempo changed; the error code carries the distinction instead.
                return .error(HonestContract.encodeStateC(
                    error: .readbackLostAfterWrite,
                    hint: "Logic's modal state blocked or defeated the readback, so the tempo field's value is not evidence the tempo changed and this write is NOT confirmed. A project with more than one tempo event refuses this edit with an alert and directs the caller to the Tempo List editor.",
                    extras: baseExtras.merging([
                        "observed_field_value": observed,
                        "via": via,
                        "write_attempted": true,
                        "blocking_modal": refusal,
                        "unreadable_reason": after.unreadableReason ?? "none",
                        // Annotation, not a causal claim: this says whether a blocker was already
                        // OBSERVED before the write, and nothing about what raised it. It must not
                        // be `refusalLabel != nil`, which is also true when the BEFORE scan merely
                        // failed to read — that would report a blocker nobody saw.
                        "blocker_present_before_write": modalBeforeWrite.observedBlocker,
                        "blocker_scan_before_write": modalBeforeWrite.scanLabel,
                        "safe_to_retry": false,
                    ]) { _, new in new }
                ))
            }
            return .success(HonestContract.encodeStateA(
                extras: baseExtras.merging(["observed": observed, "via": via]) { _, new in new }
            ))
        }

        // #1677 review: a refused Control Bar lookup (ambiguous, cut off, unreadable) is not "no
        // slider"; it must not open the keyboard route either.
        let tempoLookup = AXLogicProElements.tempoSliderLookup(runtime: runtime)
        if case .refused(let reason) = tempoLookup {
            return controlBarRefusal(operation: "transport.set_tempo", reason: reason)
        }
        if let slider = tempoLookup.element {
            guard let position = AXHelpers.getPosition(slider, runtime: runtime.ax),
                  let size = AXHelpers.getSize(slider, runtime: runtime.ax) else {
                // This slider exposes no geometry, so the value is written directly and there is no
                // readback. State B is the answer for that — `readback_unavailable` — but State B
                // also asserts `success: true`, "the write landed but read-back couldn't confirm",
                // and TWO things had to be checked before that assertion was earned.
                //
                // First, the AX calls' own results. They used to be discarded: `setAttribute`
                // returns whether the write was accepted and `performAction` whether the confirm
                // was, and ignoring both meant answering "the write landed" after AX had said it
                // did not. That failure IS establishable here, so it is reported as one —
                // `ax_write_failed`, not `readback_lost_after_write`, because nothing was lost:
                // the write was refused outright.
                //
                // Second, Logic's modal state. With a blocker up, nothing establishes the write
                // landed and the readback cannot establish it either — the same overclaim this
                // change exists to remove, one branch over. State B survives only when the write
                // was accepted AND Logic is otherwise clean.
                let wrote = AXHelpers.setAttribute(
                    slider, kAXValueAttribute, tempoStr as CFTypeRef, runtime: runtime.ax
                )
                let confirmed = AXHelpers.performAction(slider, kAXConfirmAction, runtime: runtime.ax)
                if !wrote || !confirmed {
                    return .error(HonestContract.encodeStateC(
                        error: .axWriteFailed,
                        hint: "This slider exposes no geometry, so the value is written directly — and AX refused that write, so nothing landed. This is distinct from a write whose outcome could not be read.",
                        extras: baseExtras.merging([
                            "via": "slider-direct",
                            "write_attempted": true,
                            "ax_value_write_accepted": wrote,
                            "ax_confirm_accepted": confirmed,
                            "safe_to_retry": true,
                        ]) { _, new in new }
                    ))
                }
                let directBlocker = observeTempoModalAfterWrite { observeTempoModal(runtime: runtime) }
                if let blocker = directBlocker.refusalLabel {
                    return .error(HonestContract.encodeStateC(
                        error: .readbackLostAfterWrite,
                        hint: "This slider exposes no geometry, so the value was written directly and confirmed by nothing; Logic's modal state then blocked or defeated the readback, so the write is NOT confirmed.",
                        extras: baseExtras.merging([
                            "via": "slider-direct",
                            "write_attempted": true,
                            "blocking_modal": blocker,
                            "unreadable_reason": directBlocker.unreadableReason ?? "none",
                            "blocker_present_before_write": modalBeforeWrite.observedBlocker,
                            "blocker_scan_before_write": modalBeforeWrite.scanLabel,
                            "safe_to_retry": false,
                        ]) { _, new in new }
                    ))
                }
                return .success(HonestContract.encodeStateB(
                    reason: .readbackUnavailable,
                    extras: baseExtras.merging(["via": "slider-direct"]) { _, new in new }
                ))
            }
            let center = CGPoint(
                x: position.x + size.width / 2,
                y: position.y + size.height / 2
            )
            // The typed entry is synthetic mouse and key events. Without PostEvent macOS discards
            // them, so the route is skipped and the AX increment and value routes below, which need
            // no PostEvent, set the tempo instead.
            if mouseRuntime.canPost() {
                AXMouseHelper.doubleClick(at: center, runtime: mouseRuntime)
                Thread.sleep(forTimeInterval: 0.12)
                AXMouseHelper.typeNumericString(FieldNumber.text(tempoValue), runtime: mouseRuntime)
                Thread.sleep(forTimeInterval: 0.05)
                AXMouseHelper.pressReturn(runtime: mouseRuntime)
                // Reads at once and waits only while the tempo has not reached the typed value (the old
                // fixed 150 ms sleep came first); the bound is the same 150 ms.
                // The observation counts only when the poll itself succeeded, that is when the value
                // read as the typed tempo twice in a row. A value seen once and gone again leaves
                // `landedValue` set but the poll false, and that is not a landing.
                var landedValue: Double?
                let landed = ReadbackPoll.until(bound: 150_000) {
                    if let value = AXHelpers.getValue(slider, runtime: runtime.ax) as? Double,
                       abs(value - tempoValue) < 1.0 {
                        landedValue = value
                        return true
                    }
                    return false
                }
                if landed, let finalValue = landedValue {
                    return tempoSuccess(observed: finalValue, via: "slider", reread: { AXHelpers.getValue(slider, runtime: runtime.ax) as? Double })
                }

                // OBSERVE BEFORE ESCAPE. The typed entry did not land, and one reason it does not land
                // is that Logic answered with an alert. Escape is about to clear the edit field and may
                // clear that alert with it, and every later scan would then see a clean Logic and
                // license a State A on a write Logic refused. Refuse here, before the evidence is
                // destroyed, and do not push further writes into a blocked Logic.
                let typedEntryModal = observeTempoModalAfterWrite { observeTempoModal(runtime: runtime) }
                if let blocker = typedEntryModal.refusalLabel {
                    return .error(HonestContract.encodeStateC(
                        error: .readbackLostAfterWrite,
                        hint: "The typed tempo entry did not commit and Logic's modal state blocked or defeated the readback, so no further write was attempted and the one already made is NOT confirmed.",
                        extras: baseExtras.merging([
                            "via": "slider",
                            "write_attempted": true,
                            "blocking_modal": blocker,
                            "unreadable_reason": typedEntryModal.unreadableReason ?? "none",
                            "blocker_present_before_write": modalBeforeWrite.observedBlocker,
                            "blocker_scan_before_write": modalBeforeWrite.scanLabel,
                            "safe_to_retry": false,
                        ]) { _, new in new }
                    ))
                }

                AXMouseHelper.pressEscape(runtime: mouseRuntime)
                Thread.sleep(forTimeInterval: 0.05)
            }
            let current = (AXHelpers.getValue(slider, runtime: runtime.ax) as? Double) ?? 0
            let delta = tempoValue - current
            let stepsInt = Int((abs(delta) / 10.0).rounded())
            if stepsInt > 0 {
                let action = delta > 0 ? kAXIncrementAction : kAXDecrementAction
                for _ in 0..<stepsInt {
                    _ = AXHelpers.performAction(slider, action, runtime: runtime.ax)
                }
            }
            if let afterIncrement = AXHelpers.getValue(slider, runtime: runtime.ax) as? Double {
                if abs(afterIncrement - tempoValue) < 1.0 {
                    return tempoSuccess(observed: afterIncrement, via: "slider-increment", reread: { AXHelpers.getValue(slider, runtime: runtime.ax) as? Double })
                }

                // Logic treats a numeric AXValue write as a one-BPM nudge. The
                // coarse step leaves at most five BPM, so ten writes are bounded.
                var observed = afterIncrement
                for _ in 0..<10 {
                    let previous = observed
                    guard AXHelpers.setAttribute(
                        slider,
                        kAXValueAttribute,
                        NSNumber(value: tempoValue),
                        runtime: runtime.ax
                    ) else { break }
                    Thread.sleep(forTimeInterval: 0.02)
                    guard let next = AXHelpers.getValue(slider, runtime: runtime.ax) as? Double else { break }
                    observed = next
                    if abs(observed - tempoValue) < 1.0 {
                        return tempoSuccess(observed: observed, via: "slider-value-nudge", reread: { AXHelpers.getValue(slider, runtime: runtime.ax) as? Double })
                    }
                    if observed == previous { break }
                }
                return .error(HonestContract.encodeStateC(
                    error: .readbackMismatch,
                    hint: "typed tempo entry did not commit and the slider's coarse and exact value fallbacks did not converge",
                    extras: baseExtras.merging([
                        "observed": observed,
                        "via": "slider-value-nudge",
                        "write_attempted": true,
                        "safe_to_retry": true
                    ]) { _, new in new }
                ))
            }
        }

        let tempoLandmarks = tempoControlLandmarks(runtime: runtime)
        let missingHint = tempoControlMissingHint(landmarks: tempoLandmarks)
        let missingExtras = baseExtras.merging(tempoLandmarks) { _, new in new }

        if shouldAttemptTempoFallback(landmarks: tempoLandmarks) && runFallback(tempoStr) {
            return .error(HonestContract.encodeStateC(
                error: .readbackUnavailable,
                hint: "tempo fallback executed but no tempo readback was available; the effect remains unknown and this MCP request terminated.",
                extras: missingExtras.merging([
                    "via": "keyboard-fallback",
                    "write_attempted": true,
                    "safe_to_retry": false,
                    "automatic_readback_attempts_exhausted": true,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                ]) { _, new in new }
            ))
        }
        return .error(HonestContract.encodeStateC(
            error: .elementNotFound,
            hint: missingHint,
            extras: missingExtras.merging([
                "write_attempted": false,
                "safe_to_retry": false,
                "automatic_tempo_lookup_exhausted": true,
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
            ]) { _, new in new }
        ))
    }

    private static func tempoControlLandmarks(
        runtime: AXLogicProElements.Runtime
    ) -> [String: Any] {
        let window = AXLogicProElements.mainWindow(runtime: runtime)
        let controlBar = AXLogicProElements.getControlBar(runtime: runtime)
        let transportBar = AXLogicProElements.getTransportBar(runtime: runtime)

        return [
            "main_window_title": (window.flatMap { AXHelpers.getTitle($0, runtime: runtime.ax) } ?? "") as Any,
            "dialog_present": AXLogicProElements.dialogPresent(runtime: runtime),
            "control_bar_found": controlBar != nil,
            "transport_bar_found": transportBar != nil,
            "track_header_count": AXLogicProElements.allTrackHeaders(runtime: runtime).count,
            "control_bar_slider_descriptions": tempoLandmarkStrings(
                in: controlBar,
                role: kAXSliderRole,
                runtime: runtime.ax
            ),
            "transport_slider_descriptions": tempoLandmarkStrings(
                in: transportBar,
                role: kAXSliderRole,
                runtime: runtime.ax
            ),
            "control_bar_checkbox_labels": tempoLandmarkCheckboxLabels(
                in: controlBar,
                runtime: runtime.ax
            ),
        ]
    }

    private static func tempoControlMissingHint(landmarks: [String: Any]) -> String {
        let dialogPresent = landmarks["dialog_present"] as? Bool ?? false
        let trackHeaderCount = landmarks["track_header_count"] as? Int ?? 0
        let controlBarFound = landmarks["control_bar_found"] as? Bool ?? false
        let transportBarFound = landmarks["transport_bar_found"] as? Bool ?? false

        if dialogPresent {
            return "automatic tempo lookup terminated because a Logic dialog prevented a trustworthy control census."
        }
        if trackHeaderCount == 0 {
            return "automatic tempo lookup terminated: no track headers were visible in the current Accessibility census."
        }
        if !controlBarFound && !transportBarFound {
            return "automatic tempo lookup terminated because neither Logic's Control Bar nor transport UI was present in the Accessibility tree."
        }
        if !controlBarFound {
            return "automatic tempo lookup terminated because Logic's Control Bar was absent from the Accessibility tree."
        }
        return "automatic tempo lookup terminated because no eligible tempo control was found in the observed Logic controls."
    }

    private static func shouldAttemptTempoFallback(landmarks: [String: Any]) -> Bool {
        let dialogPresent = landmarks["dialog_present"] as? Bool ?? false
        let trackHeaderCount = landmarks["track_header_count"] as? Int ?? 0
        let controlBarFound = landmarks["control_bar_found"] as? Bool ?? false
        let transportBarFound = landmarks["transport_bar_found"] as? Bool ?? false

        return !dialogPresent && trackHeaderCount > 0 && (controlBarFound || transportBarFound)
    }

    private static func tempoLandmarkStrings(
        in root: AXUIElement?,
        role: String,
        runtime: AXHelpers.Runtime
    ) -> [String] {
        guard let root else { return [] }
        let descendants = AXHelpers.findAllDescendants(
            of: root,
            role: role,
            maxDepth: 6,
            runtime: runtime
        )
        var values: [String] = []
        for element in descendants {
            let label = [
                AXHelpers.getDescription(element, runtime: runtime),
                AXHelpers.getTitle(element, runtime: runtime),
            ]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
            if let label, !values.contains(label) {
                values.append(label)
            }
        }
        return values
    }

    private static func tempoLandmarkCheckboxLabels(
        in root: AXUIElement?,
        runtime: AXHelpers.Runtime
    ) -> [String] {
        tempoLandmarkStrings(in: root, role: kAXCheckBoxRole, runtime: runtime)
    }

    static func runTempoFallbackScript(tempo: String) -> Bool {
        let logicProAppleScript = LogicProTarget.appleScriptTarget()
        let script = """
        tell application "System Events"
            tell \(logicProAppleScript.systemEventsProcessTarget)
                set frontmost to true
                delay 0.2
                -- Open Tempo & Project Settings (⌥+⌘+T)
                key code 17 using {command down, option down}
                delay 0.4
                -- The tempo input field should be focused; type new value
                keystroke "\(tempo)"
                delay 0.1
                key code 36
                delay 0.2
                key code 53
            end tell
        end tell
        """
        // 5s hard cap — script intent is < 1.5s, anything longer means Logic
        // is unresponsive (modal dialog stuck, focus lost, etc.).
        guard case let .completed(output) = BoundedProcessRunner.run(
            executable: "/usr/bin/osascript",
            arguments: ["-e", script],
            timeout: 5.0,
            outputLimitBytes: 4 * 1024
        ) else {
            return false
        }
        return output.exitCode == 0
    }

    static func defaultSetCycleRange(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production,
        runFallback: @escaping @Sendable (String, String) -> Bool = runCycleRangeFallbackScript
    ) -> ChannelResult {
        guard let startStr = params["start"], let endStr = params["end"] else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "set_cycle_range requires explicit 'start' and 'end'",
                extras: ["operation": "transport.set_cycle_range"]
            ))
        }
        // Normalise input: accept plain bar int ("5") or full bar/beat string ("5.1.1.1").
        let startPos = startStr.contains(".") ? startStr : "\(startStr).1.1.1"
        let endPos = endStr.contains(".") ? endStr : "\(endStr).1.1.1"
        let requested = cycleRangeRequested(start: startPos, end: endPos)

        // #1677 review (CB-05): a refused Control Bar lookup writes nothing on any route.
        if case .refused(let reason) = AXLogicProElements.controlBarResolution(runtime: runtime) {
            return controlBarRefusal(operation: "transport.set_cycle_range", reason: reason)
        }
        // AX path: locate cycle locator text fields in the transport bar.
        // Logic Pro exposes two text fields whose descriptions contain
        // "cycle" + "start"/"end" (both ko/en locales covered).
        if let transport = AXLogicProElements.getTransportBar(runtime: runtime) {
            let texts = AXHelpers.findAllDescendants(
                of: transport,
                role: kAXTextFieldRole,
                maxDepth: 6,
                runtime: runtime.ax
            )
            var startField: AXUIElement?
            var endField: AXUIElement?
            for field in texts {
                let desc = AXHelpers.getDescription(field, runtime: runtime.ax) ?? ""
                // END is tested first and wins the field: neither side's labels are a
                // substring of the other's, so this decides nothing today, but it makes a
                // description that names both sides classify the same way every run.
                // See `AXLocalePolicy.cycleRangeEnd` for what the literals dropped.
                guard AXLocalePolicy.cycleRangeLabel.containsAny(in: desc) else { continue }
                if endField == nil && AXLocalePolicy.cycleRangeEnd.containsAny(in: desc) {
                    endField = field
                    continue
                }
                if startField == nil && AXLocalePolicy.cycleRangeStart.containsAny(in: desc) {
                    startField = field
                }
            }
            if let s = startField, let e = endField {
                let sSet = AXHelpers.setAttribute(
                    s, kAXValueAttribute, startPos as CFTypeRef, runtime: runtime.ax
                )
                AXHelpers.performAction(s, kAXConfirmAction, runtime: runtime.ax)
                let eSet = AXHelpers.setAttribute(
                    e, kAXValueAttribute, endPos as CFTypeRef, runtime: runtime.ax
                )
                AXHelpers.performAction(e, kAXConfirmAction, runtime: runtime.ax)

                // v3.1.0 (T5) — read back the two cycle locator fields and
                // build a 3-state Honest Contract envelope. Schema now
                // matches the osascript fallback: both paths emit
                // `{start, end, via, verified, requested, observed}`.
                let extras: [String: Any] = [
                    "operation": "transport.set_cycle_range",
                    "start": startPos,
                    "end": endPos,
                    "via": "ax",
                    "method": "ax_cycle_locator_text_fields",
                    "requested": requested
                ]
                if !sSet || !eSet {
                    // v3.1.0 (Ralph-2 / M-1) — State C must route through
                    // `.error(...)` so the MCP envelope's isError:true is
                    // set. The prior `.success(...)` wrapping produced an
                    // inconsistent signal vs. `track.select`'s State C.
                    return .error(HonestContract.encodeStateC(
                        error: .axWriteFailed,
                        hint: "setAttribute on cycle locator failed",
                        extras: extras
                    ))
                }
                let startReadBack: String? = AXHelpers.getAttribute(
                    s, kAXValueAttribute, runtime: runtime.ax
                )
                let endReadBack: String? = AXHelpers.getAttribute(
                    e, kAXValueAttribute, runtime: runtime.ax
                )
                let observed: [String: Any] = [
                    "start": startReadBack as Any? ?? NSNull(),
                    "end": endReadBack as Any? ?? NSNull()
                ]
                var merged = extras
                merged["observed"] = observed
                if startReadBack == nil || endReadBack == nil {
                    return .success(HonestContract.encodeStateB(
                        reason: .readbackUnavailable, extras: merged
                    ))
                }
                if startReadBack == startPos && endReadBack == endPos {
                    return .success(HonestContract.encodeStateA(extras: merged))
                }
                return .success(HonestContract.encodeStateB(
                    reason: .readbackMismatch, extras: merged
                ))
            }

            let transportLandmarks = cycleRangeLandmarks(
                runtime: runtime,
                transport: transport,
                textFields: texts
            )
            if runFallback(startPos, endPos) {
                return .error(HonestContract.encodeStateC(
                    error: .readbackUnavailable,
                    hint: "set_cycle_range could drive Logic's 'Set Locators' dialog fallback, but this build exposes no deterministic numeric locator readback; refusing to claim success without observed start/end locators",
                    extras: [
                        "operation": "transport.set_cycle_range",
                        "method": "osascript_set_locators_dialog",
                        "attempted_methods": ["ax_cycle_locator_text_fields", "osascript_set_locators_dialog"],
                        "requested": requested,
                        "observed": cycleRangeObserved(start: nil, end: nil),
                        "write_attempted": true,
                        "safe_to_retry": false,
                        "terminal": true,
                        "terminal_scope": "mcp_request_only",
                        "human_intervention_required": false,
                        "human_intervention_requests": 0,
                        "human_dependent_transitions": 0,
                        "what_was_attempted": "locate numeric cycle locator AX text fields, then drive Logic's 'Set Locators' dialog as a fallback",
                        "what_was_observed": "Logic exposes no cycle start/end AX text fields in the transport bar, so the fallback write could not be independently read back",
                        "scanned_landmarks": transportLandmarks,
                        "recovery_hint": "Automatic cycle-range recovery ended without verified locator readback. This result is terminal; preserve the observed project state."
                    ]
                ))
            }

            return .error(HonestContract.encodeStateC(
                error: .notImplemented,
                hint: "set_cycle_range could not find numeric cycle locator fields and could not complete the 'Set Locators' dialog fallback. This Logic build/session does not expose a verifiable numeric cycle locator automation path.",
                extras: [
                    "operation": "transport.set_cycle_range",
                    "method": "ax_cycle_locator_text_fields",
                    "attempted_methods": ["ax_cycle_locator_text_fields", "osascript_set_locators_dialog"],
                    "requested": requested,
                    "observed": cycleRangeObserved(start: nil, end: nil),
                    "write_attempted": false,
                    "safe_to_retry": false,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                    "what_was_attempted": "locate numeric cycle locator AX text fields, then open Logic's 'Set Locators' dialog as a fallback",
                    "what_was_observed": "Logic exposes no cycle start/end AX text fields in the transport bar and the fallback dialog could not be completed",
                    "scanned_landmarks": transportLandmarks,
                    "recovery_hint": "Automatic cycle-range recovery found no verified write path. This result is terminal; preserve the observed project state."
                ]
            ))
        }

        let missingTransportLandmarks = cycleRangeLandmarks(runtime: runtime)
        if runFallback(startPos, endPos) {
            // Fail closed when the fallback may have written but we still have
            // no observed numeric locator readback surface.
            return .error(HonestContract.encodeStateC(
                error: .readbackUnavailable,
                hint: "set_cycle_range could drive Logic's 'Set Locators' dialog fallback, but no transport bar was locatable for independent numeric locator readback",
                extras: [
                    "operation": "transport.set_cycle_range",
                    "method": "osascript_set_locators_dialog",
                    "attempted_methods": ["ax_cycle_locator_text_fields", "osascript_set_locators_dialog"],
                    "requested": requested,
                    "observed": cycleRangeObserved(start: nil, end: nil),
                    "write_attempted": true,
                    "safe_to_retry": false,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                    "what_was_attempted": "find the transport bar, then drive Logic's 'Set Locators' dialog as a fallback",
                    "what_was_observed": "no transport bar was locatable for AX readback, so the fallback write could not be independently verified",
                    "scanned_landmarks": missingTransportLandmarks,
                    "recovery_hint": "Automatic cycle-range recovery ended without verified locator readback. This result is terminal; preserve the observed project state."
                ]
            ))
        }
        return .error(HonestContract.encodeStateC(
            error: .notImplemented,
            hint: "set_cycle_range could not locate Logic's transport bar or a verifiable numeric cycle locator surface. The MCP server cannot currently set numeric cycle locators programmatically in this UI state.",
            extras: [
                "operation": "transport.set_cycle_range",
                "method": "ax_cycle_locator_text_fields",
                "attempted_methods": ["ax_cycle_locator_text_fields", "osascript_set_locators_dialog"],
                "requested": requested,
                "observed": cycleRangeObserved(start: nil, end: nil),
                "write_attempted": false,
                "safe_to_retry": false,
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
                "what_was_attempted": "find Logic's transport bar and numeric cycle locator fields",
                "what_was_observed": "no transport bar was locatable and the fallback dialog path could not be completed",
                "scanned_landmarks": missingTransportLandmarks,
                "recovery_hint": "Automatic cycle-range recovery found no verified write path. This result is terminal; preserve the observed project state."
            ]
        ))
    }

    private static func cycleRangeRequested(start: String, end: String) -> [String: Any] {
        ["start": start, "end": end]
    }

    private static func cycleRangeObserved(start: String?, end: String?) -> [String: Any] {
        ["start": start ?? NSNull(), "end": end ?? NSNull()]
    }

    private static func cycleRangeLandmarks(
        runtime: AXLogicProElements.Runtime,
        transport: AXUIElement? = nil,
        textFields: [AXUIElement]? = nil
    ) -> [String: Any] {
        let window = AXLogicProElements.mainWindow(runtime: runtime)
        let resolvedTransport = transport ?? AXLogicProElements.getTransportBar(runtime: runtime)
        let resolvedTextFields: [AXUIElement]
        if let textFields {
            resolvedTextFields = textFields
        } else if let resolvedTransport {
            resolvedTextFields = AXHelpers.findAllDescendants(
                of: resolvedTransport,
                role: kAXTextFieldRole,
                maxDepth: 6,
                runtime: runtime.ax
            )
        } else {
            resolvedTextFields = []
        }

        let textFieldSnapshots: [[String: Any]] = Array(resolvedTextFields.prefix(6)).map { field in
            let value: String? = AXHelpers.getAttribute(field, kAXValueAttribute, runtime: runtime.ax)
            return [
                "role": AXHelpers.getRole(field, runtime: runtime.ax) ?? NSNull(),
                "title": AXHelpers.getTitle(field, runtime: runtime.ax) ?? NSNull(),
                "description": AXHelpers.getDescription(field, runtime: runtime.ax) ?? NSNull(),
                "identifier": AXHelpers.getIdentifier(field, runtime: runtime.ax) ?? NSNull(),
                "value": value ?? NSNull(),
            ]
        }

        let cycleCheckbox = AXLogicProElements.findControlBarCheckbox(
            named: AXLocalePolicy.transportCycleControl,
            runtime: runtime
        )

        return [
            "main_window_found": window != nil,
            "main_window_title": window.flatMap { AXHelpers.getTitle($0, runtime: runtime.ax) } ?? NSNull(),
            "transport_bar_found": resolvedTransport != nil,
            "transport_role": resolvedTransport.flatMap { AXHelpers.getRole($0, runtime: runtime.ax) } ?? NSNull(),
            "transport_title": resolvedTransport.flatMap { AXHelpers.getTitle($0, runtime: runtime.ax) } ?? NSNull(),
            "transport_description": resolvedTransport.flatMap { AXHelpers.getDescription($0, runtime: runtime.ax) } ?? NSNull(),
            "transport_identifier": resolvedTransport.flatMap { AXHelpers.getIdentifier($0, runtime: runtime.ax) } ?? NSNull(),
            "transport_child_count": resolvedTransport.flatMap { AXHelpers.getChildCount($0, runtime: runtime.ax) } ?? NSNull(),
            "transport_text_field_count": resolvedTextFields.count,
            "transport_text_fields": textFieldSnapshots,
            "cycle_checkbox_found": cycleCheckbox != nil,
            "cycle_checkbox_value": cycleCheckbox.flatMap { AXHelpers.getValue($0, runtime: runtime.ax) } ?? NSNull(),
        ]
    }

    /// Kept internal so the #519 menu-locale regression tests can assert the exact generated
    /// AppleScript without invoking Logic Pro. Pure text generation — no execution.
    static func cycleRangeLocatorScript(startPos: String, endPos: String) -> String {
        let logicProAppleScript = LogicProTarget.appleScriptTarget()
        // Strategy: use Logic's "Go To > Go To Beginning" (not ideal) — we instead
        // rely on the menu path "Navigate > Set Locators…" which opens a dialog
        // with start/end text fields. Keystroke start, Tab, end, Return.
        // #519: bar/item names are resolved from AXLocalePolicy's LabelSets (canonical
        // "Navigate" / "Set Locators…", KO variants "탐색" / "로케이터 설정…") instead of
        // hard-coding one locale's literal.
        let barResolution = AppleScriptMenuResolution.menuBarItem(
            AXLocalePolicy.navigateMenuBar,
            variableName: "barName",
            notFoundError: "NAVIGATE_MENU_BAR_NOT_FOUND"
        )
        let itemResolution = AppleScriptMenuResolution.menuItem(
            AXLocalePolicy.setLocatorsMenuItem,
            under: "menu bar item barName of menu bar 1",
            variableName: "itemName",
            notFoundError: "SET_LOCATORS_ITEM_NOT_FOUND"
        )
        return """
        tell application "System Events"
            tell \(logicProAppleScript.systemEventsProcessTarget)
                set frontmost to true
                delay 0.2
                try
                    \(barResolution)
                    \(itemResolution)
                    click menu item itemName of menu 1 of menu bar item barName of menu bar 1
                on error
                    return "no-menu"
                end try
                delay 0.3
                keystroke "\(startPos)"
                key code 48   -- Tab
                delay 0.1
                keystroke "\(endPos)"
                delay 0.1
                key code 36   -- Return
                delay 0.2
                return "ok"
            end tell
        end tell
        """
    }

    static func runCycleRangeFallbackScript(startPos: String, endPos: String) -> Bool {
        let script = cycleRangeLocatorScript(startPos: startPos, endPos: endPos)
        guard case let .completed(output) = BoundedProcessRunner.run(
            executable: "/usr/bin/osascript",
            arguments: ["-e", script],
            timeout: 5.0,
            outputLimitBytes: 4 * 1024
        ), output.exitCode == 0 else {
            return false
        }
        let result = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return result == "ok"
    }

    // MARK: - Control-bar playhead position helper

    /// Set the playhead to a specific bar through Logic's `탐색 → 이동 → 위치…`
    /// dialog. The Control Bar's `bar` slider is deliberately not used as a
    /// fallback: in Logic 12.3 its AX value is a relative increment rather than
    /// an absolute musical bar number.
    /// Accepts `{"bar": Int}` or `{"position": "B.B.S.S"}`.
    /// #109: set the arrange horizontal zoom to `level` (1...10) by writing the
    /// Horizontal-Zoom AXSlider (range 0...1, level 1 = fully out, 10 = fully
    /// in) and reading it back. Returns verified State A on a confirmed write,
    /// State B if the read-back can't confirm it. If the slider can't be found,
    /// returns a plain (non-terminal) error so the router falls back to the
    /// key-command channel.
    static func defaultSetZoomLevel(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production
    ) -> ChannelResult {
        let axis = params["axis"] ?? "horizontal"
        guard axis == "horizontal" || axis == "vertical" else {
            return .error(HonestContract.encodeStateC(error: .invalidParams,
                hint: "set_zoom axis must be horizontal or vertical"))
        }
        if axis == "vertical" {
            return defaultSetVerticalZoomLevel(params: params, runtime: runtime)
        }
        // Malformed input fails closed as terminal State C: a bad level must NOT
        // fall through to the key-command channel (which doesn't validate and
        // would fire a generic zoom). Mirrors gotoPositionViaBarSlider's guard.
        guard let levelStr = params["level"], let level = Int(levelStr), (1...10).contains(level) else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "nav.set_zoom_level requires 'level' (Int 1..10)",
                extras: ["operation": "nav.set_zoom"]
            ))
        }
        // Slider absent is NOT terminal: plain error lets the router fall back to
        // the key-command / CGEvent channels.
        guard let slider = AXLogicProElements.findHorizontalZoomSlider(runtime: runtime) else {
            return .error("Horizontal Zoom slider not found — falling back to key command")
        }
        let target = Double(level - 1) / 9.0
        let before = AXValueExtractors.extractSliderValue(slider, runtime: runtime.ax)
        _ = AXValueExtractors.setSliderValue(slider, target, runtime: runtime.ax)
        usleep(120_000)
        let after = AXValueExtractors.extractSliderValue(slider, runtime: runtime.ax)
        let extras: [String: Any] = [
            "operation": "nav.set_zoom",
            "axis": "horizontal",
            "level": level,
            "requested": target,
            "observed_before": before ?? NSNull(),
            "observed": after ?? NSNull(),
            "observed_after": after ?? NSNull(),
            "verify_source": "ax_zoom_slider",
        ]
        if let after, abs(after - target) < 0.02 {
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        return .success(HonestContract.encodeStateB(
            reason: after == nil ? .readbackUnavailable : .readbackMismatch,
            extras: extras
        ))
    }

    /// #440 D: the same precondition the CGEvent channel applies. Measured on the release artifact,
    /// driving this from the background lands on the wrong bar — requested 1.1.1.1, observed 3.3.1.1
    /// and 2.3.1.1 on two runs, against 2/2 exact hits with Logic frontmost — so the playhead moves
    /// before anything can tell it went wrong. The seams carry production defaults; tests inject.
    static func gotoPositionViaBarSlider(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production,
        isFrontmost: @Sendable () -> Bool = ProcessUtils.Runtime.production.logicIsFrontmost,
        activateLogic: @Sendable () -> Bool = ProcessUtils.Runtime.production.activateLogicPro,
        sleepMicros: @Sendable (UInt32) -> Void = { usleep($0) },
        observeFrontmost: (@Sendable () -> ProcessUtils.KeyboardOwnershipObservation)? = nil,
        executeDialogScript: (@Sendable (String) async -> ChannelResult)? = nil,
        reconcileAfterDialogExecutionFailure: (@Sendable () async -> Bool)? = nil,
        createDialogIssuanceLedger: @escaping @Sendable () -> DialogIssuanceLedger? = DialogIssuanceLedger.create,
        dialogExecutionLockPath: String = AccessibilityChannel.goToPositionDialogExecutionLockPath
    ) async -> ChannelResult {
        var requestedPosition: String? = nil
        if let barStr = params["bar"], let b = Int(barStr) {
            guard (1...TransportDispatcher.maxGotoBar).contains(b) else {
                return .error(HonestContract.encodeStateC(
                    error: .invalidParams,
                    hint: "goto_position requires 'bar' (Int 1..\(TransportDispatcher.maxGotoBar)) or 'position' (B.B.S.S)"
                ))
            }
            requestedPosition = "\(b).1.1.1"
        } else if let pos = params["position"] {
            if pos.contains(":") {
                return .error("AX gotoPosition cannot handle timecode (use MCU mmc_locate)")
            }
            let parts = pos.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 4,
                  let b = Int(parts[0]), (1...TransportDispatcher.maxGotoBar).contains(b),
                  let beat = Int(parts[1]), (1...16).contains(beat),
                  let subdivision = Int(parts[2]), (1...16).contains(subdivision),
                  let tick = Int(parts[3]), (1...999).contains(tick)
            else {
                return .error(HonestContract.encodeStateC(
                    error: .invalidParams,
                    hint: "goto_position requires 'bar' (Int 1..\(TransportDispatcher.maxGotoBar)) or 'position' (B.B.S.S)"
                ))
            }
            // Keep the caller's complete request. The dialog must never silently replace its
            // beat/subdivision/tick components with defaults.
            requestedPosition = "\(b).\(beat).\(subdivision).\(tick)"
        }
        guard let requestedPosition
        else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "goto_position requires 'bar' (Int 1..\(TransportDispatcher.maxGotoBar)) or 'position' (B.B.S.S)"
            ))
        }

        var baseExtras: [String: Any] = ["requested": requestedPosition]

        // Refuse before touching anything: a non-ready result means nothing has been actuated, so
        // the caller can retry without wondering whether the playhead already moved.
        // Do not infer an observer from runtime here: a caller's explicit Bool seam owns its
        // fake gate. Production dispatch passes its observer explicitly.
        let observedPreparation = FrontmostGate.prepareObserved(
            observe: observeFrontmost, isFrontmost: isFrontmost,
            activate: activateLogic, sleepMicros: sleepMicros
        )
        let preparation = observedPreparation.preparation
        baseExtras.merge(observedPreparation.diagnosticExtras) { _, new in new }
        guard preparation.isReady else {
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "goto_position terminated because automatic Logic keyboard ownership preparation "
                    + "failed; preparation may have attempted to activate Logic, but no dialog or position "
                    + "mutation occurred. The fixed ownership reason is in frontmost_observation.reason when observed.",
                extras: baseExtras.merging([
                    "operation": "transport.goto_position",
                    "method": "ax_goto_position_dialog",
                    "frontmost_preparation": preparation.rawValue,
                    "write_attempted": false,
                    "safe_to_retry": false,
                    "automatic_frontmost_attempts_exhausted": true,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                ]) { _, new in new }
            ))
        }
        // Record it on the success paths too: a receipt that only mentions the gate when it refuses
        // cannot show that a successful run had to bring Logic forward first.
        baseExtras["frontmost_preparation"] = preparation.rawValue

        // An absence/appearance transition can identify this run's modal only while another server
        // process is not performing the same protocol. This advisory lock is released by the OS if
        // its owner exits; a contender refuses before any leaf click rather than sharing a dialog.
        // `executeDialogScript` is the unit-test-only protocol seam. Production callers use the
        // runtime executor and therefore always take the cross-process ownership lock.
        let dialogExecutionLock = executeDialogScript == nil
            ? GoToPositionDialogExecutionLock.acquire(path: dialogExecutionLockPath)
            : nil
        guard executeDialogScript != nil || dialogExecutionLock != nil else {
            return .error(HonestContract.encodeStateC(
                error: .mutatingOperationInProgress,
                hint: "goto_position terminated before mutation because another request owns the "
                    + "modal-dialog protocol; no dialog or position mutation occurred after keyboard "
                    + "ownership preparation. The active request remains the automatic owner of "
                    + "dialog resolution.",
                extras: baseExtras.merging([
                    "operation": "transport.goto_position",
                    "method": "dialog",
                    "write_attempted": false,
                    "safe_to_retry": true,
                    "automatic_recovery_owner": "active_goto_position_request",
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                ]) { _, new in new }
            ))
        }
        defer { dialogExecutionLock?.release() }

        // The AX runtime owns the script seam. Calling `AppleScriptChannel` here would make a
        // custom runtime only partially injectable and could run a real Logic dialog in a unit
        // test. Production retains this route's measured eight-second budget; a custom runtime
        // without a timeout-specific override delegates to its injected `executeAppleScript`.
        // A debug build started with the #942 live-hold directory replaces the script and nothing
        // else, after the lock and the baseline (`AccessibilityChannel+GotoPostLeafLiveHold.swift`).
        let dialogScriptExecutor: @Sendable (String) async -> ChannelResult
        if let executeDialogScript {
            dialogScriptExecutor = executeDialogScript
        } else if let liveHold = postLeafLiveHoldExecutorFromEnvironment() {
            dialogScriptExecutor = liveHold
        } else {
            dialogScriptExecutor = { script in
                await runtime.executeAppleScriptWithTimeout(script, 8.0)
            }
        }
        // Reconciliation is part of the same injected runtime as dialog execution. Otherwise a
        // fake runtime that omits this optional test seam can launch live osascript while cleaning
        // up a deliberately failed fixture.
        let dialogFailureReconciler: @Sendable (DialogFailureReconciliation) async -> Bool
        if let reconcileAfterDialogExecutionFailure {
            dialogFailureReconciler = { _ in await reconcileAfterDialogExecutionFailure() }
        } else {
            dialogFailureReconciler = { reconciliation in
                return await observeAndClearStrayGoToPositionUI(
                    reconciliation: reconciliation,
                    executeScript: { script, timeout in
                        await runtime.executeAppleScriptWithTimeout(script, timeout)
                    }
                ) == .closed
            }
        }
        // #942. The Logic-owned window numbers on screen before the script runs, read from the
        // same list the post-leaf settlement reads, so a window that is there afterwards and was
        // not here is one the leaf click left behind. Read after the lock: the lock is what makes
        // "appeared since" this run's own. nil is a list that did not come back, and the settlement
        // then reports the dialog unreadable rather than absent.
        let postLeafBaseline: Set<Int>? = {
            guard let logicPID = runtime.logicProPID(), let windows = runtime.onScreenWindowList() else {
                return nil
            }
            return Set(LogicOnScreenWindows.logicOwned(windows, logicPID: logicPID).map(\.number))
        }()
        let dialogResult = await gotoPositionViaDialog(
            position: requestedPosition,
            executeScript: dialogScriptExecutor,
            reconcileAfterExecutionFailure: dialogFailureReconciler,
            createIssuanceLedger: createDialogIssuanceLedger
        )
        // Every dialog-route result describes the same menu actuation, including clean post-leaf
        // fallthrough. Attach its evidence before choosing State B or C.
        var dialogRouteExtras = baseExtras
        if case let .failed(classification, _) = dialogResult {
            dialogRouteExtras.merge(classification.menuActuationReceiptFields) { _, new in new }
        }
        // #942. The fourteen results that returned without observing the menu are followed by one
        // in-process reading of the screen and at most the action that reading permits; the
        // receipt carries what was read, sent and read again. The refusal each result reaches is
        // untouched: `dialog_cleanup`, `menu_state`, `safe_to_retry` and `fallback_unsafe` still
        // say what the script observed, and this object says what the parent observed after it.
        if case let .failed(classification, _) = dialogResult,
           classification.requiresPostLeafScreenSettlement {
            let settlement = settlePostLeafScreen(
                baseline: postLeafBaseline, runtime: runtime, policy: .current, sleepMicros: sleepMicros
            )
            dialogRouteExtras.merge(settlement.receiptFields) { _, new in new }
        }
        if case let .driven(payload) = dialogResult {
            // The dialog rung builds its own envelope, so without this the same operation reports
            // the frontmost gate on one path and stays silent on the other — a receipt field you
            // cannot rely on is worse than none.
            return .success(mergingJSONFields(
                payload, fields: ["frontmost_preparation": preparation.rawValue]
                    .merging(observedPreparation.diagnosticExtras) { _, new in new }
            ))
        }
        if case let .failed(classification, scriptResult) = dialogResult,
           classification.requiresFallbackSuppression {
            // A normal global-input result or a dead child after a durable UI/input boundary leaves
            // the target indeterminate, so another position actuator remains unsafe. The boundary
            // does not prove a Return was sent: only a normal script result can claim a submission.
            let dialogState = classification.dialogCleanupObservedClosed ? "closed" : "unobserved"
            var extras = dialogRouteExtras.merging([
                "operation": "transport.goto_position",
                "method": "dialog",
                "dialog_route_outcome": classification.diagnosticLabel,
                "dialog_actuation_attempted": classification.dialogActuationMayHaveOccurred,
                "dialog_cleanup": dialogState,
                // The menu half, which this receipt did not carry: a menu the reconciliation pass
                // closed after a post-leaf menu refusal went unreported here (#999).
                "menu_state": classification.menuObservation.rawValue,
                "safe_to_retry": false,
                "fallback_unsafe": true,
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
            ]) { _, new in new }
            if let scriptResult { extras["dialog_script_result"] = scriptResult }
            switch classification.globalInputEvidence {
            case .attempted:
                extras["dialog_input_attempted"] = true
                if let inputBoundary = classification.globalInputBoundary {
                    extras["dialog_input_boundary"] = inputBoundary.rawValue
                }
                extras["dialog_input_target"] = "unknown"
                // The marker is written before the global event. A child can die immediately
                // afterwards, so this is deliberately conservative rather than a claim that the
                // observed Go To Position window consumed the input.
                extras["write_attempted"] = true
            case .indeterminate:
                // A durable marker is written before a global key, not after it. A dead child
                // can leave that marker without ever reaching the key (including when no child
                // spawned), so preserve the uncertainty instead of calling it an attempt.
                extras["dialog_input_indeterminate"] = true
                if let inputBoundary = classification.globalInputBoundary {
                    extras["dialog_input_boundary"] = inputBoundary.rawValue
                }
                extras["dialog_input_target"] = "unknown"
                extras["write_attempted_indeterminate"] = true
            case .notAttempted:
                break
            }
            switch classification.dialogSubmissionEvidence {
            case .attempted:
                extras["dialog_submission_attempted"] = true
                extras["write_attempted"] = true
            case .indeterminate:
                extras["dialog_submission_indeterminate"] = true
            case .notAttempted where classification.globalInputEvidence
                != GotoPositionDialogResultClassification.DialogInputEvidence.notAttempted:
                // The completed script proved it did not advance to RETURN_ARMED, but an earlier
                // global key may already have changed whichever target owned focus.
                extras["dialog_submission_attempted"] = false
            case .notAttempted:
                extras["dialog_submission_indeterminate"] = true
            }
            return .success(HonestContract.encodeStateB(
                reason: .readbackUnavailable,
                extras: extras
            ))
        }
        if case let .failed(classification, _) = dialogResult,
           classification.requiresUnsafeUIRefusal {
            // The normal script proved no Return was sent, but could not prove that the menu or
            // dialog closed. Do not let an unknown focus target receive any later position write.
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "The Go To Position menu or dialog was not observed closed; no later position route was attempted.",
                extras: dialogRouteExtras.merging([
                    "operation": "transport.goto_position",
                    "method": "dialog",
                    "dialog_route_outcome": classification.diagnosticLabel,
                    "menu_state": classification.menuObservation.rawValue,
                    "dialog_actuation_attempted": classification.dialogActuationMayHaveOccurred,
                    // Stated on this path too, and stated as false. The refusal above is about
                    // cleanup, not about submission: a caller reading only `dialog_actuation_
                    // attempted` cannot tell "we opened the dialog and never typed into it" from
                    // "we typed and cannot confirm". A field that appears on one refusal and is
                    // absent on the neighbouring one is not a contract.
                    "dialog_submission_attempted": false,
                    "dialog_cleanup": classification.dialogCleanupObservedClosed ? "closed" : "unobserved",
                    "write_attempted": false,
                    "safe_to_retry": false,
                    "fallback_unsafe": true,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                ]) { _, new in new }
            ))
        }

        if case let .failed(classification, _) = dialogResult {
            dialogRouteExtras["dialog_route_outcome"] = classification.diagnosticLabel
        }

        // Logic Pro 12.3 exposes the `bar` control as a relative increment, not an absolute musical
        // bar number. This route neither resolved nor wrote a position slider, so do not label this
        // failure as a slider write. A non-terminal State C lets independently position-capable
        // later channels run.
        return .error(HonestContract.encodeStateC(
            error: .notSupported,
            hint: "The Go To Position dialog did not submit a position, and no alternative position route was taken.",
            extras: dialogRouteExtras.merging([
                "operation": "transport.goto_position",
                "position_route": "unavailable",
                "unobserved_position_components": ["bar", "beat", "subdivision", "tick"],
                "unexpressed_position_components": ["bar", "beat", "subdivision", "tick"],
                "write_attempted": false,
                "safe_to_retry": true,
            ]) { _, new in new }
        ))
    }

    /// Move the playhead to `bar` via Logic Pro 12's `탐색 → 이동 → 위치…`
    /// (Navigate → Go To → Position) dialog. Reliable because the dialog auto-
    /// extends project length; however the menu item is disabled when no
    /// regions exist yet, in which case the caller may use another position-capable channel.
    /// Adds diagnostic fields to an already-encoded JSON envelope, leaving it untouched if it cannot be
    /// parsed — a receipt is never worth corrupting to annotate.
    private static func mergingJSONFields(_ payload: String, fields: [String: Any]) -> String {
        guard let data = payload.data(using: .utf8),
              var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return payload }
        obj.merge(fields) { _, new in new }
        guard let merged = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let text = String(data: merged, encoding: .utf8)
        else { return payload }
        return text
    }

    /// Every server process of this user shares this one file; that sharing is what makes the lock
    /// cross-process. A test that reaches the lock passes its own path instead, because any holder of
    /// this file -- another checkout's test run, or a running server -- refuses the test's call.
    static var goToPositionDialogExecutionLockPath: String {
        MachineLockDirectory.url
            .appendingPathComponent("logic-pro-mcp-goto-position-dialog.lock").path
    }

    /// Cross-process ownership for the absence → leaf → appearance transition. The advisory POSIX
    /// lock cannot be re-entered by a second MCP server process and the kernel releases it if the
    /// owner exits, so a dead server cannot leave a stale dialog-ownership claim behind.
    final class GoToPositionDialogExecutionLock {
        private let fileDescriptor: Int32

        private init(fileDescriptor: Int32) {
            self.fileDescriptor = fileDescriptor
        }

        static func acquire(path: String) -> GoToPositionDialogExecutionLock? {
            let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else { return nil }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                close(descriptor)
                return nil
            }
            return GoToPositionDialogExecutionLock(fileDescriptor: descriptor)
        }

        func release() {
            flock(fileDescriptor, LOCK_UN)
            close(fileDescriptor)
        }
    }

    /// The one source of truth for every `MENU_PICK_FAILED` refusal that says menu cleanup was
    /// not observed. The descriptor is emitted at each site rather than spelling the AppleScript
    /// return inline, so adding a site requires declaring whether it is before or after the leaf.
    struct MenuCleanupRefusalSite: Sendable {
        let identifier: String

        /// A pre-leaf site cannot own a Go To Position dialog, so its Swift caller may use the
        /// menu-only reconciliation path. This is data rather than an inference from AppleScript
        /// spelling or source position.
        let emittedBeforeLeafClick: Bool

        static let localeResolution = Self(
            identifier: "locale_resolution", emittedBeforeLeafClick: true
        )
        static let enabledRead = Self(
            identifier: "enabled_read", emittedBeforeLeafClick: true
        )
        static let revalidation = Self(
            identifier: "revalidation", emittedBeforeLeafClick: true
        )
        static let issuanceLedger = Self(
            identifier: "issuance_ledger", emittedBeforeLeafClick: true
        )

        static let refusalPrefix = "MENU_PICK_FAILED: menu cleanup was not observed"

        /// Keep an emitted marker beside the return so tests can check the declared sites and the
        /// generated script correspond one-for-one without parsing AppleScript expressions.
        var appleScript: String {
            """
            -- MENU_CLEANUP_REFUSAL_SITE: \(identifier)
            return "\(Self.refusalPrefix)" & my menuCleanupActuationContext(menuActuationAttempted) & " (" & cleanupState & ")"
            """
        }
    }

    static let menuCleanupRefusalSites = [
        MenuCleanupRefusalSite.localeResolution,
        .enabledRead,
        .revalidation,
        .issuanceLedger,
    ]

    /// #942. Every post-leaf return that closes the Go To Position dialog and then the menu before
    /// its own result. The script reaches the menu refusal only after it observed the dialog
    /// CLOSED, so the Swift caller can reconcile the menu alone; the dialog refusal carries no
    /// such observation and is not reconciled. Declared once, like `MenuCleanupRefusalSite`, so
    /// the twelve sites cannot drift apart in wording or in what they close first.
    struct PostLeafCleanupSite: Sendable {
        let identifier: String
        /// The result the site reports, up to the refusal text. The parser classifies on it.
        let resultPrefix: String

        /// The phrase every post-leaf cleanup refusal carries, and the one `postLeafCleanup` looks
        /// for. Declared once so the emitter and the parser cannot drift apart (#1028).
        static let notObservedMarker = "cleanup was not observed"
        static let dialogRefusal = ": dialog " + notObservedMarker
        static let menuRefusal = ": menu " + notObservedMarker

        static let leafClickError = Self(
            identifier: "leaf_click_error", resultPrefix: "DIALOG_ACTUATION_ISSUED"
        )
        static let dialogNotReady = Self(
            identifier: "dialog_not_ready", resultPrefix: "DIALOG_ACTUATION_ISSUED"
        )
        static let selectAllLedger = Self(
            identifier: "select_all_ledger", resultPrefix: "DIALOG_SUBMISSION_NOT_ISSUED"
        )
        static let selectAllFocus = Self(
            identifier: "select_all_focus", resultPrefix: "DIALOG_SUBMISSION_NOT_ISSUED"
        )
        static let selectAllError = Self(
            identifier: "select_all_error", resultPrefix: "DIALOG_INPUT_ISSUED: SELECT_ALL_ARMED"
        )
        static let positionLedger = Self(
            identifier: "position_ledger", resultPrefix: "DIALOG_INPUT_ISSUED: SELECT_ALL_ARMED"
        )
        static let positionFocus = Self(
            identifier: "position_focus", resultPrefix: "DIALOG_INPUT_ISSUED: SELECT_ALL_ARMED"
        )
        static let positionError = Self(
            identifier: "position_error", resultPrefix: "DIALOG_INPUT_ISSUED: POSITION_INPUT_ARMED"
        )
        static let returnLedger = Self(
            identifier: "return_ledger", resultPrefix: "DIALOG_INPUT_ISSUED: POSITION_INPUT_ARMED"
        )
        static let returnFocus = Self(
            identifier: "return_focus", resultPrefix: "DIALOG_INPUT_ISSUED: POSITION_INPUT_ARMED"
        )
        static let returnError = Self(
            identifier: "return_error", resultPrefix: "DIALOG_SUBMISSION_ISSUED"
        )
        static let postReturnState = Self(
            identifier: "post_return_state", resultPrefix: "DIALOG_SUBMISSION_ISSUED"
        )

        var appleScript: String {
            """
            -- POST_LEAF_CLEANUP_SITE: \(identifier)
            set dialogCleanupState to my dismissOpenGoToPositionDialog(logicProcess, observedGoToPositionDialog, preLeafGoToPositionWindows, preLeafGoToPositionWindowCount)
            if dialogCleanupState is not "CLOSED" then
                return "\(resultPrefix)\(Self.dialogRefusal) (" & dialogCleanupState & ")"
            end if
            set cleanupState to my dismissOpenMenu(logicProcess, true)
            if cleanupState is not "CLOSED" then
                return "\(resultPrefix)\(Self.menuRefusal)" & my menuCleanupActuationContext(menuActuationAttempted) & " (" & cleanupState & ")"
            end if
            """
        }
    }

    static let postLeafCleanupSites = [
        PostLeafCleanupSite.leafClickError,
        .dialogNotReady,
        .selectAllLedger,
        .selectAllFocus,
        .selectAllError,
        .positionLedger,
        .positionFocus,
        .positionError,
        .returnLedger,
        .returnFocus,
        .returnError,
        .postReturnState,
    ]

    /// The script is internal so the menu-validation regression tests can assert the
    /// exact generated AppleScript ordering without invoking Logic Pro.
    static func gotoPositionViaDialogAppleScript(bar: Int) -> String {
        gotoPositionViaDialogAppleScript(position: "\(bar).1.1.1")
    }

    /// Observes how the dialog ends after Return, and sends nothing while it does.
    ///
    /// Only CLOSED ends the wait. The state handler proves the window exists and then reads its
    /// name, subrole and AXModal one by one, so a dialog closing between those reads answers
    /// UNREADABLE, and a window list caught mid-close answers UNIDENTIFIED. The wait used to stop
    /// at the first answer that was not OPEN, which reported a normal close as a failed submission
    /// (#1974). `postReturnTrace` keeps every change of state; the read taken after the bound says
    /// whether the dialog closed by itself before cleanup pressed anything.
    static let postReturnCloseWaitAppleScript = """
    -- A normal Return reply is not proof Logic consumed it: observe this exact modal, for at most
    -- 40 reads 0.05 s apart (#1601), before returning OK.
    set dialogPostReturnState to my goToPositionDialogState(logicProcess, observedGoToPositionDialog, preLeafGoToPositionWindows, preLeafGoToPositionWindowCount)
    set postReturnTrace to dialogPostReturnState
    repeat 40 times
        if dialogPostReturnState is "CLOSED" then exit repeat
        delay 0.05
        set previousPostReturnState to dialogPostReturnState
        set dialogPostReturnState to my goToPositionDialogState(logicProcess, observedGoToPositionDialog, preLeafGoToPositionWindows, preLeafGoToPositionWindowCount)
        if dialogPostReturnState is not previousPostReturnState then set postReturnTrace to postReturnTrace & ">" & dialogPostReturnState
    end repeat
    if dialogPostReturnState is not "CLOSED" then
        set postReturnTrace to postReturnTrace & " before_cleanup=" & (my goToPositionDialogState(logicProcess, observedGoToPositionDialog, preLeafGoToPositionWindows, preLeafGoToPositionWindowCount))
    end if
    """

    /// The optional ledger is owned by the Swift parent, not by `osascript`. The child advances it
    /// immediately *before* each irreversible UI boundary so a timeout cannot erase the fact that
    /// the child may already have issued it.
    static func gotoPositionViaDialogAppleScript(
        position: String,
        issuanceLedgerPath: String? = nil,
        preLeafWindowSnapshotPath: String? = nil
    ) -> String {
        // Poll for the dialog's presence instead of relying on a fixed delay.
        // Without this guard, a slow machine (>500ms to render the dialog) would
        // send Cmd+A to the arrange area, selecting all regions unexpectedly.
        let logicProAppleScript = LogicProTarget.appleScriptTarget()
        let ledgerPath = issuanceLedgerPath ?? ""
        let snapshotPath = preLeafWindowSnapshotPath ?? ""
        // #519: bar/item/leaf names for the Navigate > Go To > Position… chain are resolved
        // from AXLocalePolicy's LabelSets instead of a hard-coded EN/KO literal pair. Each
        // resolution is read-only (no click) and raises a distinct error identifier the
        // enclosing `try` block below turns into the existing "MENU_NOT_FOUND: <id>" refusal.
        let navigateBarResolution = AppleScriptMenuResolution.menuBarItem(
            AXLocalePolicy.navigateMenuBar,
            variableName: "barName",
            notFoundError: "NAVIGATE_MENU_BAR_NOT_FOUND"
        )
        let goToItemResolution = AppleScriptMenuResolution.menuItem(
            AXLocalePolicy.goToMenuItem,
            under: "menu bar item barName of menu bar 1",
            variableName: "goToName",
            notFoundError: "GO_TO_MENU_ITEM_NOT_FOUND"
        )
        let positionItemResolution = AppleScriptMenuResolution.menuItem(
            AXLocalePolicy.goToPositionMenuItem,
            under: "menu item goToName of menu 1 of menu bar item barName of menu bar 1",
            variableName: "positionName",
            notFoundError: "POSITION_MENU_ITEM_NOT_FOUND"
        )
        // #892: the localized Cancel of this modal, resolved from AXLocalePolicy.cancelButton
        // rather than from three literals. The three were `Cancel`, `취소` and `キャンセル`, so a
        // Logic running in German, Spanish, French, Italian, Portuguese or either Chinese found no
        // button and every cleanup fell through to Escape -- which only actuates while the dialog
        // holds focus and actuates whatever is focused when it does not. `notFoundError: nil`
        // because this caller BRANCHES on not-found; raising would turn a defined fallback into
        // the same `UNREADABLE` an AX failure produces.
        let cancelResolution = AppleScriptMenuResolution.candidateResolution(
            elementKeyword: "button",
            labelSet: AXLocalePolicy.cancelButton,
            existsSuffix: " of dialogWindow",
            variableName: "cancelName",
            notFoundError: nil
        )
        return """
        -- A selected menu-bar item is the AX observation that one of Logic's
        -- menus is currently open. Return UNREADABLE rather than treating a
        -- failed read as a clean menu state.
        on menuOpenState(theProcess)
            using terms from application "System Events"
                tell theProcess
                    try
                        repeat with menuBarItem in every menu bar item of menu bar 1
                            if selected of menuBarItem then return "OPEN"
                        end repeat
                        return "CLOSED"
                    on error
                        return "UNREADABLE"
                    end try
                end tell
            end using terms from
        end menuOpenState

        -- Check the global owner on both sides of the menu observation immediately before
        -- Escape. System Events cannot make those reads atomic with the global key, but this
        -- bracket rejects a handoff that happens while resolving the menu and leaves only the
        -- irreducible interval after the final read.
        on menuEscapeFocusState(theProcess)
            using terms from application "System Events"
                tell theProcess
                    try
                        set logicWasFrontmost to frontmost
                        if logicWasFrontmost is not true then return "NOT_FRONTMOST"
                        set menuState to my menuOpenState(theProcess)
                        if menuState is not "OPEN" then return menuState
                        set logicIsStillFrontmost to frontmost
                        if logicIsStillFrontmost is not true then return "NOT_FRONTMOST"
                        return "FOCUSED"
                    on error
                        return "UNREADABLE"
                    end try
                end tell
            end using terms from
        end menuEscapeFocusState

        -- Never claim that Escape cleaned up a menu until AXSelected says so.
        -- Three attempts are enough to cover a menu/submenu chain without
        -- turning a failed close into an unbounded retry.
        -- `knownOpen` says whether THIS run has itself confirmed opening some part of the menu
        -- chain -- either by issuing its resolved leaf (the post-actuation callers), or, for the
        -- #921 forced revalidation pass, by observing `selected` of the
        -- top-level menu bar item go true after this run's own click (the `dismissOpenMenu(_,
        -- revalidated)` caller, which runs before any leaf and before a dialog is ever considered).
        -- Before that boundary, UNREADABLE returns without Escape because unknown focus might be an
        -- unrelated dialog/edit; the caller must refuse rather than treating the missing read as
        -- clean. Once knownOpen is true, this handler reaches its focus-gated re-read even when the
        -- initial state read was UNREADABLE, but that re-read can itself return UNREADABLE or
        -- NOT_FRONTMOST without sending Escape. A known-actuation, not-CLOSED result is therefore
        -- reconciled by Swift through the separate observation-gated menu loop, never by a blind
        -- Escape from this script.
        on dismissOpenMenu(theProcess, knownOpen)
            set menuState to my menuOpenState(theProcess)
            if menuState is "CLOSED" then return "CLOSED"
            if menuState is "UNREADABLE" and not knownOpen then return "UNREADABLE"
            if menuState is not "OPEN" and menuState is not "UNREADABLE" then return menuState
            repeat 3 times
                set menuFocusState to my menuEscapeFocusState(theProcess)
                if menuFocusState is not "FOCUSED" then return menuFocusState
                using terms from application "System Events"
                    tell theProcess to key code 53
                end using terms from
                delay 0.1
                set menuState to my menuOpenState(theProcess)
                if menuState is "CLOSED" then return "CLOSED"
                if menuState is "UNREADABLE" then return "OPEN_UNREADABLE"
                if menuState is not "OPEN" then return menuState
            end repeat
            return "OPEN"
        end dismissOpenMenu

        -- The parent creates this file before launching osascript and reads it after the child
        -- exits or is killed. Write a sibling temporary file and atomically rename it over the
        -- ledger: killing the child during a marker update must leave the prior conservative
        -- marker intact, never truncate the ledger to an empty/unknown value.
        on recordDialogIssuance(stage, ledgerPath)
            if ledgerPath is "" then return true
            set temporaryLedgerPath to ""
            try
                set temporaryLedgerPath to do shell script "/usr/bin/mktemp " & quoted form of (ledgerPath & ".tmp.XXXXXX")
                do shell script "/usr/bin/printf %s " & quoted form of stage & " > " & quoted form of temporaryLedgerPath & " && /bin/mv -f " & quoted form of temporaryLedgerPath & " " & quoted form of ledgerPath
                return true
            on error
                if temporaryLedgerPath is not "" then
                    try
                        do shell script "/bin/rm -f " & quoted form of temporaryLedgerPath
                    end try
                end if
                return false
            end try
        end recordDialogIssuance

        -- The timeout reconciler runs in a fresh osascript process. Persist readable known-dialog
        -- and total-window counts immediately before the leaf click. Window IDs are not readable
        -- in Logic Pro, and names/geometry are neither stable identities nor safe serialized data.
        -- An unavailable snapshot is intentionally not a clean empty snapshot.
        -- The total window count is independent evidence for the title whitelist: a window whose
        -- localized title we do not yet know must not disappear into a zero known-dialog count.
        on recordPreLeafGoToPositionWindowSnapshot(matchingGoToPositionDialogCount, totalWindowCount, snapshotPath)
            if snapshotPath is "" then return true
            set temporarySnapshotPath to ""
            try
                set snapshotText to "READY" & linefeed & (matchingGoToPositionDialogCount as text) & linefeed & (totalWindowCount as text)
                set temporarySnapshotPath to do shell script "/usr/bin/mktemp " & quoted form of (snapshotPath & ".tmp.XXXXXX")
                do shell script "/usr/bin/printf %s " & quoted form of snapshotText & " > " & quoted form of temporarySnapshotPath & " && /bin/mv -f " & quoted form of temporarySnapshotPath & " " & quoted form of snapshotPath
                return true
            on error
                if temporarySnapshotPath is not "" then
                    try
                        do shell script "/bin/rm -f " & quoted form of temporarySnapshotPath
                    end try
                end if
                return false
            end try
        end recordPreLeafGoToPositionWindowSnapshot

        -- Appending this context lets the Swift receipt distinguish an unsafe
        -- entry cleanup (no operation actuation) from an unsafe cleanup after a
        -- menu click. It is deliberately attached only to refusal results.
        on menuCleanupActuationContext(menuActuationAttempted)
            if menuActuationAttempted then return " after menu actuation"
            return ""
        end menuCleanupActuationContext

        -- Logic 12.3 measures Go To Position as AXFloatingWindow with AXModal=true.
        -- These measured subroles remain the KNOWN, operable set. Exact-title windows outside
        -- that set are deliberately handled by goToPositionDialogState as possibly blocking;
        -- this matcher must not turn an unfamiliar future subrole into an input target.
        on knownGoToPositionDialogSubrole(dialogSubrole)
            if dialogSubrole is "AXFloatingWindow" or dialogSubrole is "AXDialog" or dialogSubrole is "AXSystemDialog" then return true
            return false
        end knownGoToPositionDialogSubrole

        \(goToPositionDialogTitleHandlerAppleScript())

        -- Count only windows that satisfy the measured input-target predicate. All properties used
        -- here are readable from Logic Pro; errors are intentionally fail-closed. This numeric
        -- observation is stable when a window moves and cannot embed a project/window title.
        on goToPositionDialogCount(theProcess)
            using terms from application "System Events"
                tell theProcess
                    try
                        set matchingWindowCount to 0
                        repeat with dialogWindow in every window
                            set dialogTitle to name of dialogWindow
                            if my knownGoToPositionDialogTitle(dialogTitle) then
                                set dialogSubrole to subrole of dialogWindow
                                if my knownGoToPositionDialogSubrole(dialogSubrole) then
                                    set dialogIsModal to value of attribute "AXModal" of dialogWindow
                                    if dialogIsModal is true then set matchingWindowCount to matchingWindowCount + 1
                                end if
                            end if
                        end repeat
                        return matchingWindowCount
                    on error
                        return "UNREADABLE"
                    end try
                end tell
            end using terms from
        end goToPositionDialogCount

        -- This count-based relation replaces unreadable per-window IDs. Equality or a decrease
        -- means no matching dialog has appeared since the pre-leaf observation; only an increase
        -- can establish a new matching dialog.
        on windowWasPresentBefore(currentGoToPositionDialogCount, preLeafGoToPositionDialogCount)
            if currentGoToPositionDialogCount is "UNREADABLE" then return "UNREADABLE"
            if preLeafGoToPositionDialogCount is "UNREADABLE" then return "UNREADABLE"
            if currentGoToPositionDialogCount is less than or equal to preLeafGoToPositionDialogCount then return true
            return false
        end windowWasPresentBefore

        -- Keep this in-process count only to preserve the terminal outcome for a newly opened
        -- window that is not an operable Go To Position dialog. It is never serialized or treated
        -- as an identity: a count increase merely refuses input rather than naming a target.
        on goToPositionWindowCount(theProcess)
            using terms from application "System Events"
                tell theProcess
                    try
                        return count of every window
                    on error
                        return "UNREADABLE"
                    end try
                end tell
            end using terms from
        end goToPositionWindowCount

        -- A count cannot preserve window identity: one old window can disappear while an
        -- unidentified dialog appears and leave the total unchanged. Keep the in-process pre-leaf
        -- references only long enough to prove that every old window survived this run. They are
        -- never serialized or used to name a dialog across the timeout process boundary.
        on preLeafGoToPositionWindowsState(theProcess, preLeafGoToPositionWindows)
            using terms from application "System Events"
                tell theProcess
                    try
                        repeat with preLeafWindow in preLeafGoToPositionWindows
                            if not (exists (contents of preLeafWindow)) then return "CHANGED"
                        end repeat
                        return "UNCHANGED"
                    on error
                        return "UNREADABLE"
                    end try
                end tell
            end using terms from
        end preLeafGoToPositionWindowsState

        -- `CLOSED` is an observed lifecycle result, not a coincidental total-window equality. The
        -- known dialog reference must have disappeared before this handler is called; this checks
        -- that every pre-leaf reference remains and that no replacement/unknown window is left.
        on observedGoToPositionDialogClosure(theProcess, preLeafGoToPositionWindows, preLeafGoToPositionWindowCount)
            set preLeafWindowsState to my preLeafGoToPositionWindowsState(theProcess, preLeafGoToPositionWindows)
            if preLeafWindowsState is "UNREADABLE" then return "UNREADABLE"
            if preLeafWindowsState is not "UNCHANGED" then return "UNIDENTIFIED"
            set currentGoToPositionWindowCount to my goToPositionWindowCount(theProcess)
            if currentGoToPositionWindowCount is "UNREADABLE" then return "UNREADABLE"
            if currentGoToPositionWindowCount is not preLeafGoToPositionWindowCount then return "UNIDENTIFIED"
            return "CLOSED"
        end observedGoToPositionDialogClosure

        -- Find only an operable, modal Go To Position window that this leaf could have opened.
        -- A target requires exactly one post-leaf match beyond the readable pre-leaf count; any
        -- pre-existing matching dialog or non-unique increase withholds global typing.
        on matchingGoToPositionDialog(theProcess, preLeafGoToPositionDialogCount)
            if preLeafGoToPositionDialogCount is "UNREADABLE" then return "UNREADABLE"
            using terms from application "System Events"
                tell theProcess
                    try
                        set matchingDialogWindows to {}
                        repeat with dialogWindow in every window
                            set dialogTitle to name of dialogWindow
                            if my knownGoToPositionDialogTitle(dialogTitle) then
                                set dialogSubrole to subrole of dialogWindow
                                if my knownGoToPositionDialogSubrole(dialogSubrole) then
                                    set dialogIsModal to value of attribute "AXModal" of dialogWindow
                                    if dialogIsModal is true then set end of matchingDialogWindows to contents of dialogWindow
                                end if
                            end if
                        end repeat
                        set currentGoToPositionDialogCount to count of matchingDialogWindows
                        set wasPresentBefore to my windowWasPresentBefore(currentGoToPositionDialogCount, preLeafGoToPositionDialogCount)
                        if wasPresentBefore is "UNREADABLE" then return "UNREADABLE"
                        if wasPresentBefore then return missing value
                        if currentGoToPositionDialogCount is not (preLeafGoToPositionDialogCount + 1) then return missing value
                        return item 1 of matchingDialogWindows
                    on error
                        return "UNREADABLE"
                    end try
                end tell
            end using terms from
        end matchingGoToPositionDialog

        -- The reviewed exact titles and measured modal class are an input-target predicate, not an
        -- absence predicate. A newly opened localized or otherwise unfamiliar window may be this
        -- run's dialog, but must never receive global typing.
        on newWindowAppearedSince(theProcess, preLeafGoToPositionWindowCount)
            if preLeafGoToPositionWindowCount is "UNREADABLE" then return "UNREADABLE"
            set currentGoToPositionWindowCount to my goToPositionWindowCount(theProcess)
            if currentGoToPositionWindowCount is "UNREADABLE" then return "UNREADABLE"
            if currentGoToPositionWindowCount is greater than preLeafGoToPositionWindowCount then return "APPEARED"
            if currentGoToPositionWindowCount is preLeafGoToPositionWindowCount then return "ABSENT"
            return "UNIDENTIFIED"
        end newWindowAppearedSince

        -- The Go To Position dialog has its own lifecycle; a menu-bar observation says nothing
        -- about whether a titled modal is still blocking the arrange area. `CLOSED` is reserved
        -- for the observed disappearance of the target plus preserved pre-leaf references. A
        -- missing reference, title drift, or failed read is not evidence of absence.
        on goToPositionDialogState(theProcess, dialogWindow, preLeafGoToPositionWindows, preLeafGoToPositionWindowCount)
            if dialogWindow is missing value then
                return my observedGoToPositionDialogClosure(theProcess, preLeafGoToPositionWindows, preLeafGoToPositionWindowCount)
            end if
            using terms from application "System Events"
                tell theProcess
                    try
                        if not (exists dialogWindow) then
                            return my observedGoToPositionDialogClosure(theProcess, preLeafGoToPositionWindows, preLeafGoToPositionWindowCount)
                        end if
                        set dialogTitle to name of dialogWindow
                        if not my knownGoToPositionDialogTitle(dialogTitle) then return "UNIDENTIFIED"
                        set dialogSubrole to subrole of dialogWindow
                        if not my knownGoToPositionDialogSubrole(dialogSubrole) then return "OPEN_UNKNOWN_SUBROLE"
                        try
                            set dialogIsModal to value of attribute "AXModal" of dialogWindow
                        on error
                            return "OPEN_UNREADABLE"
                        end try
                        if dialogIsModal is true then return "OPEN"
                        return "OPEN_UNVERIFIED_MODALITY"
                    on error
                        return "UNREADABLE"
                    end try
                end tell
            end using terms from
        end goToPositionDialogState

        -- System Events exposes keystroke only globally, not as an action on a
        -- window/text element. Bracket the exact process-local AXFocusedWindow read with global
        -- frontmost checks immediately before each key sequence. The second read catches a
        -- handoff during element resolution; only the unavoidable interval after it remains.
        on observedGoToPositionDialogFocusState(theProcess, dialogWindow)
            using terms from application "System Events"
                tell theProcess
                    try
                        set logicWasFrontmost to frontmost
                        if logicWasFrontmost is not true then return "NOT_FRONTMOST"
                        if not (exists dialogWindow) then return "MISSING"
                        set dialogTitle to name of dialogWindow
                        set dialogSubrole to subrole of dialogWindow
                        if not my knownGoToPositionDialogTitle(dialogTitle) then return "MISSING"
                        if not my knownGoToPositionDialogSubrole(dialogSubrole) then return "MISSING"
                        set dialogIsModal to value of attribute "AXModal" of dialogWindow
                        if dialogIsModal is not true then return "NOT_MODAL"
                        if not (exists attribute "AXFocusedWindow") then return "UNREADABLE"
                        set processFocusedWindow to value of attribute "AXFocusedWindow"
                        if processFocusedWindow is not dialogWindow then return "NOT_FOCUSED"
                        set logicIsStillFrontmost to frontmost
                        if logicIsStillFrontmost is not true then return "NOT_FRONTMOST"
                        return "FOCUSED"
                    on error
                        return "UNREADABLE"
                    end try
                end tell
            end using terms from
        end observedGoToPositionDialogFocusState

        -- Prefer this modal's localized Cancel button.  Escape is only a
        -- fallback while this exact dialog is observed open, and every attempt
        -- must be followed by a new exact-dialog observation before it counts
        -- as cleanup.
        on pressGoToPositionDialogCancel(theProcess, dialogWindow, preLeafGoToPositionWindows, preLeafGoToPositionWindowCount)
            using terms from application "System Events"
                tell theProcess
                    try
                        set dialogState to my goToPositionDialogState(theProcess, dialogWindow, preLeafGoToPositionWindows, preLeafGoToPositionWindowCount)
                        if dialogState is not "OPEN" then return dialogState
                        \(cancelResolution)
                        if cancelName is not missing value then
                            click button cancelName of dialogWindow
                            return "PRESSED"
                        end if
                        return "NO_BUTTON"
                    on error
                        return "UNREADABLE"
                    end try
                end tell
            end using terms from
        end pressGoToPositionDialogCancel

        on dismissOpenGoToPositionDialog(theProcess, dialogWindow, preLeafGoToPositionWindows, preLeafGoToPositionWindowCount)
            set dialogState to my goToPositionDialogState(theProcess, dialogWindow, preLeafGoToPositionWindows, preLeafGoToPositionWindowCount)
            if dialogState is "CLOSED" then return "CLOSED"
            if dialogState is not "OPEN" then return dialogState
            repeat 3 times
                set cancelOutcome to my pressGoToPositionDialogCancel(theProcess, dialogWindow, preLeafGoToPositionWindows, preLeafGoToPositionWindowCount)
                if cancelOutcome is "NO_BUTTON" or cancelOutcome is "UNREADABLE" then
                    -- The Cancel click may have landed even though AX reported failure. Re-observe
                    -- this exact dialog before choosing Escape as a second actuator; unreadable is
                    -- not permission to send a key into an unknown focus target.
                    set dialogState to my goToPositionDialogState(theProcess, dialogWindow, preLeafGoToPositionWindows, preLeafGoToPositionWindowCount)
                    if dialogState is "CLOSED" then return "CLOSED"
                    if dialogState is "UNREADABLE" then return "OPEN_UNREADABLE"
                    if dialogState is not "OPEN" then return dialogState
                    set cleanupDialogFocusState to my observedGoToPositionDialogFocusState(theProcess, dialogWindow)
                    if cleanupDialogFocusState is not "FOCUSED" then return cleanupDialogFocusState
                    using terms from application "System Events"
                        tell theProcess to key code 53
                    end using terms from
                end if
                delay 0.1
                set dialogState to my goToPositionDialogState(theProcess, dialogWindow, preLeafGoToPositionWindows, preLeafGoToPositionWindowCount)
                if dialogState is "CLOSED" then return "CLOSED"
                if dialogState is "UNREADABLE" then return "OPEN_UNREADABLE"
                if dialogState is not "OPEN" then return dialogState
            end repeat
            return "OPEN"
        end dismissOpenGoToPositionDialog

        \(logicProAppleScript.activateByBundleID)
        tell application "System Events"
            set logicProcess to \(logicProAppleScript.systemEventsProcessTarget)
            tell logicProcess
                -- A timed-out predecessor or user action can leave a menu open. An unreadable
                -- entry read is not evidence that the menu is absent, so it must not release a
                -- later position actuation. `knownOpen:false` deliberately withholds Escape when
                -- focus is unknown.
                set entryMenuCleanup to my dismissOpenMenu(logicProcess, false)
                if entryMenuCleanup is not "CLOSED" then
                    return "MENU_PICK_FAILED: menu state was not observed closed at entry (" & entryMenuCleanup & ")"
                end if
                set menuActuationAttempted to false
                -- This records whether this run issued either menu actuation: the forced
                -- revalidation menu-bar click or the resolved leaf click. Either may succeed
                -- even if AX reports an error, so any result after it becomes true must not
                -- release another position route.
                set dialogActuationIssued to false
                -- #1601: no fixed wait here. dismissOpenMenu has just observed the menu bar CLOSED,
                -- and a fixed 0.2 s after an observed state guarded no transition (measured).

                -- Locale selection is a read-only path-resolution step. It
                -- deliberately performs no click, so an AX error cannot turn a
                -- Korean attempt into a second English menu actuation.
                try
                    \(navigateBarResolution)
                    \(goToItemResolution)
                    \(positionItemResolution)
                on error errMsg
                    -- Locale discovery is read-only; do not claim an unknown menu belongs to
                    -- this run and do not authorise Escape from an unreadable AX observation.
                    set cleanupState to my dismissOpenMenu(logicProcess, false)
                    if cleanupState is not "CLOSED" then
                        \(MenuCleanupRefusalSite.localeResolution.appleScript)
                    end if
                    return "MENU_NOT_FOUND: " & errMsg
                end try
                try
                    set menuItemEnabled to enabled of menu item positionName of menu 1 of menu item goToName of menu 1 of menu bar item barName of menu bar 1
                on error
                    -- An unreadable AXEnabled must not authorise the pick.
                    set cleanupState to my dismissOpenMenu(logicProcess, false)
                    if cleanupState is not "CLOSED" then
                        \(MenuCleanupRefusalSite.enabledRead.appleScript)
                    end if
                    return "MENU_STATE_UNREADABLE"
                end try
                if not menuItemEnabled then
                    -- macOS validates a menu item's AXEnabled only while its menu is open; a
                    -- closed-menu read returns whatever the last validation wrote, which can be
                    -- arbitrarily stale (#921: closing every document writes false, opening a
                    -- project makes the leaf actuatable again, but the closed-menu read still says
                    -- false because opening/closing a document never revalidates it). Force one
                    -- bounded validation pass -- open the top-level menu, confirm THIS run observed
                    -- it open, then re-read the leaf while it is open -- before this refusal is
                    -- allowed to call the item disabled rather than merely cache-stale.
                    set revalidated to false
                    try
                        -- Mark this BEFORE issuing the click: AX can open the menu and then report an
                        -- error, so cleanup must handle the menu this run may have opened. This is
                        -- deliberately distinct from `revalidated`, which remains the stricter
                        -- observation that `selected` was read true after the click.
                        set menuActuationAttempted to true
                        click menu bar item barName of menu bar 1
                        delay 0.1
                        if selected of menu bar item barName of menu bar 1 then set revalidated to true
                    end try
                    -- Distinct from `revalidated`: that only says the menu was observed open.
                    -- `freshReadingTaken` says a NEW `enabled` value was actually obtained. #921
                    -- follow-up (RV-2): AppleScript's `try...end try` with no `on error` handler
                    -- leaves an assigned variable at its prior value when the assignment throws, so
                    -- a swallowed re-read error used to leave `menuItemEnabled` sitting at the
                    -- original STALE `false` -- and the branch below reported that as a fresh
                    -- `MENU_DISABLED` reading it never obtained.
                    set freshReadingTaken to false
                    if revalidated then
                        try
                            set menuItemEnabled to enabled of menu item positionName of menu 1 of menu item goToName of menu 1 of menu bar item barName of menu bar 1
                            set freshReadingTaken to true
                        end try
                    end if
                    set cleanupState to my dismissOpenMenu(logicProcess, revalidated)
                    if cleanupState is not "CLOSED" then
                        \(MenuCleanupRefusalSite.revalidation.appleScript)
                    end if
                    if freshReadingTaken and menuItemEnabled then
                        -- The forced pass revalidated the leaf as actuatable; continue below as if
                        -- the original read had already said so.
                    else if freshReadingTaken then
                        return "MENU_DISABLED"
                    else
                        -- The forced pass produced no reading -- either the menu was never observed
                        -- open, or it was and the re-read itself failed -- so nothing was validated.
                        -- Neither case may be reported as a leaf-disabled reading: see RV-2 above and
                        -- menuItemEnabledForActuation for the same "unreadable is not absent" shape.
                        return "MENU_VALIDATION_UNREADABLE: menu_actuation_attempted=" & (menuActuationAttempted as text)
                    end if
                end if
                -- A readable count of the exact dialog predicate is the first half of this run's
                -- absence → leaf → appearance transition. It records no user-controlled title or
                -- geometry. A pre-existing matching dialog is never an input target for this run.
                set observedGoToPositionDialog to missing value
                set preLeafGoToPositionDialogCount to my goToPositionDialogCount(logicProcess)
                if preLeafGoToPositionDialogCount is "UNREADABLE" then
                    return "DIALOG_PREEXISTENCE_UNREADABLE: Go To Position window snapshot was unreadable before leaf click menu_actuation_attempted=" & (menuActuationAttempted as text)
                end if
                if preLeafGoToPositionDialogCount is greater than 0 then
                    return "DIALOG_PREEXISTING: Go To Position dialog was already present before leaf click menu_actuation_attempted=" & (menuActuationAttempted as text)
                end if
                -- Preserve concrete pre-leaf references in this process as well as the serialized
                -- count for timeout reconciliation. The references make a same-count replacement
                -- detectable after Return; a count by itself cannot do that.
                set preLeafGoToPositionWindows to {}
                try
                    set preLeafGoToPositionWindows to every window as list
                    set preLeafGoToPositionWindowCount to count of preLeafGoToPositionWindows
                on error
                    set preLeafGoToPositionWindowCount to "UNREADABLE"
                end try
                if preLeafGoToPositionWindowCount is "UNREADABLE" then
                    return "DIALOG_PREEXISTENCE_UNREADABLE: Go To Position window count was unreadable before leaf click menu_actuation_attempted=" & (menuActuationAttempted as text)
                end if
                if not my recordPreLeafGoToPositionWindowSnapshot(preLeafGoToPositionDialogCount, preLeafGoToPositionWindowCount, "\(snapshotPath)") then
                    return "DIALOG_PREEXISTENCE_UNREADABLE: Go To Position window snapshot could not be persisted before leaf click menu_actuation_attempted=" & (menuActuationAttempted as text)
                end if
                try
                    -- Persist before AXPress: if the child dies after the click, Swift still knows
                    -- that the dialog route may have become active and must not choose another route.
                    if not my recordDialogIssuance("LEAF_ARMED", "\(ledgerPath)") then
                        set cleanupState to my dismissOpenMenu(logicProcess, false)
                        if cleanupState is not "CLOSED" then
                            \(MenuCleanupRefusalSite.issuanceLedger.appleScript)
                        end if
                        return "MENU_PICK_FAILED: could not persist dialog issuance before leaf click menu_actuation_attempted=" & (menuActuationAttempted as text)
                    end if
                    set menuActuationAttempted to true
                    set dialogActuationIssued to true
                    click menu item positionName of menu 1 of menu item goToName of menu 1 of menu bar item barName of menu bar 1
                on error errMsg
                    \(PostLeafCleanupSite.leafClickError.appleScript)
                    return "DIALOG_ACTUATION_ISSUED: " & errMsg
                end try
                -- Wait up to 3s for a new exact modal dialog to appear before typing. The
                -- pre-leaf absence plus this observed element prevents a stale/concurrent
                -- same-titled window from being accepted as this request's dialog.
                set dialogReady to false
                set dialogAppearanceUnreadable to false
                set dialogAppearanceUnidentified to false
                set observedGoToPositionDialog to missing value
                repeat 30 times
                    delay 0.1
                    set observedGoToPositionDialog to my matchingGoToPositionDialog(logicProcess, preLeafGoToPositionDialogCount)
                    if observedGoToPositionDialog is "UNREADABLE" then
                        set dialogAppearanceUnreadable to true
                        exit repeat
                    end if
                    if observedGoToPositionDialog is not missing value then
                        set dialogReady to true
                        exit repeat
                    end if
                    set newWindowState to my newWindowAppearedSince(logicProcess, preLeafGoToPositionWindowCount)
                    if newWindowState is "UNREADABLE" then
                        set dialogAppearanceUnreadable to true
                        exit repeat
                    end if
                    if newWindowState is "APPEARED" or newWindowState is "UNIDENTIFIED" then
                        set dialogAppearanceUnidentified to true
                        exit repeat
                    end if
                end repeat
                if not dialogReady then
                    if dialogAppearanceUnidentified then return "DIALOG_UNIDENTIFIED_NEW_WINDOW"
                    if dialogAppearanceUnreadable then return "DIALOG_APPEARANCE_UNREADABLE"
                    \(PostLeafCleanupSite.dialogNotReady.appleScript)
                    return "DIALOG_ACTUATION_ISSUED: dialog did not become ready"
                end if
            end tell
            -- Everything in this block is before Return, but System Events keyboard input is
            -- global. Once an input boundary is durably armed, a normal result must report that
            -- it may have reached an unknown target rather than advertising a clean retry.
            try
                if not my recordDialogIssuance("SELECT_ALL_ARMED", "\(ledgerPath)") then
                    \(PostLeafCleanupSite.selectAllLedger.appleScript)
                    return "DIALOG_SUBMISSION_NOT_ISSUED: could not persist Cmd+A issuance"
                end if
                -- The durable marker precedes the irreversible key. Re-read global application
                -- focus after that file operation so Cmd+A cannot land in an app that became
                -- frontmost while this run was preparing the receipt.
                set dialogFocusState to my observedGoToPositionDialogFocusState(logicProcess, observedGoToPositionDialog)
                if dialogFocusState is not "FOCUSED" then
                    \(PostLeafCleanupSite.selectAllFocus.appleScript)
                    return "DIALOG_SUBMISSION_NOT_ISSUED: observed Go To Position dialog was not focused before typing (" & dialogFocusState & ")"
                end if
                keystroke "a" using command down
            on error errMsg
                \(PostLeafCleanupSite.selectAllError.appleScript)
                return "DIALOG_INPUT_ISSUED: SELECT_ALL_ARMED: Cmd+A may have been sent (" & errMsg & ")"
            end try

            try
                if not my recordDialogIssuance("POSITION_INPUT_ARMED", "\(ledgerPath)") then
                    \(PostLeafCleanupSite.positionLedger.appleScript)
                    return "DIALOG_INPUT_ISSUED: SELECT_ALL_ARMED: could not persist position input issuance"
                end if
                -- Re-read focus after persisting this input marker and immediately before the
                -- global position text, not merely after the preceding Cmd+A.
                set dialogTypingFocusState to my observedGoToPositionDialogFocusState(logicProcess, observedGoToPositionDialog)
                if dialogTypingFocusState is not "FOCUSED" then
                    \(PostLeafCleanupSite.positionFocus.appleScript)
                    return "DIALOG_INPUT_ISSUED: SELECT_ALL_ARMED: observed Go To Position dialog was not focused before typing (" & dialogTypingFocusState & ")"
                end if
                keystroke "\(position)"
            on error errMsg
                \(PostLeafCleanupSite.positionError.appleScript)
                return "DIALOG_INPUT_ISSUED: POSITION_INPUT_ARMED: position text may have been sent (" & errMsg & ")"
            end try

            -- POSITION_INPUT_ARMED above is the text-write boundary. This separate marker is the
            -- Return submission boundary, so a timeout or nonzero child exit after either point is
            -- conservatively reported rather than releasing another actuator.
            if not my recordDialogIssuance("RETURN_ARMED", "\(ledgerPath)") then
                \(PostLeafCleanupSite.returnLedger.appleScript)
                return "DIALOG_INPUT_ISSUED: POSITION_INPUT_ARMED: could not persist Return issuance"
            end if
            -- Return is global too. The focused Logic dialog must still be the global keyboard
            -- owner after its durable marker is written and immediately before submission.
            set dialogReturnFocusState to my observedGoToPositionDialogFocusState(logicProcess, observedGoToPositionDialog)
            if dialogReturnFocusState is not "FOCUSED" then
                \(PostLeafCleanupSite.returnFocus.appleScript)
                return "DIALOG_INPUT_ISSUED: POSITION_INPUT_ARMED: observed Go To Position dialog was not focused before Return (" & dialogReturnFocusState & ")"
            end if
            try
                keystroke return
            on error errMsg
                \(PostLeafCleanupSite.returnError.appleScript)
                return "DIALOG_SUBMISSION_ISSUED: return_error: Return may have been sent (" & errMsg & ")"
            end try
            \(postReturnCloseWaitAppleScript)
            if dialogPostReturnState is not "CLOSED" then
                \(PostLeafCleanupSite.postReturnState.appleScript)
                return "DIALOG_SUBMISSION_ISSUED: post_return_state: dialog was not observed closed after Return (" & postReturnTrace & ")"
            end if
        end tell
        return "OK"
        """
    }

    /// State persisted by the parent-owned issuance ledger. `unknown` is deliberately unsafe: a
    /// missing/corrupt ledger after a dead child is not evidence that the child failed before Return.
    enum DialogIssuanceStage: String, Equatable, Sendable {
        case notIssued = "NOT_ISSUED"
        case leafArmed = "LEAF_ARMED"
        case selectAllArmed = "SELECT_ALL_ARMED"
        case positionInputArmed = "POSITION_INPUT_ARMED"
        case returnArmed = "RETURN_ARMED"
        case unknown
    }

    struct DialogIssuanceLedger: Sendable {
        let url: URL
        let preLeafWindowSnapshotURL: URL

        /// Both files live in a DIRECTORY of this run's own, and that is the whole point.
        ///
        /// They used to sit directly in the user temporary directory, so `remove()` had to
        /// enumerate that directory to collect the child's `mktemp` staging siblings — whose
        /// suffixes only the child knows. The directory is not this process's to bound: measured
        /// 2026-09-13 it held 114,000 entries, and `sample` caught `goto_position` spending its
        /// entire 25s deadline inside `remove()`'s `contentsOfDirectory`, in `getattrlistbulk`.
        /// The operation had already succeeded; the cleanup is what timed it out. Giving the run
        /// its own directory makes the staging files land inside it, so cleanup is one recursive
        /// delete and costs nothing the directory's size can change.
        static func create() -> DialogIssuanceLedger? {
            let manager = FileManager.default
            let directory = manager.temporaryDirectory
                .appendingPathComponent("logic-pro-mcp-goto-position-\(UUID().uuidString)", isDirectory: true)
            // 0o700: the ledger decides whether a Return may have been issued, so another local
            // user must not be able to write one. `withIntermediateDirectories: false` keeps the
            // create exclusive — a name that already exists is a refusal, not a reuse.
            guard (try? manager.createDirectory(
                at: directory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )) != nil else { return nil }

            let url = directory.appendingPathComponent("ledger")
            let preLeafWindowSnapshotURL = directory.appendingPathComponent("preleaf-windows")
            guard manager.createFile(
                atPath: url.path,
                contents: Data(DialogIssuanceStage.notIssued.rawValue.utf8)
            ), manager.createFile(
                atPath: preLeafWindowSnapshotURL.path,
                contents: Data("UNAVAILABLE".utf8)
            ) else {
                try? manager.removeItem(at: directory)
                return nil
            }
            return DialogIssuanceLedger(url: url, preLeafWindowSnapshotURL: preLeafWindowSnapshotURL)
        }

        var stage: DialogIssuanceStage {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return .unknown }
            return DialogIssuanceStage(rawValue: text.trimmingCharacters(in: .whitespacesAndNewlines))
                ?? .unknown
        }

        /// `READY` plus canonical known-dialog and total-window counts is written atomically by the
        /// child immediately before the leaf click. Anything else — including a killed child, a
        /// partial write, or an ambiguous count — withholds reconciliation action.
        var preLeafWindowSnapshotPath: String? {
            guard let text = try? String(contentsOf: preLeafWindowSnapshotURL, encoding: .utf8) else {
                return nil
            }
            let snapshotItems = text.split(separator: "\n", omittingEmptySubsequences: false)
            guard snapshotItems.count == 3,
                  snapshotItems[0] == "READY",
                  let matchingDialogCount = Int(snapshotItems[1]),
                  let totalWindowCount = Int(snapshotItems[2]),
                  matchingDialogCount >= 0,
                  totalWindowCount >= matchingDialogCount,
                  String(matchingDialogCount) == snapshotItems[1],
                  String(totalWindowCount) == snapshotItems[2]
            else { return nil }
            return preLeafWindowSnapshotURL.path
        }

        func remove() {
            // The child may be killed after `mktemp` and before it can rename or clean its
            // sibling. That sibling is inside this run's own directory, so removing the directory
            // collects it along with both ledger files — without reading a directory whose size
            // this process does not control. See `create()` for what that cost measured at.
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }

    /// The successful AppleScript channel payload is a JSON object containing the script's return
    /// value in `result`. Normal script replies distinguish failures before Return from a Return that
    /// may have landed; execution failures use the parent-owned durable ledger instead.
    enum GotoPositionDialogResultClassification: Equatable {
        enum DialogInputEvidence: Equatable {
            case notAttempted
            case attempted
            case indeterminate
        }

        /// What a post-leaf result says of its two cleanups (#942). Each declared
        /// `PostLeafCleanupSite` closes the dialog first and the menu second, so a menu that was
        /// not observed closed comes after a dialog that was.
        enum PostLeafCleanup: Equatable {
            case observedClosed
            /// The dialog was not observed closed, or the result does not say which cleanup failed.
            case dialogNotObservedClosed
            /// The dialog was observed closed and the menu was not. `reconciledMenuClosed` is
            /// written by the parent-owned reconciliation pass, never by the parser, as on
            /// `menuCouldNotBeClosed`.
            case menuNotObservedClosed(reconciledMenuClosed: Bool)
        }

        enum Failure: Equatable {
            case menuNotFound
            case menuStateUnreadable
            case menuDisabled
            case menuValidationUnreadable(menuActuationAttempted: Bool)
            case menuPickFailed(menuActuationAttempted: Bool?)
            /// `reconciledMenuClosed` is written by the parent-owned reconciliation pass, never by
            /// the parser: the script reports what it observed, and the pass that runs afterwards
            /// reports what it observed. Keeping them in one case rather than adding a sibling case
            /// is deliberate -- `requiresUnsafeUIRefusal` matches this case whatever its payload,
            /// so a reconciled closure cannot quietly release the safety refusal.
            case menuCouldNotBeClosed(menuActuationAttempted: Bool, reconciledMenuClosed: Bool)
            case dialogPreexisting(menuActuationAttempted: Bool?)
            case dialogPreexistenceUnreadable(menuActuationAttempted: Bool?)
            case dialogUnidentifiedNewWindow
            case dialogAppearanceUnreadable
            case dialogActuationIssued(cleanup: PostLeafCleanup)
            case dialogSubmissionNotIssued(cleanup: PostLeafCleanup)
            case dialogInputIssued(issuance: DialogIssuanceStage, cleanup: PostLeafCleanup)
            case dialogSubmissionIssued(cleanup: PostLeafCleanup)
            case executionFailed(issuance: DialogIssuanceStage, cleanupObservedClosed: Bool)
            case malformedPayload
            /// An unparsed script result is the absence of a dialog-safety observation, not an
            /// observation that nothing happened; it must refuse rather than release a later
            /// position actuator.
            case unexpectedResult
        }

        case driven
        case failure(Failure)

        /// Why the dialog route ended, as a fixed structural token. Without this a caller that
        /// reaches the non-dialog route cannot tell whether the dialog route was tried and
        /// abandoned or never reachable.
        var diagnosticLabel: String {
            switch self {
            case .driven: return "driven"
            case .failure(.menuNotFound): return "menu_not_found"
            case .failure(.menuStateUnreadable): return "menu_state_unreadable"
            case .failure(.menuDisabled): return "menu_disabled"
            case .failure(.menuValidationUnreadable(menuActuationAttempted: _)):
                return "menu_validation_unreadable"
            case .failure(.menuPickFailed): return "menu_pick_failed"
            case let .failure(.menuCouldNotBeClosed(menuActuationAttempted, _)):
                return "menu_could_not_be_closed_menu_actuation_attempted_\(menuActuationAttempted)"
            case .failure(.dialogPreexisting): return "dialog_preexisting"
            case .failure(.dialogPreexistenceUnreadable): return "dialog_preexistence_unreadable"
            case .failure(.dialogUnidentifiedNewWindow): return "dialog_unidentified_new_window"
            case .failure(.dialogAppearanceUnreadable): return "dialog_appearance_unreadable"
            case let .failure(.dialogActuationIssued(cleanup)):
                return "dialog_actuation_issued_cleanup_closed_\(cleanup == .observedClosed)"
            case let .failure(.dialogSubmissionNotIssued(cleanup)):
                return "dialog_submission_not_issued_cleanup_closed_\(cleanup == .observedClosed)"
            case let .failure(.dialogInputIssued(issuance, cleanup)):
                return "dialog_input_issued_\(issuance.rawValue)_cleanup_closed_\(cleanup == .observedClosed)"
            case let .failure(.dialogSubmissionIssued(cleanup)):
                return "dialog_submission_issued_cleanup_closed_\(cleanup == .observedClosed)"
            case let .failure(.executionFailed(issuance, closed)):
                return "execution_failed_issuance_\(issuance.rawValue)_cleanup_closed_\(closed)"
            case .failure(.malformedPayload): return "malformed_payload"
            case .failure(.unexpectedResult): return "unexpected_result"
            }
        }

        /// A second position actuator is unsafe after a normal global input or a dead child that
        /// crossed any durable UI/input boundary. LEAF_ARMED is a safety boundary only: it does
        /// not prove a dialog actuation, global input, or position submission occurred.
        var requiresFallbackSuppression: Bool {
            switch self {
            case .failure(.dialogInputIssued),
                 .failure(.dialogSubmissionIssued),
                 .failure(.executionFailed(issuance: .leafArmed, cleanupObservedClosed: _)),
                 .failure(.executionFailed(issuance: .selectAllArmed, cleanupObservedClosed: _)),
                 .failure(.executionFailed(issuance: .positionInputArmed, cleanupObservedClosed: _)),
                 .failure(.executionFailed(issuance: .returnArmed, cleanupObservedClosed: _)),
                 .failure(.executionFailed(issuance: .unknown, cleanupObservedClosed: _)):
                return true
            default:
                return false
            }
        }

        /// A normal script reply reached its key actuation statement. A durable ledger marker is
        /// earlier than that statement, so a dead child leaves the input outcome indeterminate —
        /// including the `unknown` case where ledger creation or reading failed before a spawn
        /// failure proves whether a child ever existed.
        var globalInputEvidence: DialogInputEvidence {
            switch self {
            case .failure(.dialogInputIssued),
                 .failure(.dialogSubmissionIssued):
                return .attempted
            case .failure(.executionFailed(issuance: .selectAllArmed, cleanupObservedClosed: _)),
                 .failure(.executionFailed(issuance: .positionInputArmed, cleanupObservedClosed: _)),
                 .failure(.executionFailed(issuance: .returnArmed, cleanupObservedClosed: _)),
                 .failure(.executionFailed(issuance: .unknown, cleanupObservedClosed: _)):
                return .indeterminate
            default:
                return .notAttempted
            }
        }

        /// The last durable global-input boundary for receipt diagnostics. A normal script result
        /// reports the exact stage; an execution failure reports the last marker safely persisted
        /// before the child exited.
        var globalInputBoundary: DialogIssuanceStage? {
            switch self {
            case let .failure(.dialogInputIssued(issuance, _)):
                return issuance
            case .failure(.dialogSubmissionIssued):
                return .returnArmed
            case let .failure(.executionFailed(issuance, _)) where issuance == .selectAllArmed
                || issuance == .positionInputArmed || issuance == .returnArmed || issuance == .unknown:
                return issuance
            default:
                return nil
            }
        }

        /// A normal script reply reached Return's actuation statement. A parent-owned marker is
        /// deliberately weaker: it precedes Return and therefore represents uncertainty, not an
        /// asserted submission attempt.
        var dialogSubmissionEvidence: DialogInputEvidence {
            switch self {
            case .failure(.dialogSubmissionIssued):
                return .attempted
            case .failure(.executionFailed(issuance: .returnArmed, cleanupObservedClosed: _)),
                 .failure(.executionFailed(issuance: .unknown, cleanupObservedClosed: _)):
                return .indeterminate
            default:
                return .notAttempted
            }
        }

        /// A later position route is unsafe when a non-submission path cannot prove the menu/dialog UI is gone.
        /// A clean, normal leaf or pre-input focus failure may fall through because the script
        /// proved no global input or Return was sent and observed the relevant UI closed.
        var requiresUnsafeUIRefusal: Bool {
            // The early menu outcomes occur before this run read either dialog count. A menu read
            // that failed to resolve its leaf says nothing about whether a Go To Position modal is
            // open, so it cannot release a global-keystroke route. Keep this as an observation
            // property rather than making each router branch guess which sentinel happened.
            if !performedDialogSafetyObservation { return true }
            switch self {
            case .failure(.menuCouldNotBeClosed),
                 .failure(.dialogPreexisting),
                 .failure(.dialogPreexistenceUnreadable),
                 .failure(.dialogUnidentifiedNewWindow),
                 .failure(.dialogAppearanceUnreadable),
                 .failure(.dialogActuationIssued(cleanup: .dialogNotObservedClosed)),
                 .failure(.dialogActuationIssued(cleanup: .menuNotObservedClosed)),
                 .failure(.dialogSubmissionNotIssued(cleanup: .dialogNotObservedClosed)),
                 .failure(.dialogSubmissionNotIssued(cleanup: .menuNotObservedClosed)),
                 .failure(.executionFailed(issuance: .notIssued, cleanupObservedClosed: false)):
                return true
            default:
                return false
            }
        }

        /// Whether this result is downstream of the run's dialog-safety observation. `false`
        /// means the route did not read the pre-leaf dialog/window state, not that it observed no
        /// dialog. Callers must retain the failure rather than treating it as a clean fallback.
        /// The list is the outcomes that DID read the state, and anything unlisted answers `false`.
        /// The inverse shape -- a list of outcomes that did not, defaulting to `true` -- is what
        /// made `.malformedPayload` release the fallback: it was added to the enum and inherited
        /// "observed" by saying nothing, which is the same defect `.unexpectedResult` was fixed for
        /// one switch arm away. A case that never declares which side it is on must refuse, because
        /// the absence of a declaration is the absence of an observation.
        private var performedDialogSafetyObservation: Bool {
            switch self {
            case .driven,
                 .failure(.menuPickFailed),
                 .failure(.menuCouldNotBeClosed),
                 .failure(.dialogPreexisting),
                 .failure(.dialogPreexistenceUnreadable),
                 .failure(.dialogUnidentifiedNewWindow),
                 .failure(.dialogAppearanceUnreadable),
                 .failure(.dialogActuationIssued),
                 .failure(.dialogSubmissionNotIssued),
                 .failure(.dialogInputIssued),
                 .failure(.dialogSubmissionIssued),
                 .failure(.executionFailed):
                return true
            case .failure(.menuNotFound),
                 .failure(.menuStateUnreadable),
                 .failure(.menuDisabled),
                 .failure(.menuValidationUnreadable),
                 .failure(.malformedPayload),
                 .failure(.unexpectedResult):
                return false
            }
        }

        var dialogActuationMayHaveOccurred: Bool {
            switch self {
            case .failure(.dialogUnidentifiedNewWindow),
                 .failure(.dialogAppearanceUnreadable),
                 .failure(.dialogActuationIssued),
                 .failure(.dialogSubmissionNotIssued),
                 .failure(.dialogInputIssued),
                 .failure(.dialogSubmissionIssued),
                 .failure(.executionFailed(issuance: .selectAllArmed, cleanupObservedClosed: _)),
                 .failure(.executionFailed(issuance: .positionInputArmed, cleanupObservedClosed: _)),
                 .failure(.executionFailed(issuance: .returnArmed, cleanupObservedClosed: _)),
                 .failure(.executionFailed(issuance: .unknown, cleanupObservedClosed: _)):
                return true
            default:
                return false
            }
        }

        /// Whether this run observed the Go To Position DIALOG closed, which is what the receipt's
        /// `dialog_cleanup` reports. The menu half is `menuObservation`. A post-leaf menu refusal
        /// (#942) is returned only after the dialog cleanup answered CLOSED, so it reports the
        /// dialog closed; folding the two halves made that receipt say the dialog cleanup was
        /// unobserved right after the script observed it (#999).
        var dialogCleanupObservedClosed: Bool {
            if let postLeafCleanup { return postLeafCleanup != .dialogNotObservedClosed }
            if case let .failure(.executionFailed(issuance: _, cleanupObservedClosed)) = self {
                return cleanupObservedClosed
            }
            return false
        }

        var postLeafCleanup: PostLeafCleanup? {
            switch self {
            case let .failure(.dialogActuationIssued(cleanup)),
                 let .failure(.dialogSubmissionNotIssued(cleanup)),
                 let .failure(.dialogInputIssued(issuance: _, cleanup: cleanup)),
                 let .failure(.dialogSubmissionIssued(cleanup)):
                return cleanup
            default:
                return nil
            }
        }

        /// The fourteen post-leaf results that end without anyone having observed the menu (#942):
        /// the twelve `PostLeafCleanupSite` dialog refusals, whose menu cleanup never ran, and the
        /// two appearance results, which run no cleanup at all. Each is followed by one in-process
        /// window-list settlement (`settlePostLeafScreen`). A menu refusal is not here -- its
        /// dialog was observed closed and its menu goes through the reconciliation pass -- and
        /// neither is a site's own result, a pre-leaf refusal or a dead child, none of which left
        /// the screen unread.
        var requiresPostLeafScreenSettlement: Bool {
            switch self {
            case .failure(.dialogUnidentifiedNewWindow),
                 .failure(.dialogAppearanceUnreadable):
                return true
            default:
                return postLeafCleanup == .dialogNotObservedClosed
            }
        }

        /// The same result after the reconciliation pass observed the menu closed. Only the two
        /// shapes that pass runs for change; the refusal each one reaches does not.
        func withReconciledMenuClosed() -> Self {
            let reconciled = PostLeafCleanup.menuNotObservedClosed(reconciledMenuClosed: true)
            switch self {
            case let .failure(.menuCouldNotBeClosed(menuActuationAttempted, _)):
                return .failure(.menuCouldNotBeClosed(
                    menuActuationAttempted: menuActuationAttempted, reconciledMenuClosed: true
                ))
            case .failure(.dialogActuationIssued(.menuNotObservedClosed)):
                return .failure(.dialogActuationIssued(cleanup: reconciled))
            case .failure(.dialogSubmissionNotIssued(.menuNotObservedClosed)):
                return .failure(.dialogSubmissionNotIssued(cleanup: reconciled))
            case let .failure(.dialogInputIssued(issuance, .menuNotObservedClosed)):
                return .failure(.dialogInputIssued(issuance: issuance, cleanup: reconciled))
            case .failure(.dialogSubmissionIssued(.menuNotObservedClosed)):
                return .failure(.dialogSubmissionIssued(cleanup: reconciled))
            default:
                return self
            }
        }

        /// What this run OBSERVED about Logic's menus, as a fixed token.
        ///
        /// Until 2026-09-19 the unsafe-UI refusal printed the LITERAL `could_not_be_closed` for
        /// every classification that reaches it. Three of them are returned by the script only
        /// AFTER `dismissOpenMenu` answered exactly `CLOSED` -- `MENU_NOT_FOUND`,
        /// `MENU_STATE_UNREADABLE` and `MENU_DISABLED` each sit behind
        /// `if cleanupState is not "CLOSED" then return "MENU_PICK_FAILED..."`. So the payload
        /// contradicted an observation the same run had made, four hundred lines apart, in the one
        /// field a person triages from. An outside report (#921) read it, concluded the entry
        /// cleanup had refused, and argued a root cause its own payload rules out:
        /// `dialog_route_outcome: menu_disabled` cannot coexist with a cleanup that failed.
        ///
        /// `MENU_VALIDATION_UNREADABLE` (also #921) is a fourth member of that same closed-behind-
        /// cleanup family, not a new shape: the entry `enabled` read is a closed-menu cache that
        /// macOS only refreshes while the menu is open, so the script now forces one bounded
        /// validation pass before trusting that read as a leaf-disabled reading. That pass runs
        /// behind the identical `dismissOpenMenu` / `CLOSED` guard as the other three, so it keeps
        /// `dialog_route_outcome: menu_disabled cannot coexist with a cleanup that failed` true --
        /// it just adds the case where the forced pass itself could not open the menu, and the
        /// refusal must say "nothing was validated" rather than "the leaf is disabled".
        ///
        /// `unobserved` is deliberately wide. Some of the dialog outcomes could probably be proved
        /// closed as well -- every path past the entry guard has had one CLOSED answer -- but
        /// "probably" is what produced the constant. A token says what was read or says nothing.
        ///
        /// This changes no safety: `safe_to_retry`, `fallback_unsafe` and `write_attempted` are
        /// untouched on every path. Only the diagnostic stops lying.
        enum MenuObservation: String {
            /// The script read the menus closed before it gave up for another reason.
            case closed
            /// A cleanup ran and the menus were not observed closed. The only case the old
            /// constant was true for.
            case couldNotBeClosed = "could_not_be_closed"
            /// Nothing here establishes the menu state, and saying so beats guessing either way.
            case unobserved
        }

        var menuObservation: MenuObservation {
            if postLeafCleanup == .observedClosed {
                // Every post-leaf site runs the menu cleanup after the dialog cleanup and returns
                // its own result only when both answered CLOSED (#999).
                return .closed
            }
            if case .failure(.executionFailed(issuance: _, cleanupObservedClosed: true)) = self {
                // An execution failure is reconciled with `.snapshot` or `.unknown`, never
                // `.menuOnly`, so the pass reads the dialog half first and answers closed only
                // after it has also read the menus closed.
                return .closed
            }
            if case let .menuNotObservedClosed(reconciledMenuClosed)? = postLeafCleanup {
                // #942. The script observed the dialog closed and then ran the menu cleanup, which
                // did not observe the menu closed: the case `couldNotBeClosed` names. The same
                // reconciliation pass as below may have observed it closed since.
                return reconciledMenuClosed ? .closed : .couldNotBeClosed
            }
            switch self {
            case let .failure(.menuCouldNotBeClosed(_, reconciledMenuClosed)):
                // The script did not observe the menu closed; the parent-owned reconciliation
                // pass that runs afterwards may have. `menu_state` says what THIS RUN observed,
                // not which component observed it, so a reconciled closure belongs here -- and
                // reporting `could_not_be_closed` over a closure the parent had just observed is
                // the same misleading receipt this route exists to remove. The terminal safety
                // decision is untouched: `requiresUnsafeUIRefusal` matches this case whatever
                // its payload, because the pass proves the MENU closed and establishes nothing
                // about a dialog.
                return reconciledMenuClosed ? .closed : .couldNotBeClosed
            case .failure(.menuNotFound), .failure(.menuStateUnreadable), .failure(.menuDisabled),
                 .failure(.menuValidationUnreadable(menuActuationAttempted: _)):
                return .closed
            default:
                return .unobserved
            }
        }

        /// The script marks either the forced menu-bar click or the leaf click before issuing it.
        /// Normal post-leaf results and SELECT_ALL_ARMED or later prove at least the leaf attempt;
        /// pre-leaf results carry the script's flag. LEAF_ARMED alone remains uncertain.
        var menuActuationAttempted: Bool? {
            switch self {
            case .driven,
                 .failure(.dialogUnidentifiedNewWindow),
                 .failure(.dialogAppearanceUnreadable),
                 .failure(.dialogActuationIssued),
                 .failure(.dialogSubmissionNotIssued),
                 .failure(.dialogInputIssued),
                 .failure(.dialogSubmissionIssued):
                // The four cleanup-bearing cases cover every declared PostLeafCleanupSite.
                // A new classification must declare its evidence in this exhaustive switch.
                return true
            case .failure(.menuDisabled):
                // `MENU_DISABLED` is reachable only after `freshReadingTaken` is true. That flag is
                // assigned only inside `if revalidated`, and revalidated is assigned only after the
                // top-level click returned and `menuActuationAttempted` was set true. Hardcoding this
                // one case is therefore a reachability fact, not an assumption about an unreadable
                // click.
                return true
            case let .failure(.menuValidationUnreadable(menuActuationAttempted)):
                // Unlike MENU_DISABLED, this result includes a click that may itself have thrown.
                // The generated script writes the flag it observed after that statement, so preserve
                // that fact rather than manufacturing a constant in the receipt.
                return menuActuationAttempted
            case let .failure(.menuCouldNotBeClosed(menuActuationAttempted, _)):
                return menuActuationAttempted
            case let .failure(.menuPickFailed(menuActuationAttempted)),
                 let .failure(.dialogPreexisting(menuActuationAttempted)),
                 let .failure(.dialogPreexistenceUnreadable(menuActuationAttempted)):
                return menuActuationAttempted
            case let .failure(.executionFailed(issuance, _)):
                switch issuance {
                case .selectAllArmed, .positionInputArmed, .returnArmed:
                    return true
                case .notIssued, .leafArmed, .unknown:
                    return nil
                }
            case .failure(.malformedPayload),
                 .failure(.unexpectedResult):
                return nil
            case .failure(.menuNotFound),
                 .failure(.menuStateUnreadable):
                return false
            }
        }

        var menuActuationReceiptFields: [String: Any] {
            if let attempted = menuActuationAttempted {
                return ["menu_actuation_attempted": attempted]
            }
            return ["menu_actuation_indeterminate": true]
        }

        /// A normal script reply can still report a post-actuation menu cleanup that was not
        /// observed closed. Re-run the parent-owned, independently observation-gated menu loop for
        /// exactly that case; the generated dialog script must not send a blind Escape on an
        /// unreadable focus read. A post-leaf site's menu refusal (#942) is that case too.
        var requiresPostActuationMenuReconciliation: Bool {
            if case .failure(.menuCouldNotBeClosed(menuActuationAttempted: true, reconciledMenuClosed: false))
                = self { return true }
            if case .menuNotObservedClosed(reconciledMenuClosed: false)? = postLeafCleanup { return true }
            return false
        }
    }

    private struct GotoPositionDialogScriptPayload: Decodable {
        let result: String
    }

    /// These pre-leaf outcomes can follow the forced menu-bar click. A legacy or malformed result
    /// without the script's flag cannot prove that no menu actuation was attempted.
    private static func preLeafMenuActuationEvidence(_ result: String) -> Bool? {
        guard let marker = result.range(of: " menu_actuation_attempted=", options: .backwards)
        else { return nil }
        return Bool(String(result[marker.upperBound...]))
    }

    /// Kept internal for the menu-validation regression tests. This consumes
    /// the JSON envelope produced by `AppleScriptChannel.channelResult` rather
    /// than inspecting its serialized representation.
    static func classifyGotoPositionDialogResult(
        _ output: String
    ) -> GotoPositionDialogResultClassification {
        guard let data = output.data(using: .utf8),
              let payload = try? JSONDecoder().decode(GotoPositionDialogScriptPayload.self, from: data)
        else {
            return .failure(.malformedPayload)
        }

        switch payload.result {
        case "OK":
            return .driven
        case let scriptResult where scriptResult.hasPrefix("MENU_NOT_FOUND"):
            return .failure(.menuNotFound)
        case "MENU_STATE_UNREADABLE":
            return .failure(.menuStateUnreadable)
        case "MENU_DISABLED":
            return .failure(.menuDisabled)
        case let scriptResult where scriptResult == "MENU_VALIDATION_UNREADABLE"
            || scriptResult.hasPrefix("MENU_VALIDATION_UNREADABLE:"):
            let prefix = "MENU_VALIDATION_UNREADABLE: menu_actuation_attempted="
            guard scriptResult.hasPrefix(prefix),
                  let menuActuationAttempted = Bool(String(scriptResult.dropFirst(prefix.count)))
            else {
                // This sentinel is a safety refusal. A legacy bare value or malformed suffix has
                // lost the observation, not established that no click occurred, so retain `true`
                // in the receipt as an indeterminate menu-actuation attempt. Only
                // `.menuCouldNotBeClosed(menuActuationAttempted: true)` triggers post-actuation reconciliation.
                return .failure(.menuValidationUnreadable(menuActuationAttempted: true))
            }
            return .failure(.menuValidationUnreadable(
                menuActuationAttempted: menuActuationAttempted
            ))
        case let scriptResult where scriptResult.hasPrefix("DIALOG_PREEXISTING"):
            return .failure(.dialogPreexisting(menuActuationAttempted: preLeafMenuActuationEvidence(scriptResult)))
        case let scriptResult where scriptResult.hasPrefix("DIALOG_PREEXISTENCE_UNREADABLE"):
            return .failure(.dialogPreexistenceUnreadable(menuActuationAttempted: preLeafMenuActuationEvidence(scriptResult)))
        case let scriptResult where scriptResult.hasPrefix("MENU_PICK_FAILED"):
            if scriptResult.hasPrefix("MENU_PICK_FAILED: menu state was not observed closed at entry")
                || scriptResult.hasPrefix("MENU_PICK_FAILED: menu cleanup was not observed") {
                return .failure(.menuCouldNotBeClosed(
                    menuActuationAttempted: scriptResult.hasPrefix(
                        "MENU_PICK_FAILED: menu cleanup was not observed after menu actuation"
                    ),
                    // The parser only ever reports what the script observed. Reconciliation has
                    // not run at this point, and an unrun pass is not a closed menu.
                    reconciledMenuClosed: false
                ))
            }
            return .failure(.menuPickFailed(menuActuationAttempted: preLeafMenuActuationEvidence(scriptResult)))
        case let scriptResult where scriptResult.hasPrefix("DIALOG_UNIDENTIFIED_NEW_WINDOW"):
            return .failure(.dialogUnidentifiedNewWindow)
        case let scriptResult where scriptResult.hasPrefix("DIALOG_APPEARANCE_UNREADABLE"):
            return .failure(.dialogAppearanceUnreadable)
        case let scriptResult where scriptResult.hasPrefix("DIALOG_ACTUATION_ISSUED"):
            // A closed dialog is insufficient if a menu cleanup remained unreadable. Both surfaces
            // must be observed closed before this known pre-Return path can fall through to a
            // later position route.
            return .failure(.dialogActuationIssued(
                cleanup: postLeafCleanup(scriptResult, resultPrefix: "DIALOG_ACTUATION_ISSUED")
            ))
        case let scriptResult where scriptResult.hasPrefix("DIALOG_SUBMISSION_NOT_ISSUED"):
            return .failure(.dialogSubmissionNotIssued(
                cleanup: postLeafCleanup(scriptResult, resultPrefix: "DIALOG_SUBMISSION_NOT_ISSUED")
            ))
        case let scriptResult where scriptResult.hasPrefix("DIALOG_INPUT_ISSUED: SELECT_ALL_ARMED"):
            return .failure(.dialogInputIssued(
                issuance: .selectAllArmed,
                cleanup: postLeafCleanup(scriptResult, resultPrefix: "DIALOG_INPUT_ISSUED: SELECT_ALL_ARMED")
            ))
        case let scriptResult where scriptResult.hasPrefix("DIALOG_INPUT_ISSUED: POSITION_INPUT_ARMED"):
            return .failure(.dialogInputIssued(
                issuance: .positionInputArmed,
                cleanup: postLeafCleanup(scriptResult, resultPrefix: "DIALOG_INPUT_ISSUED: POSITION_INPUT_ARMED")
            ))
        case let scriptResult where scriptResult.hasPrefix("DIALOG_SUBMISSION_ISSUED"):
            return .failure(.dialogSubmissionIssued(
                cleanup: postLeafCleanup(scriptResult, resultPrefix: "DIALOG_SUBMISSION_ISSUED")
            ))
        default:
            return .failure(.unexpectedResult)
        }
    }

    /// Only the exact menu refusal a `PostLeafCleanupSite` emits is the menu-only case. Any other
    /// "cleanup was not observed" stays the dialog case, which is what every such result meant
    /// before #942 told the two apart.
    private static func postLeafCleanup(
        _ scriptResult: String, resultPrefix: String
    ) -> GotoPositionDialogResultClassification.PostLeafCleanup {
        if scriptResult.hasPrefix(resultPrefix + PostLeafCleanupSite.menuRefusal) {
            // The parser reports only what the script observed; reconciliation has not run.
            return .menuNotObservedClosed(reconciledMenuClosed: false)
        }
        return scriptResult.contains(PostLeafCleanupSite.notObservedMarker)
            ? .dialogNotObservedClosed : .observedClosed
    }

    private enum GotoPositionDialogRouteResult {
        case driven(String)
        /// `scriptResult` is the script's own words, kept so the receipt names the branch that ended it.
        case failed(GotoPositionDialogResultClassification, scriptResult: String? = nil)
    }

    /// The absence of a path is not one state. A result that leaves no dialog for this run to own
    /// may use menu-only reconciliation; a dead child without a readable snapshot must first
    /// observe whether a Go To Position dialog remains, but cannot safely cancel an unowned one.
    private enum DialogFailureReconciliation: Sendable {
        /// A declared pre-leaf refusal, which precedes any dialog, or a post-leaf site's menu
        /// refusal, which the script returns only after it observed the dialog CLOSED (#942).
        case menuOnly
        case snapshot(path: String)
        case unknown
    }

    private static func gotoPositionViaDialog(
        position: String,
        executeScript: @escaping @Sendable (String) async -> ChannelResult,
        reconcileAfterExecutionFailure: @escaping @Sendable (DialogFailureReconciliation) async -> Bool,
        createIssuanceLedger: @escaping @Sendable () -> DialogIssuanceLedger?
    ) async -> GotoPositionDialogRouteResult {
        let ledger = createIssuanceLedger()
        defer { ledger?.remove() }
        let script = gotoPositionViaDialogAppleScript(
            position: position,
            issuanceLedgerPath: ledger?.url.path,
            preLeafWindowSnapshotPath: ledger?.preLeafWindowSnapshotURL.path
        )
        let result = await executeScript(script)
        switch result {
        case .success(let output):
            let classification = classifyGotoPositionDialogResult(output)
            switch classification {
            case .driven:
                // #105: this State B reports only that the Go-To-Position dialog
                // keystroke was sent; the playhead is verified independently by
                // `TransportDispatcher.finalizeGotoPositionResult` via a transport-
                // state read-back. Earlier this carried a `note` claiming the
                // playhead was "not read back" — which the finalize step then
                // contradicted by reading it back and gating `verified` on it, so a
                // verified State A shipped a self-contradictory note. The provenance
                // (`via:"dialog"`) plus finalize's `verification_source` /
                // `observed` / `verified` fields describe the outcome honestly
                // without it.
                var extras: [String: Any] = [
                    "requested": position,
                    "via": "dialog",
                    // `OK` is emitted only after the script independently observed the exact
                    // Go To Position dialog closed following Return.
                    "dialog_cleanup": "closed",
                    "dialog_submission_attempted": true,
                    "write_attempted": true,
                ]
                extras.merge(classification.menuActuationReceiptFields) { _, new in new }
                return .driven(HonestContract.encodeStateB(
                    reason: .readbackUnavailable,
                    extras: extras
                ))
            case .failure:
                if classification.requiresPostActuationMenuReconciliation {
                    // No dialog is left for this run to own. A declared menu-cleanup refusal site
                    // is pre-leaf; a post-leaf site returns its menu refusal only after the script
                    // observed the dialog CLOSED (#942). The READY snapshot would route the pass
                    // into the dialog half, which never answers CLOSED, so the menu would never be
                    // reconciled. This is explicitly the menu-only case rather than a missing path.
                    let reconciledMenuClosed = await reconcileAfterExecutionFailure(.menuOnly)
                    // Discarding this Boolean is what made the receipt lie: the response derives
                    // `menu_state` from the classification, so a menu the parent had just observed
                    // closed was still reported `could_not_be_closed`. Carry it. The refusal itself
                    // is deliberately unchanged -- the pass establishes nothing about a dialog.
                    if reconciledMenuClosed {
                        return .failed(classification.withReconciledMenuClosed(), scriptResult: output)
                    }
                }
                return .failed(classification, scriptResult: output)
            }
        case .error:
            // Do this even when PID discovery fails. The durable checkpoint records whether the
            // child may have crossed a UI boundary, and a failed reconciliation is never evidence
            // that a dead child left no modal/menu behind.
            let issuance = ledger?.stage ?? .unknown
            let reconciliation: DialogFailureReconciliation
            if let snapshotPath = ledger?.preLeafWindowSnapshotPath {
                reconciliation = .snapshot(path: snapshotPath)
            } else {
                reconciliation = .unknown
            }
            let cleanupObservedClosed = await reconcileAfterExecutionFailure(reconciliation)
            return .failed(.failure(.executionFailed(
                issuance: issuance,
                cleanupObservedClosed: cleanupObservedClosed
            )))
        }
    }

    private enum StrayGoToPositionUIOutcome: Equatable { case closed, openOrUnknown }

    /// Kept as one generated fragment so the timeout reconciler and its no-System-Events parser
    /// regression test execute exactly the same parent-owned snapshot boundary behavior.
    /// The AppleScript handler that decides whether a window IS the Go To Position dialog, rendered
    /// from `AXLocalePolicy.goToPositionDialogTitle` rather than written out.
    ///
    /// It used to be a literal `if dialogTitle is "…" or …` chain, written twice — once in the
    /// position route and once in the stray-UI sweep — restating the titles the policy already
    /// declares. That is a second authority, and it behaved exactly like one: German was added to
    /// the LabelSet on 2026-09-12 and the route went on answering `dialog_unidentified_new_window`,
    /// because the two copies of the list were where the decision actually lived (#876). The menu
    /// path beside it had already been moved onto the policy for #519; this is the half that was
    /// left behind, and its own comment said so.
    ///
    /// `matches(_:mode:.exactStrict)` compares the whole string with no folding, so the rendered
    /// comparison is `is`, which is AppleScript's exact string equality.
    static func goToPositionDialogTitleHandlerAppleScript() -> String {
        // A title carrying a quote or a backslash would break out of the generated literal. None
        // does today, and one that did would be dropped rather than smuggled into the script — a
        // handler that silently accepts fewer titles refuses, which is the safe direction here.
        let titles = AXLocalePolicy.goToPositionDialogTitle.labels
            .filter { !$0.contains("\"") && !$0.contains("\\") }
            .map { "dialogTitle is \"\($0)\"" }
        let condition = titles.isEmpty ? "false" : titles.joined(separator: " or ")
        return """
        -- The measured, operable titles. Rendered from AXLocalePolicy.goToPositionDialogTitle, so a
        -- locale added to that LabelSet reaches this comparison; an unrecognised title is still
        -- withheld as unidentified rather than treated as an input target.
        on knownGoToPositionDialogTitle(dialogTitle)
            if \(condition) then return true
            return false
        end knownGoToPositionDialogTitle
        """
    }

    static func preLeafGoToPositionWindowSnapshotParserAppleScript() -> String {
        """
        use framework "Foundation"

        -- The timeout process must not infer ownership from a title. The child persisted readable
        -- known-dialog and total-window counts immediately before its leaf click; failure to read
        -- exactly that three-line format is unsafe, not empty.
        on preLeafGoToPositionWindowSnapshot(snapshotPath)
            try
                set snapshotText to (current application's NSString's stringWithContentsOfFile:snapshotPath encoding:(current application's NSUTF8StringEncoding) |error|:(missing value)) as text
                set originalTextItemDelimiters to AppleScript's text item delimiters
                -- Foundation preserves the writer's LF delimiters, so parse the persisted
                -- representation rather than assuming an AppleScript conversion to CR.
                set AppleScript's text item delimiters to linefeed
                set snapshotItems to text items of snapshotText
                set AppleScript's text item delimiters to originalTextItemDelimiters
                if (count of snapshotItems) is not 3 then return "UNREADABLE"
                if item 1 of snapshotItems is not "READY" then return "UNREADABLE"
                set matchingDialogCountText to item 2 of snapshotItems
                set totalWindowCountText to item 3 of snapshotItems
                if matchingDialogCountText is "" then return "UNREADABLE"
                if totalWindowCountText is "" then return "UNREADABLE"
                if matchingDialogCountText is not "0" and character 1 of matchingDialogCountText is "0" then return "UNREADABLE"
                if totalWindowCountText is not "0" and character 1 of totalWindowCountText is "0" then return "UNREADABLE"
                repeat with countCharacter in characters of matchingDialogCountText
                    set countCharacterText to contents of countCharacter
                    if countCharacterText is not in "0123456789" then return "UNREADABLE"
                end repeat
                repeat with countCharacter in characters of totalWindowCountText
                    set countCharacterText to contents of countCharacter
                    if countCharacterText is not in "0123456789" then return "UNREADABLE"
                end repeat
                set matchingDialogCount to matchingDialogCountText as integer
                set totalWindowCount to totalWindowCountText as integer
                if matchingDialogCount is less than 0 then return "UNREADABLE"
                if totalWindowCount is less than matchingDialogCount then return "UNREADABLE"
                return {matchingDialogCount, totalWindowCount}
            on error
                try
                    set AppleScript's text item delimiters to originalTextItemDelimiters
                end try
                return "UNREADABLE"
            end try
        end preLeafGoToPositionWindowSnapshot
        """
    }

    /// Reconcile the exact Go To Position modal before considering menu state. A menu-bar read does
    /// not describe a modal dialog, so a post-timeout `CLOSED` menu cannot authorise another route
    /// while an unobserved dialog remains on screen. A READY snapshot permits owned-dialog cleanup;
    /// an unknown snapshot state only observes and refuses if a dialog is present; the separate
    /// `menuOnly` state is the sole menu-only path.
    private static func observeAndClearStrayGoToPositionUI(
        reconciliation: DialogFailureReconciliation,
        executeScript: @escaping @Sendable (String, TimeInterval) async -> ChannelResult
    ) async -> StrayGoToPositionUIOutcome {
        let preLeafWindowSnapshotPath: String?
        let requiresUnownedDialogObservation: Bool
        switch reconciliation {
        case .menuOnly:
            preLeafWindowSnapshotPath = nil
            requiresUnownedDialogObservation = false
        case let .snapshot(path):
            preLeafWindowSnapshotPath = path
            requiresUnownedDialogObservation = false
        case .unknown:
            preLeafWindowSnapshotPath = nil
            requiresUnownedDialogObservation = true
        }
        let target = LogicProTarget.appleScriptTarget()
        // #892: the localized Cancel of this modal, resolved from AXLocalePolicy.cancelButton
        // rather than from three literals. The three were `Cancel`, `취소` and `キャンセル`, so a
        // Logic running in German, Spanish, French, Italian, Portuguese or either Chinese found no
        // button and every cleanup fell through to Escape -- which only actuates while the dialog
        // holds focus and actuates whatever is focused when it does not. `notFoundError: nil`
        // because this caller BRANCHES on not-found; raising would turn a defined fallback into
        // the same `UNREADABLE` an AX failure produces.
        let cancelResolution = AppleScriptMenuResolution.candidateResolution(
            elementKeyword: "button",
            labelSet: AXLocalePolicy.cancelButton,
            existsSuffix: " of dialogWindow",
            variableName: "cancelName",
            notFoundError: nil
        )
        let script = """
        on knownGoToPositionDialogSubrole(dialogSubrole)
            if dialogSubrole is "AXFloatingWindow" or dialogSubrole is "AXDialog" or dialogSubrole is "AXSystemDialog" then return true
            return false
        end knownGoToPositionDialogSubrole

        \(goToPositionDialogTitleHandlerAppleScript())

        \(preLeafGoToPositionWindowSnapshotParserAppleScript())

        on windowWasPresentBefore(currentGoToPositionDialogCount, preLeafGoToPositionDialogCount)
            if currentGoToPositionDialogCount is "UNREADABLE" then return "UNREADABLE"
            if preLeafGoToPositionDialogCount is "UNREADABLE" then return "UNREADABLE"
            if currentGoToPositionDialogCount is less than or equal to preLeafGoToPositionDialogCount then return true
            return false
        end windowWasPresentBefore

        on goToPositionDialogCount(theProcess)
            using terms from application "System Events"
                tell theProcess
                    try
                        set matchingWindowCount to 0
                        repeat with dialogWindow in every window
                            set dialogTitle to name of dialogWindow
                            if my knownGoToPositionDialogTitle(dialogTitle) then
                                set dialogSubrole to subrole of dialogWindow
                                if my knownGoToPositionDialogSubrole(dialogSubrole) then
                                    set dialogIsModal to value of attribute "AXModal" of dialogWindow
                                    if dialogIsModal is true then set matchingWindowCount to matchingWindowCount + 1
                                end if
                            end if
                        end repeat
                        return matchingWindowCount
                    on error
                        return "UNREADABLE"
                    end try
                end tell
            end using terms from
        end goToPositionDialogCount

        on goToPositionWindowCount(theProcess)
            using terms from application "System Events"
                tell theProcess
                    try
                        return count of every window
                    on error
                        return "UNREADABLE"
                    end try
                end tell
            end using terms from
        end goToPositionWindowCount

        -- Reconciliation may act only when the pre-leaf count was zero and exactly one matching
        -- dialog exists now. A nonzero pre-leaf count is reported without scanning for a target.
        on matchingGoToPositionDialog(theProcess, preLeafGoToPositionDialogCount)
            if preLeafGoToPositionDialogCount is "UNREADABLE" then return "UNREADABLE"
            if preLeafGoToPositionDialogCount is greater than 0 then return missing value
            using terms from application "System Events"
                tell theProcess
                    try
                        set matchingDialogWindows to {}
                        repeat with dialogWindow in every window
                            set dialogTitle to name of dialogWindow
                            if my knownGoToPositionDialogTitle(dialogTitle) then
                                set dialogSubrole to subrole of dialogWindow
                                if my knownGoToPositionDialogSubrole(dialogSubrole) then
                                    set dialogIsModal to value of attribute "AXModal" of dialogWindow
                                    if dialogIsModal is true then set end of matchingDialogWindows to contents of dialogWindow
                                end if
                            end if
                        end repeat
                        set currentGoToPositionDialogCount to count of matchingDialogWindows
                        set wasPresentBefore to my windowWasPresentBefore(currentGoToPositionDialogCount, preLeafGoToPositionDialogCount)
                        if wasPresentBefore is "UNREADABLE" then return "UNREADABLE"
                        if wasPresentBefore then return missing value
                        if currentGoToPositionDialogCount is not (preLeafGoToPositionDialogCount + 1) then return missing value
                        return item 1 of matchingDialogWindows
                    on error
                        return "UNREADABLE"
                    end try
                end tell
            end using terms from
        end matchingGoToPositionDialog

        on goToPositionDialogState(theProcess, preLeafGoToPositionDialogCount, preLeafGoToPositionWindowCount)
            if preLeafGoToPositionDialogCount is "UNREADABLE" then return "UNREADABLE"
            if preLeafGoToPositionWindowCount is "UNREADABLE" then return "UNREADABLE"
            if preLeafGoToPositionDialogCount is greater than 0 then return "PREEXISTING"
            set dialogWindow to my matchingGoToPositionDialog(theProcess, preLeafGoToPositionDialogCount)
            if dialogWindow is "UNREADABLE" then return "UNREADABLE"
            if dialogWindow is not missing value then return "OPEN"
            set currentGoToPositionDialogCount to my goToPositionDialogCount(theProcess)
            if currentGoToPositionDialogCount is "UNREADABLE" then return "UNREADABLE"
            if currentGoToPositionDialogCount is greater than preLeafGoToPositionDialogCount then return "UNIDENTIFIED"
            set currentGoToPositionWindowCount to my goToPositionWindowCount(theProcess)
            if currentGoToPositionWindowCount is "UNREADABLE" then return "UNREADABLE"
            if currentGoToPositionWindowCount is not preLeafGoToPositionWindowCount then return "UNIDENTIFIED"
            -- A fresh process has counts but not the pre-leaf AX references. Equal counts cannot
            -- distinguish a closed target from an unidentified replacement paired with a different
            -- disappearing window, so do not manufacture a CLOSED observation or release menu Escape.
            return "UNIDENTIFIED"
        end goToPositionDialogState

        -- System Events keystrokes are global. Re-check frontmost after proving the exact modal
        -- is Logic's AXFocusedWindow so a handoff during AX resolution cannot authorise Escape.
        on observedGoToPositionDialogFocusState(theProcess, dialogWindow)
            using terms from application "System Events"
                tell theProcess
                    try
                        set logicWasFrontmost to frontmost
                        if logicWasFrontmost is not true then return "NOT_FRONTMOST"
                        if not (exists dialogWindow) then return "MISSING"
                        set dialogTitle to name of dialogWindow
                        if not my knownGoToPositionDialogTitle(dialogTitle) then return "MISSING"
                        set dialogSubrole to subrole of dialogWindow
                        if not my knownGoToPositionDialogSubrole(dialogSubrole) then return "MISSING"
                        set dialogIsModal to value of attribute "AXModal" of dialogWindow
                        if dialogIsModal is not true then return "NOT_MODAL"
                        if not (exists attribute "AXFocusedWindow") then return "UNREADABLE"
                        set processFocusedWindow to value of attribute "AXFocusedWindow"
                        if processFocusedWindow is not dialogWindow then return "NOT_FOCUSED"
                        set logicIsStillFrontmost to frontmost
                        if logicIsStillFrontmost is not true then return "NOT_FRONTMOST"
                        return "FOCUSED"
                    on error
                        return "UNREADABLE"
                    end try
                end tell
            end using terms from
        end observedGoToPositionDialogFocusState

        on menuEscapeFocusState(theProcess)
            using terms from application "System Events"
                tell theProcess
                    try
                        set logicWasFrontmost to frontmost
                        if logicWasFrontmost is not true then return "NOT_FRONTMOST"
                        set anyOpen to false
                        repeat with menuBarItem in every menu bar item of menu bar 1
                            if selected of menuBarItem then set anyOpen to true
                        end repeat
                        if not anyOpen then return "CLOSED"
                        set logicIsStillFrontmost to frontmost
                        if logicIsStillFrontmost is not true then return "NOT_FRONTMOST"
                        return "FOCUSED"
                    on error
                        return "UNREADABLE"
                    end try
                end tell
            end using terms from
        end menuEscapeFocusState

        on dismissGoToPositionDialog(theProcess, preLeafGoToPositionDialogCount, preLeafGoToPositionWindowCount)
            set dialogState to my goToPositionDialogState(theProcess, preLeafGoToPositionDialogCount, preLeafGoToPositionWindowCount)
            if dialogState is "CLOSED" then return "CLOSED"
            if dialogState is not "OPEN" then return dialogState
            repeat 3 times
                set dialogWindow to my matchingGoToPositionDialog(theProcess, preLeafGoToPositionDialogCount)
                if dialogWindow is "UNREADABLE" then return "UNREADABLE"
                if dialogWindow is missing value then return my goToPositionDialogState(theProcess, preLeafGoToPositionDialogCount, preLeafGoToPositionWindowCount)
                set cancelPressed to false
                using terms from application "System Events"
                    tell theProcess
                        try
                            \(cancelResolution)
                            if cancelName is not missing value then
                                click button cancelName of dialogWindow
                                set cancelPressed to true
                            end if
                        on error
                        end try
                        if not cancelPressed then
                            set cleanupFocusState to my observedGoToPositionDialogFocusState(theProcess, dialogWindow)
                            if cleanupFocusState is not "FOCUSED" then return cleanupFocusState
                            key code 53
                        end if
                    end tell
                end using terms from
                delay 0.1
                set dialogState to my goToPositionDialogState(theProcess, preLeafGoToPositionDialogCount, preLeafGoToPositionWindowCount)
                if dialogState is "CLOSED" then return "CLOSED"
                if dialogState is not "OPEN" then return dialogState
            end repeat
            return "OPEN"
        end dismissGoToPositionDialog

        tell application "System Events"
            tell \(target.systemEventsProcessTarget)
                try
                    -- A READY snapshot establishes ownership for the dialog half. Without one, an
                    -- unknown dead-child state must still observe for an exact Go To Position dialog
                    -- before a menu-only CLOSED can be believed; it cannot cancel that unowned dialog.
                    if "\(preLeafWindowSnapshotPath ?? "")" is not "" then
                        set preLeafWindowSnapshot to my preLeafGoToPositionWindowSnapshot("\(preLeafWindowSnapshotPath ?? "")")
                        if preLeafWindowSnapshot is "UNREADABLE" then return "DIALOG_UNREADABLE"
                        set preLeafGoToPositionDialogCount to item 1 of preLeafWindowSnapshot
                        set preLeafGoToPositionWindowCount to item 2 of preLeafWindowSnapshot
                        set dialogCleanupState to my dismissGoToPositionDialog(it, preLeafGoToPositionDialogCount, preLeafGoToPositionWindowCount)
                        if dialogCleanupState is not "CLOSED" then return "DIALOG_" & dialogCleanupState
                    end if
                    if \(requiresUnownedDialogObservation) then
                        -- A dead child can deselect its leaf menu before Logic publishes the modal.
                        -- Reuse the write path's bounded appearance poll: one zero count is not a
                        -- CLOSED observation, and an unowned dialog may only be observed and refused.
                        repeat 20 times
                            delay 0.1
                            set unownedGoToPositionDialogCount to my goToPositionDialogCount(it)
                            if unownedGoToPositionDialogCount is "UNREADABLE" then return "DIALOG_UNREADABLE"
                            if unownedGoToPositionDialogCount is greater than 0 then return "DIALOG_UNIDENTIFIED"
                        end repeat
                    end if
                    repeat 3 times
                        set menuFocusState to my menuEscapeFocusState(it)
                        if menuFocusState is "CLOSED" then return "CLOSED"
                        if menuFocusState is not "FOCUSED" then return menuFocusState
                        key code 53
                        delay 0.1
                    end repeat
                    return "OPEN"
                on error
                    return "UNREADABLE"
                end try
            end tell
        end tell
        """
        guard case let .success(payload) = await executeScript(script, 4.0),
              let data = payload.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              (obj["result"] as? String) == "CLOSED"
        else { return .openOrUnknown }
        return .closed
    }

    // MARK: - Control-bar checkbox helpers (Logic Pro 12 transport)

    /// The bar's direct mode control, never the nested Customize Control Bar visibility option.
    private static func observedAutopunchControl(
        in controlBar: AXUIElement,
        runtime: AXLogicProElements.Runtime
    ) -> (element: AXUIElement, value: Bool)? {
        guard case let .success(children) = AXHelpers.childrenResult(controlBar, runtime: runtime.ax) else { return nil }
        var controls: [AXUIElement] = []
        for child in children {
            let roleRead: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                child, kAXRoleAttribute, runtime: runtime.ax)
            guard case let .success(role?) = roleRead else { return nil }
            guard role == kAXCheckBoxRole as String else { continue }
            switch AXLocalePolicy.elementMatchesResult(child, AXLocalePolicy.transportAutopunchControl,
                mode: .exactStrict, runtime: runtime.ax) {
            case .success(true): controls.append(child)
            case .success(false): continue
            case .failure: return nil
            }
        }
        guard controls.count == 1,
              let value = AXLogicProElements.readControlBarCheckboxValue(
                among: controls, matching: AXLocalePolicy.transportAutopunchControl, runtime: runtime)
        else { return nil }
        return (controls[0], value)
    }

    static func defaultToggleAutopunch(
        runtime: AXLogicProElements.Runtime = .production,
        mouseRuntime: AXMouseHelper.Runtime = .production
    ) -> ChannelResult {
        let controlBar = AXLogicProElements.getControlBar(runtime: runtime)
        guard let controlBar, let control = observedAutopunchControl(in: controlBar, runtime: runtime) else {
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "Autopunch toggle terminated because a unique readable mode checkbox was not "
                    + "found directly in Logic Pro's Control Bar.",
                extras: [
                    "button": AXLocalePolicy.transportAutopunchControl.canonical,
                    "operation": "transport.toggle_autopunch",
                    "control_bar_present": controlBar != nil,
                    "control_bar_checkboxes": controlBar.map {
                        transportLandmarkLabels(root: $0, role: kAXCheckBoxRole, runtime: runtime)
                    } ?? [],
                    "write_attempted": false,
                    "safe_to_retry": false,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                ]
            ))
        }

        let button = control.element
        let before = control.value
        let pressed = AXHelpers.performAction(button, kAXPressAction, runtime: runtime.ax)
        guard pressed else {
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "AXPress failed on Control Bar Autopunch",
                extras: [
                    "button": AXLocalePolicy.transportAutopunchControl.canonical,
                    "operation": "transport.toggle_autopunch",
                    "action": "axpress",
                    "safe_to_retry": true
                ]
            ))
        }

        var after: Bool?
        for _ in 0..<12 {
            usleep(50_000)
            guard let observed = observedAutopunchControl(in: controlBar, runtime: runtime),
                  CFEqual(observed.element, button) else { after = nil; break }
            after = observed.value
            if observed.value != before { break }
        }

        var extras: [String: Any] = [
            "button": AXLocalePolicy.transportAutopunchControl.canonical,
            "control": AXLocalePolicy.transportAutopunchControl.canonical,
            "operation": "transport.toggle_autopunch",
            "action": "axpress",
            "previous": before,
            "observed": after as Any? ?? NSNull()
        ]

        guard let after else {
            return .success(HonestContract.encodeStateB(
                reason: .readbackUnavailable,
                extras: extras
            ))
        }

        let requested = !before
        extras["requested"] = requested
        if after == requested {
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        return .success(HonestContract.encodeStateB(
            reason: .readbackMismatch,
            extras: extras
        ))
    }

    /// Click a control-bar checkbox named by a LabelSet, toggling its value.
    /// Returns nil if the checkbox couldn't be located — callers may fall back.
    private static func clickControlBarCheckbox(
        labels: AXLocalePolicy.LabelSet,
        reportAs: String,
        runtime: AXLogicProElements.Runtime = .production,
        mouseRuntime: AXMouseHelper.Runtime = .production
    ) -> ChannelResult? {
        guard let cb = AXLogicProElements.findControlBarCheckbox(
            named: labels, runtime: runtime
        ) else {
            return nil
        }
        let before = controlBarCheckboxValue(cb, runtime: runtime)
        var attempts: [String] = []

        for strategy in controlBarClickStrategies(
            element: cb,
            runtime: runtime,
            mouseRuntime: mouseRuntime
        ) {
            guard strategy.action() else {
                attempts.append("\(strategy.name):failed")
                continue
            }
            attempts.append(strategy.name)
            if let before {
                if let after = waitForControlBarCheckboxValue(
                    cb,
                    runtime: runtime,
                    matching: { $0 != before }
                ) {
                    return .success(HonestContract.encodeStateA(
                        extras: [
                            "button": reportAs,
                            "control": reportAs,
                            "observed": after,
                            "previous": before,
                            "action": strategy.name,
                            "attempts": attempts
                        ]
                    ))
                }
                // #1042: the press was delivered and the value did not read as changed. A toggle
                // has no target value, so a press that landed with its readback lagging and a
                // second press -- the next strategy here, or the next channel's key command --
                // turn the control back. Stop at the first delivered press and forbid fallback,
                // as #1045 did for pause.
                let observed = controlBarCheckboxValue(cb, runtime: runtime)
                return .error(HonestContract.encodeStateC(
                    error: .readbackMismatch,
                    hint: "control-bar checkbox '\(labels.canonical)' did not read as changed after \(strategy.name). "
                        + "The press was delivered and may have landed with readback lag; this MCP request "
                        + "terminated after the bounded readback without another press.",
                    extras: [
                        "button": reportAs,
                        "control": reportAs,
                        "previous": before,
                        "observed": observed as Any? ?? NSNull(),
                        "action": strategy.name,
                        "attempts": attempts,
                        "write_attempted": true,
                        "safe_to_retry": false,
                        "fallback_unsafe": true,
                        "terminal": true,
                        "terminal_scope": "mcp_request_only",
                        "automatic_read_attempts_exhausted": true,
                        "human_intervention_required": false,
                        "human_intervention_requests": 0,
                        "human_dependent_transitions": 0
                    ]
                ))
            } else {
                return .success(HonestContract.encodeStateB(
                    reason: .readbackUnavailable,
                    extras: [
                        "button": reportAs,
                        "control": reportAs,
                        "action": strategy.name,
                        "attempts": attempts
                    ]
                ))
            }
        }

        if let before {
            return .error(HonestContract.encodeStateC(
                error: .readbackMismatch,
                // Reached only when every strategy's action reported failure (#1042 returns above
                // on the first delivered one).
                hint: "control-bar checkbox '\(labels.canonical)' did not change; AXPress and AXConfirm both reported failure",
                extras: [
                    "button": reportAs,
                    "control": reportAs,
                    "observed": before,
                    "attempts": attempts,
                    "safe_to_retry": true
                ]
            ))
        }
        return .error(HonestContract.encodeStateC(
            error: .axWriteFailed,
            hint: "control-bar checkbox '\(labels.canonical)' had no readable value and no click strategy succeeded",
            extras: [
                "button": reportAs,
                "control": reportAs,
                "attempts": attempts,
                "safe_to_retry": true
            ]
        ))
    }

    /// `transport.stop` on a control bar that has a Stop button: press it while Play is on, and
    /// confirm by Play reading off.
    ///
    /// Nil leaves the old path in charge, and the old path is right in each of these: the lookup
    /// found no Stop button under the identifier (an older Logic; an unreadable or ambiguous lookup
    /// refuses instead, since the old path presses Play), Play unlocatable or unreadable (it refuses honestly), and Play
    /// already off (it answers with no write). The last one matters here, because the Stop button
    /// pressed on a stopped transport is Go to Beginning and moves the playhead.
    fileprivate static func pressControlBarStopButton(
        stopRecordPreAction: TransportPreActionReceipt,
        runtime: AXLogicProElements.Runtime
    ) -> ChannelResult? {
        guard let controlBar = AXLogicProElements.getControlBar(runtime: runtime),
              let play = AXLogicProElements.findControlBarCheckbox(
                  among: AXLogicProElements.controlBarCheckboxes(in: controlBar, runtime: runtime),
                  matching: AXLocalePolicy.transportPlayControl, runtime: runtime),
              controlBarCheckboxValue(play, runtime: runtime) == true else {
            return nil
        }
        let stopButton: AXUIElement
        switch AXLogicProElements.lookupControlBarStopButton(in: controlBar, runtime: runtime) {
        case .absent:
            return nil
        case .found(let element):
            stopButton = element
        case .unreadableOrAmbiguous(let why):
            var refused: [String: Any] = [
                "button": "Stop",
                "control": "Stop",
                "reason": "stop_button_unresolved",
                "write_attempted": false,
                "safe_to_retry": true,
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
            ]
            if stopRecordPreAction.writeAttempted {
                refused["record_clear_outcome"] = stopRecordPreAction.applied ? "applied" : "unconfirmed_after_write"
            }
            return .error(HonestContract.encodeStateC(
                error: .readbackUnavailable,
                hint: "Play is on, but the control bar Stop button could not be resolved (\(why)). Pressing the Play checkbox instead would restart playback on Logic 13, so nothing was pressed. This MCP request terminated.",
                extras: refused
            ))
        }
        var extras: [String: Any] = [
            "button": "Stop",
            "control": "Stop",
            "requested": false,
            "action": "axpress",
            "attempts": ["axpress"],
        ]
        if stopRecordPreAction.writeAttempted {
            extras["record_clear_outcome"] = stopRecordPreAction.applied ? "applied" : "unconfirmed_after_write"
        }
        if stopRecordPreAction.applied {
            extras["record_clear_applied"] = true
        }
        guard AXHelpers.performAction(stopButton, kAXPressAction, runtime: runtime.ax) else {
            var failed = extras
            failed["attempts"] = ["axpress:failed"]
            failed["write_attempted"] = true
            failed["safe_to_retry"] = false
            failed["fallback_unsafe"] = true
            failed["terminal"] = true
            failed["terminal_scope"] = "mcp_request_only"
            failed["human_intervention_required"] = false
            failed["human_intervention_requests"] = 0
            failed["human_dependent_transitions"] = 0
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "AXPress was attempted on the control bar Stop button, but its return value does not prove whether the action landed. Automatic handling terminated without another write.",
                extras: failed
            ))
        }
        if let observed = waitForControlBarCheckboxValue(play, runtime: runtime, matching: { $0 == false }) {
            extras["observed"] = observed
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        extras["observed"] = controlBarCheckboxValue(play, runtime: runtime) as Any? ?? NSNull()
        extras["write_attempted"] = true
        extras["safe_to_retry"] = false
        extras["fallback_unsafe"] = true
        extras["terminal"] = true
        extras["terminal_scope"] = "mcp_request_only"
        extras["automatic_read_attempts_exhausted"] = true
        extras["human_intervention_required"] = false
        extras["human_intervention_requests"] = 0
        extras["human_dependent_transitions"] = 0
        return .error(HonestContract.encodeStateC(
            error: .readbackMismatch,
            hint: "The control bar Stop button was pressed, but the Play checkbox did not read off after the bounded readback. This MCP request terminated without another press.",
            extras: extras
        ))
    }

    /// Ensure a control-bar checkbox matches `desired` state. Reads current
    /// value and clicks only if it differs. Returns nil if the checkbox
    /// cannot be located (caller may fall back).
    private static func setControlBarCheckboxValue(
        labels: AXLocalePolicy.LabelSet,
        reportAs: String,
        desired: Bool,
        runtime: AXLogicProElements.Runtime = .production,
        mouseRuntime: AXMouseHelper.Runtime = .production
    ) -> ChannelResult? {
        // The receipt's token is NOT the LabelSet's canonical. A canonical is written for
        // MATCHING -- `transportPlayControl` carries `"play"` because the control is read by
        // containment -- and the receipt's `button` is an API contract that has said `"Play"`
        // since #255. Folding the two broke that contract, and
        // `japaneseCreatorStudioPlayUsesExactLocalizedCheckboxAndReadback` caught it: the
        // operation's own name is the stable token, in every language, and the labels are how the
        // control is found.
        let english = reportAs
        guard let cb = AXLogicProElements.findControlBarCheckbox(
            named: labels, runtime: runtime
        ) else {
            return nil
        }
        guard let current = controlBarCheckboxValue(cb, runtime: runtime) else {
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "control-bar checkbox '\(english)' current value is unreadable; refusing unsafe toggle-click for desired=\(desired)",
                extras: [
                    "button": english,
                    "control": english,
                    "requested": desired,
                    "safe_to_retry": true
                ]
            ))
        }
        let baseExtras: [String: Any] = [
            "button": english,
            "control": english,
            "requested": desired
        ]
        if current == desired {
            return .success(HonestContract.encodeStateA(
                extras: baseExtras.merging([
                    "observed": desired,
                    "action": "no-op"
                ]) { _, new in new }
            ))
        }

        var attempts: [String] = []
        for strategy in controlBarClickStrategies(
            element: cb,
            runtime: runtime,
            mouseRuntime: mouseRuntime
        ) {
            guard strategy.action() else {
                attempts.append("\(strategy.name):failed")
                continue
            }
            attempts.append(strategy.name)
            if let observed = waitForControlBarCheckboxValue(
                cb,
                runtime: runtime,
                matching: { $0 == desired }
            ) {
                return .success(HonestContract.encodeStateA(
                    extras: baseExtras.merging([
                        "observed": observed,
                        "action": strategy.name,
                        "attempts": attempts
                    ]) { _, new in new }
                ))
            }
            // A delivered press may have changed this toggle before AX reports its new value.
            // AXConfirm or a later channel could turn Play/Record back again. Only an action
            // that reported no delivery may advance to the next strategy.
            let observed = controlBarCheckboxValue(cb, runtime: runtime)
            return .error(HonestContract.encodeStateC(
                error: .readbackMismatch,
                hint: "control-bar checkbox '\(english)' did not read as desired=\(desired) after \(strategy.name). "
                    + "The press was delivered and may have landed with readback lag; this MCP request "
                    + "terminated after the bounded readback without another press.",
                extras: baseExtras.merging([
                    "observed": observed as Any? ?? NSNull(),
                    "action": strategy.name,
                    "attempts": attempts,
                    "write_attempted": true,
                    "safe_to_retry": false,
                    "fallback_unsafe": true,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "automatic_read_attempts_exhausted": true,
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0
                ]) { _, new in new }
            ))
        }

        let observed = controlBarCheckboxValue(cb, runtime: runtime) as Any
        return .error(HonestContract.encodeStateC(
            error: .readbackMismatch,
            hint: "control-bar checkbox '\(english)' did not reach desired=\(desired) after AXPress / AXConfirm attempts",
            extras: baseExtras.merging([
                "observed": observed,
                "attempts": attempts,
                "safe_to_retry": true
            ]) { _, new in new }
        ))
    }

    private struct ControlBarClickStrategy {
        let name: String
        let action: () -> Bool
    }

    private static func controlBarClickStrategies(
        element: AXUIElement,
        runtime: AXLogicProElements.Runtime,
        mouseRuntime: AXMouseHelper.Runtime
    ) -> [ControlBarClickStrategy] {
        // ADR-001 coordinate ban: the control-bar checkboxes are actuated by
        // AXPress/AXConfirm only. The former mouse-click (element-derived HID
        // click) rung is removed — Cycle/Metronome retain keycmd (C/K) channel
        // fallbacks and Count-In routes native AXPress-first (#255), so the
        // non-coordinate paths preserve full function. `mouseRuntime` is left in
        // the signature (still threaded by the test doubles) but is no longer
        // read here; a clear-win control-bar toggle must never post a mouse event.
        _ = mouseRuntime
        return [
            ControlBarClickStrategy(name: "axpress", action: {
                AXHelpers.performAction(element, kAXPressAction, runtime: runtime.ax)
            }),
            ControlBarClickStrategy(name: "axconfirm", action: {
                AXHelpers.performAction(element, kAXConfirmAction, runtime: runtime.ax)
            }),
        ]
    }

    private static func controlBarCheckboxValue(
        _ element: AXUIElement,
        runtime: AXLogicProElements.Runtime
    ) -> Bool? {
        guard let raw = AXHelpers.getValue(element, runtime: runtime.ax) else { return nil }
        if let n = raw as? NSNumber {
            switch n.doubleValue {
            case 0: return false
            case 1: return true
            default: return nil
            }
        }
        if let b = raw as? Bool { return b }
        if let i = raw as? Int {
            switch i {
            case 0: return false
            case 1: return true
            default: return nil
            }
        }
        if let s = raw as? String {
            let normalized = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if ["1", "true", "yes", "on"].contains(normalized) { return true }
            if ["0", "false", "no", "off"].contains(normalized) { return false }
        }
        return nil
    }

    private static func waitForControlBarCheckboxValue(
        _ element: AXUIElement,
        runtime: AXLogicProElements.Runtime,
        matching predicate: (Bool) -> Bool
    ) -> Bool? {
        for _ in 0..<12 {
            usleep(50_000)
            if let value = controlBarCheckboxValue(element, runtime: runtime),
               predicate(value) {
                return value
            }
        }
        return nil
    }

}
