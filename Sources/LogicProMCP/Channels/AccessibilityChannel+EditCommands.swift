import AppKit
import ApplicationServices
import Foundation
import os

/// Logic's Edit menu commands on the region selection, and Undo / Redo.
///
/// Each command is one menu item, pressed once with the menus closed. The answer to the press is
/// reported and decides nothing: Logic's own regions, read again, do. A command that needs a selection
/// is not sent unless every region was read, in view or not, and one is selected; a result that does not read as the
/// command's own effect is State B, and nothing is pressed a second time.
///
/// Measured on Logic 13.0 (7801), ko: with the Tracks area focused every item here took by AXPress on a
/// closed menu. Edit commands act on the pane that has the focus and did nothing with Finder in front.
enum RegionEditCommand: String, CaseIterable, Sendable {
    case cut, copy, paste, delete, selectAll = "select_all", split, join, duplicate
    /// Edit > Move > To Focused Track. Runs only with a `RegionMove`; no tool offers it alone.
    case moveToFocusedTrack = "move_to_focused_track"

    /// Regions that must be selected before the command is sent.
    var selectionNeeded: Int {
        switch self {
        case .cut, .copy, .delete, .split, .duplicate, .moveToFocusedTrack: 1
        case .join: 2
        case .paste, .selectAll: 0
        }
    }

    func menuItem(_ runtime: AXLogicProElements.Runtime) -> AXUIElement? {
        func found(_ read: AXLogicProElements.MenuItemRead) -> AXUIElement? {
            if case .found(let item) = read { item } else { nil }
        }
        switch self {
        case .split:
            return found(AXLogicProElements.menuItemRead(labelPath: [
                AXLocalePolicy.editMenuBar, AXLocalePolicy.editSplitMenuItem, AXLocalePolicy.editSplitAtPlayheadMenuItem,
            ], runtime: runtime))
        case .join:
            return found(AXLogicProElements.menuItemRead(labelPath: [
                AXLocalePolicy.editMenuBar, AXLocalePolicy.editBounceOrJoinMenuItem, AXLocalePolicy.editJoinMenuItem,
            ], runtime: runtime))
        case .duplicate:   // Repeat > Once: the copies land behind the selection
            return found(AXLogicProElements.menuItemRead(labelPath: [
                AXLocalePolicy.editMenuBar, AXLocalePolicy.editRepeatMenuItem, AXLocalePolicy.editRepeatOnceMenuItem,
            ], runtime: runtime))
        case .moveToFocusedTrack:
            return found(AXLogicProElements.menuItemRead(labelPath: [
                AXLocalePolicy.editMenuBar, AXLocalePolicy.moveMenuItem, AXLocalePolicy.toFocusedTrackMenuItem,
            ], runtime: runtime))
        case .cut, .copy, .paste, .delete, .selectAll:
            return AXLogicProElements.menuItem(identifier: self == .selectAll ? "selectAll:" : rawValue + ":",
                                               inMenuBar: AXLocalePolicy.editMenuBar, runtime: runtime)
        }
    }

    /// Whether `after` is `before` with exactly this command's effect. A copy changes no region; its
    /// caller reads the clipboard.
    func landed(before: RegionScene, after: RegionScene, on track: Int? = nil) -> Bool {
        let gone = RegionScene.subtract(after.regions, from: before.regions)
        let new = RegionScene.subtract(before.regions, from: after.regions)
        switch self {
        case .copy: return gone.isEmpty && new.isEmpty
        case .cut, .delete: return new.isEmpty && gone.sorted() == before.selected.sorted()
        case .paste: return gone.isEmpty && !new.isEmpty
        case .duplicate: return gone.isEmpty && !new.isEmpty && new.map(\.track).sorted() == before.selected.map(\.track).sorted()
        case .moveToFocusedTrack:   // the same region, with the same bars, on one other track
            return gone == before.selected && gone.count == 1 && new.count == 1 && new[0].track == track
                && new[0].name == gone[0].name && new[0].help == gone[0].help
        case .selectAll: return gone.isEmpty && new.isEmpty && after.selected.count == after.regions.count
        case .split:
            return !gone.isEmpty && RegionScene.subtract(before.selected, from: gone).isEmpty
                && new.map(\.track).sorted() == (gone + gone).map(\.track).sorted()
        case .join:
            return gone.sorted() == before.selected.sorted() && !new.isEmpty && new.count < gone.count
                && Set(new.map(\.track)).isSubset(of: Set(gone.map(\.track)))
        }
    }
}

