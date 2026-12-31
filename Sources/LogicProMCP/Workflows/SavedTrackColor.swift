import Foundation
import Darwin
@preconcurrency import ApplicationServices

enum SavedTrackColor {
    struct Reading: Encodable, Sendable {
        let known: Bool
        var source: String?
        var palette_index: Int?
        var strip: String?
        var object_uuid: String?
        var row_uuid: String?
        var reason: String?

        /// The track object's own UUID: what it is found by in the saved file.
        var object: [UInt8]? { object_uuid.flatMap { Data(base64Encoded: $0) }.map(Array.init) }

        static func unknown(_ reason: String) -> Self { Self(known: false, reason: reason) }
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    struct Stamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds: Int
        let nanos: Int
        init(_ url: URL) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure("file_unreadable") }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
        }
    }

    struct Snapshot {
        let data: LogicProjectData
        let bundleID: String
        let stamp: Stamp
        let sha: String
        let rows: [OfflineOrganize.Row]

        let visible: [Int]
        let rail: [SavedTrackRail.Row]

        func hidden(_ reading: Reading) -> Bool {
            guard let id = reading.row_uuid else { return false }
            return rows.enumerated().contains { !visible.contains($0.offset) && Data($0.element.rowID).base64EncodedString() == id }
        }

        func reading(_ index: Int) -> Reading {
            guard visible.indices.contains(index) else { return .unknown("row_missing") }
            return savedReading(visible[index])
        }

        func savedReading(_ index: Int) -> Reading {
            guard rows.indices.contains(index) else { return .unknown("row_missing") }
            let row = rows[index]
            guard let label = row.channel, let uuid = row.uuid, uuid.contains(where: { $0 != 0 }), let color = row.color,
                  data.routedChannels().filter({ $0.own == uuid }).count == 1,
                  row.rowID.contains(where: { $0 != 0 }),
                  rows.filter({ $0.rowID == row.rowID || $0.uuid == uuid }).count == 1,
                  let object = try? data.trackObject(uuid: uuid),
                  object.name?.utf8.elementsEqual(row.name.utf8) == true, object.colour == color else { return .unknown("ambiguous_track_object") }
            return Reading(known: true, source: "saved_project", palette_index: color, strip: label,
                           object_uuid: Data(uuid).base64EncodedString(), row_uuid: Data(row.rowID).base64EncodedString())
        }
    }

    struct Reader: Sendable {
        let document: @Sendable () -> (path: String, modified: Bool)?
        let headers: @Sendable () -> [SavedTrackRail.Row]?

        func check(_ path: String, dirty: Bool = false) throws {
            guard let observed = document() else { throw Failure("modified_unreadable") }
            guard observed.path.utf8.elementsEqual(path.utf8) else { throw Failure("document_moved") }
            if observed.modified != dirty { throw Failure(dirty ? "no_modified_transition" : "modified") }
        }

        func read(_ path: String) throws -> Snapshot {
            try check(path)
            let bundle = URL(fileURLWithPath: path)
            let bundleID = try OfflineProjectEditor.itemID(bundle, directory: true)
            let url = try OfflineProjectEditor.projectDataURL(bundle)
            let stamp = try Stamp(url)
            let bytes = try Data(contentsOf: url)
            let data = try LogicProjectData(bytes: Array(bytes))
            try data.requireSupportedFormat()
            let run = try data.arrangeRun()
            let runs = data.trackRuns().filter { $0.count > 1 }
            guard runs.filter({ $0.count == run.count }).count == 1,
                  run.enumerated().allSatisfy({ data.records[$0.element].key == $0.offset }) else {
                throw Failure("ambiguous_arrange_order")
            }
            let rows = try OfflineOrganize.rows(data)
            let sha = OfflineOrganize.sha256(data.bytes)
            let layout = SavedTrackRail.layout(data.arrangeRows(run))
            guard let rail = headers(), let visible = SavedTrackRail.visibleRows(saved: layout, live: rail) else {
                throw Failure("rail_mismatch")
            }
            guard let again = headers(), again == rail, SavedTrackRail.visibleRows(saved: layout, live: again) == visible,
                  try OfflineProjectEditor.itemID(bundle, directory: true) == bundleID,
                  try OfflineProjectEditor.projectDataURL(bundle) == url,
                  try Stamp(url) == stamp, try OfflineOrganize.sha256(Array(Data(contentsOf: url))) == sha,
                  try Stamp(url) == stamp else { throw Failure("project_moved") }
            try check(path)
            guard try Stamp(url) == stamp else { throw Failure("project_moved") }
            return Snapshot(data: data, bundleID: bundleID, stamp: stamp, sha: sha, rows: rows, visible: visible, rail: rail)
        }

        static let live = Reader(document: {
            guard let ids = ProcessUtils.runningLogicBundleIDs(), ids.count == 1, let id = ids.first else { return nil }
            let app = "application id \"\(AppleScriptSafety.escapeForScript(id))\""
            let script = """
            if \(app) is not running then return ""
            tell \(app)
                set d to front document
                set p to path of d as text
                set m to modified of d
                considering case
                    if (path of front document as text) is not p then return ""
                end considering
                return (m as text) & tab & p
            end tell
            """
            guard case .completed(let out) = BoundedProcessRunner.run(executable: "/usr/bin/osascript",
                arguments: ["-e", script], timeout: ServerConfig.appleScriptTimeout, outputLimitBytes: 65536),
                  out.exitCode == 0, !out.stdoutTruncated else { return nil }
            let fields = out.stdout.trimmingCharacters(in: .newlines).split(separator: "\t", maxSplits: 1)
            guard fields.count == 2, let modified = Bool(String(fields[0])) else { return nil }
            var path = String(fields[1])
            if path.hasSuffix("/") { path.removeLast() }
            return (path, modified)
        }, headers: {
            let headers = AXLogicProElements.allTrackHeaders()
            var rows: [SavedTrackRail.Row] = []
            for header in headers {
                guard !AXHelpers.walkStopped,
                      case .success(.some(let name)) = AXValueExtractors.extractTrackNameResult(from: header, runtime: .production) else { return nil }
                let stack = AXValueExtractors.extractTrackStackState(from: header)
                rows.append(.init(name: name, isStackHeader: stack.isStackHeader, collapsed: stack.collapsed))
            }
            return AXHelpers.walkStopped ? nil : rows
        })
    }

    // Compare the projected edit with the reopened bytes. Region placements
    // and their sequence headers include colour fields unknown to the name reader.
    static func verifies(_ before: Snapshot, _ after: Snapshot, index: Int, color: Int) throws -> Bool {
        try difference(before, after, index: index, color: color) == nil
    }

    /// The word at +8 of a sequence header is a number Logic gives anew when it opens the project (LB-223): the first
    /// save after an offline edit can change it alone.
    static func lastingBytes(ofSequenceHeader header: Data) -> Data {
        var bytes = Data(header)
        if bytes.count >= 12 { bytes.replaceSubrange(8..<12, with: Data(count: 4)) }
        return bytes
    }

    /// What else than the colour differs between the two saved states, by name.
    static func difference(_ before: Snapshot, _ after: Snapshot, index: Int, color: Int) throws -> String? {
        try difference(before, after, colors: [index: color])
    }

    static func difference(_ before: Snapshot, _ after: Snapshot, colors: [Int: Int]) throws -> String? {
        guard before.bundleID == after.bundleID, before.visible == after.visible, before.rail == after.rail,
              before.rows.count == after.rows.count,
              zip(before.rows, after.rows).allSatisfy({ $0.rowID == $1.rowID && $0.uuid == $1.uuid }) else { return "track_identity" }
        var expected = before.data
        for (index, color) in colors {
            let original = before.reading(index), current = after.reading(index)
            guard original.known, current.known, let object = original.object, object == current.object,
                  original.strip == current.strip else { return "track_identity" }
            guard current.palette_index == color else { return "color_not_applied" }
            if original.palette_index != color { try expected.setTrackColour(of: expected.trackObject(uuid: object), color) }
        }
        func inventory(_ d: LogicProjectData) -> [(kind: String, bytes: Data)] {
            var items = d.trackObjects().map { o in
                (kind: "track_object", bytes: Data(o.uuid + [UInt8(o.colour)] + Array((o.name ?? "").utf8)))
            }

            for send in d.sendsByOwner().values.flatMap({ $0 }).sorted(by: { $0.record.start < $1.record.start }) {
                let start = send.record.payload + LogicProjectData.Send.destUUIDAt
                items.append(("send", Data(d.bytes[start..<(start + 16)])))
            }
            // Empty or unsupported MIDI placements can be absent from regions().
            // Compare their entry bytes and linked sequence headers too.
            var placed = Set<Int>()
            for sequence in d.sequences() {
                for event in d.events(of: sequence.events) where event.lines.count >= 4 &&
                    (event.type == LogicProjectData.Regions.audioEntry || event.type == LogicProjectData.Regions.midiEntry) {
                    var entry = Data(d.bytes[event.head..<(event.head + 80)])
                    entry[15] &= 0x7f   // whether the region is selected (13.0.1, 12-29); the selection makes way for the palette
                    items.append(("placement", entry))
                    if event.type == LogicProjectData.Regions.midiEntry {
                        placed.insert(LogicProjectData.u32(d.bytes, event.head + LogicProjectData.Regions.slotAt))
                    }
                }
            }
            for record in d.records where record.tag == LogicProjectData.Audio.regionTag ||
                (record.tag == "qeSM" && placed.contains(LogicProjectData.u16(d.bytes, record.start + LogicProjectData.Markers.slotAt))) {
                let bytes = Data(d.bytes[record.payload..<record.end])
                items.append(record.tag == "qeSM" ? ("sequence_header", lastingBytes(ofSequenceHeader: bytes)) : ("audio_region", bytes))
            }
            return items
        }
        guard try OfflineOrganize.rows(expected) == after.rows else { return "track_rows" }
        let old = inventory(expected), new = inventory(after.data)
        guard old.map(\.kind) == new.map(\.kind) else { return "inventory_count" }
        if let i = old.indices.first(where: { old[$0].bytes != new[$0].bytes }) {
            let a = Array(old[i].bytes), b = Array(new[i].bytes)
            let at = zip(a, b).enumerated().filter { $0.element.0 != $0.element.1 }.map(\.offset)
            Log.info("Saved colour check: \(old[i].kind) \(i) length \(a.count)->\(b.count) bytes "
                + at.prefix(12).map { "\($0):\(String(a[$0], radix: 16))->\(String(b[$0], radix: 16))" }.joined(separator: " "), subsystem: "project")
            return old[i].kind
        }
        guard expected.routedChannels() == after.data.routedChannels() else { return "routing" }
        guard OfflineProjectEditor.state(expected) == OfflineProjectEditor.state(after.data) else { return "project_state" }
        return nil
    }
}

