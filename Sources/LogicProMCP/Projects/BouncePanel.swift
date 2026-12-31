import ApplicationServices
import Foundation

/// Logic's Bounce window (File > Bounce > Project or Section): what decides the file, read from the window.
struct BounceSettings: Codable, Equatable, Sendable {
    struct Control: Codable, Equatable, Sendable {
        /// Logic's own label and value, in Logic's language.
        let label: String
        let value: String
    }

    var fileType: String?
    var bitDepth: String?
    var sampleRate: Int?
    /// The range as the window shows it: bar, beat, division, tick.
    var start: String?
    var end: String?
    /// Whether that range is the whole project: Start on its lowest and End on its highest value.
    var wholeProject: Bool?
    /// The playing time Logic names for that range, in whole seconds.
    var seconds: Int?
    /// Everything else in the window, among it format, dithering, mode, normalize and audio tail. A setting
    /// the caller did not name is left as Logic has it.
    var controls: [Control] = []

    enum CodingKeys: String, CodingKey {
        case fileType = "file_type", bitDepth = "bit_depth", sampleRate = "sample_rate"
        case start, end, wholeProject = "whole_project", seconds = "playing_time_seconds", controls
    }

    var json: [String: Any] {
        (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(self)) as? [String: Any]) ?? [:]
    }

    /// What in a finished file differs from these settings.
    func mismatch(_ header: PCMFileHeader) -> String? {
        if let fileType, header.fileType != fileType { return "file type \(header.fileType) instead of \(fileType)" }
        if let bitDepth, header.bitDepth != bitDepth { return "bit depth \(header.bitDepth) instead of \(bitDepth)" }
        if let sampleRate, header.sampleRate != Double(sampleRate) { return "sample rate \(header.sampleRate) instead of \(sampleRate)" }
        return nil
    }

    static func fileType(of item: String) -> String? {
        if AXLocalePolicy.bounceFileTypeWave.matches(item) { return "wav" }
        if AXLocalePolicy.bounceFileTypeAiff.matches(item) { return "aiff" }
        return AXLocalePolicy.bounceFileTypeCaf.matches(item) ? "caf" : nil
    }

    /// The number an item starts with, in any language; Logic offers 32 bit only as float.
    static func bitDepth(of item: String) -> String? {
        number(in: item).map { $0 == 32 ? "32f" : String(Int($0)) }
    }

    /// The item's number is in kHz, with either decimal mark.
    static func sampleRate(of item: String) -> Int? { number(in: item).map { Int(($0 * 1000).rounded()) } }

    static func number(in item: String) -> Double? {
        #if DEBUG
        LanguageTrace.parses("bounceNumber", item)
        #endif
        let digits = item.trimmingCharacters(in: .whitespaces).prefix { $0.isNumber || $0 == "." || $0 == "," }
        return Double(digits.replacingOccurrences(of: ",", with: "."))
    }

    /// The pop-ups and checkboxes among `elements`, as they stand.
    static func read(_ elements: [AXUIElement], panel: ExportPanel) -> BounceSettings {
        var settings = BounceSettings()
        for element in elements {
            switch panel.role(element) {
            case kAXPopUpButtonRole as String:
                let label = panel.label(of: element, among: elements), value = panel.text(element) ?? ""
                if AXLocalePolicy.bounceFileTypeLabel.matches(label) {
                    settings.fileType = fileType(of: value)
                } else if AXLocalePolicy.bounceBitDepthLabel.matches(label) {
                    settings.bitDepth = bitDepth(of: value)
                } else if AXLocalePolicy.bounceSampleRateLabel.matches(label) {
                    settings.sampleRate = sampleRate(of: value)
                } else {
                    settings.controls.append(.init(label: label, value: value))
                }
            case kAXCheckBoxRole as String:
                settings.controls.append(.init(label: panel.label(of: element, among: elements), value: panel.isOn(element).map { $0 ? "on" : "off" } ?? ""))
            default:
                continue
            }
        }
        return settings
    }

    /// `0:02` or `1:02:03` inside the window's sentence on disk space and playing time. The French
    /// sentence alone writes the same two numbers as `0 h 02` (Logic 13.0, "(durée %ld h %02ld)").
    static func seconds(in sentence: String) -> Int? {
        #if DEBUG
        LanguageTrace.parses("bounceSeconds", sentence)
        #endif
        guard let found = sentence.range(of: #"(\d+:)?\d+\s*[:h]\s*\d\d"#, options: .regularExpression) else { return nil }
        return sentence[found].split(whereSeparator: { !$0.isNumber }).reduce(0) { $0 * 60 + (Int($1) ?? 0) }
    }
}

