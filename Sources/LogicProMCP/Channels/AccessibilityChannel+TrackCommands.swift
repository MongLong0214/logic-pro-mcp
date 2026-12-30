import ApplicationServices
import Foundation

/// The track list as Logic shows it: the names in order, and which rows are selected.
///
/// A header element is a row, not a track. Measured on Logic 13.0 (7801): after the second of five tracks
/// was deleted, the four held elements above the end compared equal to the new first four rows, although
/// the tracks behind three of them had moved up. So which track went or came is read from the names.
struct TrackRows {
    let names: [String]
    let selected: [Bool]
    let headers: [AXUIElement]

    /// Nil unless every row's name and selection read.
    init?(in window: AXUIElement, runtime: AXLogicProElements.Runtime) {
        guard case .read(let headers) = AXLogicProElements.allTrackHeadersRead(in: window, runtime: runtime) else { return nil }
        var names: [String] = [], selected: [Bool] = []
        for header in headers {
            guard case .success(let name?) = AXValueExtractors.extractTrackNameResult(from: header, runtime: runtime.ax),
                  let flag = AXValueExtractors.extractSelectedState(header, runtime: runtime.ax) else { return nil }
            names.append(name); selected.append(flag)
        }
        self.headers = headers; self.names = names; self.selected = selected
    }

    /// Milliseconds since `start`: how long the target could have changed between its last read and the press.
    static func milliseconds(since start: ContinuousClock.Instant) -> Int {
        let time = (ContinuousClock.now - start).components
        return Int(time.seconds) * 1_000 + Int(time.attoseconds / 1_000_000_000_000_000)
    }

    func names(without index: Int) -> [String] {
        var rest = names
        if rest.indices.contains(index) { rest.remove(at: index) }
        return rest
    }

    /// How many tracks in a row, from `index` on, are gone in `after` with every other name still there in
    /// order; nil when that is not what happened, or when the names fit another row as well.
    func goneBlock(at index: Int, in after: [String]) -> Int? {
        let count = names.count - after.count
        guard count > 0 else { return nil }
        let fits = (0...(names.count - count)).filter { Array(names[..<$0] + names[($0 + count)...]) == after }
        return fits == [index] ? count : nil
    }

    /// The names of `other` that are not here, each as often as it is missing.
    func missing(from other: [String]) -> [String] {
        var left = Dictionary(names.map { ($0, 1) }, uniquingKeysWith: +)
        return other.filter { name in
            guard let count = left[name], count > 0 else { return true }
            left[name] = count - 1
            return false
        }
    }

    /// Whether the track is a stack's main track, or why it must not be deleted. Logic deletes the members
    /// too; it asks only when there are regions, and does not name them (measured on 13.0), so every one of them has to be in the list:
    /// a folded stack hides its own, a hidden track is in no list, and a header does not say which stack it
    /// belongs to. `tracksHidden` is Logic's own switch for them, there and off only while some are hidden.
    func stackToDelete(at index: Int, tracksHidden: Bool, runtime: AXHelpers.Runtime) -> Result<Bool, StackRefusal> {
        func state(_ row: Int) -> (isStackHeader: Bool?, collapsed: Bool?) { AXValueExtractors.extractTrackStackState(from: headers[row], runtime: runtime) }
        let own = state(index)
        switch own.isStackHeader {
        case false?: return .success(false)
        case nil: return .failure(.init(error: .readbackUnavailable, hint: "whether the track is a track stack could not be read"))
        case true?:
            guard own.collapsed == false else {
                return .failure(.init(error: .unsupportedState, hint: "the track stack is folded, and Logic deletes the tracks inside with it. Expand it to see them, then delete"))
            }
            guard !tracksHidden else {
                return .failure(.init(error: .unsupportedState, hint: "the project has hidden tracks, and one of them could be inside this track stack. Show them, then delete"))
            }
            guard headers.indices.dropFirst(index + 1).allSatisfy({ let below = state($0); return below.isStackHeader == false || below.collapsed == false }) else {
                return .failure(.init(error: .unsupportedState, hint: "a folded track stack below could belong to this one, and Logic deletes the tracks inside with it. Expand it, then delete"))
            }
            return .success(true)
        }
    }
    struct StackRefusal: Error { let error: HonestContract.FailureError, hint: String }

