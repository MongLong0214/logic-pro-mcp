import ApplicationServices
import Foundation

// Track stacks (#1687): read the kind and membership of every stack, create folder and summing
// stacks, and flatten a folder stack.
//
// What Logic 13.0 (7801) exposes, measured ko-KR 2026-12-08 (evidence: bugs/1687 m1..m4):
// - A stack's main track is the header carrying an AXDisclosureTriangle. Members are NOT marked:
//   an expanded stack's members are ordinary headers at the same x, with no level, parent or
//   indentation attribute. The arrange triangle's AXPress answers 0 and changes nothing.
// - The Mixer strip of a stack's main track carries an AXSwitch described `Track Stack`; pressing
//   it collapses or expands the stack in the Tracks area and the Mixer alike. Membership is read by
//   that toggle: the headers that disappear (or appear) are the stack's descendants. Every toggle
//   is reversed and the restored rail is compared with the one read before.
// - A folder stack's header carries only mute, solo and volume; a summing stack's header carries
//   the same channel controls as an ordinary track (record, input monitoring, pan). In the Mixer a
//   folder strip has no input or output slot; a summing strip is an aux whose input is the bus its
//   members output to.
// - Selection: the arrange rail's AXSelectedChildren setter answers success and moves nothing; the
//   main Mixer's AXSelectedChildren moves the selection, including to several tracks at once.
// - Track > Create Track Stack… opens a sheet with two radio buttons (Folder / Summing) and
//   Create/Cancel. Logic then selects the new main track and its members; a new folder stack is
//   collapsed, a new summing stack is expanded.
// - Track > Flatten Stack on a summing stack removes the stack but leaves its aux strip and the
//   members' bus outputs behind, so a flatten or rebuild cannot be shown to preserve the summing
//   channel; those writes are refused before any change.
// - There is no menu command that adds or removes one member; Logic does that by drag only. A
//   flatten + create rebuild was tried and dropped (#1734 review): it is two writes whose middle
//   state loses track identity, so adding and removing members is not offered.

enum TrackStackKind: String, Sendable {
    case folder, summing
}

/// One visible track header, as the stack code needs it.
struct TrackStackRow: Equatable, Sendable {
    var name: String
    var isStackHeader: Bool?
    var collapsed: Bool?
    /// Channel controls on the header, by role: AXCheckBox and AXSlider children.
    var checkBoxes: Int
    var sliders: Int
    /// False when a child's role did not read, so the control counts may be short.
    var controlsReadable = true
    var selected: Bool?
    var muted: Bool?
    var soloed: Bool?
    var levelDB: String?
    var pan: Double?

    init(name: String, isStackHeader: Bool?, collapsed: Bool? = nil, checkBoxes: Int = 4, sliders: Int = 2,
         selected: Bool? = false, muted: Bool? = false, soloed: Bool? = false, levelDB: String? = "0.0", pan: Double? = 0) {
        self.name = name; self.isStackHeader = isStackHeader; self.collapsed = collapsed
        self.checkBoxes = checkBoxes; self.sliders = sliders; self.selected = selected
        self.muted = muted; self.soloed = soloed; self.levelDB = levelDB; self.pan = pan
    }

    /// What a member keeps through a flatten: the attributes compared before and after.
    var preserved: [String: Any] {
        ["name": name, "muted": muted ?? NSNull(), "soloed": soloed ?? NSNull(),
         "level_db": levelDB ?? NSNull(), "pan": pan ?? NSNull()]
    }

    var attributesObserved: Bool { muted != nil && soloed != nil && levelDB != nil && pan != nil }

    func sameAttributes(_ other: TrackStackRow) -> Bool {
        name == other.name && muted == other.muted && soloed == other.soloed
            && levelDB == other.levelDB && pan == other.pan
    }

    /// Identity used to prove a rail came back unchanged.
    func sameRow(_ other: TrackStackRow) -> Bool {
        name == other.name && isStackHeader == other.isStackHeader && collapsed == other.collapsed
    }
}

/// The live surface the stack engine drives. Production is `AXTrackStackSurface`.
protocol TrackStackSurface {
    /// Visible track headers in order, or nil when the rail did not read whole.
    func rows() -> [TrackStackRow]?
    /// Press the Mixer's `Track Stack` switch of the stack whose main track is visible row `row`.
    /// Pass the original rail only to undo an owned toggle, even after cancellation.
    func toggleDisclosure(row: Int, restoring original: [TrackStackRow]?) -> Bool
    /// Make exactly these visible rows the selection, through the Mixer.
    func select(rows: [Int]) -> Bool
    func pressCreateTrackStack() -> Bool
    /// The Create Track Stack sheet: choose the kind and confirm it reads chosen.
    func chooseInSheet(_ kind: TrackStackKind) -> Bool
    func pressSheetCreate() -> Bool
    func pressSheetCancel() -> Bool
    func sheetIsOpen() -> Bool
    func pressFlattenStack() -> Bool
    /// Poll until `check` holds or the bound passes.
    func wait(_ seconds: Double, until check: () -> Bool) -> Bool
}

/// A stack's main track and its direct members, in track order.
struct TrackStackNode: Equatable, Sendable {
    var header: String
    var kind: TrackStackKind?
    var collapsed: Bool?
    /// Position of the main track in the fully expanded track list.
    var position: Int
    /// Positions of its direct members in the fully expanded track list.
    var members: [Int]
}

