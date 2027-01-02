import Foundation
import MCP

/// Where a plug-in's side chain listens (#291 R4), and how Logic writes that in the pop-up:
/// `내부`, `오디오 1 (Audio 1)  (오디오 1)`, `Input 1  (입력 1)`, `Bus 7  (버스 7)`.
enum SideChainSource: Equatable, Sendable {
    /// Logic's own first entry: the plug-in listens to its own strip.
    case own
    case bus(Int)
    case input([Int])
    /// A strip by the name it shows in the Mixer.
    case track(String)

    static let shape = "{kind:\"none\"}, {kind:\"bus\", number:N}, {kind:\"input\", ports:[N]} or {kind:\"track\", name:\"...\"}"

    var token: String {
        switch self {
        case .own: "none"
        case .bus(let number): "bus:\(number)"
        case .input(let ports): "input:" + ports.map(String.init).joined(separator: "-")
        case .track(let name): "track:" + name
        }
    }

    init?(token: String) {
        if token == "none" { self = .own; return }
        guard let colon = token.firstIndex(of: ":") else { return nil }
        let rest = String(token[token.index(after: colon)...])
        switch token[..<colon] {
        case "bus": guard let number = Int(rest) else { return nil }; self = .bus(number)
        case "input": self = .input(rest.split(separator: "-").compactMap { Int($0) })
        case "track": self = .track(rest)
        default: return nil
        }
    }

    var json: [String: Any] {
        switch self {
        case .own: ["kind": "none"]
        case .bus(let number): ["kind": "bus", "number": number]
        case .input(let ports): ["kind": "input", "ports": ports]
        case .track(let name): ["kind": "track", "name": name]
        }
    }

    /// Whether the pop-up's caption is the menu's entry `title`, such as "Vox (Audio 1)  (Audio 1)": the whole entry, its
    /// name or a part in brackets, its bus before the receiver arrow ("Bus 1" of "Bus 1 ← Keys"), or its beginning cut
    /// short with an ellipsis. "Vox 1" is not "Vox 10 (Audio 10)".
    static func caption(_ caption: String, names title: String) -> Bool {
        #if DEBUG
        LanguageTrace.compared("side chain: caption with its menu")
        #endif
        guard !caption.isEmpty else { return false }
        if caption.hasSuffix("…") {
            let head = caption.dropLast().trimmingCharacters(in: .whitespaces)
            return !head.isEmpty && title.hasPrefix(head)
        }
        var from = title.startIndex
        while let found = title.range(of: caption, range: from..<title.endIndex) {
            let before = title[..<found.lowerBound], after = title[found.upperBound...]
            if before.isEmpty || before.hasSuffix("("),
               after.isEmpty || after.hasPrefix(")") || after.hasPrefix(" (") || after.hasPrefix("  (") || after.hasPrefix(" ←") {
                return true
            }
            from = title.index(after: found.lowerBound)
        }
        return false
    }

    static func parse(_ value: Value) -> (value: SideChainSource?, problem: String?) {
        guard let object = value.objectValue, let kind = object["kind"]?.stringValue else { return (nil, "expected \(shape)") }
        let fields = Set(object.keys).subtracting(["kind"])
        switch kind {
        case "none" where fields.isEmpty: return (SideChainSource.own, nil)
        case "bus":
            guard fields == ["number"], let number = object["number"]?.intValue, OutputAssignment.busNumbers.contains(number) else { break }
            return (.bus(number), nil)
        case "input":
            guard fields == ["ports"], let ports = object["ports"]?.arrayValue?.compactMap(\.intValue),
                  ports.count == object["ports"]?.arrayValue?.count, ports.count == 1 || (ports.count == 2 && ports[0] < ports[1]),
                  ports.allSatisfy({ $0 > 0 }) else { break }
            return (.input(ports), nil)
        case "track":
            guard fields == ["name"], let name = object["name"]?.stringValue, !name.isEmpty else { break }
            return (.track(name), nil)
        default: break
        }
        return (nil, "expected \(shape)")
    }

    /// One entry of the pop-up. `inSubmenu` is false for the first level, where Logic's own `none` entry stands and
    /// the current source is repeated.
    struct Entry: Equatable {
        let title: String
        let inSubmenu: Bool
        let checked: Bool
    }

    /// The entries that mean `self`. The menu repeats the current source on its first level; only submenu entries are chosen.
    func matches(in entries: [Entry]) -> [Int] {
        entries.indices.filter { index in
            let entry = entries[index]
            if self == .own { return SideChainSource.isDefault(entry, among: entries) }
            return entry.inSubmenu && means(entry.title)
        }
    }

    /// The source the menu marks, or nil when it marks none or more than one.
    static func current(in entries: [Entry]) -> (source: SideChainSource?, title: String)? {
        let marked = entries.filter(\.checked)
        let below = marked.filter(\.inSubmenu)
        if below.count == 1, marked.allSatisfy({ $0.title == below[0].title }) { return (read(below[0].title), below[0].title) }
        guard marked.count == 1, isDefault(marked[0], among: entries) else { return nil }
        return (SideChainSource.own, marked[0].title)
    }

    /// The first-level entry that no submenu repeats. `내부` in one plug-in, `내장` in another: the place says it, not the word.
    private static func isDefault(_ entry: Entry, among entries: [Entry]) -> Bool {
        !entry.inSubmenu && !entries.contains { $0.inSubmenu && $0.title == entry.title }
    }

    /// The part before Logic's translated repetition: `Input 1  (입력 1)` is `Input 1`.
    private static func head(_ title: String) -> String {
        guard title.hasSuffix(")"), let gap = title.range(of: "  (", options: .backwards) else { return title }
        return String(title[..<gap.lowerBound])
    }

    static func read(_ title: String) -> SideChainSource? {
        #if DEBUG
        LanguageTrace.parses("sideChainSource", title)
        #endif
        let head = head(title)
        // The side chain menu lists what reaches this strip, so a bus a strip feeds reads `Bus 1 ← Keys` as in an
        // input menu (#2048). The input menus' reader cuts at that receiver arrow; the title stays as Logic shows it.
        switch InputAssignment.classifiedMenuTitle(head) {
        case .bus(let bus)?: return .bus(bus)
        case .physical(let ports)?: return .input(ports)
        case .noInput?, nil: break
        }
        guard head.hasSuffix(")"), let gap = head.range(of: " (", options: .backwards), gap.lowerBound > head.startIndex else { return nil }
        return .track(String(head[..<gap.lowerBound]))
    }

    private func means(_ title: String) -> Bool { SideChainSource.read(title) == self }
}
