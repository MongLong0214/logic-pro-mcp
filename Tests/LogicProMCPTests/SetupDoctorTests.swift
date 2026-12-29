import Foundation
import Testing
@testable import LogicProMCP

private actor DoctorMockMainServer: ServerStarting {
    func start() async throws {}
}

private func doctorRuntime(
    executablePath: String? = "/usr/local/bin/LogicProMCP",
    exists: Bool = true,
    existsProbe: ((String) -> Bool)? = nil,
    executable: Bool = true,
    logicRunning: Bool = true,
    visibleWindow: Bool = true,
    registration: SetupDoctor.ClaudeRegistration = .registered(command: "/usr/local/bin/LogicProMCP"),
    // v2 seams — hermetic defaults (all-good) so the new checks pass by default and
    // existing tests keep their `.ok` aggregate. Tests override per-case.
    macOSVersion: OperatingSystemVersion? = OperatingSystemVersion(majorVersion: 14, minorVersion: 0, patchVersion: 0),
    monotonicNowMs: @escaping () -> Double = { 0 },
    latestReleaseLookup: (() -> SetupDoctor.UpdateOutcome)? = nil,
    commandHandler: @escaping (String, [String]) -> SetupDoctor.CommandOutput? = { executable, arguments in
        if executable == "/usr/bin/codesign" {
            return .init(exitCode: 0, stdout: "", stderr: "")
        }
        if executable == "/usr/bin/xattr" {
            return .init(exitCode: 1, stdout: "", stderr: "No such xattr")
        }
        if executable == "/usr/bin/lipo" {
            return .init(exitCode: 0, stdout: "arm64\n", stderr: "")
        }
        if executable == "/usr/bin/strings", arguments.count == 2 {
            return .init(exitCode: 0, stdout: "\(ServerConfig.serverVersion)\n", stderr: "")
        }
        if executable == "/opt/homebrew/bin/brew" || executable == "/usr/local/bin/brew",
           arguments == ["list", "--versions", "logic-pro-mcp"] {
            return .init(exitCode: 0, stdout: "logic-pro-mcp 3.7.4\n", stderr: "")
        }
        return nil
    }
) -> SetupDoctor.Runtime {
    var runtime = SetupDoctor.Runtime(
        resolveExecutablePath: { _ in executablePath },
        fileExists: existsProbe ?? { _ in exists },
        isExecutableFile: { _ in executable },
        logicProRunning: { logicRunning },
        logicProHasVisibleWindow: { visibleWindow },
        runCommand: { executable, arguments in
            commandHandler(executable, arguments).map(SetupDoctor.CommandResult.completed)
                ?? .spawnFailed("test_command_unavailable")
        },
        readClaudeRegistration: { registration }
    )
    runtime.macOSVersion = { macOSVersion }
    runtime.monotonicNowMs = monotonicNowMs
    runtime.latestReleaseLookup = latestReleaseLookup
    runtime.logicApps = {
        [SetupDoctor.LogicAppInfo(path: "/Applications/Logic Pro.app", version: LogicProSupport.latestValidatedLogicVersion, bundleID: ServerConfig.logicProBundleID, readable: true)]
    }
    runtime.shareDirProbe = { .complete(path: "/opt/homebrew/share/logic-pro-mcp", source: "brew_pkgshare") }
    runtime.readClaudeDesktopRegistration = { .registered(command: "/Applications/Claude.app/Contents/MacOS/Claude") }
    runtime.keyCommandsPresetStaged = { true }
    runtime.mcuPortReferenceProbe = { .found }
    runtime.launchContext = { SetupDoctor.LaunchContextInfo(context: "terminal", responsibleHint: "Terminal") }
    runtime.tccCrossContextProbe = { .recorded("recognised_entries=1;unrecognised_entries=0;service=accessibility;principal_hint=Terminal") }
    runtime.blockingDialogInfo = { nil }
    runtime.fileExistsAtPath = { _ in exists }
    runtime.isRegularFile = { _ in exists }
    return runtime
}

/// All-permissions-granted status (incl. System Events) — the v2 default for tests
/// that expect a healthy `.ok` aggregate. The 2-arg PermissionStatus init defaults
/// systemEvents to `.notVerifiable`, which (correctly) makes the report non-ok.
private func grantedPermissionStatus() -> PermissionChecker.PermissionStatus {
    .init(accessibility: true, automationLogicPro: true, systemEventsAutomation: .granted, postEventAccess: true)
}

private func allApprovals() -> [ManualValidationChannel: ManualValidationApproval] {
    Dictionary(uniqueKeysWithValues: ManualValidationChannel.allCases.map {
        ($0, ManualValidationApproval(approvedAt: Date(timeIntervalSince1970: 0), note: "test"))
    })
}

private func issue26RepositoryRootURL() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

@Test func testReadmeDoctorSchemaMatchesProductContract() throws {
    let readme = try String(
        contentsOf: issue26RepositoryRootURL().appendingPathComponent("README.md"),
        encoding: .utf8
    )

    #expect(readme.contains("schema \(SetupDoctor.schema)"))
    #expect(readme.contains("\"schema\": \"\(SetupDoctor.schema)\""))
    #expect(!readme.contains("logic_pro_mcp_doctor.v4"))
}