extension SavedTrackColor {
    struct Writer {
        let reader: Reader
        let select: @Sendable ([Int]) async -> Bool
        let selected: @Sendable () -> [Int]?
        let press: (Int, () throws -> Void, () -> Void) throws -> Void
        let save: @Sendable (String) async -> Bool
        /// `clearRegionSelection` in production: false when no region was selected, true when some were and none is now.
        var clearRegions: () -> Bool? = { false }

        struct Outcome {
            let verified: Bool
            let attempted: Bool
            let reason: String
            let observed: Int?
            var digest: String? = nil
            var observations: [Int: Int] = [:]
            var invalid: [Int] = []
            var saves = 0
            var lastSelection: [Int] = []
        }

        struct Entry: Sendable {
            let index: Int
            let name: String
            let binding: Reading
            let expected: Int
            let color: Int
        }

        func apply(path: String, index: Int, name: String, binding: Reading, expected: Int, color: Int, expectedDigest: String? = nil) async -> Outcome {
            await apply(path: path, entries: [.init(index: index, name: name, binding: binding, expected: expected, color: color)],
                        expectedDigest: expectedDigest)
        }

        func apply(path: String, entries: [Entry], expectedDigest: String? = nil) async -> Outcome {
            var attempted = false, saves = 0
            var observations: [Int: Int] = [:], invalid: [Int] = [], selection: [Int] = []
            func result(_ verified: Bool, _ reason: String, digest: String? = nil) -> Outcome {
                Outcome(verified: verified, attempted: attempted, reason: reason,
                    observed: entries.first.flatMap { observations[$0.index] }, digest: digest,
                    observations: observations, invalid: invalid, saves: saves, lastSelection: selection)
            }
            do {
                guard !entries.isEmpty else { throw Failure("invalid_count") }
                let before = try reader.read(path)
                guard expectedDigest == nil || expectedDigest == before.sha else { throw Failure("project_moved") }
                var colors: [Int: Int] = [:], groups: [Int: [Int]] = [:]
                var problem: String?
                for (position, entry) in entries.enumerated() {
                    let index = entry.index, binding = entry.binding, target = before.reading(index)
                    observations[index] = target.palette_index
                    if before.hidden(binding) { problem = "Open the stack" }
                    else if !binding.known || !target.known || target.object_uuid != binding.object_uuid ||
                        target.row_uuid != binding.row_uuid || target.strip != binding.strip ||
                        !before.rail[index].name.utf8.elementsEqual(entry.name.utf8) { problem = "target_changed" }
                    else if target.palette_index != entry.expected { problem = "expected_before_mismatch" }
                    else if colors[index] != nil || palettePosition(entry.color) == nil || palettePosition(entry.expected) == nil {
                        problem = "invalid_color_entry"
                    } else {
                        colors[index] = entry.color
                        if entry.expected != entry.color { groups[entry.color, default: []].append(index) }
                        continue
                    }
                    invalid.append(position)
                }
                if let problem { throw Failure(problem) }
                if groups.isEmpty { return result(true, "saved_project", digest: before.sha) }
                func unchanged(_ wanted: [Int]) throws {
                    let file = try OfflineProjectEditor.projectDataURL(URL(fileURLWithPath: path))
                    guard !Task.isCancelled, reader.headers() == before.rail,
                          try OfflineProjectEditor.itemID(URL(fileURLWithPath: path), directory: true) == before.bundleID,
                          try Stamp(file) == before.stamp,
                          try OfflineOrganize.sha256(Array(Data(contentsOf: file))) == before.sha,
                          try Stamp(file) == before.stamp, selected() == wanted else { throw Failure("selection_or_file_changed") }
                }
                for color in groups.keys.sorted() {
                    guard let wanted = groups[color]?.sorted() else { throw Failure("invalid_color_entry") }
                    try Task.checkCancellation()
                    try reader.check(path, dirty: attempted)
                    if !selection.isEmpty { try unchanged(selection) }
                    guard await select(wanted) else { throw Failure("selection_failed") }
                    selection = wanted
                    guard let cleared = clearRegions() else { throw Failure("region_selection_not_cleared") }
                    if cleared {
                        guard !Task.isCancelled, await select(wanted), clearRegions() == false else { throw Failure("selection_failed") }
                    }
                    try unchanged(wanted)
                    try press(color, {
                        try reader.check(path, dirty: attempted)
                        try unchanged(wanted)
                    }, {
                        attempted = true
                        for index in wanted { observations[index] = nil }
                    })
                    try unchanged(wanted)
                    try reader.check(path, dirty: true)
                }
                try Task.checkCancellation()
                saves += 1
                guard await save(path) else { throw Failure("save_unconfirmed") }
                let after = try reader.read(path)
                for index in colors.keys {
                    let reading = after.reading(index)
                    let prior = before.reading(index)
                    observations[index] = reading.known && reading.row_uuid == prior.row_uuid &&
                        reading.object_uuid == prior.object_uuid && reading.strip == prior.strip ? reading.palette_index : nil
                }
                if let changed = try difference(before, after, colors: colors) {
                    throw Failure("saved_inventory_mismatch: " + changed)
                }
                return result(true, "saved_project", digest: after.sha)
            } catch {
                return result(false, String(describing: error))
            }
        }
    }