/// Every region of a completely read arrangement, scrolled into view or not, and which of them are selected.
struct RegionScene: Sendable {
    /// Logic's own words for the region: its name, and the help text with its exact start and end.
    struct Region: Hashable, Comparable, Sendable {
        let track: Int, name: String, help: String
        static func < (a: Self, b: Self) -> Bool { (a.track, a.help, a.name) < (b.track, b.help, b.name) }
    }
    let regions: [Region]
    let selected: [Region]

    /// `minuend` without one occurrence of each member of `other`.
    static func subtract(_ other: [Region], from minuend: [Region]) -> [Region] {
        var left = Dictionary(other.map { ($0, 1) }, uniquingKeysWith: +)
        return minuend.filter { region in
            guard let count = left[region], count > 0 else { return true }
            left[region] = count - 1
            return false
        }
    }

    init(regions: [Region], selected: [Region]) { self.regions = regions; self.selected = selected }

    /// Nil unless the whole arrangement and every selection flag read.
    init?(_ runtime: AXLogicProElements.Runtime) {
        guard case .success(let read) = AccessibilityChannel.enumerateRegionItems(
            runtime: runtime, requiringCompleteTraversal: true, keepingOutOfView: true), read.readsWholeTree, !read.rowsUnresolved else { return nil }
        var regions: [Region] = [], selected: [Region] = []
        for entry in read.regions {
            guard entry.info.trackIndex >= 0, let help = entry.info.rawHelp,
                  let flag = AccessibilityChannel.regionSelectionFlag(entry.item, runtime: runtime.ax) else { return nil }
            let region = Region(track: entry.info.trackIndex, name: entry.info.name, help: help)
            regions.append(region)
            if flag { selected.append(region) }
        }
        self.init(regions: regions, selected: selected)
    }
}

extension AccessibilityChannel {
    struct RegionClipboard: Sendable {
        private let stored = OSAllocatedUnfairLock<(count: Int, regions: [RegionScene.Region])?>(initialState: nil)

        func remember(_ regions: [RegionScene.Region], count: Int) {
            stored.withLock { $0 = (count, regions) }
        }

        func regions(at count: Int) -> [RegionScene.Region]? {
            stored.withLock { $0?.count == count ? $0?.regions : nil }
        }
    }

    struct RegionSpan: Equatable {
        let start: [Int]
        let end: [Int]
    }

    static func regionSpan(fromHelp help: String) -> RegionSpan? {
        let bars = parseRegionBars(from: help)
        guard bars.0 > 0, bars.1 >= bars.0 else { return nil }
        let numbers = help.matches(of: /[0-9]+/)
        let units = [AXLocalePolicy.chordBar, AXLocalePolicy.chordBeat,
                     AXLocalePolicy.chordDivision, AXLocalePolicy.chordTick]
        var index = 0
        func position(_ bar: Int) -> [Int]? {
            var parts = [1, 1, 1, 1]
            for (i, unit) in units.enumerated() {
                if index == numbers.count { break }
                let number = numbers[index]
                let at = number.range.lowerBound
                if i > 0 && AXLocalePolicy.chordBar.matches(help, at: at) { break }
                guard unit.matches(help, at: at), let value = Int(number.output), value > 0 else { return nil }
                parts[i] = value
                index += 1
            }
            return parts[0] == bar ? parts : nil
        }
        guard let start = position(bars.0), index < numbers.count, let end = position(bars.1),
              index == numbers.count, start.lexicographicallyPrecedes(end) else { return nil }
        return RegionSpan(start: start, end: end)
    }

    private static func editPlayhead(_ runtime: AXLogicProElements.Runtime) -> [Int]? {
        let sliders = AXLogicProElements.playheadPositionSliders(runtime: runtime)
        let labels = [AXLocalePolicy.barSliderLabel, AXLocalePolicy.beatSliderLabel,
                      AXLocalePolicy.subdivisionSliderLabel, AXLocalePolicy.tickSliderLabel]
        guard (2...4).contains(sliders.count) else { return nil }
        var parts: [Int] = []
        for (slider, label) in zip(sliders, labels) {
            guard label.matches(AXHelpers.getDescription(slider, runtime: runtime.ax), mode: .exactStrict),
                  let raw = AXValueExtractors.extractSliderValue(slider, runtime: runtime.ax),
                  let value = Int(exactly: raw), value > 0 else { return nil }
            parts.append(value)
        }
        return parts
    }

