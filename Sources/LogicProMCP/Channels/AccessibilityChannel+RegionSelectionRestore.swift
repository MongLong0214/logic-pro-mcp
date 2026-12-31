import ApplicationServices
import Foundation

// Logic's own Navigate > Create Marker makes the new marker the selection, and that clears the
// Arrange region selection. Measured on Logic 13 (Korean UI) with one MIDI region selected: the
// menu command alone, with the Marker List closed, leaves no region selected; activating Logic,
// and opening and closing the Marker List, each leave it selected. `nav.create_marker` was asked to
// create a marker. The region selection is the user's, and the next region operation acts on it,
// so the operation reads it before the press and writes it back after.
//
// An AXSelected write on an Arrange region TOGGLES it (measured: writing true to a selected region
// deselected it). So a region is written only when it reads unselected, and only when the
// selection the press left is empty: a different selection cannot be put back by toggles that are
// each justified on their own.

extension AccessibilityChannel {
    /// What the restore did, carried in the reply as `region_selection`.
    enum RegionSelectionRestoreOutcome: String, Sendable, Equatable {
        /// The selection could not be read before the press, so nothing is known to put back and
        /// nothing was written.
        case beforeUnread = "before_unread"
        /// The selection after the press equals the one before it. Nothing was written.
        case unchanged
        /// The prior selection was written back and read back equal.
        case restored
        /// The prior selection is not what the Arrange area reads now.
        case notRestored = "not_restored"
        /// The visible selection reads back equal, but at least one read did not cover the whole
        /// arrangement, so regions outside it are not accounted for.
        case scopeIncomplete = "scope_incomplete"

        /// Two steps of one command. The later one compared with the selection the first had left,
        /// so what the first could not put back stays its outcome.
        func followed(by later: Self) -> Self {
            guard self == .unchanged || self == .restored else { return self }
            return later == .unchanged ? self : later
        }
    }

    /// One read of the Arrange regions and their AXSelected flags.
    struct RegionSelectionReading<Item> {
        let scopeComplete: Bool
        let regions: [(item: Item, info: RegionInfo, selected: Bool)]

        var selectedKeysAreUnique: Bool {
            let counts = Dictionary(grouping: regions) { RegionSelectionKey($0.info) }
            return regions.allSatisfy { !$0.selected || counts[RegionSelectionKey($0.info)]?.count == 1 }
        }
    }

    /// The identity a region is matched by across two reads. AX elements are not reused across a
    /// redraw, so the element read before the press is not trusted after it.
    struct RegionSelectionKey: Hashable, Comparable {
        let name: String
        let trackIndex: Int
        let startBar: Int
        let endBar: Int
        let kind: String

