import Foundation
import ApplicationServices
import AppKit
import Darwin

final class AutomationPermissionQueryCoordinator: @unchecked Sendable {
    private final class PendingQuery: @unchecked Sendable {
        private let completion = DispatchGroup()
        private let lock = NSLock()
        private var status: Int32?

        init() {
            completion.enter()
        }

        func finish(with status: Int32) {
            lock.lock()
            self.status = status
            lock.unlock()
            completion.leave()
        }

        func result(timeout: TimeInterval) -> Int32? {
            guard completion.wait(timeout: .now() + timeout) == .success else {
                return nil
            }
            lock.lock()
            defer { lock.unlock() }
            return status
        }
    }

    private final class PermissionQuery: @unchecked Sendable {
        let run: (String, Bool) -> Int32

        init(_ run: @escaping (String, Bool) -> Int32) {
            self.run = run
        }
    }

    private let lock = NSLock()
    private var pendingByBundleID: [String: PendingQuery] = [:]

    func query(
        bundleID: String,
        timeout: TimeInterval,
        determinePermission: @escaping (String, Bool) -> Int32
    ) -> Int32? {
        let pending: PendingQuery
        let shouldStart: Bool

        lock.lock()
        if let existing = pendingByBundleID[bundleID] {
            pending = existing
            shouldStart = false
        } else {
            let created = PendingQuery()
            pendingByBundleID[bundleID] = created
            pending = created
            shouldStart = true
        }
        lock.unlock()

        if shouldStart {
            let query = PermissionQuery(determinePermission)
            DispatchQueue.global(qos: .utility).async {
                let status = query.run(bundleID, false)

                // Remove the completed operation before waking waiters. A
                // System Events procNotFound retry must start a fresh query,
                // not observe the just-completed first result again.
                self.lock.lock()
                if self.pendingByBundleID[bundleID] === pending {
                    self.pendingByBundleID.removeValue(forKey: bundleID)
                }
                self.lock.unlock()

                pending.finish(with: status)
            }
        }

        return pending.result(timeout: timeout)
    }
}

/// Checks macOS permissions required for the server to operate.
enum PermissionChecker {
    private static let prompts = AutomationPermissionQueryCoordinator()
    private static let automationPermissionQueries = AutomationPermissionQueryCoordinator()
    private static let automationPermissionTimeout: TimeInterval = 1.0

    enum CheckState: String, Sendable {
        case granted = "granted"
        case notGranted = "not_granted"
        case notVerifiable = "not_verifiable"

        var isGranted: Bool {
            self == .granted
        }

        var summaryLabel: String {
            switch self {
            case .granted:
                return "granted"
            case .notGranted:
                return "NOT GRANTED"
            case .notVerifiable:
                return "NOT VERIFIABLE"
            }
        }
    }

    struct Runtime: Sendable {
        let checkAccessibility: @Sendable (Bool) -> Bool
        let isLogicProRunning: @Sendable () -> Bool
        // Legacy two-state Logic Pro automation seam. Retained so existing
        // Runtime constructions (and injected test doubles) keep their exact
        // Bool semantics; `runAutomationProbeState` carries the honest tri-state
        // that `checkAutomationState` actually consumes.
        let runAutomationProbe: @Sendable () -> Bool
        // Tri-state Logic Pro automation probe (P1 honesty, PRD §2.1 G6-a). A
        // probe that RAN and was denied → .notGranted, but a probe that COULD
        // NOT RUN (osascript timeout / spawn failure / unexpected output) →
        // .notVerifiable. The pre-fix Bool seam collapsed the latter into a
        // false "Automation NOT GRANTED" (#188), which this replaces — matching
        // the System Events sibling below.
        let runAutomationProbeState: @Sendable () -> CheckState
        // Automation → System Events is a SEPARATE TCC target from Automation →
        // Logic Pro. Multi-step paths (MIDI import, tempo dialog, project-state
        // probes) drive `tell application "System Events"`, so a host that has
        // Logic Pro automation granted can still have System Events denied —
        // which is exactly the #188 gap where health looked green but
        // record_sequence failed mid-import with an Apple Events denial.
        //
        // Tri-state (not Bool): a probe that RAN and was denied → .notGranted, but a
        // probe that COULD NOT RUN (osascript timeout / spawn failure / unexpected
        // output) → .notVerifiable. Collapsing the latter to .notGranted would report
        // "denied" for an infrastructure failure — a false-RED the doctor must not emit.
        let runSystemEventsAutomationProbe: @Sendable () -> CheckState
        let postEventPreflight: @Sendable () -> Bool
        // #1596: the process TCC actually evaluates. nil = not measured; the
        // report then names no principal rather than guess one.
        let responsiblePrincipal: @Sendable () -> TCCResponsibility.Principal?

