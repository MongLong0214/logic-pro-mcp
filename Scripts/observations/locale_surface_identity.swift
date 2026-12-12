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

        func matches(_ row: Row) -> Bool {
            row.role == role && (identifier != nil || title != nil)
                && (identifier == nil || row.identifier == identifier)
                && (title == nil || row.title == title)
        }
    }

    let role: String
    let subrole: String
    let identifier: String?
    let title: String?
    let title_suffix: String?
    let description: String?
    let control: Control?

    func matches(_ root: Row) -> Bool {
        guard ["AXWindow", "AXSheet"].contains(role), root.role == role, root.key.subrole == subrole,
              identifier == nil || root.identifier == identifier,
              title == nil || title == root.title,
              description == nil || description == root.description else { return false }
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
        guard let control else { return true }
        return descendants.filter(control.matches).count == 1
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

/// The AX handle identifies a particular window even when another has the same title.
/// A second baseline window, a replaced handle or any extra surface ends the step.
func navigate<Handle>(
    expecting identity: SurfaceIdentity,
    same: (Handle, Handle) -> Bool,
    surfaces: () -> [Surface<Handle>]?,
    open: () -> Bool,
    read: (Surface<Handle>) -> [Row]?,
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
        return same(candidate.element, check.element) && candidate.root == check.root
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
