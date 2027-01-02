import Foundation
import Testing
@testable import LogicProMCP

private func doctorV3Permissions() -> PermissionChecker.PermissionStatus {
    .init(
        accessibilityState: .granted,
        automationState: .granted,
        systemEventsAutomationState: .granted,
        postEventAccessState: .granted
    )
}

private func doctorV3Approvals() -> [ManualValidationChannel: ManualValidationApproval] {
    Dictionary(uniqueKeysWithValues: ManualValidationChannel.allCases.map {
        ($0, ManualValidationApproval(approvedAt: Date(timeIntervalSince1970: 0), note: "test"))
    })
}

private func doctorV3Runtime(
    resolvedExecutablePath: String? = "/opt/homebrew/bin/LogicProMCP",
    registration: SetupDoctor.ClaudeRegistration = .registered(command: "/opt/homebrew/bin/LogicProMCP"),
    readClaudeRegistration: (() -> SetupDoctor.ClaudeRegistration)? = nil,
    exists: @escaping (String) -> Bool = { _ in true },
    executable: @escaping (String) -> Bool = { _ in true },
    regular: @escaping (String) -> Bool = { _ in true },
    directory: @escaping (String) -> Bool = { _ in true },
    logicApps: @escaping () -> [SetupDoctor.LogicAppInfo] = {
        [SetupDoctor.LogicAppInfo(path: "/Applications/Logic Pro.app", version: LogicProSupport.latestValidatedLogicVersion, bundleID: ServerConfig.logicProBundleID, readable: true)]
    },
    commandHandler: @escaping (String, [String]) -> SetupDoctor.CommandOutput? = { executable, arguments in
        if executable == "/usr/bin/codesign" { return .init(exitCode: 0, stdout: "", stderr: "") }
        if executable == "/usr/bin/xattr" { return .init(exitCode: 1, stdout: "", stderr: "No such xattr") }
        if executable == "/usr/bin/lipo" { return .init(exitCode: 0, stdout: "arm64\n", stderr: "") }
        if executable == "/usr/bin/strings", arguments.count == 2 {
            return .init(exitCode: 0, stdout: "\(ServerConfig.versionMarker)\n", stderr: "")
        }
        if executable == "/opt/homebrew/bin/brew" || executable == "/usr/local/bin/brew" {
            return .init(exitCode: 0, stdout: "logic-pro-mcp \(ServerConfig.serverVersion)\n", stderr: "")
        }
        return nil
    }
) -> SetupDoctor.Runtime {
    var runtime = SetupDoctor.Runtime(
        resolveExecutablePath: { _ in resolvedExecutablePath },
        fileExists: exists,
        isExecutableFile: executable,
        logicProRunning: { true },
        logicProHasVisibleWindow: { true },
        runCommand: { executable, arguments in
            commandHandler(executable, arguments).map(SetupDoctor.CommandResult.completed)
                ?? .spawnFailed("test_command_unavailable")
        },
        readClaudeRegistration: readClaudeRegistration ?? { registration }
    )
    runtime.runningExecutableIdentity = resolvedExecutablePath.map(SetupDoctor.Runtime.resolvedPath)
    runtime.logicApps = logicApps
    runtime.shareDirProbe = { .complete(path: "/opt/homebrew/share/logic-pro-mcp", source: "brew_pkgshare") }
    runtime.readClaudeDesktopRegistration = { .registered(command: "/Applications/Claude.app/Contents/MacOS/Claude") }
    runtime.keyCommandsPresetStaged = { true }
    runtime.mcuPortReferenceProbe = { .found }
    runtime.launchContext = { SetupDoctor.LaunchContextInfo(context: "terminal", responsibleHint: "Terminal") }
    runtime.tccCrossContextProbe = { .recorded("recognised_entries=1;unrecognised_entries=0;service=accessibility;principal_hint=Terminal") }
    runtime.blockingDialogInfo = { nil }
    runtime.fileExistsAtPath = exists
    runtime.isRegularFile = regular
    runtime.isDirectory = directory
    return runtime
}

private func doctorV3Report(_ runtime: SetupDoctor.Runtime) -> SetupDoctor.Report {
    SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json", "--client", "claude-code"],
        permissionStatus: doctorV3Permissions(),
        approvals: doctorV3Approvals(),
        runtime: runtime
    )
}