/// The fully expanded track list: every track, its stack parent and depth.
struct TrackStackStructure: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        var row: TrackStackRow
        /// Index in the visible rail (logic://tracks), nil while hidden inside a collapsed stack.
        var visibleIndex: Int?
        var parent: Int?
        var depth: Int
        var kind: TrackStackKind?
    }
    var entries: [Entry]
    var stacks: [TrackStackNode]

    func stack(atVisible index: Int) -> TrackStackNode? {
        stacks.first { entries[$0.position].visibleIndex == index }
    }
    func position(ofVisible index: Int) -> Int? {
        entries.firstIndex { $0.visibleIndex == index }
    }

    var json: [String: Any] {
        [
            "tracks": entries.enumerated().map { position, entry -> [String: Any] in
                var row: [String: Any] = [
                    "position": position, "index": entry.visibleIndex ?? NSNull(), "name": entry.row.name,
                    "hidden": entry.visibleIndex == nil, "depth": entry.depth,
                    "stack_header_position": entry.parent ?? NSNull(),
                    "stack_header": entry.parent.map { entries[$0].row.name } ?? NSNull(),
                    "is_stack_header": entry.row.isStackHeader ?? NSNull(),
                ]
                if entry.row.isStackHeader == true {
                    row["stack_kind"] = entry.kind?.rawValue ?? NSNull()
                    row["stack_collapsed"] = entry.row.collapsed ?? NSNull()
                }
                return row
            },
            "stacks": stacks.map(nodeJSON),
        ]
    }

    func nodeJSON(_ node: TrackStackNode) -> [String: Any] {
        [
            "header": node.header, "header_position": node.position,
            "header_index": entries[node.position].visibleIndex ?? NSNull(),
            "kind": node.kind?.rawValue ?? NSNull(), "collapsed": node.collapsed ?? NSNull(),
            "members": node.members.map { entries[$0].row.name },
            "member_positions": node.members,
        ]
    }
}

enum TrackStackEngine {
    enum Failure: Error, Equatable {
        case railUnreadable
        case disclosureUnavailable(row: Int)
        case disclosureNotRestored(row: Int)
        case disclosureNoEffect(row: Int)
    }

    // MARK: Kind

    /// Folder or summing, from the header's channel controls (locale-free: roles only).
    ///
    /// A summing main track is a channel and shows what an ordinary track shows -- record, input
    /// monitoring, pan; a folder main track shows at most mute, solo and volume. More than two
    /// checkboxes or more than one slider is therefore summing. Fewer is folder only when an
    /// ordinary track on the same rail shows more, so the header configuration is known to display
    /// those controls; otherwise the kind is not readable and stays nil.
    static func kind(of row: TrackStackRow, among rows: [TrackStackRow]) -> TrackStackKind? {
        guard row.isStackHeader == true, row.controlsReadable else { return nil }
        if row.checkBoxes > 2 || row.sliders > 1 { return .summing }
        // Folder needs its own measured shape -- mute and solo, and volume -- not just "fewer";
        // a header showing no controls proves nothing (#1734 STACK-2).
        guard row.checkBoxes == 2, row.sliders == 1 else { return nil }
        let reference = rows.contains { $0.isStackHeader == false && $0.controlsReadable && ($0.checkBoxes > 2 || $0.sliders > 1) }
        return reference ? .folder : nil
    }

    // MARK: Structure read

    /// The fully expanded track list. Each stack's descendants are read by toggling its disclosure
    /// once and back; the rail must read the same afterwards or the read fails.
    static func readStructure(_ surface: TrackStackSurface) -> Result<TrackStackStructure, Failure> {
        guard let rows = surface.rows() else { return .failure(.railUnreadable) }
        var entries: [TrackStackStructure.Entry] = []
        var stacks: [TrackStackNode] = []
        do {
            try walk(surface, rail: rows, range: 0..<rows.count, visible: true, parent: nil, depth: 0,
                     entries: &entries, stacks: &stacks)
        } catch let failure as Failure {
            return .failure(failure)
        } catch {
            return .failure(.railUnreadable)
        }
        let all = entries.map(\.row)
        for i in entries.indices { entries[i].kind = kind(of: entries[i].row, among: all) }
        for i in stacks.indices { stacks[i].kind = entries[stacks[i].position].kind }
        stacks.sort { $0.position < $1.position }
        return .success(TrackStackStructure(entries: entries, stacks: stacks))
    }

