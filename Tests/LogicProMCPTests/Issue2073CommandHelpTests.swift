import Foundation
import MCP
import Testing
@testable import LogicProMCP

@Suite("#2073 the help says what each command takes")
struct Issue2073CommandHelpTests {
    private func help(_ category: String) async -> String {
        sharedToolText(await SystemDispatcher.handle(
            command: "help", params: ["category": .string(category)], router: ChannelRouter(), cache: StateCache()))
    }

    /// What stands between the braces of the command's own line, or nil without a line.
    private func parameters(of command: String, in help: String) -> String? {
        let line = help.range(of: "(?m)^  \(command) *-> \\{[^\\n]*(\\n {20,}[^\\n]*)*", options: .regularExpression).map { help[$0] }
        return line.map { $0.components(separatedBy: " — ")[0] }
    }

    @Test("every registered command has its line, with every parameter and the confirmation it needs")
    func everyCommandIsDescribed() async {
        var noLine: [String] = [], unnamed: [String] = [], unconfirmed: [String] = []
        for (tool, specs) in Dictionary(grouping: OperationRegistry.specs, by: \.tool) {
            let text = await help(tool.rawValue.replacingOccurrences(of: "logic_", with: ""))
            for spec in specs {
                guard let line = parameters(of: spec.command, in: text) else {
                    noLine.append(spec.id.rawValue)
                    continue
                }
                let missing = spec.allowedParams.sorted().filter {
                    $0 != "confirmed" && line.range(of: "\\b\($0)\\b", options: .regularExpression) == nil
                }
                if !missing.isEmpty { unnamed.append("\(spec.id.rawValue): \(missing.joined(separator: ", "))") }
                let needed = spec.confirmation == .l2 || spec.confirmation == .l3
                    || OperationRegistry.parameterContracts[spec.id]?.required.contains(["confirmed"]) == true
                if needed ? !line.contains("confirmed: true")
                    : spec.allowedParams.contains("confirmed") && !line.contains("confirmed?: true") {
                    unconfirmed.append(spec.id.rawValue)
                }
            }
        }
        #expect(noLine.isEmpty, "\(noLine.count) without a line: \(noLine.sorted())")
        #expect(unnamed.isEmpty, "\(unnamed.count) with parameters left out: \(unnamed.sorted())")
        #expect(unconfirmed.isEmpty, "\(unconfirmed.count) without the confirmation: \(unconfirmed.sorted())")
        let wrong = Set(noLine + unconfirmed + unnamed.map { String($0.prefix { $0 != ":" }) })
        #expect(wrong.isEmpty, "\(wrong.count) of \(OperationRegistry.specs.count) commands are described wrongly")
    }

    @Test("each tool's description ends with the commands that need confirmed: true, and names only what the registry has")
    func descriptionsAgreeWithTheRegistry() throws {
        for tool in ServerCatalog.tools {
            let text = try #require(tool.description)
            let specs = OperationRegistry.specs.filter { $0.tool.rawValue == tool.name }
            let accepted = Dictionary(uniqueKeysWithValues: specs.map { ($0.command, $0.allowedParams) })
            let sentence = try #require(text.components(separatedBy: ". ").last)
            for spec in specs where spec.confirmation == .l2 || spec.confirmation == .l3 {
                #expect(sentence.hasSuffix("confirmed: true.")
                    && sentence.range(of: "\\b\(spec.command)\\b", options: .regularExpression) != nil, "\(spec.id.rawValue)")
            }
            for list in text.matches(of: /Commands: ([a-z_, ]+)\./) {
                let unknown = Set(list.1.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }).subtracting(accepted.keys)
                #expect(unknown.isEmpty, "\(tool.name) lists \(unknown.sorted())")
            }
            for match in text.matches(of: /\b([a-z_]+(?:\/[a-z_]+)*) -> \{/) {
                let keys = Self.keys(in: text[match.range.upperBound...])
                for command in match.1.split(separator: "/").map(String.init) {
                    guard let params = accepted[command] else { continue }
                    #expect(keys.subtracting(params).isEmpty, "\(tool.name) \(command) does not take \(keys.subtracting(params).sorted())")
                }
            }
        }
    }

    /// The `key:` names of one brace pair, without those of nested values and quoted text.
    private static func keys(in text: Substring) -> Set<String> {
        var depth = 1, quoted = false, top = ""
        for character in text {
            if character == "\"" { quoted.toggle() }
            if quoted { continue }
            if "{[(".contains(character) { depth += 1 }
            if "}])".contains(character) { depth -= 1 }
            if depth == 0 { break }
            if depth == 1 { top.append(character) }
        }
        return Set(top.matches(of: /(?:^|[, +])(\w+)\??:(?!\/\/)/).map { String($0.1) })
    }
}
