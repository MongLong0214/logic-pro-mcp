import ApplicationServices
import Foundation

extension AccessibilityChannel {
    /// The first answer of `read`, asked again every 50 ms for at most half a second.
    private static func settled<Value>(_ read: () -> Value?) -> Value? {
        for attempt in 1...10 {
            if let value = read() { return value }
            if attempt < 10 { usleep(50_000) }
        }
        return nil
    }

    /// Presses the control `find` names until it reads `wanted`, for at most a second. `failure` is nil
    /// when it does; otherwise it names the step and the last answer to a press.
    ///
    /// A press is repeated only on a control that still reads the other way, so a press that worked
    /// although it was reported as refused is not undone. An element that no longer exists was never
    /// pressed and is looked up at once; after any other answer the state gets time to follow.
    ///
    /// Only an AXButton (the control before Logic 13) has no state, and it is pressed once. A
    /// checkbox whose value, or a control whose role, does not read is looked up again and never
    /// pressed: this window answers -25200 and -25202 while it is rebuilt, and a press on a checkbox
    /// that is already on would turn it off.
    private static func press(
        to wanted: Bool,
        stage: String,
        runtime: AXHelpers.Runtime,
        find: () -> AXUIElement?
    ) -> (control: AXUIElement?, failure: String?) {
        var answer: String?
        var unreached = "not_found"
        var looksBeforeNextPress = 0
        for look in 1...20 {
            if look > 1 { usleep(50_000) }
            guard let control = find() else { continue }
            let isButton = AXHelpers.getRole(control, runtime: runtime) == (kAXButtonRole as String)
            let state: NSNumber? = isButton
                ? nil : AXHelpers.getAttribute(control, kAXValueAttribute, runtime: runtime)
            if !isButton {
                guard let state else {
                    unreached = "state_unread"
                    continue
                }
                if state.boolValue == wanted {
                    Log.info("marker_name step=\(stage) looks=\(look) press=\(answer ?? "none")", subsystem: "ax")
                    return (control, nil)
                }
            }
            if looksBeforeNextPress > 0 {
                looksBeforeNextPress -= 1
                continue
            }
            switch AXHelpers.performActionResult(control, kAXPressAction, runtime: runtime) {
            case .success:
                if isButton { return (control, nil) }
                answer = "accepted"
                looksBeforeNextPress = 8
            case .failure(.status(let status)) where status.raw == AXError.invalidUIElement.rawValue:
                answer = status.diagnosticLabel
                Log.info("marker_name step=\(stage) look=\(look) press_refused=\(status.diagnosticLabel)", subsystem: "ax")
            case .failure(let error):
                let label: String
                if case .status(let status) = error { label = status.diagnosticLabel } else { label = "unavailable" }
                answer = label
                Log.info("marker_name step=\(stage) look=\(look) press_refused=\(label)", subsystem: "ax")
                if isButton { return (nil, "\(stage)_press \(label)") }
                looksBeforeNextPress = 4
            }
        }
        return (nil, answer.map { "\(stage)_press \($0)" } ?? "\(stage) \(unreached)")
    }

    /// Whether Logic's marker text editor belongs to marker `index`.
    ///
    /// The editor holds the marker under the PLAYHEAD, whatever row the list shows as selected.
    /// Measured on Logic 13.0: selecting a row through AX left the editor on the old marker every
    /// time, and a name written then renamed that one; moving the playhead moved the editor 7 of 7
    /// times, with it open or closed and with the list's Catch Playhead on or off. During playback it
    /// moves on by itself, so nothing is proved then.
    ///
    /// The control bar may show bar and beat only. Its digits are rounded down, so the playhead is
    /// inside when they are not before the marker's start and are before the next marker's.
    static func playheadIsInside(marker index: Int, of markers: [MarkerState], transport: TransportState?) -> Bool {
        func parts(_ position: String) -> [Int] { position.split(separator: ".").compactMap { Int($0) } }
        guard let transport, !transport.isPlaying, !transport.isRecording,
              let shown = transport.positionReadback.map({ parts($0.value) }), shown.count >= 2,
              markers.indices.contains(index), markers[index].positionSource == .parser,
              markers.filter({ $0.position == markers[index].position }).count == 1 else { return false }
        let start = parts(markers[index].position)
        let startShown = Array(start.prefix(shown.count))
        guard startShown == shown
            ? start.dropFirst(shown.count).allSatisfy({ $0 == 1 })
            : startShown.lexicographicallyPrecedes(shown) else { return false }
        guard markers.indices.contains(index + 1) else { return true }
        let next = markers[index + 1]
        return next.positionSource == .parser
            && shown.lexicographicallyPrecedes(parts(next.position).prefix(shown.count))
    }

    /// The write was answered with an error and the editor's text could not be read afterwards.
    static let markerNameOutcomeUnknown = "editor_value_unknown"

    private static func playheadIsInside(
        marker index: Int, of markers: [MarkerState], runtime: AXLogicProElements.Runtime
    ) -> Bool {
        guard case .success(let json) = defaultGetTransportState(runtime: runtime),
              let transport = decodeJSONValue(TransportState.self, from: json) else { return false }
        return playheadIsInside(marker: index, of: markers, transport: transport)
    }

