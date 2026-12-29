import Foundation

extension DoctorSnapshot {
    mutating func diagnose(_ checks: [SetupDoctor.Check], intended: String?) {
        let target = DoctorClient(name: intended).name
        let view = client?.name == "unknown" ? starter : client?.name ?? principal
        let redirect = client == nil && target != "unknown" && target != view
        let intro = redirect ? "This is \(view)’s view. For \(target), ask its assistant to run logic_system doctor."
            : client == nil ? "This is \(view)’s view. For another app, ask its assistant to run logic_system doctor."
            : "\(view) · Server check"
        let (id, verdict, action) = firstCause(checks, redirect: redirect, intended: target)
        cause = id
        let works = readable.isEmpty ? "" : "Readable now — " + readable.joined(separator: ", ") + "."
        screen = [intro, verdict, action, works].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private func firstCause(_ checks: [SetupDoctor.Check], redirect: Bool, intended: String) -> (String, String, String) {
        let report = client == nil ? "Run LogicProMCP doctor --report." : "Ask for logic_system doctor with report=true."
        func failed(_ id: String) -> Bool { checks.contains { $0.id == id && $0.status == .fail } }
        let target = client?.name ?? intended
        if let registration = observations[target], registration.contains("target unavailable") {
            return ("target", "The configured server for \(target) is unavailable.", "Check the executable in \(target)’s MCP settings before restarting it.")
        }
        if redirect { return ("view", "This check cannot verify the other app’s permissions.", "") }
        if let copy = copies.first(where: { ($0.current || client == nil) && ($0.older || $0.missing) }) {
            let issue = copy.older ? "Server \(copy.version) is still running after installation of \(copy.installed)."
                : "A running server’s file is missing."
            let app = copy.starter == "unknown" ? "the app that started it" : copy.starter
            return ("stale", issue, "Quit \(app) completely and reopen it.")
        }
        if failed("logic.installation") { return ("install", "I couldn’t find Logic Pro.", "Check that Logic Pro is installed in Applications.") }
        if observations["Project"] == "no windows" {
            return ("no-project", "Logic is open without a project.", "Open one, then ask again.")
        }
        if failed("logic.application_state") {
            let stopped = checks.first { $0.id == "logic.application_state" }?.evidence["running"] == "false"
            return stopped ? ("stopped", "Logic Pro isn’t running.", "Open Logic Pro and a project, then run this check again.")
                : ("window", "No Logic project window is visible.", "Show the project window and run this check again.")
        }
        if let key = ["Accessibility", "PostEvent", "Automation Logic", "Automation System Events"].first(where: {
            permissions[$0] == "not_granted"
        }) {
            let impact = key == "PostEvent" ? "Key commands and typing are blocked."
                : key == "Accessibility" ? "Access to Logic’s controls is off." : "\(key) access is off."
            guard principal != "unknown" else {
                return ("principal", impact + " Launcher — \(starter). I can’t tell which app needs permission.", report)
            }
            let parts = os.split(separator: ".").compactMap { Int($0) }
            let version = OperatingSystemVersion(majorVersion: parts.first ?? 0, minorVersion: parts.dropFirst().first ?? 0, patchVersion: 0)
            let pane = key.hasPrefix("Automation") ? "System Settings > Privacy & Security > Automation"
                : PermissionGuidance.controlSettingsPath(version)
            let app = principal == "Codex" ? "Codex (ChatGPT.app)" : principal
            return (key, impact, "Check \(app) in \(pane). Reopen the client and check again.")
        }
        if observations["Application"]?.hasPrefix("silent") == true {
            return ("silence", "Logic did not answer two requests.", "Wait for Logic to finish loading, then run this check again.")
        }
        if failed("logic.blocking_dialog") {
            return ("dialog", "A dialog is open in Logic.", "Review the dialog in Logic before trying again.")
        }
        if observations["Text focus"] == "yes" {
            return ("text", "A text field in Logic has the keyboard.", "Finish editing before sending key commands.")
        }
        if observations["Secure keyboard entry"] == "on" {
            return ("secure", "Secure keyboard entry is on.", "Finish secure input before using key commands.")
        }
        if observations["Frontmost"] == "Logic", observations["Keyboard window"] == "another app" {
            let why = observations["Overlap"] == "yes" ? "Another app’s window covers Logic." : "Another app has the keyboard."
            return ("cover", why, "Bring the Logic project window forward before sending key commands.")
        }
        if observations["Track headers"]?.hasPrefix("unknown") == true {
            return ("headers", "I couldn’t read track headers in this view.", "Show the Tracks area and check again. If it persists, " + report)
        }
        if checks.contains(where: { $0.status == .fail && !$0.optional && !$0.id.hasPrefix("mcp.") }) || permissions.values.contains("not_verifiable") {
            return ("unknown", "I couldn’t confirm the cause.", report)
        }
        if !readable.isEmpty {
            let context = applicable.first { ["#1546", "#1585", "docs/SETUP.md"].contains($0.source) }
            return ("read", notes.first ?? "Logic answered.", context?.effect ?? "No setup change indicated by these reads.")
        }
        return ("unknown", "I couldn’t verify which controls can be read.", report)
    }

    // Render only bounded snapshot fields. Legacy check evidence, errors and
    // remediation strings can include paths, titles and user-provided text.
    var markdown: String {
        let summary = """
        ## Logic Pro MCP doctor
        \(screen)

        - Client \(client?.name ?? "CLI") \(client?.version ?? ""), launcher \(starter), responsible app \(principal)
        - Doctor \(ServerConfig.serverVersion), macOS \(os) (\(build)), Logic \(logic) (\(logicBuild)), \(variant)
        """
        var rows = [summary]
        for copy in copies {
            rows.append("- \(copy.current ? "This server" : "Peer") \(copy.version), on disk \(copy.installed), missing \(copy.missing), launcher \(copy.starter), responsible app \(copy.principal), MIDI lease \(copy.midiOwner)")
        }
        for table in [permissions, observations] {
            for key in table.keys.sorted() { rows.append("- \(key) — \(table[key]!)") }
        }
        rows += applicable.map { "- \($0.effect) (\($0.source))" }
        rows += notes.map { "- " + $0 }
        rows.append("No writes tested.")
        var form = URLComponents(string: "https://github.com/MongLong0214/logic-pro-mcp/issues/new")!
        let body = rows.joined(separator: "\n")
        form.queryItems = [.init(name: "template", value: "bug_report.yml"),
                           .init(name: "macos", value: os), .init(name: "logic_version", value: logic),
                           .init(name: "doctor_report", value: body)]
        if (form.string?.utf8.count ?? 0) > 1900 {
            form.queryItems?.removeLast()
            form.queryItems?.append(.init(name: "doctor_report", value: summary))
            rows.append("Paste the full report above into the form.")
        }
        return rows.joined(separator: "\n") + "\n\n" + (form.string ?? "")
    }
}
