import ApplicationServices
import Foundation

/// `track.set_input_monitoring` (#1693): press one track header's Input Monitoring checkbox.
///
/// The target is the header at `index` whose name is `expected_name`, and that name must be unique
/// on a completely read rail. The checkbox is located inside that header element, its value must be
/// read before anything is pressed, and the result is read from the same checkbox element after the
/// press, with the same header element still on the rail under the same name.
///
/// Measured on Logic 13.0 (7801), en/de/ko, 2026-12-08: turning monitoring on for one audio track
/// turned it off on another audio track. Every other track is therefore read before and after, by
/// header element, and the reply says which changed and which could not be compared.
extension AccessibilityChannel {
    static let inputMonitoringButtonName = "Input Monitoring"

    private struct PeerReading {
        let header: AXUIElement
        let index: Int
        let name: String?
        let value: Bool?
    }

    static func defaultSetTrackInputMonitoring(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production,
        pollAttempts: Int = 60,
        pollIntervalMicros: useconds_t = 50_000
    ) -> ChannelResult {
        guard let index = params["index"].flatMap(Int.init), index >= 0,
              let enabledText = params["enabled"], enabledText == "true" || enabledText == "false",
              let expectedName = params["expected_name"], !expectedName.isEmpty else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "track.set_input_monitoring needs index, enabled (true/false) and expected_name."
            ))
        }
        let desired = enabledText == "true"
        let base: [String: Any] = [
            "track": index, "button": inputMonitoringButtonName, "requested": desired,
            "expected_name": expectedName, "verification_source": "same_checkbox_reread",
        ]
        func refuse(_ error: HonestContract.FailureError, _ hint: String, _ extras: [String: Any] = [:]) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: hint,
                                               extras: base.merging(extras) { _, new in new }))
        }

        // A press on a header while a name field is being edited ends that edit (see set_mute).
        if let refusal = textEditorFocusedRefusal(runtime: runtime) {
            return refuse(refusal.error, refusal.hint, refusal.extras)
        }
        if AXLogicProElements.dialogPresent(runtime: runtime) {
            return refuse(.unsupportedState, "A dialog is open in Logic; nothing was pressed.")
        }

        guard let before = railReading(runtime: runtime) else {
            return refuse(.trackStateUnreadable, "The track rail could not be read completely; nothing was pressed.")
        }
        guard index < before.count else {
            return refuse(.indexOutOfRange, "Track \(index) is not on the rail (\(before.count) tracks).")
        }
        let target = before[index]
        guard let name = target.name, name.utf8.elementsEqual(expectedName.utf8) else {
            return refuse(.targetIdentityMismatch,
                          "Track \(index) is not \"\(expectedName)\" any more; nothing was pressed.",
                          ["observed_name": target.name.map { $0 as Any } ?? NSNull()])
        }
        guard before.filter({ $0.name.map { $0.utf8.elementsEqual(expectedName.utf8) } ?? true }).count == 1 else {
            return refuse(.ambiguousTargetName,
                          "More than one track is, or may be, named \"\(expectedName)\"; nothing was pressed.")
        }

        let checkbox: AXUIElement
        switch AXLogicProElements.inputMonitoringControl(in: target.header, ax: runtime.ax) {
        case .found(let element):
            checkbox = element
        case .absent:
            return refuse(.unsupportedTrackType,
                          "Track \(index) has no Input Monitoring control: Logic offers input monitoring "
                              + "only on the track types that show one.",
                          ["reason": "input_monitoring_not_offered"])
        case .ambiguous(let count):
            return refuse(.elementNotFound, "Track \(index) has \(count) controls that match Input Monitoring; nothing was pressed.",
                          ["reason": "input_monitoring_control_ambiguous"])
        case .unreadable:
            return refuse(.trackStateUnreadable, "Track \(index)'s header could not be read; nothing was pressed.")
        }

        func readCheckbox() -> Bool? { boolValue(of: checkbox, runtime: runtime.ax) }
        // Never press blind: an unreadable value could be the requested one already.
        guard let current = readCheckbox() else {
            return refuse(.trackStateUnreadable, "Track \(index)'s Input Monitoring value could not be read; nothing was pressed.")
        }
        if current == desired {
            return .success(HonestContract.encodeStateA(extras: base.merging([
                "observed": desired, "action": "no-op",
            ]) { _, new in new }))
        }

        // The header must still be the one that was named, at the moment of the press.
        guard let rail = railReading(runtime: runtime),
              let position = rail.firstIndex(where: { CFEqual($0.header, target.header) }),
              rail[position].name.map({ $0.utf8.elementsEqual(expectedName.utf8) }) == true,
              AXLogicProElements.isElement(checkbox, within: target.header, runtime: runtime) else {
            return refuse(.targetIdentityMismatch, "Track \"\(expectedName)\" moved or changed before the press; nothing was pressed.")
        }

        _ = AXHelpers.performAction(checkbox, kAXPressAction, runtime: runtime.ax)
        var observed: Bool?
        for attempt in 0..<max(1, pollAttempts) {
            observed = readCheckbox()
            if observed == desired { break }
            if attempt + 1 < pollAttempts { usleep(pollIntervalMicros) }
        }

        let after = railReading(runtime: runtime)
        let afterTarget = after?.first(where: { CFEqual($0.header, target.header) })
        guard observed == desired else {
            return refuse(observed == nil ? .readbackUnavailable : .readbackMismatch,
                          "Track \(index)'s Input Monitoring did not read back as \(desired) after one press.",
                          ["observed": observed.map { $0 as Any } ?? NSNull(), "write_attempted": true])
        }
        guard let afterTarget, afterTarget.name.map({ $0.utf8.elementsEqual(expectedName.utf8) }) == true else {
            return refuse(.targetIdentityMismatch,
                          "The pressed checkbox reads \(desired), but track \"\(expectedName)\" could not be found on the rail afterwards.",
                          ["write_attempted": true])
        }
        return .success(HonestContract.encodeStateA(extras: base.merging([
            "observed": desired, "action": "press", "observed_index": afterTarget.index,
        ]) { _, new in new }.merging(peerReport(before: before, after: after, target: target.header)) { _, new in new }))
    }

    /// Every header on a completely read rail, with its name and Input Monitoring value, or `nil`.
    private static func railReading(runtime: AXLogicProElements.Runtime) -> [PeerReading]? {
        guard let window = AXLogicProElements.mainWindow(runtime: runtime),
              case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime)
        else { return nil }
        return headers.enumerated().map { i, header in
            let name = try? AXValueExtractors.extractTrackNameResult(from: header, runtime: runtime.ax).get()
            // Description-only reader, as the poller uses: the atlas locator also reads AXHelp, and
            // measured live (Logic 13.0, ko, 2026-12-09) a press after AXHelp reads across the whole
            // rail landed only after more than a second. The locator stays for the target header.
            let value = AXValueExtractors.extractTrackButtonState(
                from: header, prefix: inputMonitoringButtonName, runtime: runtime.ax)
            return PeerReading(header: header, index: i, name: name ?? nil, value: value)
        }
    }

    /// Other tracks compared by header element. A track that cannot be compared is listed, never
    /// counted as unchanged.
    private static func peerReport(before: [PeerReading], after: [PeerReading]?, target: AXUIElement) -> [String: Any] {
        guard let after else {
            return ["other_tracks_changed": [Any](), "peer_census": "incomplete",
                    "unverified_tracks": [["reason": "rail_unreadable_after"]]]
        }
        let peersBefore = before.filter { !CFEqual($0.header, target) }
        let peersAfter = after.filter { !CFEqual($0.header, target) }
        func describe(_ p: PeerReading) -> [String: Any] {
            ["track": p.index, "name": p.name.map { $0 as Any } ?? NSNull()]
        }
        func onOff(_ v: Bool) -> String { v ? "on" : "off" }
        var changed: [[String: Any]] = []
        var unverified: [[String: Any]] = []
        var commonBefore: [AXUIElement] = []
        for old in peersBefore {
            guard let new = peersAfter.first(where: { CFEqual($0.header, old.header) }) else {
                unverified.append(describe(old).merging(["reason": "hidden_after"]) { _, n in n })
                continue
            }
            commonBefore.append(old.header)
            switch (old.value, new.value) {
            case let (b?, a?) where b != a:
                changed.append(describe(new).merging(["before": onOff(b), "after": onOff(a)]) { _, n in n })
            case (nil, _):
                unverified.append(describe(new).merging(["reason": "unreadable_before"]) { _, n in n })
            case (_, nil):
                unverified.append(describe(new).merging(["reason": "unreadable_after"]) { _, n in n })
            default:
                break
            }
        }
        for new in peersAfter where !peersBefore.contains(where: { CFEqual($0.header, new.header) }) {
            unverified.append(describe(new).merging(["reason": "shown_after"]) { _, n in n })
        }
        let commonAfter = peersAfter.map(\.header).filter { h in commonBefore.contains { CFEqual($0, h) } }
        let reordered = !zip(commonBefore, commonAfter).allSatisfy { CFEqual($0, $1) }
        return [
            "other_tracks_changed": changed,
            "unverified_tracks": unverified,
            "peers_reordered": reordered,
            "peer_census": unverified.isEmpty ? "complete" : "incomplete",
        ]
    }

    private static func boolValue(of element: AXUIElement, runtime: AXHelpers.Runtime) -> Bool? {
        guard let v = AXHelpers.getValue(element, runtime: runtime) else { return nil }
        if let n = v as? NSNumber { return n.boolValue }
        if let b = v as? Bool { return b }
        if let s = v as? String { return s == "1" ? true : s == "0" ? false : nil }
        return nil
    }
}
