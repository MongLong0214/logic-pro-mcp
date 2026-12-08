import ApplicationServices
import Foundation
import MCP

/// #1696: `system.dialog_state` reads the modal Logic is showing; `system.dialog_respond` presses one
/// of its buttons, but only on the exact dialog a `dialog_ref` was issued for.
///
/// The dialog is found by `clientDialogLookup`, the reconciler's own sheet and top-level scans, and
/// identified by its AX element as `acknowledgeTopLevelAlert` does. Button roles come from the
/// dialog's `AXDefaultButton` and `AXCancelButton` attributes, never from label text, so they read the
/// same in every Logic locale. AX has no attribute that marks a button destructive, so every button
/// that is neither the default nor the cancel button is reported `destructive` and needs
/// `confirm: true`: a Save / Don't Save / Cancel sheet then needs confirm for exactly Don't Save.
extension AccessibilityChannel {

    enum ClientDialogButtonRole: String, Sendable {
        case `default`
        case cancel
        case destructive
    }

    struct ClientDialogButton {
        let element: AXUIElement
        let label: String
        let role: ClientDialogButtonRole
    }

    struct ClientDialogSnapshot {
        let element: AXUIElement
        /// `sheet` or `window`.
        let owner: String
        /// Title of the window a sheet is attached to; empty for a top-level dialog.
        let ownerWindowTitle: String
        let title: String
        let message: String
        let buttons: [ClientDialogButton]

        /// What a `dialog_ref` is bound to besides the element itself.
        var contentKey: [String] {
            [owner, title, message] + buttons.map { "\($0.role.rawValue)\u{1F}\($0.label)" }
        }
    }

    enum ClientDialogRead {
        case none
        case dialog(ClientDialogSnapshot)
        case unreadable(String)
    }

