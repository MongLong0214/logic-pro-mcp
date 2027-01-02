import Foundation
import MCP
import Testing
@testable import LogicProMCP

@Test func doctorDispatcherSelectsReport() async {
    let snapshot = DoctorSnapshot(screen: "Fixture diagnosis.")
    let report = SetupDoctor.deadlineReport(snapshot)
    let router = ChannelRouter()
    let cache = StateCache()
    let summary = await SystemDispatcher.handle(command: "doctor", params: [:], router: router,
                                                cache: cache, doctor: { report })
    let detail = await SystemDispatcher.handle(command: "doctor", params: ["report": .bool(true)],
                                               router: router, cache: cache, doctor: { report })
    #expect(sharedToolText(summary) == snapshot.screen)
    #expect(sharedToolText(detail) == snapshot.markdown)
}

@Test func doctorIdleServerReplay() {
    let fd = "f4\0n/lock\0\n"
    let output = "p1\0\n" + fd + "p2\0\nf3\0lR\0n/lock\0\np3\0\n" + fd + fd + "p4\0\nf5\0n/other\0\n"
    let idle = DoctorSnapshot.idleServers([1, 2, 3, 4], path: "/lock", output: output)
    #expect(idle == [1])
    var snapshot = DoctorSnapshot(principal: "Terminal", copies: [
        .init(current: false, version: "unknown", installed: "unknown", missing: true,
              starter: "Codex", principal: "Codex", midiOwner: false, idle: idle.contains(1))
    ], readable: ["Playback"])
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.cause == "read")
    snapshot.copies[0].idle = false
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.cause == "stale")
}

@Test func doctorClientIdentity() {
    let session = DoctorClient.Session()
    session.record(.init(name: "codex-mcp-client", version: "1.2.3"))
    session.record(.init(name: "Cursor", version: "4.5"))
    #expect(session.value.name == "Codex")
    #expect(session.value.version == "1.2.3")
    #expect(DoctorClient(name: "/secret").name == "unknown")
    #expect(DoctorClient.number("1.2\nsecret") == "unknown")
}

@Test func doctorRunningVersionNeedsEvidence() {
    func copy(_ version: String) -> DoctorSnapshot.Copy {
        .init(current: false, version: version, installed: "3.19.0", missing: false,
              starter: "unknown", principal: "unknown", midiOwner: false)
    }
    #expect(copy("3.18.0").older)
    #expect(!copy("unknown").older)
    #expect(copy("3.20.0").older) // Newer than its path, still older than this doctor.
    #expect(!copy(ServerConfig.serverVersion).older)
}

@Test func doctorPrincipalDrivesGuidance() {
    var snapshot = DoctorSnapshot(client: .init(name: "Codex"), principal: "Terminal", os: "27.3.1",
                                  permissions: ["Accessibility": "not_granted", "PostEvent": "not_granted"])
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.screen.contains("Check Terminal"))
    #expect(snapshot.screen.contains("Protection Override"))
    #expect(!snapshot.screen.contains("typing"))
}

@Test func doctorReportRejectsRawClientFields() throws {
    var snapshot = DoctorSnapshot(client: .init(name: "/secret", version: "3.19.secret"))
    snapshot.diagnose([], intended: nil)
    let decoded = try #require(snapshot.markdown.removingPercentEncoding)
    #expect(!decoded.contains("secret"))
}

@Test func doctorSlowAndSilentReads() {
    func measure(_ times: [Int], success: Bool) -> DoctorReads.Reading {
        var now = 0
        var i = 0
        return DoctorReads.application(now: { now }) {
            now += times[i]
            i += 1
            return success && i == times.count ? .success : .cannotComplete
        }
    }
    #expect(measure([2500, 2500], success: false).outcome == .silent)
    #expect(measure([200, 2500], success: false).outcome == .unknown)
    #expect(measure([2500, 50], success: true).outcome == .readable)
    #expect(measure([1400], success: true).description.contains("slowly"))
}