        init(_ info: RegionInfo) {
            name = AXLocalePolicy.regionNameWithoutMute(info.name)
            trackIndex = info.trackIndex
            startBar = info.startBar
            endBar = info.endBar
            kind = info.kind
        }

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.trackIndex, lhs.startBar, lhs.endBar, lhs.name, lhs.kind)
                < (rhs.trackIndex, rhs.startBar, rhs.endBar, rhs.name, rhs.kind)
        }
    }

    /// Put back the region selection `before` read, verifying it by a fresh read.
    ///
    /// Every target is resolved before any write: a selected identity that does not match exactly
    /// one unselected region now is refused with nothing written, because a partial restore cannot
    /// be told apart from the selection the user had.
    static func restoreRegionSelection<Item>(
        before: RegionSelectionReading<Item>?,
        read: () -> RegionSelectionReading<Item>?,
        select: (Item) -> Bool,
        settle: () -> Void
    ) -> RegionSelectionRestoreOutcome {
        guard let before else { return .beforeUnread }
        func keys(_ reading: RegionSelectionReading<Item>) -> [RegionSelectionKey] {
            reading.regions.filter(\.selected).map { RegionSelectionKey($0.info) }.sorted()
        }
        func verdict(_ after: RegionSelectionReading<Item>, wrote: Bool) -> RegionSelectionRestoreOutcome {
            guard keys(after) == keys(before) else { return .notRestored }
            guard before.scopeComplete, after.scopeComplete else { return .scopeIncomplete }
            return wrote ? .restored : .unchanged
        }
        guard let now = read() else { return .notRestored }
        let wanted = keys(before)
        if keys(now) == wanted { return verdict(now, wrote: false) }
        guard keys(now).isEmpty else { return .notRestored }

        var targets: [Item] = []
        for key in Set(wanted) {
            let candidates = now.regions.filter { RegionSelectionKey($0.info) == key }
            guard candidates.count == wanted.filter({ $0 == key }).count,
                  candidates.allSatisfy({ !$0.selected }) else { return .notRestored }
            targets.append(contentsOf: candidates.map(\.item))
        }
        for target in targets { _ = select(target) }
        settle()
        guard let after = read() else { return .notRestored }
        return verdict(after, wrote: true)
    }

    // A track loan can leave a subset selected, or add regions. Resolve the
    // entire difference before touching anything. A matching slot or name
    // alone cannot distinguish a replacement from the retained region.
    static func repairBorrowedRegions<Item>(
        before: RegionSelectionReading<Item>, read: () -> RegionSelectionReading<Item>?,
        same: (Item, Item) -> Bool, selected: (Item) -> Bool?, toggle: (Item, Int, Bool) -> Void,
        settle: () -> Void
    ) -> Bool {
        // Selecting a track can also select its regions. With none selected before, the retained
        // elements' own flags show that without another tree walk.
        if before.regions.allSatisfy({ !$0.selected && selected($0.item) == false }) { return true }
        guard before.scopeComplete else { return false }
        guard let now = read(), now.scopeComplete else { return false }
        let old = Dictionary(grouping: before.regions) { RegionSelectionKey($0.info) }
        let live = Dictionary(grouping: now.regions) { RegionSelectionKey($0.info) }
        var targets: [(item: Item, track: Int, wanted: Bool)] = []
        let wanted = before.regions.filter { $0.selected }.map { RegionSelectionKey($0.info) }
        let observed = now.regions.filter { $0.selected }.map { RegionSelectionKey($0.info) }
        for key in Set(wanted + observed).sorted() {
            let a = old[key] ?? [], b = live[key] ?? []
            guard key.trackIndex >= 0, !key.name.isEmpty, key.startBar > 0, key.endBar >= key.startBar,
                  a.count == 1, b.count == 1, same(a[0].item, b[0].item),
                  RegionSelectionKey(a[0].info).name.utf8.elementsEqual(RegionSelectionKey(b[0].info).name.utf8) else { return false }
            if a[0].selected != b[0].selected { targets.append((b[0].item, key.trackIndex, a[0].selected)) }
        }
        guard !targets.isEmpty else { return true }
        for target in targets {
            toggle(target.item, target.track, target.wanted)
        }
        settle()
        // Only flag reads on the retained elements, never another tree walk.
        // A later toggle (or a final track inverse) can undo an earlier one.
        return now.regions.allSatisfy { row in
            selected(row.item) == (old[RegionSelectionKey(row.info)]?.first?.selected ?? false)
        }
    }

    /// Value evidence only. Never carry a live region handle across a routed
    /// command, which may rebuild the rail or replace the document.
    struct ObservedRegions: Sendable {
        static func watches(_ operation: String) -> Bool {
            ["track.select", "track.create_audio", "track.create_instrument", "track.create_external_midi",
             "track.create_drummer", "plugin.insert_verified", "plugin.set_param_verified", "mixer.get_input_bus_verified",
             "mixer.set_send_output_verified", "mixer.set_output_verified", "nav.rename_marker",
             "track.set_instrument"].contains(operation)
        }

        let document: String
        let count: Int
        let names: [String]
        let tracks: [Int]

        init?(runtime: AXLogicProElements.Runtime) {
            guard let snapshot = InspectionRegionSelection(runtime: runtime, strict: true) else { return nil }
            self.init(snapshot)
        }

        init?(_ snapshot: InspectionRegionSelection) {
            let reading = snapshot.before
            guard reading.scopeComplete else { return nil }
            document = snapshot.document
            count = reading.regions.count
            let selected = reading.regions.filter { $0.selected }
            names = selected.map { $0.info.name }
            tracks = selected.map { $0.info.trackIndex }
        }

        func reportingChange(to after: Self, in message: String) -> String {
            guard document.utf8.elementsEqual(after.document.utf8),
                  names != after.names || tracks != after.tracks || count != after.count else { return message }
            let evidence: [String: Any] = [
                "regions_before": count, "regions_after": after.count,
                "selected_names_before": names, "selected_names_after": after.names,
                "selected_tracks_before": tracks, "selected_tracks_after": after.tracks
            ]
            return HonestContract.addExtras(["observed_region_selection": evidence], into: message)
        }
    }

    /// Session inspection probes Mixer selections. Those presses can also
    /// deselect the Arrange region, even after the original track is back.
    struct InspectionRegionSelection {
        let window: AXUIElement
        let document: String
        let before: RegionSelectionReading<AXUIElement>

        init?(runtime: AXLogicProElements.Runtime, strict: Bool = false) {
            guard let window = AXLogicProElements.mainWindow(runtime: runtime),
                  case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime),
                  !document.isEmpty, let before = AccessibilityChannel.regionSelectionReading(runtime: runtime, requireSelectionFlags: strict),
                  strict || before.regions.contains(where: { $0.selected }) else { return nil }
            self.window = window
            self.document = document
            self.before = before
        }

        func current(_ runtime: AXLogicProElements.Runtime) -> Bool {
            guard let now = AXLogicProElements.mainWindow(runtime: runtime), CFEqual(now, window),
                  case .success(.some(let live)) = AXLogicProElements.projectPickerDocumentRead(now, runtime: runtime)
            else { return false }
            return live.utf8.elementsEqual(document.utf8)
        }

        @discardableResult
        func restore(runtime: AXLogicProElements.Runtime, effects: inout SessionPopulationObservation.UIEffects) -> Bool {
            guard effects.navigationPerformed else { return true }
            let result = AccessibilityChannel.restoreRegionSelection(
                before: before, read: { current(runtime) ? AccessibilityChannel.regionSelectionReading(runtime: runtime) : nil },
                select: { current(runtime) && AXHelpers.setAttribute($0, kAXSelectedAttribute, kCFBooleanTrue, runtime: runtime.ax) },
                settle: { usleep(350_000) })
            if result == .notRestored || result == .scopeIncomplete {
                #if FAULT_TEST_SEAM
                Log.info("inspection_region_restore result=\(result.rawValue) before_complete=\(before.scopeComplete) before_count=\(before.regions.count)", subsystem: "ax")
                #endif
                effects.restoration = "not_restored"
                effects.reason = effects.reason ?? "region_selection_not_restored"
            }
            if result == .restored || result == .notRestored { effects.changed.append("region_selection") }
            return result == .restored || result == .unchanged
        }
    }

    /// The production read: the product's region enumeration and each region's AXSelected. An
    /// AXSelected read that fails for any reason other than a definitive absence makes the whole
    /// read unreadable; an unread flag is not "not selected".
    static func regionSelectionReading(
        runtime: AXLogicProElements.Runtime, requireSelectionFlags: Bool = false
    ) -> RegionSelectionReading<AXUIElement>? {
        // Go To Position can scroll every selected region offscreen. Create Marker
        // still clears that selection, so retain those elements on both reads.
        guard case .success(let result) = enumerateRegionItems(
            runtime: runtime, requiringCompleteTraversal: true, keepingOutOfView: true
        ) else { return nil }
        var regions: [(item: AXUIElement, info: RegionInfo, selected: Bool)] = []
        for entry in result.regions {
            let read: Result<NSNumber?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                entry.item, kAXSelectedAttribute, runtime: runtime.ax
            )
            switch read {
            case .success(let flag):
                if requireSelectionFlags && flag?.doubleValue != 0 && flag?.doubleValue != 1 { return nil }
                regions.append((entry.item, entry.info, flag?.boolValue == true))
            case .failure(let error) where error.isDefinitiveAbsence:
                if requireSelectionFlags { return nil }
                regions.append((entry.item, entry.info, false))
            case .failure:
                return nil
            }
        }
        return RegionSelectionReading(scopeComplete: result.readsWholeTree, regions: regions)
    }
}

