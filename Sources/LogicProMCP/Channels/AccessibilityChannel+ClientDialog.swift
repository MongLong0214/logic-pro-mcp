import ApplicationServices
import Foundation
import MCP

/// #1696: `system.dialog_state` reads the modal Logic is showing; `system.dialog_respond` presses one
/// of its buttons, but only on the exact dialog a `dialog_ref` was issued for.
///
/// The dialog comes from `clientDialogScan`, which uses the reconciler's own sheet and top-level
/// scans. A ref is bound to the dialog element, the window it belongs to and each button element
/// (all by `CFEqual`), plus the title, message and labels. Roles come from the dialog's
/// `AXDefaultButton` and `AXCancelButton` attributes, never from label text, so they read the same in
/// every Logic locale. A role says which control is the default; it says nothing about what pressing
/// it does, so every button except the AX cancel button needs `confirm: true`.
extension AccessibilityChannel {

    enum ClientDialogButtonRole: String, Sendable {
        case `default`
        case cancel
        case other
    }

    struct ClientDialogButton {
        let element: AXUIElement
        let label: String
        let role: ClientDialogButtonRole

        /// Only the cancel button is known not to act; everything else needs explicit consent.
        var requiresConfirm: Bool { role != .cancel }
    }

    struct ClientDialogSnapshot {
        let element: AXUIElement
        /// The window the sheet is attached to, or the modal window itself.
        let host: AXUIElement
        /// `sheet` or `window`.
        let owner: String
        /// Title of the window a sheet is attached to; empty for a top-level dialog.
        let ownerWindowTitle: String
        let title: String
        let message: String
        let buttons: [ClientDialogButton]

        var contentKey: [String] {
            [owner, ownerWindowTitle, title, message] + buttons.map { "\($0.role.rawValue)\u{1F}\($0.label)" }
        }
    }

    enum ClientDialogRead {
        case none
        case dialog(ClientDialogSnapshot)
        case unreadable(String)
    }

    static func readClientDialog(runtime: AXLogicProElements.Runtime = .production) -> ClientDialogRead {
        let scan = clientDialogScan(runtime: runtime)
        if case .unreadable(let failure) = scan { return .unreadable(failure.wireReason) }
        guard let candidate = scan.current else { return .none }
        return readClientDialog(candidate, runtime: runtime)
    }