    /// Writes `name` as the first paragraph of marker `index`; Logic lists that paragraph as the name
    /// and keeps the ones below it as the marker's notes, which stay. Nil when it was written,
    /// otherwise the step that did not hold, and then nothing was written; after
    /// `markerNameOutcomeUnknown` it may have been.
    static func writeMarkerName(
        _ name: String,
        toMarker index: Int,
        of markers: [MarkerState],
        in window: AXUIElement,
        runtime: AXLogicProElements.Runtime
    ) -> String? {
        guard playheadIsInside(marker: index, of: markers, runtime: runtime) else { return "target_unproved" }
        let madeMain = AXHelpers.setAttribute(window, kAXMainAttribute, kCFBooleanTrue, runtime: runtime.ax)
        let raised = AXHelpers.performAction(window, kAXRaiseAction, runtime: runtime.ax)
        guard madeMain || raised else { return "window" }
        usleep(100_000)

        // The answer to a press is not its result here: on Logic 13.0 the press that turned the
        // text-area toggle on was answered -25205 every time. So a step is a state to reach.
        let shown = press(to: true, stage: "text_area_toggle", runtime: runtime.ax) {
            markerTextAreaToggle(in: window, runtime: runtime.ax)
        }
        if let failure = shown.failure { return failure }
        let editing = press(to: true, stage: "edit_control", runtime: runtime.ax) {
            markerEditControl(in: window, runtime: runtime.ax)
        }
        if let failure = editing.failure { return failure }
        // Ending the editing keeps what was written, and writes nothing by itself.
        defer {
            _ = press(to: false, stage: "edit_control", runtime: runtime.ax) {
                markerEditControl(in: window, runtime: runtime.ax)
            }
        }

        let focusedEditor = settled { () -> AXUIElement? in
            guard let editor = AXHelpers.findAllDescendants(
                of: window, role: kAXTextAreaRole, maxDepth: 8, runtime: runtime.ax
            ).first, AXHelpers.setAttribute(
                editor, kAXFocusedAttribute, kCFBooleanTrue, runtime: runtime.ax
            ) else { return nil }
            let focused: NSNumber? = AXHelpers.getAttribute(editor, kAXFocusedAttribute, runtime: runtime.ax)
            return focused?.boolValue == true ? editor : nil
        }
        guard let editor = focusedEditor else { return "editor_focus" }

        // The text follows the playhead a moment late, and it holds the notes that must be kept. An
        // automatic name is stored as "Marker ##" and listed with the row's number in its place, so
        // the text alone would fit every automatic marker; the playhead below is the proof.
        let text = settled { () -> String? in
            guard let text: String = AXHelpers.getAttribute(editor, kAXValueAttribute, runtime: runtime.ax)
            else { return nil }
            let listed = text.prefix { !$0.isNewline }
                .replacingOccurrences(of: "##", with: String(index + 1))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return listed == markers[index].name ? text : nil
        }
        guard let text else { return "editor_text" }
        // Nothing may come between this reading and the write: a playhead that moves on takes the open
        // editor with it.
        let read = DispatchTime.now().uptimeNanoseconds
        guard playheadIsInside(marker: index, of: markers, runtime: runtime) else { return "target_unproved" }
        let proved = DispatchTime.now().uptimeNanoseconds
        let renamed = name + text.drop { !$0.isNewline }
        let accepted = AXHelpers.setAttribute(editor, kAXValueAttribute, renamed as CFString, runtime: runtime.ax)
        let done = DispatchTime.now().uptimeNanoseconds
        Log.info("marker_name accepted=\(accepted) playhead_read_us=\((proved - read) / 1000) "
            + "write_us=\((done - proved) / 1000)", subsystem: "ax")
        if accepted { return nil }
        // Logic can answer an error to something it did, so the text decides.
        let now = settled { () -> String? in
            AXHelpers.getAttribute(editor, kAXValueAttribute, runtime: runtime.ax)
        }
        if now == renamed { return nil }
        return now == text ? "editor_value" : markerNameOutcomeUnknown
    }

    private static func markerTextAreaToggle(
        in window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> AXUIElement? {
        AXHelpers.findAllDescendants(
            of: window,
            role: kAXCheckBoxRole,
            maxDepth: 8,
            runtime: runtime
        ).first {
            AXLocalePolicy.markerEditToggle.matches(
                AXHelpers.getDescription($0, runtime: runtime))
        }
    }

    /// The control that puts the selected marker's text into editing. Logic 13 publishes it as a
    /// checkbox (measured on 13.0, ko-KR: AXCheckBox `편집`, off, and no AXButton of that name),
    /// earlier builds as a button. Looking for the button alone wrote no name on Logic 13.
    static func markerEditControl(
        in window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> AXUIElement? {
        AXHelpers.findAllDescendants(of: window, role: kAXButtonRole, maxDepth: 8, runtime: runtime).first {
            AXLocalePolicy.markerListEditMenuButton.matches(AXHelpers.getDescription($0, runtime: runtime))
        } ?? AXHelpers.findAllDescendants(of: window, role: kAXCheckBoxRole, maxDepth: 8, runtime: runtime).first {
            AXLocalePolicy.markerListEditMenuButton.matches(AXHelpers.getDescription($0, runtime: runtime))
        }
    }
}
