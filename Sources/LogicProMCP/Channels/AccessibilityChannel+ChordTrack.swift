@preconcurrency import ApplicationServices
import Foundation

/// `chord.write` and `chord.read` (#1588): one chord on Logic's global Chord Track.
///
/// Measured on Logic, ko, 2026-12-15, disposable copies of the qualification fixture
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
///   spell notes differently (Apple's ChordsKit rows). Check the localized note at the measured
///   position as well as the menu's No Chord / None item.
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
        "maj7": (nil, AXLocalePolicy.chordExtensionMajor7.canonical), "b9": ("♭9", "flat 9"), "9": ("9", "9"), "#9": ("♯9", "sharp 9"),
        "11": ("11", "11"), "#11": ("♯11", "sharp 11"), "b13": ("♭13", "flat 13"), "13": ("13", "13"),
    ]

    /// The parts of a list as Logic writes one (its row `%@, %@`): `, `, Japanese `、`, Chinese `，`.
    /// With the first alone, the editor's `根音符，C` button was not found and no root could be set.
    static func chordListParts(_ text: String) -> [String] {
        text.replacingOccurrences(of: "、", with: ", ").replacingOccurrences(of: "，", with: ", ")
            .components(separatedBy: ", ").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Index into `chordNoteSpellings` for "C", "c#", "C♯", "Db", "D♭" …; nil when not a note.
    static func chordNoteIndex(_ text: String) -> Int? {
        #if DEBUG
        LanguageTrace.parses("chordNoteIndex", text)
        #endif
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
        let beat: Int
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
              let quality = params["quality"].flatMap({ ChordQuality(rawValue: $0.lowercased()) }),
              let beat = Int(params["beat"] ?? "1"), beat >= 1 else { return nil }
        let exts = (params["extensions"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard exts.allSatisfy({ chordExtensionSymbols[$0] != nil }), Set(exts).count == exts.count else { return nil }
        var bass: Int?
        if let b = params["bass"], !b.isEmpty {
            guard let idx = chordNoteIndex(b) else { return nil }
            bass = idx
        }
        return ChordRequest(bar: bar, beat: beat, root: root, quality: quality, extensions: exts, bass: bass)
    }

    /// One chord. `element` is its chord group, which can hold several.
    struct ChordGroupReading {
        let element: AXUIElement
        let name: String?
        let start: ChordStart?
        let description: String
        /// The chord's own part of its group, where it can be read.
        var place: CGRect?
        var sharesGroup = false
    }

    /// The chord name inside a group description, through the localized `chord group %@` template.
    static func chordName(fromGroupDescription text: String) -> String? {
        #if DEBUG
        LanguageTrace.parses("chordName", text)
        #endif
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

    /// Where a chord group starts. `remainder` is what lies beyond the beat, as Logic numbers it.
    struct ChordStart: Equatable {
        let bar: Int
        let beat: Int
        var remainder = ""

        func isAt(bar: Int, beat: Int) -> Bool { self.bar == bar && self.beat == beat && remainder.isEmpty }
    }

    /// The group's start from its AXHelp: `코드 그룹은 5 마디 에서 시작하여 …` starts on the first beat, and a
    /// later start names the beat after the bar. A number belongs to the start only while the word
    /// after it is one of Logic's own position words, so the end bar is never taken for a beat.
    static func chordStart(fromHelp help: String?) -> ChordStart? {
        guard let help else { return nil }
        let numbers = help.matches(of: /[0-9]+/)
        guard let first = numbers.first, let bar = Int(first.output) else { return nil }
        func hasUnit(_ unit: AXLocalePolicy.NumberedLabel, at index: Int) -> Bool {
            unit.matches(help, at: numbers[index].range.lowerBound)
        }
        // A number without its position unit cannot identify an occupied beat.
        guard hasUnit(AXLocalePolicy.chordBar, at: 0) else { return nil }
        if numbers.count == 1 || hasUnit(AXLocalePolicy.chordBar, at: 1) {
            return ChordStart(bar: bar, beat: 1)
        }
        guard hasUnit(AXLocalePolicy.chordBeat, at: 1), let beat = Int(numbers[1].output) else { return nil }
        var remainder: [String] = []
        for (index, unit) in [(2, AXLocalePolicy.chordDivision), (3, AXLocalePolicy.chordTick)] {
            guard index < numbers.count, !hasUnit(AXLocalePolicy.chordBar, at: index) else { break }
            guard hasUnit(unit, at: index) else { return nil }
            remainder.append(String(numbers[index].output))
        }
        return ChordStart(bar: bar, beat: beat, remainder: remainder.joined(separator: "."))
    }

    private static func chordLanes(runtime: AXLogicProElements.Runtime) -> [AXUIElement]? {
        // Visibility must remain observable when the lane's contents are unreadable.
        guard let window = AXLogicProElements.mainWindow(runtime: runtime) else { return nil }
        var pending = [(window, 0, false)]
        var lanes: [AXUIElement] = []
        var headers = 0
        var visited = 0
        while let (parent, depth, isScrollArea) = pending.popLast() {
            guard depth < 12 else { continue }
            switch AXHelpers.childrenResult(parent, runtime: runtime.ax) {
            case .failure(let error) where error.isDefinitiveAbsence: continue
            case .failure: return nil
            case .success(let children):
                visited += children.count
                guard visited <= 12000 else { return nil }
                for child in children {
                    guard let role = AXHelpers.getRole(child, runtime: runtime.ax) else { return nil }
                    if role == "AXPopover" || role == kAXMenuRole as String { continue }
                    // The global lane and its header are outside tables. Unrelated cells can fail AXChildren.
                    if role == kAXTableRole as String { continue }
                    if role == kAXLayoutAreaRole as String {
                        // Logic also exposes unrelated track areas with no readable description.
                        let label = AXHelpers.getDescription(child, runtime: runtime.ax)
                        if AXLocalePolicy.chordTrackLane.matches(label) {
                            lanes.append(child)
                        } else if isScrollArea {
                            // The global tracks share an outer layout area directly
                            // under the scroll area. Stop at the lane itself so a
                            // failed group read cannot prevent visibility cleanup.
                            pending.append((child, depth + 1, false))
                        }
                    } else {
                        if role == kAXButtonRole as String,
                           AXLocalePolicy.chordTrackCreateChordButton.matches(AXHelpers.getDescription(child, runtime: runtime.ax)) {
                            headers += 1
                        }
                        pending.append((child, depth + 1, role == kAXScrollAreaRole as String))
                    }
                }
            }
        }
        // A visible header without its matching lane is never evidence of a hidden track.
        return headers == lanes.count ? lanes : nil
    }

    static func chordTrackLane(runtime: AXLogicProElements.Runtime) -> AXUIElement? {
        guard let lanes = chordLanes(runtime: runtime), lanes.count == 1 else { return nil }
        return lanes.first
    }

    static func chordGroups(in lane: AXUIElement, runtime: AXLogicProElements.Runtime) -> [ChordGroupReading]? {
        let children: [AXUIElement]
        switch AXHelpers.childrenResult(lane, runtime: runtime.ax) {
        case .success(let elements):
            children = elements
        case .failure(let error) where error.raw == AXError.noValue.rawValue:
            // An empty lane can report no value for AXChildren. Require an
            // independent zero count and an explicit empty selection.
            guard AXHelpers.getChildCount(lane, runtime: runtime.ax) == 0,
                  let selected: [AXUIElement] = AXHelpers.getAttribute(
                    lane, kAXSelectedChildrenAttribute as String, runtime: runtime.ax),
                  selected.isEmpty, AXHelpers.getChildCount(lane, runtime: runtime.ax) == 0 else { return nil }
            return []
        case .failure:
            return nil
        }
        var groups: [ChordGroupReading] = []
        for group in children {
            let reading: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                group, kAXRoleAttribute as String, runtime: runtime.ax)
            guard case .success(let role?) = reading else { return nil }
            guard role == kAXLayoutItemRole as String else { continue }
            let desc = AXHelpers.getDescription(group, runtime: runtime.ax) ?? ""
            let place = frame(group, runtime: runtime)
            let help = AXHelpers.getHelp(group, runtime: runtime.ax)
            if let names = chordName(fromGroupDescription: desc).map(chordListParts), names.count > 1 {
                // A chord made within the length of another joins its group: `코드 그룹 d minor, c major` with the
                // help `… 6 마디 , d minor 5 마디 , c major 5 마디 3 비트 에서 …`. Only the first of them is an element
                // of its own, so of two chords the second fills the rest (LB-151).
                let starts = chordStarts(of: names, inHelp: help ?? "")
                // Only its width: after the view has scrolled Logic gives the group its new place and the chord
                // inside it still the old one (LB-161).
                let first = firstChordFrame(in: group, runtime: runtime)?.width
                for (index, name) in names.enumerated() {
                    var part: CGRect?
                    if let place, let first, first < place.width {
                        if index == 0 { part = CGRect(x: place.minX, y: place.minY, width: first, height: place.height) }
                        if index == 1, names.count == 2 {
                            part = CGRect(x: place.minX + first, y: place.minY, width: place.width - first, height: place.height)
                        }
                    }
                    groups.append(.init(element: group, name: name, start: starts[index], description: name,
                                        place: part, sharesGroup: true))
                }
                continue
            }
            groups.append(.init(element: group, name: chordName(fromGroupDescription: desc),
                start: chordStart(fromHelp: help), description: desc, place: place))
        }
        return groups
    }

    /// The place Logic's help gives each chord of a group, in the order of `names`; nil where it does not read.
    static func chordStarts(of names: [String], inHelp help: String) -> [ChordStart?] {
        var rest = help[...]
        var texts: [Substring?] = []
        for name in names {
            // Digits in a chord name (e.g. minor 7) are not positions.
            var search = rest
            var position: String.Index?
            while !name.isEmpty, let found = search.range(of: name) {
                search = search[found.upperBound...]
                guard search.first?.isWhitespace == true else { continue }
                let start = search.drop(while: \.isWhitespace).startIndex
                guard AXLocalePolicy.chordBar.matches(help, at: start) else { continue }
                if let before = texts.indices.last, let text = texts[before] {
                    texts[before] = text[..<found.lowerBound]
                }
                position = start
                break
            }
            guard let position else { texts.append(nil); continue }
            rest = help[position...]
            texts.append(rest)
        }
        return texts.map { $0.flatMap { chordStart(fromHelp: String($0)) } }
    }

    private static func firstChordFrame(in group: AXUIElement, runtime: AXLogicProElements.Runtime) -> CGRect? {
        AXHelpers.getChildren(group, runtime: runtime.ax)
            .first { AXHelpers.getRole($0, runtime: runtime.ax) == kAXLayoutAreaRole as String }
            .flatMap { AXHelpers.getChildren($0, runtime: runtime.ax).first }
            .flatMap { frame($0, runtime: runtime) }
    }

    /// The one item that shows and hides the track. Its title is `Chord Track` until Logic refreshes the menu
    /// and `Show Chord Track` or `Hide Chord Track` afterwards.
    static func chordTrackMenuItem(runtime: AXLogicProElements.Runtime) -> AXUIElement? {
        AXLogicProElements.menuItem(labelPath: [AXLocalePolicy.trackMenuBar, AXLocalePolicy.chordTrackGlobalTracksMenuItem,
                                                AXLocalePolicy.showChordTrackMenuItem], runtime: runtime)
            ?? AXLogicProElements.menuItem(labelPath: [AXLocalePolicy.trackMenuBar, AXLocalePolicy.chordTrackGlobalTracksMenuItem,
                                                       AXLocalePolicy.hideChordTrackMenuItem], runtime: runtime)
            ?? AXLogicProElements.menuItem(labelPath: [AXLocalePolicy.trackMenuBar, AXLocalePolicy.chordTrackGlobalTracksMenuItem,
                                                       AXLocalePolicy.chordTrackMenuItem], runtime: runtime)
    }

    private struct ChordWindow {
        let element: AXUIElement
        let document: String?

        init?(_ runtime: AXLogicProElements.Runtime) {
            guard let window = AXLogicProElements.mainWindow(runtime: runtime) else { return nil }
            element = window
            let read: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                window, kAXDocumentAttribute as String, runtime: runtime.ax)
            switch read {
            case .success(let path): document = path
            case .failure(let error) where error.isDefinitiveAbsence: document = nil
            case .failure: return nil
            }
        }

        func held(_ runtime: AXLogicProElements.Runtime) -> Bool {
            guard let current = ChordWindow(runtime) else { return false }
            return CFEqual(element, current.element) && document == current.document
        }
    }

    /// Show the Chord Track if hidden. Returns (wasShown, lane) or nil when it could not be shown.
    ///
    /// The menu item's `AXMenuItemMarkChar` reads nil while the menu is closed whether or not the
    /// track is shown (measured), so the lane's presence is the visibility witness.
    private static func revealChordTrack(owner: ChordWindow, runtime: AXLogicProElements.Runtime, attempted: inout Bool,
                                         sleep: @Sendable (UInt64) async -> Void) async -> (wasShown: Bool, lane: AXUIElement)? {
        guard owner.held(runtime), let lanes = chordLanes(runtime: runtime), owner.held(runtime), lanes.count <= 1 else { return nil }
        if let lane = lanes.first { return (true, lane) }
        guard OperationTraceContext.canPrepareMenu else { return nil }
        // The item belongs to the Tracks window and stays disabled while another window is Logic's main
        // one, such as the Marker List.
        if let app = AXLogicProElements.appRoot(runtime: runtime),
           let main: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute, runtime: runtime.ax),
           !CFEqual(main, owner.element) {
            _ = AXHelpers.setAttribute(owner.element, kAXMainAttribute, kCFBooleanTrue, runtime: runtime.ax)
            _ = AXHelpers.performAction(owner.element, kAXRaiseAction, runtime: runtime.ax)
            await sleep(100_000_000)
        }
        guard !Task.isCancelled, let item = chordTrackMenuItem(runtime: runtime), owner.held(runtime),
              OperationTraceContext.canPrepareMenu else { return nil }
        attempted = true
        Press.once(item, runtime: runtime.ax) // the lane decides (#1991)
        for look in 0..<24 {
            await sleep(250_000_000)
            guard owner.held(runtime) else { return nil }
            if let lane = chordTrackLane(runtime: runtime), owner.held(runtime) { return (false, lane) }
            // A press on an item that is still disabled only refreshes its menu, and Logic then replaces
            // the item and its title (LB-149). The lane reads as absent, so a press on the new item shows it.
            if [1, 3, 5].contains(look), !Task.isCancelled, chordLanes(runtime: runtime)?.isEmpty == true,
               let item = chordTrackMenuItem(runtime: runtime), owner.held(runtime), OperationTraceContext.canPrepareMenu {
                Press.once(item, runtime: runtime.ax)
            }
        }
        return nil
    }

    /// Hide the Chord Track again when this request showed it. True when the lane is gone.
    private static func restoreChordTrack(owner: ChordWindow, wasShown: Bool, runtime: AXLogicProElements.Runtime,
                                          sleep: @Sendable (UInt64) async -> Void) async -> Bool {
        guard owner.held(runtime), let lanes = chordLanes(runtime: runtime), owner.held(runtime), lanes.count <= 1 else { return false }
        if wasShown { return lanes.count == 1 }
        guard !lanes.isEmpty else { return true }
        guard let item = chordTrackMenuItem(runtime: runtime), owner.held(runtime) else { return false }
        Press.once(item, runtime: runtime.ax)
        for _ in 0..<12 {
            await sleep(250_000_000)
            guard owner.held(runtime) else { return false }
            if chordLanes(runtime: runtime)?.isEmpty == true, owner.held(runtime) { return true }
        }
        return false
    }

    private static func popovers(in window: AXUIElement, runtime: AXLogicProElements.Runtime) -> [AXUIElement]? {
        guard let app = AXLogicProElements.appRoot(runtime: runtime),
              case .success(.elements(let windows)) = AXHelpers.getAXUIElementArrayRead(
                app, kAXWindowsAttribute, runtime: runtime.ax), windows.contains(where: { CFEqual($0, window) }) else { return nil }
        // A failed walk cannot establish either uniqueness or dismissal.
        var pending = windows.map { ($0, 0, CFEqual($0, window)) }
        var found: [AXUIElement] = []
        var budget = 12_000
        while let (element, depth, owned) = pending.popLast() {
            guard depth < 24, budget > 0, let role = AXHelpers.getRole(element, runtime: runtime.ax) else { return nil }
            budget -= 1
            if role == "AXPopover" {
                guard owned else { return nil }
                found.append(element)
                continue // The editor contents can be unreadable even when the popover is owned.
            }
            // Event List cells are unrelated leaves that can fail AXChildren.
            if role == kAXCellRole as String || role == "AXHelpTag" { continue }
            switch AXHelpers.childrenResult(element, runtime: runtime.ax) {
            case .success(let children):
                guard children.count <= budget - pending.count else { return nil }
                pending.append(contentsOf: children.map { ($0, depth + 1, owned) })
            // An active chord editor adds an AXTextField. Logic 13 rejects
            // AXChildren on that leaf with -25200. Keep scanning its siblings.
            case .failure(let error) where role == kAXTextFieldRole as String && error.raw == AXError.failure.rawValue:
                continue
            case .failure(let error) where error.isDefinitiveAbsence && depth > 0
                && role != kAXGroupRole as String && role != "AXPopover":
                continue
            case .failure: return nil
            }
        }
        return found
    }

    /// Where the playhead stands on the screen: the middle of its mark in the Tracks ruler.
    private static func playheadX(in window: AXUIElement, runtime: AXLogicProElements.Runtime) -> CGFloat? {
        tracksRuler(in: window, runtime: runtime.ax)
            .flatMap { ruler in
                AXHelpers.getChildren(ruler, runtime: runtime.ax)
                    .first { AXLocalePolicy.playheadThumb.matches(AXHelpers.getDescription($0, runtime: runtime.ax)) }
            }
            .flatMap { frame($0, runtime: runtime)?.midX }
    }

    private static func frame(_ el: AXUIElement, runtime: AXLogicProElements.Runtime) -> CGRect? {
        guard let p = AXHelpers.getPosition(el, runtime: runtime.ax), let s = AXHelpers.getSize(el, runtime: runtime.ax),
              s.width > 0, s.height > 0, s.width < 10_000, s.height < 10_000 else { return nil }
        return CGRect(origin: p, size: s)
    }

    static func unverifiedEdit1588(reason: HonestContract.UncertainReason, extras: [String: Any]) -> String {
        HonestContract.encodeStateB(reason: reason, extras: extras.merging(["success": false]) { _, new in new })
    }

    // MARK: read

    static func defaultReadChords(runtime: AXLogicProElements.Runtime = .production,
                                  sleep: @escaping @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }) async -> ChannelResult {
        let base: [String: Any] = ["operation": "chord.read"]
        guard let owner = ChordWindow(runtime) else {
            return .error(HonestContract.encodeStateC(error: .elementNotFound,
                hint: "The project window could not be verified.", extras: base))
        }
        var attempted = false
        guard let shown = await revealChordTrack(owner: owner, runtime: runtime, attempted: &attempted, sleep: sleep) else {
            var details = base
            if attempted {
                let restored = await restoreChordTrack(owner: owner, wasShown: false, runtime: runtime, sleep: sleep)
                details["chord_track_restored"] = restored
                if !restored { return .success(unverifiedEdit1588(reason: .readbackUnavailable, extras: details)) }
            }
            return .error(HonestContract.encodeStateC(error: .elementNotFound,
                hint: "The Chord Track could not be shown.", extras: details))
        }
        let groups = chordGroups(in: shown.lane, runtime: runtime)
        let restored = await restoreChordTrack(owner: owner, wasShown: shown.wasShown, runtime: runtime, sleep: sleep)
        guard let groups else {
            return .error(HonestContract.encodeStateC(error: .readbackUnavailable,
                hint: "Chord lane enumeration failed.", extras: ["operation": "chord.read", "chord_track_restored": restored]))
        }
        let chords: [[String: Any]] = groups.map {
            ["start_bar": $0.start?.bar as Any? ?? NSNull(), "start_beat": $0.start?.beat as Any? ?? NSNull(),
             "start_position": $0.start.map { "\($0.bar).\($0.beat)" + ($0.remainder.isEmpty ? "" : ".\($0.remainder)") }
                as Any? ?? NSNull(), "name": $0.name as Any? ?? NSNull(), "description": $0.description]
        }
        let extras = base.merging([
            "chords": chords, "count": chords.count, "visible_only": true,
            "chord_track_was_shown": shown.wasShown, "chord_track_restored": restored,
        ]) { _, new in new }
        if !restored || groups.contains(where: { $0.name == nil || $0.start == nil }) {
            return .success(unverifiedEdit1588(reason: .readbackUnavailable, extras: extras))
        }
        return .success(HonestContract.encodeStateA(extras: extras))
    }

    // MARK: write

    struct ChordDrive {
        let position: @Sendable () -> String?
        let move: @Sendable (String) async -> Bool
        let frontmost: () -> Bool
        let hit: (CGPoint, AXUIElement) -> Bool

        var selectFullDisplay: () -> ControlBarDisplayMode.Switch = { .unavailable("unobserved") }
        var restoreDisplay: (ControlBarDisplayMode.Lease) -> ControlBarDisplayMode.Restore = { _ in .refused("unobserved") }
        /// The names of what lies at a point, the innermost first.
        var under: @Sendable (CGPoint) -> [String] = { _ in [] }

        static func live(_ runtime: AXLogicProElements.Runtime) -> Self {
            @Sendable func stoppedState() -> TransportState? {
                let result = defaultGetTransportState(runtime: runtime)
                guard result.isSuccess, let state = decodeJSONValue(TransportState.self, from: result.message),
                      !state.isPlaying, !state.isRecording else { return nil }
                return state
            }
            return Self(position: {
                TransportDispatcher.completeObservedMusicalPosition(stoppedState())?.value
            }, move: { position in
                let result = await gotoPositionViaBarSlider(params: ["position": position], runtime: runtime,
                                                            observeFrontmost: runtime.observeFrontmost)
                guard result.isSuccess, let body = try? JSONSerialization.jsonObject(
                    with: Data(result.message.utf8)) as? [String: Any] else { return false }
                // The dialog reports delivery only. The caller independently reads all
                // four position components after delivery and again at the click.
                if body["state"] as? String == "A" { return true }
                return body["state"] as? String == "B" && body["via"] as? String == "dialog"
                    && body["dialog_cleanup"] as? String == "closed"
                    && body["dialog_submission_attempted"] as? Bool == true
            }, frontmost: ProcessUtils.Runtime.production.logicIsFrontmost, hit: { point, element in
                elementsAt(point, runtime: runtime).contains { CFEqual(element, $0) }
            }, selectFullDisplay: {
                guard let fields = stoppedState()?.positionReadback?.observedComponents,
                      fields == [.bar, .beat] else { return .unavailable("position_unobserved") }
                return ControlBarDisplayMode.selectBeats(runtime: runtime)
            }, restoreDisplay: { ControlBarDisplayMode.restore($0, runtime: runtime) }, under: { point in
                elementsAt(point, runtime: runtime).map { element in
                    let name = AXHelpers.getDescription(element, runtime: runtime.ax) ?? AXHelpers.getTitle(element, runtime: runtime.ax) ?? ""
                    return (AXHelpers.getRole(element, runtime: runtime.ax) ?? "?") + (name.isEmpty ? "" : " '\(name)'")
                }
            })
        }

        /// What Logic names at a point of the screen, and up to five elements around it.
        static func elementsAt(_ point: CGPoint, runtime: AXLogicProElements.Runtime) -> [AXUIElement] {
            guard let app = AXLogicProElements.appRoot(runtime: runtime), let hit = runtime.ax.elementAtPosition,
                  case .success(let actual?) = hit(app, point) else { return [] }
            var found = [actual]
            while found.count < 6, let above: AXUIElement = AXHelpers.getAttribute(
                found[found.count - 1], kAXParentAttribute, runtime: runtime.ax) { found.append(above) }
            return found
        }
    }

    static func defaultWriteChord(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production,
        mouse: AXMouseHelper.Runtime?,
        drive injected: ChordDrive? = nil,
        canPostEvents: @escaping @Sendable () -> Bool,
        sleep: @escaping @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    ) async -> ChannelResult {
        guard let request = parseChordRequest(params) else {
            return .error(HonestContract.encodeStateC(error: .invalidParams,
                hint: "chord.write requires bar (Int ≥ 1), optional beat (Int ≥ 1), root (C, C#, Db … B), quality "
                    + "(\(ChordQuality.allCases.map(\.rawValue).joined(separator: "|"))), optional extensions "
                    + "(comma list of \(chordExtensionSymbols.keys.sorted().joined(separator: ", "))) and optional bass",
                extras: ["operation": "chord.write", "write_attempted": false]))
        }
        let replace = params["replace_existing"] == "true"
        var extras: [String: Any] = ["operation": "chord.write", "bar": request.bar, "beat": request.beat, "requested": request.expectedName, "steps_confirmed": [String](),
                                     "write_attempted": false]
        let drive = injected ?? ChordDrive.live(runtime)
        var wasShown = true
        var original: String?
        var displayLease: ControlBarDisplayMode.Lease?
        var displayUnsettled = false
        var editor: AXUIElement?
        var clicked = false
        var matchingCreation = false
        guard let mouse, canPostEvents(), let owner = ChordWindow(runtime) else {
            return .error(HonestContract.encodeStateC(error: .permissionDenied,
                hint: "The project window and mouse access are required.", extras: extras))
        }
        let window = owner.element
        let place = "bar \(request.bar) beat \(request.beat)"
        func startsThere(_ group: ChordGroupReading) -> Bool {
            group.start?.isAt(bar: request.bar, beat: request.beat) == true
        }
        func sameWindow() -> Bool { owner.held(runtime) }
        var editorTarget: AXUIElement?
        var expectedLane: AXUIElement?
        func heldGroups() -> [ChordGroupReading]? {
            guard let expectedLane, sameWindow(), let lane = chordTrackLane(runtime: runtime), CFEqual(lane, expectedLane),
                  let groups = chordGroups(in: lane, runtime: runtime),
                  groups.allSatisfy({ $0.start != nil }) else { return nil }
            return groups
        }

        // Before the opening click the complete popover census was empty.
        // Retain the first singleton even if its controls never finish drawing.
        // Never transfer that ownership to another popover.
        var openedPopover: AXUIElement?
        var ambiguousOpening = false
        func ownEditor() -> AXUIElement? {
            guard clicked, !ambiguousOpening, sameWindow(),
                  let pops = popovers(in: window, runtime: runtime) else { return nil }
            if pops.count > 1 { ambiguousOpening = true }
            guard pops.count == 1, let pop = pops.first else { return nil }
            if let openedPopover { return CFEqual(openedPopover, pop) ? pop : nil }
            openedPopover = pop
            return pop
        }

        // Preserve the last failed reading before cleanup dismisses the popover.
        var observation: [String: Any] = [:]
        func uniqueEditor() -> AXUIElement? {
            observation = ["stage": "popover"]
            guard let target = editorTarget, let pop = ownEditor() else {
                observation["ambiguous"] = ambiguousOpening
                observation["seen"] = openedPopover != nil
                observation["same_window"] = sameWindow()
                return nil
            }
            observation["stage"] = "geometry"
            guard let box = frame(pop, runtime: runtime), let lane = expectedLane,
                  let origin = AXHelpers.getPosition(lane, runtime: runtime.ax),
                  let size = AXHelpers.getSize(lane, runtime: runtime.ax),
                  let groups = heldGroups() else { return nil }
            // Logic's fitted lane can be wider than a screen by many orders
            // of magnitude. The arrow, not the body, points into that lane.
            let area = CGRect(origin: origin, size: size)
            observation["popover"] = String(describing: box)
            observation["lane"] = String(describing: area)
            observation["stage"] = "lane_anchor"
            guard box.midX >= area.minX, box.midX < area.maxX, abs(box.minY - area.maxY) <= 2 else { return nil }
            let hits = groups.filter(startsThere)
            observation["stage"] = "member"
            observation["matches"] = hits.count
            guard hits.count == 1, let hit = hits.first else { return nil }
            observation["same_element"] = CFEqual(hit.element, target)
            observation["expected"] = hit.name
            guard CFEqual(hit.element, target), let rect = hit.place ?? frame(target, runtime: runtime) else { return nil }
            observation["member"] = String(describing: rect)
            observation["stage"] = "member_anchor"
            guard box.midX >= rect.minX, box.midX < rect.maxX, abs(rect.maxY - box.minY) <= 2 else { return nil }
            if editor != nil { return pop } // The field will change as we edit.
            let controls = AXHelpers.findAllDescendants(of: pop, maxDepth: 10, runtime: runtime.ax)
            let fields = controls.filter { AXHelpers.getRole($0, runtime: runtime.ax) == kAXTextFieldRole as String }
            let types = controls.filter {
                AXLocalePolicy.chordEditorChordTypes.matches(AXHelpers.getDescription($0, runtime: runtime.ax))
            }
            observation["stage"] = "controls"
            observation["types"] = types.count
            observation["fields"] = fields.count
            guard types.count == 1, fields.count == 1, let name = hit.name,
                  let value: String = AXHelpers.getAttribute(fields[0], kAXValueAttribute, runtime: runtime.ax) else { return nil }
            // Logic also presents major chords as C or D/F♯ in the editor.
            let field = value.trimmingCharacters(in: .whitespacesAndNewlines)
            observation["stage"] = "field"
            observation["field"] = field
            let notes = field.components(separatedBy: "/")
            let expanded: String?
            if notes.count == 2, let root = chordNoteIndex(notes[0]), let bass = chordNoteIndex(notes[1]) {
                expanded = chordReadbackNote(root) + " major/" + chordReadbackNote(bass)
            } else {
                expanded = chordNoteIndex(field).map { chordReadbackNote($0) + " major" }
            }
            guard expanded == name || field.lowercased() == name.lowercased() else { return nil }
            return pop
        }
        func finish(_ result: (inout [String: Any], [ChordGroupReading]?) -> ChannelResult) async -> ChannelResult {
            // The editor this write opened is closed by its own AXCancel, which also works once the input
            // was cut off because something came between (a notification over the point to click).
            let mayDismiss = clicked && (!matchingCreation || extras["already_matching"] as? Bool == true)
            var owned = mayDismiss ? ownEditor() : nil
            if mayDismiss, owned == nil {
                // The chord and editor can finish drawing separately.
                for _ in 0..<5 {
                    await sleep(100_000_000)
                    owned = ownEditor()
                    if owned != nil { break }
                }
            }
            if let own = owned {
                _ = AXHelpers.performAction(own, kAXCancelAction, runtime: runtime.ax)
                await sleep(500_000_000)
                if drive.frontmost(), ownEditor() != nil {
                    _ = mouse.postKeyEvent(53)
                    await sleep(500_000_000)
                }
            }
            let closed = !clicked || popovers(in: window, runtime: runtime)?.isEmpty == true
            extras["editor_closed"] = closed
            var latest: [ChordGroupReading]?
            if extras["write_attempted"] as? Bool == true || extras["already_matching"] as? Bool == true {
                latest = heldGroups()
                // What the lane holds there now, whatever step the write ended at.
                extras["observed_at_bar"] = latest.map { $0.filter(startsThere).map { $0.name ?? $0.description } } as Any? ?? NSNull()
            }
            var restored = false
            if sameWindow(), closed {
                restored = await restoreChordTrack(owner: owner, wasShown: wasShown, runtime: runtime, sleep: sleep)
            }
            extras["chord_track_restored"] = restored
            var returned = original == nil
            // Dismissal and position restoration are independent. Only a
            // positive stopped reading authorizes a seek, never a lost read.
            func canRestorePosition() -> Bool {
                sameWindow() && drive.frontmost() && (closed || (editor != nil && uniqueEditor() != nil))
            }
            if let original, canRestorePosition() {
                // Cancellation ends forward work. Await each owned recovery
                // operation outside that cancellation so transport reads can run.
                let position = drive.position
                let move = drive.move
                let current = await Task { position() }.value
                if let current, canRestorePosition() {
                    var delivered = true
                    if current != original {
                        delivered = await Task { await move(original) }.value
                    }
                    let final = await Task { position() }.value
                    returned = delivered && sameWindow() && final == original
                }
            }
            extras["playhead_restored"] = returned
            // Verify the playhead while division and tick are still visible.
            var displayRestored = !displayUnsettled
            if let displayLease {
                displayRestored = sameWindow() && closed && drive.restoreDisplay(displayLease) == .restored
            }
            extras["display_mode_restored"] = displayRestored
            if !OperationTraceContext.canPrepareMenu, extras["created_at_bar"] as? Int == request.bar,
               extras["created_at_beat"] as? Int == request.beat,
               let steps = extras["steps_confirmed"] as? [String] {
                extras["steps_confirmed"] = ["create"] + steps
            }
            if !closed || !restored || !returned || !displayRestored {
                extras["safe_to_retry"] = false
                return .success(unverifiedEdit1588(reason: .readbackUnavailable, extras: extras))
            }
            return result(&extras, latest)
        }
        func refuse(_ error: HonestContract.FailureError, _ hint: String) async -> ChannelResult {
            await finish { extras, _ in
                if extras["write_attempted"] as? Bool == true {
                    extras["safe_to_retry"] = false
                    extras["hint"] = hint
                    return .success(unverifiedEdit1588(reason: .readbackUnavailable, extras: extras))
                }
                return .error(HonestContract.encodeStateC(error: error, hint: hint, extras: extras))
            }
        }
        if popovers(in: window, runtime: runtime)?.isEmpty != true {
            return .error(HonestContract.encodeStateC(error: .unsupportedState,
                hint: "A popover is already open in Logic; nothing was written.", extras: extras))
        }
        guard OperationTraceContext.canPrepareMenu else {
            return .error(HonestContract.encodeStateC(error: OperationTraceContext.menuChoiceError,
                hint: "Stopped before showing the Chord Track.", extras: extras))
        }
        // Revealing the lane and seeking borrow UI. Keep the worker's
        // readback and inverse within the existing bounded cleanup period.
        OperationTraceContext.current?.reserveMenuCleanup?()
        var attempted = false
        guard let shown = await revealChordTrack(owner: owner, runtime: runtime, attempted: &attempted, sleep: sleep) else {
            if attempted {
                wasShown = false
                return await refuse(.elementNotFound, "The Chord Track reveal could not be verified.")
            }
            return .error(HonestContract.encodeStateC(error: .elementNotFound,
                hint: "The Chord Track could not be shown through Track > Global Tracks > Chord Track; nothing was written.",
                extras: extras))
        }
        expectedLane = shown.lane
        wasShown = shown.wasShown
        extras["chord_track_was_shown"] = wasShown
        guard let before = chordGroups(in: shown.lane, runtime: runtime),
              !before.contains(where: { $0.start == nil || $0.name == nil }) else {
            return await refuse(.readbackUnavailable, "A chord group's start position could not be read; nothing was written.")
        }
        let occupants = before.filter(startsThere)
        extras["existing"] = occupants.map { $0.name ?? $0.description }
        if !occupants.isEmpty && !replace {
            return await refuse(.slotOccupied,
                "A chord already starts at \(place); pass replace_existing:true to change it. Nothing was written.")
        }
        guard occupants.count <= 1 else {
            return await refuse(.ambiguousTargetName, "\(occupants.count) chord groups start at \(place); nothing was written.")
        }

        /// Move to the element's centre, then click (measured: the editor's toggles ignore a click
        /// that is not preceded by a move; a double-click on a chord group opens its editor).
        let requested = "\(request.bar).\(request.beat).1.1"
        func headerButton() -> AXUIElement? {
            let matches = AXHelpers.findAllDescendants(of: window, role: kAXButtonRole as String,
                maxDepth: 12, outsideContentTables: true, runtime: runtime.ax).filter {
                    AXLocalePolicy.chordTrackCreateChordButton.matches(AXHelpers.getDescription($0, runtime: runtime.ax))
                }
            guard matches.count == 1, let button = matches.first, let rect = frame(button, runtime: runtime),
                  // The lane is as long as the song, so it starts left of the header once the view is scrolled.
                  let origin = AXHelpers.getPosition(shown.lane, runtime: runtime.ax),
                  let size = AXHelpers.getSize(shown.lane, runtime: runtime.ax),
                  rect.midY >= origin.y, rect.midY < origin.y + size.height else { return nil }
            return button
        }
        /// Nil when the click went out. Otherwise the check that stopped it, also in `click_refused_by`; `valid`
        /// names what is no longer as it was.
        func clickCentre(_ el: AXUIElement, at own: CGPoint? = nil, count: Int = 1, valid: () -> String?) -> String? {
            func refused(_ check: String) -> String {
                extras["click_refused_by"] = check
                return check
            }
            guard canPostEvents() else { return refused("mouse_events_not_allowed") }
            guard drive.frontmost() else { return refused("logic_not_in_front") }
            guard let f = frame(el, runtime: runtime) else { return refused("place_unread") }
            let point = own ?? CGPoint(x: f.midX, y: f.midY)
            func changed() -> String? {
                if Task.isCancelled { return refused("cancelled") }
                if !drive.frontmost() { return refused("logic_not_in_front") }
                if !canPostEvents() { return refused("mouse_events_not_allowed") }
                if let reason = valid() { return refused(reason) }
                if let now = frame(el, runtime: runtime), now != f {
                    return refused("moved from \(Int(f.minX)),\(Int(f.minY)) to \(Int(now.minX)),\(Int(now.minY))")
                }
                guard frame(el, runtime: runtime) == f else { return refused("place_unread") }
                guard drive.hit(point, el) else {
                    return refused("covered at \(Int(point.x)),\(Int(point.y)) by \(drive.under(point).joined(separator: " in "))")
                }
                return nil
            }
            guard mouse.postMouseEvent(.mouseMoved, point, 0) else { return refused("mouse_move_not_sent") }
            mouse.sleepMicros(80_000)
            if let reason = changed() { return reason }
            // A double click only opens the existing chord. Create and toggle
            // clicks change the lane even before the next note menu appears.
            guard count == 2 ? OperationTraceContext.canPrepareMenu : OperationTraceContext.admitMenuChoice()
            else { return refused(OperationTraceContext.menuChoiceError.rawValue) }
            extras["write_attempted"] = true
            guard AXMouseHelper.click(at: point, runtime: mouse) else { return refused("click_not_sent") }
            #if FAULT_TEST_SEAM
            if count == 1 { OperationTraceContext.menuPressReturned() }
            #endif
            clicked = true
            if count == 1 { return nil }
            mouse.sleepMicros(40_000)
            if let reason = changed() { return reason }
            guard mouse.postMouseEvent(.leftMouseDown, point, 2), mouse.postMouseEvent(.leftMouseUp, point, 2) else {
                return refused("second_click_not_sent")
            }
            return nil
        }

        /// Puts the playhead on the requested beat, which also brings that beat into view. Nil when it is there.
        func movePlayheadThere(unchanged: () -> Bool) async -> ChannelResult? {
            var observed = drive.position()
            if observed == nil {
                guard !Task.isCancelled, drive.frontmost(), sameWindow() else {
                    return await refuse(.readbackUnavailable, "Cannot inspect the playhead display.")
                }
                guard OperationTraceContext.canPrepareMenu else {
                    return await refuse(OperationTraceContext.menuChoiceError, "Stopped before changing the display.")
                }
                switch drive.selectFullDisplay() {
                case .unavailable:
                    break
                case .unsettled(let lease, _):
                    displayLease = lease
                    displayUnsettled = true
                    return await refuse(.readbackUnavailable, "The playhead display change was not verified.")
                case .switched(let lease):
                    displayLease = lease
                    guard CFEqual(window, lease.window) else {
                        return await refuse(.readbackUnavailable, "The display belongs to a different window.")
                    }
                    // The extra sliders appear after the display menu settles.
                    let deadline = Date().addingTimeInterval(ControlBarDisplayMode.positionComponentsTimeout)
                    let interval = ControlBarDisplayMode.positionComponentsPollInterval
                    for _ in 0...Int(ControlBarDisplayMode.positionComponentsTimeout / interval) {
                        guard !AXHelpers.controlLookupStopped, sameWindow() else { break }
                        let last = Date() >= deadline
                        observed = drive.position()
                        if observed != nil || last { break }
                        if Date() < deadline { await sleep(UInt64(interval * 1_000_000_000)) }
                    }
                }
            }
            guard let position = observed, sameWindow(), !Task.isCancelled,
                  unchanged() else {
                return await refuse(.readbackUnavailable, "A complete stopped position and an unchanged slot are required.")
            }
            if position != requested {
                guard sameWindow(), drive.frontmost(), drive.position() == position, !Task.isCancelled else {
                    return await refuse(.readbackUnavailable, "Stopped transport changed before the playhead move.")
                }
                guard OperationTraceContext.canPrepareMenu else {
                    return await refuse(OperationTraceContext.menuChoiceError, "Stopped before moving the playhead.")
                }
                original = position
                guard await drive.move(requested), drive.position() == requested else {
                    return await refuse(.readbackUnavailable, "The playhead move was not verified.")
                }
            }
            return nil
        }

        /// The place of a later chord of three or more, with the playhead already on its start: from there to
        /// where the playhead stands on the next chord of the group, or to the end of the group.
        func placeByPlayhead(of chord: ChordGroupReading) async -> CGRect? {
            func offset() -> CGFloat? {
                guard let group = frame(chord.element, runtime: runtime), let head = playheadX(in: window, runtime: runtime) else { return nil }
                return head - group.minX
            }
            guard let from = offset(), let all = heldGroups()?.filter({ CFEqual($0.element, chord.element) }),
                  let index = all.firstIndex(where: startsThere) else { return nil }
            var to = frame(chord.element, runtime: runtime)?.width
            if all.indices.contains(index + 1) {
                guard let next = all[index + 1].start, next.remainder.isEmpty else { return nil }
                let position = "\(next.bar).\(next.beat).1.1"
                guard sameWindow(), OperationTraceContext.canPrepareMenu, await drive.move(position), drive.position() == position else { return nil }
                to = offset()
            }
            guard let to, let group = frame(chord.element, runtime: runtime), from >= -1, to > from + 4, to <= group.width + 1 else { return nil }
            return CGRect(x: group.minX + from, y: group.minY, width: to - from, height: group.height)
        }

        func verify(_ target: AXUIElement) async -> ChannelResult {
            guard let after = heldGroups() else {
                return await refuse(.readbackUnavailable, "The final chord lane was unreadable.")
            }
            return await finish { extras, latest in
                guard let latest else {
                    extras["safe_to_retry"] = false
                    extras["observed"] = NSNull()
                    return .success(unverifiedEdit1588(reason: .readbackUnavailable, extras: extras))
                }
                let landed = latest.filter(startsThere)
                let observed = landed.count == 1 ? landed[0].name : nil
                let prior = after.filter(startsThere)
                let same = landed.count == 1 && CFEqual(landed[0].element, target)
                extras["same_element"] = same
                extras["observed"] = observed as Any? ?? NSNull()
                // The other chords of the group are what an edit of the wrong one would change.
                let others = { (all: [ChordGroupReading]) in
                    all.filter { !startsThere($0) }.map { "\($0.start.map { "\($0.bar).\($0.beat).\($0.remainder)" } ?? "?") \($0.name ?? "?")" }
                }
                let changed = others(before) != others(after) || others(before) != others(latest)
                if changed { extras["other_chords_changed"] = ["before": others(before), "after": others(latest)] }
                if let observed, observed == request.expectedName, !changed, same, !Task.isCancelled,
                   prior.count == 1, prior[0].name == observed, CFEqual(prior[0].element, target) {
                    return .success(HonestContract.encodeStateA(extras: extras))
                }
                extras["safe_to_retry"] = false
                return .success(unverifiedEdit1588(reason: observed == nil ? .readbackUnavailable : .readbackMismatch,
                                                            extras: extras))
            }
        }

        var target: AXUIElement
        if let existing = occupants.first {
            if existing.name == request.expectedName {
                extras["already_matching"] = true
                return await verify(existing.element)
            }
            // Outside the visible part of the lane there is nothing to click, and a later chord of three or
            // more starts where the playhead stands on it.
            func inView(_ place: CGRect?) -> Bool {
                guard let place, let whole = frame(window, runtime: runtime),
                      let header = headerButton().flatMap({ frame($0, runtime: runtime) }) else { return place != nil }
                return place.midX > header.maxX && place.midX < whole.maxX
            }
            if !inView(existing.place), let refusal = await movePlayheadThere(unchanged: {
                heldGroups().map { $0.filter(startsThere).count == 1 } == true
            }) { return refusal }
            let own: CGPoint
            if let place = heldGroups()?.first(where: startsThere)?.place {
                own = CGPoint(x: place.midX, y: place.midY)
            } else if let place = await placeByPlayhead(of: existing) {
                own = CGPoint(x: place.midX, y: place.midY)
            } else {
                return await refuse(.readbackUnavailable, "The chord's place inside its group could not be read; nothing was written.")
            }
            target = existing.element
            // An existing chord group's editor opens on a double-click (measured p14; AXPress on the
            // group or its chord item does not open it).
            if Task.isCancelled { return await refuse(.cancelled, "Cancelled before the chord editor was opened; nothing was written.") }
            if let reason = clickCentre(existing.element, at: own, count: 2, valid: {
                guard popovers(in: window, runtime: runtime)?.isEmpty == true else { return "popover_open_or_unread" }
                guard let groups = heldGroups() else { return "chord_lane_unread" }
                let hits = groups.filter(startsThere)
                guard hits.count == 1, let hit = hits.first else { return "\(hits.count) chords start there" }
                guard CFEqual(existing.element, hit.element) else { return "chord_group_replaced" }
                return hit.name == existing.name ? nil : "chord_renamed to \(hit.name ?? "?")"
            }) {
                return await refuse(.axWriteFailed, "The chord was not opened (\(reason)).")
            }
        } else {
            guard let create = headerButton() else {
                return await refuse(.readbackUnavailable, "A unique Create Chord control is required.")
            }
            // Before the display or the playhead changes: a covered button would be refused after both.
            guard let place = frame(create, runtime: runtime) else {
                return await refuse(.readbackUnavailable, "The Create Chord control has no readable place.")
            }
            if let cause = mouse.refusalBeforeMoving(clickAt: CGPoint(x: place.midX, y: place.midY)) {
                return await refuse(.logicNotFrontmost, "Nothing was sent: \(cause).")
            }
            if let refusal = await movePlayheadThere(unchanged: {
                guard let current = headerButton(), CFEqual(current, create), let groups = heldGroups() else { return false }
                return !groups.contains(where: startsThere)
            }) { return refusal }
            if let reason = clickCentre(create, valid: {
                guard popovers(in: window, runtime: runtime)?.isEmpty == true else { return "popover_open_or_unread" }
                guard let current = headerButton(), CFEqual(current, create) else { return "create_button_replaced" }
                guard let groups = heldGroups() else { return "chord_lane_unread" }
                if groups.contains(where: startsThere) { return "a chord starts there now" }
                return drive.position() == requested ? nil : "playhead_moved"
            }) {
                return await refuse(.axWriteFailed, "Create Chord was not clicked (\(reason)).")
            }
            var created: ChordGroupReading?
            for _ in 0..<16 {
                await sleep(250_000_000)
                _ = ownEditor()
                guard let now = heldGroups() else { break }
                // By place: a chord that joins a group gives that group's chords new elements.
                let added = now.filter { g in !before.contains { $0.start == g.start } }
                guard added.count <= 1 else { break }
                created = added.first
                if created != nil { break }
            }
            guard let created else {
                return await refuse(.axWriteFailed, "The creation attempt could not be verified.")
            }
            extras["created_at_bar"] = created.start?.bar as Any? ?? NSNull()
            extras["created_at_beat"] = created.start?.beat as Any? ?? NSNull()
            guard startsThere(created) else {
                return await finish { extras, _ in
                    extras["observed"] = created.name as Any? ?? NSNull()
                    extras["hint"] = "Logic created the chord at \(created.start.map { "bar \($0.bar) beat \($0.beat)" } ?? "an unread position"), not \(place); "
                        + "the playhead was not where the request needs it. The new chord was left in place."
                    return .success(unverifiedEdit1588(reason: .readbackMismatch, extras: extras))
                }
            }
            matchingCreation = created.name == request.expectedName
            target = created.element
        }
        editorTarget = target
        for _ in 0..<12 {
            await sleep(250_000_000)
            editor = uniqueEditor()
            if editor != nil { break }
        }
        guard editor != nil else {
            extras["editor_readback"] = "unique_anchor_unverified"
            extras["editor_observation"] = observation
            return await refuse(.elementNotFound, "The chord editor could not be matched to the requested chord.")
        }
        extras["write_attempted"] = true
        func heldEditor() -> AXUIElement? {
            guard drive.frontmost(), !Task.isCancelled else { return nil }
            return uniqueEditor()
        }
        func controls(role: String) -> [AXUIElement] {
            guard let pop = heldEditor() else { return [] }
            return AXHelpers.findAllDescendants(of: pop, role: role, maxDepth: 10, runtime: runtime.ax)
        }
        func menuButton(_ label: AXLocalePolicy.LabelSet) -> AXUIElement? {
            let matches = controls(role: kAXButtonRole as String).filter { button in
                guard let d = AXHelpers.getDescription(button, runtime: runtime.ax),
                      let head = chordListParts(d).first else { return false }
                return label.matches(head)
            }
            return matches.count == 1 ? matches[0] : nil
        }
        func shownRoot() -> Int? {
            let label = AXLocalePolicy.chordEditorRootNote
            guard let button = menuButton(label),
                  let description = AXHelpers.getDescription(button, runtime: runtime.ax) else { return nil }
            let parts = chordListParts(description)
            guard let head = parts.first, label.matches(head) else { return nil }
            guard (1...2).contains(parts.count) else { return nil }
            var notes = Set<Int>()
            if parts.count == 2 {
                guard let note = chordNoteIndex(AXLocalePolicy.chordNoteSymbol(parts[1])) else { return nil }
                notes.insert(note)
            }
            // #1588: a label-only button may publish its note on any of these surfaces.
            // Read all of them before trusting a note or falling back to the anchored field.
            for attribute in [kAXValueAttribute, kAXTitleAttribute, kAXValueDescriptionAttribute] as [String] {
                let read: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                    button, attribute, runtime: runtime.ax)
                switch read {
                case .failure(let error):
                    guard error.isDefinitiveAbsence else { return nil }
                case .success(nil): continue
                case .success(let raw?):
                    guard let value = raw as? String else { return nil }
                    let token = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    if attribute == kAXValueAttribute as String { observation["root_value"] = value }
                    if token.isEmpty || label.matches(token) { continue }
                    if AXLocalePolicy.chordTrackNoChordMenuItem.matches(token) { return nil }
                    guard let note = chordNoteIndex(AXLocalePolicy.chordNoteSymbol(token)) else { return nil }
                    notes.insert(note)
                }
            }
            if !notes.isEmpty { return notes.count == 1 ? notes.first : nil }
            // The same anchored editor and the exact lane member must agree.
            let fields = controls(role: kAXTextFieldRole as String)
            guard fields.count == 1, let name = observation["expected"] as? String,
                  let field: String = AXHelpers.getAttribute(fields[0], kAXValueAttribute, runtime: runtime.ax)
            else { return nil }
            observation["root_field"] = field
            let text = field.trimmingCharacters(in: .whitespacesAndNewlines)
            if let note = chordNoteIndex(AXLocalePolicy.chordNoteSymbol(text)),
               name == chordReadbackNote(note) + " major" { return note }
            guard text.lowercased() == name.lowercased() else { return nil }
            return chordNoteSpellings.indices.first { index in
                ChordQuality.allCases.contains { quality in
                    let base = chordReadbackNote(index) + " " + quality.readbackWord
                    return name == base || name.hasPrefix(base + " ") || name.hasPrefix(base + "/")
                }
            }
        }
        /// The bass menu starts with None, whereas the root menu ends with No Chord.
        func pickNote(_ label: AXLocalePolicy.LabelSet, witness: AXLocalePolicy.LabelSet, witnessIndex: Int, note: Int?) async -> Bool {
            let index = note.map { witnessIndex == 0 ? $0 + 1 : $0 } ?? witnessIndex
            guard let button = menuButton(label),
                  let window = AXLogicProElements.mainWindow(runtime: runtime) else { return false }
            let watch = injected == nil ? PopupWatch(runtime) : nil
            defer {
                if let watch { _ = watch.finishing(.success("{}"), runtime: runtime) }
            }
            guard OperationTraceContext.canPrepareMenu else { return false }
            Press.once(button, runtime: runtime.ax)
            await sleep(500_000_000)
            let menus = AXHelpers.findAllDescendants(of: window, role: kAXMenuRole as String,
                                                     maxDepth: 14, outsideContentTables: true, runtime: runtime.ax)
            guard menus.count == 1, let menu = menus.first,
                  case .success(let items) = AXHelpers.childrenResult(menu, runtime: runtime.ax),
                  items.count == 18, items.indices.contains(index), items.indices.contains(witnessIndex),
                  witness.matches(AXHelpers.getTitle(items[witnessIndex], runtime: runtime.ax)),
                  heldEditor() != nil,
                  case .success(let live) = AXHelpers.childrenResult(menu, runtime: runtime.ax),
                  live.count == items.count, zip(live, items).allSatisfy({ CFEqual($0.0, $0.1) }) else { return false }
            let item = items[index]
            guard AXHelpers.getRole(item, runtime: runtime.ax) == kAXMenuItemRole as String,
                  let title = AXHelpers.getTitle(item, runtime: runtime.ax),
                  note.map({ chordNoteSpellings.firstIndex(of: AXLocalePolicy.chordNoteSymbol(title)) == $0 }) ?? witness.matches(title),
                  case .success(.some(true)) = AXHelpers.getAttributeResult(item, kAXEnabledAttribute as String,
                    runtime: runtime.ax) as Result<Bool?, AXHelpers.AXStatusError>,
                  drive.frontmost() else { return false }
            guard OperationTraceContext.admitMenuChoice() else {
                _ = AXHelpers.performAction(menu, kAXCancelAction, runtime: runtime.ax)
                return false
            }
            // AXPress can report failure even when the selection takes (#1991).
            Press.once(item, runtime: runtime.ax)
            await sleep(500_000_000)
            return true
        }
        func toggle(in group: AXLocalePolicy.LabelSet, matching: (String) -> Bool) -> AXUIElement? {
            guard let pop = heldEditor() else { return nil }
            let grids = AXHelpers.findAllDescendants(of: pop, maxDepth: 10, runtime: runtime.ax)
                .filter { group.matches(AXHelpers.getDescription($0, runtime: runtime.ax)) }
            guard grids.count == 1 else { return nil }
            let hits = AXHelpers.getChildren(grids[0], runtime: runtime.ax).filter {
                AXHelpers.getRole($0, runtime: runtime.ax) == kAXCheckBoxRole as String
                    && matching((AXHelpers.getDescription($0, runtime: runtime.ax) ?? "").trimmingCharacters(in: .whitespaces))
            }
            return hits.count == 1 ? hits[0] : nil
        }
        func isOn(_ el: AXUIElement) -> Bool? {
            guard let value = AXHelpers.getValue(el, runtime: runtime.ax) as? NSNumber,
                  value == 0 || value == 1 else { return nil }
            return value == 1
        }
        /// Click a toggle until it reads `on`, re-finding it before the click.
        func setToggle(_ find: () -> AXUIElement?, on: Bool) async -> Bool {
            guard let el = find(), let initial = isOn(el) else { return false }
            if initial == on { return true }
            if Task.isCancelled { return false }
            guard clickCentre(el, valid: {
                find().map { CFEqual($0, el) } == true && isOn(el) == initial ? nil : "editor_control_changed"
            }) == nil else { return false }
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

        if matchingCreation {
            guard OperationTraceContext.canPrepareMenu, shownRoot() == request.root,
                  observation["expected"] as? String == request.expectedName else {
                extras["editor_observation"] = observation
                return await refuse(.readbackUnavailable, "The created chord and its editor could not be verified together.")
            }
            extras["already_matching"] = true
            return await verify(target)
        }
        // Of three or more chords in a group the editor's place says less, so it has to show this chord's root.
        if let existing = occupants.first, existing.place == nil {
            guard let shown = shownRoot(), existing.name?.hasPrefix(chordReadbackNote(shown) + " ") == true else {
                return await refuse(.staleSnapshot, "The editor that opened shows another chord of the group; nothing was changed in it.")
            }
        }
        var steps: [String] = [] { didSet { extras["steps_confirmed"] = steps } }
        let picked = await pickNote(
            AXLocalePolicy.chordEditorRootNote, witness: AXLocalePolicy.chordTrackNoChordMenuItem,
            witnessIndex: 17, note: request.root)
        var root = shownRoot()
        // The lane can publish the created chord before the held editor updates its button.
        for _ in 0..<5 {
            guard picked, root != request.root, OperationTraceContext.canPrepareMenu,
                  !ambiguousOpening, sameWindow(), drive.frontmost() else { break }
            await sleep(100_000_000)
            root = shownRoot()
        }
        guard picked, root == request.root else {
            extras["root_press_attempted"] = picked
            extras["editor_observation"] = observation
            extras["root_button_descriptions"] = controls(role: kAXButtonRole as String).compactMap {
                AXHelpers.getDescription($0, runtime: runtime.ax)
            }
            return await refuse(.axWriteFailed, "Root selection was not verified.")
        }
        steps.append("root")
        guard await setToggle({ qualityToggle(request.quality) }, on: true) else {
            return await refuse(.axWriteFailed, "Quality selection was not verified.")
        }
        steps.append("quality")
        for ext in request.extensions {
            guard await setToggle({ extensionToggle(ext) }, on: true) else {
                return await refuse(.axWriteFailed, "Extension selection was not verified.")
            }
            steps.append(ext)
        }
        for ext in chordExtensionSymbols.keys.sorted() where !request.extensions.contains(ext) {
            if (request.quality == .diminished && ext == "b5") || (request.quality == .augmented && ext == "#5") { continue }
            if let el = extensionToggle(ext), isOn(el) == true, !(await setToggle({ extensionToggle(ext) }, on: false)) {
                return await refuse(.axWriteFailed, "Extension removal was not verified.")
            }
        }
        guard await pickNote(AXLocalePolicy.chordEditorBassNote, witness: AXLocalePolicy.chordEditorBassNone,
                             witnessIndex: 0, note: request.bass) else {
            return await refuse(.axWriteFailed, "Bass selection was not verified.")
        }
        steps.append("bass")
        guard heldEditor() != nil, mouse.postKeyEvent(53) else {
            return await refuse(.axWriteFailed, "Editor dismissal failed.")
        }
        await sleep(500_000_000)
        return await verify(target)
    }
}