private func doctorV3Check(_ report: SetupDoctor.Report, _ id: String) throws -> SetupDoctor.Check {
    try #require(report.checks.first { $0.id == id })
}

@Test func testDoctorV3BinaryInventoryRejectsLeadingDotNoiseAndWarnsOnStaleCandidate() throws {
    let runtime = doctorV3Runtime(
        resolvedExecutablePath: "/tmp/build/LogicProMCP",
        regular: { $0 == "/opt/homebrew/bin/LogicProMCP" },
        commandHandler: { executable, arguments in
            if executable == "/usr/bin/codesign" { return .init(exitCode: 0, stdout: "", stderr: "") }
            if executable == "/usr/bin/xattr" { return .init(exitCode: 1, stdout: "No such xattr", stderr: "") }
            if executable == "/usr/bin/lipo" { return .init(exitCode: 0, stdout: "x86_64 arm64\n", stderr: "") }
            if executable == "/usr/bin/strings", arguments == ["-a", "/opt/homebrew/bin/LogicProMCP"] {
                return .init(exitCode: 0, stdout: ".1.1.1\n13.0.1\nLOGIC_PRO_MCP_VERSION=3.5.0\n", stderr: "")
            }
            return nil
        }
    )
    let check = try doctorV3Check(doctorV3Report(runtime), "install.binary_inventory")
    #expect(check.status == .warn)
    #expect(check.evidence["stale"] == "true")
    let candidates = try #require(check.evidence["candidates"])
    #expect(candidates.contains(":3.5.0"))
    #expect(check.evidence["indeterminate"] == nil)
    #expect(check.summary == "A canonical LogicProMCP binary has a different static version than the running doctor.")
}

@Test func testDoctorV3BinaryInventoryWarnsWhenCanonicalVersionIsIndeterminate() throws {
    let runtime = doctorV3Runtime(
        resolvedExecutablePath: "/tmp/build/LogicProMCP",
        regular: { $0 == "/opt/homebrew/bin/LogicProMCP" },
        commandHandler: { executable, arguments in
            if executable == "/usr/bin/codesign" { return .init(exitCode: 0, stdout: "", stderr: "") }
            if executable == "/usr/bin/xattr" { return .init(exitCode: 1, stdout: "No such xattr", stderr: "") }
            if executable == "/usr/bin/lipo" { return .init(exitCode: 0, stdout: "arm64\n", stderr: "") }
            if executable == "/usr/bin/strings", arguments == ["-a", "/opt/homebrew/bin/LogicProMCP"] {
                return .init(exitCode: 0, stdout: "\(ServerConfig.serverVersion)\n3.40.1\n", stderr: "")
            }
            return nil
        }
    )
    let check = try doctorV3Check(doctorV3Report(runtime), "install.binary_inventory")
    #expect(check.status == .warn)
    #expect(check.evidence["stale"] == nil)
    let indeterminate = try #require(check.evidence["indeterminate"])
    #expect(indeterminate.contains("/opt/homebrew/bin/LogicProMCP"))
    #expect(indeterminate.contains("3.40.1"))
    #expect(check.summary.contains("staleness cannot be ruled out"))
}

@Test func testDoctorV3BinaryInventoryAllowsIndeterminateRunningExecutable() throws {
    let runtime = doctorV3Runtime(
        resolvedExecutablePath: "/opt/homebrew/bin/LogicProMCP",
        regular: { $0 == "/opt/homebrew/bin/LogicProMCP" },
        commandHandler: { executable, arguments in
            if executable == "/usr/bin/codesign" { return .init(exitCode: 0, stdout: "", stderr: "") }
            if executable == "/usr/bin/xattr" { return .init(exitCode: 1, stdout: "No such xattr", stderr: "") }
            if executable == "/usr/bin/lipo" { return .init(exitCode: 0, stdout: "arm64\n", stderr: "") }
            if executable == "/usr/bin/strings", arguments == ["-a", "/opt/homebrew/bin/LogicProMCP"] {
                return .init(exitCode: 0, stdout: "\(ServerConfig.serverVersion)\n3.40.1\n", stderr: "")
            }
            return nil
        }
    )
    let check = try doctorV3Check(doctorV3Report(runtime), "install.binary_inventory")
    #expect(check.status == .pass)
    #expect(check.evidence["stale"] == nil)
    let indeterminate = try #require(check.evidence["indeterminate"])
    #expect(indeterminate.contains("/opt/homebrew/bin/LogicProMCP"))
    #expect(check.summary == "Canonical LogicProMCP binary inventory found no stale installed binary.")
}