        /// `runAutomationProbeState` defaults to lifting the two-state
        /// `runAutomationProbe` into a CheckState, so existing 4-argument
        /// constructions compile unchanged with identical grant/deny behaviour;
        /// the production runtime overrides it with the honest tri-state probe.
        init(
            checkAccessibility: @escaping @Sendable (Bool) -> Bool,
            isLogicProRunning: @escaping @Sendable () -> Bool,
            runAutomationProbe: @escaping @Sendable () -> Bool,
            runSystemEventsAutomationProbe: @escaping @Sendable () -> CheckState,
            runAutomationProbeState: (@Sendable () -> CheckState)? = nil,
            postEventPreflight: @escaping @Sendable () -> Bool = { false },
            responsiblePrincipal: @escaping @Sendable () -> TCCResponsibility.Principal? = { nil }
        ) {
            self.checkAccessibility = checkAccessibility
            self.isLogicProRunning = isLogicProRunning
            self.runAutomationProbe = runAutomationProbe
            self.runSystemEventsAutomationProbe = runSystemEventsAutomationProbe
            self.postEventPreflight = postEventPreflight
            self.responsiblePrincipal = responsiblePrincipal
            self.runAutomationProbeState = runAutomationProbeState ?? {
                runAutomationProbe() ? .granted : .notGranted
            }
        }

        static let production = Runtime(
            checkAccessibility: { prompt in
                let options = ["AXTrustedCheckOptionPrompt": prompt] as CFDictionary
                return AXIsProcessTrustedWithOptions(options)
            },
            isLogicProRunning: { ProcessUtils.isLogicProRunning },
            runAutomationProbe: {
                nonPromptingAutomationState(bundleID: LogicProTarget.current.bundleID).isGranted
            },
            runSystemEventsAutomationProbe: {
                nonPromptingSystemEventsAutomationState()
            },
            runAutomationProbeState: {
                nonPromptingAutomationState(bundleID: LogicProTarget.current.bundleID)
            },
            postEventPreflight: { CGPreflightPostEventAccess() },
            responsiblePrincipal: { TCCResponsibility.currentPrincipal() }
        )
    }

    struct PermissionStatus: Sendable {
        let accessibilityState: CheckState
        let automationState: CheckState
        let systemEventsAutomationState: CheckState
        let postEventAccessState: CheckState
        /// The process these states were measured for (#1596). A launcher that
        /// disclaims responsibility, as some MCP clients do for stdio servers, makes
        /// this binary its own principal, so grants on the launcher app do not apply.
        var principal: TCCResponsibility.Principal?
        var requestedAutomation = false
        var questionPending = false
        var logicNeedsConsent = false
        var eventsNeedConsent = false
        var logicProIsRunning = false

        init(
            accessibility: Bool,
            automationLogicPro: Bool,
            systemEventsAutomation: CheckState = .notVerifiable,
            postEventAccess: Bool = false
        ) {
            self.accessibilityState = accessibility ? .granted : .notGranted
            self.automationState = automationLogicPro ? .granted : .notGranted
            self.systemEventsAutomationState = systemEventsAutomation
            self.postEventAccessState = postEventAccess ? .granted : .notGranted
        }

        init(
            accessibilityState: CheckState,
            automationState: CheckState,
            systemEventsAutomationState: CheckState = .notVerifiable,
            postEventAccessState: CheckState = .notGranted
        ) {
            self.accessibilityState = accessibilityState
            self.automationState = automationState
            self.systemEventsAutomationState = systemEventsAutomationState
            self.postEventAccessState = postEventAccessState
        }

        var accessibility: Bool { accessibilityState.isGranted }
        var automationLogicPro: Bool { automationState.isGranted }
        var automationVerifiable: Bool { automationState != .notVerifiable }
        var automationSystemEvents: Bool { systemEventsAutomationState.isGranted }
        var postEventAccess: Bool { postEventAccessState.isGranted }

        // System Events automation is a hard requirement, not optional: MIDI
        // import, the tempo dialog, and project-state probes all drive
        // `tell application "System Events"`. Excluding it let
        // `--check-permissions` exit 0 while those paths fail mid-mutation with
        // an Apple Events denial — the exact #188 false-green. The production
        // probe is unconditional. An absent System Events agent remains
        // not-verifiable; checking permission never starts it or retries.
        //
        // This is a plain Bool by design for callers that must fail closed on
        // anything short of a VERIFIED grant (`--check-permissions` exit code,
        // `SetupDoctor`'s status clamp): it intentionally collapses "actively
        // denied" and "could not be verified" into the same `false`, because
        // both mean "do not proceed". `aggregateState` below is for the caller
        // that must NOT make that collapse.
        var allGranted: Bool { accessibility && automationLogicPro && automationSystemEvents && postEventAccess }

