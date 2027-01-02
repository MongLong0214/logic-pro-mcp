import ApplicationServices
import Foundation
import os

/// The name Logic shows for a patch file, in the Browser's rows and on a strip's Setting button: the value its Library
/// keeps under `InsP/<file name>` in `Library.bundle/ContentDatabaseV02.db/<language>.lproj/Item.strings`, for the
/// language of Logic's menus. In 13.0.1 Simplified and Traditional Chinese translate 7711 and 7717 of the 7728 names
/// ("Punchy Bottom" is 重击底部 and 寬闊底部); the other eight languages keep the file's name, but for five files that
/// every language, English too, shows corrected ("Magnetic Degredation" as "Magnetic Degradation"). A file that is
/// not in the table, one of the user's own, shows its own name.
enum PatchNames {
    static let folders = ["en-US": "en", "ko-KR": "ko", "ja-JP": "ja", "de-DE": "de", "es-ES": "es", "fr-FR": "fr",
                          "it-IT": "it", "pt-BR": "pt", "zh-CN": "zh_CN", "zh-TW": "zh_TW"]
    private static let read = OSAllocatedUnfairLock<[String: [String: String]]>(initialState: [:])

    /// File name to shown name; nil when the language is unknown or the table cannot be read.
    static func table(locale: String?, app: String = LogicProTarget.preferredInstalledApplicationPath()) -> [String: String]? {
        guard let locale, let folder = folders[locale] else { return nil }
        let path = app + "/Contents/Resources/Library.bundle/ContentDatabaseV02.db/\(folder).lproj/Item.strings"
        if let known = read.withLock({ $0[path] }) { return known }
        guard let data = FileManager.default.contents(atPath: path),
              let strings = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: String] else { return nil }
        let names = Dictionary(strings.compactMap { key, value in key.hasPrefix("InsP/") ? (String(key.dropFirst(5)), value) : nil },
                               uniquingKeysWith: { first, _ in first })
        read.withLock { $0[path] = names }
        return names
    }

    /// The order of the Browser's Name column: the standard comparison in the language of Logic's menus, not in the
    /// server's. Measured on 13.0.1 zh-CN, 2027-01-01: all 5831 names keep Logic's order under zh-Hans (digits by value,
    /// Han by pinyin, Latin after Han), while the comparison of a Korean Mac descends 2514 times.
    static func compare(_ a: String, _ b: String, in collation: Locale) -> ComparisonResult {
        a.compare(b, options: [.caseInsensitive, .numeric, .widthInsensitive, .forcedOrdering], range: nil, locale: collation)
    }
}

/// Logic 13's Browser, as far as loading one patch needs it.
///
/// Measured on 13.0 (7801), ko: View > Browser shows an AXTable of every patch. A text written to the search
/// field filters once the field gets AXConfirm; it then stands in the panel as a button described with that
/// text, and pressing the button takes the filter away. About 1000 rows can remain, sorted by Logic's own relevance:
/// the exact name was mostly among the first 14, once at 471, and for a few patches not there at all. AXSelected on the row loads the patch on the selected track while "replace on selection" is on, and
/// the track takes the patch's name, unless the user named it: then the track keeps his name, and only the
/// Setting button of its channel strip shows the patch. A row shows no folder.
struct PatchBrowser {
    /// The setting a strip shows: the description of its Setting button. Italian, Portuguese and Traditional Chinese
    /// Logic publishes no help; there it is the only button after the EQ that is neither the gain reduction meter nor
    /// a Library indicator (the same order with help in English, 13.0.1, 2027-01-01).
    static func setting(of strip: AXUIElement, runtime: AXHelpers.Runtime) -> String? {
        let children = AXHelpers.getChildren(strip, runtime: runtime)
        let buttons = children.filter { AXHelpers.getRole($0, runtime: runtime) == "AXButton" }
        let helps = buttons.map { (AXHelpers.getAttribute($0, "AXHelp", runtime: runtime) as String?) ?? "" }
        var found: [String] = []
        if helps.contains(where: { !$0.isEmpty }) {
            found = zip(buttons, helps).filter { AXLocalePolicy.patchBrowserSetting.hasPrefixAny($1) }
                .map { AXHelpers.getDescription($0.0, runtime: runtime) ?? "" }
        } else {
            let names = buttons.map { AXHelpers.getDescription($0, runtime: runtime) ?? "" }
            guard let eq = names.lastIndex(where: { AXLocalePolicy.mixerEQButton.matches($0, mode: .exactStrict) }) else { return nil }
            found = names[(eq + 1)...].filter {
                !AXLocalePolicy.mixerGainReductionMeterControl.matches($0) && !AXLocalePolicy.mixerLibraryIndicator.hasPrefixAny($0)
            }
        }
        return found.count == 1 && !found[0].isEmpty ? found[0] : nil
    }

    let panel: AXUIElement, table: AXUIElement, field: AXUIElement, replaceSwitch: AXUIElement
    private let runtime: AXHelpers.Runtime

    static let replaceIdentifier = "replaceOnSelectionButton"
    static let clearFiltersIdentifier = "xmark.circle.fill"
    private static let lists: Set<String> = [kAXTableRole as String, kAXBrowserRole as String, kAXOutlineRole as String, kAXListRole as String]

    /// Elements below `root`, without entering a list: the Browser's table alone has thousands of rows.
    static func elements(below root: AXUIElement, depth: Int = 12, runtime: AXHelpers.Runtime) -> [AXUIElement] {
        guard depth > 0 else { return [] }
        return AXHelpers.getChildren(root, runtime: runtime).flatMap { child -> [AXUIElement] in
            lists.contains(AXHelpers.getRole(child, runtime: runtime) ?? "") ? [child]
                : [child] + elements(below: child, depth: depth - 1, runtime: runtime)
        }
    }

    static func number(_ element: AXUIElement, runtime: AXHelpers.Runtime) -> Int? {
        (AXHelpers.getAttribute(element, kAXValueAttribute as String, runtime: runtime) as NSNumber?)?.intValue
    }

    /// The open panel: the group that holds the replace switch, with its search field and its table.
    init?(in window: AXUIElement, runtime: AXHelpers.Runtime) {
        guard let toggle = Self.elements(below: window, runtime: runtime).first(where: { AXHelpers.getIdentifier($0, runtime: runtime) == Self.replaceIdentifier }),
              let panel: AXUIElement = AXHelpers.getAttribute(toggle, kAXParentAttribute as String, runtime: runtime),
              let field = AXHelpers.getChildren(panel, runtime: runtime).first(where: { AXHelpers.getRole($0, runtime: runtime) == kAXTextFieldRole as String }),
              let table = Self.elements(below: panel, runtime: runtime).first(where: { AXHelpers.getRole($0, runtime: runtime) == kAXTableRole as String }) else { return nil }
        self.panel = panel; self.table = table; self.field = field; replaceSwitch = toggle; self.runtime = runtime
    }