    /// Append the rows of `rail[range]` (one nesting level and everything below it) to `entries`.
    /// `visible` says whether `rail` is the caller's original rail, whose indices are logic://tracks
    /// indices; rows revealed by expanding a collapsed stack have no visible index.
    private static func walk(
        _ surface: TrackStackSurface, rail: [TrackStackRow], range: Range<Int>, visible: Bool,
        parent: Int?, depth: Int, entries: inout [TrackStackStructure.Entry], stacks: inout [TrackStackNode]
    ) throws {
        var i = range.lowerBound
        while i < range.upperBound {
            let row = rail[i]
            let position = entries.count
            entries.append(.init(row: row, visibleIndex: visible ? i : nil, parent: parent, depth: depth, kind: nil))
            if let index = parent { stacksAppendMember(&stacks, header: index, member: position) }
            guard let isHeader = row.isStackHeader else { throw Failure.railUnreadable }
            guard isHeader else { i += 1; continue }
            stacks.append(.init(header: row.name, kind: nil, collapsed: row.collapsed, position: position, members: []))
            if row.collapsed == true {
                // Expand, read what appeared (recursively), collapse back.
                guard surface.toggleDisclosure(row: i, restoring: nil) else {
                    throw unchangedOr(surface, rail: rail, row: i, .disclosureUnavailable(row: i))
                }
                var expanded: [TrackStackRow]?
                _ = surface.wait(2) {
                    expanded = surface.rows()
                    return (expanded?.count ?? 0) > rail.count
                }
                guard let open = expanded, open.count > rail.count else {
                    // No second press: report what the rail reads now (#1687 STACK-3).
                    throw unchangedOr(surface, rail: rail, row: i, .disclosureNoEffect(row: i))
                }
                let count = open.count - rail.count
                do {
                    try walk(surface, rail: open, range: (i + 1)..<(i + 1 + count), visible: false,
                             parent: position, depth: depth + 1, entries: &entries, stacks: &stacks)
                } catch {
                    // Close what this level opened before reporting the inner failure (#1687 STACK-3).
                    try restore(surface, row: i, to: rail)
                    throw error
                }
                try restore(surface, row: i, to: rail)
                i += 1
            } else {
                // Collapse, count what disappeared, expand back; the members are visible here.
                guard surface.toggleDisclosure(row: i, restoring: nil) else {
                    throw unchangedOr(surface, rail: rail, row: i, .disclosureUnavailable(row: i))
                }
                var closed: [TrackStackRow]?
                _ = surface.wait(2) {
                    closed = surface.rows()
                    return (closed?.count ?? Int.max) < rail.count
                }
                guard let shut = closed, shut.count < rail.count else {
                    throw unchangedOr(surface, rail: rail, row: i, .disclosureNoEffect(row: i))
                }
                let count = rail.count - shut.count
                try restore(surface, row: i, to: rail)
                try walk(surface, rail: rail, range: (i + 1)..<(i + 1 + count), visible: visible,
                         parent: position, depth: depth + 1, entries: &entries, stacks: &stacks)
                i += 1 + count
            }
        }
    }

    private static func stacksAppendMember(_ stacks: inout [TrackStackNode], header: Int, member: Int) {
        if let s = stacks.firstIndex(where: { $0.position == header }) { stacks[s].members.append(member) }
    }

    /// `failure` when the rail still reads as `rail` (nothing changed); otherwise the press took
    /// effect after all and the change is reported as not restored.
    private static func unchangedOr(_ surface: TrackStackSurface, rail: [TrackStackRow], row: Int, _ failure: Failure) -> Failure {
        guard let now = surface.rows(), now.count == rail.count, zip(now, rail).allSatisfy({ $0.sameRow($1) }) else {
            return .disclosureNotRestored(row: row)
        }
        return failure
    }

    /// Close a disclosure this request opened and confirm the rail reads as `rail` again.
    static func closeOwned(_ surface: TrackStackSurface, row: Int, to rail: [TrackStackRow]) -> Bool {
        (try? restore(surface, row: row, to: rail)) != nil
    }

    private static func restore(_ surface: TrackStackSurface, row: Int, to rail: [TrackStackRow]) throws {
        // The Mixer rebuilds its strips after the first press, so the switch may be unreadable for a moment.
        // `toggleDisclosure` answers true only when it pressed: this waits for the switch and presses it once.
        guard surface.wait(2, until: { surface.toggleDisclosure(row: row, restoring: rail) }) else {
            throw Failure.disclosureNotRestored(row: row)
        }
        let back = surface.wait(2) {
            guard let now = surface.rows(), now.count == rail.count else { return false }
            return zip(now, rail).allSatisfy { $0.sameRow($1) }
        }
        guard back else { throw Failure.disclosureNotRestored(row: row) }
    }

    // MARK: Results

    static func stateC(_ error: HonestContract.FailureError, reason: String, hint: String,
                       action: String, written: Bool, residual: Any? = nil, extras: [String: Any] = [:]) -> ChannelResult {
        var details: [String: Any] = [
            "operation": "track.stack", "action": action, "reason": reason,
            "write_attempted": written, "terminal": true, "terminal_scope": "mcp_request_only",
            "human_intervention_required": false, "human_intervention_requests": 0,
            "human_dependent_transitions": 0, "safe_to_retry": !written,
        ]
        if let residual { details["residual_state"] = residual }
        for (k, v) in extras { details[k] = v }
        return .error(HonestContract.encodeStateC(error: error, hint: hint, extras: details))
    }

    static func failureResult(_ failure: Failure, action: String, written: Bool, surface: TrackStackSurface) -> ChannelResult {
        let (reason, hint): (String, String)
        switch failure {
        case .railUnreadable:
            (reason, hint) = ("track_rail_unreadable", "The track headers did not read whole; nothing about stacks is claimed.")
        case .disclosureUnavailable(let row):
            (reason, hint) = ("stack_disclosure_unavailable",
                              "The Mixer's Track Stack switch for track \(row) was not found; show the Mixer (all strips) and retry.")
        case .disclosureNoEffect(let row):
            (reason, hint) = ("stack_disclosure_no_effect", "Pressing the Track Stack switch of track \(row) did not change the track list.")
        case .disclosureNotRestored(let row):
            (reason, hint) = ("stack_disclosure_not_restored",
                              "The disclosure of the stack at track \(row) could not be returned to how it was; the residual track list is reported.")
        }
        var changed = written
        if case .disclosureNotRestored = failure { changed = true }
        return stateC(.readbackUnavailable, reason: reason, hint: hint, action: action, written: changed,
                      residual: residualRows(surface))
    }

