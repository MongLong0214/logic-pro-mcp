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
/// where no other marker can hold that text. Where another one can, the name goes into the field of
/// Navigate > Rename Marker, whose place in the ruler says which marker it belongs to (LB-129).
/// Opening that field deletes the marker's notes however it is left (24 of 24), so it is opened only
/// on a marker whose text was read and holds nothing below its name.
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
            AXHelpers.findAllDescendants(of: window, role: kAXCheckBoxRole, maxDepth: 8, outsideContentTables: true, runtime: runtime.ax).first {
                AXLocalePolicy.catchPlayheadToggle.matches(AXHelpers.getDescription($0, runtime: runtime.ax))
            }
        }
        func editSwitch() -> AXUIElement? {
            AXHelpers.findAllDescendants(of: window, role: kAXCheckBoxRole, maxDepth: 8, outsideContentTables: true, runtime: runtime.ax).first {
                AXLocalePolicy.markerListEditMenuButton.matches(AXHelpers.getDescription($0, runtime: runtime.ax))
            }
        }
        func editor() -> AXUIElement? {
            AXHelpers.findAllDescendants(of: window, role: kAXTextAreaRole, maxDepth: 8, outsideContentTables: true, runtime: runtime.ax).first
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
            // other marker.
            guard let bound = settled({ text().flatMap { markerText($0, canBe: markers[index]) ? $0 : nil } }) else {
                return "bound_text"
            }
            guard !markers.contains(where: { $0.id != markers[index].id && markerText(bound, canBe: $0) }) else {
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
        AXHelpers.$cleanupDeadline.withValue(AXHelpers.cleanupLimit()) {
            _ = setEditing(false)
            if wasCatching?.boolValue == true, setCatch(true) != nil { extras["marker_text_catch_restored"] = false }
            if !closeMarkerText(window, runtime: runtime) { extras["marker_text_window_closed"] = false }
        }
        return (failedStage, extras)
    }

    /// Whether `text` can be the text of `marker`: `##` in it stands for the marker's number.
    private static func markerText(_ text: String, canBe marker: MarkerState) -> Bool {
        let line = String(text.prefix { !$0.isNewline })
        return [line, line.replacingOccurrences(of: "##", with: String(marker.id + 1))]
            .contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == marker.name }
    }

    private static func closeMarkerText(_ window: AXUIElement, runtime: AXLogicProElements.Runtime) -> Bool {
        AXHelpers.$cleanupDeadline.withValue(AXHelpers.cleanupLimit()) {
            if let button: AXUIElement = AXHelpers.getAttribute(window, kAXCloseButtonAttribute, runtime: runtime.ax) {
                _ = AXHelpers.performAction(button, kAXPressAction, runtime: runtime.ax)
            }
            return settled({ AXLogicProElements.markerTextWindows(runtime: runtime).isEmpty && !AXHelpers.walkStopped ? true : nil }) != nil
        }
    }

    // MARK: - Navigate > Rename Marker

    /// The field starts this far right of the playhead's mark when the playhead is at the marker's
    /// start (23 of 23), and is this wide.
    private static let markerFieldOffset: CGFloat = 10, markerFieldWidth: CGFloat = 202

    /// A field was opened on a marker that is not the target.
    static let markerFieldElsewhere = "field_place"
    /// The name was written and the field did not close.
    static let markerFieldStillOpen = "field_open"
    /// Rename Marker was pressed and no field was seen; one may still come.
    static let markerFieldNotSeen = "rename_field"
    /// The field was open and did not take the name.
    static let markerFieldValue = "field_value"
    /// The steps that failed after Rename Marker was pressed.
    static let markerFieldPressed = [markerFieldElsewhere, markerFieldStillOpen, markerFieldNotSeen, markerFieldValue]

    private static func positionParts(_ position: String) -> [Int] { position.split(separator: ".").compactMap { Int($0) } }

    /// Whether every one of `markers` is at least one bar away from `position`. Zoomed out, a bar is
    /// 7 px wide, and nothing closer can be told apart by its place in the ruler.
    static func isABarAway(_ position: [Int], from markers: [MarkerState]) -> Bool {
        guard position.count == 4 else { return false }
        return markers.allSatisfy { marker in
            let other = positionParts(marker.position)
            guard marker.positionSource == .parser, other.count == 4 else { return false }
            let (low, high) = position.lexicographicallyPrecedes(other) ? (position, other) : (other, position)
            return !high.lexicographicallyPrecedes([low[0] + 1] + low.dropFirst())
        }
    }

    /// A marker too close to where Create Marker would put a new one for its field to be told apart.
    static func markerTooCloseToANewOne(in markers: [MarkerState], runtime: AXLogicProElements.Runtime) -> MarkerState? {
        guard case .success(let json) = defaultGetTransportState(runtime: runtime),
              let shown = decodeJSONValue(TransportState.self, from: json)?.positionReadback.map({ positionParts($0.value) }),
              shown.count >= 2 else { return markers.first }
        let bars = shown[1] == 1 ? [shown[0]] : [shown[0], shown[0] + 1]
        return markers.first { marker in bars.contains { !isABarAway([$0, 1, 1, 1], from: [marker]) } }
    }

    private static func playheadIsAtStart(
        ofMarker index: Int, of markers: [MarkerState], runtime: AXLogicProElements.Runtime
    ) -> Bool {
        guard case .success(let json) = defaultGetTransportState(runtime: runtime),
              let transport = decodeJSONValue(TransportState.self, from: json),
              playheadIsInside(marker: index, of: markers, transport: transport),
              let shown = transport.positionReadback.map({ positionParts($0.value) }) else { return false }
        return positionParts(markers[index].position).starts(with: shown)
    }

    /// The whole text of the marker under the playhead, read in the Marker Text window.
    private static func markerTextUnderPlayhead(
        expecting marker: MarkerState, runtime: AXLogicProElements.Runtime
    ) -> (text: String?, closed: Bool) {
        if case .notPressed = pressMenuItem(
            AXLocalePolicy.openMarkerTextMenuItem, in: AXLocalePolicy.navigateMenuBar, runtime: runtime) { return (nil, true) }
        guard let window = settled({ AXLogicProElements.markerTextWindows(runtime: runtime).first }) else { return (nil, true) }
        let text: String? = settled {
            AXHelpers.findAllDescendants(of: window, role: kAXTextAreaRole, maxDepth: 8, outsideContentTables: true, runtime: runtime.ax).first
                .flatMap { AXHelpers.getAttribute($0, kAXValueAttribute, runtime: runtime.ax) }
                .flatMap { markerText($0, canBe: marker) ? $0 : nil }
        }
        return (text, closeMarkerText(window, runtime: runtime))
    }

    /// The Tracks area's ruler: the topmost one of the window that shows the playhead.
    static func tracksRuler(in window: AXUIElement, runtime: AXHelpers.Runtime) -> AXUIElement? {
        AXHelpers.findAllDescendants(
            of: window, role: kAXValueIndicatorRole, maxDepth: 14, outsideContentTables: true, runtime: runtime)
            .filter { AXLocalePolicy.playheadThumb.matches(AXHelpers.getDescription($0, runtime: runtime)) }
            .compactMap { thumb in AXHelpers.getPosition(thumb, runtime: runtime).map { (thumb, $0.y) } }
            .min { $0.1 < $1.1 }
            .flatMap { AXHelpers.getAttribute($0.0, kAXParentAttribute, runtime: runtime) }
    }

    /// Writes `name` into the field Navigate > Rename Marker opens on marker `index`, for a marker the
    /// Marker Text window cannot be tied to. Results as in `writeMarkerName`; after one of
    /// `markerFieldPressed` something may have changed.
    static func writeMarkerNameInField(
        _ name: String,
        toMarker index: Int,
        of markers: [MarkerState],
        runtime: AXLogicProElements.Runtime,
        bringForward: () -> Void = {}
    ) -> (failedStage: String?, extras: [String: Any]) {
        let ax = runtime.ax
        guard isABarAway(positionParts(markers[index].position), from: markers.filter { $0.id != markers[index].id }) else {
            return ("neighbour_too_close", [:])
        }
        func atStart() -> Bool { playheadIsAtStart(ofMarker: index, of: markers, runtime: runtime) }
        guard atStart() else { return ("target_unproved", [:]) }
        var extras: [String: Any] = [:]
        let read = markerTextUnderPlayhead(expecting: markers[index], runtime: runtime)
        if !read.closed { return ("text_window_close", ["marker_text_window_closed": false]) }
        guard let text = read.text, atStart() else { return ("notes_unread", extras) }
        guard !text.contains(where: \.isNewline) else { return ("marker_has_notes", extras) }

        guard let app = AXLogicProElements.appRoot(runtime: runtime) else { return ("tracks_window", extras) }
        func openField() -> AXUIElement? {
            guard let focused: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute, runtime: ax),
                  AXHelpers.getRole(focused, runtime: ax) == kAXTextFieldRole else { return nil }
            return focused
        }
        guard openField() == nil else { return ("text_field_open", extras) }
        // The menu item is disabled while the Marker List is Logic's main window.
        let mainBefore: AXUIElement? = AXHelpers.getAttribute(app, kAXMainWindowAttribute, runtime: ax)
        guard focusArrangeWindow(runtime: runtime), let window = AXLogicProElements.mainWindow(runtime: runtime),
              let ruler = tracksRuler(in: window, runtime: ax) else { return ("ruler", extras) }
        // With the focus in a pane beside the tracks, like the List Editors, Rename Marker opens no field. The
        // focus is moved with Logic in front: behind another application the field did not open (2026-12-23).
        if let focused: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute, runtime: ax),
           !isInTracksArea(focused, runtime) {
            bringForward()
            _ = focusTracksArea(runtime)
        }
        func markX() -> CGFloat? {
            AXHelpers.getChildren(ruler, runtime: ax)
                .first { AXLocalePolicy.playheadThumb.matches(AXHelpers.getDescription($0, runtime: ax)) }
                .flatMap { AXHelpers.getPosition($0, runtime: ax)?.x }
        }
        let view = bringMarkerFieldIntoView(ruler: ruler, window: window, markX: markX, runtime: runtime)
        defer {
            if case .scrolled(let bar, let was, _) = view { _ = AXHelpers.setAttribute(bar, kAXValueAttribute, was, runtime: ax) }
            if let mainBefore, !CFEqual(mainBefore, window) {
                _ = AXHelpers.setAttribute(mainBefore, kAXMainAttribute, kCFBooleanTrue, runtime: ax)
            }
        }
        switch view {
        case .fits, .scrolled(_, _, inView: true): break
        case .unknown, .scrolled(_, _, inView: false): return ("field_out_of_view", extras)
        }

        func write() -> String? {
            var opened: AXUIElement?
            var pressed = false
            // A press on the item while it is still disabled only refreshes its menu, and Logic then may
            // replace the item (LB-149), so it is looked up for every press. The field of an earlier press
            // can come late: after the first press nothing here ends without looking for it.
            for _ in 1...3 where opened == nil {
                guard let item = AXLogicProElements.menuItem(
                    labelPath: [AXLocalePolicy.navigateMenuBar, AXLocalePolicy.renameMarkerMenuItem], runtime: runtime)
                else {
                    if pressed { break }
                    return "rename_menu"
                }
                guard let mark = markX(), atStart(), openField() == nil, markX() == mark else {
                    if pressed { break }
                    return "target_unproved"
                }
                pressed = true
                _ = AXHelpers.performAction(item, kAXPressAction, runtime: ax)
                opened = settled { openField() }
            }
            guard let field = opened ?? settled({ openField() }) else { return markerFieldNotSeen }
            func leave() -> Bool {
                _ = AXHelpers.performAction(field, kAXConfirmAction, runtime: ax)
                return settled({ openField() == nil ? true : nil }) != nil
            }
            // The ruler may still be scrolling, so the two places count once they read the same twice.
            var last: [CGFloat]?
            let place: [CGFloat]? = settled {
                guard let mark = markX(), let left = AXHelpers.getPosition(field, runtime: ax)?.x else { return nil }
                defer { last = [mark, left] }
                return last == [mark, left] ? [mark, left] : nil
            }
            guard let place, abs(place[1] - place[0] - markerFieldOffset) <= 2, atStart() else {
                extras["other_marker_notes_may_be_lost"] = true
                return leave() ? markerFieldElsewhere : markerFieldStillOpen
            }
            guard AXHelpers.setAttribute(field, kAXValueAttribute, name as CFString, runtime: ax)
                    || AXHelpers.getAttribute(field, kAXValueAttribute, runtime: ax) == name else {
                return leave() ? markerFieldValue : markerFieldStillOpen
            }
            return leave() ? nil : markerFieldStillOpen
        }
        return (write(), extras)
    }

    private enum MarkerFieldView {
        case fits
        case scrolled(bar: AXUIElement, was: NSNumber, inView: Bool)
        /// Whether the field would fit could not be read, or the view could not be scrolled.
        case unknown
    }

    /// Logic pushes the field left where it would pass the ruler's right end, and its place then names
    /// no marker, so the view is scrolled first.
    private static func bringMarkerFieldIntoView(
        ruler: AXUIElement, window: AXUIElement, markX: () -> CGFloat?, runtime logic: AXLogicProElements.Runtime
    ) -> MarkerFieldView {
        let runtime = logic.ax
        guard let origin = AXHelpers.getPosition(ruler, runtime: runtime),
              let size = AXHelpers.getSize(ruler, runtime: runtime) else { return .unknown }
        func fits() -> Bool {
            guard let mark = markX() else { return false }
            return mark > origin.x && mark + markerFieldOffset + markerFieldWidth < origin.x + size.width - 4
        }
        if fits() { return .fits }
        let bars = AXHelpers.findAllDescendants(
            of: window, role: kAXScrollAreaRole, maxDepth: 14, outsideContentTables: true, runtime: runtime)
            .filter { area in AXHelpers.getPosition(area, runtime: runtime).map { abs($0.x - origin.x) < 2 } == true }
            .compactMap { AXHelpers.getAttribute($0, kAXHorizontalScrollBarAttribute, runtime: runtime) as AXUIElement? }
        guard let bar = bars.first,
              let was: NSNumber = AXHelpers.getAttribute(bar, kAXValueAttribute, runtime: runtime),
              case .success(let content) = trackContent(in: window, runtime: logic),
              let width = AXHelpers.getSize(content, runtime: runtime)?.width, width > size.width else { return .unknown }
        for _ in 1...4 {
            guard let mark = markX(),
                  let value: NSNumber = AXHelpers.getAttribute(bar, kAXValueAttribute, runtime: runtime) else { break }
            let wanted = value.doubleValue + Double((mark - origin.x - 150) / (width - size.width))
            _ = AXHelpers.setAttribute(bar, kAXValueAttribute, min(1, max(0, wanted)) as CFNumber, runtime: runtime)
            usleep(100_000)
            if fits() { return .scrolled(bar: bar, was: was, inView: true) }
        }
        return .scrolled(bar: bar, was: was, inView: false)
    }
}
