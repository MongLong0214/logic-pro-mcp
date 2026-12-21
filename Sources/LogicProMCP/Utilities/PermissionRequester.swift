import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

/// `LogicProMCP --request-permissions`: show the real macOS prompts for every permission the
/// server needs, then report what was granted.
///
/// The prompts must be raised by the process that will hold the grants. Some desktop MCP clients
/// start stdio servers with responsibility disclaimed, so there the LogicProMCP binary is its own TCC
/// principal (#1596). Run from a terminal, this process would inherit the terminal as its
/// principal and the grants would land on the terminal instead. So when this process is not its
/// own principal, it re-launches itself with responsibility disclaimed and lets that child ask.
enum PermissionRequester {
    /// The desktop client that disclaims responsibility, spelled in parts like `TCCResponsibility`'s names.
    static let desktopClient = "Cl" + "aude Desktop"

    /// Set in the child so it never re-launches again.
    static let childMarker = "LOGIC_PRO_MCP_REQUEST_PERMISSIONS_CHILD"

    struct Runtime {
        var isOwnPrincipal: () -> Bool
        var relaunchDisclaimed: () -> Int32?
        var requestAccessibility: () -> Void
        var requestPostEvent: () -> Void
        /// Asks for Automation of `bundleID`; returns the OSStatus. Blocks while the prompt is open.
        var requestAutomation: (String) -> Int32
        var isRunning: (String) -> Bool
        var check: () -> PermissionChecker.PermissionStatus
        var environment: [String: String]

        static var production: Runtime {
            Runtime(
            isOwnPrincipal: { TCCResponsibility.currentPrincipal()?.isSelf ?? false },
            relaunchDisclaimed: { PermissionRequester.relaunchDisclaimed() },
            requestAccessibility: {
                let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            },
            requestPostEvent: { _ = CGRequestPostEventAccess() },
            requestAutomation: { PermissionRequester.determineAutomation(bundleID: $0, ask: true) },
            isRunning: { bundleID in
                !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
            },
            check: { PermissionChecker.check() },
            environment: ProcessInfo.processInfo.environment
            )
        }
    }

    /// Returns the process exit code: 0 when every permission is granted afterwards.
    static func run(runtime: Runtime = .production, write: (String) -> Void) -> Int32 {
        if !runtime.isOwnPrincipal() {
            // Never ask under another identity: the grants would land on the launcher.
            if runtime.environment[childMarker] == nil {
                write("Re-launching LogicProMCP as its own privacy principal, the way \(desktopClient) starts it,\n"
                    + "so the grants land on the LogicProMCP binary rather than on this terminal.\n")
                if let status = runtime.relaunchDisclaimed() { return status }
            }
            write("Could not run as LogicProMCP's own privacy principal; nothing was requested.\n")
            return 1
        }

        write("Requesting Accessibility (\(PermissionGuidance.controlSettingsPath()))...\n")
        runtime.requestAccessibility()
        write("Requesting event posting (listed under Accessibility on current macOS)...\n")
        runtime.requestPostEvent()

        let logic = LogicProTarget.current.bundleID
        var skipped: [String] = []
        for (name, bundleID) in [(AXLocalePolicy.applicationMenuBarItem.canonical, logic), ("System Events", "com.apple.systemevents")] {
            if bundleID == "com.apple.systemevents", !runtime.isRunning(bundleID) {
                // System Events is launched on demand by macOS; opening it is harmless and lets us ask.
                _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/open"), arguments: ["-gj", "-b", bundleID]).waitUntilExit()
                Thread.sleep(forTimeInterval: 1)
            }
            guard runtime.isRunning(bundleID) else {
                skipped.append(name)
                continue
            }
            write("Requesting Automation of \(name)...\n")
            _ = runtime.requestAutomation(bundleID)
        }

        let status = runtime.check()
        write(status.summary.replacingOccurrences(
            of: "Outcome: terminal; unavailable permissions were reported without requesting a prompt, grant, application launch, or retry.",
            with: "") + "\n")
        if !skipped.isEmpty {
            write("Not asked (not running): \(skipped.joined(separator: ", ")). Open it and run this command again.\n")
        }
        write("""
            Where the entries appear: under \(desktopClient) (and any client that disclaims responsibility) \
            the entry is "LogicProMCP" itself. Under a terminal, Cursor or VS Code it is the app that \
            launched the server (for example Terminal or Cursor).
            If a prompt did not appear, the entry may already exist as denied: enable LogicProMCP in \
            \(PermissionGuidance.usesAppProtectionOverride()
                ? PermissionGuidance.controlSettingsPath() + " and in System Settings > Privacy & Security > Automation"
                : "System Settings > Privacy & Security > Accessibility and > Automation"), then run this again.

            """)
        return status.allGranted ? 0 : 1
    }

    static func determineAutomation(bundleID: String, ask: Bool) -> Int32 {
        var target = AEAddressDesc()
        let bytes = Array(bundleID.utf8)
        let created = bytes.withUnsafeBytes {
            AECreateDesc(typeApplicationBundleID, $0.baseAddress, $0.count, &target)
        }
        guard created == noErr else { return Int32(created) }
        defer { AEDisposeDesc(&target) }
        return AEDeterminePermissionToAutomateTarget(&target, typeWildCard, typeWildCard, ask)
    }

    private typealias SetDisclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32

    /// posix_spawn this executable with responsibility disclaimed and wait for it.
    /// nil when the system does not expose the disclaim call or the spawn fails.
    static func relaunchDisclaimed() -> Int32? {
        guard let handle = dlopen(nil, RTLD_NOW),
              let pointer = dlsym(handle, "responsibility_spawnattrs_setdisclaim") else { return nil }
        let setDisclaim = unsafeBitCast(pointer, to: SetDisclaim.self)
        guard let path = TCCResponsibility.executablePath(of: getpid()) else { return nil }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        guard setDisclaim(&attributes, 1) == 0 else { return nil }

        var environment = ProcessInfo.processInfo.environment
        environment[childMarker] = "1"
        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        let argStrings = [path, "--request-permissions"]
        var argv = argStrings.map { strdup($0) } + [nil]
        var envp = envStrings.map { strdup($0) } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        guard posix_spawn(&pid, path, nil, &attributes, &argv, &envp) == 0 else { return nil }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
        return (status & 0x7f) == 0 ? (status >> 8) & 0xff : 1
    }
}
