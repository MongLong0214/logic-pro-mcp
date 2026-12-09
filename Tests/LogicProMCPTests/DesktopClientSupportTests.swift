import Foundation
import Testing
@testable import LogicProMCP

/// Desktop-client support (2026-12-08): `--request-permissions` and the `.mcpb` registration.
@Suite struct DesktopClientSupportTests {
    final class Calls: @unchecked Sendable {
        var log: [String] = []
        var output = ""
    }

    func runtime(
        ownPrincipal: Bool,
        running: Set<String>,
        relaunch: Int32? = 0,
        granted: Bool = true,
        environment: [String: String] = [:],
        calls: Calls
    ) -> PermissionRequester.Runtime {
        PermissionRequester.Runtime(
            isOwnPrincipal: { ownPrincipal },
            relaunchDisclaimed: { calls.log.append("relaunch"); return relaunch },
            requestAccessibility: { calls.log.append("ax") },
            requestPostEvent: { calls.log.append("postEvent") },
            requestAutomation: { calls.log.append("ae:\($0)"); return 0 },
            isRunning: { running.contains($0) },
            check: {
                PermissionChecker.PermissionStatus(
                    accessibility: granted, automationLogicPro: granted,
                    systemEventsAutomation: granted ? .granted : .notGranted, postEventAccess: granted)
            },
            environment: environment
        )
    }

    @Test func aProcessThatIsNotItsOwnPrincipalHandsTheRequestToADisclaimedChild() {
        let calls = Calls()
        let status = PermissionRequester.run(
            runtime: runtime(ownPrincipal: false, running: [], relaunch: 7, calls: calls),
            write: { calls.output += $0 })
        #expect(status == 7)
        #expect(calls.log == ["relaunch"])
    }

    @Test func theChildAsksForEveryPermissionOfEveryRunningTarget() {
        let calls = Calls()
        let logic = LogicProTarget.current.bundleID
        let status = PermissionRequester.run(
            runtime: runtime(ownPrincipal: true, running: [logic, "com.apple.systemevents"],
                             environment: [PermissionRequester.childMarker: "1"], calls: calls),
            write: { calls.output += $0 })
        #expect(status == 0)
        #expect(calls.log == ["ax", "postEvent", "ae:\(logic)", "ae:com.apple.systemevents"])
        #expect(calls.output.contains("the entry is \"LogicProMCP\" itself"))
    }

    @Test func nothingIsRequestedUnderAnotherIdentity() {
        for (marker, relaunch) in [([PermissionRequester.childMarker: "1"], Int32?.some(0)), ([:], nil)] {
            let calls = Calls()
            let status = PermissionRequester.run(
                runtime: runtime(ownPrincipal: false, running: [LogicProTarget.current.bundleID],
                                 relaunch: relaunch, environment: marker, calls: calls),
                write: { calls.output += $0 })
            #expect(status == 1)
            #expect(calls.log.allSatisfy { $0 == "relaunch" })
        }
    }

    @Test func aTargetThatIsNotRunningIsReportedNotAskedAndTheExitIsNonZero() {
        let calls = Calls()
        let status = PermissionRequester.run(
            runtime: runtime(ownPrincipal: true, running: ["com.apple.systemevents"], granted: false, calls: calls),
            write: { calls.output += $0 })
        #expect(status == 1)
        #expect(!calls.log.contains("relaunch"))
        #expect(!calls.log.contains("ae:\(LogicProTarget.current.bundleID)"))
        #expect(calls.output.contains("Not asked (not running): Logic Pro."))
    }

    @Test func theFlagIsRoutedAndDocumentedInUsage() {
        #expect(MainEntrypoint.usageText.contains("--request-permissions"))
    }

    @Test func anInstalledBundleIsADesktopRegistrationEvenWithoutAConfigEntry() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(SetupDoctor.bundledDesktopRegistrationCheck(extensionsURL: root) == nil)

        let server = root.appendingPathComponent("local.mcpb.monglong0214.logic-pro-mcp/server")
        try FileManager.default.createDirectory(at: server, withIntermediateDirectories: true)
        let binary = server.appendingPathComponent("LogicProMCP")
        try Data("#!/bin/sh\n".utf8).write(to: binary)
        #expect(SetupDoctor.bundledDesktopRegistrationCheck(extensionsURL: root) == nil)  // not executable
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let check = try #require(SetupDoctor.bundledDesktopRegistrationCheck(extensionsURL: root))
        #expect(check.status == .pass)
        #expect(check.id.hasSuffix("_desktop_registration"))
    }
}
