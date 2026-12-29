import AppKit
import Darwin
import Foundation

/// Utilities for finding and interacting with the Logic Pro process.
enum ProcessUtils {
    struct Runtime: Sendable {
        let logicProPID: @Sendable () -> pid_t?
        let fallbackLogicProPID: @Sendable () -> pid_t?
        let logicProRunning: @Sendable () -> Bool
        let activateLogicPro: @Sendable () -> Bool
        let logicIsFrontmost: @Sendable () -> Bool
        let logicProBundleURL: @Sendable () -> URL?

        static let production = Runtime(
            logicProPID: { ProcessUtils.recentLogicProPID() },
            fallbackLogicProPID: {
                // #1683: in-process checks only. The old last step ran `osascript` against
                // System Events, which every caller hit whenever Logic was closed (the idle
                // poll every 3 s) and which leaked a WindowServer port per run on macOS 27.2.
                ProcessUtils.logicProPIDViaVisibleWindow()
                    ?? ProcessUtils.logicProPIDViaProcessList()
            },
            logicProRunning: {
                ProcessUtils.logicProApp() != nil
                    || ProcessUtils.logicProPIDViaVisibleWindow() != nil
                    || ProcessUtils.logicProPIDViaProcessList() != nil
            },
            activateLogicPro: {
                AXHelpers.trace("activate Logic")
                guard let app = ProcessUtils.logicProApp() else {
                    return ProcessUtils.activateLogicProViaAppleScript()
                }
                return ProcessUtils.activateLogicProWithFallback(
                    appKitActivate: {
                        ProcessUtils.runAppKit {
                            app.activate()
                        }
                    },
                    appleScriptActivate: {
                        ProcessUtils.activateLogicProViaAppleScript()
                    }
                )
            },
            logicIsFrontmost: { ProcessUtils.logicOwnsTheKeyboard() },
            logicProBundleURL: {
                // RB-2 (v3.4.0): same rationale as `logicProApp()` — both
                // `NSRunningApplication.bundleURL` and
                // `NSWorkspace.urlForApplication(withBundleIdentifier:)` are
                // launch-services queries with no runloop dependency, so the
                // prior `runAppKit` guard forced a false-nil under stdio.
                LogicProTarget.installedBundleURL()
            }
        )
    }

    struct ProcessMetrics: Sendable {
        let memoryMB: Double
        let cpuPercent: Double
        let uptimeSec: Int
        let cpuPercentStatus: String
        let cpuPercentUnits: String
        let cpuSampleWindowSec: Double
    }

    private struct TimedPIDCache {
        let value: pid_t?
        let expiresAt: Date
    }

    private static let processStartDate = Date()
    private static let minimumCPUSampleUptimeSec: TimeInterval = 1.0
    private static let subprocessTimeout: TimeInterval = 1.0
    private static let pidCacheTTL: TimeInterval = 0.5
    /// One session inspection asks some thousand times which process Logic is, and the application registry
    /// takes about a millisecond each time (12-28: 3 of 32 s). An answer holds for a quarter of a second while that
    /// process lives.
    private static let recentPIDLock = NSLock()
    nonisolated(unsafe) private static var recentPID: (value: pid_t, until: ContinuousClock.Instant)?
    static func recentLogicProPID() -> pid_t? {
        let now = ContinuousClock.now
        if let held = recentPIDLock.withLock({ recentPID }), held.until > now, pidIsAlive(held.value) { return held.value }
        let pid = logicProApp()?.processIdentifier
        recentPIDLock.withLock { recentPID = pid.map { ($0, now + .milliseconds(250)) } }
        return pid
    }

    private static let pidCacheLock = NSLock()
    nonisolated(unsafe) private static var pidProcessListCache: TimedPIDCache?

