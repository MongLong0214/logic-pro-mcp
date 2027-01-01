import Foundation

extension DoctorSnapshot {
    mutating func diagnose(_ checks: [SetupDoctor.Check], intended: String?) {
        if let dialog = checks.first(where: { $0.id == "logic.blocking_dialog" }) {
            observations["Blocking dialog"] = dialog.status == .fail ? "yes" : dialog.status == .pass ? "no" : "unknown"
        }
        let target = DoctorClient(name: intended).name
        let view = client?.name == "unknown" ? starter : client?.name ?? principal
        let terminal = ["Terminal", "iTerm"].contains(view)
        let redirect = client == nil && target != "unknown" && target != view && !(terminal && target == "Claude Code")
        let intro = redirect ? "This is \(view)’s view. For \(target), ask its assistant to run logic_system doctor."
            : client == nil ? "This is \(view)’s view. For another app, ask its assistant to run logic_system doctor."
            : client?.name == "unknown" ? "Server check" : "\(view) · Server check"
        let (id, verdict, action) = firstCause(checks, redirect: redirect, intended: target)
        cause = id
        let works = id == "read" ? "" : readableSummary
        screen = [intro, verdict, action, works].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private var readableSummary: String {
        readable.isEmpty ? "" : "Readable now — " + readable.joined(separator: ", ") + "."
    }

    private func firstCause(_ checks: [SetupDoctor.Check], redirect: Bool, intended: String) -> (String, String, String) {
        let report = client == nil ? "Run LogicProMCP doctor --report." : "Ask for logic_system doctor with report=true."
        let followUp = "If it persists, " + report.prefix(1).lowercased() + String(report.dropFirst())
        func failed(_ id: String) -> Bool { checks.contains { $0.id == id && $0.status == .fail } }
        let target = client?.name ?? intended
        if let registration = observations[target],
           registration.contains("target unavailable") || registration.contains("older than doctor") {
            return ("target", "The configured server for \(target) is unavailable or outdated.", "Check the executable in \(target)’s MCP settings before restarting it.")
        }
        if redirect { return ("view", "This check cannot verify the other app’s permissions.", "") }
        let affected = copies.first { $0.current && $0.stale }
            ?? copies.first { $0.midiOwner && $0.stale }
            ?? copies.first { client == nil && $0.stale }
        if let copy = affected {
            let issue: String
            if copy.missing { issue = "A running server’s file is missing." }
            else if copy.replaced { issue = "An old server is still running. It started before the installed file changed." }
            else if copy.version == "unknown" { issue = "A server is running from an older Homebrew installation (\(copy.installed))." }
            else { issue = "Server \(copy.version) is still running after an upgrade." }
            let app = copy.starter == "unknown" ? "the app that started it" : copy.starter
            let ports = copy.midiOwner && !copy.current ? " It holds the MIDI ports." : ""
            return ("stale", issue + ports, "Quit \(app) completely and reopen it.")
        }
        if failed("logic.installation") { return ("install", "I couldn’t find Logic Pro.", "Check that Logic Pro is installed in Applications.") }
        let app = principal == "Codex" ? "Codex (ChatGPT.app)" : principal
        let parts = os.split(separator: ".").compactMap { Int($0) }
        let version = OperatingSystemVersion(majorVersion: parts.first ?? 0, minorVersion: parts.dropFirst().first ?? 0, patchVersion: 0)
        let settings = PermissionGuidance.controlSettingsPath(version)
        let override = PermissionGuidance.usesAppProtectionOverride(version)
        if observations["Project"] != nil {
            return ("no-project", "Logic is open without a project.", "Open one, then ask again.")
        }
        if observations["Application"]?.hasPrefix("silent") == true {
            // #2048: reads of 8.4 s on 27.3.1, where the fix was this setting. Waiting stays the first step.
            let setting = override && permissions["Accessibility"] == "granted" && principal != "unknown"
                ? " If it happens again, check Logic Pro under System & App Protection Override for \(app)." : ""
            return ("silence", "Logic did not answer two requests.", "Wait for Logic to finish loading, then run this check again." + setting)
        }
        if failed("logic.application_state") {
            let stopped = checks.first { $0.id == "logic.application_state" }?.evidence["running"] == "false"
            return stopped ? ("stopped", "Logic Pro isn’t running.", "Open Logic Pro and a project, then run this check again.")
                : ("window", "No Logic project window is visible.", "Show the project window and run this check again.")
        }
        // #2048: macOS answers "granted" for this process, and Logic's controls still answer it nothing.
        // On 27.3.1 one user's fix was both steps, Logic Pro set to Always and the app reopened.
        if permissions["Accessibility"] == "granted", observations["Control reads"] == "no answer",
           checks.contains(where: { $0.id == "logic.application_state" && $0.status == .pass }) {
            guard principal != "unknown" else {
                return ("principal", "Launcher — \(starter). I can’t tell which app needs permission.", report)
            }
            let change = override ? "In \(settings), set Logic Pro to Always for \(app)." : "Check \(app) in \(settings)."
            return ("access", "macOS lists access to Logic’s controls as allowed, but \(app) gets no answer from them.",
                    change + " Quit and reopen \(app), then check again.")
        }
        if let key = ["Accessibility", "PostEvent", "Automation Logic", "Automation System Events"].first(where: {
            permissions[$0] == "not_granted" || permissions[$0] == "not_asked"
        }) {
            if client == nil && ["Terminal", "iTerm"].contains(principal) && intended == "unknown" {
                let hasCLI = ["Claude Code", "Codex"].contains { name in
                    observations[name].map { $0 != "not checked" } ?? false
                }
                if !hasCLI {
                    return ("view", "This check can’t judge the permissions of your desktop apps.",
                            "Ask the affected assistant to run logic_system doctor.")
                }
            }
            if client != nil && permissions[key] == "not_asked" {
                let service = key == "Automation Logic" ? "Logic" : "System Events"
                return (key, "macOS hasn’t asked for permission to control \(service).",
                        "Ask this assistant to run logic_system permissions {request: true}.")
            }
            guard principal != "unknown" else {
                return ("principal", "Launcher — \(starter). I can’t tell which app needs permission.", report)
            }
            if key == "PostEvent" {
                // Only a control that was read shows that the app can control Logic.
                let controls = permissions["Accessibility"] == "granted" && !readable.isEmpty
                let allowed = controls ? "\(app) can control Logic, but " : ""
                let problem = os.hasPrefix("27.") ? "Open macOS 27 issue #1967. " : ""
                let reason = observations["PostEvent reason"].map { " " + $0 } ?? ""
                return (key, allowed + "macOS refuses its key presses. Key commands and typing are blocked." + reason, problem + report)
            }
            if key == "Automation Logic" || key == "Automation System Events" {
                let service = key == "Automation Logic" ? "Logic" : "System Events"
                if permissions[key] == "not_asked" {
                    return (key, "macOS hasn’t asked whether \(app) may control \(service).",
                            "Run LogicProMCP --request-permissions from the same client to request access.")
                }
                return (key, "macOS refused \(app) access to \(service).",
                        "In System Settings > Privacy & Security > Automation, allow \(app) to control \(service).")
            }
            return (key, "Access to Logic’s controls is off.", "Check \(app) in \(settings). Reopen the client and check again.")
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
        if ["Track headers", "Playback", "Windows"].contains(where: { observations[$0]?.hasPrefix("timeout") == true }) {
            return ("timeout", "Logic answered, but a control took too long to read.", report)
        }
        if observations["Track headers"]?.hasPrefix("unknown") == true {
            if readable.contains("Library or Browser") {
                return ("panel", "A browser is open and I couldn’t read track headers.",
                        "Close the browser and show the Tracks area. " + followUp)
            }
            return ("headers", "I couldn’t read track headers in this view.", "Show the Tracks area and check again. " + followUp)
        }
        if checks.contains(where: { $0.status == .fail && !$0.optional && !$0.id.hasPrefix("mcp.") && !$0.id.hasPrefix("permissions.") }) {
            return ("unknown", "I couldn’t confirm the cause.", report)
        }
        if observations["Playback"]?.hasPrefix("unknown") == true {
            return ("transport", "I couldn’t read the playback controls in this view.", report)
        }
        if observations["Completion"] != nil {
            return ("timeout", "Some checks did not finish. The report contains the answers received.", report)
        }
        if !readable.isEmpty {
            let context = applicable.first { ["#1546", "#1585", "docs/SETUP.md"].contains($0.source) }
            let granted = ["Accessibility", "Automation Logic", "Automation System Events", "PostEvent"]
                .allSatisfy { permissions[$0] == "granted" }
            let front = observations["Frontmost"]
            let keyboard = front == "Logic" && observations["Keyboard window"] == "Logic" && observations["Secure keyboard entry"] == "off"
                && observations["Text focus"] == "no" && observations["Typing"] == "ASCII capable"
            let controls = ["Windows", "Playback", "Track headers"].allSatisfy { readable.contains($0) }
            let summary = granted && keyboard && controls
                ? "The setup is fine: permissions, keyboard and Logic all answered."
                : "The report shows which controls I could read."
            // Keys go to the front app, also one without a window. A window covers Logic only where one was seen over it.
            let elsewhere = front != "another app" ? ""
                : observations["Overlap"] == "yes" ? "Another app’s window covers Logic. " : "Another app has the keyboard. "
            return ("read", notes.first ?? "Logic answered.", elsewhere + (context?.effect ?? summary))
        }
        return ("unknown", "I couldn’t verify which controls can be read.", report)
    }

    // Render only bounded snapshot fields. Legacy check evidence, errors and
    // remediation strings can include paths, titles and user-provided text.
    var markdown: String {
        var identity = "Client CLI"
        if let client {
            identity = client.name == "unknown" ? "Client not named" : "Client " + client.name
            if client.name != "unknown", client.version != "unknown" { identity += " " + client.version }
        }
        if starter != "unknown" { identity += ", launcher " + starter }
        let summary = """
        ## Logic Pro MCP doctor
        \(screen)

        - \(identity), responsible app \(principal)
        - Doctor \(ServerConfig.serverVersion), macOS \(os) (\(build)), Logic \(logic) (\(logicBuild)), \(variant)
        """
        var rows = [summary]
        if cause == "read", !readable.isEmpty { rows.append("- " + readableSummary) }
        for copy in copies {
            rows.append("- \(copy.current ? "This server" : "Peer") \(copy.version), on disk \(copy.installed), missing \(copy.missing), changed since launch \(copy.replaced), older \(copy.older), launcher \(copy.starter), responsible app \(copy.principal), MIDI lease \(copy.midiOwner)\(copy.idle ? ", idle" : "")")
        }
        for table in [permissions, observations] {
            for key in table.keys.sorted() { rows.append("- \(key) — \(table[key]!)") }
        }
        rows += applicable.map { "- \($0.effect) (\($0.source))" }
        rows += notes.map { "- " + $0 }
        rows.append("No writes tested.")
        var form = URLComponents(string: "https://github.com/MongLong0214/logic-pro-mcp/issues/new")!
        let body = rows.joined(separator: "\n")
        var fields = [URLQueryItem(name: "template", value: "bug_report.yml"),
                      URLQueryItem(name: "macos", value: os), URLQueryItem(name: "logic_version", value: logic)]
        for (key, field) in [("Logic interface language", "logic_language"), ("Input source", "input_source")] {
            if let value = observations[key], value != "unknown" {
                fields.append(URLQueryItem(name: field, value: value))
            }
        }
        form.queryItems = fields + [URLQueryItem(name: "doctor_report", value: body)]
        func address() -> String { (form.string ?? "").replacingOccurrences(of: "+", with: "%2B") }
        if address().utf8.count > 6000 {
            form.queryItems?.removeLast()
            form.queryItems?.append(.init(name: "doctor_report", value: summary))
            rows.append("Paste the full report above into the form.")
        }
        return rows.joined(separator: "\n") + "\n\n" + address()
    }
}
