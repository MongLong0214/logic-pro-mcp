@preconcurrency import ApplicationServices
import Foundation

/// `chord.write` and `chord.read` (#1588): one chord on Logic's global Chord Track.
///
/// Measured on Logic 13.0 (7801), ko, 2026-12-15, disposable copies of the qualification fixture
/// (probes under bugs/1588d, p10-p13):
/// - Track > Global Tracks > Chord Track toggles the lane; `AXMenuItemMarkChar` says whether it is shown.
/// - The lane is an `AXLayoutArea` ("Chord Track"). Each chord group is an `AXLayoutItem` child whose
///   `AXDescription` is `chord group %@` with the chord name and whose `AXHelp` starts with the group's
///   start position, e.g. `코드 그룹은 5 마디 에서 시작하여 …`. The first integer of that help is the bar.
/// - The chord name Logic reads back is not localized: `c major`, `d major/f sharp`,
///   `b flat major major 7/f sharp`, `c sharp minor 7 9 11 13`, `b flat sus4`, `b flat 5`.
/// - The header's "Create Chord" button answers AXPress with success and does nothing; a real mouse
///   click on it inserts a chord group at the playhead and opens the chord editor popover.
/// - In the popover the root and bass buttons (`<label>, <note>`) open a native AXMenu on AXPress, and
///   AXPress on a menu item picks it. The root menu is C, C♯, D♭, D, D♯, E♭, E, F, F♯, G♭, G, G♯, A♭, A,
///   A♯, B♭, B, No Chord; the bass menu is None followed by the same 17 notes. French and other locales
///   spell notes differently (Apple's ChordsKit rows), so items are chosen by that measured position and
///   the menu is recognised by its No Chord / None item.
/// - The chord-type and extension toggles answer AXPress with success and do nothing; a mouse click at
///   the toggle's centre works. Their descriptions carry a trailing space. Escape closes the popover and
///   the edit persists.
extension AccessibilityChannel {
    /// Note spellings in the order Logic's root menu lists them (bass menu: the same after None).
    static let chordNoteSpellings = ["C", "C♯", "D♭", "D", "D♯", "E♭", "E", "F", "F♯", "G♭", "G", "G♯", "A♭", "A", "A♯", "B♭", "B"]

    enum ChordQuality: String, CaseIterable {
        case major, minor, sus2, sus4, five = "5", augmented, diminished

        /// The word Logic's chord name uses (measured).
        var readbackWord: String { rawValue }

        var label: AXLocalePolicy.LabelSet? {
            switch self {
            case .major: AXLocalePolicy.chordQualityMajor
            case .minor: AXLocalePolicy.chordQualityMinor
            case .sus2: AXLocalePolicy.chordQualitySus2
            case .sus4: AXLocalePolicy.chordQualitySus4
            case .augmented: AXLocalePolicy.chordQualityAugmented
            case .diminished: AXLocalePolicy.chordQualityDiminished
            case .five: nil // "5" in every locale (MAApplication `5` row); matched as a symbol below.
            }
        }
    }

    /// Extension toggles. All but `major 7` are the same symbol in every locale (MAApplication rows
    /// `♭5`, `♯5`, `6`, `7`, `♭9`, `9`, `♯9`, `11`, `♯11`, `♭13`, `13`).
    static let chordExtensionSymbols: [String: (toggle: String?, readback: String)] = [
        "b5": ("♭5", "flat 5"), "#5": ("♯5", "sharp 5"), "6": ("6", "6"), "7": ("7", "7"),
        "maj7": (nil, "major 7"), "b9": ("♭9", "flat 9"), "9": ("9", "9"), "#9": ("♯9", "sharp 9"),
        "11": ("11", "11"), "#11": ("♯11", "sharp 11"), "b13": ("♭13", "flat 13"), "13": ("13", "13"),
    ]

    /// Index into `chordNoteSpellings` for "C", "c#", "C♯", "Db", "D♭" …; nil when not a note.
    static func chordNoteIndex(_ text: String) -> Int? {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard let first = t.first else { return nil }
        let accidental = t.dropFirst().replacingOccurrences(of: "#", with: "♯").replacingOccurrences(of: "b", with: "♭")
        return chordNoteSpellings.firstIndex(of: String(first).uppercased() + accidental)
    }