    // LB-192. AXRows contains two empty end caps. Never materialize the
    // 5,833-element array for a point lookup.
    struct Rows {
        let count: (AXUIElement) -> Int
        let row: (AXUIElement, Int) -> AXUIElement?
        static var live: Rows {
            Rows(count: { table in
                var n = 0
                return AXUIElementGetAttributeValueCount(table, kAXRowsAttribute as CFString, &n) == .success ? n : 0
            }, row: { table, index in
                var result: CFArray?
                guard AXUIElementCopyAttributeValues(table, kAXRowsAttribute as CFString, index, 1, &result) == .success
                else { return nil }
                return (result as? [AXUIElement])?.first
            })
        }
    }

    var more: AXUIElement? {
        let matches = buttons.filter { AXLocalePolicy.patchBrowserMore.matches(description($0)) }
        return matches.count == 1 ? matches[0] : nil
    }
    var categories: [AXUIElement] {
        let labels = [AXLocalePolicy.patchBrowserAll, AXLocalePolicy.patchBrowserLoops, AXLocalePolicy.patchBrowserInstruments,
                      AXLocalePolicy.patchBrowserEffects, AXLocalePolicy.patchBrowserPresets]
        return Self.elements(below: panel, runtime: runtime).filter { control in
            guard AXHelpers.getRole(control, runtime: runtime) == "AXCheckBox" else { return false }
            let label = description(control)
            return labels.contains(where: { $0.matches(label) })
        }
    }
    func description(_ e: AXUIElement) -> String { AXHelpers.getDescription(e, runtime: runtime) ?? "" }
    func press(_ e: AXUIElement) -> Bool { AXHelpers.performAction(e, kAXPressAction as String, runtime: runtime) }

    // Only confirmed text searches can be recreated by AXConfirm. Require
    // the removable chip controls and refuse unidentified filters.
    var chips: [String]? {
        let controls = buttons
        guard controls.contains(where: { AXHelpers.getIdentifier($0, runtime: runtime) == Self.clearFiltersIdentifier }) else { return [] }
        let labels = controls.map { description($0) }
        let fixed = [AXLocalePolicy.patchBrowserMore, AXLocalePolicy.patchBrowserSearch, AXLocalePolicy.patchBrowserCancel,
                     AXLocalePolicy.patchBrowserClear, AXLocalePolicy.patchBrowserAdd]
        let names = labels.filter { label in
            !label.isEmpty && !AXLocalePolicy.patchBrowserSoundLibrary.hasPrefixAny(label) &&
            !fixed.contains(where: { $0.matches(label) })
        }
        guard !names.isEmpty, names.count == Set(names).count,
              names.count == labels.filter({ AXLocalePolicy.patchBrowserCancel.matches($0) }).count else { return nil }
        return names
    }

