// Reverify for docs/observations/2026-11-29-logic13-send-to-bus-creates-aux.json
// usage: swift Scripts/observations/ax-send-slots.swift <substring of the fixture copy path> [strip index]
import ApplicationServices
import AppKit
import Foundation
// axsends <docSubstring> [stripIndex] : read-only independent reader. Aborts (exit 3) unless the main window's
// AXDocument contains <docSubstring>. Prints every main-Mixer strip (index, AXDescription, name field value, child count)
// and, for the strip index given (default none), its subtree to depth 5 with role/title/desc/value/help/enabled.
func attr(_ e: AXUIElement, _ a: String) -> AnyObject? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v as AnyObject? : nil }
func kids(_ e: AXUIElement) -> [AXUIElement] { (attr(e, "AXChildren") as? [AXUIElement]) ?? [] }
func str(_ e: AXUIElement, _ a: String) -> String { attr(e, a).map { "\($0)" } ?? "" }
func names(_ e: AXUIElement) -> [String] { var n: CFArray?; AXUIElementCopyAttributeNames(e, &n); return (n as? [String]) ?? [] }
let args = CommandLine.arguments
let app = AXUIElementCreateApplication(NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.logic10" }!.processIdentifier)
guard let win = ((attr(app, "AXWindows") as? [AXUIElement]) ?? []).first(where: { str($0, "AXMain") == "1" }), str(win, "AXDocument").contains(args[1]) else { print("{\"abort\":\"front document is not the fixture copy\"}"); exit(3) }
var mixers: [AXUIElement] = []
func find(_ e: AXUIElement, _ d: Int) {
  if d > 16 { return }
  if str(e, "AXRole") == "AXLayoutArea" && !kids(e).isEmpty && kids(e).allSatisfy({ str($0, "AXRole") == "AXLayoutItem" }) && names(e).contains("AXSelectedChildren") { mixers.append(e) }
  for c in kids(e) { find(c, d + 1) }
}
find(win, 0)
guard let mixer = mixers.max(by: { kids($0).count < kids($1).count }) else { print("{\"abort\":\"mixer not found\"}"); exit(2) }
let strips = kids(mixer)
var out: [String: Any] = ["strip_count": strips.count]
out["strips"] = strips.enumerated().map { i, s -> [String: Any] in ["i": i, "desc": str(s, "AXDescription"), "name": kids(s).first { str($0, "AXRole") == "AXTextField" }.map { str($0, "AXValue") } ?? "", "n": kids(s).count] }
func dump(_ e: AXUIElement, _ d: Int) -> [[String: Any]] {
  var rows: [[String: Any]] = []
  for c in kids(e) {
    rows.append(["d": d, "role": str(c, "AXRole"), "title": str(c, "AXTitle"), "desc": str(c, "AXDescription"), "value": str(c, "AXValue"), "help": String(str(c, "AXHelp").prefix(60)), "en": str(c, "AXEnabled")])
    if d < 5 { rows += dump(c, d + 1) }
  }
  return rows
}
if args.count > 2, let k = Int(args[2]), k < strips.count { out["subtree"] = dump(strips[k], 1) }
print(String(data: try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]), encoding: .utf8)!)