@Test func testDoctorDocsDescribeOnlyActionableFixPlanEntries() throws {
    let root = issue26RepositoryRootURL()
    let readme = try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8)
    let setup = try String(contentsOf: root.appendingPathComponent("docs/SETUP.md"), encoding: .utf8)

    #expect(readme.contains("Only non-pass checks with a concrete remediation are ordered into `fix_plan`"))
    #expect(readme.contains("\"headline\": \"Terminal outcome [permissions.accessibility]: Accessibility permission is not granted.\""))
    #expect(readme.contains("\"fix_plan\": [\"install.binary_inventory\"]"))
    #expect(!readme.contains("\"fix_plan\": [\"permissions.accessibility\""))
    #expect(setup.contains("an outcome headline"))
    #expect(setup.contains("Terminal and unresolved checks without a concrete remediation are excluded"))

    let permissionStart = try #require(setup.range(of: "<a id=\"doctor-permissionsaccessibility\"></a>"))
    let permissionEnd = try #require(setup.range(of: "<a id=\"doctor-systemmacos-version\"></a>"))
    let permissionAnchors = String(setup[permissionStart.lowerBound..<permissionEnd.lowerBound])
    for staleContinuation in ["Grant ", "grant ", "launch Logic", "rerun doctor", "re-run doctor", "manual"] {
        #expect(!permissionAnchors.contains(staleContinuation))
    }
    #expect(permissionAnchors.contains("terminal observation"))

    let mcuStart = try #require(setup.range(of: "<a id=\"doctor-channelsmcu-wiring-hint\"></a>"))
    let mcuEnd = try #require(setup.range(of: "<a id=\"doctor-dependenciesclick-fallback\"></a>"))
    let mcuGuidance = String(setup[mcuStart.lowerBound..<mcuEnd.lowerBound])
    for staleContinuation in ["Wire ", "wire ", "open Logic", "Control Surfaces", "manual"] {
        #expect(!mcuGuidance.contains(staleContinuation))
    }
    #expect(mcuGuidance.contains("terminal unsuccessful outcome"))

    let clickStart = try #require(setup.range(of: "<a id=\"doctor-dependenciesclick-fallback\"></a>"))
    let clickEnd = try #require(setup.range(of: "## Lifecycle Anchors"))
    let clickGuidance = String(setup[clickStart.lowerBound..<clickEnd.lowerBound])
    for staleContinuation in ["grant ", "System Settings", "Privacy & Security", "manual"] {
        #expect(!clickGuidance.contains(staleContinuation))
    }
    #expect(clickGuidance.contains("terminal unsuccessful outcome"))
    let targetStart = try #require(setup.range(of: "<a id=\"doctor-mcpregistration-target\"></a>"))
    let targetTail = setup[targetStart.lowerBound...]
    let nextAnchor = try #require(targetTail.dropFirst().range(of: "<a id="))
    let targetAnchor = String(targetTail[..<nextAnchor.lowerBound])
    for staleContinuation in ["Refresh ", "refresh ", "command", "config-edit", "retry"] {
        #expect(!targetAnchor.contains(staleContinuation))
    }
    #expect(targetAnchor.contains("terminal unavailable state"))
    #expect(targetAnchor.contains("When a share directory is configured"))
    #expect(targetAnchor.contains("when the installed version is readable"))
    #expect(!targetAnchor.contains("with a valid share directory and matching version"))

    let pathStart = try #require(setup.range(of: "<a id=\"doctor-binarypath\"></a>"))
    let pathTail = setup[pathStart.lowerBound...]
    let pathNextAnchor = try #require(pathTail.dropFirst().range(of: "<a id="))
    let pathAnchor = String(pathTail[..<pathNextAnchor.lowerBound])
    for staleContinuation in ["Install ", "install ", "copy ", "invoke ", "Homebrew"] {
        #expect(!pathAnchor.contains(staleContinuation))
    }
    #expect(pathAnchor.contains("terminal unavailable state"))

    let binaryStart = try #require(setup.range(of: "<a id=\"doctor-binaryexecutable\"></a>"))
    let binaryTail = setup[binaryStart.lowerBound...]
    let binaryNextAnchor = try #require(binaryTail.dropFirst().range(of: "<a id="))
    let binaryAnchor = String(binaryTail[..<binaryNextAnchor.lowerBound])
    for staleContinuation in ["chmod", "Run ", "run ", "remediation action", "continuation"] {
        #expect(!binaryAnchor.contains(staleContinuation))
    }
    #expect(binaryAnchor.contains("terminal unavailable state"))

    let quarantineStart = try #require(setup.range(of: "<a id=\"doctor-releasequarantine\"></a>"))
    let quarantineTail = setup[quarantineStart.lowerBound...]
    let quarantineNextAnchor = try #require(quarantineTail.dropFirst().range(of: "<a id="))
    let quarantineAnchor = String(quarantineTail[..<quarantineNextAnchor.lowerBound])
    for staleContinuation in ["xattr -d", "remove quarantine", "remediation action", "continuation"] {
        #expect(!quarantineAnchor.contains(staleContinuation))
    }
    #expect(quarantineAnchor.contains("terminal unavailable state"))

    let macOSStart = try #require(setup.range(of: "<a id=\"doctor-systemmacos-version\"></a>"))
    let macOSTail = setup[macOSStart.lowerBound...]
    let macOSNextAnchor = try #require(macOSTail.dropFirst().range(of: "<a id="))
    let macOSAnchor = String(macOSTail[..<macOSNextAnchor.lowerBound])
    #expect(!macOSAnchor.contains("Upgrade macOS"))
    #expect(macOSAnchor.contains("terminal unavailable state"))

    let installationStart = try #require(setup.range(of: "<a id=\"doctor-logicinstallation\"></a>"))
    let installationTail = setup[installationStart.lowerBound...]
    let installationNextAnchor = try #require(installationTail.dropFirst().range(of: "<a id="))
    let installationAnchor = String(installationTail[..<installationNextAnchor.lowerBound])
    for staleContinuation in ["Install Logic", "install Logic", "retry", "continuation"] {
        #expect(!installationAnchor.contains(staleContinuation))
    }
    #expect(installationAnchor.contains("terminal unavailable state"))

    let versionStart = try #require(setup.range(of: "<a id=\"doctor-logicversion-support\"></a>"))
    let versionTail = setup[versionStart.lowerBound...]
    let versionNextAnchor = try #require(versionTail.dropFirst().range(of: "<a id="))
    let versionAnchor = String(versionTail[..<versionNextAnchor.lowerBound])
    #expect(!versionAnchor.contains("Use Logic"))
    #expect(versionAnchor.contains("terminal unavailable state"))
}

@Test func testSetupDoctorJSONContractStableCheckIDsAndOKAggregation() throws {
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime()
    )

    #expect(report.schema == "logic_pro_mcp_doctor.v6")
    #expect(report.status == .ok)
    #expect(report.installSource == .homebrew)

    let ids = report.checks.map(\.id)
    #expect(ids == [
        "binary.path",
        "binary.executable",
        "binary.version",
        "install.source",
        "install.binary_inventory",
        "install.share_dir",
        "release.quarantine",
        "mcp.claude_code_registration",
        "mcp.registration_target",
        "mcp.claude_desktop_registration",
        "permissions.accessibility",
        "permissions.automation_logic_pro",
        "permissions.automation_system_events",
        "permissions.post_event_access",
        "permissions.launch_context",
        "permissions.tcc_cross_context",
        "system.macos_version",
        "logic.installation",
        "logic.version_support",
        "logic.application_state",
        "logic.blocking_dialog",
        "logic.responsiveness",
        // #457: keycmd_reference now precedes manual_validation because the approval
        // check declares it as a dependency, and a dependency has to have run before
        // blockingCause can see its status. The order is part of the JSON contract, so
        // this move is deliberate and recorded rather than absorbed silently.
        "channels.keycmd_reference",
        "channels.manual_validation",
        "channels.mcu_wiring_hint",
        "channels.runtime_endpoint_ownership",
        "dependencies.click_fallback",
    ])

    let json = encodeJSON(report)
    let object = try #require(sharedJSONObject(json))
    #expect(object["schema"] as? String == "logic_pro_mcp_doctor.v6")
    #expect(object["status"] as? String == "ok")
    #expect(object["install_source"] as? String == "homebrew")
    #expect(object["version"] as? String == ServerConfig.serverVersion)
    #expect((object["checks"] as? [[String: Any]])?.count == ids.count)

    // Lock the per-check wire shape so a Codable key typo on a nested field cannot
    // ship green. All assertions are live (force-unwrap / != nil), never dead forms.
    let firstCheck = try #require((object["checks"] as? [[String: Any]])?.first)
    #expect(firstCheck["id"] as? String == "binary.path")
    #expect(firstCheck["domain"] as? String == "binary")
    let firstStatus = try #require(firstCheck["status"] as? String)
    #expect(firstStatus == "pass")
    let firstSummary = try #require(firstCheck["summary"] as? String)
    #expect(!firstSummary.isEmpty)
    #expect(firstCheck["evidence"] as? [String: Any] != nil)
    let remediation = try #require(firstCheck["remediation"] as? [String: Any])
    let remediationType = try #require(remediation["type"] as? String)
    #expect(remediationType == "none")
    #expect(remediation["value"] as? String != nil)
}

@Test func issue1568DoctorDefersRuntimeEndpointOwnershipToLiveHealth() throws {
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime()
    )

    let check = try #require(report.checks.first {
        $0.id == "channels.runtime_endpoint_ownership"
    })
    #expect(check.status == .skipped)
    #expect(check.skipReason?.rawValue == "runtime_server_not_started")
    #expect(check.optional)
    #expect(check.evidence["live_verification"] == "logic://system/health")
    #expect(check.evidence["runtime_server_started"] == "false")
    #expect(check.remediation.type == .none)
    #expect(report.status == .ok)
}