    static func residualRows(_ surface: TrackStackSurface) -> Any {
        guard let rows = surface.rows() else { return "unreadable" }
        return rows.enumerated().map { index, row -> [String: Any] in
            ["index": index, "name": row.name, "is_stack_header": row.isStackHeader ?? NSNull(),
             "stack_collapsed": row.collapsed ?? NSNull(), "selected": row.selected ?? NSNull()]
        }
    }

    // MARK: Read

    static func read(_ surface: TrackStackSurface) -> ChannelResult {
        switch readStructure(surface) {
        case .failure(let failure): return failureResult(failure, action: "read", written: false, surface: surface)
        case .success(let structure):
            var body = structure.json
            body["operation"] = "track.stack"; body["action"] = "read"
            body["disclosure_restored"] = true
            return .success(HonestContract.encodeStateA(extras: body))
        }
    }

    // MARK: Create

    static func create(_ surface: TrackStackSurface, kind: TrackStackKind, indices: [Int]) -> ChannelResult {
        let action = "create"
        guard !indices.isEmpty, Set(indices).count == indices.count else {
            return stateC(.invalidParams, reason: "indices_invalid", hint: "indices must be unique track indices.", action: action, written: false)
        }
        let before: TrackStackStructure
        switch readStructure(surface) {
        case .failure(let failure): return failureResult(failure, action: action, written: false, surface: surface)
        case .success(let s): before = s
        }
        let targets = indices.sorted()
        let positions = targets.compactMap(before.position(ofVisible:))
        guard positions.count == targets.count else {
            return stateC(.elementNotFound, reason: "track_not_found", hint: "A requested track index is not a visible track.",
                          action: action, written: false)
        }
        // Logic refuses tracks of different stack nesting levels; refuse here, before any change.
        let parents = Set(positions.map { before.entries[$0].parent ?? -1 })
        guard parents.count == 1 else {
            return stateC(.invalidParams, reason: "different_nesting_levels",
                          hint: "The requested tracks are not members of the same stack (or all top-level); nothing was changed.",
                          action: action, written: false)
        }
        let names = positions.map { before.entries[$0].row.name }
        if let refusal = refuseAmbiguousNames(names, in: before, action: action) { return refusal }
        let writes = performCreate(surface, kind: kind, rows: targets, action: action)
        if let failure = writes { return failure }
        return verifyCreated(surface, kind: kind, memberNames: names, positions: positions,
                             before: before, action: action, extras: ["requested_indices": targets])
    }

    /// Select exactly `rows` and run Create Track Stack… with `kind`. Nil when Create was pressed.
    /// On any failure the sheet is cancelled and the selection is put back.
    private static func performCreate(_ surface: TrackStackSurface, kind: TrackStackKind, rows: [Int], action: String) -> ChannelResult? {
        let original = surface.rows()?.enumerated().filter { $0.element.selected == true }.map(\.offset)
        guard surface.select(rows: rows) else {
            if let original, !original.isEmpty { _ = surface.select(rows: original) }
            return stateC(.trackSelectionFailed, reason: "selection_not_exact",
                          hint: "The requested tracks could not be made the exact selection through the Mixer; no stack command was sent.",
                          action: action, written: true, residual: residualRows(surface))
        }
        guard surface.pressCreateTrackStack(), surface.wait(3, until: surface.sheetIsOpen) else {
            if let original, !original.isEmpty { _ = surface.select(rows: original) }
            return stateC(.dialogNotFound, reason: "create_sheet_not_shown",
                          hint: "Track > Create Track Stack… did not open its sheet; nothing was created.",
                          action: action, written: true, residual: residualRows(surface))
        }
        guard surface.chooseInSheet(kind), surface.pressSheetCreate() else {
            _ = surface.pressSheetCancel()
            let closed = surface.wait(2) { !surface.sheetIsOpen() }
            if closed, let original, !original.isEmpty { _ = surface.select(rows: original) }
            return stateC(.axWriteFailed, reason: "create_sheet_choice_failed",
                          hint: "The \(kind.rawValue) choice or Create could not be pressed."
                              + (closed ? " The sheet closed." : " The remaining panel was left open."),
                          action: action, written: true, residual: residualRows(surface))
        }
        guard surface.wait(3, until: { !surface.sheetIsOpen() }) else {
            _ = surface.pressSheetCancel()
            let closed = surface.wait(2) { !surface.sheetIsOpen() }
            if closed, let original, !original.isEmpty { _ = surface.select(rows: original) }
            return stateC(.axWriteFailed, reason: "create_sheet_stayed_open",
                          hint: "Create was pressed, but the sheet stayed open"
                            + (closed ? "; it was cancelled." : " and could not be cancelled."),
                          action: action, written: true, residual: residualRows(surface))
        }
        return nil
    }