extension ControlSelection {
    @TaskLocal static var regions: RegionLoan?

    // A command can try several Select rungs. Only the first actual write
    // owns the baseline, even if that read failed or found nothing selected.
    final class RegionLoan: @unchecked Sendable {
        private let lock = NSLock()
        private var attempted = false
        private var runtime: AXLogicProElements.Runtime?
        private var snapshot: AccessibilityChannel.InspectionRegionSelection?

        // Preparation may precede the final write guard. Only capture commits
        // the loan. Even a failed first observation belongs to the entire sweep.
        private func prepareLocked(_ runtime: AXLogicProElements.Runtime) {
            guard self.runtime == nil else { return }
            self.runtime = runtime
            guard AccessibilityChannel.textEditorFocusedRefusal(runtime: runtime) == nil else { return }
            snapshot = .init(runtime: runtime, strict: true)
        }

        func prepare(_ runtime: AXLogicProElements.Runtime) {
            lock.withLock { prepareLocked(runtime) }
        }

        func observe(_ runtime: AXLogicProElements.Runtime) -> AccessibilityChannel.ObservedRegions? {
            lock.withLock {
                prepareLocked(runtime)
                return snapshot.flatMap { AccessibilityChannel.ObservedRegions($0) }
            }
        }

        func capture(_ runtime: AXLogicProElements.Runtime) {
            lock.withLock {
                guard !attempted else { return }
                prepareLocked(runtime)
                attempted = true
            }
        }

