// #448 colour half: the 2026-09-08 census swept attribute NAMES. This sweeps VALUES.
import AppKit
import ApplicationServices

func raw(_ e: AXUIElement, _ a: String) -> (AXError, CFTypeRef?) {
    var v: CFTypeRef?; let s = AXUIElementCopyAttributeValue(e, a as CFString, &v); return (s, v)
}
func names(_ e: AXUIElement) -> [String] {
    var n: CFArray?
    guard AXUIElementCopyAttributeNames(e, &n) == .success, let names = n as? [String] else {
        failedReads += 1
        return []
    }
    return names
}
// An element that HAS no children is not a subtree that could not be read. Counting
// `noValue`/`attributeUnsupported` as unreadable reported 879 refused subtrees out of 1304
// elements, which would have made the whole sweep look inconclusive. Only a genuine failure counts.
enum Kids { case some([AXUIElement]); case none; case unreadable }
func kidsOrNil(_ e: AXUIElement) -> Kids {
    let (s, v) = raw(e, kAXChildrenAttribute as String)
    if s == .success {
        guard let children = v as? [AXUIElement] else { return .unreadable }
        return .some(children)
    }
    if s == .noValue || s == .attributeUnsupported { return .none }
    return .unreadable
}
guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.logic10").first
else { print("no logic"); exit(1) }
let ax = AXUIElementCreateApplication(app.processIdentifier)
let (windowStatus, rawWindows) = raw(ax, kAXWindowsAttribute as String)
guard windowStatus == .success, let windows = rawWindows as? [AXUIElement] else {
    print("AXWindows unavailable (status \(windowStatus.rawValue))")
    exit(2)
}

var visited = 0, unreadable = 0, colourValued = 0, axColorTyped = 0
var additionalCandidates = 0, truncated = 0, failedReads = 0, paletteLabels = 0
var projectHeaders = 0, collectionCandidates = 0

// Use the same strict header descriptions as the selection probe.
struct HeaderLabels: Decodable {
    struct Labels: Decodable {
        struct Row: Decodable {
            let canonical: String
            let variants: [String]
            let match: String
        }
        let trackHeadersDescription: Row
    }
    let labels: Labels
}
let labelsURL = URL(fileURLWithPath: "docs/locale/ui-labels.json")
guard let data = try? Data(contentsOf: labelsURL),
      let row = try? JSONDecoder().decode(HeaderLabels.self, from: data).labels.trackHeadersDescription,
      row.match == "exact_strict" else {
    print("Track header descriptions unavailable")
    exit(2)
}
let headerDescriptions = Set(([row.canonical] + row.variants).map { $0.lowercased() })
let needles = ["color", "colour", "#", "rgb", "swatch", "palette"]

func mentionsColour(_ text: String) -> Bool {
    let lower = text.lowercased()
    return needles.contains { lower.contains($0) }
}

// A collection or styled string counts once, even when several entries
// mention colour. Keep a single budget across runs and nested attributes.
// Styling may come from the theme and cannot establish track colour.
func hasColourCandidate(_ root: CFTypeRef) -> Bool {
    enum Limit: Error { case exceeded }
    var remaining = 4096
    func inspect(_ value: CFTypeRef, depth: Int) throws -> Bool {
        guard depth <= 16, remaining > 0 else { throw Limit.exceeded }
        remaining -= 1
        if let array = value as? NSArray {
            guard array.count <= remaining else { throw Limit.exceeded }
            for member in array {
                if try inspect(member as CFTypeRef, depth: depth + 1) { return true }
            }
        } else if let map = value as? NSDictionary {
            guard map.count <= remaining / 2 else { throw Limit.exceeded }
            for (key, member) in map {
                if try inspect(key as CFTypeRef, depth: depth + 1)
                    || inspect(member as CFTypeRef, depth: depth + 1) { return true }
            }
        } else if CFGetTypeID(value) == CGColor.typeID || value is NSColor {
            return true
        } else if let shadow = value as? NSShadow {
            return shadow.shadowColor != nil
        } else if let text = value as? NSAttributedString {
            if mentionsColour(text.string) { return true }
            var offset = 0
            while offset < text.length {
                guard remaining > 0 else { throw Limit.exceeded }
                remaining -= 1
                var run = NSRange()
                let attributes = text.attributes(at: offset, effectiveRange: &run)
                guard run.length > 0, NSMaxRange(run) > offset,
                      attributes.count <= remaining else { throw Limit.exceeded }
                for (key, member) in attributes {
                    if mentionsColour(key.rawValue) { return true }
                    if try inspect(member as CFTypeRef, depth: depth + 1) { return true }
                }
                offset = NSMaxRange(run)
            }
        } else if let text = value as? String {
            return mentionsColour(text)
        }
        return false
    }
    do { return try inspect(root, depth: 0) }
    catch {
        failedReads += 1
        return false
    }
}

