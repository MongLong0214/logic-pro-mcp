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
    }
    let surface: String
    let identity: SurfaceIdentity
    let open: Open
    let settle: Double
    let depth: Int
}

func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
    var v: CFTypeRef?
    switch AXUIElementCopyAttributeValue(e, a as CFString, &v) {
    case .success: return v
    case .attributeUnsupported, .noValue: return nil
    default: LogicProbeIdentity.refuse("Cannot establish the accessibility attribute")
    }
}
func str(_ e: AXUIElement, _ a: String) -> String? { attr(e, a) as? String }
func role(_ e: AXUIElement) -> String { str(e, kAXRoleAttribute as String) ?? "?" }

func element(_ root: AXUIElement, _ attribute: String) -> AXUIElement? {
    guard let value = attr(root, attribute) else { return nil }
    guard CFGetTypeID(value) == AXUIElementGetTypeID() else { LogicProbeIdentity.refuse("Invalid AX element") }
    return (value as! AXUIElement)
}

func children(_ e: AXUIElement) -> [AXUIElement]? {
    let kind = role(e)
    guard kind != "?" else { return nil }
    return LogicProbeIdentity.children(inventory: ["AXWindow", "AXSheet", "AXMenuBar", "AXMenu"].contains(kind)) {
        AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &$0)
    }
}

func menuChildren(_ parent: AXUIElement) -> [AXUIElement]? {
    guard let items = children(parent) else { return nil }
    return role(parent) == "AXMenuBar" ? items : LogicProbeIdentity.menuEntries(items)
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
    return result
}

func stepLabel(_ e: AXUIElement) -> String {
    LogicProbeIdentity.pathDetail(str(e, kAXDescriptionAttribute as String),
                                  identifier: str(e, kAXIdentifierAttribute as String))
}

// Never walk the contents of a file browser or read a list of the user's projects.
let contentRoles: Set<String> = ["AXOutline", "AXTable", "AXBrowser"]
func readSurface(_ target: AXSurface, depth: Int, observe: (AXUIElement, Row) -> Void) -> [Row]? {
    let filePanel = SurfaceIdentity.isFilePanel(target.root.identifier)
    var rows = [target.root]
    func walk(_ parent: AXUIElement, path: String, remaining: Int) -> Bool {
        if remaining < 0 || contentRoles.contains(role(parent)) { return true }
        guard let contents = children(parent) else { return false }
        for child in contents {
            let kind = role(child)
            guard kind != "?", !LogicProbeIdentity.isSurface(kind) else { return false }
            let title = str(child, kAXTitleAttribute as String)
            let description = str(child, kAXDescriptionAttribute as String)
            let help = str(child, kAXHelpAttribute as String)
            let identifier = str(child, kAXIdentifierAttribute as String)
            let setting = kind == "AXPopUpButton" && identifier == "_NS:317" && target.root.surface == "project.export"
            let value = !filePanel || setting ? str(child, kAXValueAttribute as String) : nil
            let next = "\(path)/\(kind)\(stepLabel(child))"
            if title != nil || description != nil || help != nil || value != nil || identifier != nil
                || str(child, kAXSubroleAttribute as String) == "AXSearchField" {
                let row = Row(surface: target.root.surface, path: next, role: kind,
                                subrole: str(child, kAXSubroleAttribute as String), title: title,
                                description: description, help: help, value: value, identifier: identifier,
                                enabled: attr(child, kAXEnabledAttribute as String) as? Bool)
                observe(child, row)
                rows.append(row)
            }
            guard walk(child, path: next, remaining: remaining - 1) else { return false }
        }
        return true
    }
    return walk(target.element, path: target.root.path, remaining: depth) ? rows : nil
}

func menuBarRoot() -> AXUIElement? { element(ax, kAXMenuBarAttribute as String) }

// Some non-command menu entries return AXError.failure for AXTitle. They
// cannot supply a titled path. Keep every other AX read failure fatal.
func menuTitle(_ item: AXUIElement) -> String? {
    guard role(item) == "AXMenuItem" else { return str(item, kAXTitleAttribute as String) }
    var value: CFTypeRef?
    switch AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &value) {
    case .success: return value as? String
    case .noValue, .attributeUnsupported, .failure: return nil
    default: LogicProbeIdentity.refuse("Cannot read a menu item title")
    }
}

/// A shortcut must still be unique and lead to the same leaf as the earlier menu census.
func menuPath(_ command: Spec.Open) -> [AXUIElement]? {
    guard let bar = menuBarRoot(),
          let chain = resolveMenuPath(command.path, bar: bar, children: menuChildren, role: role, title: menuTitle),
          let leaf = chain.last else { return nil }
    let selector = str(leaf, kAXIdentifierAttribute as String)
    guard selector != "makeKeyAndOrderFront:", selector != "_openRecentDocument:",
          command.identifier == nil || selector == command.identifier else { return nil }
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

func closeSurface(_ target: AXSurface, stillMatched: () -> Bool,
                  permitted: (AXUIElement) -> Bool) -> String? {
    let root = target.element
    func resolve() -> (AXUIElement, String)? {
        dismissal(identifier: target.root.identifier, same: { CFEqual($0, $1) },
                  cancel: { element(root, "AXCancelButton") },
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
    }, same: { CFEqual($0, $1) }, press: { button in
        app.isActive && AXUIElementPerformAction(button, kAXPressAction as CFString) == .success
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

func openCommand(_ command: Spec.Open) -> Bool? {
    func ready() -> Bool {
        identity.confirm(app)
        guard app.isActive, let windows = surfaces(""), windows.count == 1,
              CFEqual(windows[0].element, project), windows[0].root.subrole == "AXStandardWindow" else { return false }
        return true
    }
    return invokeMenu(pick: command.pick == true, resolve: { menuPath(command) },
                      same: { CFEqual($0, $1) }, popups: popupNumbers, submenu: { item in
        guard let contents = children(item), contents.count == 1, let menu = contents.first,
              role(menu) == "AXMenu" else { return nil }
        return menu
    }, press: { item in
        ready() && AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }, dismiss: { menu in
        ready() && AXUIElementPerformAction(menu, kAXCancelAction as CFString) == .success
    }, choose: { leaf, pick in
        guard role(leaf) == "AXMenuItem", let contents = children(leaf), contents.isEmpty,
              attr(leaf, kAXEnabledAttribute as String) as? Bool == true, ready() else { return false }
        let action = pick ? "AXPick" : kAXPressAction as String
        return AXUIElementPerformAction(leaf, action as CFString) == .success
    }, wait: { Thread.sleep(forTimeInterval: 0.05) })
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
let result = navigate(expecting: spec.identity, same: { CFEqual($0, $1) },
                      surfaces: { closedSurfaces(spec.surface) }, open: {
    let success = openCommand(spec.open)
    Thread.sleep(forTimeInterval: spec.settle)
    return success
}, read: { surface in
    readSurface(surface, depth: spec.depth) { actions.observe($0, row: $1) }
}, close: { surface, recheck in
    closeSurface(surface, stillMatched: recheck) { button in
        actions.permits(button, same: { CFEqual($0, $1) })
    }
}, wait: Thread.sleep(forTimeInterval:))
identity.confirm(app)
print(String(decoding: try enc.encode(result), as: UTF8.self))
exit(result.restored ? 0 : 3)