        var borrowed: Bool { lock.withLock { attempted } }

        // A retained empty list cannot witness a newly selected region.
        func selectionMatchesStrictRead() -> Bool {
            let (source, saved) = lock.withLock { (runtime, snapshot) }
            guard let source, let saved, saved.before.scopeComplete, saved.current(source),
                  let now = AccessibilityChannel.regionSelectionReading(runtime: source, requireSelectionFlags: true),
                  now.scopeComplete, saved.current(source) else { return false }
            func keys(_ read: AccessibilityChannel.RegionSelectionReading<AXUIElement>) -> [AccessibilityChannel.RegionSelectionKey] {
                read.regions.filter(\.selected).map { AccessibilityChannel.RegionSelectionKey($0.info) }.sorted()
            }
            return keys(saved.before) == keys(now)
        }

        func finish() -> [String: Bool] {
            let (borrowed, source, before) = lock.withLock { (attempted, runtime, snapshot) }
            guard borrowed, let runtime = source else { return [:] }
            guard let saved = before else { return ["region_selection_before_unreadable": true] }
            guard saved.before.scopeComplete else { return ["region_selection_before_unreadable": true] }
            let hadSelection = saved.before.regions.contains { $0.selected }
            var tracksOK = true
            var checkpoint: Snapshot?
            var toggled = Set<Int>()
            let restored = AccessibilityChannel.repairBorrowedRegions(
                before: saved.before, read: {
                    guard saved.current(runtime) else { return nil }
                    return AccessibilityChannel.regionSelectionReading(runtime: runtime, requireSelectionFlags: true)
                }, same: { CFEqual($0, $1) },
                selected: { AXValueExtractors.extractSelectedState($0, runtime: runtime.ax) },
                toggle: { item, track, wanted in
                    if checkpoint == nil {
                        checkpoint = Snapshot(runtime: runtime, rail: Snapshot.Rail(runtime: runtime),
                                              mixer: Mixer.read(runtime), index: track, field: .aux)
                    }
                    guard checkpoint?.rail != nil, saved.current(runtime), runtime.modifiersDown().isEmpty,
                          !AXHelpers.controlLookupStopped,
                          AXValueExtractors.extractSelectedState(item, runtime: runtime.ax) == !wanted else { return }
                    toggled.insert(track)
                    _ = AXHelpers.setAttribute(item, kAXSelectedAttribute, kCFBooleanTrue, runtime: runtime.ax)
                }, settle: {
                    guard let checkpoint else { return }
                    // LB-181 distinguishes focus from membership. No key is used
                    // for repair. If a toggle selected its track, return the proven
                    // shared group last and check the region bits again.
                    usleep(100_000)
                    guard saved.current(runtime), let rail = checkpoint.rail else { tracksOK = false; return }
                    if checkpoint.mixer == nil {
                        tracksOK = rail.current(runtime: runtime) == rail.selected
                    } else if let end = checkpoint.live(), let mixer = checkpoint.mixer {
                        tracksOK = end.rail == checkpoint.tracks && end.mixer == mixer.selected
                        if !tracksOK, end.rail.count == 1, end.rail == end.mixer, toggled.contains(end.rail[0]),
                           checkpoint.tracks == mixer.selected, runtime.modifiersDown().isEmpty,
                           !AXHelpers.controlLookupStopped,
                           AccessibilityChannel.textEditorFocusedRefusal(runtime: runtime) == nil {
                            tracksOK = checkpoint.set(mixer.selected)
                        }
                    } else { tracksOK = false }
                })
            let regionsOK = restored && saved.current(runtime)
            if !hadSelection && regionsOK && tracksOK { return [:] }
            var facts = ["region_selection_restored": regionsOK]
            if !tracksOK || !regionsOK { facts["selection_restored"] = false }
            if !tracksOK { facts["mixer_selection_restored"] = false }
            return facts
        }
    }
}