@Test func testTerminalLogicInstallationSuppressesBlockedVersionContinuation() throws {
    let cases: [[SetupDoctor.LogicAppInfo]] = [
        [],
    ]

    for logicApps in cases {
        var runtime = doctorRuntime()
        runtime.logicApps = { logicApps }
        let report = SetupDoctor.generate(
            arguments: ["LogicProMCP", "doctor", "--json"],
            permissionStatus: grantedPermissionStatus(),
            approvals: allApprovals(),
            runtime: runtime
        )
        let installation = try #require(report.checks.first { $0.id == "logic.installation" })
        let version = try #require(report.checks.first { $0.id == "logic.version_support" })
        let human = SetupDoctor.renderHuman(report, useColor: false)

        #expect(installation.status == .fail)
        #expect(installation.evidence["terminal"] == "true")
        #expect(version.status == .skipped)
        #expect(version.blockedBy == installation.id)
        #expect(version.remediation.type == .none)
        #expect(version.remediation.value.isEmpty)
        #expect(!report.fixPlan.contains(installation.id))
        #expect(!report.fixPlan.contains(version.id))
        #expect(!human.contains("→ docs/SETUP.md#doctor-logicversion-support"))
    }
}

@Test func testUnreadableLogicInstallationKeepsBlockedVersionDiagnostic() throws {
    var runtime = doctorRuntime()
    runtime.logicApps = {
        [SetupDoctor.LogicAppInfo(
            path: "/Applications/Logic Pro.app",
            version: nil,
            bundleID: ServerConfig.logicProBundleID,
            readable: false
        )]
    }
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: runtime
    )
    let installation = try #require(report.checks.first { $0.id == "logic.installation" })
    let version = try #require(report.checks.first { $0.id == "logic.version_support" })
    let human = SetupDoctor.renderHuman(report, useColor: false)

    #expect(installation.status == .skipped)
    #expect(installation.evidence["terminal"] == nil)
    #expect(version.status == .skipped)
    #expect(version.blockedBy == installation.id)
    #expect(version.remediation.type == .docs)
    #expect(human.contains("→ docs/SETUP.md#doctor-logicversion-support"))
}

@Test func testMissingBinaryPathTerminatesWithoutRemediation() throws {
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(executablePath: nil, exists: false)
    )
    let path = try #require(report.checks.first { $0.id == "binary.path" })
    #expect(path.status == .fail)
    #expect(path.remediation.type == .none)
    #expect(path.remediation.value.isEmpty)
    #expect(path.evidence["terminal"] == "true")
    #expect(path.evidence["human_intervention_required"] == "false")
    #expect(path.evidence["human_intervention_requests"] == "0")

    for id in ["binary.executable", "release.quarantine"] {
        let dependent = try #require(report.checks.first { $0.id == id })
        #expect(dependent.status == .skipped)
        #expect(dependent.blockedBy == "binary.path")
        #expect(dependent.skipReason == .binaryPathMissing)
        #expect(dependent.remediation.type == .none)
        #expect(dependent.remediation.value.isEmpty)
    }
    for id in ["binary.path", "binary.executable", "release.quarantine"] {
        #expect(!report.fixPlan.contains(id))
    }
}

@Test func testBinaryPathFailureOwnsDownstreamWhenFileAppearsLater() throws {
    var reads = 0
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(existsProbe: { _ in
            reads += 1
            return reads > 1
        })
    )
    let path = try #require(report.checks.first { $0.id == "binary.path" })
    #expect(path.status == .fail)
    for id in ["binary.executable", "release.quarantine"] {
        let dependent = try #require(report.checks.first { $0.id == id })
        #expect(dependent.status == .skipped)
        #expect(dependent.blockedBy == "binary.path")
        #expect(dependent.remediation.type == .none)
        #expect(SetupDoctor.blockedByDependencies[id] == ["binary.path"])
    }
}

@Test func testBinaryDisappearanceAfterPathPassTerminatesWithoutFalseBlockedBy() throws {
    var reads = 0
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(existsProbe: { _ in
            reads += 1
            return reads == 1
        })
    )
    let path = try #require(report.checks.first { $0.id == "binary.path" })
    #expect(path.status == .pass)
    for id in ["binary.executable", "release.quarantine"] {
        let dependent = try #require(report.checks.first { $0.id == id })
        #expect(dependent.status == .fail)
        #expect(dependent.blockedBy == nil)
        #expect(dependent.remediation.type == .none)
        #expect(dependent.evidence["terminal"] == "true")
        #expect(dependent.evidence["human_intervention_required"] == "false")
        #expect(dependent.evidence["human_intervention_requests"] == "0")
    }
}

@Test func testSetupDoctorReportsRemediationOrTerminalPermissionOutcomeForNonPassStates() {
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json", "--profile", "full", "--client", "claude-code"],
        permissionStatus: .init(accessibilityState: .notGranted, automationState: .notVerifiable),
        approvals: [:],
        runtime: doctorRuntime(
            executablePath: nil,
            exists: false,
            executable: false,
            logicRunning: false,
            visibleWindow: false,
            commandHandler: { _, _ in nil }
        )
    )

    #expect(report.status == .failed)
    let terminalOutcomeIDs: Set<String> = [
        "binary.path",
        "binary.executable",
        "release.quarantine",
        "permissions.accessibility",
        "permissions.automation_logic_pro",
        "permissions.automation_system_events",
        "permissions.post_event_access",
        "channels.manual_validation",
        "dependencies.click_fallback",
        "logic.application_state",
        "logic.blocking_dialog",
        "mcp.registration_target",
    ]
    for check in report.checks where check.status != .pass && !check.optional {
        if terminalOutcomeIDs.contains(check.id) {
            #expect(
                check.status == .fail || (check.status == .skipped && check.blockedBy != nil),
                "\(check.id) must terminate or remain collapsed behind its terminal prerequisite"
            )
            #expect(check.remediation.type == .none, "\(check.id) must not request human remediation")
            #expect(check.remediation.value == "", "\(check.id) must not carry human remediation text")
        } else {
            #expect(check.remediation.type != .none, "\(check.id) has no remediation type")
            #expect(!check.remediation.value.isEmpty, "\(check.id) has no remediation value")
        }
    }
}

@Test func testMCUWiringHintTerminatesMissingOrUnreadableStateWithoutHumanAction() {
    let observations: [(SetupDoctor.MCUPortReferenceProbe, String)] = [
        (.confirmedAbsent, "confirmed_absent"),
        (.sourceMissing, "source_missing"),
        (.indeterminate(reason: "timeout"), "indeterminate"),
    ]

    for (observation, outcome) in observations {
        var runtime = doctorRuntime()
        runtime.mcuPortReferenceProbe = { observation }

        let check = SetupDoctor.mcuWiringHintCheck(runtime: runtime, profile: .full)

        #expect(check.status == .fail)
        #expect(check.remediation.type == .none)
        #expect(check.remediation.value.isEmpty)
        #expect(check.evidence["terminal"] == "true")
        #expect(check.evidence["human_intervention_required"] == "false")
        #expect(check.evidence["human_intervention_requests"] == "0")
        #expect(check.evidence["assignment_probe"] == outcome)
        #expect(!check.summary.localizedCaseInsensitiveContains("ignore"))
    }
}

@Test func testMCUWiringHintPreservesConfirmedPassWithoutHumanAction() {
    let check = SetupDoctor.mcuWiringHintCheck(runtime: doctorRuntime(), profile: .full)

    #expect(check.status == .pass)
    #expect(check.remediation.type == .none)
    #expect(check.remediation.value.isEmpty)
    #expect(check.evidence["terminal"] == "false")
    #expect(check.evidence["human_intervention_required"] == "false")
    #expect(check.evidence["human_intervention_requests"] == "0")
}

