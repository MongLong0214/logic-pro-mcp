import AppKit
import Foundation
import Testing
@testable import LogicProMCP

@Test func logicProVariantPolicyUnknownBundleProcessNameIsHonest() {
    #expect(LogicProVariantPolicy.processName(forBundleID: "com.example.unknown") == "com.example.unknown")
    #expect(LogicProVariantPolicy.processName(forBundleID: "com.apple.logic10") == "Logic Pro")
}

@Test func logicProTargetKnownVariantsIncludeDesktopAndCreatorStudio() {
    #expect(LogicProTarget.knownBundleIDs.contains("com.apple.logic10"))
    #expect(LogicProTarget.knownBundleIDs.contains("com.apple.mobilelogic"))
    #expect(LogicProTarget.desktop.variant == .desktop)
    #expect(LogicProTarget.creatorStudio.variant == .creatorStudio)
    #expect(LogicProTarget.creatorStudio.processName == "Logic Pro Creator Studio")
    #expect(LogicProTarget.creatorStudio.variant.defaultInstallPath == "/Applications/Logic Pro Creator Studio.app")
    #expect(LogicProTarget.desktop.processName == "Logic Pro")
}

@Test func logicProTargetManifestMetadataMatchesSwiftVariants() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let manifestURL = repoRoot.appendingPathComponent("manifest.json")
    let data = try Data(contentsOf: manifestURL)
    let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    let variants = object?["supported_logic_pro_variants"] as? [[String: Any]]
    let manifestByName = Dictionary(uniqueKeysWithValues: (variants ?? []).compactMap { entry -> (String, [String: Any])? in
        guard let name = entry["name"] as? String else { return nil }
        return (name, entry)
    })

    for variant in LogicProVariant.knownVariants {
        let manifestEntry = try #require(manifestByName[variant.rawValue])
        #expect(manifestEntry["bundle_id"] as? String == variant.bundleID)
        #expect(manifestEntry["process_name"] as? String == variant.processName)
        #expect(manifestEntry["default_install_path"] as? String == variant.defaultInstallPath)
    }
}

@Test func logicProTargetKnownBundleIDsMatchManifestOrder() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let manifestURL = repoRoot.appendingPathComponent("manifest.json")
    let data = try Data(contentsOf: manifestURL)
    let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    let variants = object?["supported_logic_pro_variants"] as? [[String: Any]]
    let manifestBundleIDs = variants?.compactMap { $0["bundle_id"] as? String }
    #expect(manifestBundleIDs == LogicProTarget.knownBundleIDs)
    #expect(LogicProTarget.knownBundleIDs.first == "com.apple.logic10")
}

@Test func logicProTargetForcedBundleIDOverridesAutoDetect() {
    let runtime = LogicProTarget.Runtime(
        forcedBundleID: { "com.apple.mobilelogic" },
        frontmostBundleID: { "com.apple.logic10" },
        runningApplications: { _ in [] },
        installedApplicationURL: { _ in nil }
    )
    LogicProTarget.invalidateCache()
    let target = LogicProTarget.resolveUncached(runtime: runtime)
    #expect(target.bundleID == "com.apple.mobilelogic")
    #expect(target.variant == .creatorStudio)
    #expect(target.processMetadataResolved)
}

@Test func logicProTargetPrefersFrontmostRunningVariant() {
    let runtime = LogicProTarget.Runtime(
        forcedBundleID: { nil },
        frontmostBundleID: { "com.apple.mobilelogic" },
        runningApplications: { bundleID in
            bundleID == "com.apple.mobilelogic" ? [NSRunningApplication()] : []
        },
        installedApplicationURL: { _ in nil }
    )
    LogicProTarget.invalidateCache()
    let target = LogicProTarget.resolveUncached(runtime: runtime)
    #expect(target.bundleID == "com.apple.mobilelogic")
}

@Test func logicProTargetFallsBackToDesktopInstallOrder() {
    let desktopURL = URL(fileURLWithPath: "/Applications/Logic Pro.app")
    let runtime = LogicProTarget.Runtime(
        forcedBundleID: { nil },
        frontmostBundleID: { nil },
        runningApplications: { _ in [] },
        installedApplicationURL: { bundleID in
            bundleID == LogicProVariant.desktop.bundleID ? desktopURL : nil
        }
    )
    LogicProTarget.invalidateCache()
    let target = LogicProTarget.resolveUncached(runtime: runtime)
    #expect(target.bundleID == "com.apple.logic10")
    #expect(target.variant == .desktop)
}