    struct Sort: Equatable {
        let key: String
        let direction: String?
    }
    // The More menu also contains a Name item under Show Columns.
    // Only inspect direct children of Sort By.
    enum SortError: Error { case ambiguousTarget }
    /// The sort that is shown, and whether an item was pressed to come nearer to `desired` (Name when nil). Logic
    /// builds the list and the More button anew after a press, so the caller takes both again before the next look.
    func sort(_ more: AXUIElement, app: AXUIElement, window: AXUIElement,
              to desired: Sort? = nil) async throws -> (found: Sort, pressed: Bool)? {
        func children(_ e: AXUIElement) -> [AXUIElement] { AXHelpers.getChildren(e, runtime: runtime) }
        let known = [AXLocalePolicy.patchBrowserName, AXLocalePolicy.patchBrowserRelevance,
                     AXLocalePolicy.patchBrowserAscending, AXLocalePolicy.patchBrowserDescending]
        func title(_ e: AXUIElement) -> String {
            let raw = AXHelpers.getTitle(e, runtime: runtime) ?? ""
            return known.first(where: { $0.labels.contains(raw) })?.canonical ?? raw
        }
        // Menu attachments can be siblings of any ancestor of More. Never
        // descend through the window's content tables to discover them.
        var hosts = [more, panel, window, app]
        var parent = more
        for _ in 0..<12 {
            guard let next: AXUIElement = AXHelpers.getAttribute(parent, "AXParent", runtime: runtime),
                  !CFEqual(next, window) else { break }
            if !CFEqual(next, panel) { hosts.append(next) }
            parent = next
        }
        func marked(_ e: AXUIElement) -> Bool {
            let mark: String? = AXHelpers.getAttribute(e, "AXMenuItemMarkChar", runtime: runtime)
            return !(mark ?? "").isEmpty
        }
        do {
            let began = ProcessInfo.processInfo.systemUptime
            guard press(more) else {
                Log.info("patch_sort more_press_failed", subsystem: "ax")
                return nil
            }
            var root: AXUIElement?
            var items: [AXUIElement] = []
            var ambiguous = false
            var seenHosts = Set<Int>()
            var groupCount = 0, submenuCount = 0
            let foundName = await AccessibilityChannel.waitForEffect(1.0) {
                root = nil
                items = []
                for (host, element) in hosts.enumerated() {
                    for menu in children(element) where AXHelpers.getRole(menu, runtime: runtime) == "AXMenu" {
                        seenHosts.insert(host)
                        if let root, CFEqual(root, menu) { continue }
                        let groups = children(menu).filter { AXLocalePolicy.patchBrowserSortBy.matches(title($0)) }
                        groupCount = max(groupCount, groups.count)
                        guard let group = groups.first else { continue }
                        guard root == nil, groups.count == 1 else {
                            ambiguous = true
                            return true
                        }
                        guard AXHelpers.getRole(group, runtime: runtime) == "AXMenuItem" else { continue }
                        root = menu
                        let submenus = children(group).filter { AXHelpers.getRole($0, runtime: runtime) == "AXMenu" }
                        submenuCount = max(submenuCount, submenus.count)
                        guard submenus.count == 1 else { continue }
                        items = children(submenus[0]).filter { AXHelpers.getRole($0, runtime: runtime) == "AXMenuItem" }
                    }
                }
                return items.contains(where: { title($0) == AXLocalePolicy.patchBrowserName.canonical })
            }
            // Host 0 is More, 1 the panel, 2 the window, 3 the application,
            // and 4+ the intervening ancestors. Never log user menu titles.
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - began) * 1000)
            Log.info("patch_sort ms=\(elapsed) hosts=\(seenHosts.sorted()) groups=\(groupCount) " +
                     "submenus=\(submenuCount) items=\(items.count) name=\(foundName && !ambiguous) ambiguous=\(ambiguous)", subsystem: "ax")
            guard !ambiguous else { throw SortError.ambiguousTarget }
            guard let root else { return nil }
            let names = items.filter { title($0) == AXLocalePolicy.patchBrowserName.canonical }
            guard names.count == 1 else {
                _ = AXHelpers.performAction(root, "AXCancel", runtime: runtime)
                if names.isEmpty { return nil }
                throw SortError.ambiguousTarget
            }
            let checked = items.filter { marked($0) }.map { title($0) }
            let directions = [AXLocalePolicy.patchBrowserAscending.canonical, AXLocalePolicy.patchBrowserDescending.canonical]
            let keys = checked.filter { !directions.contains($0) }
            let order = checked.filter { directions.contains($0) }
            Log.info("Browser Sort By marked=\(checked) items=\(items.count)", subsystem: "ax")
            if keys.count == 1, order.count <= 1 {
                let current = Sort(key: keys[0], direction: order.first)
                let target = desired ?? Sort(key: AXLocalePolicy.patchBrowserName.canonical, direction: nil)
                let next = current.key != target.key ? target.key : target.direction
                if next == nil || current == target || (desired == nil && current.key == AXLocalePolicy.patchBrowserName.canonical) {
                    guard AXHelpers.performAction(root, "AXCancel", runtime: runtime) else { return nil }
                    return (current, false)
                }
                let candidates = items.filter { title($0) == next }
                guard candidates.count <= 1 else {
                    _ = AXHelpers.performAction(root, "AXCancel", runtime: runtime)
                    throw SortError.ambiguousTarget
                }
                if let chosen = candidates.first,
                   AXHelpers.getAttribute(chosen, "AXEnabled", runtime: runtime) as Bool? == true, press(chosen) {
                    return (current, true)
                }
            }
            _ = AXHelpers.performAction(root, "AXCancel", runtime: runtime)
            return nil
        }
    }

    var rows: [AXUIElement] { AXHelpers.getAttribute(table, kAXRowsAttribute as String, runtime: runtime) ?? [] }
    var replaces: Bool? { Self.number(replaceSwitch, runtime: runtime).map { $0 == 1 } }
    var searchText: String? { AXHelpers.getAttribute(field, kAXValueAttribute as String, runtime: runtime) }
    /// The button that stands for a confirmed search.
    func filterButtons(_ text: String) -> [AXUIElement] {
        buttons.filter { AXHelpers.getDescription($0, runtime: runtime) == text }
    }
    var isFiltered: Bool { buttons.contains { AXHelpers.getIdentifier($0, runtime: runtime) == Self.clearFiltersIdentifier } }
    private var buttons: [AXUIElement] {
        Self.elements(below: panel, runtime: runtime).filter { AXHelpers.getRole($0, runtime: runtime) == kAXButtonRole as String }
    }

    // Logic also sorts by relevance. Only bisect a named column that
    // explicitly advertises its ordering. A miss falls back to exact reads.
    var ascendingNames: Bool? {
        let columns: [AXUIElement] = AXHelpers.getAttribute(table, kAXColumnsAttribute, runtime: runtime) ?? []
        for column in columns {
            guard let direction: String = AXHelpers.getAttribute(column, kAXSortDirectionAttribute, runtime: runtime),
                  direction == kAXAscendingSortDirectionValue as String || direction == kAXDescendingSortDirectionValue as String
            else { continue }
            let header: AXUIElement? = AXHelpers.getAttribute(column, kAXHeaderAttribute, runtime: runtime)
            let title = AXHelpers.getTitle(column, runtime: runtime) ?? header.flatMap { AXHelpers.getTitle($0, runtime: runtime) }
            guard AXLocalePolicy.patchBrowserName.matches(title) else { return nil }
            return direction == kAXAscendingSortDirectionValue as String
        }
        return nil
    }

    func exactMatches(_ patch: String, rows: [AXUIElement], ascending: Bool?, collation: Locale = .current, scanned: inout Int,
                      unreadable: inout Int, permitted: () -> Bool) -> [Int] {
        func read(_ i: Int) -> String? {
            guard permitted() else { return nil }
            scanned += 1
            let value = name(of: rows[i])
            if value == nil { unreadable += 1 }
            return value
        }
        if let ascending {
            var low = 0, high = rows.count
            while low < high && permitted() {
                let i = low + (high - low) / 2
                guard let value = read(i) else { break }
                if value == patch {
                    var matches = [i]
                    for step in [-1, 1] {
                        var neighbour = i + step
                        while rows.indices.contains(neighbour), read(neighbour) == patch {
                            matches.append(neighbour)
                            neighbour += step
                        }
                    }
                    return matches
                }
                let order = PatchNames.compare(value, patch, in: collation)
                if order == .orderedSame { break }
                if (order == .orderedAscending) == ascending { low = i + 1 } else { high = i }
            }
        }
        var matches: [Int] = []
        for i in rows.indices {
            if !permitted() || (i == 100 && !matches.isEmpty) { break }
            if read(i) == patch { matches.append(i) }
        }
        return matches
    }

    /// The text Logic shows as the row's name: the static text of one of its cells.
    func name(of row: AXUIElement) -> String? {
        for cell in AXHelpers.getChildren(row, runtime: runtime) {
            for child in AXHelpers.getChildren(cell, runtime: runtime) {
                let values = AXHelpers.getNonHelpAttributes(child, [kAXRoleAttribute, kAXValueAttribute] as [String],
                                                            runtime: runtime)
                guard case .success(let role) = values[0], role as? String == kAXStaticTextRole as String,
                      case .success(let value) = values[1], let text = value as? String, !text.isEmpty else { continue }
                return text
            }
        }
        return nil
    }
}

