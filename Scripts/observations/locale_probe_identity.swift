// Both probes must read the same launch of the installed app. Persist a digest,
// never a local path, PID or launch timestamp, in the census evidence.
import AppKit
import CryptoKit
import Foundation

struct LogicProbeIdentity: Equatable {
    let version: String
    let build: String
    let process: String

    static func refuse(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(2)
    }

    static func running() -> NSRunningApplication {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.logic10")
        guard apps.count == 1, let app = apps.first else {
            refuse("Exactly one running Logic Pro is required")
        }
        return app
    }

    static func read(_ app: NSRunningApplication) -> Self {
        let installed = URL(fileURLWithPath: "/Applications/Logic Pro.app", isDirectory: true)
        guard !app.isTerminated, let launched = app.launchDate,
              let url = app.bundleURL?.resolvingSymlinksInPath(),
              url.path == installed.resolvingSymlinksInPath().path,
              let executable = app.executableURL?.resolvingSymlinksInPath(),
              executable.path.hasPrefix(url.appendingPathComponent("Contents/MacOS").path + "/") else {
            refuse("The running Logic Pro must be the installed app")
        }
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let info = try? PropertyListSerialization.propertyList(from: Data(contentsOf: plist),
                                                                      format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == app.bundleIdentifier,
              let version = info["CFBundleShortVersionString"] as? String,
              let build = info["CFBundleVersion"] as? String,
              let modified = try? plist.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              modified <= launched else {
            refuse("Cannot bind this launch of Logic Pro to its version and build")
        }
        let key = "\(app.processIdentifier):\(launched.timeIntervalSince1970.bitPattern):\(version):\(build)"
        let process = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return Self(version: version, build: build, process: process)
    }

    func confirm(_ app: NSRunningApplication) {
        guard self == Self.read(app), Self.running().processIdentifier == app.processIdentifier else {
            Self.refuse("Logic Pro changed during the census")
        }
    }
}