@Test func logicProTargetCreatorStudioInstallWhenDesktopMissing() {
    let creatorURL = URL(fileURLWithPath: "/Applications/Logic Pro Creator Studio.app")
    let runtime = LogicProTarget.Runtime(
        forcedBundleID: { nil },
        frontmostBundleID: { nil },
        runningApplications: { _ in [] },
        installedApplicationURL: { bundleID in
            bundleID == LogicProVariant.creatorStudio.bundleID ? creatorURL : nil
        }
    )
    LogicProTarget.invalidateCache()
    let target = LogicProTarget.resolveUncached(runtime: runtime)
    #expect(target.bundleID == "com.apple.mobilelogic")
}

@Test func logicProTargetAppleScriptTargetUsesBundleID() {
    let runtime = LogicProTarget.Runtime(
        forcedBundleID: { "com.apple.mobilelogic" },
        frontmostBundleID: { nil },
        runningApplications: { _ in [] },
        installedApplicationURL: { _ in nil }
    )
    LogicProTarget.invalidateCache()
    let appleScript = LogicProTarget.appleScriptTarget(runtime: runtime)
    #expect(appleScript.tellApplicationByBundleID == "tell application id \"com.apple.mobilelogic\"")
    #expect(appleScript.activateByBundleID == "tell application id \"com.apple.mobilelogic\" to activate")
    #expect(appleScript.systemEventsProcessTarget
        == "(first application process whose bundle identifier is \"com.apple.mobilelogic\")")
}

/// Both variants installed and running: the selected variant's bundle ID, and only it, is what
/// every AppleScript fragment addresses, so the other app is never controlled.
@Test func logicProTargetBothInstalledAddressesOnlyTheSelectedBundleID() {
    let installed: @Sendable (String) -> URL? = { id in
        id == "com.apple.logic10" ? URL(fileURLWithPath: "/Applications/Logic Pro.app")
            : id == "com.apple.mobilelogic" ? URL(fileURLWithPath: "/Applications/Logic Pro Creator Studio.app")
            : nil
    }
    for (frontmost, expected, other) in [
        (String?.none, "com.apple.logic10", "com.apple.mobilelogic"),
        ("com.apple.mobilelogic", "com.apple.mobilelogic", "com.apple.logic10"),
        ("com.apple.logic10", "com.apple.logic10", "com.apple.mobilelogic"),
    ] {
        let runtime = LogicProTarget.Runtime(
            forcedBundleID: { nil },
            frontmostBundleID: { frontmost },
            runningApplications: { _ in [] },
            installedApplicationURL: installed
        )
        LogicProTarget.invalidateCache()
        #expect(LogicProTarget.resolveUncached(runtime: runtime).bundleID == expected)
        let script = LogicProTarget.appleScriptTarget(runtime: runtime)
        for fragment in [script.tellApplicationByBundleID, script.activateByBundleID,
                         script.quitByBundleID, script.systemEventsProcessTarget] {
            #expect(fragment.contains("\"\(expected)\""), "\(fragment)")
            #expect(!fragment.contains(other), "\(fragment)")
            #expect(!fragment.contains("process \""), "addressed by name: \(fragment)")
        }
    }
    LogicProTarget.invalidateCache()
}

@Test func logicProTargetForcedUnknownBundleDoesNotInventDesktopProcessName() {
    let runtime = LogicProTarget.Runtime(
        forcedBundleID: { "com.example.unknown" },
        frontmostBundleID: { nil },
        runningApplications: { _ in [] },
        installedApplicationURL: { _ in nil }
    )
    LogicProTarget.invalidateCache()
    let target = LogicProTarget.resolveUncached(runtime: runtime)
    #expect(target.bundleID == "com.example.unknown")
    #expect(target.processName == "com.example.unknown")
    #expect(!target.processMetadataResolved)
    #expect(target.variant == .unknown)
    #expect(target.variantLabel == "unknown_forced")
}