    // Logic 13's 24 x 4 grid has a separate reset button. The AX child
    // array has no ordering contract. Only accept a complete regular grid.
    /// Takes every region out of the selection. False when none was selected, nil when the regions cannot be read or one stays.
    /// The caller holds a `ControlSelection.RegionLoan` that puts the selection back.
    static func clearRegionSelection() -> Bool? {
        let runtime = AXLogicProElements.Runtime.production
        func selected() -> [AXUIElement]? {
            AccessibilityChannel.regionSelectionReading(runtime: runtime, requireSelectionFlags: true)?.regions.filter(\.selected).map(\.item)
        }
        guard let regions = selected() else { return nil }
        if regions.isEmpty { return false }
        // Writing true to a selected region takes it out of the selection (AccessibilityChannel+RegionSelectionRestore).
        for region in regions { _ = AXHelpers.setAttribute(region, kAXSelectedAttribute, kCFBooleanTrue, runtime: runtime.ax) }
        return ReadbackPoll.until(bound: 400_000, step: 20_000, confirm: false) { selected()?.isEmpty == true } ? true : nil
    }

    static func paletteOrder(_ frames: [CGRect]) -> [Int]? {
        let cells = frames.indices.filter { i in
            let f = frames[i]
            return f.width > 0 && f.height > 0 && !f.isInfinite && !f.isNull
                && f.minX.isFinite && f.minY.isFinite
        }
        let sizes = Dictionary(grouping: cells, by: { [frames[$0].width, frames[$0].height] })
        let grids = sizes.values.filter { $0.count == 96 }
        guard grids.count == 1, let grid = grids.first else { return nil }
        let order = grid.sorted { (frames[$0].minY, frames[$0].minX) < (frames[$1].minY, frames[$1].minX) }
        let first = frames[order[0]]
        let dx = frames[order[1]].minX - first.minX, dy = frames[order[24]].minY - first.minY
        guard dx >= first.width, dy >= first.height else { return nil }
        for (i, offset) in order.enumerated() {
            let f = frames[offset]
            guard f.minX == first.minX + CGFloat(i % 24) * dx,
                  f.minY == first.minY + CGFloat(i / 24) * dy else { return nil }
        }
        return order
    }