extension AccessibilityChannel {
    /// Loads one patch on one software instrument track by selecting its row in Logic's Browser. No click.
    ///
    /// The strip's Setting must change to the patch. A track name alone cannot establish a load. A search the user typed, his filters, and whether the
    /// Browser was open are left as they were found.
    static func setTrackInstrument(
        params: [String: String],
        library: () throws -> LibraryRoot,
        runtime: AXLogicProElements.Runtime = .production,
        instrument: (String) -> Bool? = { name in
            switch AXLogicProElements.inspectorStripReading(expectedName: name) {
            case .type(.softwareInstrument), .instrumentFamily: true
            case .type: false
            case .undetermined: nil
            }
        },
        ranges: PatchBrowser.Rows = .live,
        readSetting: ((String) -> String?)? = nil,
        readMixerSetting: ((String) -> String?)? = nil,
        patchNames: [String: String]? = nil,
        collation: Locale? = nil,
        seconds: Double = 10,
        rebuild: Double = 1.5
    ) async -> ChannelResult {
        let operation = "track.set_instrument"
        let started = ProcessInfo.processInfo.systemUptime
        func mark(_ phase: String) {
            let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            Log.info("patch_browser ms=\(ms) \(phase)", subsystem: "ax")
        }
        var path = params["path"] ?? ""
        if path.isEmpty {
            guard let category = params["category"], !category.isEmpty, let preset = params["preset"], !preset.isEmpty else {
                return .error("Missing path or (category+preset) for track.set_instrument")
            }
            path = category + "/" + preset
        }
        guard let parts = LibraryAccessor.parsePath(path), parts.count >= 2, let leaf = parts.last else {
            return .error("Invalid 'path': must have at least 2 segments (e.g. 'Bass/Sub Bass' or 'Synthesizer/Bass/Acid Etched Bass')")
        }
        var extras: [String: Any] = ["operation": operation, "requested_path": path, "requested_patch_name": leaf, "write_attempted": false]
        func refuse(_ error: HonestContract.FailureError, _ hint: String, _ more: [String: Any] = [:]) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: "\(operation): \(hint)", extras: extras.merging(more) { _, new in new }))
        }
        guard let index = params["index"].flatMap(Int.init), index >= 0, let track = params["name"], !track.isEmpty else {
            return refuse(.invalidParams, "needs 'index' and the track's name")
        }
        extras["track"] = index; extras["track_name"] = track

        // Which patch is meant is settled on disk, before Logic is touched.
        let root: LibraryRoot
        do { root = try library() } catch { return refuse(.readbackUnavailable, "Logic's patch folders could not be read, so the path could not be checked: \(error)") }
        let found = LibraryAccessor.resolvePath(path, in: root)
        guard found.exists else { return refuse(.pathNotInLibrary, "'\(path)' is not in Logic's patch folders", ["next_machine_action": "logic_tracks.scan_library"]) }
        guard found.kind == .leaf else { return refuse(.folderNotPreset, "'\(path)' is a folder, not a patch", ["next_machine_action": "logic_tracks.resolve_path"]) }
        // Logic shows the patch under its Library's name in the language of its menus and sorts by that language: the
        // Browser's rows, the search and the Setting are compared with that name, in that order. Two files can show the
        // same name (33 pairs in Traditional Chinese, 13.0.1).
        let language = patchNames == nil || collation == nil ? AXLogicProElements.logicUILocaleIdentifier(runtime: runtime) : nil
        let shownNames = patchNames ?? PatchNames.table(locale: language)
        let order = collation ?? language.map { Locale(identifier: $0) } ?? .current
        func compare(_ a: String, _ b: String) -> ComparisonResult { PatchNames.compare(a, b, in: order) }
        func shown(_ file: String) -> String { shownNames?[file] ?? file }
        let patch = shown(leaf)
        if patch != leaf { extras["shown_patch_name"] = patch }
        var twins: [String] = []
        func collect(_ node: LibraryNode) { if node.kind == .leaf, shown(node.name) == patch { twins.append(node.path) }; node.children.forEach(collect) }
        collect(root.root)
        guard twins.count == 1 else {
            return refuse(.ambiguousTargetName, "\(twins.count) patches are named \"\(patch)\", and Logic's Browser does not show which folder a row is from",
                          ["patches_with_this_name": twins.count, "paths": Array(twins.prefix(10))])
        }

        if let refusal = textEditorFocusedRefusal(runtime: runtime, operation: operation, sendsNoKey: true) {
            return refuse(refusal.error, refusal.hint, refusal.extras)
        }
        guard !AXLogicProElements.dialogPresent(runtime: runtime) else { return refuse(.unsupportedState, "a dialog is open in Logic") }
        guard case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime) else { return refuse(.elementNotFound, "Logic's main window was not found") }
        guard let before = TrackRows(in: window, runtime: runtime) else { return refuse(.readbackUnavailable, "the track names and the selection could not be read") }
        if let (error, hint) = before.refusal(for: track, at: index) { return refuse(error, hint) }
        switch instrument(track) {
        case true?: break
        case false?: return refuse(.unsupportedTrackType, "\"\(track)\" is not a software instrument track")
        case nil: return refuse(.readbackUnavailable, "\"\(track)\" could not be read as a software instrument track in the inspector")
        }

        mark("target_verified")
        // The Browser, opened if it was closed.
        // Its item is looked up for every press: once its menu was opened, Logic changes the title with each press.
        func menuItem() -> AXUIElement? {
            for label in [AXLocalePolicy.browserMenuItem, AXLocalePolicy.showBrowserMenuItem, AXLocalePolicy.hideBrowserMenuItem] {
                if case .found(let item) = AXLogicProElements.menuItemRead(labelPath: [AXLocalePolicy.viewMenuBar, label], runtime: runtime) { return item }
            }
            return nil
        }
        // A press on an item that still reads disabled only refreshes its menu, so it is repeated once, and only
        // while the panel still reads as it did.
        func toggle(open: Bool) async -> Bool {
            for _ in 0..<2 {
                guard let item = menuItem() else { return false }
                _ = AXHelpers.performAction(item, kAXPressAction as String, runtime: runtime.ax)
                if await waitForEffect(2, { (PatchBrowser(in: window, runtime: runtime.ax) != nil) == open }) { return true }
            }
            return false
        }
        guard menuItem() != nil else { return refuse(.libraryPanelUnavailable, "View > Browser was not found") }
        let opened = PatchBrowser(in: window, runtime: runtime.ax) == nil
        if opened { _ = await toggle(open: true) }
        var opening: PatchBrowser?
        var sortButton: AXUIElement?
        _ = await waitForEffect(5) {
            opening = PatchBrowser(in: window, runtime: runtime.ax)
            sortButton = opening?.more
            return sortButton != nil || opening?.rows.isEmpty == false
        }
        func close() async -> Bool {
            guard opened, PatchBrowser(in: window, runtime: runtime.ax) != nil else { return true }
            return await toggle(open: false)
        }
        guard var browser = opening else {
            let closed = await close()
            return refuse(.libraryPanelUnavailable, "Logic's Browser did not show its list", ["browser_restored": closed])
        }
        // Not switched here: it is the user's setting, and off means that selecting a patch must not replace his
        // sound. Logic 13.0.1 keeps it per category (off in All, on in Instruments), so it counts where the patch
        // is selected: Instruments for the lookup by name, the category that is shown for the search.
        let replaceOff = "the Browser's \"replace on selection\" is off or could not be read, and Logic then loads nothing when a patch is selected. Switch it on in the Browser"
        func settingButton(_ strip: AXUIElement) -> String? {
            PatchBrowser.setting(of: strip, runtime: runtime.ax)
        }
        func setting(_ track: String) -> String? {
            let primary: String?
            if let readSetting { primary = readSetting(track) }
            else {
                primary = AXLogicProElements.inspectorChannelStrip(named: track, in: window,
                    settleAttempts: 1, runtime: runtime.ax).flatMap(settingButton)
            }
            if let primary, !primary.isEmpty { return primary }
            if let readMixerSetting { return readMixerSetting(track) }
            guard case .found(let mixer) = AXMixerStripBinding.currentMixerLookup(in: window, runtime: runtime),
                  let strips = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: runtime.ax)?.strips,
                  strips.indices.contains(index),
                  case .observed(let selected) = AXMixerStripBinding.selectedChildRead(of: mixer, census: strips, runtime: runtime.ax),
                  CFEqual(selected, strips[index]), AXPluginInstanceIdentity.stripName(selected, runtime: runtime.ax) == track,
                  AXLogicProElements.mixerTrackLayoutRefusal(mixer: mixer, census: strips, runtime: runtime) == nil
            else { return nil }
            return settingButton(selected)
        }
        func targetHeld() -> Bool {
            guard case .found(let live) = AXLogicProElements.arrangeWindowRead(runtime: runtime), CFEqual(window, live),
                  let last = TrackRows(in: live, runtime: runtime),
                  last.names.elementsEqual(before.names, by: { $0.utf8.elementsEqual($1.utf8) }),
                  last.refusal(for: track, at: index) == nil else { return false }
            return true
        }
        // LB-133: with Replace off a change of selection previews only.
        // Use only the track's own Setting, never a neighbouring patch.
        func releaseRetained(_ wanted: AXUIElement, prior: AXUIElement, settingName: String) async -> Bool {
            let ax = runtime.ax
            func held() -> Bool {
                !Task.isCancelled && !AXHelpers.requestDeadlineReached &&
                    browser.name(of: wanted) == patch && browser.name(of: prior) == settingName &&
                    setting(before.names[index]) == settingName && targetHeld()
            }
            guard !settingName.isEmpty, settingName != patch, !CFEqual(prior, wanted),
                  AXHelpers.getRole(prior, runtime: ax) == "AXRow", held(),
                  browser.replaces == true else { return false }
            let pressed = browser.press(browser.replaceSwitch)
            var moved = false
            if await waitForEffect(0.5, { browser.replaces == false }), pressed, held(), browser.replaces == false,
               AXHelpers.setAttribute(prior, "AXSelected", kCFBooleanTrue, runtime: ax) {
                moved = await waitForEffect(0.5) {
                    AXHelpers.getAttribute(prior, "AXSelected", runtime: ax) as Bool? == true &&
                    AXHelpers.getAttribute(wanted, "AXSelected", runtime: ax) as Bool? == false
                }
            }
            if browser.replaces == false { _ = browser.press(browser.replaceSwitch) }
            guard await waitForEffect(0.5, { browser.replaces == true }) else {
                extras["replace_unrestored"] = true
                return false
            }
            return moved && held() && browser.replaces == true &&
                AXHelpers.getAttribute(wanted, "AXSelected", runtime: ax) as Bool? == false
        }
        sortedLookup: if var more = sortButton {
            extras["lookup_method"] = "sorted_name"
            let ax = runtime.ax
            var table = browser.table
            let old = before.names[index]
            let categories = browser.categories
            let instrumentControls = categories.filter { AXLocalePolicy.patchBrowserInstruments.matches(browser.description($0)) }
            let active = categories.filter { PatchBrowser.number($0, runtime: ax) == 1 }
            guard let app = AXLogicProElements.appRoot(runtime: runtime),
                  let typed = browser.searchText, let chips = browser.chips, active.count == 1,
                  instrumentControls.count == 1, let instruments = instrumentControls.first else {
                let closed = await close()
                return refuse(.readbackUnavailable, "Browser filters could not be identified", ["browser_restored": closed])
            }
            let category = active[0]
            let switched = !CFEqual(instruments, category)
            func scrollBar() -> AXUIElement? {
                let scroll: AXUIElement? = AXHelpers.getAttribute(table, "AXParent", runtime: ax)
                return scroll.flatMap { AXHelpers.getAttribute($0, "AXVerticalScrollBar", runtime: ax) }
            }
            var bar = scrollBar()
            /// Logic 13.0.1 builds the More button and the table anew after a press on a category or a sort, about
            /// half a second later (LB-212). Until then the old ones still answer, and afterwards they are dead: wait
            /// for the new ones, and take them once two looks agree. An older panel keeps its table; then the wait ends.
            func renew() async -> Bool {
                let held = table, end = ContinuousClock.now + .seconds(rebuild)
                var last: AXUIElement?
                return await waitForEffect(rebuild + 2) {
                    guard let fresh = PatchBrowser(in: window, runtime: ax), let button = fresh.more,
                          ranges.count(fresh.table) > 0 else { last = nil; return false }
                    if CFEqual(fresh.table, held), ContinuousClock.now < end { return false }
                    defer { last = fresh.table }
                    guard let last, CFEqual(last, fresh.table) else { return false }
                    browser = fresh; more = button; table = fresh.table; bar = scrollBar()
                    return true
                }
            }
            /// Name when nil. The sort that was found first, once the wanted one reads back; nil when it does not.
            func setSort(app: AXUIElement, to desired: PatchBrowser.Sort? = nil) async throws -> PatchBrowser.Sort? {
                var first: PatchBrowser.Sort?
                for _ in 0..<4 {
                    guard let look = try await browser.sort(more, app: app, window: window, to: desired) else { return nil }
                    first = first ?? look.found
                    guard look.pressed else { return desired == nil ? first : look.found }
                    guard await renew() else { return nil }
                }
                return nil
            }
            func position() -> NSNumber? { bar.flatMap { AXHelpers.getAttribute($0, "AXValue", runtime: ax) } }
            var offset = position()
            if bar != nil, offset == nil {
                _ = await waitForEffect(0.5, {
                    offset = position()
                    return offset != nil
                })
            }
            // A direct child of the panel may have no scrollbar at all.
            let scrollUnreadable = bar != nil && offset == nil
            if scrollUnreadable { extras["scroll_unreadable"] = true }
            let priorCount = ranges.count(table)
            var saved: PatchBrowser.Sort?
            func text(_ value: String) -> Bool {
                guard browser.searchText == (value.isEmpty ? typed : "") else { return false }
                if value.isEmpty && typed.isEmpty { return true }
                return AXHelpers.setAttribute(browser.field, "AXValue", value as CFString, runtime: ax) && browser.searchText == value
            }
            func restoreSorted(forFallback: Bool = false) async -> [String: Any] {
                mark("restore_start")
                var failed: [String] = scrollUnreadable ? ["scroll_unreadable"] : []
                if extras["replace_unrestored"] != nil { failed.append("replace") }
                if let saved {
                    if saved.key != AXLocalePolicy.patchBrowserName.canonical, (try? await setSort(app: app, to: saved)) != saved { failed.append("sort_or_direction") }
                } else if !forFallback { failed.append("sort_unverified") }
                if switched && PatchBrowser.number(category, runtime: ax) != 1 {
                    _ = browser.press(category)
                }
                if !(await waitForEffect(0.4, { PatchBrowser.number(category, runtime: ax) == 1 })) { failed.append("filter") }
                if switched { _ = await renew() }
                for chip in chips where browser.filterButtons(chip).isEmpty {
                    guard text(chip), browser.searchText == chip, AXHelpers.performAction(browser.field, "AXConfirm", runtime: ax),
                          await waitForEffect(0.5, { browser.filterButtons(chip).count == 1 && browser.searchText == "" }) else { break }
                }
                // AXConfirm can publish the chip before rebuilding the table and
                // clearing the editor. Restore unconfirmed text after that redraw.
                if !chips.isEmpty || switched {
                    var matched = false
                    if !(await waitForEffect(1, {
                        let same = ranges.count(table) == priorCount
                        defer { matched = same }
                        return matched && same
                    })) { failed.append("filtered_rows") }
                    mark("filters_rebuilt")
                }
                if browser.chips != chips { failed.append("chips") }
                if let bar, let offset {
                    if position() != offset { _ = AXHelpers.setAttribute(bar, "AXValue", offset, runtime: ax) }
                    if position() != offset { failed.append("scroll") }
                }
                let editor = browser.searchText
                if editor == "" && !typed.isEmpty,
                   AXHelpers.getChildren(browser.panel, runtime: ax).contains(where: { CFEqual($0, browser.field) }) {
                    _ = text(typed)
                }
                if !typed.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                let observed = typed.isEmpty ? browser.searchText : PatchBrowser(in: window, runtime: ax)?.searchText
                if observed != typed { failed.append("text") }
                if !typed.isEmpty {
                    mark("text_readback blank_before=\(editor == "") matched=\(observed == typed)")
                }
                if !forFallback, !(await close()) { failed.append("visibility") }
                mark("restore_end")
                return ["browser_restored": failed.isEmpty, "browser_unrestored": failed]
            }
            func stop(_ hint: String, _ reason: HonestContract.FailureError = .readbackUnavailable) async -> ChannelResult {
                refuse(reason, hint, await restoreSorted())
            }
            guard text("") else { return await stop("Browser text could not be cleared") }
            for chip in chips.reversed() {
                let controls = browser.filterButtons(chip)
                guard controls.count == 1, browser.press(controls[0]),
                      await waitForEffect(0.5, { browser.filterButtons(chip).isEmpty }) else { return await stop("Could not clear a search chip") }
            }
            if switched { _ = browser.press(instruments) }
            guard await waitForEffect(0.5, { PatchBrowser.number(instruments, runtime: ax) == 1 }),
                  browser.chips == [], browser.searchText == "" else { return await stop("Instruments view unavailable") }
            if switched, !(await renew()) { return await stop("Instruments table unavailable") }
            mark("filters_clear")
            do {
                saved = try await setSort(app: app)
            } catch {
                return await stop("Ambiguous Browser sort menu", .ambiguousTargetName)
            }
            guard let saved else {
                // No row has been selected. Undo our filter changes before
                // entering the original exact-match search on this same panel.
                let restored = await restoreSorted(forFallback: true)
                let failed = restored["browser_unrestored"] as? [String] ?? ["unknown"]
                guard failed.allSatisfy({ $0 == "scroll_unreadable" }),
                      !Task.isCancelled, !AXHelpers.requestDeadlineReached else {
                    _ = await close()
                    return refuse(.readbackUnavailable, "Could not restore the Browser before retrying", restored)
                }
                if scrollUnreadable { extras["browser_unrestored"] = failed }
                extras["sort_unavailable"] = true
                mark("sort_unavailable")
                break sortedLookup
            }
            mark("sort_selected")
            guard await waitForEffect(0.5, { browser.replaces == true }) else { return await stop(replaceOff, .unsupportedState) }
            var count = 0
            var ascending = true
            func permitted() -> Bool { !Task.isCancelled && !AXHelpers.requestDeadlineReached }
            func row(_ i: Int) -> AXUIElement? {
                guard permitted(), i >= 0, i < count else { return nil }
                return ranges.row(table, i)
            }
            func name(_ i: Int) -> String? { row(i).flatMap { browser.name(of: $0) } }
            var previous = 0
            let ready = await waitForEffect(2.5) {
                count = ranges.count(table)
                defer { previous = count }
                guard permitted(), count >= 4, count == previous,
                      let first = name(1), let last = name(count - 2) else { return false }
                ascending = compare(first, last) == .orderedAscending
                if saved.key == AXLocalePolicy.patchBrowserName.canonical, let direction = saved.direction, ascending != (direction == AXLocalePolicy.patchBrowserAscending.canonical) { return false }
                guard let mid = name(count / 2) else { return false }
                return ascending ? compare(first, mid) != .orderedDescending && compare(mid, last) != .orderedDescending :
                    compare(first, mid) != .orderedAscending && compare(mid, last) != .orderedAscending
            }
            guard ready else {
                extras["rows"] = count
                extras["scanned"] = 0
                return await stop("Name order did not settle", .searchLimitReached)
            }
            mark("sorted rows=\(count) ascending=\(ascending)")
            func locate(_ wanted: String) -> Int? {
                var low = 1, high = count - 1
                while low < high {
                    let i = (low + high) / 2
                    guard let value = name(i) else { return nil }
                    if value == wanted { return i }
                    let order = compare(value, wanted)
                    if order == .orderedSame { return nil }
                    if (order == .orderedAscending) == ascending { low = i + 1 } else { high = i }
                }
                return nil
            }
            func unique(_ i: Int, _ wanted: String) -> Bool {
                for j in [i-1, i+1] where j > 0 && j < count-1 {
                    guard let other = name(j), other != wanted else { return false }
                }
                return true
            }
            var foundIndex = locate(patch)
            if foundIndex == nil && permitted() {
                // A chip can disappear before its ranked subset is replaced.
                // Reacquire the bounds once after a redraw, without writing.
                let previousCount = count
                _ = await waitForEffect(0.6, { ranges.count(table) != previousCount })
                count = ranges.count(table)
                if count >= 4, let first = name(1), let last = name(count - 2) {
                    ascending = compare(first, last) == .orderedAscending
                    foundIndex = locate(patch)
                }
            }
            guard let hit = foundIndex else { return await stop("Exact patch missing in Name order", .elementNotFound) }
            guard unique(hit, patch) else { return await stop("Patch neighbours ambiguous", .ambiguousTargetName) }
            mark("found index=\(hit)")
            func target() -> String? {
                guard case .found(let liveWindow) = AXLogicProElements.arrangeWindowRead(runtime: runtime),
                      CFEqual(window, liveWindow),
                      let current = TrackRows(in: window, runtime: runtime), current.selected == before.selected,
                      current.names.count == before.names.count,
                      current.names.indices.allSatisfy({ $0 == index || current.names[$0] == before.names[$0] }) else { return nil }
                return current.names[index]
            }
            func currentRow(_ i: Int, _ wanted: String) -> AXUIElement? {
                guard ranges.count(table) == count, browser.replaces == true, browser.searchText == "",
                      PatchBrowser.number(instruments, runtime: ax) == 1,
                      let item = row(i), AXHelpers.getRole(item, runtime: ax) == "AXRow",
                      browser.name(of: item) == wanted else { return nil }
                return item
            }
            // The Setting can corroborate a load, but does not identify the
            // destination. The exclusive track and exact row do that.
            let initial = setting(old).flatMap { $0.isEmpty ? nil : $0 }
            guard unique(hit, patch) else { return await stop("Patch neighbours changed before selection", .ambiguousTargetName) }
            let original = setting(old).flatMap { $0.isEmpty ? nil : $0 }
            if let initial, let original, initial != original {
                return await stop("The strip Setting changed before selection", .targetIdentityMismatch)
            }
            if initial == nil || original == nil { extras["setting_unread"] = "The strip Setting was unavailable before selection." }
            guard let liveName = target(), liveName.utf8.elementsEqual(old.utf8) else {
                return await stop("The track names or the selection changed before the patch was selected")
            }
            guard let item = currentRow(hit, patch),
                  let retained: Bool = AXHelpers.getAttribute(item, "AXSelected", runtime: ax) else {
                extras["rows_found"] = count; extras["rows_now"] = ranges.count(table)
                extras["replace_on_selection"] = browser.replaces ?? NSNull() as Any
                extras["row_name"] = name(hit) ?? NSNull() as Any
                return await stop("The Browser's list changed before the patch was selected")
            }
            if retained {
                extras["row_already_selected"] = true
                guard let original, original != patch, let other = locate(original), unique(other, original),
                      let prior = currentRow(other, original),
                      await releaseRetained(item, prior: prior, settingName: original),
                      let fresh = currentRow(hit, patch), CFEqual(item, fresh), targetHeld() else {
                    extras["safe_to_retry"] = false
                    return await stop("Could not release the retained selection without replacing the track’s sound.", .unsupportedState)
                }
            }
            guard permitted(), OperationTraceContext.claimDeadlineEffect("set_instrument", rejectTaskCancellationWithoutContext: true) else {
                return await stop("The request ended before the patch was selected", .cancelled)
            }
            extras["write_attempted"] = true
            extras["via"] = "browser_row"
            extras["select_returned"] = AXHelpers.setAttribute(item, "AXSelected", kCFBooleanTrue, runtime: ax)
            mark("selected index=\(hit)")
            var proof: String?
            var observed: String?
            let landed = await waitForEffect(seconds) {
                observed = target()
                guard let now = observed else { return false }
                if (now.utf8.elementsEqual(old.utf8) || now.utf8.elementsEqual(patch.utf8)),
                   let original, original != patch, setting(now) == patch {
                    proof = "channel_strip_setting"
                }
                return proof != nil
            }
            mark("verified landed=\(landed)")
            let restored = await restoreSorted()
            extras.merge(restored) { _, value in value }
            extras["observed_track_name"] = (observed as Any?) ?? NSNull()
            if landed {
                extras["verify_source"] = proof
                extras["observed_patch_name"] = leaf
                return .success(HonestContract.encodeStateA(extras: extras))
            }
            extras["safe_to_retry"] = false
            return .success(HonestContract.encodeStateB(reason: observed == nil || original == nil ? .readbackUnavailable :
                original == patch ? .noopUnobservable : .readbackMismatch, extras: extras))
        }
        extras["lookup_method"] = "browser_search"
        let scrollVerified = extras["scroll_unreadable"] == nil
        guard browser.replaces == true else {
            let closed = await close()
            return refuse(.unsupportedState, replaceOff, ["browser_restored": closed && scrollVerified])
        }
        let originalCount = browser.rows.count
        guard originalCount > 0 else {
            let closed = await close()
            return refuse(.libraryPanelUnavailable, "Browser rows unavailable", ["browser_restored": closed && scrollVerified])
        }
        guard let typed = browser.searchText else {
            return refuse(.readbackUnavailable, "Browser search unreadable", ["browser_restored": await close()])
        }
        guard browser.filterButtons(patch).isEmpty else {
            let closed = await close()
            return refuse(.unsupportedState, "the Browser is already filtered by \"\(patch)\"; remove that filter", ["browser_restored": closed && scrollVerified])
        }
        let foreignFilter = browser.isFiltered

        mark("confirm_filter rows=\(originalCount)")
        // Search, exact row, last look at the track, one write.
        let wrote = browser.searchText == typed &&
            AXHelpers.setAttribute(browser.field, kAXValueAttribute as String, patch as CFString, runtime: runtime.ax)
        let confirmed = wrote && browser.searchText == patch &&
            AXHelpers.performAction(browser.field, kAXConfirmAction as String, runtime: runtime.ax)
        func restore() async -> Bool {
            mark("restore_start")
            for filter in browser.filterButtons(patch) { _ = AXHelpers.performAction(filter, kAXPressAction as String, runtime: runtime.ax) }
            let removed = await waitForEffect(2) { browser.filterButtons(patch).isEmpty }
            if let current = browser.searchText, current != typed,
               current.isEmpty || (wrote && current == patch) { _ = AXHelpers.setAttribute(browser.field, kAXValueAttribute as String, typed as CFString, runtime: runtime.ax) }
            let text = browser.searchText == typed
            let closed = await close()
            mark("restore_end")
            return removed && text && closed && scrollVerified && extras["replace_unrestored"] == nil
        }
        guard confirmed else {
            return refuse(.readbackUnavailable, "The Browser did not confirm the search", ["browser_restored": await restore()])
        }
        // A filter chip can appear before Logic replaces the previous results.
        // Confirm once and select at most once. Removing our chip can
        // trigger a second redraw, still subject to the request deadline.
        let settleUntil = ContinuousClock.now + .milliseconds(1500)
        var limit = settleUntil + .seconds(1)
        func searching() -> Bool {
            !Task.isCancelled && !AXHelpers.requestDeadlineReached && ContinuousClock.now < limit
        }
        let old = before.names[index]
        var priorSetting: String?
        var shownBefore: Bool?
        var candidate: AXUIElement?
        var hitCount = 0
        var scanned = 0, lastCount = 0
        var originalList = false
        var scanLimited = false
        func expectedFilter() -> Bool {
            if originalList {
                return browser.filterButtons(patch).isEmpty && !browser.isFiltered && browser.searchText == ""
            }
            return browser.filterButtons(patch).count == 1
        }
        for attempt in 1...2 {
            var rows: [AXUIElement] = []
            var previous = 0
            var hits: [Int] = []
            let scanStart = scanned
            while searching() {
                if expectedFilter() {
                    rows = browser.rows
                    lastCount = rows.count
                    if previous != rows.count { mark("count=\(rows.count) previous=\(previous)") }
                    let stable = !rows.isEmpty && rows.count == previous
                    let applied = originalList ? rows.count == originalCount :
                        (rows.count != originalCount || ContinuousClock.now >= settleUntil)
                    if stable && applied {
                        // The redraw must not consume the time needed to check
                        // the hit for duplicates. Reserve one scan after it settles.
                        guard searching() else { break }
                        if originalList && scanned == scanStart {
                            limit = max(limit, ContinuousClock.now + .milliseconds(1500))
                        }
                        let ascending = browser.ascendingNames
                        let scanBegan = ProcessInfo.processInfo.systemUptime
                        // Reserve the retry for the original list if the ranked
                        // results are slow. A partial scan cannot authorize a write.
                        let canRestore = attempt == 1 && !foreignFilter && typed.isEmpty && rows.count < originalCount
                        let scanEnd = canRestore ? min(limit, ContinuousClock.now + .milliseconds(800)) : limit
                        var unreadable = 0
                        hits = browser.exactMatches(patch, rows: rows, ascending: ascending, collation: order, scanned: &scanned,
                                                    unreadable: &unreadable, permitted: { searching() && ContinuousClock.now < scanEnd })
                        let ms = Int((ProcessInfo.processInfo.systemUptime - scanBegan) * 1000)
                        scanLimited = ContinuousClock.now >= scanEnd
                        mark("scan_ms=\(ms) rows=\(rows.count) ascending=\(String(describing: ascending)) " +
                             "unreadable=\(unreadable) raw_hits=\(hits.count) first_raw=\(hits.first ?? -1) limited=\(scanLimited)")
                        if scanLimited {
                            hits = []
                            break
                        }
                        if !hits.isEmpty || rows.count > 100 || ContinuousClock.now >= settleUntil { break }
                    }
                    previous = rows.count
                } else {
                    previous = 0
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            hitCount = hits.count
            mark("attempt=\(attempt) rows=\(lastCount) scanned=\(scanned - scanStart) hits=\(hitCount) first=\(hits.first ?? -1)")
            guard searching(), hitCount <= 1 else { break }
            var narrowed = rows.count < originalCount
            if let position = hits.first {
                func currentRow() -> AXUIElement? {
                    guard searching(), expectedFilter(), browser.replaces == true else { return nil }
                    let current = browser.rows
                    narrowed = !current.isEmpty && current.count < originalCount
                    let name = current.indices.contains(position) ? browser.name(of: current[position]) : nil
                    mark("rows=\(current.count) index=\(position) name=\(name ?? "<missing>")")
                    guard current.count == rows.count, name == patch,
                          AXHelpers.getRole(current[position], runtime: runtime.ax) == kAXRowRole as String else { return nil }
                    return current[position]
                }
                try? await Task.sleep(for: .milliseconds(50))
                if currentRow() != nil {
                    guard let last = TrackRows(in: window, runtime: runtime), last.names == before.names,
                          last.refusal(for: track, at: index) == nil else {
                        let restored = await restore()
                        return refuse(.targetIdentityMismatch, "the tracks or the selection changed while the Browser was read", ["browser_restored": restored])
                    }
                    priorSetting = setting(old)
                    shownBefore = priorSetting.flatMap { $0.isEmpty ? nil : $0 == patch }
                    mark("strip_read")
                    if let fresh = currentRow(), searching() {
                        candidate = fresh
                        break
                    }
                }
            }
            // The chip can arrive before its results. An exact hit in
            // the original list can disappear from Logic's ranked subset.
            // Remove only our chip and search the original list afresh.
            if attempt == 1, narrowed, !foreignFilter, typed.isEmpty,
               browser.searchText == "", searching() {
                let chips = browser.filterButtons(patch)
                guard chips.count == 1,
                      AXHelpers.performAction(chips[0], kAXPressAction as String, runtime: runtime.ax)
                else { break }
                originalList = true
                // The whole list is drawn again; a busy Mac needs more than the 1.2 s measured here.
                limit = max(limit, ContinuousClock.now + .seconds(3))
                mark("retry_original rows=\(originalCount)")
            }
        }
        guard let row = candidate else {
            let interrupted = Task.isCancelled || AXHelpers.requestDeadlineReached
            let expired = scanLimited || ContinuousClock.now >= limit
            mark("search_end interrupted=\(interrupted) limit=\(expired) rows=\(lastCount) scanned=\(scanned)")
            let restored = await restore()
            if expired && !interrupted {
                return refuse(.searchLimitReached, "Browser search reached its time limit",
                              ["rows": lastCount, "scanned": scanned, "browser_restored": restored])
            }
            if interrupted {
                return refuse(.readbackUnavailable, "Patch search was interrupted", ["browser_restored": restored])
            }
            if hitCount == 1 {
                return refuse(.elementNotFound, "the row named \"\(patch)\" was gone before it could be selected", ["browser_restored": restored])
            }
            return refuse(hitCount == 0 ? .elementNotFound : .ambiguousTargetName,
                          hitCount == 0 ? "the Browser's search for \"\(patch)\" shows no row with exactly that name; Logic cuts its hits off at about 1000" + (foreignFilter ? "; a filter of yours is active in it" : "")
                              : "the Browser shows \(hitCount) rows named \"\(patch)\", and not which folder they are from",
                          ["browser_restored": restored, "patches_with_this_name": hitCount])
        }
        if AXHelpers.getAttribute(row, kAXSelectedAttribute as String, runtime: runtime.ax) as Bool? == true {
            extras["row_already_selected"] = true
            let rows = browser.rows
            let matches = rows.filter { searching() && priorSetting != nil && browser.name(of: $0) == priorSetting }
            guard let priorSetting, matches.count == 1, searching(), expectedFilter(),
                  await releaseRetained(row, prior: matches[0], settingName: priorSetting),
                  expectedFilter(), browser.rows.contains(where: { CFEqual(row, $0) }),
                  browser.name(of: row) == patch, browser.replaces == true else {
                return refuse(.unsupportedState, "Could not release the retained selection without replacing the track’s sound.",
                              ["browser_restored": await restore(), "safe_to_retry": false])
            }
        }
        guard targetHeld() else {
            return refuse(.targetIdentityMismatch, "The track or selection changed before loading", ["browser_restored": await restore()])
        }
        guard OperationTraceContext.claimDeadlineEffect("set_instrument", rejectTaskCancellationWithoutContext: true) else {
            let restored = await restore()
            return refuse(.cancelled, "the request ended before the patch was selected", ["browser_restored": restored])
        }
        let answered = AXHelpers.setAttribute(row, kAXSelectedAttribute as String, kCFBooleanTrue, runtime: runtime.ax)
        var after: TrackRows?, proof: String?
        let landed = await waitForEffect(seconds) {
            after = TrackRows(in: window, runtime: runtime)
            guard let names = after?.names, names.count == before.names.count, after?.selected == before.selected,
                  names.indices.allSatisfy({ $0 == index || names[$0] == before.names[$0] }), [old, patch].contains(names[index]) else { return false }
            if shownBefore == false, setting(names[index]) == patch { proof = "channel_strip_setting" }
            return proof != nil
        }
        let restored = await restore()
        extras.merge(["write_attempted": true, "select_returned": answered, "via": "browser_row", "verify_source": proof ?? NSNull(),
                      "observed_patch_name": landed ? leaf : NSNull(),
                      "observed_track_name": after.flatMap { $0.names.indices.contains(index) ? $0.names[index] : nil } ?? NSNull(),
                      "browser_restored": restored]) { _, new in new }
        if landed { return .success(HonestContract.encodeStateA(extras: extras)) }
        extras["safe_to_retry"] = false
        // The patch was on the strip before, so nothing on the track shows whether it was loaded again.
        if shownBefore == true { extras["note"] = "this patch was already loaded on the track, so nothing shows whether it was loaded again" }
        return .success(HonestContract.encodeStateB(reason: after == nil || shownBefore == nil ? .readbackUnavailable : shownBefore == true ? .noopUnobservable : .readbackMismatch, extras: extras))
    }
}