    /// The created stack must sit where the first member was, be of `kind`, and have exactly
    /// `memberNames` as direct members, in order.
    private static func verifyCreated(
        _ surface: TrackStackSurface, kind: TrackStackKind, memberNames: [String], positions: [Int],
        before: TrackStackStructure, action: String, extras: [String: Any]
    ) -> ChannelResult {
        _ = surface.wait(3) { (surface.rows()?.contains { $0.isStackHeader == true } ?? false) }
        let after: TrackStackStructure
        switch readStructure(surface) {
        case .failure(let failure): return failureResult(failure, action: action, written: true, surface: surface)
        case .success(let s): after = s
        }
        let firstPosition = positions[0]
        let created = after.stacks.first { $0.position == firstPosition }
        guard let node = created, after.entries.count == before.entries.count + 1 else {
            return stateC(.readbackMismatch, reason: "created_stack_not_found",
                          hint: "No new stack main track was read where the first member was; the residual track list is reported.",
                          action: action, written: true, residual: after.json)
        }
        let members = node.members.map { after.entries[$0].row.name }
        var body = extras
        body["operation"] = "track.stack"; body["action"] = action
        body["stack"] = after.nodeJSON(node)
        body["requested_kind"] = kind.rawValue
        body["requested_members"] = memberNames
        let header = node.header.trimmingCharacters(in: .whitespacesAndNewlines)
        // Entries are in preorder, including hidden descendants. Move each selected
        // subtree intact under the new header while keeping all other rows in order.
        var grouped = Set(positions)
        for (index, entry) in before.entries.enumerated() {
            if let parent = entry.parent, grouped.contains(parent) { grouped.insert(index) }
        }
        let indices = before.entries.indices
        let order = Array(indices.prefix(firstPosition)) + indices.filter(grouped.contains)
            + indices.dropFirst(firstPosition).filter { !grouped.contains($0) }
        let survivors = after.entries.enumerated().filter { $0.offset != firstPosition }
        let preserved = zip(survivors, order).allSatisfy { current, index in
            let original = before.entries[index]
            return current.element.row.name.utf8.elementsEqual(original.row.name.utf8)
                && current.element.kind == original.kind
                && current.element.depth == original.depth + (grouped.contains(index) ? 1 : 0)
        }
        guard !header.isEmpty, header != "0", node.kind == kind,
              members.elementsEqual(memberNames, by: { $0.utf8.elementsEqual($1.utf8) }),
              preserved, after.entries[firstPosition].depth == before.entries[firstPosition].depth,
              let index = after.entries[firstPosition].visibleIndex,
              let settled = surface.rows(), settled.indices.contains(index),
              settled[index].isStackHeader == true, settled[index].name.utf8.elementsEqual(node.header.utf8) else {
            return stateC(.readbackMismatch, reason: "created_stack_mismatch",
                          hint: "A stack was created but its name, kind or preserved track names could not be verified.",
                          action: action, written: true, residual: after.json, extras: body)
        }
        body["tracks"] = after.json["tracks"]
        return .success(HonestContract.encodeStateA(extras: body))
    }

    // MARK: Flatten

    static func flatten(_ surface: TrackStackSurface, index: Int) -> ChannelResult {
        let action = "flatten"
        let before: TrackStackStructure
        switch readStructure(surface) {
        case .failure(let failure): return failureResult(failure, action: action, written: false, surface: surface)
        case .success(let s): before = s
        }
        guard let node = before.stack(atVisible: index) else {
            return stateC(.invalidParams, reason: "not_a_stack_header", hint: "Track \(index) is not a stack's main track.",
                          action: action, written: false)
        }
        if let refusal = refuseUnprovable(node, action: action) { return refusal }
        let names = [node.header] + before.entries.indices
            .filter { isDescendant($0, of: node.position, in: before) }.map { before.entries[$0].row.name }
        if let refusal = refuseAmbiguousNames(names, in: before, action: action) { return refusal }
        return flattenFolder(surface, node: node, index: index, before: before, action: action)
    }

    /// Readback compares tracks by name, so a name that occurs more than once anywhere in the
    /// project cannot prove which track moved; refuse before any change (#1687 STACK-1).
    static func refuseAmbiguousNames(_ names: [String], in structure: TrackStackStructure, action: String) -> ChannelResult? {
        let all = structure.entries.map(\.row.name)
        let duplicated = Set(names.filter { name in all.filter { $0 == name }.count > 1 })
        guard !duplicated.isEmpty else { return nil }
        return stateC(.invalidParams, reason: "ambiguous_track_names",
                      hint: "Track names \(duplicated.sorted()) occur more than once, so the readback could not tell them apart; rename them and retry. Nothing was changed.",
                      action: action, written: false)
    }

    /// Summing (and unreadable-kind) stacks are refused before any change: Logic's flatten leaves
    /// the summing aux and the members' bus outputs behind, which no readback here can show to be
    /// the preserved routing and plug-ins of the stack.
    static func refuseUnprovable(_ node: TrackStackNode, action: String) -> ChannelResult? {
        switch node.kind {
        case .folder: return nil
        case .summing:
            return stateC(.unsupportedMode, reason: "summing_stack_preservation_unprovable",
                          hint: "'\(node.header)' is a summing stack. Flattening or rebuilding it cannot be shown to preserve the summing channel's routing and plug-ins, so nothing was changed.",
                          action: action, written: false, extras: ["stack_kind": "summing"])
        case nil:
            return stateC(.readbackUnavailable, reason: "stack_kind_unreadable",
                          hint: "The kind of '\(node.header)' could not be read from its header; nothing was changed.",
                          action: action, written: false)
        }
    }