func walk(_ e: AXUIElement, _ d: Int, inProject: Bool = false, underRail: Bool = false) {
    if d > 16 { truncated += 1; return }
    visited += 1
    var role: String?, description: String?, document: String?
    var windowTitle: String?, windowValue: String?
    var hasDocument = false
    for n in names(e) {
        let (s, v) = raw(e, n)
        if s == .noValue || s == .attributeUnsupported { continue }
        guard s == .success, let v else { failedReads += 1; continue }
        if n == kAXDocumentAttribute as String { hasDocument = true }
        // A real AXValue of colour type would be the strongest possible answer.
        let tid = CFGetTypeID(v)
        if (tid == CFArrayGetTypeID() || tid == CFDictionaryGetTypeID()), hasColourCandidate(v) {
            collectionCandidates += 1
        }
        if tid == CGColor.typeID { axColorTyped += 1 }
        if (v is NSColor || v is NSShadow || v is NSAttributedString), hasColourCandidate(v) {
            additionalCandidates += 1
        }
        guard let str = v as? String, !str.isEmpty else { continue }
        if n == kAXRoleAttribute as String { role = str }
        if n == kAXDescriptionAttribute as String { description = str }
        if d == 0 {
            if n == kAXDocumentAttribute as String { document = str }
            if n == kAXTitleAttribute as String { windowTitle = str }
            if n == kAXValueAttribute as String { windowValue = str }
        }
        if mentionsColour(str) { colourValued += 1 }
    }
    // Only the recorded top-level palette title/value pair is explained.
    // A descendant named Color is still a candidate, even inside that window.
    if d == 0, !hasDocument, role == kAXWindowRole as String, windowTitle == "Color", windowValue == "Color" {
        paletteLabels += 2
    }
    // A large palette or Mixer tree alone says nothing about track headers.
    // Keep the document, rail and direct row in the same window traversal.
    var project = inProject && role != kAXWindowRole as String
    if d == 0, role == kAXWindowRole as String, let document, let url = URL(string: document) {
        project = url.isFileURL && (url.host ?? "").isEmpty && url.path.hasPrefix("/")
            && url.pathExtension.lowercased() == "logicx"
    }
    let rail = project && role == kAXGroupRole as String
        && description.map { headerDescriptions.contains($0.lowercased()) } == true
    if underRail, role == kAXLayoutItemRole as String { projectHeaders += 1 }
    switch kidsOrNil(e) {
    case .unreadable: unreadable += 1
    case .none: break
    case let .some(ks): for c in ks { walk(c, d + 1, inProject: project, underRail: rail) }
    }
}
for w in windows { walk(w, 0) }
print("elements visited        \(visited)")
print("child lists unreadable  \(unreadable)")
print("subtrees truncated      \(truncated)")
print("values mentioning colour \(colourValued)")
print("attributes of CGColor type \(axColorTyped)")
print("attribute reads failed  \(failedReads)")
print("additional colour candidates \(additionalCandidates)")
print("palette window labels   \(paletteLabels)")
print("project track headers   \(projectHeaders)")
print("collection colour candidates \(collectionCandidates)")