@Test func test1655RegisteredAliasOfRunningBinaryAllowsIndeterminateVersion() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let target = root.appendingPathComponent("LogicProMCP")
    let alias = root.appendingPathComponent("registered")
    try Data().write(to: target)
    try fm.createSymbolicLink(at: alias, withDestinationURL: target)
    let runtime = doctorV3Runtime(
        resolvedExecutablePath: target.path,
        registration: .registered(command: alias.path),
        regular: { $0 == alias.path || $0 == target.path },
        commandHandler: { _, _ in nil }
    )
    let check = try doctorV3Check(doctorV3Report(runtime), "install.binary_inventory")
    #expect(check.evidence["indeterminate"] == SetupDoctor.homeRelativePath(alias.path))
    #expect(check.status == .pass)
}

@Test(arguments: ["/opt/homebrew", "/usr/local"])
func test1655InventoryDeduplicatesHomebrewLinksAndKeepsStaleInstall(prefix: String) throws {
    let binary = "\(prefix)/bin/LogicProMCP"
    let registered = "\(prefix)/opt/logic-pro-mcp/bin/LogicProMCP"
    let running = "\(prefix)/Cellar/logic-pro-mcp/1/bin/LogicProMCP"
    let other = prefix == "/usr/local" ? "/opt/homebrew/bin/LogicProMCP" : "/usr/local/bin/LogicProMCP"
    for hasStale in [false, true] {
        var scans: [String] = []
        var runtime = doctorV3Runtime(
            resolvedExecutablePath: running,
            registration: .registered(command: registered),
            regular: { $0 == binary || $0 == registered || (hasStale && $0 == other) },
            commandHandler: { cmd, args in
                guard cmd == "/usr/bin/strings", let path = args.last else { return nil }
                scans.append(path)
                let versions = path == other ? "LOGIC_PRO_MCP_VERSION=3.5.0\n" : "\(ServerConfig.serverVersion)\n3.40.1\n"
                return .init(exitCode: 0, stdout: versions, stderr: "")
            }
        )
        runtime.executableIdentity = { path in
            path == binary || path == registered ? running : path
        }
        let check = try doctorV3Check(doctorV3Report(runtime), "install.binary_inventory")
        #expect(check.status == (hasStale ? .warn : .pass))
        #expect(check.evidence["stale"] == (hasStale ? "true" : nil))
        let indeterminate = try #require(check.evidence["indeterminate"])
        #expect(indeterminate.contains(binary))
        #expect(!indeterminate.contains(registered))
        #expect(scans.filter { $0 == binary || $0 == registered }.count == 1)
        #expect(scans.filter { $0 == other }.count == (hasStale ? 1 : 0))
    }
}

// Both public links can move together while the process that started through opt keeps running.
@Test func test1655RetargetedLaunchAliasesStillWarnAboutAnUpgrade() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let first = root.appendingPathComponent("A"), next = root.appendingPathComponent("B")
    let opt = root.appendingPathComponent("opt"), bin = root.appendingPathComponent("bin")
    try Data().write(to: first)
    try Data().write(to: next)
    for link in [opt, bin] { try fm.createSymbolicLink(at: link, withDestinationURL: first) }

    let canonical = "/opt/homebrew/bin/LogicProMCP"
    var runtime = doctorV3Runtime(
        resolvedExecutablePath: opt.path,
        registration: .registered(command: opt.path),
        regular: { $0 == canonical || $0 == opt.path },
        commandHandler: { command, _ in
            guard command == "/usr/bin/strings" else { return nil }
            let version = bin.resolvingSymlinksInPath() == first ? ServerConfig.serverVersion : "0.0.1"
            return .init(exitCode: 0, stdout: "LOGIC_PRO_MCP_VERSION=\(version)\n", stderr: "")
        }
    )
    let resolve = runtime.executableIdentity
    runtime.executableIdentity = { resolve($0 == canonical ? bin.path : $0) }
    let before = try doctorV3Check(doctorV3Report(runtime), "install.binary_inventory")
    #expect(before.status == .pass)
    for link in [opt, bin] {
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: next)
    }
    let after = try doctorV3Check(doctorV3Report(runtime), "install.binary_inventory")
    #expect(after.status == .warn)
    #expect(after.evidence["stale"] == "true")
}