    private static func flattenFolder(
        _ surface: TrackStackSurface, node: TrackStackNode, index: Int, before: TrackStackStructure, action: String
    ) -> ChannelResult {
        var expandedByUs = false
        guard let original = surface.rows() else {
            return stateC(.readbackUnavailable, reason: "track_rail_unreadable", hint: "The track headers did not read whole.",
                          action: action, written: false)
        }
        // Undo an expansion this request made; the result says whether the rail came back.
        func close(_ reason: String, _ error: HonestContract.FailureError, _ hint: String, written: Bool) -> ChannelResult {
            var extras: [String: Any] = [:]
            if expandedByUs { extras["disclosure_restored"] = closeOwned(surface, row: index, to: original) }
            return stateC(error, reason: reason, hint: hint, action: action, written: written || expandedByUs,
                          residual: residualRows(surface), extras: extras)
        }
        if node.collapsed == true {
            // The members must be visible to compare their attributes before and after.
            let pressed = surface.toggleDisclosure(row: index, restoring: nil)
            guard pressed, surface.wait(2, until: { (surface.rows()?.count ?? 0) > original.count }) else {
                let changed = unchangedOr(surface, rail: original, row: index, .disclosureNoEffect(row: index)) != .disclosureNoEffect(row: index)
                return stateC(.axWriteFailed, reason: "stack_disclosure_unavailable",
                              hint: "The collapsed stack could not be expanded through the Mixer; nothing was flattened.",
                              action: action, written: changed, residual: residualRows(surface))
            }
            expandedByUs = true
        }
        guard let rail = surface.rows(), rail.indices.contains(index), rail[index].isStackHeader == true else {
            return close("track_rail_unreadable", .readbackUnavailable, "The track headers did not read whole.", written: false)
        }
        let members = Array(rail[(index + 1)..<min(rail.count, index + 1 + visibleDescendantCount(node, in: before))])
        guard members.allSatisfy(\.attributesObserved) else {
            return close("member_attributes_unreadable", .readbackUnavailable,
                         "A member's mute, solo, volume or pan did not read, so preservation could not be shown; Flatten Stack was not sent.",
                         written: false)
        }
        guard surface.select(rows: [index]) else {
            return close("selection_not_exact", .trackSelectionFailed,
                         "The stack's main track could not be made the only selection; Flatten Stack was not sent.", written: true)
        }
        guard surface.pressFlattenStack() else {
            return close("flatten_menu_unavailable", .elementNotFound,
                         "Track > Flatten Stack was not found or not pressable; nothing was flattened.", written: true)
        }
        _ = surface.wait(3) { (surface.rows()?.count ?? rail.count) == rail.count - 1 }
        guard let now = surface.rows() else {
            return stateC(.readbackUnavailable, reason: "track_rail_unreadable", hint: "The track headers did not read after Flatten Stack.",
                          action: action, written: true)
        }
        // The main track is gone and every member is where the stack was, attributes unchanged.
        var expected = rail
        expected.remove(at: index)
        let landed = now.count == expected.count
            && zip(now, expected).allSatisfy { $0.name == $1.name }
            && zip(now[index...], members).allSatisfy { $0.attributesObserved && $0.sameAttributes($1) }
        var body: [String: Any] = [
            "operation": "track.stack", "action": action, "stack": before.nodeJSON(node),
            "members_before": members.map(\.preserved),
            "members_after": Array(now[min(index, now.count)...].prefix(members.count)).map(\.preserved),
        ]
        guard landed else {
            return stateC(.readbackMismatch, reason: "flatten_readback_mismatch",
                          hint: "After Flatten Stack the members or their attributes do not read as they were; the residual track list is reported.",
                          action: action, written: true, residual: residualRows(surface), extras: body)
        }
        body["tracks"] = residualRows(surface)
        return .success(HonestContract.encodeStateA(extras: body))
    }

    /// Rows of the stack that are visible once the stack itself is expanded: its descendants,
    /// except those inside a nested stack that is collapsed.
    static func visibleDescendantCount(_ node: TrackStackNode, in structure: TrackStackStructure) -> Int {
        structure.entries.indices.filter { position in
            guard isDescendant(position, of: node.position, in: structure) else { return false }
            var parent = structure.entries[position].parent
            while let p = parent, p != node.position {
                if structure.entries[p].row.collapsed == true { return false }
                parent = structure.entries[p].parent
            }
            return true
        }.count
    }

    static func isDescendant(_ position: Int, of header: Int, in structure: TrackStackStructure) -> Bool {
        var parent = structure.entries[position].parent
        while let p = parent {
            if p == header { return true }
            parent = structure.entries[p].parent
        }
        return false
    }
}

/// The live Logic surface: track headers from the arrange rail, actuation through the main Mixer
/// and the Track menu, labels only from `AXLocalePolicy`.
struct AXTrackStackSurface: TrackStackSurface {
    let runtime: AXLogicProElements.Runtime
    var watch: AccessibilityChannel.PanelWatch? = nil

    private var ax: AXHelpers.Runtime { runtime.ax }

