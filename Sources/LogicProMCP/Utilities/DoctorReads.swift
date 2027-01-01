import ApplicationServices
import Foundation

/// A timed-out OS call may outlive the request. Never wait for a cancelled
/// task group to drain, or let repeated requests grow the worker count.
final class DoctorJob<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var completion: CheckedContinuation<Value?, Never>?

    private func finish(_ value: Value?) {
        let callback = lock.withLock {
            defer { completion = nil }
            return completion
        }
        callback?.resume(returning: value)
    }

    typealias Alarm = @Sendable (Double, @escaping @Sendable () -> Void) -> Void

    func run(seconds: Double, alarm: Alarm = { seconds, fire in
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: fire)
    }, operation: @escaping @Sendable () async -> Value) async -> Value? {
        guard DoctorReads.reserveRun() else { return nil }
        return await withCheckedContinuation { continuation in
            lock.withLock { completion = continuation }
            alarm(seconds) { self.finish(nil) }
            Task.detached {
                defer { DoctorReads.releaseRun() }
                self.finish(await operation())
            }
        }
    }
}

extension SetupDoctor {
    static func runDoctor(arguments: [String], runtime: Runtime, store: any ManualValidationStoring,
                          client: DoctorClient? = nil) async -> Report {
        let reads = DoctorReads()
        let result = await DoctorJob<Report>().run(seconds: 9) {
            var context = runtime
            context.progress = reads
            let permissions = await PermissionChecker.doctorStatus()
            if permissions.accessibility, let pid = ProcessUtils.logicProPID() { reads.start(pid) }
            return generate(arguments: arguments, permissionStatus: permissions, approvals: await store.list(),
                            runtime: context, manualStoreHealth: await store.health(), client: client)
        }
        if let result { return result }
        return reads.timeoutReport(client: client, intended: optionValue("--client", in: arguments))
    }

    static func deadlineReport(_ partial: DoctorSnapshot, completed: [Check] = [],
                               profile: DoctorProfile = .core, client: ClientProfile = .custom) -> Report {
        let screen = partial.screen
        let checks = checksClosingRequiredGaps(completed, profile: profile, clientProfile: client)
        return Report(schema: schema, status: .failed, version: ServerConfig.serverVersion, installSource: .unknown,
                      checks: checks, summary: calculateSummary(checks, totalDurationMs: 9000),
                      headline: screen, fixPlan: [], doctorProfile: profile, doctorProfileBasis: "timeout",
                      clientProfile: client, clientProfileBasis: "timeout", capabilities: capabilities(for: checks, profile: profile),
                      snapshot: partial)
    }
}

final class DoctorReads: @unchecked Sendable {
    // Admission is a nonblocking try. A timed-out worker retains its slot
    // until the OS returns, keeping subsequent calls from growing the pool.
    private static let runs = DispatchSemaphore(value: 2)
    static func reserveRun() -> Bool { runs.wait(timeout: .now()) == .success }
    static func releaseRun() { runs.signal() }

    private static let slots = DispatchSemaphore(value: 8)
    private let lock = NSLock()
    private let group = DispatchGroup()
    private var answers: [String: Reading]
    let prepared: DoctorSnapshot?

    init(prepared: DoctorSnapshot? = nil, readings: [String: Reading] = [:],
         modal: AXLogicProElements.DialogPresenceReason? = nil) {
        self.modal = modal
        self.prepared = prepared
        self.answers = readings
    }
    private let deadline = DispatchTime.now() + 8.3
    private var saved: DoctorSnapshot?
    private var modal: AXLogicProElements.DialogPresenceReason?

    func dialogCheck() -> SetupDoctor.Check {
        _ = group.wait(timeout: deadline)
        let reason = lock.withLock { modal }
        let blocked = reason == .blockingWindowFound
        let known = blocked || reason == .noBlockingWindow
        return SetupDoctor.check(
            id: "logic.blocking_dialog", domain: "logic",
            status: known ? (blocked ? .fail : .pass) : .skipped,
            summary: blocked ? "A dialog is open in Logic." : known ? "No blocking dialog observed." : "Dialog state unknown.",
            evidence: ["dialog_present": known ? String(blocked) : "unknown"],
            remediationType: .none, skipReason: known ? nil : .sourceUnavailable)
    }

