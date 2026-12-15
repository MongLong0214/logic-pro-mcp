// Both probes must read the same launch of the installed app. Persist a digest,
// never a local path, PID or launch timestamp, in the census evidence.
import AppKit
import ApplicationServices
import CryptoKit
import Darwin
import Foundation

struct LogicProbeIdentity: Equatable {
    let version: String
    let build: String
    let process: String

    /// In an AX path only a real component boundary can introduce "/AX".
    /// Match census_evidence.path_text, including literal percent escapes.
    static func pathText(_ text: String) -> String {
        text.replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "[", with: "%5B")
            .replacingOccurrences(of: "]", with: "%5D")
            .replacingOccurrences(of: "{", with: "%7B")
            .replacingOccurrences(of: "}", with: "%7D")
            .replacingOccurrences(of: "\n", with: "%0A")
            .replacingOccurrences(of: "\r", with: "%0D")
            .replacingOccurrences(of: "/AX", with: "%2FAX")
    }

    static func pathTitle(_ title: String?) -> String {
        title.map { "[\(pathText($0))]" } ?? ""
    }

    static func pathDetail(_ description: String?, identifier: @autoclosure () -> String?) -> String {
        if let description, !description.isEmpty { return pathTitle(String(description.prefix(28))) }
        if let value = identifier(), !value.isEmpty { return "{\(pathText(String(value.prefix(28))))}" }
        return ""
    }

    static func refuse(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(2)
    }

    static func matchesFixture(_ document: String?, expected: URL) -> Bool {
        guard let document, !document.isEmpty, expected.pathExtension == "logicx" else { return false }
        let actual: URL
        if document.hasPrefix("/") {
            actual = URL(fileURLWithPath: document, isDirectory: true)
        } else {
            guard let url = URL(string: document), url.isFileURL, url.query == nil, url.fragment == nil,
                  url.user == nil, url.password == nil, url.port == nil,
                  ["", "localhost"].contains(url.host ?? "") else { return false }
            actual = url
        }
        return actual.path.utf8.elementsEqual(expected.path.utf8)
    }

    static var fixture: URL {
        let name = ProcessInfo.processInfo.environment["LPM_LOCALE_FIXTURE"]
            ?? NSHomeDirectory() + "/.hermes/cache/logic-cto/impl-logic13/R11/fixture/QualFixtureR11.logicx"
        return URL(fileURLWithPath: name, isDirectory: true)
    }

    static func children(
        inventory: Bool, retry: ((inout CFArray?) -> AXError)? = nil,
        read: (inout CFTypeRef?) -> AXError
    ) -> [AXUIElement]? {
        var raw: CFTypeRef?
        switch read(&raw) {
        case .success: return raw as? [AXUIElement]
        case .attributeUnsupported, .noValue: return inventory ? nil : []
        case .failure:
            // Logic can advertise AXChildren yet fail its scalar read. The batch
            // reply distinguishes a missing value from an unreadable subtree.
            var values: CFArray?
            guard raw == nil, let retry, retry(&values) == .success,
                  let items = values as? [AnyObject], items.count == 1 else { return nil }
            let value = items[0]
            if let children = value as? [AnyObject] {
                guard !inventory || !children.isEmpty,
                      children.allSatisfy({ CFGetTypeID($0) == AXUIElementGetTypeID() }) else { return nil }
                return children as? [AXUIElement]
            }
            guard !inventory, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
            let wrapped = value as! AXValue
            var error = AXError.success
            guard AXValueGetType(wrapped) == .axError, AXValueGetValue(wrapped, .axError, &error),
                  error == .noValue else { return nil }
            return []
        default: return nil
        }
    }

    // Only a direct command path can supply menu evidence. AppKit also places
    // view content under menus. Never read its text. If it hides a command,
    // another surface or an unreadable branch, refuse the whole inventory.
    static func menuEntries<Item>(
        _ items: [Item], below parent: String, read: (Item, String, inout CFTypeRef?) -> AXError
    ) -> [Item]? {
        let expected: String
        switch parent {
        case "AXMenuBar": expected = "AXMenuBarItem"
        case "AXMenuBarItem", "AXMenuItem": expected = "AXMenu"
        case "AXMenu": expected = "AXMenuItem"
        default: return nil
        }

        let keys = ["AXMenuItemCmdChar", "AXMenuItemCmdModifiers", "AXMenuItemCmdVirtualKey",
                    "AXMenuItemCmdGlyph", "AXMenuItemMarkChar"]
        func absent(_ item: Item, _ fields: [String]) -> Bool {
            fields.allSatisfy { field in
                var value: CFTypeRef?
                let status = read(item, field, &value)
                return (status == .noValue || status == .attributeUnsupported) && value == nil
            }
        }
        var result: [Item] = []
        func inspect(_ item: Item, depth: Int) -> Bool {
            var role: CFTypeRef?
            let status = read(item, "AXRole", &role)
            if status == .noValue && parent != "AXMenuBar" {
                // A role-less leaf needs positive evidence that it is empty.
                guard role == nil, absent(item, keys),
                      absent(item, ["AXTitle", "AXDescription", "AXHelp", "AXValue", "AXIdentifier",
                                    "AXEnabled", "AXSubrole"]) else { return false }
                let descendants = children(inventory: true) { read(item, "AXChildren", &$0) }
                return descendants?.isEmpty == true && read(item, "AXRole", &role) == .noValue && role == nil
            }
            guard status == .success, let name = role as? String, name.hasPrefix("AX"), name.count > 2 else { return false }
            if name == expected && depth == 0 {
                result.append(item)
                return true
            }
            guard parent != "AXMenuBar", depth < 32, !isSurface(name),
                  !["AXApplication", "AXSystemWide", "AXMenuBar", "AXMenuBarItem", "AXMenuItem"].contains(name),
                  absent(item, keys) else { return false }
            var raw: CFTypeRef?
            guard read(item, "AXChildren", &raw) == .success, let nested = raw as? [Item],
                  nested.allSatisfy({ inspect($0, depth: depth + 1) }) else { return false }
            var confirmed: CFTypeRef?
            return read(item, "AXRole", &confirmed) == .success && confirmed as? String == name
        }
        return items.allSatisfy { inspect($0, depth: 0) } ? result : nil
    }

    static func menuEntries(_ items: [AXUIElement], below parent: String) -> [AXUIElement]? {
        menuEntries(items, below: parent) { AXUIElementCopyAttributeValue($0, $1 as CFString, &$2) }
    }

    static func isSurface(_ role: String) -> Bool {
        ["AXWindow", "AXSheet", "AXMenu", "AXAlert", "AXDialog", "AXPopover"].contains(role)
    }

    static func isFixture(_ window: AXUIElement) -> Bool {
        let expected = fixture
        var document: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &document) == .success,
              matchesFixture(document as? String, expected: expected) else { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: expected.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    static func windowReadFailure(_ status: AXError) -> String {
        status == .apiDisabled
            ? "Accessibility access is disabled for the probe"
            : "Cannot inspect the open project"
    }

    static func fixtureWindow(in app: AXUIElement) -> AXUIElement {
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw)
        guard status == .success, let windows = raw as? [AXUIElement] else {
            refuse(windowReadFailure(status))
        }
        let projects = windows.filter(isFixture)
        guard projects.count == 1, let window = projects.first else {
            refuse("Expected the configured fixture document")
        }
        return window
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
        return Self(version: version, build: build, process: "vnode-v1:" + process)
    }

    func confirm(_ app: NSRunningApplication) {
        guard self == Self.read(app), Self.running().processIdentifier == app.processIdentifier else {
            Self.refuse("Logic Pro changed during the census")
        }
    }
}