    /// The note as Logic's chord name spells it: `f sharp`, `b flat`, `c`.
    static func chordReadbackNote(_ index: Int) -> String {
        let s = chordNoteSpellings[index]
        let letter = String(s.prefix(1)).lowercased()
        if s.hasSuffix("♯") { return letter + " sharp" }
        if s.hasSuffix("♭") { return letter + " flat" }
        return letter
    }

    struct ChordRequest: Equatable {
        let bar: Int
        let root: Int
        let quality: ChordQuality
        let extensions: [String]
        let bass: Int?

        /// Logic's name for this chord, extensions in the order Logic measured them.
        var expectedName: String {
            var name = AccessibilityChannel.chordReadbackNote(root) + " " + quality.readbackWord
            for ext in extensions.sorted(by: Self.extensionOrder) {
                name += " " + (AccessibilityChannel.chordExtensionSymbols[ext]?.readback ?? ext)
            }
            if let bass { name += "/" + AccessibilityChannel.chordReadbackNote(bass) }
            return name
        }

        /// Measured: plain degrees ascending (`7 9 11 13`), `major 7` after the quality, altered
        /// degrees after the plain ones (`7 9 flat 5`).
        static func extensionOrder(_ a: String, _ b: String) -> Bool {
            let order = ["6", "7", "maj7", "9", "11", "13", "b5", "#5", "b9", "#9", "#11", "b13"]
            return (order.firstIndex(of: a) ?? 99) < (order.firstIndex(of: b) ?? 99)
        }
    }

