import ApplicationServices
import Foundation

/// `region.create` (#1588): one empty MIDI region through Logic's own command, Create MIDI Region in the
/// shortcut menu of a software instrument track.
///
/// Measured on Logic 13.0, ko, 2026-12-23: `AXShowMenu` on the track's lane, an `AXLayoutArea` in the Tracks
/// area, opens the menu after 0.2 s, and `AXPress` on the item makes a region of one bar at the playhead,
/// named after the track and selected. So no pointer and no key is used.
extension AccessibilityChannel {
    /// Reads the playhead while the transport is stopped, with as many parts as Logic shows; nil while it
    /// runs or does not read. `move` says whether Logic took the whole position.
    struct RegionPlayhead: Sendable {
        var position: @Sendable () -> String?
        var move: @Sendable (String) async -> Bool

        static func live(_ runtime: AXLogicProElements.Runtime) -> Self {
            Self(position: {
                guard case .success(let json) = defaultGetTransportState(runtime: runtime),
                      let state = decodeJSONValue(TransportState.self, from: json),
                      !state.isPlaying, !state.isRecording else { return nil }
                return state.positionReadback?.value
            }, move: { position in
                let answer = await gotoPositionViaBarSlider(
                    params: ["position": position], runtime: runtime, observeFrontmost: runtime.observeFrontmost)
                return answer.isSuccess && decodedJSONObject(answer.message)?["via"] as? String == "dialog"
            })
        }
    }