@Test func setupDoctorLogicVariantLabelMapsBundleIDs() {
    #expect(SetupDoctor.logicVariantLabel(for: "com.apple.logic10") == "desktop")
    #expect(SetupDoctor.logicVariantLabel(for: "com.apple.mobilelogic") == "creator_studio")
}

@Test func setupDoctorSupportedLogicAppsFiltersUnknownBundleIDs() {
    let apps = [
        SetupDoctor.LogicAppInfo(
            path: "/Applications/Logic Pro Creator Studio.app",
            version: "12.3",
            bundleID: "com.apple.mobilelogic",
            readable: true
        ),
        SetupDoctor.LogicAppInfo(
            path: "/Applications/Other.app",
            version: "1.0",
            bundleID: "com.example.other",
            readable: true
        ),
    ]
    let supported = SetupDoctor.supportedLogicApps(apps)
    #expect(supported.count == 1)
    #expect(supported[0].bundleID == "com.apple.mobilelogic")
}

@Test func setupDoctorMissingLogicInstallationTerminatesWithoutInstallRequest() {
    let check = SetupDoctor.logicInstallationCheck(logicApps: [])

    #expect(check.status == .fail)
    #expect(check.remediation.type == .none)
    #expect(check.remediation.value.isEmpty)
    #expect(check.evidence["path"] == "not_found")
    #expect(check.evidence["terminal"] == "true")
    #expect(check.evidence["human_intervention_required"] == "false")
    #expect(check.evidence["human_intervention_requests"] == "0")
}

@Test func setupDoctorUnreadableInstallationRemainsSkippedDiagnostic() {
    let check = SetupDoctor.logicInstallationCheck(logicApps: [
        SetupDoctor.LogicAppInfo(
            path: "/Applications/Logic Pro.app",
            version: nil,
            bundleID: ServerConfig.logicProBundleID,
            readable: false
        ),
    ])

    #expect(check.status == .skipped)
    #expect(check.remediation.type == .docs)
    #expect(check.evidence["reason"] == "bundle_unreadable")
    #expect(check.evidence["terminal"] == nil)
}

@Test func setupDoctorTCCRedactsMobileLogicAppleEvents() {
    let rows = [
        SetupDoctor.TCCRow(
            service: "kTCCServiceAppleEvents",
            client: "com.apple.Terminal",
            authValue: 0,
            indirectObjectIdentifier: "com.apple.mobilelogic"
        ),
    ]
    let findings = SetupDoctor.tccFindings(rows)
    #expect(findings.contains("service=appleevents:logic-pro-creator-studio;principal_hint=com.apple.Terminal"))
}

@Test func processUtilsPreferredLogicPIDPrefersResolvedTarget() {
    LogicProTarget.invalidateCache()
    let runtime = LogicProTarget.Runtime(
        forcedBundleID: { "com.apple.mobilelogic" },
        frontmostBundleID: { nil },
        runningApplications: { _ in [] },
        installedApplicationURL: { _ in nil }
    )
    LogicProTarget.invalidateCache()
    _ = LogicProTarget.resolveUncached(runtime: runtime)

    // Without live NSRunningApplication bundle metadata, both PIDs are accepted;
    // ordering prefers the resolved target when bundle IDs are unavailable.
    let output = """
    100 Logic Pro
    200 Logic Pro
    """
    let pid = ProcessUtils.parseLogicProPID(fromProcessList: output)
    #expect(pid == 100)
}


@Test func issue776SourceRelativeFallbackReachesTheFileItWasSentFor() throws {
    // The fallback existed to find `<repo>/manifest.json` when the working directory is outside
    // the repository, which is the normal case for an MCP client. Three `deletingLastPathComponent`
    // calls landed on `<repo>/Sources` and probed a path that has never existed, so it could not
    // fire at all — and nothing failed, because nothing tested it.
    let found = try #require(LogicProVariantPolicy.ancestorOfThisFile(containing: "manifest.json"))
    #expect(found.lastPathComponent == "manifest.json")
    #expect(FileManager.default.fileExists(atPath: found.path))
    // Not `<repo>/Sources/manifest.json`, which is the path the old count produced.
    #expect(found.deletingLastPathComponent().lastPathComponent != "Sources")

    // A review refused an earlier repair that walked to a `Package.swift` marker: that is a PACKAGE
    // root, and a nested package would stop the walk one level below the file being sought. This
    // asks for the file itself, so a name nothing holds resolves nowhere rather than to the wrong
    // ancestor — the failure a marker cannot express.
    #expect(LogicProVariantPolicy.ancestorOfThisFile(containing: "no-such-file-1a2b3c.json") == nil)
}

