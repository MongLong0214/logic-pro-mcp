import ApplicationServices
import Foundation

/// `region.create` (#1588): one empty MIDI region through Logic's own command, Create MIDI Region in the
/// shortcut menu of a software instrument track.
///
/// Measured on Logic 13.0, ko, 2026-12-23: `AXShowMenu` on the track's lane, an `AXLayoutArea` in the Tracks
/// area, opens the menu after 0.2 s, and `AXPress` on the item makes a region of one bar at the playhead,
/// named after the track and selected. So no pointer and no key is used.
extension AccessibilityChannel {
    /// Moves the playhead and reads it while the transport is stopped; nil while it runs or does not read.
    struct RegionPlayhead: Sendable {
        var position: @Sendable () -> String?
        var move: @Sendable (String) async -> Void

        static func live(_ runtime: AXLogicProElements.Runtime) -> Self {
            Self(position: {
                guard case .success(let json) = defaultGetTransportState(runtime: runtime),
                      let state = decodeJSONValue(TransportState.self, from: json),
                      !state.isPlaying, !state.isRecording else { return nil }
                return state.positionReadback?.value
            }, move: { position in
                _ = await gotoPositionViaBarSlider(
                    params: ["position": position], runtime: runtime, observeFrontmost: runtime.observeFrontmost)
            })
        }
    }

    private struct SendableElement: @unchecked Sendable { let element: AXUIElement }

    static func defaultCreateRegion(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production,
        playhead injected: RegionPlayhead? = nil,
        selectTrack: @Sendable (Int, AXLogicProElements.Runtime) -> Bool = { AXLogicProElements.selectTrackViaAX(at: $0, runtime: $1) },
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
                        + AXHelpers.findAllDescendants(of: top, role: kAXMenuRole, maxDepth: 14, runtime: ax)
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
        func isAtTarget() -> Bool { playhead.position().map { target.hasPrefix($0) } == true }
        func finish(_ result: ([String: Any]) -> ChannelResult) async -> ChannelResult {
            if playhead.position() != home {
                let parts = home.split(separator: ".").map(String.init)
                await playhead.move((parts + Array(repeating: "1", count: max(0, 4 - parts.count))).joined(separator: "."))
            }
            extras["playhead_restored"] = playhead.position() == home
            return result(extras)
        }
        guard selectTrack(track, runtime) else {
            return refused(.axWriteFailed, "Track \(track) could not be selected.")
        }
        if !isAtTarget() { await playhead.move(target) }
        guard isAtTarget() else {
            return await finish { _ in refused(.axWriteFailed, "The playhead could not be moved to bar \(startBar).") }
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
        let asked = Task.detached { _ = AXHelpers.performAction(held.element, kAXShowMenuAction, runtime: ax) }
        var menus: [AXUIElement] = []
        for _ in 1...80 {
            menus = newMenus()
            if !menus.isEmpty { break }
            await pause(50_000_000)
        }
        guard let item = createItem(in: menus), AXHelpers.getAttribute(item, kAXEnabledAttribute, runtime: ax) != false else {
            let shown = !menus.isEmpty
            if let menu = menus.first { _ = AXHelpers.performAction(menu, kAXCancelAction, runtime: ax) }
            await asked.value
            extras["menu_closed"] = newMenus().isEmpty
            return await finish { _ in refused(.elementNotFound, shown
                ? "The shortcut menu of track \(track) has no Create MIDI Region. Only software instrument tracks have it."
                : "The shortcut menu of track \(track) did not open.") }
        }
        extras["write_attempted"] = true
        _ = AXHelpers.performAction(item, kAXPressAction, runtime: ax)
        await asked.value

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
        if let name = params["name"], let first = made, first.trackIndex == track, first.startBar == startBar {
            let named = await defaultRenameRegion(params: [
                "track": String(track), "start_bar": String(startBar), "current_name": first.name, "name": name,
            ], runtime: runtime, settle: { await pause(400_000_000) })
            let answer = (try? JSONSerialization.jsonObject(with: Data(named.message.utf8))) as? [String: Any]
            extras["requested_name"] = name
            extras["name_applied"] = answer?["state"] as? String == "A"
            if extras["name_applied"] as? Bool != true { extras["name_error"] = answer?["hint"] ?? answer?["reason"] ?? NSNull() }
            made = created()
        }
        if let made {
            extras["name"] = made.name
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
            guard made.trackIndex == track, made.startBar == startBar, extras["playhead_restored"] as? Bool == true,
                  params["name"] == nil || (made.name == params["name"] && extras["name_applied"] as? Bool == true) else {
                return .success(HonestContract.encodeStateB(
                    reason: .readbackMismatch, extras: extras.merging(["safe_to_retry": false]) { _, new in new }))
            }
            return .success(HonestContract.encodeStateA(extras: extras))
        }
    }
}