struct BouncePanel {
    let panel: ExportPanel

    /// One bounce up to and including the press. `beforePress` gets the settings that were read.
    func bounce(
        _ request: ProjectBounce.Request, into file: String, marker: String,
        beforePress: (BounceSettings) throws -> Void
    ) throws {
        do {
            let window = try panel.open(
                [AXLocalePolicy.fileMenuBar, AXLocalePolicy.bounceMenuItem, AXLocalePolicy.projectOrSectionMenuItem],
                isWanted: { !destinations(in: $0).isEmpty }
            )
            try panel.requireAlone(window)
            guard panel.owns(request.projectPath, window) else {
                throw ExportPanel.Refusal(stage: "project_changed", hint: "Another project came to the front.")
            }
            try set(request, in: window)
            if request.range == .project { try spanProject(in: window) }
            let settings = read(window)
            guard request.range != .project || settings.wholeProject == true else { throw notProject(settings) }
            guard settings.seconds != nil else {
                throw ExportPanel.Refusal(stage: "range_unreadable", hint: "The Bounce window did not show the playing time of its range.")
            }
            guard let confirm = button(AXLocalePolicy.okButton, in: window) else {
                throw ExportPanel.Refusal(stage: "bounce_window_unreadable", hint: "The Bounce window's OK button was not found.")
            }
            try panel.requireAlone(window)
            // The panel for folder and name has the title of the Bounce window; the user's own Save panel has not.
            #if DEBUG
            LanguageTrace.compared("title of the Save panel with the Bounce window")
            #endif
            let title = panel.title(window)
            let save = try panel.press(
                confirm, opens: { panel.identifier($0) == "save-panel" && !title.isEmpty && panel.title($0) == title },
                stage: "save_panel_missing", hint: "Logic did not open the panel for folder and name."
            )
            let name = try panel.reserve(file)
            try panel.setName(name, in: save)
            try panel.press(save, project: request.projectPath, name: name) { try beforePress(settings) }
        } catch let refusal as ExportPanel.Refusal {
            throw panel.closing(refusal)
        } catch {
            throw panel.closing(.init(stage: "output_folder_not_writable", hint: error.localizedDescription))
        }
    }

    private var ax: AXHelpers.Runtime { panel.runtime.ax }

    // MARK: Settings

    /// The caller's file is the only result: Uncompressed on, every other destination and Add to Project off.
    private func set(_ request: ProjectBounce.Request, in window: AXUIElement) throws {
        func isPCM(_ box: AXUIElement) -> Bool {
            AXLocalePolicy.elementMatches(box, AXLocalePolicy.bounceUncompressedDestination, runtime: ax)
        }
        // A destination press can replace the checkbox rows. Renew the
        // complete set and read it back before accepting a single PCM output.
        let count = destinations(in: window).count
        func current() -> [(AXUIElement, Bool)]? {
            let rows = destinations(in: window)
            guard rows.count == count, rows.filter(isPCM).count == 1 else { return nil }
            var changes: [(AXUIElement, Bool)] = []
            for box in rows {
                guard let on = panel.isOn(box) else { return nil }
                let wanted = isPCM(box)
                if on != wanted { changes.append((box, wanted)) }
            }
            return changes.sorted { $0.1 && !$1.1 }
        }
        for _ in 0..<count {
            guard let changes = current() else { throw notTaken("destination") }
            guard let (box, _) = changes.first else { break }
            guard !AXHelpers.controlLookupStopped, AXHelpers.performAction(box, kAXPressAction as String, runtime: ax),
                  panel.wait(2, { current().map { $0.count < changes.count } == true }) else { throw notTaken("destination") }
        }
        guard current()?.isEmpty == true else { throw notTaken("destination") }
        let add = controls(kAXCheckBoxRole as String, in: window).filter {
            AXLocalePolicy.elementMatches($0, AXLocalePolicy.bounceAddToProjectSetting, runtime: ax)
        }
        guard add.count == 1, set(add[0], to: false) else { throw notTaken("add_to_project") }

        try choose("file_type", AXLocalePolicy.bounceFileTypeLabel, in: window) { BounceSettings.fileType(of: $0) == request.fileType.rawValue }
        if let depth = request.bitDepth {
            try choose("bit_depth", AXLocalePolicy.bounceBitDepthLabel, in: window) { BounceSettings.bitDepth(of: $0) == depth.rawValue }
        }
        if let rate = request.sampleRate {
            try choose("sample_rate", AXLocalePolicy.bounceSampleRateLabel, in: window) { BounceSettings.sampleRate(of: $0) == rate }
        }
    }

