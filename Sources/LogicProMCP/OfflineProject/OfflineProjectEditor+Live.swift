import AppKit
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
        running: @escaping @Sendable () -> [String] = {
            LogicProTarget.knownBundleIDs.flatMap { id in
                NSRunningApplication.runningApplications(withBundleIdentifier: id).map { _ in id }
            }
        },
        target: @escaping @Sendable () -> String = { LogicProTarget.current.bundleID },
        script: @escaping @Sendable (String) -> String? = { source in
            guard let out = BoundedProcessRunner.run(
                executable: "/usr/bin/osascript", arguments: ["-e", source],
                timeout: ServerConfig.appleScriptTimeout, outputLimitBytes: 64 * 1024
            ).output, out.exitCode == 0 else { return nil }
            return out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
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
        // A script that names an edition that is not installed does not even compile (#1984).
        @Sendable func edition() -> String { running().first ?? target() }
        @Sendable func app() -> String { "application id \"\(AppleScriptSafety.escapeForScript(edition()))\"" }
        return .init(
            openDocuments: {
                // With two Logics running, of one edition or of both, one script reaches only one of
                // them, so the other's documents are unreadable rather than absent.
                let logics = running()
                guard logics.count <= 1 else { return nil }
                guard !logics.isEmpty else { return [] }
                guard let out = script("""
                    if \(app()) is not running then return ""
                    tell \(app())
                        set AppleScript's text item delimiters to linefeed
                        return (path of every document) as text
                    end tell
                    """) else { return nil }
                return out.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
            },
            // open(1), as project.open does. An Apple event to a Logic that is not running waits until Logic has
            // started, longer than a script may take, so the edit was refused and Logic left without the project.
            open: { path in launch(path, edition()) },
            frontDocument: {
                script("""
                    if \(app()) is not running then return ""
                    tell \(app())
                        if (count of documents) is 0 then return ""
                        return path of front document as text
                    end tell
                    """).flatMap { $0.isEmpty ? nil : $0 }
            },
            save: { path in
                guard running().count == 1 else { return false }
                return script("""
                    tell \(app())
                        considering case
                            set wantedPath to "\(AppleScriptSafety.escapeForScript(path))"
                            set matchingDocs to every document whose path is wantedPath
                            if (count of matchingDocs) is not 1 then return "refused"
                            set targetDoc to item 1 of matchingDocs
                            if (path of targetDoc as text) is not wantedPath then return "refused"
                            save targetDoc
                            return "saved"
                        end considering
                    end tell
                    """) == "saved"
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