    /// The region counts and tracks have already passed landed(). Compare positions at the
    /// precision Logic exposes. Never assume a meter or a number of ticks per division.
    private static func placementFailure(
        _ command: RegionEditCommand, before: RegionScene, after: RegionScene,
        playhead: [Int]?, selectedTracks: [Int]?, copied: [RegionScene.Region]?, extras: inout [String: Any]
    ) -> HonestContract.UncertainReason? {
        typealias Located = (region: RegionScene.Region, span: RegionSpan)
        func locate(_ regions: [RegionScene.Region]) -> [Located]? {
            var result: [Located] = []
            for region in regions {
                guard let span = regionSpan(fromHelp: region.help) else { return nil }
                result.append((region, span))
            }
            return result
        }
        func text(_ parts: [Int]) -> String { parts.map(String.init).joined(separator: ".") }
        func distance(_ a: [Int], _ b: [Int]) -> [Int] { zip(a, b).map { $0 - $1 } }
        // The help supplies no meter map or division size. Opposing differences
        // can be a carry across a beat or bar, not proof of a wrong length.
        func lengthFailure(_ old: RegionSpan, _ new: RegionSpan) -> HonestContract.UncertainReason? {
            let a = distance(old.end, old.start), b = distance(new.end, new.start)
            if a == b { return nil }
            let pairs = zip(a, b)
            return pairs.contains(where: { $0 < $1 }) && pairs.contains(where: { $0 > $1 })
                ? .readbackUnavailable : .readbackMismatch
        }
        // Bars can be counted without the meter only between places at the same beat, division and tick.
        func sameBeat(_ a: [Int], _ b: [Int]) -> Bool { a.dropFirst().elementsEqual(b.dropFirst()) }
        if let playhead { extras["playhead"] = text(playhead) }
        guard var added = locate(RegionScene.subtract(before.regions, from: after.regions)),
              let earliest = added.map({ $0.span.start }).min(by: { $0.lexicographicallyPrecedes($1) })
        else { return .readbackUnavailable }
        extras["new_regions"] = added.map { entry -> [String: Any] in
            ["track": entry.region.track, "start": text(entry.span.start), "end": text(entry.span.end)]
        }
        switch command {
        case .paste:
            guard let playhead else { return .readbackUnavailable }
            guard earliest.starts(with: playhead) else { return .readbackMismatch }
            guard let copied else { return nil }
            guard copied.count == added.count else { return .readbackMismatch }
            guard let originals = locate(copied),
                  let origin = originals.map({ $0.span.start }).min(by: { $0.lexicographicallyPrecedes($1) }),
                  originals.count == 1 || sameBeat(origin, earliest)
            else { return .readbackUnavailable }
            // Measured on 13.0.1 (2026-12-29): regions of one track go to the selected track, regions of several
            // tracks go to the tracks they were copied from, whatever is selected.
            var target: Int?
            if Set(copied.map(\.track)).count == 1 {
                guard let selectedTracks, selectedTracks.count == 1 else { return .readbackUnavailable }
                target = selectedTracks[0]
            }
            if originals.count == 1, let old = originals.first, let new = added.first {
                guard new.region.track == target, old.region.name == new.region.name else { return .readbackMismatch }
                return lengthFailure(old.span, new.span)
            }
            for old in originals {
                guard let i = added.firstIndex(where: { new in
                    (target ?? old.region.track) == new.region.track && old.region.name == new.region.name
                        && distance(old.span.start, origin) == distance(new.span.start, earliest)
                        && distance(old.span.end, origin) == distance(new.span.end, earliest)
                }) else { return .readbackMismatch }
                added.remove(at: i)
            }
        case .duplicate:
            // Measured on 13.0.1 (2026-12-29): every copy moves by the length of the whole selection.
            guard let originals = locate(before.selected),
                  let start = originals.map({ $0.span.start }).min(by: { $0.lexicographicallyPrecedes($1) }),
                  let end = originals.map({ $0.span.end }).max(by: { $0.lexicographicallyPrecedes($1) }),
                  originals.count == 1 || sameBeat(start, end) else { return .readbackUnavailable }
            if originals.count == 1, let old = originals.first, let new = added.first {
                guard new.span.start == end else { return .readbackMismatch }
                return lengthFailure(old.span, new.span)
            }
            let shift = distance(end, start)
            for old in originals {
                guard let i = added.firstIndex(where: { new in
                    old.region.track == new.region.track && distance(new.span.start, old.span.start) == shift
                        && distance(new.span.end, new.span.start) == distance(old.span.end, old.span.start)
                }) else { return .readbackMismatch }
                added.remove(at: i)
            }
        case .join:
            guard let originals = locate(before.selected),
                  let start = originals.map({ $0.span.start }).min(by: { $0.lexicographicallyPrecedes($1) }),
                  let end = originals.map({ $0.span.end }).max(by: { $0.lexicographicallyPrecedes($1) })
            else { return .readbackUnavailable }
            guard added.count == 1, added[0].span == RegionSpan(start: start, end: end) else { return .readbackMismatch }
        case .split:
            guard let playhead, let gone = locate(RegionScene.subtract(after.regions, from: before.regions))
            else { return .readbackUnavailable }
            guard let selected = locate(before.selected) else { return .readbackUnavailable }
            var splitPosition: [Int]?
            for old in gone {
                guard let left = added.firstIndex(where: {
                    $0.region.track == old.region.track && $0.span.start == old.span.start && $0.span.end.starts(with: playhead)
                }) else { return .readbackMismatch }
                let cut = added.remove(at: left).span.end
                if let splitPosition, splitPosition != cut { return .readbackMismatch }
                splitPosition = cut
                guard let right = added.firstIndex(where: {
                    $0.region.track == old.region.track && $0.span.start == cut && $0.span.end == old.span.end
                }) else { return .readbackMismatch }
                added.remove(at: right)
            }
            guard let cut = splitPosition else { return .readbackUnavailable }
            let crossing = selected.filter {
                $0.span.start.lexicographicallyPrecedes(cut) && cut.lexicographicallyPrecedes($0.span.end)
            }
            guard crossing.map(\.region).sorted() == gone.map(\.region).sorted() else { return .readbackMismatch }
        default: break
        }
        return nil
    }
}