    func save(_ snapshot: DoctorSnapshot) { lock.withLock { saved = snapshot } }

    private var completed: [SetupDoctor.Check] = []
    private var profile: SetupDoctor.DoctorProfile = .core
    private var clientProfile: SetupDoctor.ClientProfile = .custom

    func record(_ check: SetupDoctor.Check, profile: SetupDoctor.DoctorProfile, client: SetupDoctor.ClientProfile) {
        lock.withLock {
            completed.append(check)
            self.profile = profile
            clientProfile = client
        }
    }

    func timeoutReport(client: DoctorClient?, intended: String?) -> SetupDoctor.Report {
        let (saved, readings, checks, profile, selected) = lock.withLock {
            (self.saved, answers, completed, self.profile, clientProfile)
        }
        var snapshot = saved ?? DoctorSnapshot(client: client)
        snapshot.apply(readings)
        snapshot.observations["Completion"] = "deadline reached, partial report"
        snapshot.diagnose(checks, intended: intended)
        return SetupDoctor.deadlineReport(snapshot, completed: checks, profile: profile, client: selected)
    }
    static let surfaces = ["Application", "Windows", "Playback", "Track headers", "Mixer area", "Library or Browser"]
    /// `refused` only where macOS names it (kAXErrorAPIDisabled). Any other error stays `unknown`, with its code.
    enum Outcome: String, Sendable { case readable, absent, unknown, skipped, silent, timeout, refused, chooser = "project chooser" }
    struct Reading: Sendable {
        let outcome: Outcome
        let ms: Int
        var code: Int32? = nil
        var description: String {
            if outcome == .readable && ms >= 1000 { return "answered slowly (\(ms) ms)" }
            return "\(outcome.rawValue)\(code.map { ", AXError \($0)" } ?? "") (\(ms) ms)"
        }
        static func failed(_ error: AXError, ms: Int) -> Reading {
            Reading(outcome: error == .apiDisabled ? .refused : .unknown, ms: ms, code: error.rawValue)
        }
    }

    // Same two slow cannotComplete responses as AXHelpers.ReadFailures in 3.24.
    static func application(now: () -> Int, request: () -> AXError) -> Reading {
        let start = now()
        var misses = 0
        for _ in 0..<2 {
            let before = now()
            let error = request()
            let end = now()
            if error == .success { return Reading(outcome: .readable, ms: end - start) }
            guard error == .cannotComplete else { return .failed(error, ms: end - start) }
            if Duration.milliseconds(end - before) >= AXHelpers.ReadFailures.slow { misses += 1 }
        }
        let ms = now() - start
        return misses == 2 ? Reading(outcome: .silent, ms: ms, code: AXError.cannotComplete.rawValue) : .failed(.cannotComplete, ms: ms)
    }

    private func submit(_ name: String, until limit: DispatchTime, read: @escaping @Sendable () -> Reading) {
        guard Self.slots.wait(timeout: .now()) == .success else { return }
        let started = DispatchTime.now()
        group.enter()
        @Sendable func publish(_ result: Reading) {
            let won = self.lock.withLock {
                guard self.answers[name] == nil else { return false }
                self.answers[name] = result
                return true
            }
            if won { self.group.leave() }
        }
        let queue = DispatchQueue.global(qos: .userInitiated)
        queue.asyncAfter(deadline: limit) {
            publish(Reading(outcome: .timeout, ms: Int((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000)))
        }
        queue.async {
            defer { Self.slots.signal() }
            guard DispatchTime.now() < limit else { return }
            let result = read()
            if DispatchTime.now() <= limit { publish(result) }
        }
    }

    func start(_ pid: pid_t) {
        submit("Application", until: deadline) {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 2.5)
            let result = Self.application(now: { Int(DispatchTime.now().uptimeNanoseconds / 1_000_000) }) {
                var role: CFTypeRef?
                return AXUIElementCopyAttributeValue(app, kAXRoleAttribute as CFString, &role)
            }
            if result.outcome == .readable && DispatchTime.now() < self.deadline { self.windows(pid) }
            return result
        }
    }

