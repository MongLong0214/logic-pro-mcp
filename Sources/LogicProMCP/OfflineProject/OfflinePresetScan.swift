import Foundation

/// #1906 phase 3: a plug-in's settings (`.pst`) read from disk, with no click and no Logic.
///
/// Factory settings come from the installed Logic's own folders and the shared Application
/// Support folder (`StockPluginCatalog.factorySettingsRoots`); the user's saved settings from
/// `~/Music/Audio Music Apps/Plug-In Settings/<plug-in>`. A plug-in is named by its folder name on
/// disk, which Logic keeps in English whatever its UI language; a localized display name does not
/// match a folder, and the answer then lists the folders there are instead of guessing.
enum OfflinePresetScan {
    static let defaultUserRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Music/Audio Music Apps/Plug-In Settings").path

    struct Roots {
        var factory: [String]
        var user: String

        static func production() -> Roots {
            Roots(factory: StockPluginCatalog.factorySettingsRoots(appPath: LogicProTarget.preferredInstalledApplicationPath()),
                  user: OfflinePresetScan.defaultUserRoot)
        }
    }

    /// Folder names under every root, sorted and distinct.
    static func pluginFolders(_ roots: Roots, fileManager fm: FileManager = .default) -> [String] {
        var names: Set<String> = []
        for root in roots.factory + [roots.user] {
            for name in (try? fm.contentsOfDirectory(atPath: root)) ?? [] where !name.hasPrefix(".") {
                var dir: ObjCBool = false
                if fm.fileExists(atPath: root + "/" + name, isDirectory: &dir), dir.boolValue { names.insert(name) }
            }
        }
        return names.sorted()
    }

    /// Honest-contract JSON: the plug-in's factory and user settings, each with its category
    /// subfolder and the folder it was read from, and whether every walk finished.
    static func scan(plugin: String, roots: Roots = .production(), fileManager fm: FileManager = .default) -> (success: Bool, json: [String: Any]) {
        func refuse(_ error: String, _ hint: String, _ extra: [String: Any] = [:]) -> (Bool, [String: Any]) {
            var j: [String: Any] = ["success": false, "verified": false, "state": "C", "error": error, "hint": hint,
                                    "write_attempted": false, "source": "disk"]
            j.merge(extra) { _, b in b }
            return (false, j)
        }
        guard !plugin.isEmpty, !plugin.contains("/"), plugin != ".", plugin != ".." else {
            return refuse("invalid_params", "plugin must be a plug-in's settings folder name, such as Channel EQ")
        }
        var factory: [StockPluginFactoryPreset] = [], user: [StockPluginFactoryPreset] = []
        var complete = true, found = false
        for (root, isUser) in roots.factory.map({ ($0, false) }) + [(roots.user, true)] {
            let folder = root + "/" + plugin
            var dir: ObjCBool = false
            guard fm.fileExists(atPath: folder, isDirectory: &dir), dir.boolValue else { continue }
            found = true
            let walk = StockPluginCatalog.factoryPresets(in: folder, fileManager: fm)
            complete = complete && walk.complete
            if isUser { user += walk.presets } else { factory += walk.presets }
        }
        guard found else {
            return refuse("element_not_found", "no settings folder named \(plugin); plug-ins are named by their folder on disk, in English whatever Logic's language",
                          ["available_plugins": pluginFolders(roots, fileManager: fm)])
        }
        func rows(_ presets: [StockPluginFactoryPreset]) -> [[String: Any]] {
            presets.map { ["name": $0.name, "category": $0.category as Any? ?? NSNull(), "folder": $0.folder] }
        }
        // A walk that stopped early is reported as partial, never as the whole list.
        return (true, [
            "success": true, "verified": complete, "state": complete ? "A" : "B", "source": "disk",
            "write_attempted": false, "plugin": plugin, "complete": complete,
            "factory_presets": rows(factory), "user_presets": rows(user),
            "preset_count": factory.count + user.count,
        ])
    }
}
