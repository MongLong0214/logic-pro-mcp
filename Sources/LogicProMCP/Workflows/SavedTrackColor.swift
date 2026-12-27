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

        func reading(_ index: Int) -> Reading {
            guard rows.indices.contains(index) else { return .unknown("row_missing") }
            let row = rows[index]
            guard let label = row.channel, let uuid = row.uuid, let color = row.color,
                  data.routedChannels().filter({ $0.own == uuid }).count == 1,
                  row.rowID.contains(where: { $0 != 0 }),
                  rows.filter({ $0.rowID == row.rowID || $0.uuid == uuid || $0.name == row.name }).count == 1,
                  let object = try? data.trackObject(forChannel: label), object.uuid == uuid,
                  object.name == row.name, object.colour == color else { return .unknown("ambiguous_track_object") }
            return Reading(known: true, source: "saved_project", palette_index: color, strip: label,
                           object_uuid: Data(uuid).base64EncodedString(), row_uuid: Data(row.rowID).base64EncodedString())
        }
    }

    struct Reader: Sendable {
        let document: @Sendable () -> (path: String, modified: Bool)?
        let names: @Sendable () -> [Int: String]?

        func check(_ path: String, dirty: Bool? = false) throws {
            guard let observed = document() else { throw Failure("modified_unreadable") }
            guard observed.path.utf8.elementsEqual(path.utf8) else { throw Failure("document_moved") }
            if let dirty, observed.modified != dirty { throw Failure(dirty ? "no_modified_transition" : "modified") }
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
            guard let rail = names(), rail.count == rows.count, rows.indices.allSatisfy({ i in
                rail[i]?.utf8.elementsEqual(rows[i].name.utf8) == true
            }) else { throw Failure("rail_mismatch") }
            guard names() == rail, try OfflineProjectEditor.itemID(bundle, directory: true) == bundleID,
                  try OfflineProjectEditor.projectDataURL(bundle) == url,
                  try Stamp(url) == stamp, try OfflineOrganize.sha256(Array(Data(contentsOf: url))) == sha,
                  try Stamp(url) == stamp else { throw Failure("project_moved") }
            try check(path)
            guard try Stamp(url) == stamp else { throw Failure("project_moved") }
            return Snapshot(data: data, bundleID: bundleID, stamp: stamp, sha: sha, rows: rows)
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
        }, names: { AXLogicProElements.trackNames() })
    }

    // Compare the projected edit with the reopened bytes. Region placements
    // and their sequence headers include colour fields unknown to the name reader.
    static func verifies(_ before: Snapshot, _ after: Snapshot, index: Int, color: Int) throws -> Bool {
        let original = before.reading(index), current = after.reading(index)
        guard before.bundleID == after.bundleID, before.rows.count == after.rows.count,
              zip(before.rows, after.rows).allSatisfy({ $0.rowID == $1.rowID && $0.uuid == $1.uuid }),
              original.known, current.known, original.object_uuid == current.object_uuid,
              original.row_uuid == current.row_uuid, current.palette_index == color,
              let channel = original.strip, channel == current.strip else { return false }
        var expected = before.data
        try expected.setTrackColour(channel, color)
        func inventory(_ d: LogicProjectData) -> [Data] {
            var items = d.trackObjects().map { o in
                Data(o.uuid + [UInt8(o.colour)] + Array((o.name ?? "").utf8))
            }

            for send in d.sendsByOwner().values.flatMap({ $0 }).sorted(by: { $0.record.start < $1.record.start }) {
                let start = send.record.payload + LogicProjectData.Send.destUUIDAt
                items.append(Data(d.bytes[start..<(start + 16)]))
            }
            // Empty or unsupported MIDI placements can be absent from regions().
            // Compare their entry bytes and linked sequence headers too.
            var placed = Set<Int>()
            for sequence in d.sequences() {
                for event in d.events(of: sequence.events) where event.lines.count >= 4 &&
                    (event.type == LogicProjectData.Regions.audioEntry || event.type == LogicProjectData.Regions.midiEntry) {
                    items.append(Data(d.bytes[event.head..<(event.head + 80)]))
                    if event.type == LogicProjectData.Regions.midiEntry {
                        placed.insert(LogicProjectData.u32(d.bytes, event.head + LogicProjectData.Regions.slotAt))
                    }
                }
            }
            for record in d.records where record.tag == LogicProjectData.Audio.regionTag ||
                (record.tag == "qeSM" && placed.contains(LogicProjectData.u16(d.bytes, record.start + LogicProjectData.Markers.slotAt))) {
                items.append(Data(d.bytes[record.payload..<record.end]))
            }
            return items
        }
        return try OfflineOrganize.rows(expected) == after.rows && inventory(expected) == inventory(after.data)
            && expected.routedChannels() == after.data.routedChannels()
            && OfflineProjectEditor.state(expected) == OfflineProjectEditor.state(after.data)
    }
}

extension SavedTrackColor {
    struct Writer {
        let reader: Reader
        let select: @Sendable () async -> Bool
        let selected: @Sendable () -> [Int]?
        let press: (Int, () throws -> Void) throws -> Void
        let save: @Sendable (String) async -> Bool

        struct Outcome {
            let verified: Bool
            let attempted: Bool
            let reason: String
            let observed: Int?
        }

