import ApplicationServices
import Foundation

/// A marker's name is written in Logic's separate Marker Text window (Navigate > Open Marker Text).
///
/// Measured on Logic 13.0 (LB-98): the window opens on the marker under the playhead, and with its
/// Catch switch off it keeps that marker while the playhead, the playback or the selected row moves
/// on. The text area inside the Marker List has no such switch and follows the playhead, so a name
/// written there could land on another marker.
///
/// The window does not say which marker it holds. Only its text does, so a name is written only
/// where no other marker can hold that text.
extension AccessibilityChannel {
    /// The first answer of `read`, asked again every 50 ms for at most half a second.
    private static func settled<Value>(_ read: () -> Value?) -> Value? {
        for attempt in 1...10 {
            if let value = read() { return value }
            if attempt < 10 { usleep(50_000) }
        }
        return nil
    }

    /// Presses the checkbox `find` names until it reads `wanted`, for at most a second. Nil when it
    /// does; otherwise the step and the last answer to a press.
    ///
    /// Logic can answer an error to a press that worked, so the state decides: a press is repeated
    /// only on a checkbox that still reads the other way, and one whose value does not read is looked
    /// up again and never pressed. An element that no longer exists was never pressed.
    private static func press(
        to wanted: Bool,
        stage: String,
        runtime: AXHelpers.Runtime,
        find: () -> AXUIElement?
    ) -> String? {
        var answer: String?
        var unreached = "not_found"
        var looksBeforeNextPress = 0
        for look in 1...20 {
            if look > 1 { usleep(50_000) }
            guard let control = find() else { continue }
            guard let state: NSNumber = AXHelpers.getAttribute(control, kAXValueAttribute, runtime: runtime) else {
                unreached = "state_unread"
                continue
            }
            if state.boolValue == wanted { return nil }
            if looksBeforeNextPress > 0 {
                looksBeforeNextPress -= 1
                continue
            }
            switch AXHelpers.performActionResult(control, kAXPressAction, runtime: runtime) {
            case .success:
                answer = "accepted"
                looksBeforeNextPress = 8
            case .failure(.status(let status)) where status.raw == AXError.invalidUIElement.rawValue:
                answer = status.diagnosticLabel
            case .failure(let error):
                if case .status(let status) = error { answer = status.diagnosticLabel } else { answer = "unavailable" }
                looksBeforeNextPress = 4
            }
        }
        return answer.map { "\(stage)_press \($0)" } ?? "\(stage) \(unreached)"
    }

    /// Whether the playhead is at rest inside marker `index`, the marker Logic then opens the Marker
    /// Text window on, whatever row the list shows as selected.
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