@Test func doctorClientFiles() {
    let binary = "/opt/homebrew/bin/LogicProMCP"
    for file in DoctorRegistrations.files {
        let sample = file.name == "Codex"
            ? "[mcp_servers.\"logic-pro-mcp\"]\ncommand = '\(binary)' # user\nargs = []"
            : #"{"\#(file.key)":{"music":{"command":"\#(binary)","args":[]}}}"#
        #expect(DoctorRegistrations.commands(Data(sample.utf8), key: file.key) == [binary])
    }
    #expect(DoctorRegistrations.codex("[mcp_servers.logic-pro-mcp]\ncommand = \"LogicProMCP\"") == ["LogicProMCP"])
    #expect(DoctorRegistrations.codex("mcp_servers = { logic = {} }") == nil)
    #expect(DoctorRegistrations.codex("[mcp_servers.logic-pro-mcp]\ncommand = \"sh\"") == nil)
}

@Test func doctorWindowPrivacyAndLayout() {
    #expect(DoctorSnapshot.language("es-ES") == "es")
    #expect(DoctorSnapshot.layout("secret") == "other")
    var snapshot = DoctorSnapshot(observations: ["Frontmost": "Logic", "Keyboard window": "another app", "Overlap": "yes"])
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.cause == "cover")
    snapshot.observations["Frontmost"] = "another app"
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.cause != "cover")
}

@Test func doctorConditionsAreAdvisory() throws {
    let snapshot = DoctorSnapshot(client: .init(name: "Codex"), principal: "Codex", os: "27.3.1",
                                  logic: "99.0", variant: "creator_studio")
    #expect(snapshot.applicable.map(\.source) == ["#1546", "#1585", "#1967", "#2051"])
    #expect(DoctorSnapshot(logic: "12.4").applicable.map(\.source) == ["docs/SETUP.md"])
    let check = SetupDoctor.check(id: "logic.version_support", domain: "logic", status: .warn,
                                  summary: "", evidence: [:], remediationType: .docs)
    let supported = try #require(SetupDoctor.healthSnapshot(from: [check]).satisfied["logic.version_support"])
    #expect(supported)
}

@Test func doctorActionOnlyBeforeWrites() {
    for error in ["permission_denied", "post_event_denied", "activation_timed_out", "ax_unresponsive", "operation_timeout"] {
        let fields: [String: Any] = ["error": error, "state": "C", "write_attempted": false]
        #expect(HonestContract.jsonString(fields).contains("logic_system"))
        #expect(!HonestContract.jsonString(fields.merging(["write_attempted": true]) { _, new in new }).contains("diagnostic"))
    }
    #expect(!HonestContract.jsonString(["state": "C", "error": "operation_timeout"]).contains("diagnostic"))
    let own = HonestContract.encodeStateC(error: .operationTimeout, extras: ["operation": "logic_system.doctor", "write_attempted": false])
    #expect(!own.contains("diagnostic"))
    #expect(HonestContract.encodeStateC(error: .permissionDenied).contains("logic_system"))
}

@Test func doctorPreRecordUpgradeAndCurrentPeers() {
    typealias Copy = DoctorSnapshot.Copy
    #expect(Copy.changedAfterStart(startMicros: 100, changeMicros: 101))
    #expect(!Copy.changedAfterStart(startMicros: 100, changeMicros: 100))
    #expect(!Copy.changedAfterStart(startMicros: nil, changeMicros: 101))
    var copy = Copy(current: false, version: "unknown", installed: "3.18.0", missing: false,
                    starter: "Claude Desktop", principal: "LogicProMCP", midiOwner: true)
    var snapshot = DoctorSnapshot(client: .init(name: "Codex"), copies: [copy], readable: ["Playback"])
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.cause == "read")
    copy.cellar = true
    snapshot.copies = [copy]
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.cause == "stale")
    #expect(snapshot.screen.contains("3.18.0"))
    #expect(snapshot.screen.contains("MIDI"))
}

