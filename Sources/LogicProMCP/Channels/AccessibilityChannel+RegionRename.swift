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
        // AXHelp during enumeration can end an existing inline edit (#1079).
        guard let app = AXLogicProElements.appRoot(runtime: runtime),
              let window: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute, runtime: runtime.ax) else {
            return refused(.readbackUnavailable, "The project window could not be verified.")
        }
        func focusAllowsRename() -> Bool {
            let focus: Result<AXUIElement?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                app, kAXFocusedUIElementAttribute, runtime: runtime.ax)
            guard case .success(let field) = focus,
                  let current: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute, runtime: runtime.ax),
                  CFEqual(window, current) else { return false }
            guard let field else { return true }
            guard let role = AXHelpers.getRole(field, runtime: runtime.ax), !role.isEmpty else { return false }
            return role != kAXTextFieldRole
        }
        guard focusAllowsRename() else {
            return refused(.unsupportedState, "A text editor is active or focus could not be verified.")
        }
        guard case .success(let before) = enumerateRegionItems(runtime: runtime, in: window) else {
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
                .first(where: { AXHelpers.getRole($0, runtime: runtime.ax) == kAXTextFieldRole }) else {
            return refused(.elementNotFound, "The region's name field was not found; nothing was renamed.")
        }
        if Task.isCancelled {
            return refused(.cancelled, "Cancelled before the name editor was opened; nothing was renamed.")
        }
        guard focusAllowsRename() else {
            return refused(.unsupportedState, "Focus changed or could not be verified before opening the editor.")
        }
        Press.once(field, runtime: runtime.ax)
        await settle()
        guard let editor: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute, runtime: runtime.ax),
              AXHelpers.getRole(editor, runtime: runtime.ax) == kAXTextFieldRole else {
            return refused(.axWriteFailed, "Logic did not open a name editor.")
        }
        func ownsEditor() -> Bool {
            guard let current: AXUIElement = AXHelpers.getAttribute(app, kAXMainWindowAttribute, runtime: runtime.ax),
                  CFEqual(current, window), rect(target.item) == targetFrame,
                  regionSelectionFlag(target.item, runtime: runtime.ax) == true,
                  let parent: AXUIElement = AXHelpers.getAttribute(editor, kAXParentAttribute, runtime: runtime.ax),
                  let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute, runtime: runtime.ax),
                  CFEqual(focus, editor) else { return false }
            if CFEqual(parent, target.item) || CFEqual(parent, field) { return true }
            // A window-level inline field must start inside this region alone.
            guard CFEqual(parent, window), let box = rect(editor), !box.isEmpty else { return false }
            let anchor = CGPoint(x: box.minX + 1, y: box.midY)
            guard targetFrame.contains(anchor) else { return false }
            for other in before.regions where !CFEqual(other.item, target.item) {
                guard let frame = rect(other.item), !frame.isEmpty, !frame.contains(anchor) else { return false }
            }
            return true
        }
        func closeOwnedEditor() async -> Bool {
            guard ownsEditor() else { return false }
            _ = AXHelpers.performAction(editor, kAXCancelAction, runtime: runtime.ax)
            await settle()
            let focus: Result<AXUIElement?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                app, kAXFocusedUIElementAttribute, runtime: runtime.ax)
            guard case .success(let after) = focus else { return false }
            return after.map { !CFEqual($0, editor) } ?? true
        }
        guard (AXHelpers.getValue(editor, runtime: runtime.ax) as? String).map({ $0.utf8.elementsEqual(expected.utf8) }) == true,
              AXHelpers.isAttributeSettable(editor, kAXValueAttribute, runtime: runtime.ax) == true,
              ownsEditor() else {
            return refused(.axWriteFailed, "The focused editor was not verified for this region and name.",
                ["editor_closed": await closeOwnedEditor()])
        }
        if Task.isCancelled {
            return refused(.cancelled, "Cancelled before the name was written; nothing was renamed.",
                ["editor_closed": await closeOwnedEditor()])
        }
        _ = AXHelpers.setAttribute(editor, kAXValueAttribute, name as CFString, runtime: runtime.ax)
        guard !Task.isCancelled,
              (AXHelpers.getValue(editor, runtime: runtime.ax) as? String).map({ $0.utf8.elementsEqual(name.utf8) }) == true,
              ownsEditor() else {
            let closed = await closeOwnedEditor()
            return .success(HonestContract.encodeStateB(reason: .readbackUnavailable,
                extras: base.merging(["editor_closed": closed, "write_attempted": true, "safe_to_retry": false]) { _, new in new }))
        }
        _ = AXHelpers.performAction(editor, kAXConfirmAction, runtime: runtime.ax)
        await settle()

        // Independent readback: a fresh enumeration, the region's own AXDescription.
        guard focusAllowsRename(), case .success(let after) = enumerateRegionItems(runtime: runtime, in: window) else {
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
        if !Task.isCancelled, let observed, observed.utf8.elementsEqual(name.utf8) {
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
}
