// Resolve a single menu command, including its parents when needed for export.
// Only a window or sheet matching the locale-specific plan may
// supply rows or receive a close. The caller checks the project independently.
import AppKit
import ApplicationServices
import Foundation

struct Spec: Decodable {
    struct Open: Decodable {
        let kind: String
        let path: String
        let char: String?
        let mods: Int?
        let identifier: String?
        let pick: Bool?
        let deferredTitle: String?
        let setupTitles: [String]?
        let settingsGroup: String?
    }
    let surface: String
    let identity: SurfaceIdentity
    let open: Open
    let settle: Double
    let depth: Int
}

// Only optional descendant reads can be missing. Inventory and dismissal
// errors invalidate the operation even when the missing attribute is optional.
final class ReadFailures {
    var gaps: [String] = []
    var elements: [AXUIElement] = []
    var strict = 0
    func record(_ element: AXUIElement, _ attribute: String, _ error: AXError, optional: Bool = false) {
        let message = "element #\(CFHash(element)), \(attribute), AX error \(error.rawValue)"
        if !gaps.contains(message) { gaps.append(message) }
        if optional { elements.append(element) } else { strict += 1 }
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}
let failures = ReadFailures()

func retryRead(_ read: (inout CFTypeRef?) -> AXError, _ value: inout CFTypeRef?) -> AXError {
    let end = Date().addingTimeInterval(2)
    while true {
        value = nil
        let status = read(&value)
        guard (status == .cannotComplete || status == .invalidUIElement), Date() < end else { return status }
        Thread.sleep(forTimeInterval: 0.05)
    }
}

func attribute(_ e: AXUIElement, _ a: String, optional: Bool) -> CFTypeRef? {
    var v: CFTypeRef?
    let status = retryRead({ AXUIElementCopyAttributeValue(e, a as CFString, &$0) }, &v)
    switch status {
    case .success: return v
    case .attributeUnsupported, .noValue: return nil
    default:
        failures.record(e, a, status, optional: optional)
        return nil
    }
}
func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? { attribute(e, a, optional: false) }
func str(_ e: AXUIElement, _ a: String) -> String? { attr(e, a) as? String }
func role(_ e: AXUIElement) -> String { str(e, kAXRoleAttribute as String) ?? "?" }

func element(_ root: AXUIElement, _ attribute: String) -> AXUIElement? {
    guard let value = attr(root, attribute) else { return nil }
    guard CFGetTypeID(value) == AXUIElementGetTypeID() else {
        failures.record(root, attribute, .illegalArgument)
        return nil
    }
    return (value as! AXUIElement)
}

func children(_ e: AXUIElement) -> [AXUIElement]? {
    let kind = role(e)
    guard kind != "?" else { return nil }
    return LogicProbeIdentity.children(inventory: ["AXWindow", "AXSheet", "AXMenuBar", "AXMenu"].contains(kind)) { value in
        let status = retryRead({ AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &$0) }, &value)
        if ![AXError.success, .attributeUnsupported, .noValue].contains(status) {
            failures.record(e, "AXChildren", status)
        }
        return status
    }
}

func menuChildren(_ parent: AXUIElement) -> [AXUIElement]? {
    guard let items = children(parent) else { return nil }
    return LogicProbeIdentity.menuEntries(items, below: role(parent))
}

let app = LogicProbeIdentity.running()
let identity = LogicProbeIdentity.read(app)
let environment = ProcessInfo.processInfo.environment
let expectedProcess = environment["LPM_CENSUS_PROCESS"]
if let expectedProcess, expectedProcess != identity.process
    || environment["LPM_CENSUS_VERSION"] != identity.version || environment["LPM_CENSUS_BUILD"] != identity.build {
    LogicProbeIdentity.refuse("Logic Pro has changed since the navigation-free census")
}
let ax = AXUIElementCreateApplication(app.processIdentifier)
let project = LogicProbeIdentity.fixtureWindow(in: ax)

typealias AXSurface = Surface<AXUIElement>