@Test func doctorPartialSurvivesSilence() throws {
    let client = DoctorClient(name: "Codex", version: "1.0")
    let peer = DoctorSnapshot.Copy(current: true, version: "3.23.2", installed: "3.23.2", missing: false,
                                   starter: "Codex", principal: "Codex", midiOwner: true)
    var ms = 0
    let silent = DoctorReads.application(now: { ms }) { ms += 2500; return .cannotComplete }
    let reads = DoctorReads(readings: ["Application": silent])
    reads.save(DoctorSnapshot(client: client, copies: [peer], permissions: ["Accessibility": "granted"]))
    let version = SetupDoctor.binaryVersionCheck()
    reads.record(version, profile: .core, client: .codex)
    let report = reads.timeoutReport(client: client, intended: nil)
    let result = try #require(report.snapshot)
    #expect(report.checks.contains(version))
    #expect(report.clientProfile == .codex)
    #expect(SetupDoctor.renderHuman(report).contains("Logic did not answer"))
    #expect(report.snapshot?.cause == "silence")
    #expect(result.cause == "silence")
    #expect(result.markdown.contains("Accessibility — granted"))
    #expect(result.markdown.contains("This server 3.23.2"))
    #expect(result.markdown.contains("5000 ms"))
}

/// The real lsof on a real file in the temporary folder, whose path goes through the link /var.
@Test func doctorFindsAnIdleServerByItsOpenFile() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("doctor-idle-\(UUID().uuidString).lock").path
    defer { try? FileManager.default.removeItem(atPath: path) }
    #expect(DoctorSnapshot.idleServers([getpid()], path: path).isEmpty)
    let use = LogicUseLock(path: path)
    #expect(DoctorSnapshot.idleServers([getpid()], path: path) == [getpid()])
    let active = try #require(use.activeReference())
    #expect(DoctorSnapshot.idleServers([getpid()], path: path).isEmpty)
    try active.close()
}

/// An upgrade that deletes the old version leaves a server whose file is gone; proc_pidpath no longer knows its path.
@Test func doctorSeesAServerWhoseFileWasDeleted() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("LogicProMCP")
    try FileManager.default.copyItem(atPath: "/bin/cat", toPath: file.path)
    let process = Process()
    process.executableURL = file
    process.standardInput = Pipe()
    try process.run()
    defer { process.terminate(); process.waitUntilExit() }
    let before = try #require(DoctorSnapshot.servers()[process.processIdentifier])
    #expect(before.path.hasSuffix("/LogicProMCP"))
    #expect(!before.deleted)
    try FileManager.default.removeItem(at: file)
    let after = try #require(DoctorSnapshot.servers()[process.processIdentifier])
    #expect((after.path as NSString).lastPathComponent == "LogicProMCP")
    #expect(after.deleted)
}

@Test func doctorProjectChooserIsNoProject() {
    var snapshot = DoctorSnapshot(client: .init(name: "Codex"))
    snapshot.apply(["Application": .init(outcome: .readable, ms: 0), "Windows": .init(outcome: .chooser, ms: 3)])
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.screen == "Codex · Server check\nLogic is open without a project.\nOpen one, then ask again.")
    #expect(snapshot.markdown.contains("- Windows — project chooser (3 ms)"))
    #expect(snapshot.notes == ["Logic answered in 1 ms."])
}

