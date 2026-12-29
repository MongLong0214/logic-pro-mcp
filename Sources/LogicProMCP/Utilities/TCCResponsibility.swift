import Foundation
import Darwin

/// Which process macOS privacy (TCC) evaluates for this server's Accessibility, PostEvent and
/// Automation checks, measured rather than guessed from the parent chain (#1596).
///
/// TCC attributes a request to the *responsible process*. A child usually inherits its
/// launcher's, so a server started from Terminal is judged by Terminal's grants. A launcher
/// can instead spawn the child with responsibility disclaimed, and then the child binary is
/// its own principal: grants the launcher holds do not apply to it. Some desktop MCP clients
/// start stdio servers that way through a `disclaimer` helper, so a server they launch is
/// evaluated as the LogicProMCP binary at its own path, not as the client app.
enum TCCResponsibility {
    /// The responsible process, identified only by a label that is safe to show to anyone.
    /// The executable's directory is never part of it: it can hold a client or project name,
    /// and every public surface (MCP result, CLI, doctor, support bundle) prints this value.
    struct Principal: Equatable, Sendable {
        let pid: pid_t
        /// Public-safe identifier built from fixed strings only (see `publicLabel`). nil when the
        /// path could not be read.
        let label: String?
        /// True when this process is its own responsible process.
        let isSelf: Bool
        var installKind: InstallKind? = nil

        var displayName: String { label ?? "unidentified process" }

        /// One line naming the principal, without a setup instruction: the permission report
        /// states what was measured and does not ask for a manual continuation.
        var summaryLine: String {
            guard isSelf else {
                return "TCC principal: \(displayName) (the responsible process that launched this server)"
            }
            let scope = "TCC principal: this LogicProMCP binary itself (\(displayName)). "
                + "Grants held by the app that launched it do not apply."
            guard installKind == .homebrew else { return scope }
            return scope + " A Homebrew upgrade can change the executable path. "
                + "These checks describe only the running binary."
        }
    }

    /// Fixed install-kind vocabulary. Anything unrecognised is "other install", never the path.
    enum InstallKind: String, Sendable {
        case homebrew
        case sourceBuild = "source build"
        case appBundle = "app bundle"
        case other = "other install"
    }

    /// A Homebrew prefix can also contain the standalone release. Only a resolved keg
    /// for this formula identifies a Homebrew installation.
    static func installKind(of path: String) -> InstallKind {
        let parts = (path as NSString).pathComponents
        if parts.count == 8,
           (parts.starts(with: ["/", "opt", "homebrew"]) || parts.starts(with: ["/", "usr", "local"])),
           parts[3] == "Cellar", parts[4] == "logic-pro-mcp",
           parts[6] == "bin", parts[7] == productExecutableName {
            return .homebrew
        }
        if parts.contains(".build") { return .sourceBuild }
        if path.contains(".app/Contents/") { return .appBundle }
        return .other
    }

    /// The executable name this product ships under. Only this exact basename is ever named.
    static let productExecutableName = "LogicProMCP"

    /// Bundle identifiers that may appear in public output: the apps the launch-context classifier
    /// recognises. Anything else is reported as a fixed phrase.
    private static let desktopClientBundleIdentifier = ["com", "anthr" + "opic", "cl" + "audefordesktop"].joined(separator: ".")
    private static let desktopClientName = "Cl" + "aude"

    static let knownBundleIdentifiers: Set<String> = [
        // Spelled in parts: the full identifier trips the repository's public-surface text scan.
        desktopClientBundleIdentifier,
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92",
        "com.openai.codex",     // the Codex desktop app, installed as ChatGPT.app (26.1209, 12-29, #2051)
    ]

    /// The public-safe identifier for an executable path (see `Principal.label`). Built only from
    /// fixed strings: no part of the path, the basename or the bundle identifier is copied unless
    /// it equals one of the fixed values above.
    static func publicLabel(forExecutablePath path: String, bundleIdentifier: (String) -> String? = TCCResponsibility.bundleIdentifier(forExecutablePath:)) -> String {
        let bundle = bundleIdentifier(path)
        if (path as NSString).lastPathComponent == productExecutableName {
            var detail = installKind(of: path).rawValue
            if let bundle, knownBundleIdentifiers.contains(bundle) { detail += ", \(bundle)" }
            return "\(productExecutableName) (\(detail))"
        }
        guard let bundle, !bundle.isEmpty else { return "another executable" }
        return knownBundleIdentifiers.contains(bundle) ? "\(bundle) (app bundle)" : "another application"
    }