    /// Another marker the Marker Text window could hold without its text telling it from `target`, or
    /// nil. An automatic name is stored as `Marker ##`, so all automatic markers hold the same first
    /// line, and their notes are not known.
    ///
    /// With `target` nil it is asked for a marker still to be made, whose name will be automatic.
    static func markerIndistinguishable(from target: Int?, in markers: [MarkerState]) -> MarkerState? {
        func isAutomatic(_ name: String) -> Bool {
            AXLocalePolicy.markerContainerKeywords.labels.contains { word in
                guard let found = name.range(of: word, options: [.anchored, .caseInsensitive]) else { return false }
                let number = name[found.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                return !number.isEmpty && number.allSatisfy(\.isNumber)
            }
        }
        let name = target.flatMap { index in markers.first { $0.id == index }?.name }
        return markers.first { other in
            other.id != target
                && (other.name == name || (name.map(isAutomatic) ?? true) && isAutomatic(other.name))
        }
    }

    /// Why a name cannot be written now, whatever marker it is for; nil when it can be tried.
    /// `stage` is nil when Logic could not be read.
    static func markerNamingObstacle(runtime: AXLogicProElements.Runtime) -> (stage: String, hint: String)? {
        guard case .success(let json) = defaultGetTransportState(runtime: runtime),
              let transport = decodeJSONValue(TransportState.self, from: json) else {
            return ("transport_unread", "The transport could not be read.")
        }
        if transport.isPlaying || transport.isRecording {
            return ("transport_running", "A marker is named only while the transport is stopped.")
        }
        if !AXLogicProElements.markerTextWindows(runtime: runtime).isEmpty {
            return ("text_window_open", "A Marker Text window is open, and opening Marker Text again would show "
                + "another marker in it. Close that window first.")
        }
        return nil
    }

    /// The write was answered with an error and the text could not be read afterwards.
    static let markerNameOutcomeUnknown = "text_value_unknown"

    private static func playheadIsInside(
        marker index: Int, of markers: [MarkerState], runtime: AXLogicProElements.Runtime
    ) -> Bool {
        guard case .success(let json) = defaultGetTransportState(runtime: runtime),
              let transport = decodeJSONValue(TransportState.self, from: json) else { return false }
        return playheadIsInside(marker: index, of: markers, transport: transport)
    }

    /// Writes `name` as the first paragraph of marker `index`; Logic lists that paragraph as the name
    /// and keeps the ones below it as the marker's notes, which stay.
    ///
    /// `failedStage` is nil when it was written, otherwise the step that did not hold, and then
    /// nothing was written; after `markerNameOutcomeUnknown` it may have been. `extras` say what was
    /// not put back.
    static func writeMarkerName(
        _ name: String,
        toMarker index: Int,
        of markers: [MarkerState],
        runtime: AXLogicProElements.Runtime
    ) -> (failedStage: String?, extras: [String: Any]) {
        guard playheadIsInside(marker: index, of: markers, runtime: runtime) else { return ("target_unproved", [:]) }
        // The answer to the press is not its result: the window that appears is.
        if case .notPressed = pressMenuItem(
            AXLocalePolicy.openMarkerTextMenuItem, in: AXLocalePolicy.navigateMenuBar, runtime: runtime) {
            return ("text_window_menu", [:])
        }
        guard let window = settled({ AXLogicProElements.markerTextWindows(runtime: runtime).first }) else {
            return ("text_window", [:])
        }
        func catchSwitch() -> AXUIElement? {
            AXHelpers.findAllDescendants(of: window, role: kAXCheckBoxRole, maxDepth: 8, runtime: runtime.ax).first {
                AXLocalePolicy.catchPlayheadToggle.matches(AXHelpers.getDescription($0, runtime: runtime.ax))
            }
        }
        func editSwitch() -> AXUIElement? {
            AXHelpers.findAllDescendants(of: window, role: kAXCheckBoxRole, maxDepth: 8, runtime: runtime.ax).first {
                AXLocalePolicy.markerListEditMenuButton.matches(AXHelpers.getDescription($0, runtime: runtime.ax))
            }
        }
        func editor() -> AXUIElement? {
            AXHelpers.findAllDescendants(of: window, role: kAXTextAreaRole, maxDepth: 8, runtime: runtime.ax).first
        }
        func text() -> String? {
            editor().flatMap { AXHelpers.getAttribute($0, kAXValueAttribute, runtime: runtime.ax) }
        }
        func setCatch(_ on: Bool) -> String? {
            press(to: on, stage: "catch", runtime: runtime.ax) { catchSwitch() }
        }
        func setEditing(_ on: Bool) -> String? {
            press(to: on, stage: "edit_control", runtime: runtime.ax) { editSwitch() }
        }
        // Logic remembers the Catch switch for the next window, so it is put back.
        let wasCatching: NSNumber? = settled {
            catchSwitch().flatMap {
                AXHelpers.getAttribute($0, kAXValueAttribute, runtime: runtime.ax)
            }
        }

        func write() -> String? {
            guard wasCatching != nil else { return "catch state_unread" }
            if let failure = setCatch(false) { return failure }
            if let failure = setEditing(true) { return failure }
            // The window stays with its marker from here on. Its text has to be the target's and fit no
            // other marker: `##` in it stands for the marker's number.
            func canHold(_ text: String, _ marker: MarkerState) -> Bool {
                let line = String(text.prefix { !$0.isNewline })
                return [line, line.replacingOccurrences(of: "##", with: String(marker.id + 1))]
                    .contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == marker.name }
            }
            guard let bound = settled({ text().flatMap { canHold($0, markers[index]) ? $0 : nil } }) else {
                return "bound_text"
            }
            guard !markers.contains(where: { $0.id != markers[index].id && canHold(bound, $0) }) else {
                return "bound_text_not_unique"
            }
            guard let editor = settled({ () -> AXUIElement? in
                guard let editor = editor(), AXHelpers.setAttribute(
                    editor, kAXFocusedAttribute, kCFBooleanTrue, runtime: runtime.ax) else { return nil }
                return editor
            }) else { return "editor_focus" }
            guard text() == bound else { return "bound_text" }
            let renamed = name + bound.drop { !$0.isNewline }
            if AXHelpers.setAttribute(editor, kAXValueAttribute, renamed as CFString, runtime: runtime.ax) { return nil }
            // Logic can answer an error to something it did, so the text decides.
            let now = settled(text)
            if now == renamed { return nil }
            return now == bound ? "editor_value" : markerNameOutcomeUnknown
        }
        let failedStage = write()

        var extras: [String: Any] = [:]
        _ = setEditing(false)
        if wasCatching?.boolValue == true, setCatch(true) != nil { extras["marker_text_catch_restored"] = false }
        if let button: AXUIElement = AXHelpers.getAttribute(window, kAXCloseButtonAttribute, runtime: runtime.ax) {
            _ = AXHelpers.performAction(button, kAXPressAction, runtime: runtime.ax)
        }
        if settled({ AXLogicProElements.markerTextWindows(runtime: runtime).isEmpty ? true : nil }) == nil {
            extras["marker_text_window_closed"] = false
        }
        return (failedStage, extras)
    }
}