@Test func testMainEntrypointDoctorJSONDoesNotStartServerAndWritesStdout() async throws {
    let store = ManualValidationStore(
        fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("doctor-cli-\(UUID().uuidString)")
            .appendingPathExtension("json")
    )
    try await store.approve(.midiKeyCommands, note: "test")
    try await store.approve(.scripter, note: "test")

    var stdout = ""
    var stderr = ""
    let exitCode = await MainEntrypoint.run(
        arguments: ["LogicProMCP", "doctor", "--json"],
        permissionCheck: { grantedPermissionStatus() },
        serverFactory: {
            Issue.record("Server should not start for doctor")
            return DoctorMockMainServer()
        },
        approvalStoreFactory: { store },
        doctorRuntime: doctorRuntime(),
        writeStdout: { stdout += $0 },
        writeStderr: { stderr += $0 }
    )

    #expect(exitCode == 0)
    #expect(stderr.isEmpty)
    let json = try #require(sharedJSONObject(stdout))
    #expect(json["schema"] as? String == "logic_pro_mcp_doctor.v6")
    #expect(json["status"] as? String == "ok")
}

@Test func testMainEntrypointDoctorHumanOutputIncludesStableIDs() async {
    var stdout = ""
    let exitCode = await MainEntrypoint.run(
        arguments: ["LogicProMCP", "doctor"],
        permissionCheck: { grantedPermissionStatus() },
        serverFactory: {
            Issue.record("Server should not start for doctor")
            return DoctorMockMainServer()
        },
        approvalStoreFactory: {
            ManualValidationStore(
                fileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("doctor-human-\(UUID().uuidString)")
                    .appendingPathExtension("json")
            )
        },
        doctorRuntime: doctorRuntime(),
        writeStdout: { stdout += $0 },
        writeStderr: { _ in }
    )

    #expect(exitCode == 0)
    #expect(stdout.contains("Logic Pro MCP doctor"))
    #expect(stdout.contains("binary.path"))
    #expect(stdout.contains("mcp.claude_code_registration"))
}

@Test func testSetupDocsContainEveryDoctorRemediationAnchor() throws {
    let setup = try String(
        contentsOf: issue26RepositoryRootURL().appendingPathComponent("docs/SETUP.md"),
        encoding: .utf8
    )

    for anchor in SetupDoctor.remediationAnchorsByCheckID.values.sorted() {
        let id = anchor.replacingOccurrences(of: "docs/SETUP.md#", with: "")
        #expect(setup.contains("id=\"\(id)\""), "Missing remediation anchor \(anchor)")
    }
}

// MARK: - Install-source classification

@Test func testDoctorUpdateAndShareDirRemediationUsesInstallSource() throws {
    let cases: [(
        source: SetupDoctor.InstallSource,
        executablePath: String,
        updateType: SetupDoctor.RemediationType,
        updateValue: String,
        shareType: SetupDoctor.RemediationType,
        shareValue: String
    )] = [
        (
            .homebrew,
            "/opt/homebrew/bin/LogicProMCP",
            .command,
            "brew upgrade logic-pro-mcp",
            .command,
            "brew reinstall logic-pro-mcp"
        ),
        (
            .sourceBuild,
            "/Users/x/logic-pro-mcp/.build/release/LogicProMCP",
            .command,
            "git pull && swift build -c release",
            .command,
            "git pull && swift build -c release"
        ),
        (
            .releaseBinary,
            "/usr/local/bin/LogicProMCP",
            .docs,
            "Download and replace the pinned LogicProMCP release binary.",
            .docs,
            "Reinstall from the pinned LogicProMCP release package to restore helper assets."
        ),
        (
            .unknown,
            "/Users/x/bin/LogicProMCP",
            .docs,
            "docs/SETUP.md#doctor-updateslatest-release",
            .docs,
            "docs/SETUP.md#doctor-installshare-dir"
        ),
    ]

    for testCase in cases {
        var runtime = doctorRuntime(
            executablePath: testCase.executablePath,
            latestReleaseLookup: { .found(version: "v99.0.0") },
            commandHandler: { executable, arguments in
                if testCase.source == .homebrew,
                   (executable == "/opt/homebrew/bin/brew" || executable == "/usr/local/bin/brew"),
                   arguments == ["list", "--versions", "logic-pro-mcp"] {
                    return .init(exitCode: 0, stdout: "logic-pro-mcp \(ServerConfig.serverVersion)\n", stderr: "")
                }
                return nil
            }
        )
        runtime.shareDirProbe = {
            .missing(path: "/tmp/logic-pro-mcp-share", source: "registered_env", files: ["install-keycmds.sh"])
        }
        let report = SetupDoctor.generate(
            arguments: ["LogicProMCP", "doctor", "--json", "--check-updates", "--client", "claude-code"],
            permissionStatus: grantedPermissionStatus(),
            approvals: allApprovals(),
            runtime: runtime
        )
        let update = try #require(report.checks.first { $0.id == "updates.latest_release" })
        let share = try #require(report.checks.first { $0.id == "install.share_dir" })
        let json = encodeJSON(report)
        let object = try #require(sharedJSONObject(json))
        let encodedChecks = try #require(object["checks"] as? [[String: Any]])
        let encodedUpdate = try #require(encodedChecks.first { $0["id"] as? String == "updates.latest_release" })
        let encodedShare = try #require(encodedChecks.first { $0["id"] as? String == "install.share_dir" })
        let encodedUpdateRemediation = try #require(encodedUpdate["remediation"] as? [String: Any])
        let encodedShareRemediation = try #require(encodedShare["remediation"] as? [String: Any])
        let human = SetupDoctor.renderHuman(report, useColor: false)

        #expect(report.installSource == testCase.source)
        #expect(update.remediation.type == testCase.updateType)
        #expect(update.remediation.value == testCase.updateValue)
        #expect(share.remediation.type == testCase.shareType)
        #expect(share.remediation.value == testCase.shareValue)
        #expect(report.fixPlan.contains("updates.latest_release"))
        #expect(report.fixPlan.contains("install.share_dir"))
        #expect(encodedUpdateRemediation["value"] as? String == testCase.updateValue)
        #expect(encodedShareRemediation["value"] as? String == testCase.shareValue)
        #expect(human.contains(testCase.updateValue))
        #expect(human.contains(testCase.shareValue))
        if testCase.source != .homebrew {
            #expect(!update.remediation.value.contains("brew "))
            #expect(!share.remediation.value.contains("brew "))
        }
    }
}

@Test func testSetupDoctorClassifiesSourceBuildEvenWhenBrewProbeSucceeds() throws {
    // .build path component must win over a succeeding brew probe (precedence pin).
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json", "--client", "claude-code"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(executablePath: "/Users/x/proj/.build/release/LogicProMCP")
    )
    let src = report.installSource
    #expect(src == .sourceBuild)
    let object = try #require(sharedJSONObject(encodeJSON(report)))
    #expect(object["install_source"] as? String == "source_build")
}

@Test func testDoctorSourceBuildDoesNotSuggestBrewUpgrade() throws {
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json", "--client", "claude-code"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(
            executablePath: "/Users/x/logic-pro-mcp/.build/release/LogicProMCP",
            commandHandler: { executable, arguments in
                if executable == "/usr/bin/codesign" {
                    return .init(exitCode: 0, stdout: "", stderr: "")
                }
                if executable == "/usr/bin/xattr" {
                    return .init(exitCode: 1, stdout: "", stderr: "No such xattr")
                }
                if executable == "/usr/bin/lipo" {
                    return .init(exitCode: 0, stdout: "arm64\n", stderr: "")
                }
                if executable == "/usr/bin/strings", arguments.count == 2 {
                    return .init(exitCode: 0, stdout: "0.0.1\n", stderr: "")
                }
                if executable == "/opt/homebrew/bin/brew" || executable == "/usr/local/bin/brew",
                   arguments == ["list", "--versions", "logic-pro-mcp"] {
                    return .init(exitCode: 0, stdout: "logic-pro-mcp 3.7.4\n", stderr: "")
                }
                return nil
            }
        )
    )
    let inventory = try #require(report.checks.first { $0.id == "install.binary_inventory" })
    #expect(report.installSource == .sourceBuild)
    #expect(inventory.status == .warn)
    #expect(inventory.remediation.type == .command)
    #expect(inventory.remediation.value.contains("swift build -c release"))
    #expect(!inventory.remediation.value.contains("brew upgrade"))
}