    private func window() -> AXUIElement? {
        if case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime) { return window }
        return nil
    }

    private func headers() -> [AXUIElement]? {
        guard let window = window(),
              case .read(let headers) = AXLogicProElements.allTrackHeadersRead(in: window, runtime: runtime) else { return nil }
        return headers
    }

    func rows() -> [TrackStackRow]? {
        guard let headers = headers() else { return nil }
        var out: [TrackStackRow] = []
        for (index, header) in headers.enumerated() {
            guard case .success(let children) = AXHelpers.childrenResult(header, runtime: ax) else { return nil }
            var boxes = 0, sliders = 0, readable = true
            for child in children {
                switch AXHelpers.getRole(child, runtime: ax) {
                case nil: readable = false   // could hide a channel control: no kind from this row (#1687 STACK-2)
                case kAXCheckBoxRole as String: boxes += 1
                case kAXSliderRole as String: sliders += 1
                default: break
                }
            }
            let state = AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: false, stop: { false })) {
                AXValueExtractors.extractTrackState(from: header, index: index, runtime: ax,
                                                    readingTypeHelp: false, stoppingBeforeHelp: { false })
            }
            guard let state, state.liveIdentityBacked == true else { return nil }
            var row = TrackStackRow(name: state.name, isStackHeader: state.isStackHeader, collapsed: state.stackCollapsed,
                                    checkBoxes: boxes, sliders: sliders, selected: state.selectionReadback,
                                    muted: state.isMuted, soloed: state.isSoloed,
                                    levelDB: AXValueExtractors.trackHeaderLevelDB(from: header, runtime: ax),
                                    pan: AXValueExtractors.trackHeaderPanIfReadable(from: header, runtime: ax))
            row.controlsReadable = readable
            out.append(row)
        }
        return out
    }

    static func permitsStripNameMismatch(
        rows: [TrackStackRow], index: Int, disclosure: Int, restoring original: [TrackStackRow]?,
        onlySelectedStrip: () -> Bool
    ) -> Bool {
        guard rows.indices.contains(index), rows[index].isStackHeader == true else { return false }
        // A renamed target still requires independent exclusive selection.
        if disclosure == index {
            return AccessibilityChannel.selectionStatesAreExclusive(rows.map(\.selected), index: index)
                && onlySelectedStrip()
        }
        // A newly revealed stack may retain its old aux name. It is never
        // pressed here. Only close the original outer stack, and only when
        // removing the revealed interval reconstructs the entire prior rail.
        guard let original, original.indices.contains(disclosure),
              original[disclosure].isStackHeader == true, original[disclosure].collapsed == true,
              rows.count > original.count, rows[disclosure].collapsed == false else { return false }
        let added = rows.count - original.count
        guard index > disclosure, index <= disclosure + added else { return false }
        return original.indices.allSatisfy { position in
            var current = rows[position > disclosure ? position + added : position]
            if position == disclosure { current.collapsed = true }
            return current.sameRow(original[position])
        }
    }

    /// Selection always requires exact names. Disclosure can use additional identity evidence.
    func mixerStrips(
        matching rows: [TrackStackRow], disclosure: Int? = nil, restoring original: [TrackStackRow]? = nil
    ) -> (mixer: AXUIElement, strips: [AXUIElement])? {
        guard let window = window(),
              case .found(let mixer) = AXLogicProElements.mixerAreaLookup(in: window, runtime: runtime),
              let strips = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: ax)?.strips,
              strips.count >= rows.count else { return nil }
        for (index, row) in rows.enumerated() {
            guard let name = AXPluginInstanceIdentity.nameForComparison(strips[index], runtime: ax), !name.isEmpty else { return nil }
            if name.utf8.elementsEqual(row.name.utf8) { continue }
            guard let disclosure, Self.permitsStripNameMismatch(
                rows: rows, index: index, disclosure: disclosure, restoring: original,
                onlySelectedStrip: {
                    guard case .observed(let only) = AXMixerStripBinding.selectedChildRead(
                        of: mixer, census: strips, runtime: ax) else { return false }
                    return CFEqual(only, strips[index])
                }) else { return nil }
        }
        return (mixer, strips)
    }

    func toggleDisclosure(row: Int, restoring original: [TrackStackRow]?) -> Bool {
        guard let rows = rows(), rows.indices.contains(row),
              let mixer = mixerStrips(matching: rows, disclosure: row, restoring: original),
              case .success(let children) = AXHelpers.childrenResult(mixer.strips[row], runtime: ax) else { return false }
        let switches = children.filter {
            AXHelpers.getRole($0, runtime: ax) == (kAXButtonRole as String)
                && AXLocalePolicy.mixerTrackStackSwitch.matches(AXHelpers.getDescription($0, runtime: ax))
        }
        guard switches.count == 1 else { return false }
        if original != nil { Press.once(switches[0], runtime: ax); return true }
        return Self.actuate { Press.once(switches[0], runtime: ax); return true }
    }

    func select(rows wanted: [Int]) -> Bool {
        select(rows: wanted, permittingWrite: { true })
    }

    func select(rows wanted: [Int], permittingWrite: () -> Bool) -> Bool {
        guard let rows = rows(), wanted.allSatisfy(rows.indices.contains), let mixer = mixerStrips(matching: rows),
              AXHelpers.isAttributeSettable(mixer.mixer, kAXSelectedChildrenAttribute, runtime: ax) == true else { return false }
        let target = Set(wanted)
        func exact(_ current: [TrackStackRow]) -> Bool {
            guard current.count == rows.count,
                  current.indices.allSatisfy({ current[$0].selected == target.contains($0) }),
                  let live = ControlSelection.Mixer.read(runtime), CFEqual(live.owner, mixer.mixer),
                  live.strips.elementsEqual(mixer.strips, by: { CFEqual($0, $1) }) else { return false }
            return Set(live.selected) == target
        }
        if exact(rows) { return true }
        // Undo can leave extra selected strips behind the exact requested rail.
        ControlSelection.regions?.prepare(runtime)
        guard permittingWrite(), Self.actuate({
            ControlSelection.regions?.capture(runtime)
            _ = AXHelpers.setAttribute(mixer.mixer, kAXSelectedChildrenAttribute, wanted.map { mixer.strips[$0] } as CFArray, runtime: ax)
            return true
        }) else { return false }
        return wait(1.5) {
            guard let now = self.rows(), now.count == rows.count else { return false }
            return exact(now)
        }
    }

    private func pressMenu(_ item: AXLocalePolicy.LabelSet) -> Bool {
        guard let element = AXLogicProElements.menuItem(labelPath: [AXLocalePolicy.trackMenuBar, item], runtime: runtime),
              AXHelpers.getAttribute(element, kAXEnabledAttribute as String, runtime: ax) as Bool? == true else { return false }
        return Self.actuate { Press.once(element, runtime: ax); return true }
    }

    func pressCreateTrackStack() -> Bool {
        guard let watch, let current = window(), CFEqual(current, watch.owner),
              watch.additions()?.isEmpty == true else { return false }
        return pressMenu(AXLocalePolicy.createTrackStackMenuItem)
    }
    func pressFlattenStack() -> Bool { pressMenu(AXLocalePolicy.flattenStackMenuItem) }

    private func sheet() -> AXUIElement? { watch?.identified() }

    func sheetIsOpen() -> Bool {
        guard let watch else { return false }
        return watch.additions()?.isEmpty != true
    }

    private func sheetChild(role: String, _ label: AXLocalePolicy.LabelSet) -> AXUIElement? {
        guard let sheet = sheet(), case .success(let children) = AXHelpers.childrenResult(sheet, runtime: ax) else { return nil }
        let found = children.filter {
            AXHelpers.getRole($0, runtime: ax) == role && label.matches(AXHelpers.getTitle($0, runtime: ax))
        }
        return found.count == 1 ? found[0] : nil
    }

    func chooseInSheet(_ kind: TrackStackKind) -> Bool {
        let (wanted, other) = kind == .folder
            ? (AXLocalePolicy.folderStackRadio, AXLocalePolicy.summingStackRadio)
            : (AXLocalePolicy.summingStackRadio, AXLocalePolicy.folderStackRadio)
        guard let radio = sheetChild(role: kAXRadioButtonRole as String, wanted),
              let otherRadio = sheetChild(role: kAXRadioButtonRole as String, other) else { return false }
        func value(_ element: AXUIElement) -> Int? {
            (AXHelpers.getAttribute(element, kAXValueAttribute as String, runtime: ax) as NSNumber?)?.intValue
        }
        if value(radio) != 1 { guard Self.actuate({ Press.once(radio, runtime: ax); return true }) else { return false } }
        return wait(1) { value(radio) == 1 && value(otherRadio) == 0 }
    }

    func pressSheetCreate() -> Bool {
        guard let button = sheetChild(role: kAXButtonRole as String, AXLocalePolicy.createButton) else { return false }
        return Self.actuate { Press.once(button, runtime: ax); return true }
    }

    func pressSheetCancel() -> Bool { watch?.close() == true }

    /// True when the press went out; what it did is read by the caller, never taken from the answer (#1991).
    /// The actuation seam: after every lookup, immediately before the AX write. A cancelled task or
    /// a request whose deadline has won starts no new write (#1734 STACK-5). Cancel and restoring
    /// presses are cleanup and do not pass through here.
    static func actuate(_ write: () -> Bool) -> Bool {
        guard !Task.isCancelled, OperationTraceContext.routePermittedAfterDeadlineEffect() else { return false }
        return write()
    }

    func wait(_ seconds: Double, until check: () -> Bool) -> Bool {
        ReadbackPoll.until(bound: UInt32(seconds * 1_000_000), step: 50_000, confirm: false, check: check)
    }
}