        // The MEASURED tri-state aggregate across all four checks (#544 review
        // MAJOR): `.notGranted` only when at least one check was ACTIVELY
        // DENIED by the OS; `.notVerifiable` when nothing was denied but at
        // least one check could not run (Logic Pro not launched, an osascript
        // probe timed out); `.granted` only when every check came back
        // granted. Unlike `allGranted`, this never reports a denial for a
        // check that simply never ran — an undetermined check is not evidence
        // of a refusal, and reporting it as one is indistinguishable from a
        // real "NOT GRANTED" to a caller reading a single flag.
        //
        // Pure and stateless over the four already-computed states (no live
        // TCC call), so the mapping is directly testable via the
        // `PermissionStatus(accessibilityState:automationState:...)`
        // initializer without driving `SystemDispatcher.handle` against the
        // real permission system.
        var aggregateState: CheckState {
            let states = [accessibilityState, automationState, systemEventsAutomationState, postEventAccessState]
            if states.contains(.notGranted) { return .notGranted }
            if states.contains(.notVerifiable) { return .notVerifiable }
            return .granted
        }

        var summary: String {
            var lines: [String] = []
            lines.append("Accessibility: \(accessibilityState.summaryLabel)")
            switch automationState {
            case .granted, .notGranted:
                lines.append("Automation (Logic Pro): \(automationState.summaryLabel)")
            case .notVerifiable:
                lines.append("Automation (Logic Pro): NOT VERIFIABLE "
                    + (logicProIsRunning ? "(Logic Pro is running, macOS gave no answer)" : "(Logic Pro not running)"))
            }
            lines.append("Automation (System Events): \(systemEventsAutomationState.summaryLabel)")
            lines.append("PostEvent (CGEvent): \(postEventAccessState.summaryLabel)")
            if let principal {
                lines.append(principal.summaryLine)
            }
            if questionPending {
                lines.append("Answer the macOS question, then ask again.")
            } else if !allGranted && !requestedAutomation {
                lines.append(
                    "Outcome: terminal; unavailable permissions were reported without requesting "
                        + "a prompt, grant, application launch, or retry."
                )
            }
            return lines.joined(separator: "\n")
        }
    }

    /// Check if Accessibility API access is granted.
    /// Uses the trusted check with prompt=false to avoid triggering the system dialog.
    static func checkAccessibility(prompt: Bool = false) -> Bool {
        checkAccessibility(prompt: prompt, runtime: .production)
    }

    static func checkAccessibility(prompt: Bool = false, runtime: Runtime) -> Bool {
        runtime.checkAccessibility(prompt)
    }

    static func checkAccessibilityState(prompt: Bool = false, runtime: Runtime = .production) -> CheckState {
        checkAccessibility(prompt: prompt, runtime: runtime) ? .granted : .notGranted
    }

    /// Check if Automation permission for Logic Pro is granted.
    /// This attempts a lightweight AppleScript to test permission.
    static func checkAutomation() -> Bool {
        checkAutomation(runtime: .production)
    }

    static func checkAutomation(runtime: Runtime) -> Bool {
        checkAutomationState(runtime: runtime).isGranted
    }

    static func checkAutomationState(runtime: Runtime = .production) -> CheckState {
        guard runtime.isLogicProRunning() else {
            return .notVerifiable
        }
        return runtime.runAutomationProbeState()
    }

    /// Check if Automation permission for System Events is granted. Required by
    /// the MIDI import / tempo-dialog / project-state paths that drive
    /// `tell application "System Events"`. The probe is unconditional and
    /// nonprompting. An unavailable target remains not-verifiable without
    /// launching it; the legacy Bool API fails closed for every non-grant.
    static func checkSystemEventsAutomation() -> Bool {
        checkSystemEventsAutomation(runtime: .production)
    }

    static func checkSystemEventsAutomation(runtime: Runtime) -> Bool {
        checkSystemEventsAutomationState(runtime: runtime).isGranted
    }

    static func checkSystemEventsAutomationState(runtime: Runtime = .production) -> CheckState {
        runtime.runSystemEventsAutomationProbe()
    }

