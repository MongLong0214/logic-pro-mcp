import Foundation

extension OfflineProjectEditor.Session {
    static func verificationArguments(_ path: String, edition: String) -> [String] {
        ["-g"] + AppleScriptSafety.openArguments(for: URL(fileURLWithPath: path), bundleID: edition)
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
        launch: @escaping @Sendable (String, String) -> Bool = { path, edition in
            guard let out = BoundedProcessRunner.run(
                executable: "/usr/bin/open",
                arguments: OfflineProjectEditor.Session.verificationArguments(path, edition: edition),
                timeout: 30, outputLimitBytes: 4 * 1024
            ).output else { return false }
            return out.exitCode == 0
        }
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
            // open(1), as project.open does. An Apple event to a Logic that is not running waits until Logic has
            // started, longer than a script may take, so the edit was refused and Logic left without the project.
            open: { path in
                guard let logics = running(), logics.count <= 1 else { return false }
                return launch(path, logics.first ?? target())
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
            logicVersion: { OfflineVersionGate.installedLogicVersion() },
            flexBounce: { path, start, count in
                await FlexPitchTone.rendered(path, start: start, count: count, router: router)
            }
        )
    }
}
