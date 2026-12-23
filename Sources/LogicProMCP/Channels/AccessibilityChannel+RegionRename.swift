import ApplicationServices
import Foundation

/// `region.rename` (#1588): rename one arrange region named by its track, start bar and current name.
///
/// Measured on Logic 13.0 (7801), ko, 2026-12-11 (evidence under bugs/1588, probe2b/probe3a/probe4a):
/// - A region is an `AXLayoutItem` whose `AXDescription` is the region name; its first child is an
///   `AXTextField` with the same description and no settable `AXValue` (setting it answers 0 and
///   changes nothing).
/// - `AXPress` on that child opens Logic's inline name editor: the application's focused element
///   becomes an `AXTextField` whose `AXValue` is the current name and IS settable.
/// - Setting that value and performing `AXConfirm` renamed the region; a fresh enumeration read the
///   new name back from the region's own `AXDescription`, and the Region inspector header showed it.
///   The same path restored the original name.
///
/// No localized label is involved beyond the region-help keyword the enumeration already uses.
/// In Korean that keyword is "리전", Apple's `Region` row:
/// logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/ko/Region#value
/// ko: "리전"
extension AccessibilityChannel {
    static func defaultRenameRegion(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production,
        settle: @Sendable () async -> Void = { try? await Task.sleep(nanoseconds: 400_000_000) }
    ) async -> ChannelResult {
        guard let track = params["track"].flatMap(Int.init), track >= 0,
              let startBar = params["start_bar"].flatMap(Int.init), startBar >= 1,
              let expected = params["current_name"], !expected.isEmpty,
              let name = params["name"], !name.isEmpty else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "region.rename requires 'track' (Int ≥ 0), 'start_bar' (Int ≥ 1), "
                    + "'current_name' and 'name' (non-empty strings)",
                extras: ["operation": "region.rename", "write_attempted": false]
            ))
        }
        let base: [String: Any] = [
            "operation": "region.rename", "track": track, "start_bar": startBar,
            "current_name": expected, "requested": name,
        ]
        func refused(_ error: HonestContract.FailureError, _ hint: String, _ extra: [String: Any] = [:]) -> ChannelResult {
            .error(HonestContract.encodeStateC(
                error: error, hint: hint,
                extras: base.merging(extra) { _, new in new }.merging(["write_attempted": false]) { _, new in new }
            ))
        }

        // The region's identity is its slot (track, start bar); the current name corroborates it.
        // Exactly one visible region may occupy the slot, so the readback can only be about it.
        func slot(_ result: RegionEnumerationResult) -> [(item: AXUIElement, info: RegionInfo)] {
            result.regions.filter { $0.info.trackIndex == track && $0.info.startBar == startBar }
        }
        guard case .success(let before) = enumerateRegionItems(runtime: runtime) else {
            return refused(.readbackUnavailable, "The arrange regions could not be read; nothing was renamed.")
        }
        let occupants = slot(before)
        guard occupants.count == 1, let target = occupants.first else {
            return refused(.elementNotFound,
                occupants.isEmpty
                    ? "No visible region starts at bar \(startBar) on track \(track); nothing was renamed."
                    : "\(occupants.count) visible regions start at bar \(startBar) on track \(track); "
                        + "the target is ambiguous and nothing was renamed.",
                ["observed_names": occupants.map(\.info.name)])
        }
        // The enumeration assigns a track by the NEAREST header midpoint, which can name a
        // neighbour when a header's geometry is missing. Bind the region to the track by
        // containment instead: its vertical midpoint must lie inside header `track` and no other.
        func rect(_ el: AXUIElement) -> CGRect? {
            guard let p = AXHelpers.getPosition(el, runtime: runtime.ax),
                  let z = AXHelpers.getSize(el, runtime: runtime.ax) else { return nil }
            return CGRect(origin: p, size: z)
        }
        let headerRects = AXLogicProElements.allTrackHeaders(runtime: runtime).map(rect)
        guard let targetFrame = rect(target.item), track < headerRects.count,
              !headerRects.contains(where: { $0 == nil }),
              headerRects.indices.filter({ i in
                  let h = headerRects[i]!
                  return targetFrame.midY >= h.minY && targetFrame.midY < h.maxY
              }) == [track] else {
            return refused(.unsupportedState,
                "The region could not be bound to track \(track) by header geometry; nothing was renamed.")
        }
        guard target.info.name.utf8.elementsEqual(expected.utf8) else {
            return refused(.readbackMismatch,
                "The region at bar \(startBar) on track \(track) is named '\(target.info.name)', not "
                    + "'\(expected)'; nothing was renamed.",
                ["observed": target.info.name])
        }
        if expected.utf8.elementsEqual(name.utf8) {
            return .success(HonestContract.encodeStateA(
                extras: base.merging(["observed": target.info.name, "via": "no-op", "write_attempted": false]) { _, new in new }
            ))
        }

        guard params["replace_existing"] == "true" else {
            return refused(.slotOccupied,
                "Changing this region's name requires replace_existing:true. Nothing was renamed.",
                ["observed": target.info.name])
        }

        guard let field = AXHelpers.getChildren(target.item, runtime: runtime.ax)
                .first(where: { AXHelpers.getRole($0, runtime: runtime.ax) == kAXTextFieldRole }),
              let app = AXLogicProElements.appRoot(runtime: runtime) else {
            return refused(.elementNotFound, "The region's name field was not found; nothing was renamed.")
        }
        // An editor already open before the press could be another region's; refuse rather than type into it.
        if let prior: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute, runtime: runtime.ax),
           AXHelpers.getRole(prior, runtime: runtime.ax) == kAXTextFieldRole {
            return refused(.unsupportedState, "A text field is already being edited in Logic; nothing was renamed.")
        }
        if Task.isCancelled {
            return refused(.cancelled, "Cancelled before the name editor was opened; nothing was renamed.")
        }
        // The editor decides, not the answer (#1991); one that opened is closed on every way out below.
        Press.once(field, runtime: runtime.ax)
        await settle()
        // The editor must be open on THIS region's name before anything is typed into it.
        guard let editor: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute, runtime: runtime.ax),
              AXHelpers.getRole(editor, runtime: runtime.ax) == kAXTextFieldRole,
              (AXHelpers.getValue(editor, runtime: runtime.ax) as? String).map({ $0.utf8.elementsEqual(expected.utf8) }) == true,
              AXHelpers.isAttributeSettable(editor, kAXValueAttribute, runtime: runtime.ax) == true else {
            return refused(.axWriteFailed,
                "Logic did not open an editable name field holding '\(expected)'; nothing was renamed.",
                ["editor_closed": await closeEditor(app, runtime: runtime)])
        }
        if Task.isCancelled {
            return refused(.cancelled, "Cancelled before the name was written; nothing was renamed.",
                ["editor_closed": await closeEditor(app, runtime: runtime)])
        }
        _ = AXHelpers.setAttribute(editor, kAXValueAttribute, name as CFString, runtime: runtime.ax)
        if Task.isCancelled {
            return refused(.cancelled, "Cancelled before the name was committed; nothing was renamed.",
                ["editor_closed": await closeEditor(app, runtime: runtime)])
        }
        _ = AXHelpers.performAction(editor, kAXConfirmAction, runtime: runtime.ax)
        await settle()

        // Independent readback: a fresh enumeration, the region's own AXDescription.
        guard case .success(let after) = enumerateRegionItems(runtime: runtime) else {
            return .success(HonestContract.encodeStateB(
                reason: .readbackUnavailable,
                extras: base.merging(["via": "ax_inline_editor", "write_attempted": true, "safe_to_retry": false]) { _, new in new }
            ))
        }
        // Read back the SAME element that was edited (AX identity), and require it to still be
        // the only region in the slot.
        let landed = slot(after)
        let same = after.regions.first { CFEqual($0.item, target.item) }
        let observed = (landed.count == 1 && same.map({ CFEqual($0.item, landed[0].item) }) == true)
            ? same?.info.name : nil
        if let observed, observed.utf8.elementsEqual(name.utf8) {
            return .success(HonestContract.encodeStateA(
                extras: base.merging(["observed": observed, "via": "ax_inline_editor", "write_attempted": true]) { _, new in new }
            ))
        }
        return .success(HonestContract.encodeStateB(
            reason: observed == nil ? .readbackUnavailable : .readbackMismatch,
            extras: base.merging([
                "observed": observed as Any? ?? NSNull(),
                "observed_names": landed.map(\.info.name),
                "same_element_found": same != nil,
                "via": "ax_inline_editor", "write_attempted": true, "safe_to_retry": false,
            ]) { _, new in new }
        ))
    }

    /// Cancel an inline editor this request opened (AXCancel = Escape on that field) and report
    /// whether focus left the text field.
    private static func closeEditor(_ app: AXUIElement, runtime: AXLogicProElements.Runtime) async -> Bool {
        guard let focused: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute, runtime: runtime.ax),
              AXHelpers.getRole(focused, runtime: runtime.ax) == kAXTextFieldRole else { return true }
        _ = AXHelpers.performAction(focused, kAXCancelAction, runtime: runtime.ax)
        try? await Task.sleep(nanoseconds: 200_000_000)
        guard let after: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute, runtime: runtime.ax) else { return true }
        return AXHelpers.getRole(after, runtime: runtime.ax) != kAXTextFieldRole
    }
}
