import Foundation

enum DoctorRegistrations {
    // User scope only. A missing user file says nothing about project or managed registrations.
    static let files: [(name: String, path: String, key: String)] = [
        // https://code.claude.com/docs/en/mcp
        ("Claude Code", ".claude.json", "mcpServers"),
        // https://modelcontextprotocol.io/docs/develop/connect-local-servers
        // https://www.anthropic.com/engineering/desktop-extensions (bundle layout in SetupDoctor+DesktopBundle)
        ("Claude Desktop", "Library/Application Support/Claude/claude_desktop_config.json", "mcpServers"),
        // https://developers.openai.com/codex/mcp/
        ("Codex", ".codex/config.toml", "mcp_servers"),
        // https://cursor.com/docs/context/mcp
        ("Cursor", ".cursor/mcp.json", "mcpServers"),
        // https://code.visualstudio.com/docs/agents/reference/mcp-configuration
        // https://code.visualstudio.com/docs/configure/settings (default macOS profile)
        ("VS Code", "Library/Application Support/Code/User/mcp.json", "servers"),
        // https://docs.windsurf.com/es/windsurf/cascade/mcp
        ("Windsurf", ".codeium/windsurf/mcp_config.json", "mcpServers"),
        // https://zed.dev/faq and https://zed.dev/docs/ai/mcp
        ("Zed", ".config/zed/settings.json", "context_servers")
    ]

    static func commands(_ data: Data, key: String) -> [String]? {
        if key == "mcp_servers" {
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            return codex(text)
        }
        guard let root = try? JSONSerialization.jsonObject(with: data, options: [.json5Allowed]) as? [String: Any],
              let entries = root[key] as? [String: Any] else { return nil }
        var results: [String] = []
        for (name, value) in entries {
            let command = (value as? [String: Any])?["command"] as? String
            if let command, (command as NSString).lastPathComponent == "LogicProMCP" { results.append(command) }
            else if isProduct(name) { return nil }
        }
        return results
    }

    private static func isProduct(_ name: String) -> Bool {
        ["logic-pro-mcp", "logicpromcp", "logic_pro_mcp"].contains(name.lowercased())
    }

    // No interpolation, shell expansion, inline tables or multiline strings.
    // Reject ambiguous input rather than reporting that a registration is missing.
    static func codex(_ text: String) -> [String]? {
        var commands: [String] = []
        var server: String?
        var seen: Set<String> = []
        var hasCommand = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.contains("\"\"\"") || line.contains("'''") { return nil }
            if line.hasPrefix("[") {
                if let server, isProduct(server), !hasCommand { return nil }
                server = nil
                hasCommand = false
                if line.hasPrefix("[mcp_servers") {
                    guard let match = line.wholeMatch(of: /^\[mcp_servers\.([A-Za-z0-9_-]+|"[A-Za-z0-9_-]+"|'[A-Za-z0-9_-]+')(\.env)?\]\s*(?:#.*)?$/) else { return nil }
                    if match.2 != nil { continue }
                    let name = String(match.1).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    guard seen.insert(name).inserted else { return nil }
                    server = name
                }
            } else if line.hasPrefix("mcp_servers") { return nil }
            else if let server, line.hasPrefix("command") {
                guard !hasCommand, let match = line.wholeMatch(of: /^command\s*=\s*(?:"([^"\\]+)"|'([^']+)')\s*(?:#.*)?$/),
                      let value = match.1 ?? match.2 else { return nil }
                hasCommand = true
                let path = String(value)
                if (path as NSString).lastPathComponent == "LogicProMCP" { commands.append(path) }
                else if isProduct(server) { return nil }
            }
        }
        if let server, isProduct(server), !hasCommand { return nil }
        return commands.isEmpty ? nil : commands
    }

    static func inspect(version: (String) -> SetupDoctor.StaticVersionResult) -> [String: String] {
        let fm = FileManager.default
        var result: [String: String] = [:]
        for file in files {
            let url = fm.homeDirectoryForCurrentUser.appendingPathComponent(file.path)
            var paths: [String]?
            if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               values.isRegularFile == true, let size = values.fileSize, size <= 4_194_304,
               let data = try? Data(contentsOf: url) {
                paths = commands(data, key: file.key)
            }
            if file.name == "Claude Desktop", let bundle = SetupDoctor.bundledDesktopServer() {
                paths = (paths ?? []) + [bundle]
            }
            guard let paths, !paths.isEmpty else { result[file.name] = "not checked"; continue }
            var states: [String] = paths.count > 1 ? ["duplicate entries"] : []
            for path in paths.prefix(4) {
                if path.contains("/Cellar/") { states.append("pinned to Cellar") }
                guard path.hasPrefix("/"), !path.contains("$") else {
                    states.append("registered, target not checked")
                    continue
                }
                var directory: ObjCBool = false
                guard fm.fileExists(atPath: path, isDirectory: &directory), !directory.boolValue,
                      fm.isExecutableFile(atPath: path) else { states.append("target unavailable"); continue }
                if case let .version(raw) = version(path), DoctorClient.number(raw) != "unknown" {
                    let relation = SetupDoctor.compareVersions(raw, ServerConfig.serverVersion)
                    states.append("executable \(raw) " + (relation == 0 ? "matches doctor" : relation < 0 ? "older than doctor" : "newer than doctor"))
                } else { states.append("executable, version unknown") }
            }
            result[file.name] = states.joined(separator: ", ")
        }
        return result
    }
}