@Test func doctorPostEventReasonReplay() {
    let log = """
    AUTHREQ msgID=12.1, service=kTCCServicePostEvent,
    AUTHREQ msgID=12.1, subject=com.openai.codex,
    AUTHREQ msgID=12.10, authValue=0, authReason=2
    AUTHREQ msgID=12.1, authValue=0, authReason=6
    """
    var snapshot = DoctorSnapshot(client: .init(name: "Codex"), principal: "Codex",
                                  permissions: ["Accessibility": "granted", "PostEvent": "not_granted"])
    snapshot.recordPostEvent(log.replacingOccurrences(of: "com.openai.codex", with: "/Users/private/Other"))
    #expect(snapshot.observations.isEmpty)
    snapshot.recordPostEvent(log)
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.screen.contains("device management profile"))
    #expect(snapshot.markdown.contains("subject=Codex, authValue=0, authReason=6"))
}

@Test func doctorClientConsentReplay() async {
    var before = PermissionChecker.PermissionStatus(accessibility: true, automationLogicPro: false)
    let refused = PermissionChecker.requesting(before, logic: "logic") { _ in Issue.record("Unexpected prompt"); return nil }
    #expect(!refused.automationLogicPro)
    before.logicProIsRunning = true
    before.logicNeedsConsent = true
    before.eventsNeedConsent = true
    let pending = PermissionChecker.requesting(before, logic: "logic") { target in
        #expect(target == "logic")
        return nil
    }
    #expect(pending.summary.contains("Answer the macOS question"))
    let response = await SystemDispatcher.handle(command: "permissions", params: ["request": .bool(true)],
                                                 router: ChannelRouter(), cache: StateCache(),
                                                 requestAutomation: { pending })
    #expect(sharedToolText(response) == pending.summary)
    let allowed = PermissionChecker.requesting(before, logic: "logic") { _ in 0 }
    #expect(allowed.automationLogicPro && allowed.automationSystemEvents)
    var snapshot = DoctorSnapshot(client: .init(name: "Codex"), permissions: ["Automation Logic": "not_asked"])
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.screen.contains("logic_system permissions {request: true}"))
}