    func read(_ window: AXUIElement) -> BounceSettings {
        var settings = BounceSettings.read(panel.children(window).flatMap { [$0] + panel.children($0) }, panel: panel)
        let fields = positions(in: window)
        if fields.count == 2 {
            let shown = fields.map { (AXHelpers.getDescription($0.field, runtime: ax) ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            (settings.start, settings.end) = (shown[0], shown[1])
            let atLimit = fields.compactMap { isAtLimit($0.segments[0], $0.limit) }
            settings.wholeProject = atLimit.count == 2 ? atLimit == [true, true] : nil
        }
        settings.seconds = panel.children(window).filter { panel.role($0) == kAXStaticTextRole as String }
            .compactMap(panel.text).compactMap(BounceSettings.seconds(in:)).first
        return settings
    }

    // MARK: Range

    private struct Position {
        let field: AXUIElement
        /// One slider each for bar, beat, division and tick.
        let segments: [AXUIElement]
        /// The slider's attribute that holds the project's own start or end.
        let limit: String
    }

    /// Start and End, in this order: the only groups that hold sliders. Their limits are the project's,
    /// whatever range the window shows.
    private func positions(in window: AXUIElement) -> [Position] {
        let fields = panel.children(window).filter { panel.role($0) == kAXGroupRole as String }
            .map { ($0, panel.children($0).filter { panel.role($0) == kAXSliderRole as String }) }.filter { !$0.1.isEmpty }
        return zip(fields, [kAXMinValueAttribute as String, kAXMaxValueAttribute as String]).map { .init(field: $0.0, segments: $0.1, limit: $1) }
    }

    private func number(_ element: AXUIElement, _ attribute: String) -> Double? {
        (AXHelpers.getAttribute(element, attribute, runtime: ax) as NSNumber?)?.doubleValue
    }

    private func isAtLimit(_ segment: AXUIElement, _ limit: String) -> Bool? {
        guard let value = number(segment, kAXValueAttribute as String), let end = number(segment, limit) else { return nil }
        return value == end
    }

    /// With Cycle off the window opens on the selected regions or the selected Flex note, and only without a
    /// selection on the project (13.0.1). The selection stays as it is: Start and End are stepped to their limits.
    /// Increment and Decrement on the bar go ten bars, a written value goes one unit of its segment towards it.
    private func spanProject(in window: AXUIElement) throws {
        let fields = positions(in: window), end = panel.now() + 45
        guard fields.count == 2 else { throw notProject(read(window)) }
        for (position, tens) in zip(fields, [kAXDecrementAction as String, kAXIncrementAction as String]) {
            let bar = position.segments[0]
            guard let limit = number(bar, position.limit) else { throw notProject(read(window)) }
            let written = position.segments.map { segment in
                { _ = AXHelpers.setAttribute(segment, kAXValueAttribute as String, NSNumber(value: limit), runtime: ax) }
            }
            for step in [{ _ = AXHelpers.performAction(bar, tens, runtime: ax) }] + written {
                while isAtLimit(bar, position.limit) == false {
                    guard !AXHelpers.controlLookupStopped, panel.now() < end else { throw notProject(read(window)) }
                    let before = number(bar, kAXValueAttribute as String)
                    step()
                    guard panel.wait(0.5, { number(bar, kAXValueAttribute as String) != before }) else { break }
                }
            }
        }
    }

    private func notProject(_ settings: BounceSettings) -> ExportPanel.Refusal {
        // A cancelled call writes nothing more, so the fields stay where they are.
        if AXHelpers.controlLookupStopped { return .init(stage: "cancelled", hint: "Cancelled while the range was set.") }
        return .init(stage: "range_not_project", hint: "The Bounce window shows \(settings.start ?? "an unread start") to \(settings.end ?? "an unread end") "
            + "and could not be set to the whole project. Choose Edit > Select > Deselect All and call again.")
    }

    private func notTaken(_ setting: String, _ why: String = "did not take or show the wanted value") -> ExportPanel.Refusal {
        .init(stage: "setting_not_taken", hint: "\(setting) in the Bounce window: \(why).")
    }

    private func choose(
        _ name: String, _ labels: AXLocalePolicy.LabelSet, in window: AXUIElement, isWanted: (String) -> Bool
    ) throws {
        let popups = controls(kAXPopUpButtonRole as String, in: window).filter { labels.matches(panel.label(of: $0, among: [])) }
        guard popups.count == 1, let popup = popups.first else { throw notTaken(name, "the pop-up was not found") }
        if panel.text(popup).map(isWanted) == true { return }
        let watch = AccessibilityChannel.PopupWatch(panel.runtime)
        defer { _ = watch?.finishing(.success("{}"), runtime: panel.runtime) }
        AXHelpers.performAction(popup, kAXPressAction as String, runtime: ax)
        guard panel.wait(2, { menu(of: popup) != nil }), let menu = self.menu(of: popup) else {
            throw closingMenu(of: popup, lateBy: 3, notTaken(name, "the pop-up did not open"))
        }
        let items = panel.children(menu).filter { AXHelpers.getTitle($0, runtime: ax).map(isWanted) == true }
        guard items.count == 1 else { throw closingMenu(of: popup, notTaken(name, "Logic does not offer the wanted value")) }
        AXHelpers.performAction(items[0], kAXPressAction as String, runtime: ax)
        guard panel.wait(2, { panel.text(popup).map(isWanted) == true }) else { throw closingMenu(of: popup, notTaken(name)) }
        // The value is there before the menu is gone, and until then the next pop-up does not open.
        guard panel.wait(2, { self.menu(of: popup) == nil }) else {
            throw closingMenu(of: popup, notTaken(name, "the pop-up did not close"))
        }
        panel.pause(0.3)
    }

    private func menu(of popup: AXUIElement) -> AXUIElement? {
        panel.children(popup).first { panel.role($0) == kAXMenuRole as String }
    }

    /// While a pop-up's menu is open Logic answers nobody else, and only Cancel on the menu itself ends it
    /// (LB-155). A menu that has not opened yet is waited for.
    private func closingMenu(of popup: AXUIElement, lateBy: TimeInterval = 0, _ refusal: ExportPanel.Refusal) -> ExportPanel.Refusal {
        guard panel.wait(lateBy, { menu(of: popup) != nil }), let menu = self.menu(of: popup) else { return refusal }
        AXHelpers.performAction(menu, kAXCancelAction as String, runtime: ax)
        if panel.wait(2, { self.menu(of: popup) == nil }) { return refusal }
        return .init(stage: refusal.stage, hint: refusal.hint + " Its menu may still be open.")
    }

    private func set(_ box: AXUIElement, to wanted: Bool) -> Bool {
        guard let now = panel.isOn(box) else { return false }
        if now == wanted { return true }
        AXHelpers.performAction(box, kAXPressAction as String, runtime: ax)
        return panel.wait(2) { panel.isOn(box) == wanted }
    }

    private func destinations(in window: AXUIElement) -> [AXUIElement] {
        panel.children(window).filter { panel.role($0) == kAXScrollAreaRole as String }
            .flatMap { panel.descendants(of: $0, depth: 4) }.filter { panel.role($0) == kAXCheckBoxRole as String }
    }

    private func controls(_ role: String, in window: AXUIElement) -> [AXUIElement] {
        panel.children(window).flatMap { panel.role($0) == kAXGroupRole as String ? panel.children($0) : [$0] }
            .filter { panel.role($0) == role }
    }

    private func button(_ labels: AXLocalePolicy.LabelSet, in window: AXUIElement) -> AXUIElement? {
        controls(kAXButtonRole as String, in: window).first { AXLocalePolicy.elementMatches($0, labels, runtime: ax) }
    }

    // MARK: Cycle

    /// The Bounce window takes the cycle range while Cycle is on, whatever is selected. Returns the state before.
    func setCycle(_ wanted: Bool) throws -> Bool {
        guard let box = cycleButton(), let before = panel.isOn(box) else {
            throw ExportPanel.Refusal(stage: "cycle_unreadable", hint: "Logic's Cycle button could not be read.")
        }
        guard set(box, to: wanted) else {
            throw ExportPanel.Refusal(stage: "cycle_not_set", hint: "Logic's Cycle button did not take the wanted state.")
        }
        return before
    }

    /// Only in the project it was changed in; false when Cycle was left as it is.
    func restoreCycle(to before: Bool, of project: String) -> Bool {
        guard panel.wait(3, { panel.isInFront(project) && panel.isExporting() == false }), let box = cycleButton() else { return false }
        return set(box, to: before)
    }

    private func cycleButton() -> AXUIElement? {
        AXLogicProElements.findControlBarCheckbox(named: AXLocalePolicy.transportCycleControl, runtime: panel.runtime)
    }
}
