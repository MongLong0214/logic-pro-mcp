// Both probes must read the same launch of the installed app. Persist a digest,
// never a local path, PID or launch timestamp, in the census evidence.
import AppKit
import CryptoKit
import Darwin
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

    /// The pathname and plist can describe a newer installation than a still-running
    /// Mach-O image. Compare the first executable mapping's actual vnode with stat.
    /// Refuse an incomplete query instead of guessing from the pathname.
    static func mappedImage(pid: pid_t, executable: URL) -> String? {
        var installed = stat()
        guard lstat(executable.path, &installed) == 0,
              installed.st_mode & S_IFMT == S_IFREG else { return nil }
        var address: UInt64 = 0
        var region = proc_regionwithpathinfo()
        let size = Int32(MemoryLayout.size(ofValue: region))
        for _ in 0..<32 {
            guard proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, address, &region, size) == size else { return nil }
            let mapping = region.prp_prinfo
            if mapping.pri_protection & UInt32(VM_PROT_EXECUTE) != 0 {
                let loaded = region.prp_vip.vip_vi.vi_stat
                guard loaded.vst_dev == UInt32(bitPattern: installed.st_dev),
                      loaded.vst_ino != 0, loaded.vst_ino == installed.st_ino,
                      loaded.vst_ctime == installed.st_ctimespec.tv_sec,
                      loaded.vst_ctimensec == installed.st_ctimespec.tv_nsec else { return nil }
                return "\(loaded.vst_dev):\(loaded.vst_ino):\(loaded.vst_ctime):\(loaded.vst_ctimensec)"
            }
            let (next, overflow) = mapping.pri_address.addingReportingOverflow(mapping.pri_size)
            guard !overflow, next > address else { return nil }
            address = next
        }
        return nil
    }

    static func read(_ app: NSRunningApplication) -> Self {
        let installed = URL(fileURLWithPath: "/Applications/Logic Pro.app", isDirectory: true)
        guard !app.isTerminated, let launched = app.launchDate,
              let url = app.bundleURL?.resolvingSymlinksInPath(),
              url.path == installed.resolvingSymlinksInPath().path,
              let executable = app.executableURL?.resolvingSymlinksInPath(),
              executable.deletingLastPathComponent().path == url.appendingPathComponent("Contents/MacOS").path,
              let image = mappedImage(pid: app.processIdentifier, executable: executable) else {
            refuse("The running Logic Pro must be the installed app")
        }
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let info = try? PropertyListSerialization.propertyList(from: Data(contentsOf: plist),
                                                                      format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == app.bundleIdentifier,
              info["CFBundleExecutable"] as? String == executable.lastPathComponent,
              let version = info["CFBundleShortVersionString"] as? String,
              let build = info["CFBundleVersion"] as? String,
              let modified = try? plist.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              modified <= launched,
              let changed = try? plist.resourceValues(forKeys: [.attributeModificationDateKey]).attributeModificationDate,
              changed <= launched,
              mappedImage(pid: app.processIdentifier, executable: executable) == image else {
            refuse("Cannot bind this launch of Logic Pro to its version and build")
        }
        let key = "\(app.processIdentifier):\(launched.timeIntervalSince1970.bitPattern):\(version):\(build):\(image)"
        let process = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return Self(version: version, build: build, process: process)
    }

    func confirm(_ app: NSRunningApplication) {
        guard self == Self.read(app), Self.running().processIdentifier == app.processIdentifier else {
            Self.refuse("Logic Pro changed during the census")
        }
    }
}