@Test func doctorAutomationAndTerminalScope() {
    var snapshot = DoctorSnapshot(principal: "Terminal", permissions: ["Automation Logic": "not_asked"],
                                  observations: ["Claude Desktop": "executable"])
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.cause == "view")
    #expect(!snapshot.screen.contains("request-permissions"))
    snapshot.observations["Claude Code"] = "executable"
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.screen.contains("request-permissions"))
    snapshot.permissions["Automation Logic"] = "not_granted"
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.screen.contains("Privacy & Security > Automation"))
    #expect(!snapshot.screen.contains("request-permissions"))
    snapshot.permissions = ["Automation System Events": "not_verifiable"]
    snapshot.readable = ["Playback"]
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.cause == "read")
    #expect(!snapshot.screen.contains("setup is fine"))

    var live = DoctorSnapshot(client: .init(name: nil), principal: "Terminal",
                              permissions: ["Accessibility": "granted", "Automation Logic": "granted",
                                            "Automation System Events": "granted", "PostEvent": "granted"],
                              observations: ["Frontmost": "Logic", "Keyboard window": "Logic", "Secure keyboard entry": "off",
                                             "Text focus": "no", "Typing": "ASCII capable"])
    live.apply(["Application": .init(outcome: .readable, ms: 1), "Windows": .init(outcome: .readable, ms: 0),
                "Playback": .init(outcome: .readable, ms: 135), "Track headers": .init(outcome: .readable, ms: 185)])
    live.diagnose([], intended: nil)
    #expect(live.screen == """
        Server check
        Logic answered in 1 ms.
        The setup is fine: permissions, keyboard and Logic all answered.
        """)
    #expect(live.markdown.contains("Client not named, responsible app Terminal"))
    #expect(live.markdown.contains("Readable now — Windows, Playback, Track headers."))
    live.observations.removeValue(forKey: "Keyboard window")
    live.diagnose([], intended: nil)
    #expect(!live.screen.contains("setup is fine"))
}

/// #2048, 1 January (macOS 27.3.1, Terminal): Logic shows its project, Accessibility reads "granted",
/// PostEvent "not granted", and the read every control waits for gets no answer.
private func accessCase(_ reads: [String: DoctorReads.Reading], postEvent: String = "not_granted",
                        window: SetupDoctor.CheckStatus? = .pass, os: String = "27.3.1") -> DoctorSnapshot {
    var snapshot = DoctorSnapshot(client: .init(name: nil), principal: "Terminal", os: os, permissions: [
        "Accessibility": "granted", "Automation Logic": "granted", "Automation System Events": "granted", "PostEvent": postEvent])
    snapshot.apply(reads)
    let checks = window.map { [SetupDoctor.check(id: "logic.application_state", domain: "logic", status: $0,
                                                 summary: "", evidence: ["running": "true"], remediationType: .none)] }
    snapshot.diagnose(checks ?? [], intended: nil)
    return snapshot
}

@Test func doctorGrantedAccessThatGetsNoAnswer() {
    var tick = 0
    let refused = DoctorReads.application(now: { tick += 1; return tick }) { .apiDisabled }
    var ms = 0
    let fast = DoctorReads.application(now: { ms }) { ms += 2; return .cannotComplete }
    let app = DoctorReads.Reading(outcome: .readable, ms: 3)
    let cases: [(String, [String: DoctorReads.Reading])] = [
        ("- Application — refused, AXError -25211 (2 ms)", ["Application": refused]),
        ("- Application — unknown, AXError -25204 (4 ms)", ["Application": fast]),
        ("- Windows — refused, AXError -25211 (2 ms)", ["Application": app, "Windows": .failed(.apiDisabled, ms: 2)]),
        ("- Windows — unknown (2 ms)", ["Application": app, "Windows": .init(outcome: .unknown, ms: 2)]),
    ]
    for (evidence, reads) in cases {
        let snapshot = accessCase(reads)
        #expect(snapshot.cause == "access", "\(evidence) — \(snapshot.screen)")
        #expect(snapshot.screen.hasPrefix(
            "Server check\nmacOS lists access to Logic’s controls as allowed, but Terminal gets no answer from them.\n"))
        // 27.3.1, 1 January 06:24 UTC: Logic Pro set to Always for Terminal, Terminal reopened, and the reads answered.
        let settings = PermissionGuidance.controlSettingsPath(.init(majorVersion: 27, minorVersion: 3, patchVersion: 0))
        #expect(snapshot.screen.hasSuffix(
            "\nIn \(settings), set Logic Pro to Always for Terminal. Quit and reopen Terminal, then check again."))
        #expect(accessCase(reads, os: "27.2.0").screen.hasSuffix(
            "\nCheck Terminal in System Settings > Privacy & Security > Accessibility. Quit and reopen Terminal, then check again."))
        #expect(!snapshot.screen.contains("can control"))
        #expect(!snapshot.screen.contains("refuse"))
        #expect(snapshot.screen.split(separator: "\n").count <= 12)
        #expect(snapshot.markdown.contains(evidence))
        #expect(snapshot.markdown.contains("- Control reads — no answer"))
    }
    // Nothing shows a visible project window: no access verdict.
    #expect(accessCase(cases[0].1, window: nil).cause != "access")
    #expect(accessCase(cases[0].1, window: .fail).cause == "window")
}

@Test func doctorSilenceAndTimeoutAreNotTheAccess() {
    var ms = 0
    let silent = DoctorReads.application(now: { ms }) { ms += 2500; return .cannotComplete }
    let quiet = accessCase(["Application": silent])
    #expect(quiet.cause == "silence")
    #expect(quiet.observations["Control reads"] == nil)
    #expect(quiet.markdown.contains("- Application — silent, AXError -25204 (5000 ms)"))
    // One of the two answers was slow: no refusal is claimed.
    var step = 0
    let slow = DoctorReads.application(now: { ms }) { step += 1; ms += step == 1 ? 2500 : 5; return .cannotComplete }
    #expect(slow.outcome == .unknown)
    let partly = accessCase(["Application": slow], postEvent: "granted")
    #expect(partly.cause != "access")
    #expect(partly.observations["Control reads"] == nil)
    // Logic answered after 8 s, and the window list ran into the deadline.
    let late = ["Application": DoctorReads.Reading(outcome: .readable, ms: 8000), "Windows": .init(outcome: .timeout, ms: 300)]
    let timeout = accessCase(late, postEvent: "granted")
    #expect(timeout.cause == "timeout")
    #expect(timeout.observations["Control reads"] == nil)
    // PostEvent refused, and no control was read: nothing shows that the app can control Logic.
    let keys = accessCase(late)
    #expect(keys.cause == "PostEvent")
    #expect(keys.screen.contains("\nmacOS refuses its key presses."))
    #expect(!keys.screen.contains("can control"))
}

/// #2048: the reads on the tester's Mac took 8.4 s. From macOS 27.3 silence names the setting after the wait.
@Test func doctorSilenceNamesTheSettingFromMacOS27_3() {
    var ms = 0
    let silent = DoctorReads.application(now: { ms }) { ms += 2500; return .cannotComplete }
    let recent = accessCase(["Application": silent])
    #expect(recent.cause == "silence")
    #expect(recent.screen == """
        Server check
        Logic did not answer two requests.
        Wait for Logic to finish loading, then run this check again. \
        If it happens again, check Logic Pro under System & App Protection Override for Terminal.
        """)
    let older = accessCase(["Application": silent], os: "27.2.0")
    #expect(older.screen == "Server check\nLogic did not answer two requests.\nWait for Logic to finish loading, then run this check again.")
    var denied = recent
    denied.permissions["Accessibility"] = "not_granted"
    denied.diagnose([], intended: nil)
    #expect(denied.screen.hasSuffix("\nWait for Logic to finish loading, then run this check again."))
}

/// Keys go to the front app. Live 03-S-access-2052: Finder in front with no window of its own, Logic's window on top.
@Test func doctorFrontAppWithoutAWindowIsNoAllClear() {
    var snapshot = DoctorSnapshot(client: .init(name: nil), principal: "Terminal", permissions: [
        "Accessibility": "granted", "Automation Logic": "granted", "Automation System Events": "granted", "PostEvent": "granted"],
        observations: ["Frontmost": "another app", "Keyboard window": "Logic", "Secure keyboard entry": "off",
                       "Text focus": "no", "Typing": "ASCII capable"])
    snapshot.apply(["Application": .init(outcome: .readable, ms: 1), "Windows": .init(outcome: .readable, ms: 4),
                    "Playback": .init(outcome: .readable, ms: 87), "Track headers": .init(outcome: .readable, ms: 113)])
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.cause == "read")
    #expect(snapshot.screen == "Server check\nLogic answered in 1 ms.\nAnother app has the keyboard. The report shows which controls I could read.")
    snapshot.observations["Frontmost"] = "Logic"
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.screen.hasSuffix("\nThe setup is fine: permissions, keyboard and Logic all answered."))
    snapshot.observations["Frontmost"] = "unknown"
    snapshot.diagnose([], intended: nil)
    #expect(!snapshot.screen.contains("setup is fine"))
    // Only a window seen over Logic's project window covers it.
    snapshot.observations.merge(["Frontmost": "another app", "Keyboard window": "another app", "Overlap": "yes"]) { $1 }
    snapshot.diagnose([], intended: nil)
    #expect(snapshot.screen.hasSuffix("\nAnother app’s window covers Logic. The report shows which controls I could read."))
}

@Test func doctorPostEventWithWorkingReadsAndLogicWithoutProject() {
    let app = DoctorReads.Reading(outcome: .readable, ms: 3)
    let working = accessCase(["Application": app, "Windows": .init(outcome: .readable, ms: 4),
                              "Playback": .init(outcome: .readable, ms: 90), "Track headers": .init(outcome: .readable, ms: 120)])
    #expect(working.cause == "PostEvent")
    #expect(working.screen.contains("\nTerminal can control Logic, but macOS refuses its key presses."))
    #expect(working.observations["Control reads"] == nil)
    for outcome in [DoctorReads.Outcome.absent, .chooser] {
        let empty = accessCase(["Application": app, "Windows": .init(outcome: outcome, ms: 2)])
        #expect(empty.cause == "no-project")
        #expect(empty.observations["Control reads"] == nil)
    }
}

/// #2048: `health` keeps "granted", and says when its own read of Logic's application got no answer. No new read.
@Test func healthMarksGrantedAccessThatGotNoAnswer() async throws {
    let observation = SystemDispatcher.LogicHealthObservation(
        running: false, version: "unknown", bundleID: ServerConfig.logicProBundleID, variant: .desktop,
        uiLocale: "unknown", processMetadataResolved: true, variants: [])
    func answered(granted: Bool, _ health: ChannelHealth) async throws -> (String?, Any?) {
        let router = ChannelRouter()
        await router.register(MockChannel(id: .accessibility, healthOverride: health))
        let response = await SystemDispatcher.handle(
            command: "health", params: [:], router: router, cache: StateCache(),
            healthPermissions: { PermissionChecker.PermissionStatus(accessibility: granted, automationLogicPro: true) },
            logicHealthObservation: { observation }, projectChooserVisible: { false })
        let body = try #require(try sharedParseJSON(sharedToolText(response)) as? [String: Any])
        let permissions = try #require(body["permissions"] as? [String: Any])
        return (permissions["accessibility_status"] as? String, permissions["accessibility_answered"])
    }
    let (status, value) = try await answered(granted: true, .unavailable(AccessibilityChannel.roleUnanswered))
    #expect(status == "granted")
    let unanswered = try #require(value as? Bool)
    #expect(!unanswered)
    let healthy = try await answered(granted: true, .healthy(detail: "AX connected to Logic Pro")).1
    #expect(healthy == nil)
    let untrusted = try await answered(granted: false, .unavailable(AccessibilityChannel.roleUnanswered)).1
    #expect(untrusted == nil)
}

@Test func doctorIssueFormPreservesPlusAndFitsReport() throws {
    let snapshot = DoctorSnapshot(observations: ["Record arm": "Control+R",
                                                  "Layout": String(repeating: "a", count: 2200)])
    let line = try #require(snapshot.markdown.split(separator: "\n").last)
    #expect(line.contains("Control%2BR"))
    #expect(line.utf8.count <= 6000)
    #expect(line.contains("doctor_report="))
}

@Test func doctorDeadlineDoesNotWaitForUnansweredWork() async {
    let job = DoctorJob<Int>()
    let answer = await job.run(seconds: 9, alarm: { seconds, fire in
        #expect(seconds < 10)
        fire() // virtual time reaches the deadline before any OS answer
    }) { 42 }
    #expect(answer == nil)
}

@Test func doctorLinkAndSnapshotExcludePrivateCheckEvidence() throws {
    let secret = "SECRET-not-for-export"
    let check = SetupDoctor.check(id: "logic.blocking_dialog", domain: "logic", status: .fail,
                                  summary: secret, evidence: ["dialog_title": secret, "track": secret,
                                  "path": "/Users/\(secret)/project.logicx", "server": secret, "buttons": secret],
                                  remediationType: .none)
    var snapshot = DoctorSnapshot(client: .init(name: secret, version: "1.0+\(secret)"))
    snapshot.diagnose([check], intended: secret)
    let text = snapshot.markdown
    let address = try #require(text.split(separator: "\n").last)
    let decoded = try #require(String(address).removingPercentEncoding)
    #expect(!text.contains(secret))
    #expect(!decoded.contains(secret))
    #expect(!decoded.contains("/Users/"))
    #expect(decoded.contains("Blocking dialog"))
}
