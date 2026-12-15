// Emit every string Logic's AX surface exposes, as JSON, for the surfaces that need NO navigation
// to reach: the menu bar and every menu under it (AX reads them without opening them), and the
// main window's tree. One line of JSON per element so a census of two locales can be diffed.
//
//   ./locale-census                      -> stdout: {"census":[...], "host":{...}}
//   ./locale-census --depth 10           -> window tree depth (default 8)
//
// It reads. It presses nothing, opens nothing, selects nothing. A census that changed the thing it
// was measuring would be measuring its own footprint.
import AppKit
import ApplicationServices
import Foundation

func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success else { return nil }
    return v
}
func str(_ e: AXUIElement, _ a: String) -> String? { attr(e, a) as? String }
func kids(_ e: AXUIElement) -> [AXUIElement] {
    guard let role = str(e, kAXRoleAttribute as String),
          let rows = LogicProbeIdentity.children(
              inventory: role == "AXWindow" || role == "AXMenuBar",
              retry: { AXUIElementCopyMultipleAttributeValues(e, [kAXChildrenAttribute] as CFArray, [], &$0) },
              read: { AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &$0) }
          ) else { LogicProbeIdentity.refuse("Cannot read the accessibility children") }
    return rows
}

struct Row: Encodable {
    let surface: String
    let path: String        // role chain from the root, e.g. "AXMenuBar/AXMenuBarItem[편집]/AXMenu/AXMenuItem"
    let role: String
    let subrole: String?
    let title: String?
    let description: String?
    let help: String?
    let value: String?
    let identifier: String?
    let enabled: Bool?
    let shortcut: String?
    let modifiers: Int?
}

var rows: [Row] = []
let textAttrs = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute, kAXValueAttribute, kAXIdentifierAttribute].map { $0 as String }

func record(_ e: AXUIElement, surface: String, path: String) {
    let role = str(e, kAXRoleAttribute as String) ?? "?"
    let title = str(e, kAXTitleAttribute as String)
    let desc = str(e, kAXDescriptionAttribute as String)
    let help = str(e, kAXHelpAttribute as String)
    let value = attr(e, kAXValueAttribute as String).flatMap { $0 as? String }
    let ident = str(e, kAXIdentifierAttribute as String)
    let enabled = attr(e, kAXEnabledAttribute as String) as? Bool
    // Only elements that carry SOME string are worth a row; a bare group is structure, not a label.
    if title != nil || desc != nil || help != nil || value != nil || ident != nil {
        let key = role == "AXMenuItem" ? str(e, "AXMenuItemCmdChar") : nil
        let shortcut = key?.isEmpty == false ? key : nil
        rows.append(Row(surface: surface, path: path, role: role,
                        subrole: str(e, kAXSubroleAttribute as String),
                        title: title, description: desc, help: help, value: value,
                        identifier: ident, enabled: enabled, shortcut: shortcut,
                        modifiers: shortcut == nil ? nil : attr(e, "AXMenuItemCmdModifiers") as? Int))
    }
}

func walkMenu(_ e: AXUIElement, path: String, depth: Int) {
    if depth > 6 { return }
    guard let parent = str(e, kAXRoleAttribute as String),
          let items = LogicProbeIdentity.menuEntries(kids(e), below: parent) else {
        LogicProbeIdentity.refuse("Cannot establish the menu inventory")
    }
    for k in items {
        guard let role = str(k, kAXRoleAttribute as String) else {
            LogicProbeIdentity.refuse("A menu role changed during the census")
        }
        let label = LogicProbeIdentity.pathTitle(str(k, kAXTitleAttribute as String))
        let p = "\(path)/\(role)\(label)"
        record(k, surface: "arrange.menus", path: p)
        walkMenu(k, path: p, depth: depth + 1)
    }
}

func stepLabel(_ k: AXUIElement) -> String {
    LogicProbeIdentity.pathDetail(str(k, kAXDescriptionAttribute as String),
                                  identifier: str(k, kAXIdentifierAttribute as String))
}

