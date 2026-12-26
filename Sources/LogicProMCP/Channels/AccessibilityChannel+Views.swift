@preconcurrency import ApplicationServices
import Foundation

/// `toggle_view` and `zoom_to_fit` on Logic's own controls, without a key.
///
/// Measured on Logic 13.0 (7801), ko, 2026-12-23. The control bar's boxes for the Library, the Inspector,
/// the Mixer and the editors took AXPress with Logic and with Finder in front (0.00 to 0.14 s); one press
/// answered -25205 and took all the same, so the box decides. Their identifiers are not localized.
extension AccessibilityChannel {
    enum MainWindowPane: String {
        case library = "controlBar/libraryButton"
        case inspector = "controlBar/inspectorButton"
        case mixer = "controlBar/mixerButton"
        case editors = "controlBar/editorsButton"
    }

    /// Only an absent button permits a menu fallback. A refused lookup is inconclusive.
    static func paneBoxes(_ pane: MainWindowPane, in window: AXUIElement? = nil, runtime: AXLogicProElements.Runtime) -> [AXUIElement]? {
        switch AXLogicProElements.controlBarResolution(in: window, runtime: runtime) {
        case .refused: return nil
        case .absent: return []
        case .found(let bar):
            var matches: [AXUIElement] = []
            for box in AXLogicProElements.controlBarCheckboxes(in: bar, runtime: runtime) {
                let id: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                    box, kAXIdentifierAttribute, runtime: runtime.ax)
                switch id {
                case .success(let value) where value == pane.rawValue: matches.append(box)
                case .failure(let error) where !error.isDefinitiveAbsence: return nil
                default: break
                }
            }
            return matches
        }
    }

    static func paneBox(_ pane: MainWindowPane, runtime: AXLogicProElements.Runtime) -> AXUIElement? {
        guard let boxes = paneBoxes(pane, runtime: runtime), boxes.count == 1 else { return nil }
        return boxes[0]
    }

    static func reachPane(_ box: AXUIElement, to desired: Bool?, runtime: AXLogicProElements.Runtime,
                          permittingPress: () -> Bool = { true }) -> Press.Outcome? {
        Press.reach(box, to: desired, within: 2_000_000, permittingPress: permittingPress, runtime: runtime.ax) {
            isOn(box, runtime: runtime)
        }
    }

    static func isOn(_ element: AXUIElement, runtime: AXLogicProElements.Runtime) -> Bool? {
        (AXHelpers.getAttribute(element, kAXValueAttribute as String, runtime: runtime.ax) as NSNumber?)?.boolValue
    }

    static func toggleView(_ operation: String, runtime: AXLogicProElements.Runtime, visible: Bool? = nil) async -> ChannelResult {
        switch operation {
        case "view.toggle_library": return togglePane(.library, operation, runtime, desired: visible)
        case "view.toggle_inspector": return togglePane(.inspector, operation, runtime)
        case "view.toggle_mixer": return togglePane(.mixer, operation, runtime)
        case "view.toggle_piano_roll": return await toggleEditor(AXLocalePolicy.pianoRollEditorTab, operation, runtime)
        case "view.toggle_score_editor": return await toggleEditor(AXLocalePolicy.scoreEditorTab, operation, runtime)
        case "view.toggle_step_editor": return await toggleStepEditor(operation, runtime)
        case "automation.toggle_view": return toggleAutomation(operation, runtime)
        default: return .notSent("Unsupported view: \(operation)")
        }
    }

    private static func viewRefusal(_ operation: String, _ error: HonestContract.FailureError, _ hint: String) -> ChannelResult {
        .error(HonestContract.encodeStateC(error: error, hint: "\(operation): \(hint)",
            extras: ["operation": operation, "write_attempted": false]))
    }

    private static func viewResult(
        _ operation: String, before: Bool, target: Bool, after: Bool?, via: String, answer: String? = nil, pressed: Bool = true
    ) -> ChannelResult {
        var extras: [String: Any] = ["operation": operation, "visible_before": before, "requested_visible": target,
                                     "visible": after ?? NSNull(), "via": via, "write_attempted": pressed]
        if let answer { extras["press_answer"] = answer }
        if after == target { return .success(HonestContract.encodeStateA(extras: extras)) }
        return .success(HonestContract.encodeStateB(reason: after == nil ? .readbackUnavailable : .readbackMismatch, extras: extras))
    }

    private static let customizedBar = "its button is not in Logic's control bar, or could not be read; nothing was pressed. "
        + "View > Customize Control Bar and Display shows it again"

    private static func togglePane(_ pane: MainWindowPane, _ operation: String, _ runtime: AXLogicProElements.Runtime, desired: Bool? = nil) -> ChannelResult {
        guard let box = paneBox(pane, runtime: runtime),
              let press = reachPane(box, to: desired, runtime: runtime, permittingPress: {
                  operation != "view.toggle_mixer" || OperationTraceContext.admitMenuChoice()
              }) else {
            return viewRefusal(operation, .elementNotFound, customizedBar)
        }
        return viewResult(operation, before: press.before, target: press.target, after: press.after,
                          via: "control_bar_button", answer: press.refusal, pressed: press.pressed)
    }

    /// The automation button of the Tracks area's own toolbar. Logic gives it no name, only a help tag that ends in
    /// its shortcut. An open Piano Roll has a button of the same name, but with a description and in its own area.
    private static func toggleAutomation(_ operation: String, _ runtime: AXLogicProElements.Runtime) -> ChannelResult {
        guard let window = AXLogicProElements.mainWindow(runtime: runtime) else {
            return viewRefusal(operation, .elementNotFound, "Logic's project window was not found")
        }
        let buttons = AXHelpers.findAllDescendants(of: window, role: kAXCheckBoxRole as String, maxDepth: 5,
                                                   outsideContentTables: true, runtime: runtime.ax).filter {
            AXHelpers.getAttribute($0, kAXSubroleAttribute as String, runtime: runtime.ax) == "AXSegment"
                && AXLocalePolicy.tracksAutomationButtonHelp.matches(AXHelpers.getHelp($0, runtime: runtime.ax), mode: .prefix)
        }
        guard buttons.count == 1,
              let press = Press.reach(buttons[0], to: nil, within: 3_000_000, runtime: runtime.ax, read: { isOn(buttons[0], runtime: runtime) }) else {
            return viewRefusal(operation, .elementNotFound, "the automation button of the Tracks area was not found or could not be read; nothing was pressed")
        }
        return viewResult(operation, before: press.before, target: press.target, after: press.after,
                          via: "tracks_toolbar_button", answer: press.refusal)
    }

    /// The editors share one pane below the Tracks area. Which tabs it has depends on what is selected: with a
    /// MIDI region or an instrument track it has Piano Roll and Score, with an audio track neither (measured).
    private static func toggleEditor(
        _ label: AXLocalePolicy.LabelSet, _ operation: String, _ runtime: AXLogicProElements.Runtime
    ) async -> ChannelResult {
        guard let box = paneBox(.editors, runtime: runtime), let open = isOn(box, runtime: runtime),
              let window = AXLogicProElements.mainWindow(runtime: runtime) else {
            return viewRefusal(operation, .elementNotFound, customizedBar)
        }
        /// Read anew each time: Logic makes other tab elements when a tab is pressed.
        func tab() -> AXUIElement? {
            let tabs = AXHelpers.findAllDescendants(of: window, role: kAXRadioButtonRole as String, maxDepth: 4,
                                                    outsideContentTables: true, runtime: runtime.ax)
                .filter { AXLocalePolicy.elementMatches($0, label, runtime: runtime.ax) }
            return tabs.count == 1 ? tabs[0] : nil
        }
        func shown() -> Bool? {
            guard let open = isOn(box, runtime: runtime) else { return nil }
            return open ? tab().flatMap { isOn($0, runtime: runtime) } : false
        }
        func pressBox(_ on: Bool) -> Bool {
            reachPane(box, to: on, runtime: runtime)?.reached == true
        }
        if open, shown() == true {
            _ = pressBox(false)
            return viewResult(operation, before: true, target: false, after: shown(), via: "control_bar_button")
        }
        guard open || pressBox(true) else {
            return viewResult(operation, before: false, target: true, after: shown(), via: "control_bar_button")
        }
        guard await waitForEffect(2, { tab() != nil }), let found = tab() else {
            let restored = open || pressBox(false)
            return .error(HonestContract.encodeStateC(
                error: .unsupportedState,
                hint: "\(operation): Logic offers this editor only for a MIDI region or an instrument track, and the present selection has none. "
                    + (open ? "Nothing was pressed." : restored ? "The editor pane was opened to look and is closed again." : "The editor pane was opened to look and stayed open."),
                extras: ["operation": operation, "write_attempted": !open, "editors_restored": restored]))
        }
        var answer: String?
        if isOn(found, runtime: runtime) != true { answer = Press.once(found, runtime: runtime.ax) }
        _ = await waitForEffect(2) { shown() == true }
        return viewResult(operation, before: false, target: true, after: shown(), via: "editor_tab", answer: answer)
    }

    /// Logic 13.0 has no tab for the Step Editor, only its own window: Window > Open Step Editor opens one
    /// with Logic in front, and pressing the item again opens a second.
    private static func toggleStepEditor(_ operation: String, _ runtime: AXLogicProElements.Runtime) async -> ChannelResult {
        /// Nil when the windows did not read.
        func editors() -> [AXUIElement]? {
            guard let app = AXLogicProElements.appRoot(runtime: runtime),
                  let windows: [AXUIElement] = AXHelpers.getAttribute(app, kAXWindowsAttribute as String, runtime: runtime.ax) else { return nil }
            return windows.filter { window in
                // "<project> - <region> - Step Editor"
                let title = AXHelpers.getTitle(window, runtime: runtime.ax) ?? ""
                return title.components(separatedBy: " - ").last.map { AXLocalePolicy.stepEditorWindowTitle.matches($0) } ?? false
            }
        }
        guard let open = editors() else { return viewRefusal(operation, .readbackUnavailable, "Logic's windows could not be read; nothing was pressed") }
        if !open.isEmpty {
            for window in open {
                if let close: AXUIElement = AXHelpers.getAttribute(window, kAXCloseButtonAttribute as String, runtime: runtime.ax) {
                    Press.once(close, runtime: runtime.ax)
                }
            }
            _ = await waitForEffect(2) { editors()?.isEmpty == true }
            return viewResult(operation, before: true, target: false, after: editors().map { !$0.isEmpty }, via: "window_close_button")
        }
        guard !AXLogicProElements.dialogPresent(runtime: runtime) else {
            return viewRefusal(operation, .unsupportedState, "a dialog is open in Logic; nothing was pressed")
        }
        guard case .found(let item) = AXLogicProElements.menuItemRead(
            labelPath: [AXLocalePolicy.windowMenuBar, AXLocalePolicy.openStepEditorMenuItem], runtime: runtime) else {
            return viewRefusal(operation, .elementNotFound, "Window > Open Step Editor was not found; nothing was pressed")
        }
        guard await acquireLogicFrontmost(processRuntime: .production) else {
            return viewRefusal(operation, .logicNotFrontmost, "the item acts only with Logic in front, and it could not be brought there; nothing was pressed")
        }
        let answer = Press.once(item, runtime: runtime.ax)
        _ = await waitForEffect(3) { editors()?.isEmpty == false }
        return viewResult(operation, before: false, target: true, after: editors().map { !$0.isEmpty }, via: "window_menu_item", answer: answer)
    }

    // MARK: - One bar back or forward

    /// Rewind and Forward by one bar, on the bar slider of the control bar's position display.
    ///
    /// One AXValue write moves the playhead by one bar toward the value, in about 0.1 s, with Logic and with Finder in
    /// front, stopped and playing; the beat stays (measured on Logic 13.0, ko, 2026-12-23; AXIncrement moves ten).
    /// Logic's own Rewind from inside a bar goes to that bar's start and Forward to the next bar's, so a standing
    /// playhead is brought to beat 1 as well. While Logic plays the beat runs on and is left alone.
    static func stepOneBar(forward: Bool, runtime: AXLogicProElements.Runtime) async -> ChannelResult {
        let operation = forward ? "transport.fast_forward" : "transport.rewind"
        /// The elements are read anew each time: Logic replaces them when the position is set another way.
        func position() -> [Int]? {
            let sliders = AXLogicProElements.playheadPositionSliders(runtime: runtime)
            let labels = [AXLocalePolicy.barSliderLabel, AXLocalePolicy.beatSliderLabel,
                          AXLocalePolicy.subdivisionSliderLabel, AXLocalePolicy.tickSliderLabel]
            guard (2...labels.count).contains(sliders.count) else { return nil }
            var values: [Int] = []
            for (slider, label) in zip(sliders, labels) {
                guard label.matches(AXHelpers.getDescription(slider, runtime: runtime.ax)),
                      let value = AXValueExtractors.extractSliderValue(slider, runtime: runtime.ax),
                      let component = Int(exactly: value) else { return nil }
                values.append(component)
            }
            return values
        }
        func write(_ index: Int, _ value: Int) {
            let sliders = AXLogicProElements.playheadPositionSliders(runtime: runtime)
            guard sliders.indices.contains(index) else { return }
            _ = AXHelpers.setAttribute(sliders[index], kAXValueAttribute as String, value as CFNumber, runtime: runtime.ax)
        }
        guard let before = position(),
              let playing = AXLogicProElements.readControlBarCheckboxValue(matching: AXLocalePolicy.transportPlayControl, runtime: runtime) else {
            return .error(HonestContract.encodeStateC(error: .elementNotFound,
                hint: "\(operation): Logic's control bar shows no bar and beat or no Play button, so nothing was sent. Choose a display with beats.",
                extras: ["operation": operation, "write_attempted": false]))
        }
        let inside = !playing && before.dropFirst().contains { $0 != 1 }
        let target = forward ? before[0] + 1 : inside ? before[0] : max(1, before[0] - 1)
        func text(_ values: [Int]?) -> Any { values.map { $0.map(String.init).joined(separator: ".") } ?? NSNull() }
        var extras: [String: Any] = ["operation": operation, "requested_bar": target, "observed_before": text(before),
                                     "via": "control_bar_position_slider", "verify_source": "control_bar_position"]
        if target == before[0], !inside {
            extras.merge(["observed": text(before), "write_attempted": false, "unchanged": true]) { _, new in new }
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        if target != before[0] {
            write(0, target)
            _ = await waitForEffect(1) { position()?.first != before[0] }
        }
        // One write is one step and AXDecrement ten, so a beat takes a few and a tick up to about thirty.
        for index in before.indices.dropFirst() where !playing {
            for _ in 0..<40 {
                let sliders = AXLogicProElements.playheadPositionSliders(runtime: runtime)
                guard let now = position(), now[0] == target, now.count == before.count,
                      sliders.count == now.count, now[index] != 1 else { break }
                if now[index] > 11 { _ = AXHelpers.performAction(sliders[index], kAXDecrementAction as String, runtime: runtime.ax) } else { write(index, 1) }
                _ = await waitForEffect(0.5) { position().map { $0.indices.contains(index) ? $0[index] : 1 } != now[index] }
            }
        }
        // A write can briefly display the requested value before the
        // stopped playhead settles. Judge only the fresh reading.
        if !playing { try? await Task.sleep(for: .milliseconds(150)) }
        let after = position()
        extras.merge(["observed": text(after), "write_attempted": true]) { _, new in new }
        let landed = after.map { now in
            // On rewind, target + 1 is the original bar. It cannot prove movement.
            guard now.count == before.count else { return false }
            if playing { return now[0] == target || (forward && now[0] == target + 1) }
            return now[0] == target && now.dropFirst().allSatisfy { $0 == 1 }
        }
        if landed == true { return .success(HonestContract.encodeStateA(extras: extras)) }
        return .success(HonestContract.encodeStateB(reason: after == nil ? .readbackUnavailable : .readbackMismatch, extras: extras))
    }

    // MARK: - Zoom to fit

    /// Zooms and scrolls the Tracks area so that the selected regions, or all of them when none is selected,
    /// fill it. Logic's own command is a key that toggles; this always fits.
    ///
    /// Both zoom sliders and both scroll bars take AXValue with Logic and with Finder in front, and the regions'
    /// frames follow within 0.06 s (measured). The largest value at which the regions still fit is searched,
    /// because the width does not follow the slider by a rule Logic states.
    static func zoomToFit(runtime: AXLogicProElements.Runtime) async -> ChannelResult {
        let operation = "nav.zoom_to_fit"
        func refuse(_ error: HonestContract.FailureError, _ hint: String) -> ChannelResult { viewRefusal(operation, error, hint + "; nothing was changed") }
        guard let window = AXLogicProElements.mainWindow(runtime: runtime),
              case .success(let content) = trackContent(in: window, runtime: runtime),
              let scroll: AXUIElement = AXHelpers.getAttribute(content, kAXParentAttribute as String, runtime: runtime.ax),
              let sliders = zoomSliders(above: scroll, runtime: runtime) else {
            return refuse(.elementNotFound, "the Tracks area with its two zoom sliders was not found")
        }
        guard case .success(let read) = enumerateRegionItems(runtime: runtime, requiringCompleteTraversal: true, keepingOutOfView: true),
              read.readsWholeTree else {
            return refuse(.readbackUnavailable, "the regions could not be read completely. A folded track stack hides its regions: expand it")
        }
        func frame(_ element: AXUIElement) -> CGRect? {
            guard let origin = AXHelpers.getPosition(element, runtime: runtime.ax),
                  let size = AXHelpers.getSize(element, runtime: runtime.ax) else { return nil }
            return CGRect(origin: origin, size: size)
        }
        let selected = read.regions.map(\.item).filter { regionSelectionFlag($0, runtime: runtime.ax) == true }
        let targets = selected.isEmpty ? read.regions.map(\.item) : selected
        let placed = targets.compactMap { item in frame(item).map { (item, $0) } }
        guard !placed.isEmpty else { return refuse(.elementNotFound, "the project has no region to fit") }
        guard placed.count == targets.count else { return refuse(.readbackUnavailable, "the place of a region could not be read") }
        // Zooming keeps the order, so the four outermost regions stand for all of them.
        let outermost = [placed.min { $0.1.minX < $1.1.minX }!.0, placed.max { $0.1.maxX < $1.1.maxX }!.0,
                         placed.min { $0.1.minY < $1.1.minY }!.0, placed.max { $0.1.maxY < $1.1.maxY }!.0]
        func extent() -> CGRect? {
            let frames = outermost.compactMap(frame)
            return frames.count == 4 ? frames.dropFirst().reduce(frames[0]) { $0.union($1) } : nil
        }
        let bars = AXHelpers.getChildren(scroll, runtime: runtime.ax).filter { AXHelpers.getRole($0, runtime: runtime.ax) == kAXScrollBarRole as String }
        func bar(_ orientation: String) -> AXUIElement? {
            bars.first { AXHelpers.getAttribute($0, kAXOrientationAttribute as String, runtime: runtime.ax) == orientation }
        }
        let across = bar(kAXHorizontalOrientationValue as String), down = bar(kAXVerticalOrientationValue as String)
        guard let area = frame(scroll) else { return refuse(.readbackUnavailable, "the size of the Tracks area could not be read") }
        // A scroll bar is one point longer at each end than what is visible beside it.
        let view = CGSize(width: across.flatMap(frame).map { $0.width - 2 } ?? area.width,
                          height: down.flatMap(frame).map { $0.height - 2 } ?? area.height)
        func value(_ element: AXUIElement) -> Double? {
            (AXHelpers.getAttribute(element, kAXValueAttribute as String, runtime: runtime.ax) as NSNumber?)?.doubleValue
        }
        func write(_ element: AXUIElement, _ number: Double) {
            _ = AXHelpers.setAttribute(element, kAXValueAttribute as String, number as CFNumber, runtime: runtime.ax)
        }
        guard let startAcross = value(sliders.across), let startDown = value(sliders.down), extent() != nil else {
            return refuse(.readbackUnavailable, "the present zoom could not be read")
        }

        func fit(_ slider: AXUIElement, _ available: CGFloat, _ length: (CGRect) -> CGFloat) async {
            var low = 0.0, high = 1.0
            for _ in 0..<10 where !Task.isCancelled {
                let middle = (low + high) / 2, old = extent().map(length)
                write(slider, middle)
                _ = await waitForEffect(0.1) { extent().map(length) != old }
                guard let now = extent().map(length) else { return }
                if now <= available { low = middle } else { high = middle }
            }
            let old = extent().map(length)
            if value(slider) != low { write(slider, low) }
            _ = await waitForEffect(0.1) { extent().map(length) != old }
        }
        await fit(sliders.across, view.width - 20) { $0.width }
        await fit(sliders.down, view.height) { $0.height }

        func scrollTo(_ bar: AXUIElement?, _ start: CGFloat, _ whole: CGFloat, _ visible: CGFloat) {
            guard let bar, whole > visible else { return }
            write(bar, Double(min(1, max(0, start / (whole - visible)))))
        }
        if let all = frame(content), let now = extent() {
            scrollTo(across, now.minX - all.minX - 9, all.width, view.width)
            scrollTo(down, now.midY - all.minY - view.height / 2, all.height, view.height)
        }
        func inView() -> Bool {
            guard let now = extent() else { return false }
            return CGRect(origin: area.origin, size: view).insetBy(dx: -2, dy: -2).contains(now)
        }
        let fits = await waitForEffect(1) { inView() }
        let extras: [String: Any] = [
            "operation": operation, "scope": selected.isEmpty ? "all_regions" : "selected_regions", "regions": targets.count,
            "zoom_before": ["horizontal": startAcross, "vertical": startDown],
            "zoom_after": ["horizontal": value(sliders.across) ?? NSNull(), "vertical": value(sliders.down) ?? NSNull()] as [String: Any],
            "verify_source": "region_frames", "write_attempted": true,
        ]
        if fits { return .success(HonestContract.encodeStateA(extras: extras)) }
        return .success(HonestContract.encodeStateB(reason: extent() == nil ? .readbackUnavailable : .readbackMismatch, extras: extras))
    }

    /// The horizontal and vertical zoom slider of the area that holds `element`. An open editor has sliders of
    /// the same names in its own area, so the way goes up from the element, not down from the window.
    private static func zoomSliders(above element: AXUIElement, runtime: AXLogicProElements.Runtime) -> (across: AXUIElement, down: AXUIElement)? {
        var above: AXUIElement? = AXHelpers.getAttribute(element, kAXParentAttribute as String, runtime: runtime.ax)
        for _ in 0..<8 {
            guard let area = above, AXHelpers.getRole(area, runtime: runtime.ax) != kAXWindowRole as String else { return nil }
            let controls = AXHelpers.getChildren(area, runtime: runtime.ax)
                .filter { AXHelpers.getRole($0, runtime: runtime.ax) == kAXGroupRole as String }
                .flatMap { AXHelpers.getChildren($0, runtime: runtime.ax) }
                .filter { AXHelpers.getRole($0, runtime: runtime.ax) == kAXSliderRole as String }
            func named(_ label: AXLocalePolicy.LabelSet) -> [AXUIElement] {
                controls.filter { AXLocalePolicy.elementMatches($0, label, runtime: runtime.ax) }
            }
            let across = named(AXLocalePolicy.horizontalZoomSlider), down = named(AXLocalePolicy.verticalZoomSlider)
            if across.count == 1, down.count == 1 { return (across[0], down[0]) }
            above = AXHelpers.getAttribute(area, kAXParentAttribute as String, runtime: runtime.ax)
        }
        return nil
    }
}