        func apply(path: String, index: Int, name: String, binding: Reading, expected: Int, color: Int) async -> Outcome {
            var attempted = false
            var observed: Int?
            do {
                let before = try reader.read(path)
                let target = before.reading(index)
                guard binding.known, target.known, target.object_uuid == binding.object_uuid,
                      target.row_uuid == binding.row_uuid, target.strip == binding.strip,
                      before.rows[index].name.utf8.elementsEqual(name.utf8) else { throw Failure("target_changed") }
                observed = target.palette_index
                guard observed == expected else { throw Failure("expected_before_mismatch") }
                guard (0..<96).contains(color), (0..<96).contains(expected), color != expected else {
                    throw Failure("need_distinct_palette_indices")
                }
                guard !Task.isCancelled, await select() else { throw Failure("selection_failed") }
                func unchanged() throws {
                    let file = try OfflineProjectEditor.projectDataURL(URL(fileURLWithPath: path))
                    guard !Task.isCancelled, reader.names()?[index]?.utf8.elementsEqual(name.utf8) == true,
                          selected() == [index],
                          try OfflineProjectEditor.itemID(URL(fileURLWithPath: path), directory: true) == before.bundleID,
                          try Stamp(file) == before.stamp,
                          try OfflineOrganize.sha256(Array(Data(contentsOf: file))) == before.sha,
                          try Stamp(file) == before.stamp else { throw Failure("selection_or_file_changed") }
                }
                try unchanged()
                try reader.check(path)
                try press(color) {
                    // Logic 13 (7801) marks both flat and stacked projects edited
                    // on opening Color alone. Keep the exact path and file proof.
                    try reader.check(path, dirty: nil)
                    try unchanged()
                    attempted = true
                    observed = nil
                }
                try unchanged()
                try reader.check(path, dirty: true)
                guard await save(path) else { throw Failure("save_unconfirmed") }
                let after = try reader.read(path)
                observed = after.reading(index).palette_index
                guard try verifies(before, after, index: index, color: color) else { throw Failure("saved_inventory_mismatch") }
                return Outcome(verified: true, attempted: true, reason: "saved_project", observed: observed)
            } catch {
                return Outcome(verified: false, attempted: attempted, reason: String(describing: error), observed: observed)
            }
        }
    }

    static func pressSwatch(_ index: Int, authorize: () throws -> Void) throws {
        guard let pid = ProcessUtils.logicProPID(), ProcessUtils.logicOwnsTheKeyboard() else { throw Failure("not_frontmost") }
        let app = AXHelpers.axApp(pid: pid)
        func palette() throws -> AXUIElement? {
            guard let windows: [AXUIElement] = AXHelpers.getAttribute(app, kAXWindowsAttribute as String)
            else { throw Failure("windows_unreadable") }
            let matches = windows.filter { AXLocalePolicy.trackColorWindow.matches(AXHelpers.getTitle($0)) }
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
            guard let bar: AXUIElement = AXHelpers.getAttribute(app, kAXMenuBarAttribute as String)
            else { throw Failure("menu_unreadable") }
            let menus = AXHelpers.getChildren(bar).filter {
                AXLocalePolicy.matchesMenuBarItem(AXLocalePolicy.trackMenuBar, role: AXHelpers.getRole($0) ?? "",
                                                  title: AXHelpers.getTitle($0) ?? "")
            }
            guard menus.count == 1 else { throw Failure("track_menu_unavailable") }
            let commands = AXHelpers.getChildren(menus[0]).flatMap { AXHelpers.getChildren($0) }.filter {
                AXHelpers.getRole($0) == kAXMenuItemRole as String &&
                    AXLocalePolicy.assignTrackColor.matches(AXHelpers.getTitle($0)) &&
                    AXHelpers.getIdentifier($0) == "globalMenuItemCall:"
            }
            guard commands.count == 1, AXHelpers.getAttribute(commands[0], kAXEnabledAttribute as String) == true,
                  ProcessUtils.logicOwnsTheKeyboard(), AXHelpers.performAction(commands[0], kAXPressAction as String)
            else { throw Failure("assign_color_unavailable") }
        }
        guard let window = try waitForPalette(open: true) else { throw Failure("palette_missing") }
        func closeOwned() throws {
            guard existing == nil else { return }
            guard let current = try palette() else { return }
            guard CFEqual(current, window),
                  let close: AXUIElement = AXHelpers.getAttribute(window, kAXCloseButtonAttribute as String),
                  AXHelpers.performAction(close, kAXPressAction as String) else { throw Failure("palette_close_failed") }
            _ = try waitForPalette(open: false)
        }
        do {
            var groups = [[AXUIElement]]()
            func visit(_ node: AXUIElement, _ depth: Int) {
                let children = AXHelpers.getChildren(node)
                if children.count == 96 { groups.append(children) }
                else if depth < 5 { for child in children { visit(child, depth + 1) } }
            }
            visit(window, 0)
            guard groups.count == 1, groups[0].indices.contains(index) else { throw Failure("palette_layout_unknown") }
            let cell = groups[0][index]
            guard case .success(let actions) = AXHelpers.getActionNamesResult(cell),
                  let current = try palette(), CFEqual(current, window) else { throw Failure("swatch_unreadable") }
            if actions.contains(kAXPressAction as String) {
                try authorize()
                guard ProcessUtils.logicOwnsTheKeyboard(), AXHelpers.performAction(cell, kAXPressAction as String)
                else { throw Failure("press_failed") }
            } else {
                guard actions.isEmpty, let origin = AXHelpers.getPosition(cell), let size = AXHelpers.getSize(cell),
                      size.width > 0, size.height > 0, let hitTest = AXHelpers.Runtime.production.elementAtPosition
                else { throw Failure("swatch_action_unavailable") }
                let point = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
                try authorize()
                guard case .success(.some(let hit)) = hitTest(app, point), CFEqual(hit, cell),
                      ProcessUtils.logicOwnsTheKeyboard(), AXMouseHelper.click(at: point)
                else { throw Failure("swatch_click_failed") }
            }
        } catch {
            try closeOwned()
            throw error
        }
        try closeOwned()
    }
}
