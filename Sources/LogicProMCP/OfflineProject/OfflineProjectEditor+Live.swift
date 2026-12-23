import AppKit
import Foundation

extension OfflineProjectEditor.Session {
    /// Logic through AppleScript by document path, and the product's own transport read for the
    /// live tempo. A read never launches Logic.
    static func live(router: ChannelRouter) -> Self {
        let app = "application id \"com.apple.logic10\""
        @Sendable func run(_ script: String) -> String? {
            guard let out = BoundedProcessRunner.run(
                executable: "/usr/bin/osascript", arguments: ["-e", script],
                timeout: ServerConfig.appleScriptTimeout, outputLimitBytes: 64 * 1024
            ).output, out.exitCode == 0 else { return nil }
            return out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return .init(
            openDocuments: {
                // Two running Logics cannot be told apart by bundle id: AppleScript reaches one of
                // them, so the other's documents are unreadable rather than absent.
                guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.logic10").count <= 1 else {
                    return nil
                }
                guard let out = run("""
                    if \(app) is not running then return ""
                    tell \(app)
                        set AppleScript's text item delimiters to linefeed
                        return (path of every document) as text
                    end tell
                    """) else { return nil }
                return out.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
            },
            open: { path in
                run("tell \(app) to open POSIX file \"\(AppleScriptSafety.escapeForScript(path))\"") != nil
            },
            frontDocument: {
                run("""
                    if \(app) is not running then return ""
                    tell \(app)
                        if (count of documents) is 0 then return ""
                        return path of front document as text
                    end tell
                    """).flatMap { $0.isEmpty ? nil : $0 }
            },
            saveFront: { run("tell \(app) to save front document") != nil },
            // The product's own close: by path, once, and never while Logic bounces or has a dialog open.
            close: { path in
                let result = await AccessibilityChannel.closeProject(path: path, saving: false, runtime: .production)
                let object = (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any]
                if object?["state"] as? String == "A" { return nil }
                return (object?["hint"] ?? object?["reason_detail"]) as? String ?? result.message
            },
            liveTempo: {
                let result = await router.route(operation: "transport.get_state")
                guard result.isSuccess, let data = result.message.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
                return (object["tempo"] as? NSNumber)?.doubleValue
            },
            sleep: { seconds in try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) },
            logicVersion: { OfflineVersionGate.installedLogicVersion() }
        )
    }
}