@Test(arguments: ["replace", "indeterminate", "retargetDuringScan"])
func test1655InventoryDoesNotExemptAReplacement(_ change: String) throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let installed = root.appendingPathComponent("installed")
    let replacement = root.appendingPathComponent("replacement")
    let alias = root.appendingPathComponent("bin")
    try Data("old".utf8).write(to: installed)
    try Data("new".utf8).write(to: replacement)
    try fm.createSymbolicLink(at: alias, withDestinationURL: installed)

    let bin = "/opt/homebrew/bin/LogicProMCP"
    let other = "/usr/local/bin/LogicProMCP"
    let identity = SetupDoctor.Runtime.production.executableIdentity
    var changed = false
    var runtime = doctorV3Runtime(
        resolvedExecutablePath: installed.path, registration: .notRegistered,
        regular: { $0 == bin || $0 == other },
        commandHandler: { tool, arguments in
            guard tool == "/usr/bin/strings" else { return nil }
            if change == "retargetDuringScan", arguments.last == bin, !changed {
                do {
                    try fm.removeItem(at: alias)
                    try fm.createSymbolicLink(at: alias, withDestinationURL: replacement)
                    changed = true
                } catch {
                    Issue.record(error)
                }
            }
            let version = change == "replace" ? "0.0.1" : ServerConfig.serverVersion
            let output = change == "indeterminate" ? "" : "LOGIC_PRO_MCP_VERSION=\(version)\n"
            return .init(exitCode: 0, stdout: output, stderr: "")
        }
    )
    runtime.runningExecutableIdentity = identity(installed.path)
    runtime.executableIdentity = { path in
        identity(path == bin ? alias.path : path == other ? installed.path : path)
    }
    if change != "retargetDuringScan" {
        try fm.removeItem(at: installed)
        try fm.moveItem(at: replacement, to: installed)
    }
    let check = try doctorV3Check(doctorV3Report(runtime), "install.binary_inventory")
    if change == "retargetDuringScan" { #expect(changed) }
    #expect(check.status == .warn)
    if change == "replace" { #expect(check.evidence["stale"] == "true") }
    else { #expect(check.evidence["indeterminate"] != nil) }
}

@Test func testDoctorV3BareRegisteredCommandResolvesCanonicalPath() throws {
    let report = doctorV3Report(doctorV3Runtime(registration: .registered(command: "LogicProMCP")))
    let check = try doctorV3Check(report, "mcp.registration_target")
    #expect(check.status == .pass)
    #expect(check.evidence["command_path"] == "LogicProMCP")
    #expect(check.evidence["resolved_path"] == "/opt/homebrew/bin/LogicProMCP")
    #expect(check.evidence["resolution_basis"] == "canonical_path")
}

@Test func testDoctorV3RegisteredCommandMustBeRegularFileOrTerminate() throws {
    let command = "/opt/homebrew/bin/LogicProMCP"
    let runtime = doctorV3Runtime(
        registration: .registered(command: command),
        regular: { $0 != command }
    )
    let check = try doctorV3Check(doctorV3Report(runtime), "mcp.registration_target")
    #expect(check.status == .fail)
    #expect(check.evidence["regular_file"] == "false")
    #expect(check.evidence["terminal"] == "true")
    #expect(check.remediation.type == .none)
}

@Test func testDoctorV3RegisteredShareDirEnvMissingTerminates() throws {
    let runtime = doctorV3Runtime(
        registration: .registered(
            command: "/opt/homebrew/bin/LogicProMCP",
            environment: ["LOGIC_PRO_MCP_SHARE_DIR": "/missing/share"]
        ),
        directory: { $0 != "/missing/share" }
    )
    let check = try doctorV3Check(doctorV3Report(runtime), "mcp.registration_target")
    #expect(check.status == .fail)
    #expect(check.evidence["share_dir"] == "missing")
    #expect(check.evidence["terminal"] == "true")
    #expect(check.remediation.type == .none)
}

@Test func testDoctorV3InstallShareDirEvidenceDoesNotExposeEnvPath() throws {
    let secretShareDir = "/tmp/private-share-\(UUID().uuidString)"
    var runtime = doctorV3Runtime()
    runtime.shareDirProbe = {
        .missing(path: secretShareDir, source: "registered_env", files: ["install-keycmds.sh"])
    }
    let check = try doctorV3Check(doctorV3Report(runtime), "install.share_dir")
    #expect(check.status == .warn)
    #expect(check.evidence["source"] == "registered_env")
    #expect(check.evidence["resolved_dir"] != secretShareDir)
    #expect(check.evidence.values.allSatisfy { !$0.contains(secretShareDir) })
}

@Test func testDoctorV3LogicInstallationUsesReadableCopy() throws {
    let runtime = doctorV3Runtime(logicApps: {
        [
            SetupDoctor.LogicAppInfo(path: "/Applications/Logic Pro.app", version: nil, bundleID: nil, readable: false),
            SetupDoctor.LogicAppInfo(path: "/Users/example/Applications/Logic Pro.app", version: LogicProSupport.latestValidatedLogicVersion, bundleID: ServerConfig.logicProBundleID, readable: true),
        ]
    })
    let report = doctorV3Report(runtime)
    let installation = try doctorV3Check(report, "logic.installation")
    let version = try doctorV3Check(report, "logic.version_support")
    #expect(installation.status == .pass)
    #expect(version.status == .pass)
}

@Test func testDoctorV3LaunchClassifierPrecedence() {
    let result = SetupDoctor.classifyLaunchContext(
        ancestryBundleIDs: ["com.anthropic.claudefordesktop"],
        cfBundleIdentifier: "com.apple.Terminal",
        termProgram: "Apple_Terminal"
    )
    #expect(result.context == "claude_desktop")

    let fallback = SetupDoctor.classifyLaunchContext(
        ancestryBundleIDs: [],
        cfBundleIdentifier: nil,
        termProgram: "iTerm.app"
    )
    #expect(fallback.context == "terminal")
}

// #1596: a database row is historical context. A denied row records nothing about the measured
// principal, so it neither warns as a host denial nor carries an authorization state.
@Test func testDoctorV3TCCDeniedRowIsHistoryWithoutStateOrName() {
    let rows = [
        SetupDoctor.TCCRow(
            service: "kTCCServiceAppleEvents",
            client: "/Users/example/Zed.app",
            authValue: 0,
            indirectObjectIdentifier: "com.apple.logic10"
        )
    ]
    let result = SetupDoctor.mapTCCQueryOutcome(.rows(rows))
    #expect(result == .recorded("recognised_entries=1;unrecognised_entries=0;service=appleevents:logic-pro;principal_hint=Zed.app"))
}

@Test func testDoctorV3TCCRecognizesAgentAndEditorPrincipals() {
    let cases: [(client: String, principalHint: String)] = [
        ("/Users/example/Applications/Cursor.app", "Cursor.app"),
        ("com.todesktop.230313mzl4w4u92", "com.todesktop.230313mzl4w4u92"),
        ("/Applications/Visual Studio Code.app", "Visual Studio Code.app"),
        ("com.microsoft.VSCode", "com.microsoft.VSCode"),
        ("com.microsoft.VSCodeInsiders", "com.microsoft.VSCodeInsiders"),
        ("/Applications/Windsurf.app", "Windsurf.app"),
        ("com.exafunction.windsurf", "com.exafunction.windsurf"),
        ("/Applications/Zed.app", "Zed.app"),
        ("dev.zed.Zed", "dev.zed.Zed"),
        ("/Applications/Claude Desktop.app", "Claude Desktop.app"),
        ("com.anthropic.claudefordesktop", "com.anthropic.claudefordesktop"),
    ]
    let rows = cases.map {
        SetupDoctor.TCCRow(
            service: "kTCCServiceAccessibility",
            client: $0.client,
            authValue: 2,
            indirectObjectIdentifier: ""
        )
    } + [
        SetupDoctor.TCCRow(
            service: "kTCCServiceAccessibility",
            client: "com.example.authorized",
            authValue: 2,
            indirectObjectIdentifier: ""
        ),
    ]

    let findings = SetupDoctor.tccFindings(rows)
    #expect(findings.count == cases.count)
    for item in cases {
        #expect(findings.contains("service=accessibility;principal_hint=\(item.principalHint)"))
    }
    #expect(findings.allSatisfy { !$0.contains("/Users/example") })
    #expect(findings.allSatisfy { !$0.contains("authorized") })
}

@Test func testDoctorV3TCCNoGrantDoesNotPass() {
    let unknown = SetupDoctor.TCCRow(
        service: "kTCCServicePostEvent",
        client: "com.apple.Terminal",
        authValue: 1,
        indirectObjectIdentifier: ""
    )
    #expect(SetupDoctor.mapTCCQueryOutcome(.rows([unknown])) == .recorded("recognised_entries=1;unrecognised_entries=0;service=post_event;principal_hint=com.apple.Terminal"))
    #expect(SetupDoctor.mapTCCQueryOutcome(.rows([])) == .skipped(reason: .principalNotFound))
    // #1596 counter-example: an unrelated client that merely contains the product name is not a host.
    let lookalike = SetupDoctor.TCCRow(
        service: "kTCCServiceAccessibility",
        client: "com.example.logicpromcp.sample",
        authValue: 2,
        indirectObjectIdentifier: ""
    )
    #expect(SetupDoctor.mapTCCQueryOutcome(.rows([lookalike])) == .skipped(reason: .principalNotFound))
    #expect(SetupDoctor.mapTCCQueryOutcome(.queryUnavailable) == .skipped(reason: .tccQueryUnavailable))
    #expect(SetupDoctor.mapTCCQueryOutcome(.schemaMismatch) == .skipped(reason: .tccSchemaMismatch))
    #expect(SetupDoctor.mapTCCQueryOutcome(.fullDiskAccessUnavailable) == .skipped(reason: .fullDiskAccessUnavailable))
}

@Test func testDoctorV3TCCSkippedEvidenceMatchesProbeReason() throws {
    let cases: [(reason: SetupDoctor.DoctorSkipReason, readable: String)] = [
        (.fullDiskAccessUnavailable, "false"),
        (.tccQueryUnavailable, "unknown"),
        (.tccSchemaMismatch, "true"),
        (.principalNotFound, "true"),
    ]
    for item in cases {
        var runtime = doctorV3Runtime()
        runtime.tccCrossContextProbe = { .skipped(reason: item.reason) }
        let check = try doctorV3Check(doctorV3Report(runtime), "permissions.tcc_cross_context")
        #expect(check.status == .skipped)
        #expect(check.evidence["reason"] == item.reason.rawValue)
        #expect(check.evidence["tcc_db_readable"] == item.readable)
        #expect(check.evidence["full_disk_access"] == item.readable)
    }
}

@Test func testDoctorV3EvidenceSanitizesStderrAndHomePath() {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let check = SetupDoctor.check(
        id: "diagnostic.synthetic",
        domain: "release",
        status: .warn,
        summary: "x",
        evidence: ["stderr": "permission denied at \(home)/secret", "path": "\(home)/bin/LogicProMCP"],
        remediationType: .docs
    )
    #expect(check.evidence["stderr"] == "present")
    #expect(check.evidence["path"] == "~/bin/LogicProMCP")
}

@Test func testDoctorV3ClaudeRegistrationReportsMatchKindTaxonomy() throws {
    let cases: [(json: String, expected: SetupDoctor.ClaudeRegistration, matchKind: String)] = [
        (
            "{\"mcpServers\":{\"unrelated\":{\"command\":\"/usr/bin/other\"}}}",
            .notRegistered,
            "none"
        ),
        (
            "{\"mcpServers\":{\"logic-pro-old\":{\"command\":\"/usr/bin/other\"}}}",
            .nameOnly(name: "logic-pro-old", command: "/usr/bin/other"),
            "name_only"
        ),
        (
            "{\"mcpServers\":{\"studio-tools\":{\"command\":\"/opt/homebrew/bin/LogicProMCP\"}}}",
            .commandOnly(name: "studio-tools", command: "/opt/homebrew/bin/LogicProMCP"),
            "command_only"
        ),
        (
            "{\"mcpServers\":{\"a-logic-pro-old\":{\"command\":\"/usr/bin/other\"},\"logic-pro\":{\"command\":\"/opt/homebrew/bin/LogicProMCP\",\"env\":{\"LOGIC_PRO_MCP_SHARE_DIR\":\"/tmp/share\"}}}}",
            .registered(command: "/opt/homebrew/bin/LogicProMCP", environment: ["LOGIC_PRO_MCP_SHARE_DIR": "/tmp/share"]),
            "name_and_command"
        ),
    ]
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("doctor-v3-config-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let configURL = dir.appendingPathComponent(".claude.json")
    defer { try? FileManager.default.removeItem(at: dir) }

    for item in cases {
        try Data(item.json.utf8).write(to: configURL)
        let result = SetupDoctor.readClaudeRegistrationForTesting(configURL: configURL)
        #expect(result == item.expected)
        #expect(result.matchKind?.rawValue == item.matchKind)
    }
}

@Test func doctorReportsClaudeDesktopConfigWithoutServersAsNotRegistered() throws {
    let cases: [(json: String, expected: SetupDoctor.ClaudeRegistration, summary: String)] = [
        ("{}", .notRegistered, "Claude Desktop config exists but LogicProMCP is not registered."),
        (
            "{\"preferences\":{}}", .notRegistered,
            "Claude Desktop config exists but LogicProMCP is not registered."
        ),
        (
            "{\"mcpServers\":{}}", .notRegistered,
            "Claude Desktop config exists but LogicProMCP is not registered."
        ),
        (
            "{\"mcpServers\":[]}", .configUnavailable(reason: "config_unreadable"),
            "Claude Desktop config could not be read."
        ),
        (
            "{", .configUnavailable(reason: "config_unreadable"),
            "Claude Desktop config could not be read."
        ),
    ]
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("doctor-desktop-config-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let configURL = dir.appendingPathComponent("claude_desktop_config.json")
    defer { try? FileManager.default.removeItem(at: dir) }

    for item in cases {
        try Data(item.json.utf8).write(to: configURL)
        let registration = SetupDoctor.readProductionClaudeDesktopRegistration(configURL: configURL)
        #expect(registration == item.expected, "\(item.json)")

        var runtime = doctorV3Runtime()
        runtime.readClaudeDesktopRegistration = { registration }
        let check = SetupDoctor.claudeDesktopRegistrationCheck(runtime: runtime, clientProfile: .claudeDesktop)
        #expect(check.status == .fail, "\(item.json)")
        #expect(check.summary == item.summary, "\(item.json)")
    }
}

@Test func testDoctorV3GenerateReusesClaudeRegistrationAndLogicApps() {
    var claudeReads = 0
    var logicReads = 0
    let runtime = doctorV3Runtime(
        readClaudeRegistration: {
            claudeReads += 1
            return .registered(command: "/opt/homebrew/bin/LogicProMCP")
        },
        logicApps: {
            logicReads += 1
            return [
                SetupDoctor.LogicAppInfo(
                    path: "/Applications/Logic Pro.app",
                    version: LogicProSupport.latestValidatedLogicVersion,
                    bundleID: ServerConfig.logicProBundleID,
                    readable: true
                ),
            ]
        }
    )
    _ = doctorV3Report(runtime)
    #expect(claudeReads == 1)
    #expect(logicReads == 1)
}

@Test func testDoctorV3GenerateReusesStaticVersionScanForRegisteredCandidate() {
    var stringsCalls: [String: Int] = [:]
    let runtime = doctorV3Runtime(commandHandler: { executable, arguments in
        if executable == "/usr/bin/codesign" { return .init(exitCode: 0, stdout: "", stderr: "") }
        if executable == "/usr/bin/xattr" { return .init(exitCode: 1, stdout: "No such xattr", stderr: "") }
        if executable == "/usr/bin/lipo" { return .init(exitCode: 0, stdout: "arm64\n", stderr: "") }
        if executable == "/usr/bin/strings", arguments.count == 2 {
            stringsCalls[arguments[1], default: 0] += 1
            return .init(exitCode: 0, stdout: "\(ServerConfig.versionMarker)\n", stderr: "")
        }
        if executable == "/opt/homebrew/bin/brew" || executable == "/usr/local/bin/brew" {
            return .init(exitCode: 0, stdout: "logic-pro-mcp \(ServerConfig.serverVersion)\n", stderr: "")
        }
        return nil
    })
    _ = doctorV3Report(runtime)
    #expect(stringsCalls["/opt/homebrew/bin/LogicProMCP"] == 1)
}