    private func windows(_ pid: pid_t) {
        let limit = min(deadline, .now() + 2.6)
        submit("Windows", until: limit) {
            let start = DispatchTime.now()
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 2.5)
            var raw: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw)
            let ms = Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
            guard status == .success else { return .failed(status, ms: ms) }
            guard let windows = raw as? [AXUIElement] else { return Reading(outcome: .unknown, ms: ms) }
            guard !windows.isEmpty else { return Reading(outcome: .absent, ms: ms) }
            guard DispatchTime.now() < limit else { return Reading(outcome: .timeout, ms: ms) }
            let runtime = AXLogicProElements.Runtime.production.stopping { DispatchTime.now() >= limit }
            // Logic starts with this window. It is no project, and nothing in it is a control to read.
            if AccessibilityChannel.projectChooserShellIsPositivelyObserved(runtime: runtime) {
                return Reading(outcome: .chooser, ms: ms)
            }
            self.controls(pid)
            let reason = AXLogicProElements.dialogObservation(in: windows, runtime: runtime.ax)
            if DispatchTime.now() < limit { self.lock.withLock { self.modal = reason } }
            return Reading(outcome: .readable, ms: ms)
        }
    }

    private func controls(_ pid: pid_t) {
        let limit = min(deadline, .now() + 2.6)
        for name in Self.surfaces.dropFirst(2) {
            submit(name, until: limit) {
                let start = DispatchTime.now()
                let runtime = AXLogicProElements.Runtime.production.stopping { DispatchTime.now() >= limit }
                guard ProcessUtils.logicProPID() == pid else { return Reading(outcome: .unknown, ms: 0) }
                let outcome: Outcome
                switch name {
                case "Playback":
                    outcome = AXLogicProElements.readControlBarCheckboxValue(
                        matching: AXLocalePolicy.transportPlayControl, runtime: runtime) != nil ? .readable : .unknown
                case "Track headers":
                    outcome = AXLogicProElements.findTrackHeader(at: 0, runtime: runtime) != nil ? .readable : .unknown
                case "Mixer area":
                    if let window = AXLogicProElements.mainWindow(runtime: runtime) {
                        switch AXLogicProElements.shallowMixerAreaLookup(in: window, runtime: runtime) {
                        case .found: outcome = .readable
                        case .notFound: outcome = .skipped
                        case .childrenUnread: outcome = .unknown
                        }
                    } else { outcome = .unknown }
                default:
                    if let window = AXLogicProElements.mainWindow(runtime: runtime) {
                        let browsers = AXHelpers.findAllDescendants(of: window, role: kAXBrowserRole,
                            maxDepth: 10, outsideContentTables: true, runtime: runtime.ax)
                        outcome = browsers.isEmpty ? .unknown : .readable
                    } else { outcome = .unknown }
                }
                return Reading(outcome: outcome, ms: Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000))
            }
        }
    }

    func finish() -> [String: Reading] {
        _ = group.wait(timeout: deadline)
        return lock.withLock { answers }
    }
}

extension DoctorSnapshot {
    mutating func apply(_ reads: [String: DoctorReads.Reading]) {
        for name in DoctorReads.surfaces {
            guard let reading = reads[name] else { observations[name] = "not asked"; continue }
            observations[name] = reading.description
            if reading.outcome == .readable && name != "Application" { readable.append(name) }
        }
        if let play = reads["Playback"] {
            observations["Playback state"] = play.outcome == .readable ? "readable, playback not tested" : "unknown"
        }
        let typing = permissions["PostEvent"] == "not_granted" || permissions["Accessibility"] == "not_granted"
        observations["Key commands and renaming"] = typing ? "blocked" : "unknown, no keys sent"
        // #2048: the read every control waits for failed at once, with an error or without a window list.
        // A read of a second or more may only have been slow: that is silence or a timeout, not this.
        let gate = reads["Application"]?.outcome == .readable ? reads["Windows"] : reads["Application"]
        if let gate, [.refused, .unknown].contains(gate.outcome), Duration.milliseconds(gate.ms) < AXHelpers.ReadFailures.slow {
            observations["Control reads"] = "no answer"
        }
        if reads["Windows"]?.outcome == .absent { observations["Project"] = "no windows" }
        if reads["Windows"]?.outcome == .chooser { observations["Project"] = "not open, Logic shows its project chooser" }
        if let app = reads["Application"], app.outcome == .readable {
            notes.insert(app.ms >= 1000 ? "Logic answered slowly (\(app.ms) ms)." : "Logic answered in \(max(1, app.ms)) ms.", at: 0)
        }
    }
}
