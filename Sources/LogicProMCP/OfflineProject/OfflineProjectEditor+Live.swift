import AppKit
import Foundation
import os

extension OfflineProjectEditor.Session {
    static func verificationArguments(_ path: String, edition: String) -> [String] {
        ["-g"] + AppleScriptSafety.openArguments(for: URL(fileURLWithPath: path), bundleID: edition)
    }

    static func openConfiguration(hidden: Bool) -> NSWorkspace.OpenConfiguration {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = hidden
        return config
    }

    struct OpenFocus {
        let logic: pid_t
        let prior: pid_t
        var milliseconds = 0
        var since: Int?
        var displaced = false

        // Return focus once per observed takeover. Never override a user
        // switch to a third application, or reactivate a stale previous PID.
        mutating func observe(_ pid: pid_t, now: Int) -> Bool {
            if pid == logic {
                guard prior != logic, since == nil else { return false }
                since = now
                return !displaced
            }
            if pid != prior { displaced = true }
            if let since { milliseconds += max(1, now - since) }
            since = nil
            return false
        }
    }

    final class OpenWatch: @unchecked Sendable {
        private let logic: NSRunningApplication
        private let prior: NSRunningApplication
        private let lock = NSLock()
        private var focus: OpenFocus
        private var stopped = false
        private var unread = false
        private let timer: DispatchSourceTimer
        private var token: NSObjectProtocol?