    static func runAppKit<T>(_ body: () -> T) -> T? {
        if Thread.isMainThread {
            return body()
        }
        // In a CLI process without an AppKit runloop, DispatchQueue.main.sync
        // would deadlock indefinitely. Guard against this by checking whether
        // the main runloop is actually servicing events.
        guard CFRunLoopIsWaiting(CFRunLoopGetMain()) || Thread.isMainThread else {
            return nil
        }
        return DispatchQueue.main.sync(execute: body)
    }

    static func activateLogicProWithFallback(
        appKitActivate: () -> Bool?,
        appleScriptActivate: () -> Bool
    ) -> Bool {
        let appKitActivated = appKitActivate() == true
        return appleScriptActivate() || appKitActivated
    }

    private static func activateLogicProViaAppleScript() -> Bool {
        let logicProAppleScript = LogicProTarget.current.appleScriptTarget()
        let script = """
        \(logicProAppleScript.activateByBundleID)
        try
            tell application "System Events"
                tell \(logicProAppleScript.systemEventsProcessTarget) to set frontmost to true
            end tell
        end try
        return "ok"
        """
        return runAppleScript(script) != nil
    }

    /// RB-2 (2026-05-08 enterprise review) closed in v3.4.0: pre-fix this
    /// wrapped the call in `runAppKit` "to be safe," which forced a nil
    /// return whenever the server ran as an MCP-client stdio subprocess
    /// (no AppKit runloop). The fallback chain (`/bin/ps` →
    /// `osascript System Events`) then took over, and in restricted
    /// launch contexts it sometimes failed too — producing the observed
    /// `logic_pro_running:false` while System Events on the same host
    /// could see Logic.
    ///
    /// `NSRunningApplication.runningApplications(withBundleIdentifier:)`
    /// is documented as thread-safe (it queries the launch services
    /// database; no runloop dependency). Calling it directly removes
    /// the false negative without losing safety.
    static func logicProApp() -> NSRunningApplication? {
        LogicProTarget.runningApplication()
    }

    static func bundleIDForPID(_ pid: pid_t) -> String? {
        if let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier { return id }
        // The launch services can have no answer about a running application for a moment: Logic was in front and held
        // the keyboard, and a write was refused because its bundle did not read (13.0.1, three runs). The kernel knows
        // the executable.
        var path = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return bundleID(ofExecutable: String(cString: path))
    }

    static func bundleID(ofExecutable path: String) -> String? {
        let bundle = URL(fileURLWithPath: path).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return bundle.pathExtension == "app" ? Bundle(url: bundle)?.bundleIdentifier : nil
    }

    /// Whether Logic currently owns the keyboard, asked of the window server rather than of
    /// `NSWorkspace`.
    ///
    /// `NSWorkspace.frontmostApplication` is served from a cache that a process only refreshes while
    /// it runs a run loop. The MCP server is long-lived and does not, so the value goes stale:
    /// measured here, after switching from Logic to Finder it kept answering "Logic Pro" for the
    /// rest of the process's life while the window server and System Events both said "Finder".
    /// A frontmost gate built on that reports `already_frontmost` for a backgrounded Logic — exactly
    /// the state it exists to refuse — so the question is put to the component that actually decides
    /// where keystrokes go.
    struct KeyboardOwnershipObservation: Sendable, Equatable {
        enum Reason: String, Sendable {
            case windowListUnavailable = "window_list_unavailable"
            case keyboardWindowAbsent = "keyboard_window_absent"
            case keyboardOwnerUnavailable = "keyboard_owner_unavailable"
            case keyboardBundleUnavailable = "keyboard_bundle_unavailable"
            case keyboardOwnerNotLogic = "keyboard_owner_not_logic"
            case focusedApplicationMismatch = "focused_application_mismatch"
            case logicOwnsKeyboard = "logic_owns_keyboard"
        }
        enum FocusRead: String, Sendable {
            case read, unavailable
            case notAttempted = "not_attempted"
        }
        let reason: Reason
        let keyboardOwnerPID: pid_t?
        let keyboardOwnerBundleID: String?
        let keyboardWindowLayer: Int?
        let focusedApplicationPID: pid_t?
        let focusRead: FocusRead
        var isReady: Bool { reason == .logicOwnsKeyboard }

