import AppKit
import ApplicationServices

// Give Logic the keyboard and put its focus on the arrange track group, in any locale, then verify
// with the product's own keyboard-owner rule (ProcessUtils.keyboardOwnershipObservation): the first
// on-screen window at layer 0 or the modal-panel layer must be Logic's, and the AX focused
// application must be Logic.
//
// A window another process keeps at the modal-panel layer (measured 2026-12-09: loginwindow's Force
// Quit Applications window) fails that rule whatever Logic does; this names its owner and exits 1.
// The track group is the AXGroup described with the arrange title's suffix ("<doc> - Tracks"),
// the same label the product's isTrackGroup reads, so no locale string is hard-coded.
// Exit 0 verified; 1 not verified; 2 no Logic; 3 no main window.
setvbuf(stdout, nil, _IOLBF, 0)
guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.logic10").first else { print("NO_LOGIC"); exit(2) }
let logicPID = app.processIdentifier
func attr(_ e: AXUIElement, _ a: String) -> AnyObject? { var v: AnyObject?; return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil }
func str(_ e: AXUIElement, _ a: String) -> String { (attr(e, a) as? String) ?? "" }
func num(_ v: Any?) -> Int { (v as? Int) ?? (v as? NSNumber)?.intValue ?? -1 }
let modal = Int(CGWindowLevelForKey(.modalPanelWindow))
func windows() -> [[String: Any]] { (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? [] }
func keyboardWindow() -> [String: Any]? { windows().first { let l = num($0[kCGWindowLayer as String]); return l == 0 || l == modal } }
func focusedAppPID() -> pid_t? {
    guard let v = attr(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute) else { return nil }
    var p: pid_t = 0; return AXUIElementGetPid(v as! AXUIElement, &p) == .success && p > 0 ? p : nil
}
func owner() -> String {
    guard let w = keyboardWindow() else { return "none" }
    let p = pid_t(num(w[kCGWindowOwnerPID as String]))
    let b = NSRunningApplication(processIdentifier: p)?.bundleIdentifier ?? "pid\(p)"
    return "\(b)/L\(num(w[kCGWindowLayer as String]))/\((w[kCGWindowName as String] as? String) ?? "")"
}
func logicOwnsKeyboard() -> Bool {
    guard let w = keyboardWindow(), pid_t(num(w[kCGWindowOwnerPID as String])) == logicPID else { return false }
    if let f = focusedAppPID(), f != logicPID { return false }
    return true
}

// Activate Logic and focus the track group, then verify with the product's rule.
let ax = AXUIElementCreateApplication(logicPID)
for attempt in 1...3 {
    // NSRunningApplication.activate is ignored here once another app holds focus (measured); AppleScript's is not.
    let osa = Process(); osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    osa.arguments = ["-e", "tell application id \"com.apple.logic10\" to activate"]; try? osa.run(); osa.waitUntilExit()
    usleep(1_500_000)
    guard let win = attr(ax, kAXMainWindowAttribute) else { print("NO_WINDOW"); exit(3) }
    let title = str(win as! AXUIElement, kAXTitleAttribute)
    guard let r = title.range(of: " - ", options: .backwards) else { print("NO_SUFFIX \(title)"); exit(3) }
    let label = String(title[r.upperBound...]).precomposedStringWithCanonicalMapping
    var queue: [AXUIElement] = [win as! AXUIElement], groups: [AXUIElement] = [], seen = 0
    while !queue.isEmpty && seen < 20000 {
        let e = queue.removeFirst(); seen += 1
        if str(e, kAXRoleAttribute) == "AXGroup" && str(e, kAXDescriptionAttribute).precomposedStringWithCanonicalMapping == label { groups.append(e) }
        if let kids = attr(e, kAXChildrenAttribute) as? [AXUIElement] { queue.append(contentsOf: kids) }
    }
    var onGroup = false
    for g in groups.reversed() {
        AXUIElementSetAttributeValue(g, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        usleep(400_000)
        if let f = attr(ax, kAXFocusedUIElementAttribute), str(f as! AXUIElement, kAXRoleAttribute) == "AXGroup",
           str(f as! AXUIElement, kAXDescriptionAttribute).precomposedStringWithCanonicalMapping == label { onGroup = true; break }
    }
    let owns = logicOwnsKeyboard()
    print("attempt \(attempt): label=\(label) groups=\(groups.count) onGroup=\(onGroup) keyboardWindow=\(owner()) focusedApp=\(focusedAppPID().map { String($0) } ?? "unread") logic=\(logicPID) owns=\(owns)")
    if owns && onGroup { print("OK"); exit(0) }
}
print("FAIL"); exit(1)