    private struct SendableElement: @unchecked Sendable { let element: AXUIElement }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        var isRaised: Bool { lock.withLock { raised } }
        func raise() { lock.withLock { raised = true } }
    }

    /// Whether a region starts on its bar's first beat, as far as Logic says: its help text names beat,
    /// division and tick after the bar only where the region starts off the bar. Nil when it does not read.
    static func regionStartsOnBar(help: String?) -> Bool? {
        guard let help else { return nil }
        for pattern in AXLocalePolicy.regionBarsPatterns() {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
                  let match = regex.firstMatch(in: help, range: NSRange(help.startIndex..., in: help)), match.numberOfRanges >= 3,
                  let start = Range(match.range(at: 1), in: help), let end = Range(match.range(at: 2), in: help) else { continue }
            return help[start.upperBound..<end.lowerBound].split { !$0.isNumber }.allSatisfy { Int($0) == 1 }
        }
        return nil
    }

    static func defaultCreateRegion(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production,
        playhead injected: RegionPlayhead? = nil,
        selectTrack: @Sendable (Int, AXLogicProElements.Runtime) async -> ChannelResult = {
            await defaultSelectTrack(params: ["index": String($0)], runtime: $1)
        },
        pause: @escaping @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    ) async -> ChannelResult {
        guard let track = params["track"].flatMap(Int.init), track >= 0,
              let startBar = params["start_bar"].flatMap(Int.init), startBar >= 1,
              let trackName = params["track_name"], !trackName.isEmpty else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "region.create requires 'track' (Int ≥ 0), 'track_name' (its current name) and 'start_bar' (Int ≥ 1)",
                extras: ["operation": "region.create", "write_attempted": false]))
        }
        let ax = runtime.ax
        let playhead = injected ?? .live(runtime)
        var extras: [String: Any] = [
            "operation": "region.create", "track": track, "start_bar": startBar, "write_attempted": false,
        ]
        func refused(_ error: HonestContract.FailureError, _ hint: String) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: hint + " No region was created.", extras: extras))
        }
        func regions() -> [(item: AXUIElement, info: RegionInfo)]? {
            guard case .success(let read) = enumerateRegionItems(runtime: runtime, keepingOutOfView: true) else { return nil }
            return read.regions
        }
        func openMenus() -> [AXUIElement] {
            guard let app = AXLogicProElements.appRoot(runtime: runtime) else { return [] }
            return AXHelpers.getChildren(app, runtime: ax)
                .filter { AXHelpers.getRole($0, runtime: ax) != kAXMenuBarRole }
                .flatMap { top in
                    (AXHelpers.getRole(top, runtime: ax) == kAXMenuRole ? [top] : [])
                        + AXHelpers.findAllDescendants(
                            of: top, role: kAXMenuRole, maxDepth: 14, outsideContentTables: true, runtime: ax)
                }
        }

        guard let before = regions() else {
            return refused(.readbackUnavailable, "The arrange regions could not be read.")
        }
        if let there = before.first(where: {
            $0.info.trackIndex == track && $0.info.startBar <= startBar
                && ($0.info.startBar == startBar || $0.info.endBar > startBar)
        }) {
            extras["existing_region_name"] = there.info.name
            return refused(.slotOccupied, "Bar \(startBar) of track \(track) already has the region '\(there.info.name)'.")
        }
        let headers = AXLogicProElements.allTrackHeaders(runtime: runtime)
        guard headers.indices.contains(track), let window = AXLogicProElements.mainWindow(runtime: runtime) else {
            return refused(.elementNotFound, "Track \(track) was not found in the Tracks area.")
        }
        let observedName = AXLogicProElements.trackName(at: track, runtime: runtime)
        guard observedName == trackName else {
            extras["observed_track_name"] = observedName as Any? ?? NSNull()
            return refused(.readbackMismatch, "Track \(track) is not called '\(trackName)'.")
        }
        // Lane i belongs to header i, and it carries the track's name.
        func lane() -> AXUIElement? {
            guard case .success(let content) = trackContent(in: window, runtime: runtime) else { return nil }
            let lanes = AXHelpers.findAllDescendants(of: content, role: kAXLayoutAreaRole, maxDepth: 6, runtime: ax)
            guard lanes.indices.contains(track),
                  AXHelpers.getDescription(lanes[track], runtime: ax)?.contains(trackName) == true else { return nil }
            return lanes[track]
        }
        guard lane() != nil else {
            return refused(.elementNotFound, "The lane of track \(track) was not found.")
        }
        guard let home = playhead.position() else {
            return refused(.unsupportedState, "A region is created only while the transport is stopped.")
        }
        let target = "\(startBar).1.1.1"
        var menuIsOpen = false
        /// Reads the playhead until it is as asked, for at most half a second.
        func playheadSettles(_ asked: (String) -> Bool) async -> Bool {
            for attempt in 1...10 {
                if playhead.position().map(asked) == true { return true }
                if attempt < 10 { await pause(50_000_000) }
            }
            return false
        }
        // With a menu open the way to another position would go into it, so the playhead then stays.
        func finish(_ result: ([String: Any]) -> ChannelResult) async -> ChannelResult {
            await OperationTraceContext.$dismissingOwnedMenu.withValue(true) {
                await restorePlayhead()
            }
            return result(extras)
        }
        func restorePlayhead() async {
            let shown = home.split(separator: ".").map(String.init)
            let back = (shown + Array(repeating: "1", count: max(0, 4 - shown.count))).joined(separator: ".")
            if menuIsOpen {
                extras["menu_closed"] = false
            } else if playhead.position() != home {
                _ = await playhead.move(back)
            }
            let restored = await playheadSettles { $0 == home }
            extras["playhead_restored"] = restored
            // The control bar may show bar and beat only; the playhead is then at the start of that beat.
            if restored, let last = TransportPositionComponent.allCases.prefix(shown.count).last {
                extras["playhead_restored_to"] = last.rawValue
            }
        }
        // The Tracks area can answer a selection and keep the old one, so only a selection read back counts.
        OperationTraceContext.current?.reserveMenuCleanup?()
        guard OperationTraceContext.canPrepareMenu else {
            return refused(OperationTraceContext.menuChoiceError, "Stopped before track selection.")
        }
        let originalSelection = ToggleSelection(runtime: runtime)
        let selection = await selectTrack(track, runtime)
        let selectionAnswer = decodedJSONObject(selection.message)
        if let hidden = selectionAnswer?["mixer_shown_and_hidden_again"] { extras["mixer_shown_and_hidden_again"] = hidden }
        guard channelResultIsVerified(selection) else {
            extras["selection_error"] = selectionAnswer?["error"] ?? selectionAnswer?["reason"] ?? NSNull()
            if let detail = selectionAnswer?["mixer_show_error"] ?? selectionAnswer?["mixer_refusal"] { extras["selection_detail"] = detail }
            return refused(.axWriteFailed, "Track \(track) could not be selected.")
        }
        // Logic may show the bar and the beat only, and "5.1" is also what it shows for 5.1.3.1.
        if home != target {
            let moved = await playhead.move(target)
            guard moved, await playheadSettles({ target == $0 || target.hasPrefix($0 + ".") }) else {
                return await finish { _ in refused(.axWriteFailed, "The playhead could not be moved to bar \(startBar).") }
            }
        }
        _ = focusArrangeWindow(runtime: runtime)
        guard !Task.isCancelled, let owner = lane() else {
            return await finish { _ in refused(.cancelled, "The lane went away or the request was cancelled.") }
        }

        func createItem(in menus: [AXUIElement]) -> AXUIElement? {
            menus.lazy.compactMap { menu in
                AXHelpers.findAllDescendants(of: menu, role: kAXMenuItemRole, maxDepth: 3, runtime: ax).first {
                    AXLocalePolicy.createMIDIRegionMenuItem.matches(AXHelpers.getTitle($0, runtime: ax))
                }
            }.first
        }
        let menusBefore = openMenus()
        guard createItem(in: menusBefore) == nil else {
            return await finish { _ in refused(.unsupportedState, "A track's shortcut menu is already open in Logic.") }
        }
        func newMenus() -> [AXUIElement] { openMenus().filter { menu in !menusBefore.contains { CFEqual($0, menu) } } }

        // The call does not answer while its menu is open, so it runs beside the search for the menu.
        let held = SendableElement(element: owner)
        let answered = Flag()
        Task.detached {
            _ = AXHelpers.performAction(held.element, kAXShowMenuAction, runtime: ax)
            answered.raise()
        }
        var menus: [AXUIElement] = []
        for _ in 1...80 {
            menus = newMenus()
            if !menus.isEmpty { break }
            await pause(50_000_000)
        }
        /// Cancels the menu this request opened, on the menu, and reads for some seconds that none is open and
        /// that Logic has answered the request for it. Where none was seen yet, one can still come.
        func closeMenu(seen: Bool, owned: AXUIElement? = nil) async -> Bool {
            var seen = seen, cancelled: [AXUIElement] = [], quiet = 0
            for _ in 1...80 {
                if let menu = newMenus().first {
                    if let owned, !CFEqual(owned, menu) { return false }
                    seen = true
                    quiet = 0
                    if !cancelled.contains(where: { CFEqual($0, menu) }) {
                        cancelled.append(menu)
                        _ = AXHelpers.performAction(menu, kAXCancelAction, runtime: ax)
                    }
                } else if answered.isRaised {
                    quiet += 1
                    if quiet >= (seen ? 2 : 10) { return true }
                }
                await pause(50_000_000)
            }
            return false
        }
        guard let item = createItem(in: menus), AXHelpers.getAttribute(item, kAXEnabledAttribute, runtime: ax) != false else {
            let shown = !menus.isEmpty
            menuIsOpen = await !closeMenu(seen: shown)
            extras["menu_closed"] = !menuIsOpen
            return await finish { _ in refused(.elementNotFound, (shown
                ? "The shortcut menu of track \(track) has no Create MIDI Region. Only software instrument tracks have it."
                : "The shortcut menu of track \(track) did not open.")
                + (menuIsOpen ? " It could not be read as closed, so the playhead was left where it is." : "")) }
        }
        func restoreSelection() {
            if !menuIsOpen, let originalSelection {
                extras["selection_restored"] = originalSelection.restore(afterSelecting: track, runtime: runtime,
                                                                        processRuntime: .production)
            }
        }
        guard OperationTraceContext.admitMenuChoice() else {
            if let owned = menus.first(where: { menu in
                createItem(in: [menu]).map { CFEqual($0, item) } == true
            }) {
                menuIsOpen = await !closeMenu(seen: true, owned: owned)
            } else {
                menuIsOpen = !newMenus().isEmpty
            }
            extras["menu_closed"] = !menuIsOpen
            restoreSelection()
            return await finish { _ in refused(OperationTraceContext.menuChoiceError, "Stopped before Create MIDI Region.") }
        }
        _ = AXHelpers.performAction(item, kAXPressAction, runtime: ax)
        extras["write_attempted"] = true
        for _ in 1...40 where !newMenus().isEmpty { await pause(50_000_000) }
        menuIsOpen = await !closeMenu(seen: true)

        func identity(_ region: RegionInfo) -> [String] {
            [region.name, String(region.trackIndex), String(region.startBar), String(region.endBar)]
        }
        /// The one region that was not there before, when nothing else changed.
        func created() -> RegionInfo? {
            guard var rest = regions()?.map(\.info), rest.count == before.count + 1 else { return nil }
            for old in before.map(\.info) {
                guard let same = rest.firstIndex(where: { identity($0) == identity(old) }) else { return nil }
                rest.remove(at: same)
            }
            return rest.first
        }
        var made: RegionInfo?
        for _ in 1...60 {
            made = created()
            if made != nil { break }
            await pause(50_000_000)
        }
        extras["region_may_exist"] = true
        // The new region is in view here, at the playhead, and that is what naming it needs.
        if !menuIsOpen, let name = params["name"], let first = made, first.trackIndex == track, first.startBar == startBar {
            guard OperationTraceContext.admitMenuChoice() else {
                restoreSelection()
                extras["observed_track"] = first.trackIndex
                extras["observed_start_bar"] = first.startBar
                extras["name_applied"] = false
                extras["requested_name"] = name
                extras["name"] = first.name
                extras["safe_to_retry"] = false
                extras["hint"] = "The region was created. Naming was not started."
                return await finish { .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: $0)) }
            }
            let named = await defaultRenameRegion(params: [
                "track": String(track), "start_bar": String(startBar), "current_name": first.name, "name": name,
                "replace_existing": "true", // Initial name of the sole new region verified above.
            ], runtime: runtime, settle: { await pause(400_000_000) })
            let answer = (try? JSONSerialization.jsonObject(with: Data(named.message.utf8))) as? [String: Any]
            extras["requested_name"] = name
            extras["name_applied"] = answer?["state"] as? String == "A"
            if extras["name_applied"] as? Bool != true { extras["name_error"] = answer?["hint"] ?? answer?["reason"] ?? NSNull() }
            made = created()
        }
        let startsOnBar = regionStartsOnBar(help: made?.rawHelp)
        if let made {
            extras["name"] = made.name
            extras["observed_start_on_bar"] = startsOnBar as Any? ?? NSNull()
            extras["observed_track"] = made.trackIndex
            extras["observed_start_bar"] = made.startBar
            extras["observed_end_bar"] = made.endBar
        }
        return await finish { extras in
            guard let made else {
                return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras.merging([
                    "safe_to_retry": false,
                    "hint": "Create MIDI Region was pressed and no single new region was read. Read the regions before trying again.",
                ]) { _, new in new }))
            }
            guard made.trackIndex == track, made.startBar == startBar, startsOnBar != false, extras["playhead_restored"] as? Bool == true,
                  params["name"] == nil || (made.name == params["name"] && extras["name_applied"] as? Bool == true) else {
                return .success(HonestContract.encodeStateB(
                    reason: .readbackMismatch, extras: extras.merging(["safe_to_retry": false]) { _, new in new }))
            }
            return .success(HonestContract.encodeStateA(extras: extras))
        }
    }
}
