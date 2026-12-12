// Pure matching and action selection shared by the AX probe and its offline fixtures.
import Foundation

struct Row: Codable, Equatable {
    let surface: String
    let path: String
    let role: String
    let subrole: String?
    let title: String?
    let description: String?
    let help: String?
    let value: String?
    let identifier: String?
    let enabled: Bool?

    var key: WindowKey { WindowKey(role: role, subrole: subrole ?? "", title: title ?? "") }
}

struct WindowKey: Codable, Equatable {
    let role: String
    let subrole: String
    let title: String
}

struct SurfaceIdentity: Decodable {
    struct Control: Decodable {
        let role: String
        let identifier: String?
        let title: String?
        let subrole: String?
        let value: String?

        func matches(_ row: Row) -> Bool {
            row.role == role && (identifier != nil || title != nil || subrole != nil || value != nil)
                && (subrole == nil || row.subrole == subrole)
                && (value == nil || row.value == value)
                && (identifier == nil || row.identifier == identifier)
                && (title == nil || row.title == title)
        }
    }

    let role: String
    let subrole: String
    let identifier: String?
    let title: String?
    let title_suffix: String?
    let title_prefix: String?
    let description: String?
    let control: Control?
    let witnesses: [Control]?

    func matches(_ root: Row) -> Bool {
        guard ["AXWindow", "AXSheet"].contains(role), root.role == role, root.key.subrole == subrole,
              identifier == nil || root.identifier == identifier,
              title == nil || title == root.title,
              description == nil || description == root.description else { return false }
        if let prefix = title_prefix {
            return control != nil && !prefix.isEmpty
                && (root.key.title == prefix || root.key.title.hasPrefix(prefix + " – "))
        }
        if let suffix = title_suffix {
            let ending = " - " + suffix
            return !suffix.isEmpty && root.key.title.hasSuffix(ending) && root.key.title.count > ending.count
        }
        return title?.isEmpty == false || description?.isEmpty == false || (identifier != nil && control != nil)
    }

    func accepts(_ rows: [Row]) -> Bool {
        guard let root = rows.first, matches(root) else { return false }
        let descendants = rows.dropFirst()
        guard descendants.allSatisfy({
            $0.surface == root.surface && $0.path.hasPrefix(root.path + "/AX")
                && !Self.isSurface($0.role)
        }) else { return false }
        let checks = (control.map { [$0] } ?? []) + (witnesses ?? [])
        return checks.allSatisfy { descendants.filter($0.matches).count == 1 }
    }

    static func isSurface(_ role: String) -> Bool {
        ["AXWindow", "AXSheet", "AXMenu", "AXAlert", "AXDialog", "AXPopover"].contains(role)
    }
}

struct Surface<Handle> {
    let element: Handle
    let root: Row
}

struct NavigationResult: Encodable {
    var opened = false
    var restored = false
    var error: String?
    var before: [WindowKey] = []
    var after: [WindowKey] = []
    var appeared: [WindowKey] = []
    var closed_by: [String] = []
    var census: [Row] = []
}

/// Only stem export needs open ancestors. A different handle at any level revokes the command.
/// On failure, unwind only the exact menus that this call tried to open.
func invokeMenu<Handle>(
    pick: Bool, resolve: () -> [Handle]?, same: (Handle, Handle) -> Bool,
    begin: (Handle) -> Handle?, dismiss: (Handle) -> Void,
    choose: (Handle, Bool) -> Bool
) -> Bool {
    guard let chain = resolve(), let leaf = chain.last else { return false }
    guard pick else { return choose(leaf, false) }
    guard chain.count == 3 else { return false }
    var opened: [Handle] = []
    defer { for menu in opened.reversed() { dismiss(menu) } }
    for ancestor in chain.dropLast() {
        guard let menu = begin(ancestor) else { return false }
        opened.append(menu)
        guard let current = resolve(), current.elementsEqual(chain, by: same) else { return false }
    }
    guard choose(leaf, true) else { return false }
    opened.removeAll()
    return true
}

/// Resolve one owned, non-default dismissal action. Never substitute an arbitrary button.
func dismissal<Handle>(
    identifier: String?, cancel: () -> Handle?, named: () -> Handle?, close: () -> Handle?,
    matchesDefault: (Handle) -> Bool, owned: (Handle) -> Bool
) -> (Handle, String)? {
    let button: Handle
    let method: String
    if let action = cancel() {
        (button, method) = (action, "AXCancelButton")
    } else if ["open-panel", "save-panel"].contains(identifier ?? "") {
        guard let action = named() else { return nil }
        (button, method) = (action, "CancelButton")
    } else if let action = close() {
        (button, method) = (action, "AXCloseButton")
    } else { return nil }
    return owned(button) && !matchesDefault(button) ? (button, method) : nil
}

/// The AX handle identifies a particular window even when another has the same title.
/// A second baseline window, a replaced handle or any extra surface ends the step.
func navigate<Handle>(
    expecting identity: SurfaceIdentity,
    same: @escaping (Handle, Handle) -> Bool,
    surfaces: @escaping () -> [Surface<Handle>]?,
    open: () -> Bool,
    read: @escaping (Surface<Handle>) -> [Row]?,
    close: (Surface<Handle>, () -> Bool) -> String?,
    wait: (Double) -> Void
) -> NavigationResult {
    var result = NavigationResult()
    guard let before = surfaces(), before.count == 1, let main = before.first,
          main.root.role == "AXWindow", main.root.subrole == "AXStandardWindow" else {
        result.error = "Expected one project window without a sheet"
        return result
    }
    result.before = [main.root.key]
    func original(_ window: Surface<Handle>) -> Bool {
        same(main.element, window.element) && main.root.key == window.root.key
    }
    func singleNew(_ current: [Surface<Handle>]) -> Surface<Handle>? {
        guard current.count == 2, current.contains(where: original),
              let new = current.first(where: { !same(main.element, $0.element) }),
              identity.matches(new.root) else { return nil }
        return new
    }
    let pressed = open()
    guard let current = surfaces() else {
        result.error = "Cannot inspect the windows after opening"
        return result
    }
    result.after = current.map { $0.root.key }
    if current.count == 1, original(current[0]) {
        result.restored = true
        result.error = pressed ? "No surface appeared" : "Menu command unavailable"
        return result
    }
    guard pressed, let candidate = singleNew(current),
          let rows = read(candidate), rows.first == candidate.root, identity.accepts(rows) else {
        result.error = "Unexpected surface or missing controls. Stopped without closing anything"
        return result
    }
    func stillMatched() -> Bool {
        guard let now = surfaces(), let check = singleNew(now) else { return false }
        guard same(candidate.element, check.element), candidate.root == check.root,
              let current = read(check), current.first == check.root else { return false }
        return identity.accepts(current)
    }
    guard stillMatched(), let action = close(candidate, stillMatched) else {
        result.error = "Cannot safely close the identified surface"
        return result
    }
    result.closed_by = [action]
    for _ in 0..<12 {
        wait(0.5)
        guard let after = surfaces() else { break }
        result.after = after.map { $0.root.key }
        if after.count == 1, original(after[0]) {
            result.opened = true
            result.restored = true
            result.appeared = [candidate.root.key]
            result.census = rows
            return result
        }
        guard let pending = singleNew(after), same(candidate.element, pending.element) else { break }
    }
    result.error = "The original project window was not restored"
    return result
}