    /// Why a Track menu command would not act on `name` at `index` alone, or nil.
    func refusal(for name: String, at index: Int) -> (HonestContract.FailureError, String)? {
        guard names.indices.contains(index),
              names[index].trimmingCharacters(in: .whitespacesAndNewlines).utf8.elementsEqual(name.utf8) else {
            return (.targetIdentityMismatch, "track \(index) is not \"\(name)\" any more")
        }
        guard selected.indices.allSatisfy({ selected[$0] == ($0 == index) }) else {
            return (.selectionNotExclusive, "\"\(name)\" is not the only selected track, and Logic acts on every selected one")
        }
        return nil
    }
}

extension AccessibilityChannel {
    /// Track > Other > New Track With Duplicate Settings, pressed once on the selected track. Logic puts the
    /// copy directly below its source; that row, with every other name unchanged, is the proof.
    static func defaultDuplicateTrack(
        index: Int, name: String, runtime: AXLogicProElements.Runtime = .production, seconds: Double = 4
    ) async -> ChannelResult {
        func refuse(_ error: HonestContract.FailureError, _ hint: String) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: "track.duplicate sent nothing: \(hint)",
                extras: ["operation": "track.duplicate", "type_verified": false, "track": index, "write_attempted": false]))
        }
        guard case .found(let item) = AXLogicProElements.menuItemRead(
            labelPath: [AXLocalePolicy.trackMenuBar, AXLocalePolicy.trackOtherMenuItem,
                        AXLocalePolicy.newTrackWithDuplicateSettingsMenuItem], runtime: runtime),
              case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime) else {
            return refuse(.elementNotFound, "Track > Other > New Track With Duplicate Settings was not found")
        }
        // The Track menu acts on the window in front, which can be a Marker List (measured on 12.3).
        _ = AXHelpers.performAction(window, kAXRaiseAction as String, runtime: runtime.ax)
        // A closed menu showed this item disabled, and the press then did nothing (measured on 13.0).
        if menuItemShownEnabled(item, runtime: runtime) == false, await !refreshMenu(of: item, runtime) {
            return refuse(.unsupportedState, "Logic's Track menu stayed open")
        }
        guard let shownEnabled = menuItemShownEnabled(item, runtime: runtime) else {
            return refuse(.readbackUnavailable, "whether Logic offers the menu item could not be read")
        }
        let lastRead = ContinuousClock.now
        guard let before = TrackRows(in: window, runtime: runtime) else {
            return refuse(.readbackUnavailable, "the track names and the selection could not be read")
        }
        if let (error, hint) = before.refusal(for: name, at: index) { return refuse(error, hint) }
        if let source = AXTrackBinding.current,
           !CFEqual(source.header, before.headers[index]) || source.currentIndex() != index {
            return refuse(.targetIdentityMismatch, "the referenced source header changed")
        }
        guard OperationTraceContext.claimDeadlineEffect("track_duplicate", rejectTaskCancellationWithoutContext: true) else {
            return refuse(.cancelled, "the request ended before the menu item was pressed")
        }
        let gap = TrackRows.milliseconds(since: lastRead)
        let pressReturned = AXHelpers.performAction(item, kAXPressAction as String, runtime: runtime.ax)
        var after: TrackRows?
        let landed = await waitForEffect(seconds) {
            after = TrackRows(in: window, runtime: runtime)
            return after.map { $0.names.count == before.names.count + 1 && $0.names(without: index + 1) == before.names } == true
        }
        var extras: [String: Any] = [
            "type_verified": false, "observed_track_type": TrackType.unknown.rawValue,
            "operation": "track.duplicate", "via": "track_menu_item", "track": index, "track_name": name,
            "write_attempted": true, "press_returned": pressReturned, "menu_item_shown_enabled": shownEnabled,
            "verify_source": "track_names_in_order", "read_to_press_ms": gap,
            "track_count_before": before.names.count, "track_count_after": after?.names.count ?? NSNull(),
        ]
        if landed, let after {
            extras["new_track_index"] = index + 1
            let newName = after.names[index + 1]
            extras["new_track_name"] = newName
            if after.names.filter({ $0 == newName }).count == 1 {
                let strip = AXLogicProElements.inspectorStripReading(expectedName: newName, runtime: runtime)
                let reading = newTrackType(strip: strip, requested: nil, rowRegions: nil)
                extras["observed_track_type"] = reading.type.rawValue
                extras["type_verified"] = reading.type != .unknown
            }
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        if let after { extras["tracks_added"] = before.missing(from: after.names) }
        extras["safe_to_retry"] = false
        return .success(HonestContract.encodeStateB(reason: after == nil ? .readbackUnavailable : .readbackMismatch, extras: extras))
    }
}