    static func readClientDialog(runtime: AXLogicProElements.Runtime = .production) -> ClientDialogRead {
        let element: AXUIElement
        let owner: String
        switch clientDialogLookup(runtime: runtime) {
        case .none:
            return .none
        case .unreadable(let failure):
            return .unreadable(failure.wireReason)
        case .sheet(let sheet):
            element = sheet
            owner = "sheet"
        case .window(let window):
            element = window
            owner = "window"
        }
        let ax = runtime.ax
        let buttons: [(element: AXUIElement, title: String)]
        switch AXLogicProElements.titledButtonsRead(of: element, runtime: ax) {
        case .unreadable:
            return .unreadable("dialog_buttons_unreadable")
        case .buttons(let observed):
            buttons = observed
        }
        guard case .success(let defaultButton) = roleButton(element, kAXDefaultButtonAttribute as String, ax),
              case .success(let cancelButton) = roleButton(element, kAXCancelButtonAttribute as String, ax)
        else { return .unreadable("dialog_button_role_unreadable") }
        guard let texts = staticTexts(of: element, depth: 0, runtime: ax) else {
            return .unreadable("dialog_text_unreadable")
        }
        let classified = buttons.map { button -> ClientDialogButton in
            let role: ClientDialogButtonRole
            if let defaultButton, CFEqual(defaultButton, button.element) {
                role = .default
            } else if let cancelButton, CFEqual(cancelButton, button.element) {
                role = .cancel
            } else {
                role = .destructive
            }
            return ClientDialogButton(element: button.element, label: button.title, role: role)
        }
        var ownerWindowTitle = ""
        if owner == "sheet",
           let parent: AXUIElement = AXHelpers.getAttribute(element, kAXParentAttribute as String, runtime: ax) {
            ownerWindowTitle = (AXHelpers.getTitle(parent, runtime: ax) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return .dialog(ClientDialogSnapshot(
            element: element,
            owner: owner,
            ownerWindowTitle: ownerWindowTitle,
            title: (AXHelpers.getTitle(element, runtime: ax) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            message: texts.joined(separator: "\n"),
            buttons: classified
        ))
    }

    /// `AXDefaultButton` / `AXCancelButton`: an element, or none when the dialog has no such button.
    /// Any other failure is not "no such button" and fails the read.
    private static func roleButton(
        _ dialog: AXUIElement,
        _ attribute: String,
        _ runtime: AXHelpers.Runtime
    ) -> Result<AXUIElement?, AXHelpers.AXStatusError> {
        switch AXHelpers.getAttributeResult(dialog, attribute, runtime: runtime)
            as Result<AXUIElement?, AXHelpers.AXStatusError> {
        case .success(let value):
            return .success(value)
        case .failure(let error)
            where error.raw == AXError.attributeUnsupported.rawValue || error.raw == AXError.noValue.rawValue:
            return .success(nil)
        case .failure(let error):
            return .failure(error)
        }
    }

    /// The dialog's text in AX order: every `AXStaticText` value outside its buttons. nil when the
    /// tree could not be read, so a partial message never binds a `dialog_ref`.
    private static func staticTexts(of element: AXUIElement, depth: Int, runtime: AXHelpers.Runtime) -> [String]? {
        guard depth < 6 else { return [] }
        let children: [AXUIElement]
        switch AXHelpers.childrenResult(element, runtime: runtime) {
        case .success(let observed):
            children = observed
        case .failure(let error)
            where error.raw == AXError.attributeUnsupported.rawValue || error.raw == AXError.noValue.rawValue:
            return []
        case .failure:
            return nil
        }
        var texts: [String] = []
        for child in children {
            let role: String?
            switch AXHelpers.getAttributeResult(child, kAXRoleAttribute as String, runtime: runtime)
                as Result<String?, AXHelpers.AXStatusError> {
            case .success(let value): role = value
            case .failure: return nil
            }
            if role == (kAXButtonRole as String) { continue }
            if role == (kAXStaticTextRole as String) {
                let value: String? = AXHelpers.getAttribute(child, kAXValueAttribute as String, runtime: runtime)
                let text = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { texts.append(text) }
                continue
            }
            guard let nested = staticTexts(of: child, depth: depth + 1, runtime: runtime) else { return nil }
            texts.append(contentsOf: nested)
        }
        return texts
    }
}

/// The dialogs a client has been shown, by `dialog_ref`. A ref is single-use and only the most
/// recent few are kept; an unknown ref is refused as stale like a changed dialog.
final class ClientDialogRegistry: @unchecked Sendable {
    static let shared = ClientDialogRegistry()

    private struct Entry {
        let ref: String
        let element: AXUIElement
        let contentKey: [String]
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let capacity = 16

    func register(_ snapshot: AccessibilityChannel.ClientDialogSnapshot) -> String {
        let ref = "dlg_" + UUID().uuidString.lowercased()
        lock.lock()
        defer { lock.unlock() }
        entries.append(Entry(ref: ref, element: snapshot.element, contentKey: snapshot.contentKey))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        return ref
    }

    /// Whether `ref` was issued for the dialog in `snapshot`: the same AX element with the same
    /// owner, title, message and buttons.
    func matches(_ ref: String, _ snapshot: AccessibilityChannel.ClientDialogSnapshot) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries.first(where: { $0.ref == ref }) else { return false }
        return CFEqual(entry.element, snapshot.element) && entry.contentKey == snapshot.contentKey
    }

    func isKnown(_ ref: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries.contains { $0.ref == ref }
    }

    func consume(_ ref: String) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll { $0.ref == ref }
    }
}

enum ClientDialogCommands {
    static func state(
        runtime: AXLogicProElements.Runtime = .production,
        registry: ClientDialogRegistry = .shared
    ) -> CallTool.Result {
        switch AccessibilityChannel.readClientDialog(runtime: runtime) {
        case .unreadable(let reason):
            return toolStateCResult(
                .readbackUnavailable,
                hint: "The open dialog could not be read completely; retry system.dialog_state.",
                extras: ["operation": "system.dialog_state", "unreadable_reason": reason]
            )
        case .none:
            return structured(["operation": .string("system.dialog_state"), "open": .bool(false),
                               "success": .bool(true), "state": .string("A"), "write_attempted": .bool(false)])
        case .dialog(let snapshot):
            let ref = registry.register(snapshot)
            var body = describe(snapshot)
            body["operation"] = .string("system.dialog_state")
            body["open"] = .bool(true)
            body["dialog_ref"] = .string(ref)
            body["success"] = .bool(true)
            body["state"] = .string("A")
            body["write_attempted"] = .bool(false)
            return structured(body)
        }
    }

    static func respond(
        params: [String: Value],
        runtime: AXLogicProElements.Runtime = .production,
        registry: ClientDialogRegistry = .shared,
        closeDeadline: Duration = .seconds(3)
    ) async -> CallTool.Result {
        let operation = "system.dialog_respond"
        let ref = stringParam(params, "dialog_ref")
        let choice = stringParam(params, "button")
        guard !ref.isEmpty, !choice.isEmpty else {
            return toolInvalidParamsResult(
                "dialog_respond needs dialog_ref (from system.dialog_state) and button (a role: default, cancel, destructive; or a label as dialog_state reported it).",
                extras: ["operation": operation]
            )
        }
        let confirm: Bool
        switch strictBoolParam(params, "confirm") {
        case .missing: confirm = false
        case .value(let value): confirm = value
        case .invalid:
            return toolInvalidParamsResult("confirm must be a boolean.", extras: ["operation": operation])
        }
        func stale(_ why: String) -> CallTool.Result {
            toolStateCResult(
                .dialogNotFound,
                hint: "The dialog this dialog_ref was issued for is not the one open now. Call system.dialog_state again.",
                extras: ["operation": operation, "refusal": "stale_dialog_ref", "stale_reason": why, "write_attempted": false]
            )
        }
        guard registry.isKnown(ref) else { return stale("unknown_ref") }
        let snapshot: AccessibilityChannel.ClientDialogSnapshot
        switch AccessibilityChannel.readClientDialog(runtime: runtime) {
        case .unreadable(let reason):
            return toolStateCResult(
                .readbackUnavailable,
                hint: "The open dialog could not be read completely, so it was not answered.",
                extras: ["operation": operation, "unreadable_reason": reason, "write_attempted": false]
            )
        case .none:
            registry.consume(ref)
            return stale("no_dialog_open")
        case .dialog(let current):
            snapshot = current
        }
        guard registry.matches(ref, snapshot) else { return stale("different_dialog") }

        let roleMatches = ClientDialogButtonRoleName(rawValue: choice).map { name in
            snapshot.buttons.filter { $0.role.rawValue == name.rawValue }
        } ?? []
        let labelMatches = snapshot.buttons.filter { $0.label == choice }
        let candidates = roleMatches.isEmpty ? labelMatches : (labelMatches.isEmpty ? roleMatches : roleMatches + labelMatches)
        let distinct = candidates.reduce(into: [AccessibilityChannel.ClientDialogButton]()) { acc, button in
            if !acc.contains(where: { CFEqual($0.element, button.element) }) { acc.append(button) }
        }
        guard !distinct.isEmpty else {
            return toolInvalidParamsResult(
                "No button on this dialog has that role or label.",
                extras: ["operation": operation, "refusal": "button_not_found", "write_attempted": false,
                         "buttons": snapshot.buttons.map { ["label": $0.label, "role": $0.role.rawValue] }]
            )
        }
        guard distinct.count == 1, let button = distinct.first else {
            return toolInvalidParamsResult(
                "More than one button matches; choose by label.",
                extras: ["operation": operation, "refusal": "button_ambiguous", "write_attempted": false,
                         "buttons": snapshot.buttons.map { ["label": $0.label, "role": $0.role.rawValue] }]
            )
        }
        if button.role == .destructive, !confirm {
            return toolStateCResult(
                .consentRequired,
                hint: "This button is destructive. Repeat the call with confirm: true to press it.",
                extras: ["operation": operation, "refusal": "confirmation_required", "write_attempted": false,
                         "button": button.label, "role": button.role.rawValue]
            )
        }
        registry.consume(ref)
        switch AXHelpers.performActionResult(button.element, kAXPressAction as String, runtime: runtime.ax) {
        case .failure(let error):
            return toolStateCResult(
                .axWriteFailed,
                hint: "Logic did not accept the press.",
                extras: ["operation": operation, "write_attempted": true, "ax_status": error.diagnosticLabel,
                         "button": button.label, "role": button.role.rawValue]
            )
        case .success:
            break
        }
        // Readback: the dialog that was answered is no longer the one open. Another dialog (Logic
        // can chain them) does not count as this one still being open.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: closeDeadline)
        var closed = false
        var lastReadable = true
        while true {
            switch AccessibilityChannel.readClientDialog(runtime: runtime) {
            case .none:
                closed = true
                lastReadable = true
            case .dialog(let current):
                closed = !CFEqual(current.element, snapshot.element)
                lastReadable = true
            case .unreadable:
                lastReadable = false
            }
            if closed || clock.now >= deadline { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let body: [String: Value] = [
            "operation": .string(operation),
            "success": .bool(closed),
            "pressed": .string(button.label),
            "role": .string(button.role.rawValue),
            "dialog_closed": .bool(closed),
            "readback_readable": .bool(lastReadable),
        ]
        return toolTextResult(text: encodeValue(body), structured: .object(body), isError: !closed)
    }

    private enum ClientDialogButtonRoleName: String {
        case `default`, cancel, destructive
    }

    private static func describe(_ snapshot: AccessibilityChannel.ClientDialogSnapshot) -> [String: Value] {
        [
            "owner": .string(snapshot.owner),
            "owner_window": .string(snapshot.ownerWindowTitle),
            "title": .string(snapshot.title),
            "message": .string(snapshot.message),
            "buttons": .array(snapshot.buttons.map { button in
                .object([
                    "label": .string(button.label),
                    "role": .string(button.role.rawValue),
                    "requires_confirm": .bool(button.role == .destructive),
                ])
            }),
        ]
    }

    private static func structured(_ body: [String: Value]) -> CallTool.Result {
        toolTextResult(text: encodeValue(body), structured: .object(body))
    }

    private static func encodeValue(_ body: [String: Value]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(Value.object(body)),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}