    static func parseChordRequest(_ params: [String: String]) -> ChordRequest? {
        guard let bar = params["bar"].flatMap(Int.init), bar >= 1,
              let root = params["root"].flatMap(chordNoteIndex),
              let quality = params["quality"].flatMap({ ChordQuality(rawValue: $0.lowercased()) }) else { return nil }
        let exts = (params["extensions"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard exts.allSatisfy({ chordExtensionSymbols[$0] != nil }), Set(exts).count == exts.count else { return nil }
        var bass: Int?
        if let b = params["bass"], !b.isEmpty {
            guard let idx = chordNoteIndex(b) else { return nil }
            bass = idx
        }
        return ChordRequest(bar: bar, root: root, quality: quality, extensions: exts, bass: bass)
    }

    struct ChordGroupReading {
        let element: AXUIElement
        let name: String?
        let startBar: Int?
        let description: String
    }

    /// The chord name inside a group description, through the localized `chord group %@` template.
    static func chordName(fromGroupDescription text: String) -> String? {
        for format in AXLocalePolicy.chordTrackChordGroupFormat.labels {
            let parts = format.components(separatedBy: "%@")
            guard parts.count == 2 else { continue }
            if text.hasPrefix(parts[0]), text.hasSuffix(parts[1]), text.count >= parts[0].count + parts[1].count {
                let name = String(text.dropFirst(parts[0].count).dropLast(parts[1].count))
                    .trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { return name }
            }
        }
        return nil
    }

    /// The group's start bar: the first integer of its AXHelp (`코드 그룹은 5 마디 에서 시작하여 …`).
    static func chordStartBar(fromHelp help: String?) -> Int? {
        guard let help, let range = help.range(of: "[0-9]+", options: .regularExpression) else { return nil }
        return Int(help[range])
    }

    static func chordTrackLane(runtime: AXLogicProElements.Runtime) -> AXUIElement? {
        guard let window = AXLogicProElements.mainWindow(runtime: runtime) else { return nil }
        let lanes = AXHelpers.findAllDescendants(of: window, role: kAXLayoutAreaRole as String, maxDepth: 12, runtime: runtime.ax)
            .filter { AXLocalePolicy.chordTrackLane.matches(AXHelpers.getDescription($0, runtime: runtime.ax)) }
        return lanes.count == 1 ? lanes[0] : nil
    }

    static func chordGroups(in lane: AXUIElement, runtime: AXLogicProElements.Runtime) -> [ChordGroupReading] {
        AXHelpers.getChildren(lane, runtime: runtime.ax)
            .filter { AXHelpers.getRole($0, runtime: runtime.ax) == kAXLayoutItemRole as String }
            .map { group in
                let desc = AXHelpers.getDescription(group, runtime: runtime.ax) ?? ""
                return ChordGroupReading(element: group, name: chordName(fromGroupDescription: desc),
                                         startBar: chordStartBar(fromHelp: AXHelpers.getHelp(group, runtime: runtime.ax)),
                                         description: desc)
            }
    }

    static func chordTrackMenuItem(runtime: AXLogicProElements.Runtime) -> AXUIElement? {
        AXLogicProElements.menuItem(labelPath: [AXLocalePolicy.trackMenuBar, AXLocalePolicy.chordTrackGlobalTracksMenuItem,
                                                AXLocalePolicy.chordTrackMenuItem], runtime: runtime)
    }

    /// Show the Chord Track if hidden. Returns (wasShown, lane) or nil when it could not be shown.
    ///
    /// The menu item's `AXMenuItemMarkChar` reads nil while the menu is closed whether or not the
    /// track is shown (measured), so the lane's presence is the visibility witness.
    private static func revealChordTrack(runtime: AXLogicProElements.Runtime,
                                         sleep: @Sendable (UInt64) async -> Void) async -> (wasShown: Bool, lane: AXUIElement)? {
        if let lane = chordTrackLane(runtime: runtime) { return (true, lane) }
        guard let item = chordTrackMenuItem(runtime: runtime),
              AXHelpers.performAction(item, kAXPressAction, runtime: runtime.ax) else { return nil }
        for _ in 0..<24 {
            await sleep(250_000_000)
            if let lane = chordTrackLane(runtime: runtime) { return (false, lane) }
        }
        return nil
    }

    /// Hide the Chord Track again when this request showed it. True when the lane is gone.
    private static func restoreChordTrack(wasShown: Bool, runtime: AXLogicProElements.Runtime,
                                          sleep: @Sendable (UInt64) async -> Void) async -> Bool {
        guard !wasShown else { return true }
        guard chordTrackLane(runtime: runtime) != nil else { return true }
        guard let item = chordTrackMenuItem(runtime: runtime),
              AXHelpers.performAction(item, kAXPressAction, runtime: runtime.ax) else { return false }
        for _ in 0..<12 {
            await sleep(250_000_000)
            if chordTrackLane(runtime: runtime) == nil { return true }
        }
        return false
    }

    static func chordPopover(runtime: AXLogicProElements.Runtime) -> AXUIElement? {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else { return nil }
        let windows: [AXUIElement] = AXHelpers.getAttribute(app, kAXWindowsAttribute, runtime: runtime.ax) ?? []
        for window in windows {
            if let pop = AXHelpers.findAllDescendants(of: window, role: "AXPopover", maxDepth: 12, runtime: runtime.ax).first {
                return pop
            }
        }
        return nil
    }

    private static func frame(_ el: AXUIElement, runtime: AXLogicProElements.Runtime) -> CGRect? {
        guard let p = AXHelpers.getPosition(el, runtime: runtime.ax), let s = AXHelpers.getSize(el, runtime: runtime.ax),
              s.width > 0, s.height > 0, s.width < 10_000, s.height < 10_000 else { return nil }
        return CGRect(origin: p, size: s)
    }

    // MARK: read

    static func defaultReadChords(runtime: AXLogicProElements.Runtime = .production,
                                  sleep: @escaping @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }) async -> ChannelResult {
        let base: [String: Any] = ["operation": "chord.read"]
        guard let shown = await revealChordTrack(runtime: runtime, sleep: sleep) else {
            return .error(HonestContract.encodeStateC(error: .elementNotFound,
                hint: "The Chord Track could not be shown through Track > Global Tracks > Chord Track.", extras: base))
        }
        let groups = chordGroups(in: shown.lane, runtime: runtime)
        let restored = await restoreChordTrack(wasShown: shown.wasShown, runtime: runtime, sleep: sleep)
        let chords: [[String: Any]] = groups.map {
            ["start_bar": $0.startBar as Any? ?? NSNull(), "name": $0.name as Any? ?? NSNull(), "description": $0.description]
        }
        let extras = base.merging([
            "chords": chords, "count": chords.count, "visible_only": true,
            "chord_track_was_shown": shown.wasShown, "chord_track_restored": restored,
        ]) { _, new in new }
        if groups.contains(where: { $0.name == nil || $0.startBar == nil }) {
            return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras))
        }
        return .success(HonestContract.encodeStateA(extras: extras))
    }

    // MARK: write

    static func defaultWriteChord(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production,
        mouse: AXMouseHelper.Runtime?,
        canPostEvents: @escaping @Sendable () -> Bool,
        sleep: @escaping @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    ) async -> ChannelResult {
        guard let request = parseChordRequest(params) else {
            return .error(HonestContract.encodeStateC(error: .invalidParams,
                hint: "chord.write requires bar (Int ≥ 1), root (C, C#, Db … B), quality "
                    + "(\(ChordQuality.allCases.map(\.rawValue).joined(separator: "|"))), optional extensions "
                    + "(comma list of \(chordExtensionSymbols.keys.sorted().joined(separator: ", "))) and optional bass",
                extras: ["operation": "chord.write", "write_attempted": false]))
        }
        let replace = params["replace_existing"] == "true"
        var extras: [String: Any] = ["operation": "chord.write", "bar": request.bar, "requested": request.expectedName,
                                     "write_attempted": false]
        var wasShown = true
        func finish(_ result: (inout [String: Any]) -> ChannelResult) async -> ChannelResult {
            extras["chord_track_restored"] = await restoreChordTrack(wasShown: wasShown, runtime: runtime, sleep: sleep)
            return result(&extras)
        }
        func refuse(_ error: HonestContract.FailureError, _ hint: String) async -> ChannelResult {
            await finish { extras in
                if extras["write_attempted"] as? Bool == true {
                    extras["hint"] = hint
                    return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras))
                }
                return .error(HonestContract.encodeStateC(error: error, hint: hint, extras: extras))
            }
        }
        guard let mouse, canPostEvents() else {
            return .error(HonestContract.encodeStateC(error: .permissionDenied,
                hint: "Posting mouse events is not permitted; the chord editor's controls only answer real clicks.",
                extras: extras))
        }
        if chordPopover(runtime: runtime) != nil {
            return .error(HonestContract.encodeStateC(error: .unsupportedState,
                hint: "A popover is already open in Logic; nothing was written.", extras: extras))
        }
        guard let shown = await revealChordTrack(runtime: runtime, sleep: sleep) else {
            return .error(HonestContract.encodeStateC(error: .elementNotFound,
                hint: "The Chord Track could not be shown through Track > Global Tracks > Chord Track; nothing was written.",
                extras: extras))
        }
        wasShown = shown.wasShown
        extras["chord_track_was_shown"] = wasShown
        let before = chordGroups(in: shown.lane, runtime: runtime)
        guard !before.contains(where: { $0.startBar == nil }) else {
            return await refuse(.readbackUnavailable, "A chord group's start position could not be read; nothing was written.")
        }
        let occupants = before.filter { $0.startBar == request.bar }
        extras["existing"] = occupants.map { $0.name ?? $0.description }
        if !occupants.isEmpty && !replace {
            return await refuse(.slotOccupied,
                "A chord already starts at bar \(request.bar); pass replace_existing:true to change it. Nothing was written.")
        }
        guard occupants.count <= 1 else {
            return await refuse(.ambiguousTargetName, "\(occupants.count) chord groups start at bar \(request.bar); nothing was written.")
        }

        /// Move to the element's centre, then click (measured: the editor's toggles ignore a click
        /// that is not preceded by a move; a double-click on a chord group opens its editor).
        func clickCentre(_ el: AXUIElement, count: Int = 1) -> Bool {
            guard canPostEvents(), let f = frame(el, runtime: runtime) else { return false }
            let point = CGPoint(x: f.midX, y: f.midY)
            _ = mouse.postMouseEvent(.mouseMoved, point, 0)
            mouse.sleepMicros(80_000)
            return count == 2 ? AXMouseHelper.doubleClick(at: point, runtime: mouse)
                : AXMouseHelper.click(at: point, runtime: mouse)
        }

        var target: AXUIElement
        if let existing = occupants.first {
            target = existing.element
            // An existing chord group's editor opens on a double-click (measured p14; AXPress on the
            // group or its chord item does not open it).
            if Task.isCancelled { return await refuse(.cancelled, "Cancelled before the chord editor was opened; nothing was written.") }
            guard clickCentre(existing.element, count: 2) else {
                return await refuse(.axWriteFailed, "The double-click on the existing chord could not be posted; nothing was written.")
            }
        } else {
            guard let window = AXLogicProElements.mainWindow(runtime: runtime),
                  let create = AXHelpers.findAllDescendants(of: window, role: kAXButtonRole as String, maxDepth: 12, runtime: runtime.ax)
                    .first(where: { AXLocalePolicy.chordTrackCreateChordButton.matches(AXHelpers.getDescription($0, runtime: runtime.ax)) }) else {
                return await refuse(.elementNotFound, "The Chord Track's Create Chord button was not found; nothing was written.")
            }
            if Task.isCancelled { return await refuse(.cancelled, "Cancelled before the chord was created; nothing was written.") }
            extras["write_attempted"] = true
            guard clickCentre(create) else {
                return await refuse(.axWriteFailed, "The click on Create Chord could not be posted.")
            }
            var created: ChordGroupReading?
            for _ in 0..<16 {
                await sleep(250_000_000)
                let now = chordTrackLane(runtime: runtime).map { chordGroups(in: $0, runtime: runtime) } ?? []
                created = now.first { g in !before.contains { CFEqual($0.element, g.element) } }
                if created != nil { break }
            }
            guard let created else {
                extras["write_attempted"] = false
                return await refuse(.axWriteFailed, "Create Chord did not add a chord group; nothing was written.")
            }
            extras["created_at_bar"] = created.startBar as Any? ?? NSNull()
            guard created.startBar == request.bar else {
                return await finish { extras in
                    extras["observed"] = created.name as Any? ?? NSNull()
                    extras["hint"] = "Logic created the chord at bar \(created.startBar.map(String.init) ?? "?"), not \(request.bar); "
                        + "the playhead was not where the request needs it. The new chord was left in place."
                    return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
                }
            }
            target = created.element
        }
        var popover: AXUIElement?
        for _ in 0..<12 {
            await sleep(250_000_000)
            popover = chordPopover(runtime: runtime)
            if popover != nil { break }
        }
        guard popover != nil else {
            return await refuse(.elementNotFound, "Logic did not open the chord editor.")
        }
        extras["write_attempted"] = true

        func controls(role: String) -> [AXUIElement] {
            guard let pop = chordPopover(runtime: runtime) else { return [] }
            return AXHelpers.findAllDescendants(of: pop, role: role, maxDepth: 10, runtime: runtime.ax)
        }
        func menuButton(_ label: AXLocalePolicy.LabelSet) -> AXUIElement? {
            let matches = controls(role: kAXButtonRole as String).filter { button in
                guard let d = AXHelpers.getDescription(button, runtime: runtime.ax),
                      let head = d.components(separatedBy: ", ").first else { return false }
                return label.matches(head)
            }
            return matches.count == 1 ? matches[0] : nil
        }
        /// Open one note menu and press its item at `index`; the menu is recognised by `witness` at `witnessIndex`.
        func pickNote(_ label: AXLocalePolicy.LabelSet, witness: AXLocalePolicy.LabelSet, witnessIndex: Int, index: Int) async -> Bool {
            guard let button = menuButton(label), AXHelpers.performAction(button, kAXPressAction, runtime: runtime.ax),
                  let window = AXLogicProElements.mainWindow(runtime: runtime) else { return false }
            await sleep(500_000_000)
            let menus = AXHelpers.findAllDescendants(of: window, role: kAXMenuRole as String, maxDepth: 14, runtime: runtime.ax)
                .filter { menu in
                    let items = AXHelpers.getChildren(menu, runtime: runtime.ax)
                    return items.count == 18 && witness.matches(AXHelpers.getTitle(items[witnessIndex], runtime: runtime.ax))
                }
            guard menus.count == 1 else {
                _ = mouse.postKeyEvent(53)
                return false
            }
            let item = AXHelpers.getChildren(menus[0], runtime: runtime.ax)[index]
            let ok = AXHelpers.performAction(item, kAXPressAction, runtime: runtime.ax)
            await sleep(500_000_000)
            return ok
        }
        func toggle(in group: AXLocalePolicy.LabelSet, matching: (String) -> Bool) -> AXUIElement? {
            guard let pop = chordPopover(runtime: runtime) else { return nil }
            let grids = AXHelpers.findAllDescendants(of: pop, maxDepth: 10, runtime: runtime.ax)
                .filter { group.matches(AXHelpers.getDescription($0, runtime: runtime.ax)) }
            guard grids.count == 1 else { return nil }
            let hits = AXHelpers.getChildren(grids[0], runtime: runtime.ax).filter {
                AXHelpers.getRole($0, runtime: runtime.ax) == kAXCheckBoxRole as String
                    && matching((AXHelpers.getDescription($0, runtime: runtime.ax) ?? "").trimmingCharacters(in: .whitespaces))
            }
            return hits.count == 1 ? hits[0] : nil
        }
        func isOn(_ el: AXUIElement) -> Bool {
            (AXHelpers.getValue(el, runtime: runtime.ax) as? NSNumber)?.intValue == 1
        }
        /// Click a toggle until it reads `on`, re-finding it before the click.
        func setToggle(_ find: () -> AXUIElement?, on: Bool) async -> Bool {
            guard let el = find() else { return false }
            if isOn(el) == on { return true }
            if Task.isCancelled { return false }
            guard clickCentre(el) else { return false }
            await sleep(400_000_000)
            return find().map { isOn($0) == on } ?? false
        }
        func qualityToggle(_ q: ChordQuality) -> AXUIElement? {
            toggle(in: AXLocalePolicy.chordEditorChordTypes) { text in
                if let label = q.label { return label.matches(text) }
                return text == q.rawValue
            }
        }
        func extensionToggle(_ ext: String) -> AXUIElement? {
            toggle(in: AXLocalePolicy.chordEditorExtensions) { text in
                if ext == "maj7" { return AXLocalePolicy.chordExtensionMajor7.matches(text) }
                return text == chordExtensionSymbols[ext]?.toggle
            }
        }

        var steps: [String] = []
        if await pickNote(AXLocalePolicy.chordEditorRootNote, witness: AXLocalePolicy.chordTrackNoChordMenuItem,
                          witnessIndex: 17, index: request.root) { steps.append("root") }
        if await setToggle({ qualityToggle(request.quality) }, on: true) { steps.append("quality") }
        for ext in request.extensions {
            if await setToggle({ extensionToggle(ext) }, on: true) { steps.append(ext) }
        }
        for ext in chordExtensionSymbols.keys.sorted() where !request.extensions.contains(ext) {
            // Diminished and augmented imply ♭5 / ♯5 (measured); leave the implied toggle alone.
            if (request.quality == .diminished && ext == "b5") || (request.quality == .augmented && ext == "#5") { continue }
            if let el = extensionToggle(ext), isOn(el) { _ = await setToggle({ extensionToggle(ext) }, on: false) }
        }
        if await pickNote(AXLocalePolicy.chordEditorBassNote, witness: AXLocalePolicy.chordEditorBassNone,
                          witnessIndex: 0, index: request.bass.map { $0 + 1 } ?? 0) { steps.append("bass") }
        extras["steps_confirmed"] = steps

        // Close the editor with Escape (measured: the edit persists) and confirm it closed.
        _ = mouse.postKeyEvent(53)
        await sleep(500_000_000)
        extras["editor_closed"] = chordPopover(runtime: runtime) == nil

        // Independent readback: a fresh read of the lane, the group that starts at the bar.
        // The lane and group elements can be re-created by the edit, so both are found again.
        let after = chordTrackLane(runtime: runtime).map { chordGroups(in: $0, runtime: runtime) } ?? []
        let landed = after.filter { $0.startBar == request.bar }
        // Before the write no other group started at this bar (or exactly the one being replaced),
        // so the single group there now is the one this request wrote.
        let observed = landed.count == 1 ? landed[0].name : nil
        extras["same_element"] = landed.count == 1 && CFEqual(landed[0].element, target)
        return await finish { extras in
            extras["observed"] = observed as Any? ?? NSNull()
            extras["observed_at_bar"] = landed.map { $0.name ?? $0.description }
            if let observed, observed == request.expectedName {
                return .success(HonestContract.encodeStateA(extras: extras))
            }
            return .success(HonestContract.encodeStateB(reason: observed == nil ? .readbackUnavailable : .readbackMismatch,
                                                        extras: extras))
        }
    }
}