func surfaces(_ surface: String) -> [AXSurface]? {
    let prior = failures.strict
    guard let windows = attr(ax, kAXWindowsAttribute as String) as? [AXUIElement],
          windows.filter({ CFEqual(project, $0) }).count == 1, LogicProbeIdentity.isFixture(project) else { return nil }
    var result: [AXSurface] = []
    func append(_ e: AXUIElement, _ role: String) {
        let title = str(e, kAXTitleAttribute as String)
        let path = role + LogicProbeIdentity.pathTitle(title?.isEmpty == false ? title : nil)
        var root = Row(surface: surface, path: path, role: role, subrole: str(e, kAXSubroleAttribute as String),
                       title: title, description: str(e, kAXDescriptionAttribute as String), help: nil, value: nil,
                       identifier: str(e, kAXIdentifierAttribute as String), enabled: nil)
        if surface == "editor.step", !CFEqual(e, project), let document = attr(e, kAXDocumentAttribute as String) {
            root.fixtureDocument = LogicProbeIdentity.matchesFixture(document as? String, expected: LogicProbeIdentity.fixture)
        }
        result.append(AXSurface(element: e, root: root))
    }
    for window in windows where role(window) != "AXHelpTag" {
        guard role(window) == "AXWindow", let contents = children(window) else { return nil }
        append(window, "AXWindow")
        for child in contents {
            let kind = role(child)
            guard kind != "?" else { return nil }
            if LogicProbeIdentity.isSurface(kind) {
                guard kind == "AXSheet", CFEqual(project, window),
                      let parent = element(child, kAXParentAttribute as String), CFEqual(parent, window) else { return nil }
                append(child, kind)
            }
        }
    }
    return failures.strict == prior ? result : nil
}

func traversalIdentifier(_ element: AXUIElement) -> TraversalIdentifier? {
    var status = AXError.success
    let result = TraversalIdentifier.read(
        scalar: { value in
            status = retryRead({ AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &$0) }, &value)
            return status
        },
        batch: { AXUIElementCopyMultipleAttributeValues(element, [kAXIdentifierAttribute] as CFArray, [], &$0) }
    )
    if result == nil || result == .traverseOnly {
        failures.record(element, "AXIdentifier", status, optional: true)
        return .traverseOnly
    }
    return result
}

func menuBarRoot() -> AXUIElement? { element(ax, kAXMenuBarAttribute as String) }

// Some non-command menu entries return AXError.failure for AXTitle. They
// cannot supply a titled path. Keep every other AX read failure fatal.
func menuTitle(_ item: AXUIElement) -> String? {
    guard role(item) == "AXMenuItem" else { return str(item, kAXTitleAttribute as String) }
    var value: CFTypeRef?
    let status = retryRead({ AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &$0) }, &value)
    switch status {
    case .success: return value as? String
    case .noValue, .attributeUnsupported, .failure: return nil
    default: failures.record(item, "AXTitle", status); return nil
    }
}

/// A shortcut must still be unique and lead to the same leaf as the earlier menu census.
func setupItems(_ command: Spec.Open) -> [AXUIElement]? {
    guard let titles = command.setupTitles, titles.count == 2, let bar = menuBarRoot(),
          let group = resolveMenuPath(command.path, bar: bar, children: menuChildren,
                                      role: role, title: menuTitle)?.last,
          let menus = menuChildren(group), menus.count == 1,
          let items = menuChildren(menus[0]) else { return nil }
    let matches = items.filter { titles.contains(menuTitle($0) ?? "") }
    guard matches.count == 2, !CFEqual(matches[0], matches[1]),
          matches.compactMap(menuTitle).sorted() == titles.sorted(),
          matches.allSatisfy({ str($0, kAXIdentifierAttribute as String) == command.identifier })
    else { return nil }
    return matches
}