/// One region that goes to one track: both named by the caller, both proved right before the press.
struct RegionMove {
    let from: Int, region: String, to: Int, track: String

    init(from: Int, region: String, to: Int, track: String) { self.from = from; self.region = region; self.to = to; self.track = track }

    init?(_ params: [String: String]) {
        guard let from = params["from_track"].flatMap(Int.init), let region = params["region"],
              let to = params["to_track"].flatMap(Int.init), let track = params["to_track_name"] else { return nil }
        self.init(from: from, region: region, to: to, track: track)
    }

    /// Makes the region the only selected one. AXSelected toggles a region (measured), so only one that reads
    /// the wrong way is written; the caller reads the outcome.
    func selectRegion(_ runtime: AXLogicProElements.Runtime) {
        guard case .success(let read) = AccessibilityChannel.enumerateRegionItems(
            runtime: runtime, requiringCompleteTraversal: true, keepingOutOfView: true) else { return }
        for entry in read.regions {
            let wanted = entry.info.trackIndex == from && entry.info.name == region
            if AccessibilityChannel.regionSelectionFlag(entry.item, runtime: runtime.ax) == !wanted {
                _ = AXHelpers.setAttribute(entry.item, kAXSelectedAttribute as String, kCFBooleanTrue, runtime: runtime.ax)
            }
        }
    }

    /// Why the menu item would not move this region to this track, or nil.
    func refusal(_ scene: RegionScene, in window: AXUIElement, _ runtime: AXLogicProElements.Runtime) -> (HonestContract.FailureError, String)? {
        guard scene.selected.count == 1, scene.selected[0].track == from, scene.selected[0].name == region else {
            return (.selectionNotExclusive, "\"\(region)\" on track \(from) could not be made the only selected region")
        }
        guard let tracks = TrackRows(in: window, runtime: runtime) else {
            return (.readbackUnavailable, "the track names and the selection could not be read")
        }
        if let refusal = tracks.refusal(for: track, at: to) { return refusal }
        // Moving a region onto another at the same bars left one region: the old one was gone (measured on 13.0).
        let moved = AccessibilityChannel.parseRegionBars(from: scene.selected[0].help)
        let free = scene.regions.allSatisfy { other in
            guard other.track == to else { return true }
            let there = AccessibilityChannel.parseRegionBars(from: other.help)
            return moved.0 > 0 && there.0 > 0 && (there.0 > moved.1 || moved.0 > there.1)
        }
        return free ? nil : (.unsupportedState, "\"\(track)\" already has a region at or next to those bars, and Logic would delete or cut it")
    }
}

extension AccessibilityChannel {
    enum DuplicateScope: String, CaseIterable, Sendable {
        case selection
        case allRegions = "all_regions"
    }