        // Export only these structural facts. Sanitization never changes the ownership predicate.
        var diagnostic: [String: Any] {
            var result: [String: Any] = ["reason": reason.rawValue, "focus_read": focusRead.rawValue]
            if let pid = keyboardOwnerPID, pid > 0 { result["keyboard_owner_pid"] = Int(pid) }
            if let pid = focusedApplicationPID, pid > 0 { result["focused_application_pid"] = Int(pid) }
            if let layer = keyboardWindowLayer, layer == 0 || layer == LogicOnScreenWindows.modalPanelLevel {
                result["keyboard_window_layer"] = layer
            }
            if let bundle = Self.diagnosticBundleID(keyboardOwnerBundleID) {
                result["keyboard_owner_bundle_id"] = bundle
            }
            return result
        }

        static func diagnosticBundleID(_ value: String?) -> String? {
            guard let value, !value.isEmpty, value.utf8.count <= 255,
                  value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty }),
                  value.contains("."), !value.contains("sk-"), !value.contains("ghp_"),
                  value.utf8.allSatisfy({ byte in
                      (65...90).contains(byte) || (97...122).contains(byte)
                          || (48...57).contains(byte) || byte == 46 || byte == 45 || byte == 95
                  }) else { return nil }
            return value
        }
    }

    /// Logic is the application the focus is in. Enough for a menu item pressed through Accessibility: a system
    /// question over the screen takes the keyboard from Logic, and the Edit menu still acted (measured on 13.0).
    /// A keystroke needs `logicOwnsTheKeyboard`.
    static func logicIsTheFocusedApplication() -> Bool {
        _ = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)   // see `focusedApplicationPID`
        guard let pid = focusedApplicationPID(), let bundle = bundleIDForPID(pid) else { return false }
        return LogicProTarget.isLogicFrontmostBundleID(bundle)
    }

    static func logicOwnsTheKeyboard() -> Bool {
        let observed = keyboardOwnershipObservation()
        if !observed.isReady {
            Log.info("Logic keyboard ownership unavailable: \(observed.diagnostic)", subsystem: "process")
        }
        return observed.isReady
    }

    /// Preserve the existing predicate: first normal/modal owner, strict Logic bundle, and a
    /// readable focus must match. Unread focus remains permissive. No PID conversion is changed.
    static func logicOwnsTheKeyboard(
        windows: [[String: Any]], focusedApplicationPID: pid_t?, bundleIDForPID: (pid_t) -> String?
    ) -> Bool {
        keyboardOwnershipObservation(
            windows: windows, focusedApplicationPID: focusedApplicationPID, bundleIDForPID: bundleIDForPID
        ).isReady
    }

    static func keyboardOwnershipObservation() -> KeyboardOwnershipObservation {
        keyboardOwnershipObservation(
            windowList: {
                CGWindowListCopyWindowInfo(
                    [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
                ) as? [[String: Any]]
            },
            focusedPID: focusedApplicationPID,
            bundleIDForPID: bundleIDForPID
        )
    }

    /// Read the window server before AX focus, once each; AX focus may not answer before CG.
    /// The result is the observation used by the gate, never a second diagnostic sample.
    static func keyboardOwnershipObservation(
        windowList: () -> [[String: Any]]?, focusedPID: () -> pid_t?,
        bundleIDForPID: (pid_t) -> String?
    ) -> KeyboardOwnershipObservation {
        guard let windows = windowList() else {
            return KeyboardOwnershipObservation(
                reason: .windowListUnavailable, keyboardOwnerPID: nil, keyboardOwnerBundleID: nil,
                keyboardWindowLayer: nil, focusedApplicationPID: nil, focusRead: .notAttempted
            )
        }
        return keyboardOwnershipObservation(
            windows: windows, focusedApplicationPID: focusedPID(), bundleIDForPID: bundleIDForPID
        )
    }

    static func keyboardOwnershipObservation(
        windows: [[String: Any]], focusedApplicationPID: pid_t?, bundleIDForPID: (pid_t) -> String?
    ) -> KeyboardOwnershipObservation {
        let window = LogicOnScreenWindows.keyboardWindow(windows)
        let pid = pidValue(from: window?[kCGWindowOwnerPID as String])
        let bundle = pid.flatMap(bundleIDForPID)
        let layer = (window?[kCGWindowLayer as String] as? Int)
            ?? (window?[kCGWindowLayer as String] as? NSNumber)?.intValue
        let reason: KeyboardOwnershipObservation.Reason
        if window == nil { reason = .keyboardWindowAbsent }
        else if pid == nil { reason = .keyboardOwnerUnavailable }
        else if bundle == nil { reason = .keyboardBundleUnavailable }
        else if !LogicProTarget.isLogicFrontmostBundleID(bundle) { reason = .keyboardOwnerNotLogic }
        else if let focusedApplicationPID, focusedApplicationPID != pid {
            reason = .focusedApplicationMismatch
        } else { reason = .logicOwnsKeyboard }
        return KeyboardOwnershipObservation(
            reason: reason, keyboardOwnerPID: pid, keyboardOwnerBundleID: bundle,
            keyboardWindowLayer: layer, focusedApplicationPID: focusedApplicationPID,
            focusRead: focusedApplicationPID == nil ? .unavailable : .read
        )
    }

    /// The process the accessibility server names as the focused application, the one keystrokes
    /// at the HID tap go to; nil when it did not answer. Asked of the system-wide element, which
    /// reads it live: unlike `NSWorkspace.frontmostApplication` it needs no run loop to stay
    /// current. Measured 2026-10-02 against `lsappinfo front` across Logic active, Logic active
    /// under its own Go To Position dialog, and Finder active with and without a window of its
    /// own: the two named the same process every time.
    ///
    /// It answers only once the process has spoken to the window server: measured the same day
    /// from a fresh python3 holding the Accessibility grant, the read failed with -25204 (cannot
    /// complete) every time until the process called `CGWindowListCopyWindowInfo`, and succeeded
    /// from then on. Every caller reads the window list first, in the same expression or the line
    /// before. An unread answer is nil, never a pid, so a read that fails for this or any other
    /// reason leaves the window reading to answer alone.
    static func focusedApplicationPID() -> pid_t? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(
            AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString, &value
        ) == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        var pid: pid_t = 0
        // swiftlint:disable:next force_cast
        guard AXUIElementGetPid(value as! AXUIElement, &pid) == .success, pid > 0 else { return nil }
        return pid
    }

    static func isKnownLogicPID(_ pid: pid_t) -> Bool {
        isKnownLogicPID(pid, bundleID: bundleIDForPID)
    }

    static func isKnownLogicPID(_ pid: pid_t, bundleID: (pid_t) -> String?) -> Bool {
        guard let id = bundleID(pid) else { return true }
        return LogicProTarget.isKnownBundleID(id)
    }

    /// Live identity lookups used to rank parsed candidates. Injected so parsing is testable
    /// without depending on which processes happen to own those PIDs on the host.
    struct LiveIdentity: Sendable {
        var bundleID: @Sendable (pid_t) -> String?
        var frontmostPID: @Sendable () -> pid_t?

        static let production = LiveIdentity(
            bundleID: { ProcessUtils.bundleIDForPID($0) },
            frontmostPID: { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        )
    }

    static func preferredLogicPID(from candidates: [pid_t], identity: LiveIdentity = .production) -> pid_t? {
        guard !candidates.isEmpty else { return nil }
        let target = LogicProTarget.current
        if let match = candidates.first(where: { identity.bundleID($0) == target.bundleID }) {
            return match
        }
        if let frontmostID = identity.frontmostPID(),
           candidates.contains(frontmostID),
           isKnownLogicPID(frontmostID, bundleID: identity.bundleID) {
            return frontmostID
        }
        return candidates.first(where: { isKnownLogicPID($0, bundleID: identity.bundleID) })
    }

    /// Returns the PID of Logic Pro if running, nil otherwise.
    static func logicProPID() -> pid_t? {
        logicProPID(runtime: .production)
    }

    static func logicProPID(runtime: Runtime) -> pid_t? {
        runtime.logicProPID() ?? runtime.fallbackLogicProPID()
    }

    /// Whether Logic Pro is currently running.
    static var isLogicProRunning: Bool {
        isLogicProRunning(runtime: .production)
    }

    static func isLogicProRunning(runtime: Runtime) -> Bool {
        if runtime.logicProRunning() {
            return true
        }
        if runtime.logicProPID() != nil {
            return true
        }
        return runtime.fallbackLogicProPID() != nil
    }

    /// Check if Logic Pro has at least one visible on-screen window.
    /// Uses CGWindowListCopyWindowInfo (no extra permissions needed).
    static func hasVisibleWindow() -> Bool {
        guard let pid = logicProPID() else { return false }
        guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        return windowList.contains { info in
            guard let ownerPID = pidValue(from: info[kCGWindowOwnerPID as String]),
                  ownerPID == pid,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let width = (bounds["Width"] as? NSNumber)?.doubleValue,
                  let height = (bounds["Height"] as? NSNumber)?.doubleValue,
                  width > 0, height > 0 else {
                return false
            }
            return true
        }
    }

    /// Bring Logic Pro to front (used sparingly — most operations don't need focus).
    static func activateLogicPro() -> Bool {
        activateLogicPro(runtime: .production)
    }

    static func activateLogicPro(runtime: Runtime) -> Bool {
        runtime.activateLogicPro()
    }

    static func logicProVersion() -> String? {
        logicProVersion(runtime: .production)
    }

    struct LogicHostObservation: Encodable, Equatable, Sendable {
        var logicVersion: String? = nil
        var logicBuild: String? = nil

        var logicMajor: Int? {
            guard let logicVersion else { return nil }
            let parts = logicVersion.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
            return parts.first.flatMap { Int($0) }
        }

        enum CodingKeys: String, CodingKey {
            case logicVersion = "logic_version"
            case logicBuild = "logic_build"
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(logicVersion, forKey: .logicVersion)
            try container.encode(logicBuild, forKey: .logicBuild)
        }
    }

    /// Metadata from the observed process's bundle, never an installed-app fallback.
    static func logicHostObservation(pid: pid_t) -> LogicHostObservation? {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
              let identifier = app.bundleIdentifier, LogicProTarget.isKnownBundleID(identifier),
              let url = app.bundleURL, let bundle = Bundle(url: url),
              bundle.bundleIdentifier == identifier else { return nil }
        let observation = LogicHostObservation(
            logicVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            logicBuild: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        return app.isTerminated ? nil : observation
    }

    static func logicProVersion(runtime: Runtime) -> String? {
        let bundleURL = runtime.logicProBundleURL()
        guard let bundleURL, let bundle = Bundle(url: bundleURL) else {
            return nil
        }
        return bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    /// Logic's BUILD, beside its marketing version.
    ///
    /// Version alone cannot detect drift, and this repository already wrote that down where it
    /// explains the observation records' host block: "Logic ships updates that keep the marketing
    /// version and move the build, so version alone cannot detect drift"
    /// (`Scripts/check-observation-records.py`). A readback whose AX shape was established on one
    /// build is not established on the next, and 12.3 has covered more than one.
    static func logicProBuild() -> String? {
        logicProBuild(runtime: .production)
    }

    static func logicProBuild(runtime: Runtime) -> String? {
        let bundleURL = runtime.logicProBundleURL()
        guard let bundleURL, let bundle = Bundle(url: bundleURL) else {
            return nil
        }
        return bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    }

    static func parseLogicProPID(fromProcessList output: String, identity: LiveIdentity = .production) -> pid_t? {
        var candidates: [pid_t] = []
        let mainExecutableSuffixes = LogicProVariantPolicy.records.map {
            "/\(URL(fileURLWithPath: $0.defaultInstallPath).lastPathComponent)/Contents/MacOS/\($0.processName)"
        }
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }

            let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2, let rawPID = Int32(parts[0]), rawPID > 0 else {
                continue
            }

            let command = String(parts[1])
            let pathComponents = command.split(separator: "/")
            let parents = pathComponents.dropLast()
            let executableName = pathComponents.last.map(String.init) ?? ""
            let hasBundleParent = parents.contains { $0.hasSuffix(".app") || $0.hasSuffix(".appex") }
            // Match the executable itself, not a bundle ancestor or quoted argv.
            // Unbundled exact-name paths retain the existing stdio fallback.
            let isMainExecutablePath = command.hasPrefix("/")
                && LogicProTarget.isLogicProcessName(executableName)
                && !parents.contains(where: { $0.last?.isWhitespace == true })
                && (!hasBundleParent || mainExecutableSuffixes.contains(where: { command.hasSuffix($0) }))
            if LogicProTarget.isLogicProcessName(command) || isMainExecutablePath {
                candidates.append(rawPID)
            }
        }

        return preferredLogicPID(from: candidates, identity: identity)
    }

    static func logicProPID(fromWindowList windowList: [[String: Any]]) -> pid_t? {
        var candidates: [pid_t] = []
        for info in windowList {
            guard let ownerName = info[kCGWindowOwnerName as String] as? String,
                  LogicProTarget.isLogicProcessName(ownerName),
                  let ownerPID = pidValue(from: info[kCGWindowOwnerPID as String]),
                  ownerPID > 0 else {
                continue
            }

            if let bounds = info[kCGWindowBounds as String] as? [String: Any],
               let width = (bounds["Width"] as? NSNumber)?.doubleValue,
               let height = (bounds["Height"] as? NSNumber)?.doubleValue {
                if width > 0, height > 0 {
                    candidates.append(ownerPID)
                }
            } else {
                candidates.append(ownerPID)
            }
        }

        return preferredLogicPID(from: candidates)
    }

    static func pidValue(from value: Any?) -> pid_t? {
        if let pid = value as? pid_t {
            return pid
        }
        if let number = value as? NSNumber {
            return pid_t(number.int32Value)
        }
        if let int = value as? Int {
            return pid_t(int)
        }
        return nil
    }

    private static func logicProPIDViaVisibleWindow() -> pid_t? {
        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }
        return logicProPID(fromWindowList: windowList)
    }

    private static func logicProPIDViaProcessList() -> pid_t? {
        let now = Date()
        pidCacheLock.lock()
        if let cached = pidProcessListCache, cached.expiresAt > now {
            let cachedValue = cached.value
            pidCacheLock.unlock()
            // #1683: a pid cached just before Logic exited must not answer "present".
            if let cachedValue, !pidIsAlive(cachedValue) { return nil }
            return cachedValue
        }
        pidCacheLock.unlock()

        // #1683: read the process table in-process (what `ps -axo pid=,comm=` printed) instead
        // of spawning `ps`/`pgrep` on every lookup.
        let pid = parseLogicProPID(fromProcessList: inProcessProcessList())

        pidCacheLock.lock()
        pidProcessListCache = TimedPIDCache(value: pid, expiresAt: now.addingTimeInterval(pidCacheTTL))
        pidCacheLock.unlock()
        return pid
    }

    /// Test seam: prime the process-list cache as a lookup just before Logic exited would.
    static func primeProcessListCache(_ pid: pid_t?) {
        pidCacheLock.lock()
        pidProcessListCache = TimedPIDCache(value: pid, expiresAt: Date().addingTimeInterval(pidCacheTTL))
        pidCacheLock.unlock()
    }

    /// #1683: whether any Logic Pro process is in the kernel process table. No subprocess, no
    /// Apple Event, no WindowServer call; the idle poll asks this every tick.
    static func logicProcessExistsInProcessTable() -> Bool {
        logicProPIDViaProcessList() != nil
    }

    /// #1683: Logic is present by the process table or a registered bundle ID. No subprocess, no
    /// Apple Event, no window list; safe to ask on every idle tick and before any read that
    /// would otherwise ask Logic over Apple Events.
    static func logicProcessPresent() -> Bool {
        // A server that runs no run loop can keep a terminated Logic in NSRunningApplication's
        // answer (measured: after quit the poll kept cycling and asking the document path), so
        // the bundle-ID answer counts only while its pid is still in the kernel table.
        // Every registration of every known bundle ID, not only the preferred one: a stale
        // preferred registration can sit beside a live renamed copy.
        for variant in LogicProTarget.knownVariants {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: variant.bundleID)
            if apps.contains(where: { pid($0.processIdentifier, runsBundle: variant.bundleID) }) { return true }
        }
        return logicProcessExistsInProcessTable()
    }

    /// Whether `pid` is alive and its executable sits in a bundle with `bundleID`, read from the
    /// kernel. A stale NSRunningApplication can name a pid that has exited and been reused by an
    /// unrelated process (live: the poll kept asking a quit Logic for its document for ~50 s on a
    /// machine with heavy process churn), so liveness alone is not identity.
    static func pid(_ pid: pid_t, runsBundle bundleID: String) -> Bool {
        guard pidIsAlive(pid) else { return false }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        var url = URL(fileURLWithPath: String(cString: buffer))
        while url.path != "/" {
            if url.pathExtension == "app" { return Bundle(url: url)?.bundleIdentifier == bundleID }
            url.deleteLastPathComponent()
        }
        return false
    }

    static func pidIsAlive(_ pid: pid_t) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    /// The application registry can be stale in a server without a run loop. Count
    /// processes, including two copies of one edition, by their live executable bundles.
    static func runningLogicBundleIDs(
        from processes: String = inProcessProcessList(includeUnresolvedLogic: true),
        registered: Set<pid_t> = Set(LogicProTarget.knownBundleIDs.flatMap { id in
            NSRunningApplication.runningApplications(withBundleIdentifier: id).map(\.processIdentifier).filter(pidIsAlive)
        }),
        bundleID: (URL) -> String? = { Bundle(url: $0)?.bundleIdentifier }
    ) -> [String]? {
        // Even an idle Mac has processes. A failed enumeration cannot prove Logic is closed.
        guard !processes.isEmpty else { return nil }
        var unresolved = registered
        let known = LogicProTarget.knownBundleIDs
        var result: [String] = []
        for line in processes.split(whereSeparator: \.isNewline) {
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard fields.count == 2, let id = pid_t(fields[0]), id > 0,
                  let name = fields[1].split(separator: "/").last,
                  LogicProTarget.isLogicProcessName(String(name)) else { continue }
            // A fallback process name alone cannot establish the edition. A readable
            // standalone path, on the other hand, positively excludes an app bundle.
            guard fields[1].hasPrefix("/") else { return nil }
            var app = URL(fileURLWithPath: String(fields[1])).deletingLastPathComponent()
            while app.path != "/", app.pathExtension != "app" { app.deleteLastPathComponent() }
            guard app.pathExtension == "app" else { continue }
            guard let bundle = bundleID(app), !bundle.isEmpty else { return nil }
            if known.contains(bundle) {
                unresolved.remove(id)
                result.append(bundle)
            }
        }
        return unresolved.isEmpty ? result : nil
    }

    /// `pid executable-path` lines for every process this user can read, like `ps -axo pid=,comm=`.
    static func inProcessProcessList(includeUnresolvedLogic: Bool = false) -> String {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return "" }
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 64)
        let count = pids.withUnsafeMutableBufferPointer {
            proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.stride))
        }
        guard count > 0, !includeUnresolvedLogic || Int(count) < pids.count else { return "" }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        var lines: [String] = []
        for pid in pids.prefix(Int(count)) where pid > 0 {
            let length = proc_pidpath(pid, &path, UInt32(path.count))
            if length <= 0 {
                guard includeUnresolvedLogic, proc_name(pid, &path, UInt32(path.count)) > 0,
                      LogicProTarget.isLogicProcessName(String(cString: path)) else { continue }
            }
            lines.append("\(pid) \(String(cString: path))")
        }
        return lines.joined(separator: "\n")
    }

    private static func runAppleScript(_ source: String) -> String? {
        runProcessAndCaptureStdout(
            executablePath: "/usr/bin/osascript",
            arguments: appleScriptArguments(for: source),
            timeout: subprocessTimeout
        )
    }

    private static func appleScriptArguments(for source: String) -> [String] {
        let lines = source
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.flatMap { ["-e", $0] }
    }

    private static func runProcessAndCaptureStdout(
        executablePath: String,
        arguments: [String],
        timeout: TimeInterval,
        outputLimitBytes: Int = 8_388_608
    ) -> String? {
        guard case let .completed(output) = BoundedProcessRunner.run(
            executable: executablePath,
            arguments: arguments,
            timeout: timeout,
            outputLimitBytes: outputLimitBytes
        ), output.exitCode == 0 else {
            return nil
        }
        if output.stdoutTruncated {
            Log.warn(
                "Process output truncated at \(outputLimitBytes) bytes for \(executablePath); downstream parsing (e.g. PID lookup) may be incomplete",
                subsystem: "process"
            )
        }
        return output.stdout
    }

    static func currentProcessMetrics() -> ProcessMetrics {
        let uptime = max(Date().timeIntervalSince(processStartDate), 0)

        var usage = rusage()
        let usageResult = getrusage(RUSAGE_SELF, &usage)
        let userTime = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
        let systemTime = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000

        var taskInfo = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info_data_t>.stride / MemoryLayout<natural_t>.stride)
        let taskInfoResult = withUnsafeMutablePointer(to: &taskInfo) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { reboundPointer in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), reboundPointer, &count)
            }
        }
        let residentMemoryBytes = taskInfoResult == KERN_SUCCESS ? UInt64(taskInfo.resident_size) : 0
        let cpuTimeSec = usageResult == 0 ? userTime + systemTime : 0

        return processMetricsForSample(
            cpuTimeSec: cpuTimeSec,
            uptimeSec: uptime,
            residentMemoryBytes: residentMemoryBytes
        )
    }

    static func processMetricsForSample(
        cpuTimeSec: Double,
        uptimeSec: TimeInterval,
        residentMemoryBytes: UInt64
    ) -> ProcessMetrics {
        let memoryMB = Double(residentMemoryBytes) / 1_048_576
        let uptime = max(uptimeSec, 0)
        guard uptime >= minimumCPUSampleUptimeSec,
              cpuTimeSec.isFinite,
              cpuTimeSec >= 0 else {
            return ProcessMetrics(
                memoryMB: memoryMB,
                cpuPercent: 0,
                uptimeSec: Int(uptime.rounded()),
                cpuPercentStatus: "warming_up",
                cpuPercentUnits: "single_core_lifetime_average",
                cpuSampleWindowSec: 0
            )
        }
        let cpuPercent = (cpuTimeSec / uptime) * 100.0
        return ProcessMetrics(
            memoryMB: memoryMB,
            cpuPercent: max(0, cpuPercent),
            uptimeSec: Int(uptime.rounded()),
            cpuPercentStatus: "sampled",
            cpuPercentUnits: "single_core_lifetime_average",
            cpuSampleWindowSec: uptime
        )
    }
}