@Test func testSetupDoctorClassifiesReleaseBinaryWhenBrewProbeFails() {
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json", "--client", "claude-code"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(
            executablePath: "/opt/homebrew/bin/LogicProMCP",
            commandHandler: { _, _ in nil }
        )
    )
    let src = report.installSource
    #expect(src == .releaseBinary)
    let installCheck = try? #require(report.checks.first { $0.id == "install.source" })
    let status = installCheck?.status
    #expect(status == .pass)
}

@Test func testSetupDoctorClassifiesUnknownWhenNoSignalMatches() throws {
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json", "--profile", "full"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(
            executablePath: "/Users/x/bin/LogicProMCP",
            commandHandler: { _, _ in nil }
        )
    )
    let src = report.installSource
    #expect(src == .unknown)
    let installCheck = try #require(report.checks.first { $0.id == "install.source" })
    #expect(installCheck.status == .warn)
    #expect(installCheck.remediation.type == .docs)
}

@Test func testSetupDoctorDoesNotMisclassifyDotBuildSuffixDirectoryAsSourceBuild() {
    // A directory whose component merely ENDS in .build (not the SwiftPM `.build`
    // component) must NOT be classified as source_build.
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json", "--client", "claude-code"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(
            executablePath: "/Users/x/my.build/release/LogicProMCP",
            commandHandler: { _, _ in nil }
        )
    )
    let src = report.installSource
    #expect(src == .unknown)
    #expect(src != .sourceBuild)
}

@Test func testSetupDoctorDetectsHomebrewViaCanonicalBrewPathWithStrippedEnvPath() {
    // brew is NOT resolvable via /usr/bin/env (stripped PATH), only at its canonical
    // absolute path — doctor must still classify .homebrew.
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json", "--client", "claude-code"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(
            executablePath: "/opt/homebrew/bin/LogicProMCP",
            commandHandler: { executable, arguments in
                if executable == "/opt/homebrew/bin/brew",
                   arguments == ["list", "--versions", "logic-pro-mcp"] {
                    return .init(exitCode: 0, stdout: "logic-pro-mcp 3.7.4\n", stderr: "")
                }
                return nil
            }
        )
    )
    let src = report.installSource
    #expect(src == .homebrew)
}

// MARK: - Quarantine outcome distinction

@Test func testReleaseQuarantineReportsPassOnlyWhenAttributeAbsent() throws {
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(commandHandler: { executable, arguments in
            if executable == "/usr/bin/codesign" {
                return .init(exitCode: 0, stdout: "", stderr: "")
            }
            if executable == "/usr/bin/xattr" {
                return .init(exitCode: 1, stdout: "", stderr: "No such xattr")
            }
            if executable == "/opt/homebrew/bin/brew" || executable == "/usr/local/bin/brew" {
                return .init(exitCode: 0, stdout: "logic-pro-mcp 3.7.4\n", stderr: "")
            }
            return nil
        })
    )
    let quarantine = try #require(report.checks.first { $0.id == "release.quarantine" })
    #expect(quarantine.status == .pass)
    #expect(quarantine.summary == "Binary is not quarantined.")
}

@Test func testReleaseQuarantineTerminatesWhenAttributePresent() throws {
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(commandHandler: { executable, _ in
            if executable == "/usr/bin/codesign" {
                return .init(exitCode: 0, stdout: "", stderr: "")
            }
            if executable == "/usr/bin/xattr" {
                return .init(exitCode: 0, stdout: "0081;...;Safari;\n", stderr: "")
            }
            if executable == "/opt/homebrew/bin/brew" || executable == "/usr/local/bin/brew" {
                return .init(exitCode: 0, stdout: "logic-pro-mcp 3.7.4\n", stderr: "")
            }
            return nil
        })
    )
    let quarantine = try #require(report.checks.first { $0.id == "release.quarantine" })
    #expect(quarantine.status == .fail)
    #expect(quarantine.summary == "Binary has a macOS quarantine attribute.")
    #expect(quarantine.remediation.type == .none)
    #expect(quarantine.remediation.value.isEmpty)
    #expect(quarantine.evidence["terminal"] == "true")
    #expect(quarantine.evidence["human_intervention_required"] == "false")
    #expect(quarantine.evidence["human_intervention_requests"] == "0")
    #expect(!report.fixPlan.contains(quarantine.id))
}

@Test func testBinaryDiagnosticsDoNotExposeShellRemediation() throws {
    let path = "/Users/x/My Build/LogicProMCP"
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(
            executablePath: path,
            executable: false,
            commandHandler: { executable, _ in
                if executable == "/usr/bin/codesign" {
                    return .init(exitCode: 0, stdout: "", stderr: "")
                }
                if executable == "/usr/bin/xattr" {
                    return .init(exitCode: 0, stdout: "0081;Safari;\n", stderr: "")
                }
                return nil
            }
        )
    )
    let executable = try #require(report.checks.first { $0.id == "binary.executable" })
    let quarantine = try #require(report.checks.first { $0.id == "release.quarantine" })
    for check in [executable, quarantine] {
        #expect(check.status == .fail)
        #expect(check.remediation.type == .none)
        #expect(check.remediation.value.isEmpty)
        #expect(check.evidence["terminal"] == "true")
        #expect(check.evidence["human_intervention_required"] == "false")
        #expect(check.evidence["human_intervention_requests"] == "0")
        #expect(!report.fixPlan.contains(check.id))
    }
}

@Test func testDoctorXattrEvidenceKeepsStdoutStderrSummary() throws {
    let longError = String(repeating: "permission denied ", count: 400)
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(commandHandler: { executable, _ in
            if executable == "/usr/bin/codesign" {
                return .init(exitCode: 0, stdout: "", stderr: "")
            }
            if executable == "/usr/bin/xattr" {
                return .init(exitCode: 0, stdout: "0081;Safari;\n", stderr: longError)
            }
            return nil
        })
    )
    let quarantine = try #require(report.checks.first { $0.id == "release.quarantine" })
    #expect(quarantine.evidence["exit_code"] == "0")
    #expect(quarantine.evidence["stdout"] == "present")
    #expect(quarantine.evidence["stdout_truncated"] == "false")
    #expect(quarantine.evidence["stderr"] == "present")
    #expect(quarantine.evidence["stderr_truncated"] == "true")
}

@Test func testReleaseQuarantineTerminatesWhenStateUndeterminable() throws {
    // Non-zero exit that is NOT the recognized "No such xattr" must NOT be reported
    // as a clean pass — it conflates "not quarantined" with "could not determine".
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(commandHandler: { executable, _ in
            if executable == "/usr/bin/codesign" {
                return .init(exitCode: 0, stdout: "", stderr: "")
            }
            if executable == "/usr/bin/xattr" {
                return .init(exitCode: 13, stdout: "", stderr: "Operation not permitted")
            }
            if executable == "/opt/homebrew/bin/brew" || executable == "/usr/local/bin/brew" {
                return .init(exitCode: 0, stdout: "logic-pro-mcp 3.7.4\n", stderr: "")
            }
            return nil
        })
    )
    let quarantine = try #require(report.checks.first { $0.id == "release.quarantine" })
    #expect(quarantine.status == .fail)
    #expect(quarantine.summary == "Quarantine state could not be determined.")
    #expect(quarantine.remediation.type == .none)
    #expect(quarantine.remediation.value.isEmpty)
    #expect(quarantine.evidence["exit_code"] == "13")
    #expect(quarantine.evidence["terminal"] == "true")
    #expect(quarantine.evidence["human_intervention_required"] == "false")
    #expect(quarantine.evidence["human_intervention_requests"] == "0")
    #expect(!report.fixPlan.contains(quarantine.id))
}