    /// Looks at once, then every 50 ms for up to `seconds`. A slow miss still gets a final look.
    static func waitForEffect(
        _ seconds: Double, isolation: isolated (any Actor)? = #isolation, _ check: () -> Bool
    ) async -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        var last = seconds <= 0
        while !check() {
            guard !last, !AXHelpers.controlLookupStopped else { return false }
            if ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(50)) }
            guard !AXHelpers.controlLookupStopped else { return false }
            last = ContinuousClock.now >= end
        }
        return true
    }

    /// Whether Logic shows the menu item enabled; nil when that does not read. A closed menu can show an item
    /// disabled that would work, so false is reported and decides nothing: a press meant to find out would be
    /// the command itself. Hence the one press comes after the read that proves what it acts on.
    static func menuItemShownEnabled(_ item: AXUIElement, runtime: AXLogicProElements.Runtime) -> Bool? {
        AXHelpers.getAttribute(item, kAXEnabledAttribute as String, runtime: runtime.ax)
    }

    private static func focusedElement(_ runtime: AXLogicProElements.Runtime) -> Result<AXUIElement?, AXHelpers.AXStatusError> {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else { return .success(nil) }
        return AXHelpers.getAttributeResult(app, kAXFocusedUIElementAttribute as String, runtime: runtime.ax)
    }

    /// The focused element reads -25200 twice, 100 ms apart. See `textEditorFocusedRefusal`.
    static func tracksAreaHoldsTheFocusUnnamed(_ runtime: AXLogicProElements.Runtime) -> Bool {
        func unnamed() -> Bool {
            if case .failure(let error) = focusedElement(runtime) { error.raw == AXError.failure.rawValue } else { false }
        }
        guard unnamed() else { return false }
        usleep(100_000)
        return unnamed()
    }

    /// Gives the Tracks area the focus as a group and returns the group once Logic names it as focused.
    ///
    /// Measured on 13.0: AXFocused on the content group or on a region does nothing while the Mixer has the
    /// focus, and on the scroll area it leaves nothing to read when no region is selected. On the group above
    /// the scroll area it takes from anywhere, reads back at once, stays there over Cut, Delete, Paste and
    /// Undo, and every Edit command here acted with it.
    static func focusTracksArea(_ runtime: AXLogicProElements.Runtime, fromNoFocus: Bool = false) -> AXUIElement? {
        guard let window = AXLogicProElements.mainWindow(runtime: runtime),
              let group = tracksAreaGroup(runtime, in: window) else { return nil }
        if fromNoFocus {
            guard let app = AXLogicProElements.appRoot(runtime: runtime),
                  case .absent = projectFocus(app, runtime: runtime, target: window) else { return nil }
        }
        _ = AXHelpers.setAttribute(group, kAXFocusedAttribute as String, kCFBooleanTrue, runtime: runtime.ax)
        for attempt in 0..<20 {
            if tracksAreaHasFocus(group, runtime) { return group }
            if attempt < 19 { usleep(50_000) }
        }
        return nil
    }

    private static func tracksAreaGroup(_ runtime: AXLogicProElements.Runtime, in held: AXUIElement? = nil) -> AXUIElement? {
        guard let window = held ?? AXLogicProElements.mainWindow(runtime: runtime),
              case .success(let content) = trackContent(in: window, runtime: runtime) else { return nil }
        var above: AXUIElement? = AXHelpers.getAttribute(content, kAXParentAttribute as String, runtime: runtime.ax)
        for _ in 0..<6 {
            guard let element = above, AXHelpers.getRole(element, runtime: runtime.ax) != kAXGroupRole as String else { break }
            above = AXHelpers.getAttribute(element, kAXParentAttribute as String, runtime: runtime.ax)
        }
        guard let group = above, AXHelpers.getRole(group, runtime: runtime.ax) == kAXGroupRole as String else { return nil }
        return group
    }

    /// Whether the element is the Tracks area's group or lies inside it, like a region or the content group.
    static func isInTracksArea(_ element: AXUIElement, _ runtime: AXLogicProElements.Runtime) -> Bool {
        guard let group = tracksAreaGroup(runtime) else { return false }
        var above: AXUIElement? = element
        for _ in 0..<8 {
            guard let current = above else { return false }
            if CFEqual(current, group) { return true }
            above = AXHelpers.getAttribute(current, kAXParentAttribute as String, runtime: runtime.ax)
        }
        return false
    }

    private static func tracksAreaHasFocus(_ group: AXUIElement, _ runtime: AXLogicProElements.Runtime) -> Bool {
        if case .success(let focus?) = focusedElement(runtime) { CFEqual(focus, group) } else { false }
    }

    /// Opens the item's top menu and closes it again, so that Logic brings the marks of its items up to date.
    static func refreshMenu(of item: AXUIElement, _ runtime: AXLogicProElements.Runtime) async -> Bool {
        var menu = item, title = item
        for _ in 0..<6 where AXHelpers.getRole(title, runtime: runtime.ax) != kAXMenuBarItemRole as String {
            guard let above: AXUIElement = AXHelpers.getAttribute(title, kAXParentAttribute as String, runtime: runtime.ax) else { return true }
            menu = title; title = above
        }
        guard AXHelpers.getRole(title, runtime: runtime.ax) == kAXMenuBarItemRole as String else { return true }
        func open() -> Bool { AXHelpers.getAttribute(title, kAXSelectedAttribute as String, runtime: runtime.ax) == true }
        _ = AXHelpers.performAction(title, kAXPressAction as String, runtime: runtime.ax)
        _ = await waitForEffect(1) { open() }
        _ = AXHelpers.performAction(menu, kAXCancelAction as String, runtime: runtime.ax)
        return await waitForEffect(1) { !open() }
    }

    static func runRegionEdit(
        _ command: RegionEditCommand,
        move: RegionMove? = nil,
        runtime: AXLogicProElements.Runtime = .production,
        processRuntime: ProcessUtils.Runtime = .production,
        regionClipboard: RegionClipboard = RegionClipboard(),
        clipboardChanges: @Sendable () -> Int = { NSPasteboard.general.changeCount },
        seconds: Double = 3
    ) async -> ChannelResult {
        let operation = "edit.\(command.rawValue)"
        func refuse(_ error: HonestContract.FailureError, _ hint: String, _ extras: [String: Any] = [:]) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: "\(operation) sent nothing: \(hint)",
                extras: ["operation": operation, "write_attempted": false].merging(extras) { _, new in new }))
        }
        if let refusal = textEditorFocusedRefusal(runtime: runtime, operation: operation, sendsNoKey: true) {
            return refuse(refusal.error, refusal.hint, refusal.extras)
        }
        guard !AXLogicProElements.dialogPresent(runtime: runtime) else {
            return refuse(.unsupportedState, "a dialog is open in Logic")
        }
        guard await acquireLogicFrontmost(processRuntime: processRuntime) else {
            return refuse(.logicNotFrontmost, "Edit commands act only with Logic in front, and it could not be brought there")
        }
        // The Edit menu acts on the pane with the focus, so the Tracks area gets it and must report it.
        let mainWindow = AXLogicProElements.mainWindow(runtime: runtime)
        if let mainWindow { _ = AXHelpers.performAction(mainWindow, kAXRaiseAction as String, runtime: runtime.ax) }
        guard let window = mainWindow, let tracksArea = focusTracksArea(runtime) else {
            return refuse(.elementNotFound, "the Tracks area could not be given the focus")
        }
        guard let item = command.menuItem(runtime) else {
            return refuse(.elementNotFound, "its item in Logic's Edit menu was not found")
        }
        move?.selectRegion(runtime)
        // Join read disabled right after Select All, and the press then only refreshed the menu (measured on
        // 13.0). Opening the menu does that without pressing the item.
        if menuItemShownEnabled(item, runtime: runtime) == false, await !refreshMenu(of: item, runtime) {
            return refuse(.unsupportedState, "Logic's Edit menu stayed open")
        }
        guard let shownEnabled = menuItemShownEnabled(item, runtime: runtime) else {
            return refuse(.readbackUnavailable, "whether Logic offers the menu item could not be read")
        }
        guard let before = RegionScene(runtime) else {
            return refuse(.readbackUnavailable, "the regions and their selection could not be read completely. "
                + "A folded track stack hides its regions: expand it")
        }
        guard before.selected.count >= command.selectionNeeded else {
            return refuse(.elementNotFound, command.selectionNeeded > 1 ? "it needs at least two selected regions" : "no region is selected",
                          ["regions_before": before.regions.count, "selected_before": before.selected.count])
        }
        if let (error, hint) = move?.refusal(before, in: window, runtime) { return refuse(error, hint) }
        let playhead = command == .paste || command == .split ? editPlayhead(runtime) : nil
        let selectedTracks = command == .paste ? AXLogicProElements.selectedTrackIndices(runtime: runtime) : nil
        // Reading every region takes time, and the menu item acts on the pane that has the focus now.
        guard tracksAreaHasFocus(tracksArea, runtime) else {
            return refuse(.unsupportedState, "the focus left the Tracks area while the regions were read")
        }
        guard OperationTraceContext.claimDeadlineEffect("edit_command", rejectTaskCancellationWithoutContext: true) else {
            return refuse(.cancelled, "the request ended before the menu item was pressed")
        }
        let clipboard = clipboardChanges()
        let pressReturned = AXHelpers.performAction(item, kAXPressAction as String, runtime: runtime.ax)
        var after: RegionScene?
        var copyCount = clipboard
        let landed = await waitForEffect(seconds) {
            after = RegionScene(runtime)
            if command == .copy { copyCount = clipboardChanges() }
            return after.map { command.landed(before: before, after: $0, on: move?.to) } == true
                && (command != .copy || copyCount != clipboard)
        }
        var extras: [String: Any] = [
            "operation": operation, "via": "edit_menu_item", "write_attempted": true, "press_returned": pressReturned,
            "menu_item_shown_enabled": shownEnabled,
            "selected_before": before.selected.count, "regions_before": before.regions.count,
            "regions_after": after?.regions.count ?? NSNull(), "selected_after": after?.selected.count ?? NSNull(),
            "verify_source": command == .copy ? "clipboard_change_count" : "arrange_regions",
        ]
        if landed, let after {
            if command == .copy { regionClipboard.remember(before.selected, count: copyCount) }
            if [.paste, .split, .join, .duplicate].contains(command) {
                if let reason = placementFailure(command, before: before, after: after, playhead: playhead, selectedTracks: selectedTracks,
                    copied: regionClipboard.regions(at: clipboard), extras: &extras) {
                    extras["safe_to_retry"] = false
                    return .success(HonestContract.encodeStateB(reason: reason, extras: extras))
                }
                extras["placement"] = "verified"
            }
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        return .success(HonestContract.encodeStateB(
            reason: after == nil ? .readbackUnavailable : .readbackMismatch,
            extras: extras.merging(["dialog_open": AXLogicProElements.dialogPresent(runtime: runtime), "safe_to_retry": false]) { _, new in new }))
    }

    /// Logic's Play and Record switches, found once and read again as often as needed.
    private struct TransportSwitches {
        let play: AXUIElement?, record: AXUIElement?

        init(_ runtime: AXLogicProElements.Runtime) {
            let boxes = AXLogicProElements.getControlBar(runtime: runtime).map { AXLogicProElements.controlBarCheckboxes(in: $0, runtime: runtime) } ?? []
            play = AXLogicProElements.findControlBarCheckbox(among: boxes, matching: AXLocalePolicy.transportPlayControl, runtime: runtime)
            record = AXLogicProElements.findControlBarCheckbox(among: boxes, matching: AXLocalePolicy.transportRecordControl, runtime: runtime)
        }

        /// Both read, and neither is on.
        func stopped(_ runtime: AXLogicProElements.Runtime) -> Bool {
            [play, record].allSatisfy { box in
                box.flatMap { AXHelpers.getAttribute($0, kAXValueAttribute as String, runtime: runtime.ax) as NSNumber? }?.doubleValue == 0
            }
        }
    }

    /// What Undo and Redo are judged by: the track names, and, only while the transport stands, the
    /// tracks' controls, the Mixer strips when the Mixer is shown, and the regions when all of them read.
    /// Automation moves faders, knobs and switches while Logic plays, and a recording makes regions, so a
    /// difference in those then is no evidence of the press.
    private struct ProjectScene {
        let names: [String]?, tracks: String?, strips: String?, regions: RegionScene?
        let stood: Bool

        init(_ runtime: AXLogicProElements.Runtime, _ transport: TransportSwitches) {
            let stoodBefore = transport.stopped(runtime)
            func text<T: Encodable>(_ value: T?) -> String? {
                let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
                return value.flatMap { try? encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) }
            }
            let states = AccessibilityChannel.defaultGetTrackStates(runtime: runtime)
            names = states?.map(\.name)
            tracks = text(states?.map { track in
                var track = track; track.isSelected = false; return track
            })
            strips = text(AccessibilityChannel.defaultGetMixerStates(runtime: runtime, stoppingWhen: { false }).states)
            regions = RegionScene(runtime)
            stood = stoodBefore && transport.stopped(runtime)
        }

        /// The parts that read both times and differ. A part that did not read proves nothing.
        func changes(since old: Self) -> [String] {
            func differ<T: Equatable>(_ a: T?, _ b: T?) -> Bool { a != nil && b != nil && a != b }
            guard stood && old.stood else { return differ(names, old.names) ? ["track_names"] : [] }
            return [("tracks", differ(tracks, old.tracks)), ("mixer_strips", differ(strips, old.strips)),
                    ("regions", differ(regions?.regions.sorted(), old.regions?.regions.sorted()))].filter(\.1).map(\.0)
        }
    }

    /// Presses the one Cancel button of the one dialog that is open, and waits until it is gone.
    private static func cancelDialog(_ runtime: AXLogicProElements.Runtime) async -> Bool {
        guard let app = AXLogicProElements.appRoot(runtime: runtime),
              let windows: [AXUIElement] = AXHelpers.getAttribute(app, kAXWindowsAttribute as String, runtime: runtime.ax) else { return false }
        let dialogs = windows.filter { AXHelpers.getAttribute($0, kAXSubroleAttribute as String, runtime: runtime.ax) == kAXDialogSubrole as String }
        guard dialogs.count == 1 else { return false }
        let cancels = AXHelpers.findAllDescendants(of: dialogs[0], role: kAXButtonRole as String, maxDepth: 6, runtime: runtime.ax)
            .filter { AXLocalePolicy.elementMatches($0, AXLocalePolicy.cancelButton, runtime: runtime.ax) }
        guard cancels.count == 1 else { return false }
        _ = AXHelpers.performAction(cancels[0], kAXPressAction as String, runtime: runtime.ax)
        return await waitForEffect(1) { !AXLogicProElements.dialogPresent(runtime: runtime) }
    }

    /// Edit > Undo or Redo, once. The title of the closed menu names an older step at times (measured), so
    /// it is no evidence: the project's own state is.
    static func runUndo(redo: Bool, runtime: AXLogicProElements.Runtime = .production, seconds: Double = 2) async -> ChannelResult {
        let operation = redo ? "edit.redo" : "edit.undo"
        func refuse(_ error: HonestContract.FailureError, _ hint: String, _ extras: [String: Any] = [:]) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: "\(operation) sent nothing: \(hint)",
                extras: ["operation": operation, "write_attempted": false].merging(extras) { _, new in new }))
        }
        if let refusal = textEditorFocusedRefusal(runtime: runtime, operation: operation, sendsNoKey: true) {
            return refuse(refusal.error, refusal.hint, refusal.extras)
        }
        guard !AXLogicProElements.dialogPresent(runtime: runtime) else {
            return refuse(.unsupportedState, "a dialog is open in Logic")
        }
        guard let item = AXLogicProElements.menuItem(
            identifier: redo ? "redo:" : "undo:", inMenuBar: AXLocalePolicy.editMenuBar, runtime: runtime) else {
            return refuse(.elementNotFound, "its item in Logic's Edit menu was not found")
        }
        // Right after an Undo the closed menu showed Redo disabled, and the press then only refreshed the menu
        // (measured on 13.0). Opening the menu does that without pressing the item.
        if menuItemShownEnabled(item, runtime: runtime) == false, await !refreshMenu(of: item, runtime) {
            return refuse(.unsupportedState, "Logic's Edit menu stayed open")
        }
        guard let shownEnabled = menuItemShownEnabled(item, runtime: runtime) else {
            return refuse(.readbackUnavailable, "whether Logic offers the menu item could not be read")
        }
        let transport = TransportSwitches(runtime)
        let before = ProjectScene(runtime, transport)
        guard OperationTraceContext.claimDeadlineEffect("edit_command", rejectTaskCancellationWithoutContext: true) else {
            return refuse(.cancelled, "the request ended before the menu item was pressed")
        }
        let pressReturned = AXHelpers.performAction(item, kAXPressAction as String, runtime: runtime.ax)
        var changes: [String] = [], stood = before.stood, asked = false
        let landed = await waitForEffect(seconds) {
            asked = AXLogicProElements.dialogPresent(runtime: runtime)
            if asked { return true }
            let after = ProjectScene(runtime, transport)
            changes = after.changes(since: before)
            stood = before.stood && after.stood
            return !changes.isEmpty
        }
        // With nothing left to undo since the project was opened, Logic asks whether to undo work from before
        // that (measured on 13.0). The caller did not ask for that, and the open question blocks Logic.
        if asked, await cancelDialog(runtime) {
            return .error(HonestContract.encodeStateC(
                error: .unsupportedState,
                hint: "\(operation): there was nothing to undo since the project was opened. Logic asked whether to take back "
                    + "work from before that, and the question was answered with Cancel; nothing changed",
                extras: ["operation": operation, "write_attempted": true, "press_returned": pressReturned, "dialog_cancelled": true, "safe_to_retry": false]))
        }
        let extras: [String: Any] = [
            "operation": operation, "via": "edit_menu_item", "write_attempted": true, "press_returned": pressReturned,
            "menu_item_shown_enabled": shownEnabled, "dialog_open": asked,
            "verify_source": stood ? "tracks_mixer_regions" : "track_names", "changed": changes, "transport_stopped": stood,
        ]
        if landed, !asked { return .success(HonestContract.encodeStateA(extras: extras)) }
        return .success(HonestContract.encodeStateB(reason: .noopUnobservable, extras: extras.merging([
            "safe_to_retry": false,
            "note": stood ? "nothing changed in the tracks, the Mixer strips or the regions; the step may have been outside them"
                : "only the track names were compared, because the transport was not read as stopped: playing "
                    + "and recording change faders, switches and regions on their own",
        ]) { _, new in new }))
    }
}