func menuPath(_ command: Spec.Open, candidate: AXUIElement?) -> [AXUIElement]? {
    if let candidate {
        guard setupItems(command)?.contains(where: { CFEqual(candidate, $0) }) == true else { return nil }
        return [candidate]
    }
    guard let bar = menuBarRoot(),
          let chain = resolveMenuPath(command.path, bar: bar, children: menuChildren, role: role, title: menuTitle),
          let leaf = chain.last else { return nil }
    let selector = str(leaf, kAXIdentifierAttribute as String)
    guard matchesMenuSelector(selector, expected: command.identifier) else { return nil }
    if command.kind == "menu-path" { return chain }
    guard command.kind == "menu-shortcut", let char = command.char, let mods = command.mods else { return nil }
    var found = false
    func unique(_ e: AXUIElement, depth: Int) -> Bool {
        guard depth <= 32, let entries = menuChildren(e) else { return false }
        for item in entries {
            let kind = role(item)
            guard kind != "?" else { return false }
            if kind == "AXMenuItem",
               str(item, "AXMenuItemCmdChar")?.lowercased() == char.lowercased(),
               attr(item, "AXMenuItemCmdModifiers") as? Int == mods {
                guard !found, CFEqual(item, leaf) else { return false }
                found = true
            }
            if !unique(item, depth: depth + 1) { return false }
        }
        return true
    }
    return unique(bar, depth: 0) && found ? chain : nil
}

// Cocoa Save and Open panels can expose a CancelButton without AXCancelButton.
func panelCancel(_ root: AXUIElement) -> AXUIElement? {
    var found: AXUIElement?
    func scan(_ e: AXUIElement, depth: Int) -> Bool {
        if contentRoles.contains(role(e)) { return true }
        guard depth < 16, let contents = children(e) else { return false }
        for child in contents {
            guard !LogicProbeIdentity.isSurface(role(child)) else { return false }
            if str(child, kAXIdentifierAttribute as String) == "CancelButton" {
                guard found == nil, role(child) == "AXButton" else { return false }
                found = child
            }
            if !scan(child, depth: depth + 1) { return false }
        }
        return true
    }
    return scan(root, depth: 0) ? found : nil
}

func ownedButton(_ button: AXUIElement, on root: AXUIElement) -> Bool {
    var pid: pid_t = 0
    guard AXUIElementGetPid(button, &pid) == .success, pid == app.processIdentifier,
          role(button) == "AXButton", attr(button, kAXEnabledAttribute as String) as? Bool == true,
          str(button, kAXIdentifierAttribute as String) != "OKButton" else { return false }
    var current = button
    for _ in 0..<20 {
        guard let parent = element(current, kAXParentAttribute as String) else { return false }
        if CFEqual(parent, root) { return true }
        if LogicProbeIdentity.isSurface(role(parent)) { return false }
        current = parent
    }
    return false
}

func closeSurface(_ target: AXSurface, closeOnly: Bool = false, stillMatched: () -> Bool,
                  stillPresent: () -> Bool, permitted: (AXUIElement) -> Bool) -> String? {
    let root = target.element
    let prior = failures.strict
    func resolve() -> (AXUIElement, String)? {
        dismissal(identifier: target.root.identifier, same: { CFEqual($0, $1) },
                  cancel: { closeOnly ? nil : element(root, "AXCancelButton") },
                  named: { panelCancel(root) }, close: { element(root, kAXCloseButtonAttribute as String) },
                  matchesDefault: { button in
                      guard let commit = element(root, kAXDefaultButtonAttribute as String) else { return false }
                      return CFEqual(commit, button)
                  }, owned: { ownedButton($0, on: root) }, permitted: permitted)
    }
    guard let method = pressDismissal(resolve: resolve, stillMatched: {
        guard stillMatched() else { return false }
        identity.confirm(app)
        return app.isActive && LogicProbeIdentity.isFixture(project)
    }, stillPresent: stillPresent, same: { CFEqual($0, $1) }, press: { button in
        failures.strict == prior && app.isActive && AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
    }) else { return nil }
    return "\(method)(\(target.root.role))"
}

// A missing window list is different from a closed menu. Window names are unnecessary.
func popupNumbers() -> Set<Int>? {
    guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else {
        return nil
    }
    let popup = Int(CGWindowLevelForKey(.popUpMenuWindow))
    var numbers = Set<Int>()
    for window in windows {
        guard let owner = window[kCGWindowOwnerPID as String] as? Int else { return nil }
        guard owner == app.processIdentifier else { continue }
        guard let layer = window[kCGWindowLayer as String] as? Int else { return nil }
        if layer == popup {
            guard let number = window[kCGWindowNumber as String] as? Int,
                  numbers.insert(number).inserted else { return nil }
        }
    }
    return numbers
}