    static func readClientDialog(
        _ candidate: ClientDialogCandidate,
        runtime: AXLogicProElements.Runtime
    ) -> ClientDialogRead {
        let element = candidate.element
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
        guard let title = text(element, kAXTitleAttribute as String, ax) else {
            return .unreadable("dialog_title_unreadable")
        }
        var ownerWindowTitle = ""
        if candidate.isSheet {
            guard let hostTitle = text(candidate.host, kAXTitleAttribute as String, ax) else {
                return .unreadable("dialog_owner_title_unreadable")
            }
            ownerWindowTitle = hostTitle
        }
        let classified = buttons.map { button -> ClientDialogButton in
            let role: ClientDialogButtonRole
            if let cancelButton, CFEqual(cancelButton, button.element) {
                role = .cancel
            } else if let defaultButton, CFEqual(defaultButton, button.element) {
                role = .default
            } else {
                role = .other
            }
            return ClientDialogButton(element: button.element, label: button.title, role: role)
        }
        return .dialog(ClientDialogSnapshot(
            element: element,
            host: candidate.host,
            owner: candidate.isSheet ? "sheet" : "window",
            ownerWindowTitle: ownerWindowTitle,
            title: title,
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
        case .failure(let error) where isAbsence(error):
            return .success(nil)
        case .failure(let error):
            return .failure(error)
        }
    }

    /// A string attribute that binds a ref: absent reads as empty, a failed read is nil (never "").
    private static func text(_ element: AXUIElement, _ attribute: String, _ runtime: AXHelpers.Runtime) -> String? {
        switch AXHelpers.getAttributeResult(element, attribute, runtime: runtime)
            as Result<String?, AXHelpers.AXStatusError> {
        case .success(let value):
            return (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        case .failure(let error) where isAbsence(error):
            return ""
        case .failure:
            return nil
        }
    }

    private static func isAbsence(_ error: AXHelpers.AXStatusError) -> Bool {
        error.raw == AXError.attributeUnsupported.rawValue || error.raw == AXError.noValue.rawValue
    }

    /// The dialog's text in AX order: every `AXStaticText` value outside its buttons. nil when any
    /// read failed, so a partial message never binds a `dialog_ref`.
    private static func staticTexts(of element: AXUIElement, depth: Int, runtime: AXHelpers.Runtime) -> [String]? {
        guard depth < 6 else { return [] }
        let children: [AXUIElement]
        switch AXHelpers.childrenResult(element, runtime: runtime) {
        case .success(let observed):
            children = observed
        case .failure(let error) where isAbsence(error):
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
                guard let value = text(child, kAXValueAttribute as String, runtime) else { return nil }
                if !value.isEmpty { texts.append(value) }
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
        let host: AXUIElement
        let buttons: [AXUIElement]
        let contentKey: [String]
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let capacity = 16

    func register(_ snapshot: AccessibilityChannel.ClientDialogSnapshot) -> String {
        let ref = "dlg_" + UUID().uuidString.lowercased()
        lock.lock()
        defer { lock.unlock() }
        entries.append(Entry(ref: ref, element: snapshot.element, host: snapshot.host,
                             buttons: snapshot.buttons.map(\.element), contentKey: snapshot.contentKey))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
        return ref
    }

    enum Claim: Equatable {
        case claimed
        case unknown
        case differentDialog
    }

    /// Match and consume in one step: `ref` is claimed only if it was issued for the dialog in
    /// `snapshot` — the same dialog, host and button elements and the same text — and no other
    /// caller has claimed it.
    func claim(_ ref: String, _ snapshot: AccessibilityChannel.ClientDialogSnapshot) -> Claim {
        lock.lock()
        defer { lock.unlock() }
        guard let index = entries.firstIndex(where: { $0.ref == ref }) else { return .unknown }
        let entry = entries[index]
        let buttons = snapshot.buttons.map(\.element)
        guard CFEqual(entry.element, snapshot.element),
              CFEqual(entry.host, snapshot.host),
              entry.buttons.count == buttons.count,
              zip(entry.buttons, buttons).allSatisfy({ CFEqual($0, $1) }),
              entry.contentKey == snapshot.contentKey
        else { return .differentDialog }
        entries.remove(at: index)
        return .claimed
    }

    func isKnown(_ ref: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries.contains { $0.ref == ref }
    }

    func forget(_ ref: String) {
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
        for key in ["dialog_ref", "button", "label"] where params[key] != nil && params[key]?.stringValue == nil {
            return toolInvalidParamsResult("\(key) must be a string.", extras: ["operation": operation])
        }
        let ref = stringParam(params, "dialog_ref")
        let choice = stringParam(params, "button")
        let caption = stringParam(params, "label")
        guard !ref.isEmpty, !(choice.isEmpty && caption.isEmpty) else {
            return toolInvalidParamsResult(
                "dialog_respond needs dialog_ref (from system.dialog_state) and button (a role: default or cancel, or a label) or label (a label only); given both, they must name the same button.",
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
            registry.forget(ref)
            return stale("no_dialog_open")
        case .dialog(let current):
            snapshot = current
        }

        // Resolve the button on the dialog as read now; the claim below proves it is the dialog,
        // and these are the button elements, the ref was issued for.
        var byButton: [AccessibilityChannel.ClientDialogButton] = []
        if let role = AccessibilityChannel.ClientDialogButtonRole(rawValue: choice), role != .other {
            byButton = snapshot.buttons.filter { $0.role == role }
        }
        byButton += snapshot.buttons.filter { b in
            b.label == choice && !byButton.contains { CFEqual($0.element, b.element) }
        }
        let byCaption = snapshot.buttons.filter { $0.label == caption }
        let matches: [AccessibilityChannel.ClientDialogButton]
        if caption.isEmpty {
            matches = byButton
        } else if choice.isEmpty {
            matches = byCaption
        } else {
            matches = byCaption.filter { b in byButton.contains { CFEqual($0.element, b.element) } }
        }
        let listed: [[String: Any]] = snapshot.buttons.map {
            ["label": $0.label, "role": $0.role.rawValue, "requires_confirm": $0.requiresConfirm]
        }
        guard !matches.isEmpty else {
            return toolInvalidParamsResult(
                "No button on this dialog has that role or label.",
                extras: ["operation": operation, "refusal": "button_not_found", "write_attempted": false, "buttons": listed]
            )
        }
        guard matches.count == 1, let button = matches.first else {
            return toolInvalidParamsResult(
                "More than one button matches; choose one with the label parameter.",
                extras: ["operation": operation, "refusal": "button_ambiguous", "write_attempted": false, "buttons": listed]
            )
        }
        if button.requiresConfirm, !confirm {
            return toolStateCResult(
                .consentRequired,
                hint: "Only the dialog's cancel button can be pressed without consent. Repeat the call with confirm: true to press this one.",
                extras: ["operation": operation, "refusal": "confirmation_required", "write_attempted": false,
                         "button": button.label, "role": button.role.rawValue]
            )
        }
        switch registry.claim(ref, snapshot) {
        case .unknown: return stale("unknown_ref")
        case .differentDialog: return stale("different_dialog")
        case .claimed: break
        }
        guard OperationTraceContext.claimDeadlineEffect("dialog_press") else {
            return toolStateCResult(
                .cancelled,
                hint: "The deadline passed before the press; nothing was pressed.",
                extras: ["operation": operation, "refusal": "deadline_passed", "write_attempted": false]
            )
        }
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
        // Readback from complete scans only: the answered element must be gone. Another dialog that
        // the press opened is reported, never read as "closed".
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: closeDeadline)
        var answered = false
        var otherOpen = false
        while true {
            let scan = AccessibilityChannel.clientDialogScan(runtime: runtime)
            if case .complete(let all) = scan {
                answered = !all.contains { CFEqual($0.element, snapshot.element) }
                otherOpen = answered && !all.isEmpty
            }
            if answered || clock.now >= deadline { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let extras: [String: Any] = [
            "operation": operation,
            "pressed": button.label,
            "role": button.role.rawValue,
            "write_attempted": true,
            "dialog_answered": answered,
            "dialog_closed": answered && !otherOpen,
            "another_dialog_open": otherOpen,
        ]
        let text = answered
            ? HonestContract.encodeStateA(extras: extras)
            : HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras)
        return toolTextResult(text)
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
                    "requires_confirm": .bool(button.requiresConfirm),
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
