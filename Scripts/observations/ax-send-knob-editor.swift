// Reverify for docs/observations/2026-11-29-logic13-send-to-bus-creates-aux.json
// usage: swift Scripts/observations/ax-send-knob-editor.swift <substring of the fixture copy path> <strip index> [level text | -]
import ApplicationServices
import AppKit
import Foundation
// axdbl <docSubstring> <stripIndex> [text] : aborts (exit 3) unless the main window's AXDocument contains <docSubstring>.
// Posts the product's send-knob numeric-editor sequence (down/up clickState 1, 40 ms, down/up clickState 2) at the centre of
// the strip's "send knob" slider (first AXSlider whose AXDescription equals argv[4] if given), polling after each click for
// focus, windows and knob value. If an editor window with a text field appears, optionally sets its value to [text]+Return, else Escape.
func attr(_ e: AXUIElement, _ a: String) -> AnyObject? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v as AnyObject? : nil }
func kids(_ e: AXUIElement) -> [AXUIElement] { (attr(e, "AXChildren") as? [AXUIElement]) ?? [] }
func str(_ e: AXUIElement, _ a: String) -> String { attr(e, a).map { "\($0)" } ?? "" }
func names(_ e: AXUIElement) -> [String] { var n: CFArray?; AXUIElementCopyAttributeNames(e, &n); return (n as? [String]) ?? [] }
func pt(_ e: AXUIElement, _ a: String) -> CGPoint? { guard let v = attr(e, a) else { return nil }; var p = CGPoint.zero; return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil }
func sz(_ e: AXUIElement, _ a: String) -> CGSize? { guard let v = attr(e, a) else { return nil }; var p = CGSize.zero; return AXValueGetValue(v as! AXValue, .cgSize, &p) ? p : nil }
func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
let args = CommandLine.arguments
let running = NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.logic10" }!
let app = AXUIElementCreateApplication(running.processIdentifier)
func mainWin() -> AXUIElement? { ((attr(app, "AXWindows") as? [AXUIElement]) ?? []).first(where: { str($0, "AXMain") == "1" }) }
guard let win = mainWin(), str(win, "AXDocument").contains(args[1]) else { print("{\"abort\":\"front document is not the fixture copy\"}"); exit(3) }
var mixers: [AXUIElement] = []
func find(_ e: AXUIElement, _ d: Int) {
  if d > 16 { return }
  if str(e, "AXRole") == "AXLayoutArea" && !kids(e).isEmpty && kids(e).allSatisfy({ str($0, "AXRole") == "AXLayoutItem" }) && names(e).contains("AXSelectedChildren") { mixers.append(e) }
  for c in kids(e) { find(c, d + 1) }
}
find(win, 0)
let mixer = mixers.max(by: { kids($0).count < kids($1).count })!
let strips = kids(mixer)
let strip = strips[Int(args[2])!]
var knob: AXUIElement?
func walk(_ e: AXUIElement, _ d: Int) { for c in kids(e) { if knob == nil && str(c, "AXRole") == "AXSlider" && str(c, "AXDescription") == (args.count > 4 ? args[4] : "센드 노브") { knob = c }; if d < 5 { walk(c, d + 1) } } }
walk(strip, 1)
guard let knob, let p = pt(knob, "AXPosition"), let s = sz(knob, "AXSize") else { print("{\"abort\":\"no knob\"}"); exit(2) }
let point = CGPoint(x: p.x + s.width / 2, y: p.y + s.height / 2)
func state(_ label: String) -> [String: Any] {
  var o: [String: Any] = ["label": label, "t": Int(now() - t0)]
  if let f = attr(app, "AXFocusedUIElement") { let fe = f as! AXUIElement; o["focus"] = "\(str(fe, "AXRole")) \(str(fe, "AXDescription")) strip=\(strips.firstIndex { CFEqual($0, fe) } ?? -1) knob=\(CFEqual(fe, knob))" }
  o["windows"] = ((attr(app, "AXWindows") as? [AXUIElement]) ?? []).map { "\(str($0, "AXRole")):\(str($0, "AXTitle")):\(str($0, "AXSubrole"))" }
  o["knob"] = str(knob, "AXValue")
  o["selected"] = ((attr(mixer, "AXSelectedChildren") as? [AXUIElement]) ?? []).map { sel in strips.firstIndex { CFEqual($0, sel) } ?? -1 }
  return o
}
var log: [[String: Any]] = []
let t0 = now()
log.append(state("before"))
let src = CGEventSource(stateID: .combinedSessionState)
for count in [1, 2] as [Int64] {
  let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)!
  let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)!
  down.setIntegerValueField(.mouseEventClickState, value: count); up.setIntegerValueField(.mouseEventClickState, value: count)
  down.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap)
  if count == 1 { usleep(40_000) }
  log.append(state("after-click-\(count)"))
}
var editor: AXUIElement?
let end = now() + 2000
while now() < end && editor == nil {
  for w in ((attr(app, "AXWindows") as? [AXUIElement]) ?? []) where str(w, "AXMain") != "1" {
    func tf(_ e: AXUIElement, _ d: Int) -> AXUIElement? { for c in kids(e) { if str(c, "AXRole") == "AXTextField" { return c }; if d < 6, let r = tf(c, d + 1) { return r } }; return nil }
    if let f = tf(w, 0) { editor = f }
  }
  usleep(20_000)
}
log.append(state(editor == nil ? "no-editor" : "editor-found"))
if let editor {
  log.append(["editor_value": str(editor, "AXValue")])
  if args.count > 3, args[3] != "-" {
    let rc = AXUIElementSetAttributeValue(editor, "AXValue" as CFString, args[3] as CFString)
    log.append(["set_rc": Int(rc.rawValue), "now": str(editor, "AXValue")])
    let d = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: true)!, u = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: false)!
    d.post(tap: .cghidEventTap); u.post(tap: .cghidEventTap)
  } else {
    let d = CGEvent(keyboardEventSource: src, virtualKey: 53, keyDown: true)!, u = CGEvent(keyboardEventSource: src, virtualKey: 53, keyDown: false)!
    d.post(tap: .cghidEventTap); u.post(tap: .cghidEventTap)
  }
  usleep(400_000)
  log.append(state("after-commit"))
}
print(String(data: try! JSONSerialization.data(withJSONObject: ["log": log], options: [.sortedKeys]), encoding: .utf8)!)