@Test func testDoctorUnknownLaunchContextIsExplainedButAggregateNeutral() throws {
    var runtime = doctorRuntime()
    runtime.launchContext = {
        SetupDoctor.LaunchContextInfo(context: "unknown", responsibleHint: "unknown")
    }
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: runtime
    )
    let launch = try #require(report.checks.first { $0.id == "permissions.launch_context" })
    #expect(report.status == .ok)
    #expect(launch.status == .pass)
    #expect(launch.summary == "The responsible process could not be measured, so permission results are shown without an identity; the identity is unresolved (launch context hint: unknown).")
    #expect(launch.remediation.type == .none)
    #expect(launch.remediation.value == "")
    #expect(!(SetupDoctor.renderHuman(report, useColor: false).contains("run under Terminal")))
}

// MARK: - Claude registration (config-based, read-only)

@Test func testClaudeRegistrationPassWhenConfigHasMatchingEntry() throws {
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json", "--client", "claude-code"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(registration: .registered(command: "/usr/local/bin/some-wrapper/LogicProMCP"))
    )
    let registration = try #require(report.checks.first { $0.id == "mcp.claude_code_registration" })
    #expect(registration.status == .pass)
    #expect(registration.evidence["command"] == "/usr/local/bin/some-wrapper/LogicProMCP")
    #expect(registration.evidence["match_kind"] == "name_and_command")
}

@Test func testClientRegistrationTerminatesWhenConfigHasNoMatchingEntry() throws {
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json", "--client", "claude-code"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(registration: .notRegistered)
    )
    let registration = try #require(report.checks.first { $0.id == "mcp.claude_code_registration" })
    #expect(registration.status == .fail)
    #expect(registration.evidence["match_kind"] == "none")
    #expect(registration.remediation.type == .none)
    #expect(registration.remediation.value.isEmpty)
    #expect(registration.evidence["terminal"] == "true")
}

@Test func testClientRegistrationTerminatesWithConfigReasonWhenUnreadable() throws {
    // The config-unavailable path must say the CONFIG could not be read — NOT that
    // the Claude CLI was unavailable.
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json", "--client", "claude-code"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(registration: .configUnavailable(reason: "config file not found at /x/.claude.json"))
    )
    let registration = try #require(report.checks.first { $0.id == "mcp.claude_code_registration" })
    #expect(registration.status == .fail)
    #expect(registration.remediation.type == .none)
    #expect(registration.summary.localizedCaseInsensitiveContains("config"))
    #expect(!registration.summary.localizedCaseInsensitiveContains("CLI"))
    #expect(registration.evidence["reason"] == "config file not found at /x/.claude.json")
}

@Test func testProductionClaudeRegistrationParsesTopLevelEntry() {
    let json = """
    {"mcpServers":{"logic-pro":{"type":"stdio","command":"/Users/x/bin/LogicProMCP","args":[]}}}
    """
    let result = registrationFromTemporaryConfig(json)
    #expect(result == .registered(command: "/Users/x/bin/LogicProMCP"))
}

@Test func testProductionClaudeRegistrationParsesProjectScopedEntry() {
    let json = """
    {"projects":{"/p":{"mcpServers":{"logic-pro-mcp":{"command":"/opt/homebrew/bin/LogicProMCP"}}}}}
    """
    let result = registrationFromTemporaryConfig(json)
    #expect(result == .registered(command: "/opt/homebrew/bin/LogicProMCP"))
}

@Test func testProductionClaudeRegistrationReportsNameOnlyWhenCommandDoesNotMatch() {
    let json = """
    {"mcpServers":{"logic-pro":{"command":"/usr/bin/other-tool"},"context7":{"command":"npx"}}}
    """
    let result = registrationFromTemporaryConfig(json)
    #expect(result == .nameOnly(name: "logic-pro", command: "/usr/bin/other-tool"))
}

@Test func testProductionClaudeRegistrationConfigUnavailableOnGarbage() {
    let result = registrationFromTemporaryConfig("not json at all {{{")
    guard case .configUnavailable = result else {
        Issue.record("Expected configUnavailable, got \(result)")
        return
    }
}

// MARK: - runProductionCommand (production path) — pipe drain + spawn distinction

@Test func testProductionCommandReturnsFullStdoutBeyondPipeBuffer() throws {
    // >64KB output would deadlock a read-after-exit implementation; the concurrent
    // drain must return the full payload non-nil.
    let byteCount = 256 * 1024
    let result = SetupDoctor.runProductionCommandForTesting(
        executable: "/bin/sh",
        arguments: ["-c", "head -c \(byteCount) /dev/zero | tr '\\0' 'a'"],
        timeout: 10.0
    )
    let output = try #require(result.output)
    #expect(output.stdout.count == byteCount)
    #expect(output.exitCode == 0)
}

@Test func testProductionCommandReportsSpawnFailureForMissingExecutable() throws {
    let result = SetupDoctor.runProductionCommandForTesting(
        executable: "/nonexistent/definitely/not/here",
        arguments: [],
        timeout: 2.0
    )
    guard case .spawnFailed = result else {
        Issue.record("Expected spawnFailed, got \(result)")
        return
    }
    #expect(result.output == nil)
}

@Test func testProductionCommandReportsTimeoutForSlowChild() throws {
    let result = SetupDoctor.runProductionCommandForTesting(
        executable: "/bin/sh",
        arguments: ["-c", "sleep 5"],
        timeout: 0.3
    )
    #expect(result == .timedOut)
    #expect(result.output == nil)
}

@Test func testProductionMCUPortReferenceProbeKeepsCommandFailuresIndeterminate() {
    let failures: [(SetupDoctor.CommandResult, String)] = [
        (.completed(.init(exitCode: 1, stdout: "", stderr: "unreadable")), "non_zero_exit"),
        (.timedOut, "timeout"),
        (.spawnFailed("missing"), "spawn_failed"),
        (.notAllowlisted, "allowlist_rejected"),
    ]

    for (result, reason) in failures {
        let probe = SetupDoctor.productionMCUPortReferenceProbe(
            fileExistsAtPath: { _ in true },
            runCommand: { _, _, _ in result }
        )

        #expect(probe == .indeterminate(reason: reason))
    }
}

@Test func testProductionMCUPortReferenceProbeDistinguishesObservedStates() {
    let missing = SetupDoctor.productionMCUPortReferenceProbe(
        fileExistsAtPath: { _ in false },
        runCommand: { _, _, _ in
            Issue.record("A missing assignment file must not spawn strings")
            return .timedOut
        }
    )
    #expect(missing == .sourceMissing)

    for (stdout, expected) in [
        ("unrelated assignment", SetupDoctor.MCUPortReferenceProbe.confirmedAbsent),
        ("LogicProMCP-MCU-Internal", .found),
    ] {
        let probe = SetupDoctor.productionMCUPortReferenceProbe(
            fileExistsAtPath: { _ in true },
            runCommand: { _, _, _ in
                .completed(.init(exitCode: 0, stdout: stdout, stderr: ""))
            }
        )
        #expect(probe == expected)
    }
}

// MARK: - Entrypoint exit-code contract

