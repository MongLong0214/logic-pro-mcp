// #1939 items 3/4 evidence probe. Modes: census <out> | library | cs <out>
import AppKit
import ApplicationServices
import Foundation

func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
    var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
}
func str(_ e: AXUIElement, _ a: String) -> String? { attr(e, a) as? String }
func kids(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
func press(_ e: AXUIElement) -> Int32 { AXUIElementPerformAction(e, kAXPressAction as CFString).rawValue }
func emit(_ o: Any, _ path: String) {
    let d = try! JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys])
    try! d.write(to: URL(fileURLWithPath: path)); print(String(data: d, encoding: .utf8)!.prefix(3000))
}
guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.logic10").first else { print("no logic"); exit(2) }
let ax = AXUIElementCreateApplication(app.processIdentifier)
let info = Bundle(url: app.bundleURL!)!.infoDictionary!
let host: [String: Any] = ["app": "Logic Pro", "version": info["CFBundleShortVersionString"] ?? "?", "build": info["CFBundleVersion"] ?? "?",
    "ui_language": (UserDefaults(suiteName: "com.apple.logic10")?.array(forKey: "AppleLanguages") as? [String])?.first ?? "?",
    "os": ProcessInfo.processInfo.operatingSystemVersionString, "captured": ISO8601DateFormatter().string(from: Date())]

func menuItem(_ titles: [String], under root: AXUIElement, depth: Int = 0) -> AXUIElement? {
    for k in kids(root) {
        if str(k, kAXRoleAttribute) == "AXMenuItem", let t = str(k, kAXTitleAttribute), titles.contains(t) { return k }
        if depth < 3, let f = menuItem(titles, under: k, depth: depth + 1) { return f }
    }
    return nil
}
let menuBar = attr(ax, kAXMenuBarAttribute) as! AXUIElement
let mode = CommandLine.arguments[1]

if mode == "census" {
    guard let win = attr(ax, kAXMainWindowAttribute) as! AXUIElement? else { print("no main window"); exit(3) }
    var roles: [String: Int] = [:]; var total = 0; var maxDepth = 0
    var libraryShown = false
    let t0 = Date()
    func walk(_ e: AXUIElement, _ d: Int) {
        total += 1; maxDepth = max(maxDepth, d)
        let r = str(e, kAXRoleAttribute) ?? "?"; roles[r, default: 0] += 1
        if let desc = str(e, kAXDescriptionAttribute), desc == "Bibliothèque" { libraryShown = true }
        if d < 40 { for k in kids(e) { walk(k, d + 1) } }
    }
    walk(win, 0)
    emit(["host": host, "window_title": str(win, kAXTitleAttribute) ?? "", "library_shown": libraryShown,
          "seconds": Date().timeIntervalSince(t0), "elements": total, "max_depth": maxDepth, "roles": roles,
          "method": "AXUIElement walk of the AXMainWindow of Logic Pro, AXChildren to depth 40, counting AXRole; reads only"],
         CommandLine.arguments[2])
} else if mode == "library" {
    if let item = menuItem(["Afficher Bibliothèque", "Afficher la bibliothèque"], under: menuBar) { print("press", press(item)) }
    else { print("no show-library item (already shown?)") }
} else if mode == "cs" {
    guard let surfaces = menuItem(["Surfaces de contrôle"], under: menuBar),
          let setup = menuItem(["Configuration…"], under: surfaces) else { print("no setup menu"); exit(4) }
    print("open setup", press(setup)); Thread.sleep(forTimeInterval: 2.5)
    let wins = (attr(ax, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    guard let win = wins.first(where: { str($0, kAXTitleAttribute) == "Configuration de la surface de contrôle" }) else {
        print("no setup window", wins.map { str($0, kAXTitleAttribute) ?? "" }); exit(5) }
    var button: AXUIElement?; var buttonPath = ""
    func find(_ e: AXUIElement, _ p: String) {
        for (i, k) in kids(e).enumerated() where button == nil {
            let r = str(k, kAXRoleAttribute) ?? "?"
            if r == "AXMenuButton", str(k, kAXDescriptionAttribute) == "Nouveau" { button = k; buttonPath = "\(p)/\(r)[\(i)]"; return }
            find(k, "\(p)/\(r)[\(i)]")
        }
    }
    find(win, "AXWindow")
    guard let button else { print("no Nouveau button"); exit(6) }
    print("press Nouveau", press(button)); Thread.sleep(forTimeInterval: 1.5)
    var menus: [(String, AXUIElement)] = []
    func scan(_ e: AXUIElement, _ p: String, _ d: Int) {
        for (i, k) in kids(e).enumerated() {
            let r = str(k, kAXRoleAttribute) ?? "?"; let q = "\(p)/\(r)[\(i)]"
            if r == "AXMenu" { menus.append((q, k)) }
            if d < 12 { scan(k, q, d + 1) }
        }
    }
    scan(win, "AXWindow", 0)
    var out: [[String: Any]] = []
    for (i, (p, m)) in menus.enumerated() {
        let items = kids(m).map { str($0, kAXTitleAttribute) ?? "" }
        let same = menus.enumerated().filter { $0.offset != i && CFEqual($0.element.1, m) }.map { $0.element.0 }
        let firstItemSame = menus.enumerated().filter { $0.offset != i }.compactMap { o -> String? in
            guard let a = kids(m).first, let b = kids(o.element.1).first, CFEqual(a, b) else { return nil }; return o.element.0 }
        out.append(["path": p, "cf_hash": CFHash(m), "items": items, "cfequal_to": same, "first_item_cfequal_to": firstItemSame])
    }
    let installCount = menus.flatMap { kids($0.1) }.filter { str($0, kAXTitleAttribute) == "Installer…" }.count
    // close the menu and the window
    if let m = menus.first { _ = AXUIElementPerformAction(m.1, kAXCancelAction as CFString) }
    Thread.sleep(forTimeInterval: 0.5)
    if let close = attr(win, kAXCloseButtonAttribute) as! AXUIElement? { _ = press(close) }
    emit(["host": host, "window_title": "Configuration de la surface de contrôle", "menu_button_path": buttonPath,
          "menu_button_description": "Nouveau", "menus_reached": out, "install_items_reached": installCount,
          "method": "AXPress on the Setup window's AXMenuButton (AXDescription Nouveau), 1.5 s, then an AXChildren walk of the window to depth 12 listing every AXMenu with its path, CFHash and which other paths are CFEqual to it"],
         CommandLine.arguments[2])
}