extension AccessibilityChannel {
    /// `track.stack`: params `action` (read | create | flatten), `kind`, `indices` (comma-separated),
    /// `stack_index`.
    static func trackStack(params: [String: String], runtime: AXLogicProElements.Runtime) async -> ChannelResult {
        let surface = AXTrackStackSurface(runtime: runtime)
        let action = params["action"] ?? ""
        // No frontmost gate: every actuation here is an AX setter or AXPress (Mixer selection,
        // Track menu, sheet), measured to act with Logic in the background, and each is read back.
        func int(_ key: String) -> Int? { params[key].flatMap { Int($0) } }
        switch action {
        case "read":
            return TrackStackEngine.read(surface)
        case "create":
            guard let kind = params["kind"].flatMap(TrackStackKind.init(rawValue:)) else {
                return TrackStackEngine.stateC(.invalidParams, reason: "kind_invalid", hint: "kind must be folder or summing.",
                                               action: action, written: false)
            }
            let indices = (params["indices"] ?? "").split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard case .found(let owner) = AXLogicProElements.arrangeWindowRead(runtime: runtime),
                  let watch = PanelWatch(owner: owner, runtime: runtime, kind: .stack) else {
                return TrackStackEngine.stateC(.readbackUnavailable, reason: "sheet_baseline",
                    hint: "The project window must be readable and free of sheets.", action: action, written: false)
            }
            let creating = AXTrackStackSurface(runtime: runtime, watch: watch)
            let result = TrackStackEngine.create(creating, kind: kind, indices: indices)
            guard watch.additions()?.isEmpty != true else { return result }
            return watch.reporting(result, key: "sheet_closed", closed: watch.close())
        case "flatten":
            guard let index = int("stack_index") else {
                return TrackStackEngine.stateC(.invalidParams, reason: "index_invalid", hint: "flatten requires stack_index.", action: action, written: false)
            }
            return TrackStackEngine.flatten(surface, index: index)
        default:
            return TrackStackEngine.stateC(.invalidParams, reason: "action_invalid",
                hint: "action must be read, create or flatten.", action: action, written: false)
        }
    }
}