    /// Retain the distinction hidden by v5's not_granted without sending an event.
    /// The same coordinator bounds concurrent requests for each target.
    static func doctorStatus() async -> PermissionStatus {
        @Sendable func consent(_ bundle: String) -> Int32? {
            automationPermissionQueries.query(bundleID: bundle, timeout: automationPermissionTimeout,
                                               determinePermission: determineAutomationPermission)
        }
        async let events = consent("com.apple.systemevents")
        let running = ProcessUtils.isLogicProRunning
        let logic = running ? consent(LogicProTarget.current.bundleID) : nil
        let eventCode = await events
        var result = PermissionStatus(
            accessibilityState: checkAccessibilityState(), automationState: logic.map(automationState(for:)) ?? .notVerifiable,
            systemEventsAutomationState: eventCode.map(automationState(for:)) ?? .notVerifiable,
            postEventAccessState: Runtime.production.postEventPreflight() ? .granted : .notGranted
        )
        result.principal = TCCResponsibility.currentPrincipal()
        result.logicProIsRunning = running
        result.logicNeedsConsent = logic == Int32(errAEEventWouldRequireUserConsent)
        result.eventsNeedConsent = eventCode == Int32(errAEEventWouldRequireUserConsent)
        return result
    }

    // Prompt work never shares a pending query with a passive probe.
    static func requestAutomation() async -> PermissionStatus {
        let before = await doctorStatus()
        let logic = LogicProTarget.current.bundleID
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: requesting(before, logic: logic) { bundle in
                    prompts.query(bundleID: bundle, timeout: 4) { target, _ in
                        determineAutomationPermission(bundleID: target, askUserIfNeeded: true)
                    }
                })
            }
        }
    }

    static func requesting(_ before: PermissionStatus, logic: String, ask: (String) -> Int32?) -> PermissionStatus {
        var pending = false
        func answer(_ bundle: String) -> CheckState {
            guard let code = ask(bundle) else { pending = true; return .notVerifiable }
            return automationState(for: code)
        }
        let logicState = before.logicNeedsConsent ? answer(logic) : before.automationState
        let events = before.eventsNeedConsent && !pending ? answer("com.apple.systemevents") : before.systemEventsAutomationState
        var result = PermissionStatus(accessibilityState: before.accessibilityState, automationState: logicState,
                                      systemEventsAutomationState: events, postEventAccessState: before.postEventAccessState)
        result.principal = before.principal
        result.logicProIsRunning = before.logicProIsRunning
        result.requestedAutomation = before.logicNeedsConsent || before.eventsNeedConsent
        result.questionPending = pending
        return result
    }

    /// Full permission check.
    static func check() -> PermissionStatus {
        check(runtime: .production)
    }

    static func check(runtime: Runtime) -> PermissionStatus {
        var status = PermissionStatus(
            accessibilityState: checkAccessibilityState(runtime: runtime),
            automationState: checkAutomationState(runtime: runtime),
            systemEventsAutomationState: checkSystemEventsAutomationState(runtime: runtime),
            postEventAccessState: runtime.postEventPreflight() ? .granted : .notGranted
        )
        status.principal = runtime.responsiblePrincipal()
        status.logicProIsRunning = runtime.isLogicProRunning()
        return status
    }

    private static func runAutomationProbeViaShell() -> CheckState {
        // Tri-state (P1 honesty, G6-a): a timeout / spawn failure surfaces as
        // .notVerifiable, not a false denial. See `probeState`.
        let appleScriptTarget = LogicProTarget.appleScriptTarget()
        // `id` is the bundle identifier, so the answer proves which app answered without
        // assuming its display name.
        let script = "\(appleScriptTarget.tellApplicationByBundleID) to return id"
        return probeState(
            from: BoundedProcessRunner.run(
                executable: "/usr/bin/osascript",
                arguments: ["-e", script],
                timeout: 1.0,
                outputLimitBytes: 4 * 1024
            ),
            expectedName: LogicProTarget.current.bundleID
        )
    }

    private static func runSystemEventsAutomationProbeViaShell() -> CheckState {
        // A no-op read against System Events, mapped by the shared `probeState`.
        let script = "tell application \"System Events\" to return name"
        return probeState(
            from: BoundedProcessRunner.run(
                executable: "/usr/bin/osascript",
                arguments: ["-e", script],
                timeout: 1.0,
                outputLimitBytes: 4 * 1024
            ),
            expectedName: "System Events"
        )
    }

    /// Query Automation consent without sending an AppleEvent or displaying a
    /// TCC prompt. `errAEEventWouldRequireUserConsent` is an unavailable
    /// prerequisite for this run, not permission to ask the user mid-health
    /// check. The target must already be running; absence and unexpected OS
    /// failures remain not-verifiable rather than fabricated denials.
    static func nonPromptingAutomationState(
        bundleID: String
    ) -> CheckState {
        nonPromptingAutomationState(
            bundleID: bundleID,
            coordinator: automationPermissionQueries,
            determinePermission: determineAutomationPermission
        )
    }

    static func nonPromptingAutomationState(
        bundleID: String,
        determinePermission: @escaping (String, Bool) -> Int32
    ) -> CheckState {
        nonPromptingAutomationState(
            bundleID: bundleID,
            coordinator: AutomationPermissionQueryCoordinator(),
            determinePermission: determinePermission
        )
    }

    static func nonPromptingAutomationState(
        bundleID: String,
        coordinator: AutomationPermissionQueryCoordinator,
        determinePermission: @escaping (String, Bool) -> Int32
    ) -> CheckState {
        guard let status = coordinator.query(
            bundleID: bundleID,
            timeout: automationPermissionTimeout,
            determinePermission: determinePermission
        ) else {
            return .notVerifiable
        }
        return automationState(for: status)
    }

    /// Observe System Events consent without changing the target's lifecycle.
    /// `procNotFound`, a timeout and other unavailable states remain not-verifiable.
    static func nonPromptingSystemEventsAutomationState() -> CheckState {
        nonPromptingSystemEventsAutomationState(
            coordinator: automationPermissionQueries,
            determinePermission: determineAutomationPermission
        )
    }

    static func nonPromptingSystemEventsAutomationState(
        coordinator: AutomationPermissionQueryCoordinator = AutomationPermissionQueryCoordinator(),
        determinePermission: @escaping (String, Bool) -> Int32
    ) -> CheckState {
        nonPromptingAutomationState(
            bundleID: "com.apple.systemevents",
            coordinator: coordinator,
            determinePermission: determinePermission
        )
    }

    private static func automationState(for status: Int32) -> CheckState {
        switch status {
        case Int32(noErr):
            return .granted
        case Int32(errAEEventNotPermitted), Int32(errAEEventWouldRequireUserConsent):
            return .notGranted
        default:
            return .notVerifiable
        }
    }

    private static func determineAutomationPermission(
        bundleID: String,
        askUserIfNeeded: Bool
    ) -> Int32 {
        let bytes = Array(bundleID.utf8)
        var target = AEAddressDesc()
        let createStatus: Int16 = bytes.withUnsafeBytes { rawBuffer in
            AECreateDesc(
                typeApplicationBundleID,
                rawBuffer.baseAddress,
                rawBuffer.count,
                &target
            )
        }
        guard createStatus == noErr else { return Int32(createStatus) }
        defer { AEDisposeDesc(&target) }
        return AEDeterminePermissionToAutomateTarget(
            &target,
            typeWildCard,
            typeWildCard,
            askUserIfNeeded
        )
    }

    /// Map an osascript automation-probe result to the honest tri-state. Shared
    /// by the Logic Pro and System Events probes (#188 semantics):
    ///  - completed, exit 0, expected app name → `.granted`
    ///  - completed, exit 0, unexpected output → `.notVerifiable` (ran but
    ///    produced no verifiable grant answer)
    ///  - completed, non-zero exit (e.g. errAEEventNotPermitted -1743) →
    ///    `.notGranted` (a real denial)
    ///  - timed out / spawn failed → `.notVerifiable` (an infrastructure
    ///    failure must NEVER be reported as a denial — the false-RED this fixes)
    ///
    /// Internal (not private) so `PermissionCheckerTriStateTests` can pin the
    /// mapping without spawning a real osascript process.
    static func probeState(
        from result: BoundedProcessRunner.Result,
        expectedName: String
    ) -> CheckState {
        switch result {
        case let .completed(output):
            if output.exitCode == 0 {
                let trimmed = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed == expectedName ? .granted : .notVerifiable
            }
            return .notGranted
        case .timedOut, .spawnFailed:
            return .notVerifiable
        }
    }
}

/// Where System Settings lists the permission that lets this server control other apps.
/// macOS 27.3 moved it from Accessibility (now for assistive apps, with no + button) to
/// System & App Protection Override, where the app's entry for Logic Pro reads Ask First or Always.
/// The 27.3 path is confirmed by one user on 27.3.1, not by the maintainers (#2048).
enum PermissionGuidance {
    static func usesAppProtectionOverride(
        _ os: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> Bool {
        os.majorVersion > 27 || (os.majorVersion == 27 && os.minorVersion >= 3)
    }

    static func controlSettingsPath(
        _ os: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        usesAppProtectionOverride(os)
            ? "System Settings > Privacy & Security > System & App Protection Override (macOS 27.3+, confirmed by one user on 27.3.1, not by the maintainers)"
            : "System Settings > Privacy & Security > Accessibility"
    }
}