        init?(logic: NSRunningApplication, keyboardOwner: () -> pid_t? = ProcessUtils.focusedApplicationPID) {
            _ = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
            guard let pid = keyboardOwner(),
                  let app = NSRunningApplication(processIdentifier: pid) else { return nil }
            self.logic = logic
            prior = app
            focus = OpenFocus(logic: logic.processIdentifier, prior: pid)
            // An inactive source cannot be released. Allocate only after all
            // failable initialization and activate before registering callbacks.
            timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "logic.verification.focus", qos: .utility))
            timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
            timer.setEventHandler { [weak self] in self?.sample() }
            timer.resume()
            token = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil
            ) { [weak self] _ in self?.sample() }
        }

        private func sample() {
            let restore = lock.withLock {
                guard !stopped else { return false }
                guard let pid = ProcessUtils.focusedApplicationPID() else { unread = true; return false }
                return focus.observe(pid, now: Int(DispatchTime.now().uptimeNanoseconds / 1_000_000))
            }
            if restore, !prior.isTerminated, !logic.isTerminated, ProcessUtils.focusedApplicationPID() == logic.processIdentifier {
                _ = prior.activate()
            }
        }

        func finish() -> Int? {
            timer.cancel()
            if let token { NSWorkspace.shared.notificationCenter.removeObserver(token) }
            sample()
            return lock.withLock {
                stopped = true
                if let since = focus.since {
                    return focus.milliseconds + max(1, Int(DispatchTime.now().uptimeNanoseconds / 1_000_000) - since)
                }
                return unread && focus.milliseconds == 0 ? nil : focus.milliseconds
            }
        }
    }

    /// Logic through AppleScript by document path, and the product's own transport read for the
    /// live tempo. A read never launches Logic. `running` is the bundle identifier of every Logic
    /// process; `target` is the edition to open the project in when none runs.
    static func live(
        router: ChannelRouter,
        running: @escaping @Sendable () -> [String]? = { ProcessUtils.runningLogicBundleIDs() },
        target: @escaping @Sendable () -> String = { LogicProTarget.current.bundleID },
        script: @escaping @Sendable (String) -> String? = { source in
            let result = BoundedProcessRunner.run(
                executable: "/usr/bin/osascript", arguments: ["-e", source],
                timeout: ServerConfig.appleScriptTimeout, outputLimitBytes: 64 * 1024
            )
            switch result {
            case .completed(let out) where out.exitCode == 0:
                return out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            case .completed(let out): Log.warn("offline osascript exit=\(out.exitCode)", subsystem: "project")
            case .timedOut: Log.warn("offline osascript timed out", subsystem: "project")
            case .spawnFailed: Log.warn("offline osascript failed to start", subsystem: "project")
            }
            return nil
        },
        launch: (@Sendable (String, String) -> Bool)? = nil
    ) -> Self {
        // Bind the whole script to the one observed edition (#1984).
        @Sendable func app(_ id: String) -> String { "application id \"\(AppleScriptSafety.escapeForScript(id))\"" }
        return .init(
            openDocuments: {
                // With two Logics running, of one edition or of both, one script reaches only one of
                // them, so the other's documents are unreadable rather than absent.
                guard let logics = running(), logics.count <= 1 else { return nil }
                guard let id = logics.first else { return [] }
                let application = app(id)
                guard let out = script("""
                    if \(application) is not running then error
                    tell \(application)
                        set AppleScript's text item delimiters to linefeed
                        return (path of every document) as text
                    end tell
                    """) else { return nil }
                return out.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
            },
            open: { path in
                guard let logics = running(), logics.count <= 1 else { return false }
                let edition = logics.first ?? target()
                if let launch { return launch(path, edition) }
                if logics.isEmpty {
                    // Retain the bounded cold-start path for ordinary offline edits.
                    return BoundedProcessRunner.run(
                        executable: "/usr/bin/open", arguments: Self.verificationArguments(path, edition: edition),
                        timeout: 30, outputLimitBytes: 4 * 1024
                    ).output?.exitCode == 0
                }
                guard let logic = ProcessUtils.logicProApp(), logic.bundleIdentifier == edition,
                      let url = logic.bundleURL, !logic.isTerminated,
                      script("tell " + app(edition) + " to count documents") == "0" else { return false }
                // Keep the open request's existing 30-second bound even if
                // Launch Services never delivers its completion.
                return await withCheckedContinuation { continuation in
                    let pending = OSAllocatedUnfairLock(initialState: true)
                    @Sendable func complete(_ accepted: Bool) {
                        let first = pending.withLock { waiting in
                            defer { waiting = false }
                            return waiting
                        }
                        if first { continuation.resume(returning: accepted) }
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 30) { complete(false) }
                    NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: url,
                        configuration: Self.openConfiguration(hidden: logic.isHidden),
                        completionHandler: { opened, error in
                            complete(error == nil && opened?.processIdentifier == logic.processIdentifier)
                        })
                }
            },
            frontDocument: {
                guard let logics = running(), logics.count == 1, let id = logics.first else { return nil }
                let application = app(id)
                return script("""
                    if \(application) is not running then error
                    tell \(application)
                        if (count of documents) is 0 then return ""
                        return path of front document as text
                    end tell
                    """).flatMap { $0.isEmpty ? nil : $0 }
            },
            save: { path in
                guard let logics = running() else { return false }
                guard logics.count == 1, let id = logics.first else {
                    Log.warn("offline save: running_count=\(logics.count)", subsystem: "project")
                    return false
                }
                let application = app(id)
                let result = script("""
                    set saveStage to "lookup"
                    try
                      if \(application) is not running then error
                      tell \(application)
                        considering case
                            set wantedPath to "\(AppleScriptSafety.escapeForScript(path))"
                            set matchingDocs to every document whose path is wantedPath
                            if (count of matchingDocs) is not 1 then return "match_count=" & ((count of matchingDocs) as text)
                            set saveStage to "path"
                            set targetDoc to item 1 of matchingDocs
                            if (path of targetDoc as text) is not wantedPath then return "path_mismatch"
                            set saveStage to "save"
                            save targetDoc
                            return "saved"
                        end considering
                      end tell
                    on error number errNum
                        return saveStage & " error=" & (errNum as text)
                    end try
                    """)
                guard result == "saved" else {
                    Log.warn("offline save: \(result ?? "osascript unavailable")", subsystem: "project")
                    return false
                }
                return true
            },
            // The product's own close: by path, once, and never while Logic bounces or has a dialog open.
            close: { path in
                let result = await AccessibilityChannel.closeProject(path: path, saving: false, runtime: .production)
                let object = (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any]
                if object?["state"] as? String == "A" { return nil }
                return (object?["hint"] ?? object?["reason_detail"]) as? String ?? result.message
            },
            // get_state can supply a default 120 when the slider was unreadable.
            liveTempo: { await TransportDispatcher.observedTempo(router: router) },
            sleep: { seconds in try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) },
            watchOpen: {
                #if FAULT_TEST_SEAM
                // The live probe compares its timing with a server that does not watch.
                if ProcessInfo.processInfo.environment["LOGIC_MCP_1906_NO_WATCH"] == "1" { return { nil } }
                #endif
                guard launch == nil, let logic = ProcessUtils.logicProApp(),
                      let watch = OpenWatch(logic: logic) else { return { nil } }
                return { watch.finish() }
            },
            logicVersion: { OfflineVersionGate.installedLogicVersion() },
            flexBounce: { path, start, count in
                await FlexPitchTone.rendered(path, start: start, count: count, router: router)
            }
        )
    }
}