    private static func paletteFrame(_ element: AXUIElement) -> CGRect? {
        if let value: AnyObject = AXHelpers.getAttribute(element, "AXFrame"),
           CFGetTypeID(value) == AXValueGetTypeID() {
            var rect = CGRect.zero
            if AXValueGetValue(value as! AXValue, .cgRect, &rect), !rect.isEmpty { return rect }
        }
        guard let origin = AXHelpers.getPosition(element), let size = AXHelpers.getSize(element) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    // Logic 13.0 (7801), in global AX points. The reset at (39, 48)
    // is outside all four rows of indexed centres.
    static func swatchPoint(_ index: Int, title: String?, frame: CGRect, displays: [CGRect]) -> CGPoint? {
        guard AXLocalePolicy.trackColorWindow.matches(title), (0..<96).contains(index),
              frame.size == CGSize(width: 733, height: 130),
              displays.contains(where: { $0.contains(frame) }) else { return nil }
        let x = frame.minX + 57.5 + CGFloat(index % 24) * 28
        let y = frame.minY + 48 + CGFloat(index / 24) * 20
        return CGPoint(x: x, y: y)
    }

    // ProjectData counts from the second row, with the top row last.
    static func palettePosition(_ index: Int) -> Int? {
        switch index {
        case 1...72: return index + 23
        case 73...96: return index - 73
        default: return nil
        }
    }

    /// View > Colors, or the item of the Window menu, which 13.0.1 no longer has. Once the View menu was opened, macOS
    /// gives the item its own name, Show Colors (12-29). That name is no string of Logic: it is read from the system.
    static let shownColorsItem: AXLocalePolicy.LabelSet = {
        let table = URL(fileURLWithPath: "/System/Library/Frameworks/AppKit.framework/Resources/NSColorPanelExtras.loctable")
        let key = "Show Colors", languages = NSDictionary(contentsOf: table) as? [String: Any] ?? [:]
        let names = Set(languages.values.compactMap { ($0 as? [String: Any])?[key] as? String })
        return .init(canonical: key, variants: names.subtracting([key]).sorted(),
                     rationale: "AppKit, NSColorPanelExtras.loctable", derivedFrom: nil)
    }()

    static func colorsMenuItem(runtime: AXLogicProElements.Runtime) -> AXUIElement? {
        for path in [[AXLocalePolicy.viewMenuBar, AXLocalePolicy.colorsWindowMenuItem],
                     [AXLocalePolicy.viewMenuBar, shownColorsItem],
                     [AXLocalePolicy.windowMenuBar, AXLocalePolicy.trackColorWindow]] {
            guard case .found(let item) = AXLogicProElements.menuItemRead(labelPath: path, runtime: runtime),
                  AXHelpers.getIdentifier(item, runtime: runtime.ax) == "globalMenuItemCall:",
                  AXHelpers.getAttribute(item, kAXEnabledAttribute as String, runtime: runtime.ax) as Bool? == true
            else { continue }
            return item
        }
        return nil
    }

    static func pressSwatch(_ index: Int, authorize: () throws -> Void, willClick: () -> Void) throws {
        guard let position = palettePosition(index) else { throw Failure("invalid_palette_index") }
        guard let pid = ProcessUtils.logicProPID(), ProcessUtils.logicOwnsTheKeyboard() else { throw Failure("not_frontmost") }
        let app = AXHelpers.axApp(pid: pid)
        func palette() throws -> AXUIElement? {
            guard let windows: [AXUIElement] = AXHelpers.getAttribute(app, kAXWindowsAttribute as String)
            else { throw Failure("windows_unreadable") }
            let matches = windows.filter {
                AXLocalePolicy.trackColorWindow.matches(AXHelpers.getTitle($0))
                    && (AXHelpers.getAttribute($0, kAXSubroleAttribute as String) as String?) == kAXFloatingWindowSubrole as String
            }
            guard matches.count <= 1 else { throw Failure("ambiguous_palette") }
            return matches.first
        }
        func waitForPalette(open: Bool) throws -> AXUIElement? {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            repeat {
                let current = try palette()
                if (current != nil) == open { return current }
                Thread.sleep(forTimeInterval: 0.04)
            } while ContinuousClock.now < deadline
            throw Failure("palette_transition_failed")
        }
        let existing = try palette()
        if existing == nil {
            guard let item = colorsMenuItem(runtime: .production),
                  ProcessUtils.logicProPID() == pid, ProcessUtils.logicOwnsTheKeyboard(),
                  !Task.isCancelled, try palette() == nil else { throw Failure("show_colors_unavailable") }
            Press.once(item, runtime: .production)
        }
        guard let window = try waitForPalette(open: true) else { throw Failure("palette_missing") }
        if let existing, !CFEqual(existing, window) { throw Failure("palette_replaced") }
        func closeOwned() throws {
            guard existing == nil else { return }
            guard let current = try palette() else { return }
            guard CFEqual(current, window),
                  let close: AXUIElement = AXHelpers.getAttribute(window, kAXCloseButtonAttribute as String),
                  AXHelpers.performAction(close, kAXPressAction as String) else { throw Failure("palette_close_failed") }
            _ = try waitForPalette(open: false)
        }
        do {
            // The window can still be taking its place when it is first there: press only where it stands still.
            var stood: CGRect?
            let settled = ContinuousClock.now.advanced(by: .seconds(1.5))
            while ContinuousClock.now < settled {
                let now = paletteFrame(window)
                if let now, now == stood { break }
                stood = now
                Thread.sleep(forTimeInterval: 0.05)
            }
            guard let frame = paletteFrame(window), let hitTest = AXHelpers.Runtime.production.elementAtPosition
            else { throw Failure("palette_layout_unknown") }
            try authorize()
            var ids = [CGDirectDisplayID](repeating: 0, count: 32)
            var count: UInt32 = 0
            guard CGGetActiveDisplayList(32, &ids, &count) == .success,
                  let current = try palette(), CFEqual(current, window),
                  AXHelpers.getRole(window) == kAXWindowRole as String, paletteFrame(window) == frame,
                  let point = swatchPoint(position, title: AXHelpers.getTitle(window), frame: frame,
                                         displays: ids.prefix(Int(count)).map({ CGDisplayBounds($0) }))
            else { throw Failure("palette_layout_unknown") }
            // A Logic-scoped hit can see through another process's window.
            guard case .success(.some(let hit)) = hitTest(AXUIElementCreateSystemWide(), point)
            else { throw Failure("swatch_hit_unreadable") }
            let owner: AXUIElement? = CFEqual(hit, window) ? window : AXHelpers.getAttribute(hit, kAXWindowAttribute as String)
            guard let owner, CFEqual(owner, window), paletteFrame(window) == frame,
                  ProcessUtils.logicOwnsTheKeyboard(), !Task.isCancelled
            else { throw Failure("swatch_not_owned") }
            willClick()
            guard AXMouseHelper.click(at: point) else { throw Failure("swatch_click_failed") }
        } catch {
            try closeOwned()
            throw error
        }
        try closeOwned()
    }
}