/// A warning is one physical line and names no path, whatever the directory is called.
private func expectOneLineWithoutAnyPath(_ lines: [String], from paths: [String]) throws {
    #expect(lines.count == 1)
    let line = try #require(lines.first)
    #expect(line.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) },
            "the rendered warning carries a control character or line break: \(line.debugDescription)")
    for path in paths {
        #expect(!line.contains(path), "the rendered warning names \(path.debugDescription)")
    }
    #expect(!line.contains("/"), "the rendered warning carries a path separator: \(line)")
}

@Test func aManifestThatIsFoundButUnusableSaysSoWithoutNamingAnyPath() throws {
    // The directory name holds a line break, the case that split one warning across two lines.
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("lpm-manifest-\(UUID().uuidString)\nsecond-line", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let broken = directory.appendingPathComponent("manifest.json")
    try Data("{\"supported_logic_pro_variants\": [{\"name\": 1}]}".utf8).write(to: broken)
    let empty = directory.appendingPathComponent("empty.json")
    try Data("{\"supported_logic_pro_variants\": []}".utf8).write(to: empty)
    let paths = [broken.path, empty.path, directory.path, directory.lastPathComponent]

    for unusable in [broken, empty] {
        // Found by the directory walk: nothing configured.
        var lines: [String] = []
        let records = LogicProVariantPolicy.resolveRecords(
            manifestURL: unusable, configuredPath: nil, warn: { lines.append($0) })
        #expect(records == LogicProVariantPolicy.emergencyFallback())
        try expectOneLineWithoutAnyPath(lines, from: paths)
        #expect(lines == [LogicProVariantPolicy.unusableDiscoveredManifestWarning])
        #expect(!(lines.first ?? "").contains(LogicProVariantPolicy.manifestEnvironmentKey))

        // Configured through the environment variable: it names the variable, not the path.
        var configuredLines: [String] = []
        _ = LogicProVariantPolicy.resolveRecords(
            manifestURL: unusable, configuredPath: unusable.path, warn: { configuredLines.append($0) })
        try expectOneLineWithoutAnyPath(configuredLines, from: paths)
        #expect(configuredLines == [LogicProVariantPolicy.unusableConfiguredManifestWarning])
        #expect((configuredLines.first ?? "").contains(LogicProVariantPolicy.manifestEnvironmentKey))
    }
}

@Test func aPackagedInstallWithNoManifestStaysSilentAndAnUnusableConfiguredPathSpeaks() throws {
    var lines: [String] = []
    let records = LogicProVariantPolicy.resolveRecords(
        manifestURL: nil, configuredPath: nil, warn: { lines.append($0) })
    #expect(records == LogicProVariantPolicy.emergencyFallback())
    #expect(lines.isEmpty)
    _ = LogicProVariantPolicy.resolveRecords(
        manifestURL: nil, configuredPath: "  ", warn: { lines.append($0) })
    #expect(lines.isEmpty)
    _ = LogicProVariantPolicy.resolveRecords(
        manifestURL: nil, configuredPath: "/no/such/manifest.json", warn: { lines.append($0) })
    try expectOneLineWithoutAnyPath(lines, from: ["/no/such/manifest.json", "no/such"])
    #expect(lines == [LogicProVariantPolicy.unusableConfiguredManifestWarning])

    // A usable manifest says nothing and supplies its own records.
    lines.removeAll()
    let repoManifest = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("manifest.json")
    let records2 = LogicProVariantPolicy.resolveRecords(
        manifestURL: repoManifest, configuredPath: nil, warn: { lines.append($0) })
    #expect(lines.isEmpty)
    #expect(!records2.isEmpty)
}

// Not tested here: `findRepoFile` itself under a working directory that misses. Driving that
// means changing the PROCESS's current directory, which is global state this suite runs in
// parallel with — a test that mutates it would make unrelated tests fail on timing. The unit
// above covers the defect; the integration would need process isolation the suite does not have.
