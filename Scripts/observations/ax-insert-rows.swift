import ApplicationServices
import AppKit
func attr(_ e: AXUIElement, _ a: String) -> AnyObject? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v as AnyObject? : nil }
func kids(_ e: AXUIElement) -> [AXUIElement] { (attr(e, "AXChildren") as? [AXUIElement]) ?? [] }
func str(_ e: AXUIElement, _ a: String) -> String { attr(e, a).map { "\($0)" } ?? "" }
func pt(_ e: AXUIElement, _ a: String, _ k: String) -> String { str(e,a).components(separatedBy: k+":").last!.components(separatedBy: " ").first!.components(separatedBy: ",").first!.components(separatedBy: ";").first! }
let app = AXUIElementCreateApplication(NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.logic10" }!.processIdentifier)
func find(_ e: AXUIElement, _ d: Int, _ f: (AXUIElement) -> Void) { if d > 24 { return }; f(e); for c in kids(e) { find(c, d + 1, f) } }
for w in (attr(app, "AXWindows") as? [AXUIElement]) ?? [] {
  print("WIN \(str(w,"AXTitle").prefix(20)) size=\(pt(w,"AXSize","w"))x\(pt(w,"AXSize","h")) y=\(pt(w,"AXPosition","y"))")
  find(w, 0) { e in
    if str(e,"AXRole") == "AXLayoutArea" && str(e,"AXDescription") == "믹서" {
      print(" AREA kids=\(kids(e).count) h=\(pt(e,"AXSize","h")) y=\(pt(e,"AXPosition","y")) parentRoles=\(str(e,"AXParent").prefix(30))")
      for s in kids(e) where str(s,"AXDescription") == "오디오 1" {
        print("  STRIP \(str(s,"AXDescription")) y=\(pt(s,"AXPosition","y")) h=\(pt(s,"AXSize","h"))")
        for c in kids(s) {
          let d = str(c,"AXDescription"); let r = str(c,"AXRole")
          if r == "AXGroup" && d != "읽기, 오토메이션이 활성화됨" || d == "오디오 플러그인" || d == "마디 삽입" || d == "보내기 버튼" || d == "MIDI 플러그인" { print("    \(r) \(d.prefix(24)) y=\(pt(c,"AXPosition","y")) h=\(pt(c,"AXSize","h"))") }
        }
      }
    }
    if str(e,"AXRole") == "AXScrollBar" && (str(e,"AXParent").contains("믹서") ) { print(" SCROLLBAR in mixer") }
  }
}