func walkWindow(_ e: AXUIElement, path: String, depth: Int, maxDepth: Int) {
    if depth > maxDepth { return }
    for k in kids(e) {
        guard let role = str(k, kAXRoleAttribute as String), !LogicProbeIdentity.isSurface(role) else {
            LogicProbeIdentity.refuse("A new surface appeared inside the project")
        }
        let p = "\(path)/\(role)\(stepLabel(k))"
        record(k, surface: "arrange.window", path: p)
        walkWindow(k, path: p, depth: depth + 1, maxDepth: maxDepth)
    }
}

let args = CommandLine.arguments
let maxDepth = args.firstIndex(of: "--depth").flatMap { Int(args[$0 + 1]) } ?? 8
let app = LogicProbeIdentity.running()
let identity = LogicProbeIdentity.read(app)
let ax = AXUIElementCreateApplication(app.processIdentifier)
let main = LogicProbeIdentity.fixtureWindow(in: ax)
func confirmProject() {
    guard let windows = attr(ax, kAXWindowsAttribute as String) as? [AXUIElement],
          windows.filter({ str($0, kAXRoleAttribute as String) != "AXHelpTag" }).count == 1,
          windows.contains(where: { CFEqual($0, main) }),
          str(main, kAXSubroleAttribute as String) == (kAXStandardWindowSubrole as String),
          LogicProbeIdentity.isFixture(main),
          kids(main).allSatisfy({ child in
              guard let kind = str(child, kAXRoleAttribute as String) else { return false }
              return !LogicProbeIdentity.isSurface(kind)
          }) else {
        LogicProbeIdentity.refuse("Expected only the fixture window without a sheet")
    }
}
confirmProject()

// 1. menu bar and every menu — reachable in any locale without a single label
var barTitles: [String] = []
if let bar = attr(ax, kAXMenuBarAttribute as String) {
    let barEl = bar as! AXUIElement
    guard str(barEl, kAXRoleAttribute as String) == "AXMenuBar",
          let entries = LogicProbeIdentity.menuEntries(kids(barEl), below: "AXMenuBar") else {
        LogicProbeIdentity.refuse("Cannot establish the menu bar inventory")
    }
    for item in entries {
        let title = str(item, kAXTitleAttribute as String)
        if let t = title { barTitles.append(t) }
        let label = LogicProbeIdentity.pathTitle(title)
        let p = "AXMenuBar/AXMenuBarItem\(label)"
        record(item, surface: "arrange.menus", path: p)
        walkMenu(item, path: p, depth: 0)
    }
}
// 2. the main window's tree
confirmProject()
let title = LogicProbeIdentity.pathTitle(str(main, kAXTitleAttribute as String))
record(main, surface: "arrange.window", path: "AXWindow\(title)")
walkWindow(main, path: "AXWindow\(title)", depth: 0, maxDepth: maxDepth)
confirmProject()

// host block, measured — never typed
func plist(_ path: String) -> [String: Any] {
    (try? PropertyListSerialization.propertyList(from: Data(contentsOf: URL(fileURLWithPath: path)), format: nil) as? [String: Any]) ?? [:]
}
identity.confirm(app)
let os = plist("/System/Library/CoreServices/SystemVersion.plist")
// Collected directly in the bar loop: a path filter on "/AXMenu" also matched "AXMenuBarItem".
let menuTitles = barTitles
// The caller identifies the locale by comparing this bar against all ten shipped corpora.
struct Out: Encodable {
    let host: [String: String]
    let menu_bar: [String]
    let census: [Row]
}
let out = Out(host: ["app": "Logic Pro",
                     "version": identity.version,
                     "build": identity.build,
                     "process": identity.process,
                     "locale": "unknown",
                     "os": "macOS \(os["ProductVersion"] as? String ?? "?") (\(os["ProductBuildVersion"] as? String ?? "?"))"],
              menu_bar: menuTitles, census: rows)
let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
print(String(data: try! enc.encode(out), encoding: .utf8)!)
