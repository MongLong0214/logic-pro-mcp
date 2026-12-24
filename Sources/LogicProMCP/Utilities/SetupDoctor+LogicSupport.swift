import AppKit
import Foundation

extension SetupDoctor {
    static func staticVersion(fromStringsOutput output: String) -> StaticVersionResult {
        let markerPrefix = "LOGIC_PRO_MCP_VERSION="
        let markerVersions = output
            .split(separator: "\n")
            .compactMap { line -> String? in
                let value = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard value.hasPrefix(markerPrefix) else { return nil }
                let version = String(value.dropFirst(markerPrefix.count))
                return Self.SemanticVersion(version)?.normalizedCore
            }
        if let marker = markerVersions.first {
            return .version(marker)
        }

        var versions: [String] = []
        for line in output.split(separator: "\n") {
            let value = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let version = Self.SemanticVersion(value), version.major > 0 else {
                continue
            }
            if !versions.contains(version.normalizedCore) {
                versions.append(version.normalizedCore)
            }
        }
        return versions.count == 1 ? .version(versions[0]) : .indeterminate(versions)
    }


    /// The app this server will drive, or nil when no supported Logic variant is installed.
    ///
    /// Both desktop Logic Pro and Logic Pro Creator Studio are supported (owner decision
    /// 2026-12-21). `target` is the edition the server drives now (forced, in front, or running);
    /// without one, desktop wins regardless of array order. An unrelated bundle is never returned.
    static func preferredLogicApp(_ apps: [LogicAppInfo], target: String? = nil) -> LogicAppInfo? {
        if let target, let app = apps.first(where: { $0.bundleID == target }) { return app }
        for variant in [LogicProVariant.desktop, .creatorStudio] {
            if let app = apps.first(where: {
                $0.path == variant.defaultInstallPath && $0.bundleID == variant.bundleID
            }) ?? apps.first(where: { $0.bundleID == variant.bundleID })
                ?? apps.first(where: { $0.path == variant.defaultInstallPath }) {
                return app
            }
        }
        return nil
    }


    static func preferredReadableLogicApp(_ apps: [LogicAppInfo], target: String? = nil) -> LogicAppInfo? {
        let readable = supportedLogicApps(apps).filter { $0.readable && $0.version != nil }
        return preferredLogicApp(readable, target: target)
    }


    static func supportedLogicApps(_ apps: [LogicAppInfo]) -> [LogicAppInfo] {
        apps.filter { app in
            guard let bundleID = app.bundleID else { return app.readable }
            return LogicProTarget.isKnownBundleID(bundleID)
        }
    }


    static func logicVariantLabel(for bundleID: String?) -> String? {
        guard let bundleID else { return nil }
        return LogicProVariant.from(bundleID: bundleID)?.rawValue
    }


    static func logicVariantDisplayName(for bundleID: String?) -> String {
        LogicProVariantPolicy.processName(forBundleID: bundleID)
    }


    static func productionLogicAppCandidatePaths() -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return LogicProVariant.knownVariants.flatMap { variant in
            [
                variant.defaultInstallPath,
                "\(home)/Applications/\(URL(fileURLWithPath: variant.defaultInstallPath).lastPathComponent)",
            ]
        }
    }


    static func productionLogicApps() -> [LogicAppInfo] {
        var byPath: [String: LogicAppInfo] = [:]

        for path in productionLogicAppCandidatePaths() {
            if let info = logicAppInfo(at: path) {
                byPath[path] = info
            }
        }

        for variant in LogicProTarget.knownVariants {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: variant.bundleID) else {
                continue
            }
            let path = url.path
            if byPath[path] == nil, let info = logicAppInfo(at: path) {
                byPath[path] = info
            }
        }

        return byPath.values.sorted { $0.path < $1.path }
    }


    static func logicAppInfo(at path: String) -> LogicAppInfo? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        let infoURL = URL(fileURLWithPath: path).appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: infoURL),
              let plist = try? PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
              ) as? [String: Any] else {
            return LogicAppInfo(path: path, version: nil, bundleID: nil, readable: false)
        }
        return LogicAppInfo(
            path: path,
            version: plist["CFBundleShortVersionString"] as? String,
            bundleID: plist["CFBundleIdentifier"] as? String,
            readable: plist["CFBundleShortVersionString"] as? String != nil
        )
    }
}
