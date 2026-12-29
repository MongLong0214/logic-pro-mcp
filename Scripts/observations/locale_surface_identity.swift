// Surface traversal, matching and action selection shared by the AX probe and its offline fixtures.
import ApplicationServices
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
    var fixtureDocument: Bool? = nil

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
        let count: Int?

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
    let cancel: Control?
    var checks: [Control] { (control.map { [$0] } ?? []) + (witnesses ?? []) }
    let stem_options: Bool?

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
            let project = LogicProbeIdentity.fixture.deletingPathExtension().lastPathComponent
            return !suffix.isEmpty && !project.isEmpty && root.key.title == project + " - " + suffix
                && root.fixtureDocument != false
        }
        return title?.isEmpty == false || description?.isEmpty == false || (identifier != nil && control != nil)
    }

    static func isFilePanel(_ identifier: String?) -> Bool {
        identifier == "open-panel" || identifier == "save-panel"
    }

    func accepts(_ rows: [Row]) -> Bool {
        guard let root = rows.first, matches(root) else { return false }
        let descendants = rows.dropFirst()
        guard descendants.allSatisfy({
            $0.surface == root.surface && $0.path.hasPrefix(root.path + "/AX")
                && !LogicProbeIdentity.isSurface($0.role)
        }) else { return false }
        if Self.isFilePanel(root.identifier) {
            let named = descendants.filter { $0.identifier == "CancelButton" }
            guard named.count == 1, named.first?.role == "AXButton", named.first?.enabled == true else {
                return false
            }
        }
        if let cancel, cancel.role != "AXButton" || descendants.filter(cancel.matches).count != 1 {
            return false
        }
        if stem_options == true {
            let popups = descendants.filter { $0.role == "AXPopUpButton" }
            let named = popups.filter { !($0.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard popups.count == 6, named.count == 1, named.first?.identifier == "where popup" else { return false }
        }
        return checks.allSatisfy { control in
            let count = control.count ?? 1
            return count > 0 && descendants.filter(control.matches).count == count
        }
    }
}

struct Surface<Handle> {
    let element: Handle
    let root: Row
}

/// A failed identifier read is not the same as a supported node without an ID.
/// Only two explicit failures on this attribute let us visit descendants without
/// publishing the node, matching it by another attribute, or acting on it.
enum TraversalIdentifier: Equatable {
    case readable(String?)
    case traverseOnly

    static func read(
        scalar: (inout CFTypeRef?) -> AXError,
        batch: (inout CFArray?) -> AXError
    ) -> Self? {
        var raw: CFTypeRef?
        switch scalar(&raw) {
        case .success:
            guard let text = raw as? String else { return nil }
            return .readable(text)
        case .noValue, .attributeUnsupported:
            return raw == nil ? .readable(nil) : nil
        case .failure:
            var values: CFArray?
            guard raw == nil, batch(&values) == .success,
                  let items = values as? [AnyObject], items.count == 1,
                  CFGetTypeID(items[0]) == AXValueGetTypeID() else { return nil }
            let wrapped = items[0] as! AXValue
            var error = AXError.success
            guard AXValueGetType(wrapped) == .axError, AXValueGetValue(wrapped, .axError, &error),
                  error == .failure else { return nil }
            return .traverseOnly
        default: return nil
        }
    }
}

// Never walk the contents of a file browser or read a list of the user's projects.
let contentRoles: Set<String> = ["AXOutline", "AXTable", "AXBrowser"]

func readSurface<Handle>(
    _ target: Surface<Handle>, depth: Int, role: (Handle) -> String, children: (Handle) -> [Handle]?,
    identifier: (Handle) -> TraversalIdentifier?, attr: (Handle, String) -> CFTypeRef?,
    hasGap: (Handle) -> Bool = { _ in false }, actions: inout DismissalEvidence<Handle>
) -> [Row]? {
    let filePanel = SurfaceIdentity.isFilePanel(target.root.identifier)
    var rows = [target.root]
    func walk(_ parent: Handle, path: String, remaining: Int) -> Bool {
        if remaining < 0 || contentRoles.contains(role(parent)) { return true }
        guard let contents = children(parent) else { return false }
        for child in contents {
            let kind = role(child)
            if kind == "?", hasGap(child) {
                actions.excludeFromDismissal(child)
                continue
            }
            guard kind != "?", !LogicProbeIdentity.isSurface(kind), let result = identifier(child) else { return false }
            let component = "\(path)/\(kind)"
            guard case let .readable(id) = result else {
                actions.excludeFromDismissal(child)
                guard walk(child, path: component, remaining: remaining - 1) else { return false }
                continue
            }
            func text(_ key: String) -> String? { attr(child, key) as? String }
            let title = text(kAXTitleAttribute as String)
            let description = text(kAXDescriptionAttribute as String)
            let help = text(kAXHelpAttribute as String)
            let setting = kind == "AXPopUpButton" && id == "_NS:317" && target.root.surface == "project.export"
            let value = !filePanel || setting ? text(kAXValueAttribute as String) : nil
            let next = component + LogicProbeIdentity.pathDetail(description, identifier: id)
            let subrole = text(kAXSubroleAttribute as String)
            if title != nil || description != nil || help != nil || value != nil || id != nil || subrole == "AXSearchField" {
                let row = Row(surface: target.root.surface, path: next, role: kind, subrole: subrole,
                              title: title, description: description, help: help, value: value, identifier: id,
                              enabled: attr(child, kAXEnabledAttribute as String) as? Bool)
                if hasGap(child) {
                    actions.excludeFromDismissal(child)
                } else {
                    actions.observe(child, row: row)
                    rows.append(row)
                }
            }
            guard walk(child, path: next, remaining: remaining - 1) else { return false }
        }
        return true
    }
    return walk(target.element, path: target.root.path, remaining: depth) ? rows : nil
}

struct NavigationResult: Encodable {
    var gaps: [String] = []
    var opened = false
    var restored = false
    var error: String?
    var before: [WindowKey] = []
    var after: [WindowKey] = []
    var appeared: [WindowKey] = []
    var closed_by: [String] = []
    var census: [Row] = []
}

func matchesMenuSelector(_ selector: String?, expected: String?) -> Bool {
    selector != "makeKeyAndOrderFront:" && selector != "_openRecentDocument:"
        && selector == expected
}

/// Follow the exact path from this launch's census. A separator has no title.
/// Never descend into a different menu to resolve a sibling's command.
func resolveMenuPath<Handle>(
    _ path: String, bar: Handle, children: (Handle) -> [Handle]?,
    role: (Handle) -> String, title: (Handle) -> String?
) -> [Handle]? {
    var prefix = "AXMenuBar"
    var current = bar
    var chain: [Handle] = []
    for _ in 0..<32 {
        guard let items = children(current) else { return nil }
        var match: (Handle, String, String)?
        for item in items {
            let kind = role(item)
            guard kind != "?" else { return nil }
            guard ["AXMenuBarItem", "AXMenu", "AXMenuItem"].contains(kind) else { continue }
            let name = title(item)
            if kind != "AXMenu" && (name?.isEmpty != false) { continue }
            let segment = "\(prefix)/\(kind)" + LogicProbeIdentity.pathTitle(name)
            guard path == segment || path.hasPrefix(segment + "/AX") else { continue }
            guard match == nil else { return nil }
            match = (item, kind, segment)
        }
        guard let (item, kind, segment) = match else { return nil }
        if kind != "AXMenu" { chain.append(item) }
        if path == segment { return kind == "AXMenuItem" ? chain : nil }
        current = item
        prefix = segment
    }
    return nil
}

/// A command can succeed, be unavailable with a restored menu bar, or leave an unknown state.
/// Own a popup only after one new Logic window appears for an ancestor we just pressed.
func invokeMenu<Handle>(
    pick: Bool, deferred: Bool = false, resolve: () -> [Handle]?, same: (Handle, Handle) -> Bool,
    popups: () -> Set<Int>?, submenu: (Handle) -> Handle?,
    press: (Handle) -> Bool, dismiss: (Handle) -> Bool,
    readyToAct: () -> Bool, choose: (Handle, Bool) -> Bool, wait: () -> Void
) -> Bool? {
    guard popups()?.isEmpty == true else { return nil }
    guard let chain = resolve(), let leaf = chain.last,
          (deferred ? (pick && chain.count == 2) : (!pick || chain.count == 3)) else { return false }
    var owned: [(owner: Handle, menu: Handle, number: Int)] = []

    func settled(after initial: Set<Int>) -> Set<Int>? {
        for _ in 0..<12 {
            wait()
            guard let now = popups() else { return nil }
            if now != initial { return now }
        }
        return initial
    }

    // A popup number can survive replacement of the underlying AX menu.
    // Keep the entire open chain bound before acting on any descendant.
    func matchesPrefix(_ numbers: Set<Int>) -> Bool {
        let prefix = owned.prefix(numbers.count)
        guard Set(prefix.map(\.number)) == numbers else { return false }
        for entry in prefix {
            guard let current = submenu(entry.owner), same(entry.menu, current) else { return false }
        }
        return true
    }

    func ownsMenus(_ numbers: Set<Int>) -> Bool {
        matchesPrefix(numbers) && popups() == numbers
    }

    func restore() -> Bool? {
        guard var remaining = popups() else { return nil }
        while !remaining.isEmpty {
            guard readyToAct(), ownsMenus(remaining), let last = owned.prefix(remaining.count).last,
                  dismiss(last.menu),
                  let next = settled(after: remaining), next.isStrictSubset(of: remaining) else { return nil }
            remaining = next
        }
        return false
    }

    if pick {
        for ancestor in chain.dropLast(deferred ? 0 : 1) {
            let before = Set(owned.map(\.number))
            guard readyToAct(), let current = resolve(), current.elementsEqual(chain, by: same),
                  readyToAct(), let menu = submenu(ancestor), ownsMenus(before),
                  press(ancestor) else { return restore() }
            guard let now = settled(after: before) else { return nil }
            guard now.count == before.count + 1, now.isSuperset(of: before),
                  let added = now.subtracting(before).first else { return restore() }
            owned.append((ancestor, menu, added))
        }
    }
    // Readiness can outlive the original path. Repeat the same selector and
    // shortcut checks for direct presses as well as picks in open menus.
    let expected = Set(owned.map(\.number))
    guard popups() == expected, readyToAct(),
          let current = resolve(), current.elementsEqual(chain, by: same),
          readyToAct(), ownsMenus(expected), choose(leaf, pick) else { return restore() }
    for _ in 0..<12 {
        wait()
        guard let now = popups() else { return nil }
        if now.isEmpty { return true }
        // Menus can close together or from the leaf up. Once a popup disappears,
        // never reclaim its number, even if a later cleanup sees it again.
        guard matchesPrefix(now) else { return nil }
        owned.removeLast(owned.count - now.count)
    }
    return restore()
}

/// Keep the actual handles from every matching read until the close attempt.
/// A stale AXCancelButton or AXCloseButton must never press a witness.
struct DismissalEvidence<Handle> {
    let identity: SurfaceIdentity
    private var excluded: [Handle] = []
    private var cancels: [Handle] = []

    init(_ identity: SurfaceIdentity) { self.identity = identity }

    mutating func excludeFromDismissal(_ element: Handle) { excluded.append(element) }

    mutating func observe(_ element: Handle, row: Row) {
        if identity.checks.contains(where: { $0.matches(row) }) || row.identifier == "OKButton" {
            excludeFromDismissal(element)
        }
        if identity.cancel?.matches(row) == true
            || (SurfaceIdentity.isFilePanel(identity.identifier) && row.identifier == "CancelButton") {
            cancels.append(element)
        }
    }

    func permits(_ button: Handle, same: (Handle, Handle) -> Bool) -> Bool {
        guard !excluded.contains(where: { same($0, button) }) else { return false }
        if identity.cancel == nil && !SurfaceIdentity.isFilePanel(identity.identifier) { return true }
        return !cancels.isEmpty && cancels.allSatisfy { same($0, button) }
    }
}

/// Resolve one owned, non-default dismissal action. Never substitute an arbitrary button.
func dismissal<Handle>(
    identifier: String?, same: (Handle, Handle) -> Bool,
    cancel: () -> Handle?, named: () -> Handle?, close: () -> Handle?,
    matchesDefault: (Handle) -> Bool, owned: (Handle) -> Bool, permitted: (Handle) -> Bool
) -> (Handle, String)? {
    let button: Handle
    let method: String
    let advertised = cancel()
    if SurfaceIdentity.isFilePanel(identifier) {
        // A panel also exposes an independent CancelButton. Missing, duplicated
        // or conflicting controls must never fall back to another action.
        guard let action = named(), advertised.map({ same($0, action) }) ?? true else { return nil }
        (button, method) = (action, advertised == nil ? "CancelButton" : "AXCancelButton")
    } else if let action = advertised {
        (button, method) = (action, "AXCancelButton")
    } else if let action = close() {
        (button, method) = (action, "AXCloseButton")
    } else { return nil }
    return owned(button) && permitted(button) && !matchesDefault(button) ? (button, method) : nil
}

/// Repeat the full resolution after checking the surface and foreground process.
/// Only the last, independently verified handle reaches the action.
func pressDismissal<Handle>(
    resolve: () -> (Handle, String)?, stillMatched: () -> Bool, stillPresent: () -> Bool,
    same: (Handle, Handle) -> Bool, press: (Handle) -> Bool
) -> String? {
    guard let (button, method) = resolve(), stillMatched(),
          let (last, how) = resolve(), how == method, same(button, last),
          stillPresent(), press(last) else { return nil }
    return how
}

/// The AX handle identifies a particular window even when another has the same title.
/// A second baseline window, a replaced handle or any extra surface ends the step.
func navigate<Handle>(
    expecting identity: SurfaceIdentity,
    same: @escaping (Handle, Handle) -> Bool,
    surfaces: @escaping () -> [Surface<Handle>]?,
    open: () -> Bool?,
    read: @escaping (Surface<Handle>) -> [Row]?,
    close: (Surface<Handle>, () -> Bool, () -> Bool) -> String?,
    cleanup: ((Surface<Handle>, () -> Bool) -> String?)? = nil,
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
    guard let pressed = open() else {
        result.error = "Cannot establish menu ownership and restoration"
        return result
    }
    guard let current = surfaces() ?? surfaces() else {
        result.error = "Cannot inspect the windows after opening"
        return result
    }
    result.after = current.map { $0.root.key }
    if current.count == 1, original(current[0]) {
        result.restored = true
        result.error = pressed ? "No surface appeared" : "Menu command unavailable"
        return result
    }
    guard pressed, let candidate = singleNew(current) else {
        result.error = "Unexpected surface or missing controls. Stopped without closing anything"
        return result
    }
    func retainedSurface() -> Surface<Handle>? {
        guard let now = surfaces(), let check = singleNew(now),
              same(candidate.element, check.element), candidate.root == check.root else { return nil }
        return check
    }
    // Another sheet can appear during either the control traversal or the
    // final button lookup. Repeat only the window census after each.
    func stillPresent() -> Bool { retainedSurface() != nil }
    func stillMatched() -> Bool {
        guard let check = retainedSurface(), let current = read(check),
              current.first == check.root, identity.accepts(current) else { return false }
        return stillPresent()
    }
    let rows = read(candidate)
    let verified = rows.map { $0.first == candidate.root && identity.accepts($0) } == true
    var action = verified && stillMatched() ? close(candidate, stillMatched, stillPresent) : nil
    let measured = action != nil
    if !measured, let cleanup, stillPresent() {
        // A failed reading can never supply evidence. Only the retained handle
        // and a separately verified dismissal are eligible for recovery.
        action = cleanup(candidate, stillPresent)
        result.error = "Surface reading failed; attempted cleanup of the original element"
    }
    guard let action else {
        result.error = "Cannot safely close the identified surface"
        return result
    }
    result.closed_by = [action]
    for _ in 0..<12 {
        wait(0.5)
        guard let after = surfaces() else { break }
        result.after = after.map { $0.root.key }
        if after.count == 1, original(after[0]) {
            result.opened = measured
            result.restored = true
            result.appeared = [candidate.root.key]
            result.census = measured ? (rows ?? []) : []
            return result
        }
        guard let pending = singleNew(after), same(candidate.element, pending.element) else { break }
    }
    result.error = "The original project window was not restored"
    return result
}