func closedSurfaces(_ name: String) -> [AXSurface]? {
    guard popupNumbers()?.isEmpty == true, let current = surfaces(name),
          popupNumbers()?.isEmpty == true else { return nil }
    return current
}

func openCommand(_ command: Spec.Open, candidate: AXUIElement? = nil) -> Bool? {
    func ready() -> Bool {
        identity.confirm(app)
        guard app.isActive, let windows = surfaces(""), windows.count == 1,
              CFEqual(windows[0].element, project), windows[0].root.subrole == "AXStandardWindow" else { return false }
        return true
    }
    let prior = failures.strict
    return invokeMenu(pick: command.pick == true, deferred: command.deferredTitle != nil, resolve: { menuPath(command, candidate: candidate) },
                      same: { CFEqual($0, $1) }, popups: popupNumbers, submenu: { item in
        guard let contents = children(item), contents.count == 1, let menu = contents.first,
              role(menu) == "AXMenu" else { return nil }
        return menu
    }, press: { item in
        failures.strict == prior && app.isActive && AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }, dismiss: { menu in
        app.isActive && AXUIElementPerformAction(menu, kAXCancelAction as CFString) == .success
    }, readyToAct: ready, choose: { owner, pick in
        let leaf: AXUIElement
        let boundSelector: String?
        if let expected = command.deferredTitle {
            guard let menu = children(owner), menu.count == 1, role(menu[0]) == "AXMenu",
                  let entries = menuChildren(menu[0]) else { return false }
            let matches = entries.filter { role($0) == "AXMenuItem" && menuTitle($0) == expected }
            guard matches.count == 1 else { return false }
            leaf = matches[0]
            boundSelector = str(leaf, kAXIdentifierAttribute as String)
            guard let again = menuChildren(menu[0]),
                  again.filter({ menuTitle($0) == expected }).elementsEqual([leaf], by: { CFEqual($0, $1) })
            else { return false }
        } else {
            leaf = owner
            boundSelector = command.identifier
        }
        let selector = str(leaf, kAXIdentifierAttribute as String)
        guard role(leaf) == "AXMenuItem", let contents = children(leaf), contents.isEmpty,
              attr(leaf, kAXEnabledAttribute as String) as? Bool == true,
              matchesMenuSelector(selector, expected: boundSelector),
              failures.strict == prior,
              app.isActive else { return false }
        let action = pick ? "AXPick" : kAXPressAction as String
        return AXUIElementPerformAction(leaf, action as CFString) == .success
    }, wait: { Thread.sleep(forTimeInterval: 0.05) })
}

// The product also distinguishes Setup from Settings by the window opened.
// Never retry unless the original fixture alone is back after a verified close.
func openPlannedSurface(_ plan: Spec) -> Bool? {
    guard plan.open.setupTitles != nil else {
        let success = openCommand(plan.open)
        Thread.sleep(forTimeInterval: plan.settle)
        return success
    }
    guard plan.surface == "system.midi", let group = plan.open.settingsGroup, !group.isEmpty,
          let items = setupItems(plan.open) else { return false }
    for item in items {
        guard let pressed = openCommand(plan.open, candidate: item), pressed else { return nil }
        Thread.sleep(forTimeInterval: plan.settle)
        func appeared() -> AXSurface? {
            guard let windows = closedSurfaces(plan.surface), windows.count == 2 else { return nil }
            return windows.first { !CFEqual(project, $0.element) }
        }
        guard let window = appeared() else { return nil }
        if plan.identity.matches(window.root) { return true }
        guard window.root.role == "AXWindow", let subrole = window.root.subrole,
              ["AXDialog", "AXFloatingWindow"].contains(subrole),
              window.root.title?.contains(group) == true, !SurfaceIdentity.isFilePanel(window.root.identifier)
        else { return nil }
        func retained() -> Bool {
            guard let current = appeared() else { return false }
            return CFEqual(window.element, current.element) && window.root == current.root
        }
        guard let method = closeSurface(window, closeOnly: true, stillMatched: retained,
                                        stillPresent: retained, permitted: { _ in true }) else { return nil }
        failures.gaps.append("Settings sibling dismissed by " + method)
        guard (0..<12).contains(where: { _ in
            Thread.sleep(forTimeInterval: 0.5)
            guard let now = closedSurfaces(plan.surface) else { return false }
            return now.count == 1 && CFEqual(now[0].element, project)
        }) else { return nil }
    }
    return false
}