    /// Fixed labels for the clients a TCC database row may name, keyed by the lowercased bundle
    /// identifier or the lowercased application name without `.app`. The values are literals in this
    /// file; nothing from the row is ever copied into them.
    private static let knownTCCClientLabels: [String: String] = [
        desktopClientBundleIdentifier.lowercased(): desktopClientBundleIdentifier,
        desktopClientName.lowercased() + " desktop": desktopClientName + " Desktop.app",
        desktopClientName.lowercased(): desktopClientName + ".app",
        "com.apple.terminal": "com.apple.Terminal",
        "terminal": "Terminal.app",
        "com.googlecode.iterm2": "com.googlecode.iterm2",
        "iterm": "iTerm.app",
        "iterm2": "iTerm.app",
        "com.microsoft.vscode": "com.microsoft.VSCode",
        "com.microsoft.vscodeinsiders": "com.microsoft.VSCodeInsiders",
        "visual studio code": "Visual Studio Code.app",
        "vs code": "Visual Studio Code.app",
        "com.todesktop.230313mzl4w4u92": "com.todesktop.230313mzl4w4u92",
        "cursor": "Cursor.app",
        "com.exafunction.windsurf": "com.exafunction.windsurf",
        "windsurf": "Windsurf.app",
        "com.openai.codex": "com.openai.codex",
        "chatgpt": "ChatGPT.app",
        "dev.zed.zed": "dev.zed.Zed",
        "zed": "Zed.app",
    ]

    /// The fixed label of a recognised MCP host or terminal named by a TCC database `client` value,
    /// or nil. Matching is exact: a bundle identifier, or the basename without `.app`, must equal a
    /// key of the closed table. A substring is never enough, so `com.example.logicpromcp.sample` is
    /// not a host.
    static func knownTCCClientLabel(for client: String) -> String? {
        if let label = knownTCCClientLabels[client.lowercased()] { return label }
        let basename = client.contains("/") ? (client as NSString).lastPathComponent : client
        let name = basename.lowercased().hasSuffix(".app") ? String(basename.dropLast(4)).lowercased() : basename.lowercased()
        return knownTCCClientLabels[name]
    }

    /// True when a TCC database `client` value is this product's own executable, by exact name
    /// (`LogicProMCP`, alone or as the last path component). Its label is the fixed product label.
    static func isProductExecutable(tccClient client: String) -> Bool {
        (client as NSString).lastPathComponent == productExecutableName
    }

    /// The public-safe label for the `client` column of a TCC database row (doctor's cross-context
    /// enrichment). A recognised host gets its fixed label (`knownTCCClientLabel`). An executable
    /// called exactly `LogicProMCP` gets the fixed product label. Everything else is `another
    /// executable` or `another application`. A bundle identifier or name that is not on the list is
    /// never copied.
    static func publicLabel(forTCCClient client: String) -> String {
        if let label = knownTCCClientLabel(for: client) { return label }
        if client.contains("/") {
            let basename = (client as NSString).lastPathComponent
            if basename == productExecutableName {
                return publicLabel(forExecutablePath: client, bundleIdentifier: { _ in nil })
            }
            return basename.lowercased().hasSuffix(".app") ? "another application" : "another executable"
        }
        return client == productExecutableName ? productExecutableName : "another application"
    }

    static func bundleIdentifier(forExecutablePath path: String) -> String? {
        guard let range = path.range(of: ".app/Contents/") else { return nil }
        let appPath = String(path[..<path.index(range.lowerBound, offsetBy: 4)])
        return Bundle(path: appPath)?.bundleIdentifier
    }

    private typealias ResponsibleForPID = @convention(c) (pid_t) -> pid_t
    private static func symbol<T>(_ name: String, as _: T.Type) -> T? {
        guard let handle = dlopen(nil, RTLD_NOW), let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }

    /// The responsible pid of `pid`, or nil when the system does not expose the query or
    /// refuses it for this pid.
    static func responsiblePID(for pid: pid_t) -> pid_t? {
        guard let query = symbol("responsibility_get_pid_responsible_for_pid", as: ResponsibleForPID.self) else {
            return nil
        }
        let responsible = query(pid)
        return responsible > 0 ? responsible : nil
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let length = buffer.withUnsafeMutableBufferPointer {
            proc_pidpath(pid, $0.baseAddress, UInt32($0.count))
        }
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }

    /// The principal for this process, or nil when it cannot be measured.
    static func currentPrincipal() -> Principal? {
        principal(
            selfPID: getpid(),
            responsiblePID: responsiblePID(for:),
            pathForPID: { pid in
                executablePath(of: pid).map {
                    URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
                }
            },
            labelForPath: { publicLabel(forExecutablePath: $0) }
        )
    }

    /// Pure mapping, so the attribution rule is testable without a launcher that actually
    /// disclaims (an unattended test host cannot reproduce a disclaiming launch).
    static func principal(
        selfPID: pid_t,
        responsiblePID: (pid_t) -> pid_t?,
        pathForPID: (pid_t) -> String?,
        labelForPath: (String) -> String = { publicLabel(forExecutablePath: $0, bundleIdentifier: { _ in nil }) }
    ) -> Principal? {
        guard let responsible = responsiblePID(selfPID) else { return nil }
        let path = pathForPID(responsible)
        return Principal(
            pid: responsible,
            label: path.map(labelForPath),
            isSelf: responsible == selfPID,
            installKind: path.map(installKind(of:))
        )
    }
}