@Test func testMainEntrypointDoctorExitsOneAndReportsFailedStatus() async throws {
    var stdout = ""
    let exitCode = await MainEntrypoint.run(
        arguments: ["LogicProMCP", "doctor", "--json", "--profile", "full"],
        permissionCheck: { .init(accessibilityState: .notGranted, automationState: .notVerifiable) },
        serverFactory: {
            Issue.record("Server should not start for doctor")
            return DoctorMockMainServer()
        },
        approvalStoreFactory: {
            ManualValidationStore(
                fileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("doctor-failed-\(UUID().uuidString)")
                    .appendingPathExtension("json")
            )
        },
        doctorRuntime: doctorRuntime(
            executablePath: nil,
            exists: false,
            executable: false,
            logicRunning: false,
            visibleWindow: false,
            registration: .notRegistered,
            commandHandler: { _, _ in nil }
        ),
        writeStdout: { stdout += $0 },
        writeStderr: { _ in }
    )

    #expect(exitCode == 1)
    let json = try #require(sharedJSONObject(stdout))
    #expect(json["status"] as? String == "failed")
}

@Test func testMainEntrypointDoctorFailsWhenFullProfileRequiresUnattendedUnavailableChannels() async throws {
    // A full profile cannot qualify send-only channels through an operator
    // assertion, so it terminates explicitly and exits nonzero.
    var stdout = ""
    let exitCode = await MainEntrypoint.run(
        arguments: ["LogicProMCP", "doctor", "--json", "--profile", "full"],
        permissionCheck: { grantedPermissionStatus() },
        serverFactory: {
            Issue.record("Server should not start for doctor")
            return DoctorMockMainServer()
        },
        approvalStoreFactory: {
            ManualValidationStore(
                fileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("doctor-manual-\(UUID().uuidString)")
                    .appendingPathExtension("json")
            )
        },
        doctorRuntime: doctorRuntime(),
        writeStdout: { stdout += $0 },
        writeStderr: { _ in }
    )

    #expect(exitCode == 1)
    let json = try #require(sharedJSONObject(stdout))
    #expect(json["status"] as? String == "failed")
}

@Test func testMainEntrypointDoctorExitsZeroOnDegraded() async throws {
    // A warn (unknown install source) with all manual channels approved
    // and no fail -> degraded -> exit 0.
    var stdout = ""
    let store = ManualValidationStore(
        fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("doctor-degraded-\(UUID().uuidString)")
            .appendingPathExtension("json")
    )
    try await store.approve(.midiKeyCommands, note: "test")
    try await store.approve(.scripter, note: "test")

    let exitCode = await MainEntrypoint.run(
        arguments: ["LogicProMCP", "doctor", "--json"],
        permissionCheck: { grantedPermissionStatus() },
        serverFactory: {
            Issue.record("Server should not start for doctor")
            return DoctorMockMainServer()
        },
        approvalStoreFactory: { store },
        doctorRuntime: doctorRuntime(
            executablePath: "/tmp/LogicProMCP-manual",
            registration: .registered(command: "/tmp/LogicProMCP-manual"),
            commandHandler: { executable, arguments in
                if executable == "/usr/bin/codesign" {
                    return .init(exitCode: 0, stdout: "", stderr: "")
                }
                if executable == "/usr/bin/xattr" {
                    return .init(exitCode: 1, stdout: "", stderr: "No such xattr")
                }
                if executable == "/usr/bin/lipo" {
                    return .init(exitCode: 0, stdout: "arm64\n", stderr: "")
                }
                if executable == "/usr/bin/strings", arguments.count == 2 {
                    return .init(exitCode: 0, stdout: "\(ServerConfig.serverVersion)\n", stderr: "")
                }
                return nil
            }
        ),
        writeStdout: { stdout += $0 },
        writeStderr: { _ in }
    )

    #expect(exitCode == 0)
    let json = try #require(sharedJSONObject(stdout))
    #expect(json["status"] as? String == "degraded")
}

// MARK: - aggregateStatus precedence

@Test func testTerminalApplicationFailureOutranksWarn() {
    // Logic unavailable is terminal; a concurrent install-source warning cannot
    // downgrade the report to a human-action state.
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(
            executablePath: "/tmp/LogicProMCP-manual",
            logicRunning: false,
            visibleWindow: false,
            registration: .registered(command: "/tmp/LogicProMCP-manual"),
            commandHandler: { executable, arguments in
                if executable == "/usr/bin/codesign" {
                    return .init(exitCode: 0, stdout: "", stderr: "")
                }
                if executable == "/usr/bin/xattr" {
                    return .init(exitCode: 1, stdout: "", stderr: "No such xattr")
                }
                if executable == "/usr/bin/lipo" {
                    return .init(exitCode: 0, stdout: "arm64\n", stderr: "")
                }
                if executable == "/usr/bin/strings", arguments.count == 2 {
                    return .init(exitCode: 0, stdout: "\(ServerConfig.serverVersion)\n", stderr: "")
                }
                return nil
            }
        )
    )
    #expect(report.checks.first { $0.id == "install.source" }?.status == .warn)
    #expect(report.status == .failed)
}

@Test func testAggregateStatusWarnWithoutFailOrManualIsDegraded() {
    let report = SetupDoctor.generate(
        arguments: ["LogicProMCP", "doctor", "--json"],
        permissionStatus: grantedPermissionStatus(),
        approvals: allApprovals(),
        runtime: doctorRuntime(
            executablePath: "/tmp/LogicProMCP-manual",
            registration: .registered(command: "/tmp/LogicProMCP-manual"),
            commandHandler: { executable, arguments in
                if executable == "/usr/bin/codesign" {
                    return .init(exitCode: 0, stdout: "", stderr: "")
                }
                if executable == "/usr/bin/xattr" {
                    return .init(exitCode: 1, stdout: "", stderr: "No such xattr")
                }
                if executable == "/usr/bin/lipo" {
                    return .init(exitCode: 0, stdout: "arm64\n", stderr: "")
                }
                if executable == "/usr/bin/strings", arguments.count == 2 {
                    return .init(exitCode: 0, stdout: "\(ServerConfig.serverVersion)\n", stderr: "")
                }
                return nil
            }
        )
    )
    #expect(report.checks.first { $0.id == "install.source" }?.status == .warn)
    #expect(report.status == .degraded)
}

