import Testing
@testable import LogicProMCP

/// Creator Studio is a supported variant (owner decision 2026-12-21). The doctor must select it
/// when it is the only Logic installed, prefer desktop when both are, and say which it targets.
@Suite struct CreatorRuntimeScopeTests {
    private static func app(_ path: String, _ bundleID: String?) -> SetupDoctor.LogicAppInfo {
        SetupDoctor.LogicAppInfo(
            path: path,
            version: LogicProSupport.latestValidatedLogicVersion,
            bundleID: bundleID,
            readable: true
        )
    }

    private static let desktop = app("/Applications/Logic Pro.app", LogicProVariant.desktop.bundleID)
    private static let creator = app("/Applications/Logic Pro Creator Studio.app",
                                     LogicProVariant.creatorStudio.bundleID)

    @Test("only desktop: desktop is targeted and the installation check passes")
    func onlyDesktop() {
        #expect(SetupDoctor.preferredLogicApp([Self.desktop]) == Self.desktop)
        let check = SetupDoctor.logicInstallationCheck(logicApps: [Self.desktop])
        #expect(check.status == .pass)
        #expect(check.evidence["variant"] == "desktop")
        #expect(check.evidence["bundle_id"] == "com.apple.logic10")
        #expect(check.evidence["second_copy"] == nil)
        #expect(check.summary.hasPrefix("Logic Pro \(LogicProSupport.latestValidatedLogicVersion) "))
    }

    @Test("only Creator Studio: Creator Studio is targeted and the installation check passes")
    func onlyCreatorStudio() {
        #expect(SetupDoctor.preferredLogicApp([Self.creator]) == Self.creator)
        let check = SetupDoctor.logicInstallationCheck(logicApps: [Self.creator])
        #expect(check.status == .pass)
        #expect(check.evidence["variant"] == "creator_studio")
        #expect(check.evidence["bundle_id"] == "com.apple.mobilelogic")
        #expect(check.evidence["path"] == "/Applications/Logic Pro Creator Studio.app")
        #expect(check.evidence["reason"] == nil)
        #expect(check.summary.hasPrefix("Logic Pro Creator Studio "))
    }

    @Test("both installed: desktop is preferred regardless of order, Creator listed as additional")
    func bothPrefersDesktop() {
        #expect(SetupDoctor.preferredLogicApp([Self.creator, Self.desktop]) == Self.desktop)
        let check = SetupDoctor.logicInstallationCheck(logicApps: [Self.creator, Self.desktop])
        #expect(check.status == .pass)
        #expect(check.evidence["variant"] == "desktop")
        #expect(check.evidence["second_copy"] == "present")
        #expect(check.evidence["additional_variants"] == "com.apple.mobilelogic")
    }

    /// #1546: the server drives the running edition; the doctor named desktop instead.
    @Test("both installed and Creator Studio running or forced: Creator Studio is the targeted one")
    func bothFollowsTheTarget() {
        let check = SetupDoctor.logicInstallationCheck(
            logicApps: [Self.desktop, Self.creator], target: LogicProVariant.creatorStudio.bundleID)
        #expect(check.evidence["variant"] == "creator_studio")
        #expect(check.evidence["additional_variants"] == "com.apple.logic10")
        #expect(check.summary.hasPrefix("Logic Pro Creator Studio "))
        #expect(SetupDoctor.preferredLogicApp([Self.desktop], target: LogicProVariant.creatorStudio.bundleID) == Self.desktop)
    }

    @Test("a stem export's progress window is known by either edition's name")
    func progressWindowTitle() {
        #expect(AXLocalePolicy.progressWindowTitleMatches("Logic\u{00A0}Pro"))
        #expect(AXLocalePolicy.progressWindowTitleMatches("Logic Pro\u{00A0}Creator Studio"))
        #expect(!AXLocalePolicy.progressWindowTitleMatches("Logic Pro - Tracks"))
    }

    @Test("an unrelated app is never selected")
    func unrelatedAppIsNotPreferred() {
        #expect(SetupDoctor.preferredLogicApp([Self.app("/Applications/Not Logic.app", "com.example.other")]) == nil)
        #expect(SetupDoctor.preferredLogicApp([]) == nil)
    }

    @Test("Creator Studio is a ship variant, so its axes are in the required matrix")
    func creatorIsAShipVariant() {
        #expect(QualificationAxis.shipVariants == [.desktop, .creatorStudio])
        #expect(QualificationAxis.requiredCombinations.contains { $0.variant == .creatorStudio })
    }
}