let arguments = CommandLine.arguments
let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
if arguments.contains("--shortcuts") {
    // Every menu item that has a key equivalent, with the modifier bits AX reports for it.
    struct Shortcut: Encodable { let path: String; let char: String; let mods: Int }
    var found: [Shortcut] = []
    func scan(_ e: AXUIElement, path: String, depth: Int) {
        if depth > 6 { return }
        guard let entries = menuChildren(e) else { LogicProbeIdentity.refuse("Cannot establish the menu inventory") }
        for k in entries {
            let r = role(k)
            let p = "\(path)/\(r)" + ((r == "AXMenuItem" || r == "AXMenuBarItem") ? LogicProbeIdentity.pathTitle(menuTitle(k)) : "")
            if r == "AXMenuItem", let c = str(k, "AXMenuItemCmdChar"), !c.isEmpty {
                found.append(Shortcut(path: p, char: c, mods: (attr(k, "AXMenuItemCmdModifiers") as? Int) ?? -1))
            }
            scan(k, path: p, depth: depth + 1)
        }
    }
    if let bar = menuBarRoot() { scan(bar, path: "AXMenuBar", depth: 0) }
    print(String(data: try! enc.encode(found), encoding: .utf8)!)
    exit(0)
}
if arguments.contains("--windows") {
    guard let windows = closedSurfaces("") else { LogicProbeIdentity.refuse("Cannot read the window set") }
    identity.confirm(app)
    print(String(decoding: try enc.encode(windows.map { $0.root.key }), as: UTF8.self))
    exit(0)
}
guard arguments.count == 2, let data = FileManager.default.contents(atPath: arguments[1]),
      let spec = try? JSONDecoder().decode(Spec.self, from: data),
      expectedProcess == identity.process, app.isActive, (0...16).contains(spec.depth),
      (0...10).contains(spec.settle) else {
    LogicProbeIdentity.refuse("Expected the foreground census process and a resolved menu step")
}

var actions = DismissalEvidence<AXUIElement>(spec.identity)
var result = navigate(expecting: spec.identity, same: { CFEqual($0, $1) },
                      surfaces: { closedSurfaces(spec.surface) }, open: {
    openPlannedSurface(spec)
}, read: { surface in
    func descendantRole(_ item: AXUIElement) -> String {
        attribute(item, "AXRole", optional: true) as? String ?? "?"
    }
    func descendantChildren(_ item: AXUIElement) -> [AXUIElement]? {
        if CFEqual(item, surface.element) { return children(item) }
        return attribute(item, "AXChildren", optional: true) as? [AXUIElement] ?? []
    }
    return readSurface(surface, depth: spec.depth, role: descendantRole, children: descendantChildren,
                       identifier: traversalIdentifier, attr: { attribute($0, $1, optional: true) },
                       hasGap: { item in failures.elements.contains { CFEqual(item, $0) } }, actions: &actions)
}, close: { surface, recheck, stillPresent in
    closeSurface(surface, stillMatched: recheck, stillPresent: stillPresent) { button in
        actions.permits(button, same: { CFEqual($0, $1) })
    }
}, cleanup: { surface, present in
    closeSurface(surface, stillMatched: present, stillPresent: present) { button in
        actions.permits(button, same: { CFEqual($0, $1) })
    }
}, wait: Thread.sleep(forTimeInterval:))
result.gaps = failures.gaps
identity.confirm(app)
print(String(decoding: try enc.encode(result), as: UTF8.self))
exit(result.restored ? 0 : 3)