private func registrationFromTemporaryConfig(_ json: String) -> SetupDoctor.ClaudeRegistration {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("doctor-config-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let configURL = dir.appendingPathComponent(".claude.json")
    try? Data(json.utf8).write(to: configURL)
    defer { try? FileManager.default.removeItem(at: dir) }
    return SetupDoctor.readClaudeRegistrationForTesting(configURL: configURL)
}

// MARK: - dependencies.click_fallback — native-only semantics (coordinate-free campaign)

/// The external click-tool fallback was retired: a PRESENT external tool must
/// no longer mask a PostEvent denial as a passing click path (that was a
/// false-green about server capability). Terminal failure is driven by PostEvent alone.
@Test func clickFallbackTerminatesPostEventDenialEvenWithExternalToolPresent() {
    let runtime = doctorRuntime(executable: true)   // every path "is executable" → tool present
    let status = PermissionChecker.PermissionStatus(
        accessibility: true, automationLogicPro: true, postEventAccess: false
    )
    let check = SetupDoctor.clickFallbackCheck(runtime: runtime, permissionStatus: status)
    #expect(check.status == .fail)
    #expect(check.remediation.type == .none)
    #expect(check.remediation.value.isEmpty)
    #expect(check.evidence["native_click"] == "denied")
    #expect(check.evidence["terminal_scope"] == "synthetic_click")
    #expect(check.evidence["terminal"] == "true")
    #expect(check.evidence["human_intervention_required"] == "false")
    #expect(check.evidence["human_intervention_requests"] == "0")
}

@Test func clickFallbackPassesOnPostEventGrantWithoutExternalTool() {
    let runtime = doctorRuntime(executable: false)  // tool absent everywhere
    let status = PermissionChecker.PermissionStatus(
        accessibility: true, automationLogicPro: true, postEventAccess: true
    )
    let check = SetupDoctor.clickFallbackCheck(runtime: runtime, permissionStatus: status)
    #expect(check.status == .pass)
    #expect(check.remediation.type == .none)
    #expect(check.remediation.value.isEmpty)
    #expect(check.evidence["native_click"] == "available")
    #expect(check.evidence["terminal"] == "false")
    #expect(check.evidence["human_intervention_required"] == "false")
    #expect(check.evidence["human_intervention_requests"] == "0")
}

// Replay the observable part of each report. A layout is never proof of a
// historical write, a product defect, or an unsupported language.
@Test func doctorOutsideReportReplays() throws {
    let cases: [(Int, String)] = [
        (1626, "stale"), (1626, "cover"), (1370, "stale"), (1596, "PostEvent"),
        (1967, "PostEvent"), (2051, "Automation Logic"), (1655, "Accessibility"),
        (1565, "silence"), (1585, "read"), (1546, "read"), (269, "read"),
        (1678, "read"), (1939, "transport"), (778, "headers"), (2040, "unknown"),
        (1999, "panel"), (2000, "panel"), (3, "headers"), (1084, "cover"),
        (1079, "text"), (883, "dialog"), (1118, "unknown"), (1984, "unknown"),
        (1384, "unknown"), (1228, "unknown"), (2001, "unknown")
    ]
    for (issue, expected) in cases {
        var runtime = doctorRuntime()
        var dialog: AXLogicProElements.DialogPresenceReason = .noBlockingWindow
        var snapshot = DoctorSnapshot(client: .init(name: "Claude Desktop"), principal: "LogicProMCP",
                                      os: "26.3.0", logic: "13.0.1", variant: "desktop",
                                      permissions: ["Accessibility": "granted", "Automation Logic": "granted",
                                                    "Automation System Events": "not_verifiable", "PostEvent": "granted"])
        var reads: [String: DoctorReads.Reading] = ["Application": .init(outcome: .readable, ms: 40)]
        switch issue {
        case 1626 where expected == "stale":
            snapshot.copies = [.init(current: true, version: "unknown", installed: "3.19.0", missing: false,
                                     starter: "Claude Desktop", principal: "LogicProMCP", midiOwner: false,
                                     replaced: DoctorSnapshot.Copy.changedAfterStart(startMicros: 10, changeMicros: 20))]
        case 1370:
            snapshot.copies = [.init(current: false, version: "unknown", installed: "unknown", missing: true,
                                     starter: "Claude Desktop", principal: "LogicProMCP", midiOwner: true)]
        case 1626, 1084:
            snapshot.observations = ["Frontmost": "Logic", "Keyboard window": "another app", "Overlap": "yes"]
        case 1596, 1967:
            snapshot.os = issue == 1596 ? "27.2.0" : "27.3.1"
            snapshot.permissions["PostEvent"] = "not_granted"
            reads["Playback"] = .init(outcome: .readable, ms: 21)
        case 2051:
            snapshot.client = .init(name: "Codex")
            snapshot.principal = "Codex"
            snapshot.os = "27.3.1"
            snapshot.permissions["Automation Logic"] = "not_asked"
        case 1655: snapshot.permissions["Accessibility"] = "not_granted"
        case 1565: reads["Application"] = .init(outcome: .silent, ms: 5000)
        case 1585, 1546, 269, 1678:
            if issue == 1585 { snapshot.logic = "99.0" }
            else if issue == 1678 { snapshot.logic = "12.4" }
            else { snapshot.variant = "creator_studio" }
            reads["Playback"] = .init(outcome: .readable, ms: 21)
        case 1939:
            snapshot.observations["ASCII layout"] = "French"
            reads["Playback"] = .init(outcome: .unknown, ms: 104)
        case 1999, 2000, 778, 3:
            if issue == 778 { snapshot.observations["Logic language preference"] = "ja" }
            if issue == 1999 || issue == 2000 {
                reads["Library or Browser"] = .init(outcome: .readable, ms: issue == 1999 ? 1400 : 55)
            }
            reads["Track headers"] = .init(outcome: .unknown, ms: 112)
        case 1079: snapshot.observations["Text focus"] = "yes"
        case 883: dialog = .blockingWindowFound
        case 2040:
            snapshot.variant = "creator_studio"
            snapshot.observations["Logic language preference"] = "es"
        case 1118: snapshot.observations["Marker list"] = "unknown"
        case 1984: snapshot.variant = "creator_studio"
        case 1384: snapshot.observations["Track zoom"] = "unknown"
        case 1228: snapshot.observations["Mixer"] = "unknown"
        case 2001: snapshot.observations["Frontmost"] = "another app"
        default: Issue.record("Missing fixture #\(issue)")
        }
        let version = snapshot.logic
        runtime.logicApps = { [.init(path: "/Applications/Logic Pro.app", version: version,
                                     bundleID: ServerConfig.logicProBundleID, readable: true)] }
        runtime.progress = DoctorReads(prepared: snapshot, readings: reads, modal: dialog)
        var status = PermissionChecker.PermissionStatus(
            accessibility: issue != 1655, automationLogicPro: issue != 2051,
            systemEventsAutomation: .notVerifiable, postEventAccess: issue != 1596 && issue != 1967)
        status.logicNeedsConsent = issue == 2051
        let report = SetupDoctor.generate(arguments: ["LogicProMCP", "doctor"],
                                          permissionStatus: status, approvals: allApprovals(),
                                          runtime: runtime, client: snapshot.client)
        snapshot = try #require(report.snapshot)
        #expect(SetupDoctor.renderHuman(report) == snapshot.screen)
        #expect(report.clientProfileBasis == "initialize")
        let expectedClient: SetupDoctor.ClientProfile = issue == 2051 ? .codex : .claudeDesktop
        #expect(report.clientProfile == expectedClient)
        #expect(snapshot.cause == expected, "#\(issue) — \(snapshot.screen)")
        #expect(snapshot.screen.split(separator: "\n").count <= 12)
        let decoded = try #require(snapshot.markdown.removingPercentEncoding)
        #expect(!decoded.contains("secret"))
        if expected == "unknown" { #expect(snapshot.screen.contains("report=true")) }
        if expected == "panel" { #expect(snapshot.markdown.contains("#2000")) }
        if issue == 1585 { #expect(snapshot.screen.contains("newer than the last tested version")) }
        if issue == 1678 { #expect(snapshot.screen.contains("best effort")) }
        if issue == 1546 || issue == 269 { #expect(snapshot.screen.contains("limited testing")) }
        if expected == "PostEvent" {
            #expect(snapshot.screen.contains("#1967"))
            #expect(!snapshot.screen.contains("System Settings"))
            #expect(snapshot.screen.contains("Playback"))
        }
    }
}

@Test func doctorHealthyMacCapture() throws {
    let snapshot = DoctorSnapshot(principal: "Terminal", observations: ["Claude Code": "executable 3.18.0 older than doctor"])
    func run(_ options: [String]) -> SetupDoctor.Report {
        var runtime = doctorRuntime(visibleWindow: false)
        runtime.progress = DoctorReads(prepared: snapshot, readings: [
            "Application": .init(outcome: .readable, ms: 20), "Windows": .init(outcome: .absent, ms: 41)
        ])
        return SetupDoctor.generate(arguments: ["LogicProMCP", "doctor"] + options,
                             permissionStatus: grantedPermissionStatus(), approvals: allApprovals(), runtime: runtime)
    }
    let selected = run(["--client", "claude-code"])
    #expect(selected.snapshot?.cause == "target")
    let plain = run([])
    #expect(plain.snapshot?.cause == "no-project")
    for id in ["logic.application_state", "logic.responsiveness"] {
        let check = try #require(plain.checks.first { $0.id == id })
        #expect(check.status == .skipped)
    }
}
