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
    struct Binding: Equatable, @unchecked Sendable {
        let window: AXUIElement
        let document: String?
        let header: AXUIElement

        static func == (lhs: Self, rhs: Self) -> Bool {
            CFEqual(lhs.window, rhs.window) && lhs.document == rhs.document && CFEqual(lhs.header, rhs.header)
        }
    }
    var route: AuxBus.Strip?
    var binding: Binding?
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

    func observed(kind: TrackStackKind?) -> Bool {
        muted != nil && soloed != nil && levelDB != nil && (kind == .folder || pan != nil)
            && (isStackHeader == false || kind != nil)
    }

    func sameAttributes(_ other: TrackStackRow) -> Bool {
        name == other.name && muted == other.muted && soloed == other.soloed
            && levelDB == other.levelDB && pan == other.pan
    }

    // Disclosure can rebuild the rail. Structural equality permits UI cleanup
    // and can veto a write, but never certifies a mutation.
    func sameProjectRow(_ other: TrackStackRow) -> Bool {
        guard sameRow(other) else { return false }
        guard let a = binding, let b = other.binding, let document = a.document, !document.isEmpty else { return false }
        return CFEqual(a.window, b.window) && document == b.document
    }

    func stillBound(to other: TrackStackRow) -> Bool {
        guard sameProjectRow(other) else { return false }
        guard let a = binding, let b = other.binding else { return false }
        return CFEqual(a.header, b.header)
    }

    /// Identity used to prove a rail came back unchanged.
    func sameRow(_ other: TrackStackRow) -> Bool {
        name.utf8.elementsEqual(other.name.utf8) && isStackHeader == other.isStackHeader && collapsed == other.collapsed
    }
}

/// The live surface the stack engine drives. Production is `AXTrackStackSurface`.
protocol TrackStackSurface {
    /// Visible track headers in order, or nil when the rail did not read whole.
    func rows() -> [TrackStackRow]?
    /// The rows without their channel controls: name, header, folder state and selection. Enough to say that the
    /// rail is still the same, at a fraction of the time (60 tracks: 1 s for `rows()`).
    func outline() -> [TrackStackRow]?
    func routes(for rail: [TrackStackRow], range: Range<Int>) -> [AuxBus.Strip]?
    func populationFailure(_ rows: [TrackStackRow]) -> TrackStackEngine.Failure?
    var folders: TrackFolderReceipts { get }
    /// Press the Mixer's `Track Stack` switch of the stack whose main track is visible row `row`.
    /// Pass the original rail only to undo an owned toggle, even after cancellation.
    func toggleDisclosure(row: Int, restoring original: [TrackStackRow]?) -> Bool
    /// Make exactly these visible rows the selection, through the Mixer.
    func select(rows: [Int]) -> Bool
    /// The rail still has exactly these rows and exactly `selected` of them is selected.
    func holds(_ rows: [TrackStackRow], selected: [Int]) -> Bool
    func stopped() -> Bool
    func mixerNames() -> [String]?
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

extension TrackStackSurface {
    func mixerNames() -> [String]? { nil }
    func outline() -> [TrackStackRow]? { rows() }
    func completePopulation(_ rows: [TrackStackRow]) -> Bool { populationFailure(rows) == nil }

    func holds(_ rows: [TrackStackRow], selected: [Int]) -> Bool {
        guard let now = outline(), now.elementsEqual(rows, by: { $0.stillBound(to: $1) }) else { return false }
        return now.indices.allSatisfy { now[$0].selected == selected.contains($0) }
    }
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

/// A receipt can veto a later flatten. It never authorizes deletion, or
/// substitutes a new same-named header for the one returned by Create.
final class TrackFolderReceipts: @unchecked Sendable {
    struct Receipt {
        let id = UUID()
        let original: TrackStackStructure
        var grouped: TrackStackStructure
        let position: Int
    }
    private let lock = NSLock()
    private var entries: [Receipt] = []

    func retain(_ receipt: Receipt) {
        lock.withLock { entries.append(receipt) }
    }

    func matching(_ row: TrackStackRow) -> Receipt? {
        lock.withLock {
            entries.last { receipt in
                let prior = receipt.grouped.entries[receipt.position].row
                return (prior.binding != nil && prior.binding == row.binding) || prior.sameProjectRow(row)
            }
        }
    }

    func renamed(_ id: UUID, grouped: TrackStackStructure) {
        lock.withLock {
            guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
            entries[i].grouped = grouped
        }
    }

    func remove(_ row: TrackStackRow) {
        lock.withLock { entries.removeAll { $0.grouped.entries[$0.position].row.binding == row.binding } }
    }
}

enum TrackStackEngine {
    enum Failure: Error, Equatable {
        case railUnreadable, projectUnreadable, hiddenTracksOutOfSight, hiddenTracksUnreadable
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
    static func readStructure(_ surface: TrackStackSurface, routing: Bool = false,
                              refreshingHeaders: Bool = false) -> Result<TrackStackStructure, Failure> {
        guard var rows = surface.rows() else { return .failure(.railUnreadable) }
        if routing {
            if let failure = surface.populationFailure(rows) { return .failure(failure) }
        }
        var entries: [TrackStackStructure.Entry] = []
        var stacks: [TrackStackNode] = []
        do {
            try walk(surface, routing: routing, rail: rows, range: 0..<rows.count, visible: true, parent: nil, depth: 0,
                     entries: &entries, stacks: &stacks)
        } catch let failure as Failure {
            return .failure(failure)
        } catch {
            return .failure(.railUnreadable)
        }
        if routing || (refreshingHeaders && !stacks.isEmpty) {
            if !stacks.isEmpty {
                guard var settled = surface.outline(), settled.elementsEqual(rows, by: { $0.sameRow($1) }) else {
                    return .failure(.railUnreadable)
                }
                // Opening and closing a folder can give new headers. It changes no channel control.
                for i in settled.indices {
                    let header = settled[i]
                    settled[i] = rows[i]
                    settled[i].binding = header.binding
                    settled[i].selected = header.selected
                }
                if routing, let failure = surface.populationFailure(settled) { return .failure(failure) }
                rows = settled
            }
            if routing { attachRoutes(surface, to: &rows) }
            for i in entries.indices {
                if let index = entries[i].visibleIndex { entries[i].row = rows[index] }
            }
        }
        let all = entries.map(\.row)
        for i in entries.indices { entries[i].kind = kind(of: entries[i].row, among: all) }
        for i in stacks.indices { stacks[i].kind = entries[stacks[i].position].kind }
        stacks.sort { $0.position < $1.position }
        return .success(TrackStackStructure(entries: entries, stacks: stacks))
    }

    private static func attachRoutes(_ surface: TrackStackSurface, to rail: inout [TrackStackRow], range: Range<Int>? = nil) {
        let indices = range ?? rail.indices
        for i in indices { rail[i].route = nil }
        guard let routes = surface.routes(for: rail, range: indices), routes.count == indices.count else { return }
        for (i, route) in zip(indices, routes) where route.name?.utf8.elementsEqual(rail[i].name.utf8) == true {
            rail[i].route = route
        }
    }

    /// Append the rows of `rail[range]` (one nesting level and everything below it) to `entries`.
    /// `visible` says whether `rail` is the caller's original rail, whose indices are logic://tracks
    /// indices; rows revealed by expanding a collapsed stack have no visible index.
    private static func walk(
        _ surface: TrackStackSurface, routing: Bool, rail: [TrackStackRow], range: Range<Int>, visible: Bool,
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
            guard row.binding?.document?.isEmpty == false else { throw Failure.projectUnreadable }
            guard let collapsed = row.collapsed else { throw Failure.railUnreadable }
            if collapsed {
                // Expand, read what appeared (recursively), collapse back.
                guard surface.toggleDisclosure(row: i, restoring: nil) else {
                    throw unchangedOr(surface, rail: rail, row: i, .disclosureUnavailable(row: i))
                }
                var expanded: [TrackStackRow]?
                _ = surface.wait(2) {
                    guard (surface.outline()?.count ?? 0) > rail.count else { return false }
                    expanded = surface.rows()
                    return (expanded?.count ?? 0) > rail.count
                }
                guard var open = expanded, open.count > rail.count else {
                    // No second press: report what the rail reads now (#1687 STACK-3).
                    throw unchangedOr(surface, rail: rail, row: i, .disclosureNoEffect(row: i))
                }
                let count = open.count - rail.count
                do {
                    if routing {
                        if let failure = surface.populationFailure(open) { throw failure }
                        attachRoutes(surface, to: &open, range: (i + 1)..<(i + 1 + count))
                    }
                    let start = entries.count
                    try walk(surface, routing: routing, rail: open, range: (i + 1)..<(i + 1 + count), visible: false,
                             parent: position, depth: depth + 1, entries: &entries, stacks: &stacks)
                    // Sample again before these rows disappear, without reopening the stack.
                    if routing {
                        attachRoutes(surface, to: &open, range: (i + 1)..<(i + 1 + count))
                        var index = i + 1
                        var expandedParents: Set<Int> = [position]
                        for j in start..<entries.count {
                            guard let parent = entries[j].parent, expandedParents.contains(parent) else { continue }
                            if entries[j].row.collapsed == false { expandedParents.insert(j) }
                            guard index < open.count, open[index].sameRow(entries[j].row) else { throw Failure.railUnreadable }
                            entries[j].row.route = open[index].route
                            index += 1
                        }
                    }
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
                    closed = surface.outline()
                    return (closed?.count ?? Int.max) < rail.count
                }
                guard let shut = closed, shut.count < rail.count else {
                    throw unchangedOr(surface, rail: rail, row: i, .disclosureNoEffect(row: i))
                }
                let count = rail.count - shut.count
                try restore(surface, row: i, to: rail)
                guard count < range.upperBound - i else { throw Failure.railUnreadable }
                try walk(surface, routing: routing, rail: rail, range: (i + 1)..<(i + 1 + count), visible: visible,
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
        guard let now = surface.outline(), now.count == rail.count, zip(now, rail).allSatisfy({ $0.sameRow($1) }) else {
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
        guard rail.indices.contains(row), let collapsed = rail[row].collapsed else {
            throw Failure.disclosureNotRestored(row: row)
        }
        var expected = rail[row]
        expected.collapsed = !collapsed
        let held = expected
        guard surface.wait(2, until: {
            guard let now = surface.outline(), now.indices.contains(row), now[row].sameProjectRow(held) else { return false }
            return surface.toggleDisclosure(row: row, restoring: rail)
        }) else {
            throw Failure.disclosureNotRestored(row: row)
        }
        let back = surface.wait(2) {
            guard let now = surface.outline(), now.count == rail.count else { return false }
            return zip(now, rail).allSatisfy { $0.sameProjectRow($1) }
        }
        guard back else { throw Failure.disclosureNotRestored(row: row) }
    }

    // MARK: Results

    static func stateC(_ error: HonestContract.FailureError, reason: String, hint: String,
                       action: String, written: Bool, residual: Any? = nil, extras: [String: Any] = [:]) -> ChannelResult {
        var details: [String: Any] = [
            "operation": "track.stack", "action": action, "reason": reason,
            "failed_checks": [["field": reason, "detail": hint]],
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
        case .projectUnreadable:
            (reason, hint) = ("project_unreadable", "Could not bind the stack action to the project document and window.")
        case .hiddenTracksOutOfSight:
            (reason, hint) = ("hidden_tracks_out_of_sight", "Show hidden tracks before changing stack membership.")
        case .hiddenTracksUnreadable:
            (reason, hint) = ("hidden_tracks_unreadable", "The Tracks legend could not establish whether hidden tracks are shown.")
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

    /// Only the hierarchy is mandatory after a host edit. Keep positive
    /// contradictions separate from evidence that disappeared during redraw.
    struct Checks {
        var failed: [[String: String]] = []
        var unread = ["sidechains", "automation"]
        var routesVerified = true

        mutating func difference(_ row: String, _ field: String, _ old: Any, _ new: Any) {
            failed.append(["row": row, "field": field, "before": String(describing: old), "after": String(describing: new)])
        }

        mutating func compare<T: Equatable>(_ row: String, _ field: String, _ old: T?, _ new: T?, route: Bool = false) {
            guard let old, let new else {
                let when = old == nil ? (new == nil ? "before and after" : "before") : "after"
                unread.append("\(row): \(field) unread \(when)")
                if route { routesVerified = false }
                return
            }
            if old != new { difference(row, field, old, new) }
        }

        mutating func survivor(_ original: TrackStackStructure.Entry, _ current: TrackStackStructure.Entry,
                               depth: Int, rerouted: Bool = false, main: AuxBus.Strip? = nil) {
            let a = original.row, b = current.row, name = a.name
            if !name.utf8.elementsEqual(b.name.utf8) {
                difference(name, "order", name, b.name)
                return
            }
            compare(name, "depth", depth, current.depth)
            compare(name, "stack_header", a.isStackHeader, b.isStackHeader)
            if a.isStackHeader == true {
                compare(name, "kind", original.kind, current.kind)
                compare(name, "collapsed", a.collapsed, b.collapsed)
            }
            if original.kind == .folder || current.kind == .folder {
                unread.append("\(name): folder has no routing slots")
            }
            if original.visibleIndex == nil || current.visibleIndex == nil {
                unread.append("\(name): header inside collapsed stack, sampled only during disclosure")
            }
            if let first = a.binding, let last = b.binding {
                if !CFEqual(first.window, last.window) {
                    difference(name, "window", CFHash(first.window), CFHash(last.window))
                }
                compare(name, "document", first.document, last.document)
                if !CFEqual(first.header, last.header) { unread.append("\(name): header rebuilt by Logic") }
            } else {
                unread.append("\(name): header/window binding unread")
            }
            attributes(a, b, kind: original.kind)
            routes(name, a.route, b.route, rerouted: rerouted, main: main)
        }

        mutating func attributes(_ a: TrackStackRow, _ b: TrackStackRow, kind: TrackStackKind?) {
            let name = a.name
            compare(name, "mute", a.muted, b.muted)
            compare(name, "solo", a.soloed, b.soloed)
            compare(name, "volume", a.levelDB, b.levelDB)
            if kind != .folder { compare(name, "pan", a.pan, b.pan) }
        }

        mutating func routes(_ name: String, _ before: AuxBus.Strip?, _ after: AuxBus.Strip?,
                             rerouted: Bool = false, main: AuxBus.Strip? = nil) {
            guard let a = before, let b = after else {
                compare(name, "Mixer strip", before, after, route: true)
                return
            }
            if a.identifier != nil || b.identifier != nil {
                compare(name, "strip identifier", a.identifier, b.identifier, route: true)
            }
            compare(name, "input", a.input == .unreadable ? nil : a.input,
                    b.input == .unreadable ? nil : b.input, route: true)
            if rerouted {
                compare(name, "output bus", (main?.inputBus).map(OutputAssignment.bus), b.outputAssignment, route: true)
                compare(name, "main output", a.outputAssignment, main?.outputAssignment, route: true)
            } else {
                compare(name, "output", a.output == .unreadable ? nil : a.output,
                        b.output == .unreadable ? nil : b.output, route: true)
            }
            func sends(_ strip: AuxBus.Strip) -> [SendSlotObservation]? {
                guard let slots = strip.sends, !slots.contains(where: { $0.state == .unreadable }) else { return nil }
                return strip.content.groups
            }
            guard let old = sends(a), let new = sends(b) else {
                unread.append("\(name): sends unread")
                routesVerified = false
                return
            }
            guard old.count == new.count else {
                difference(name, "sends", old.map { $0.destinationDisplay ?? "unread" },
                           new.map { $0.destinationDisplay ?? "unread" })
                return
            }
            for (i, pair) in zip(old, new).enumerated() {
                let (x, y) = pair
                let key = "send \(i + 1)"
                compare(name, key + " destination", x.destinationDisplay, y.destinationDisplay, route: true)
                if x.checkedDestination != nil || y.checkedDestination != nil {
                    compare(name, key + " checked destination", x.checkedDestination, y.checkedDestination, route: true)
                }
                if x.checkedNonRoutingTitles != nil || y.checkedNonRoutingTitles != nil {
                    compare(name, key + " menu checks", x.checkedNonRoutingTitles, y.checkedNonRoutingTitles, route: true)
                }
                compare(name, key + " bypass", x.bypassed, y.bypassed, route: true)
                compare(name, key + " level", x.levelRaw, y.levelRaw, route: true)
                compare(name, key + " display", x.levelDescription, y.levelDescription, route: true)
                compare(name, key + " mode", x.mode, y.mode, route: true)
                compare(name, key + " independent pan", x.independentPan, y.independentPan, route: true)
            }
            if a.knobs.allSatisfy(\.isRead), b.knobs.allSatisfy(\.isRead) {
                compare(name, "send knobs", a.content.clusters, b.content.clusters, route: true)
            } else {
                unread.append("\(name): send knobs unread")
                routesVerified = false
            }
        }

        func report(into body: inout [String: Any]) {
            body["failed_checks"] = failed
            body["verification_scope"] = "track_hierarchy_inputs_outputs_sends"
            body["unverified_relationships"] = unread
            body["preservation_verified"] = false
            body["track_routes_verified"] = routesVerified && failed.isEmpty
        }
    }

    // MARK: Create

    // Folders have no output. Follow their children down to the first
    // channel, stopping at each summing header (its members keep their bus).
    private static func sources(_ positions: [Int], in structure: TrackStackStructure) -> Set<Int> {
        var result = Set(positions)
        for node in structure.stacks where node.kind == .folder && result.contains(node.position) {
            result.remove(node.position)
            result.formUnion(node.members)
        }
        return result
    }

    /// Each pass lists the anchor first, then a subsequence of the current rail.
    static func passes<T: Hashable>(from: [T], to: [T]) -> [[T]]? {
        guard from.count == to.count, Set(from).count == from.count, Set(from) == Set(to),
              from.first == to.first else { return nil }
        var order = from, result: [[T]] = []
        while let mismatch = order.indices.first(where: { order[$0] != to[$0] }) {
            var next = mismatch
            for row in order.dropFirst(mismatch) where next < to.count && row == to[next] { next += 1 }
            let pass = Array(to[(mismatch - 1)..<next])
            result.append(pass)
            order = gathered(order, pass: pass)
        }
        return result
    }

    static func gathered<T: Hashable>(_ order: [T], pass: [T]) -> [T] {
        let chosen = Set(pass)
        return order.flatMap { $0 == pass.first ? pass : (chosen.contains($0) ? [] : [$0]) }
    }

    static func moving(_ order: [Int], indices: [Int], after: Int) -> [Int]? {
        let chosen = Set(indices)
        guard !indices.isEmpty, chosen.count == indices.count, chosen.isSubset(of: order),
              !chosen.contains(after), order.contains(after) else { return nil }
        let result = gathered(order, pass: [after] + order.filter(chosen.contains))
        return result.first == order.first ? result : nil
    }

    /// Positions in the complete pre-edit structure, including the old header.
    /// Keeping these keys across flatten avoids resolving a second time by name.
    struct FolderChange {
        let header: TrackStackRow
        let color: Int
        let original: [Int]
        let previousMembers: [Int]
        let order: [Int]
        let members: [Int]

        var unchanged: Bool { previousMembers == members }
        var passes: [[Int]]? { TrackStackEngine.passes(from: original, to: order) }

        func recovery(from observed: [Int]) -> [[Int]]? {
            TrackStackEngine.passes(from: observed, to: original)
        }
    }

    static func folderChange(in structure: TrackStackStructure, header: Int, positions: [Int], adding: Bool,
                             stopped: Bool, color: Int?, automation: AutomationMode?, hasPoints: Bool?) -> FolderChange? {
        let entries = structure.entries
        guard stopped, let color, SavedTrackColor.palettePosition(color) != nil,
              automation == .read, hasPoints == false, entries.indices.contains(header),
              let node = structure.stacks.first(where: { $0.position == header }), node.kind == .folder,
              entries[header].parent == nil, entries[header].row.observed(kind: .folder),
              TrackDispatcher.renameNameFailure(node.header) == nil,
              node.members.allSatisfy({ entries[$0].row.isStackHeader == false }),
              !positions.isEmpty, Set(positions).count == positions.count,
              positions.allSatisfy({ entries.indices.contains($0) && entries[$0].row.isStackHeader == false
                  && (entries[$0].parent == header || (adding && entries[$0].parent == nil)) }) else { return nil }
        let prior = Set(node.members), requested = Set(positions)
        let wanted = adding ? prior.union(requested) : prior.subtracting(requested)
        guard !wanted.isEmpty else { return nil }
        let original = entries.indices.filter { $0 != header }
        let members = original.filter(wanted.contains)
        let removed = node.members.filter { !wanted.contains($0) }
        let remaining = original.filter { !prior.contains($0) && !wanted.contains($0) }
        let order = remaining.filter { $0 < header } + members + removed + remaining.filter { $0 > header }
        return FolderChange(header: entries[header].row, color: color, original: original,
                            previousMembers: node.members, order: order, members: members)
    }

    static func folderHasPoints(_ data: LogicProjectData, object: [UInt8]) -> Bool? {
        guard let home = try? data.automationHome(uuid: object),
              let (events, _) = try? data.split(home.events) else { return nil }
        // An unrecognized event in the header's own sequence cannot be discarded either.
        return !events.isEmpty
    }

    /// Whether the saved row at `index` is the folder made in place of the old one, with nothing in it that a flatten
    /// would discard. `made` is what the first saved reading said of it, when there was one.
    static func ownsReplacement(_ snapshot: SavedTrackColor.Snapshot, index: Int, before saved: SavedTrackColor.Snapshot,
                                made: SavedTrackColor.Reading?) -> Bool {
        let now = snapshot.reading(index)
        guard snapshot.bundleID == saved.bundleID, let object = now.object,
              !saved.rows.contains(where: { $0.uuid == object || Data($0.rowID).base64EncodedString() == now.row_uuid }),
              folderHasPoints(snapshot.data, object: object) == false else { return false }
        guard let made else { return true }
        return now.row_uuid == made.row_uuid && now.object_uuid == made.object_uuid && now.strip == made.strip
    }

    static func replacementChecks(_ original: TrackStackStructure, _ current: TrackStackStructure,
                                  header: Int) -> Checks? {
        guard original.entries.count == current.entries.count else { return nil }
        var checks = Checks()
        for i in original.entries.indices {
            let a = original.entries[i], b = current.entries[i]
            guard a.parent == b.parent, a.row.sameProjectRow(b.row) else { return nil }
            if i == header {
                guard a.row.sameAttributes(b.row) else { return nil }
            } else {
                // LB-199: a member of a muted folder blinks between 0 and unreadable (-1).
                checks.attributes(a.row, b.row, kind: a.kind)
            }
        }
        return checks.failed.isEmpty ? checks : nil
    }

    struct RebuildFailure: Error {
        let reason: String

        init(_ check: String, _ track: Int) {
            reason = "track=\(track) \(check)"
        }

        // Only pass control values and positions here. Names and channel labels stay local.
        static func compare<T: Equatable>(_ field: String, _ track: Int, _ expected: T?, _ actual: T?) throws {
            guard expected != actual else { return }
            let a = expected.map { String(describing: $0) } ?? "unread"
            let b = actual.map { String(describing: $0) } ?? "unread"
            throw Self("\(field) expected=\(a) actual=\(b)", track)
        }

        static func header(_ track: Int, expected: TrackStackRow, actual: TrackStackRow) throws {
            guard expected.name == actual.name else { throw Self("header_name_changed", track) }
            try compare("mute", track, expected.muted, actual.muted)
            try compare("solo", track, expected.soloed, actual.soloed)
            try compare("level_db", track, expected.levelDB, actual.levelDB)
            try compare("pan", track, expected.pan, actual.pan)
        }

        static func setter(_ operation: String, _ track: Int, _ value: String, _ result: ChannelResult,
                           readHeader: () -> TrackStackRow? = { nil }) throws {
            guard !channelResultIsVerified(result) else { return }
            let body = decodedJSONObject(result.message)
            let observed: String
            if operation == "mixer.set_volume" {
                let level = (body?["level_db"] as? String).flatMap { Double($0) }
                observed = level.map { String($0) } ?? "unread"
            } else {
                observed = (body?["observed"] as? Bool).map { String($0) } ?? "unread"
            }
            var state = result.isSuccess ? "unverified" : "failed"
            if let code = (body?["reason"] ?? body?["error"]) as? String,
               code.range(of: #"^[a-z0-9_]{1,64}$"#, options: .regularExpression) != nil {
                state += " " + code
            }
            for key in ["mixer_refusal", "selection_check"] {
                if let check = body?[key] as? String, check.range(of: #"^[a-z0-9_]{1,64}$"#, options: .regularExpression) != nil {
                    state += " \(key)=\(check)"
                }
            }
            // The router wraps what each channel answered. Without those the observation says only that none could do it.
            for (label, raw) in [("last", body?["last_error"]), ("other", body?["last_channel_error"]), ("ax", body?["ax_refusal"])] {
                let answer = raw as? [String: Any] ?? (raw as? String).flatMap(decodedJSONObject)
                for key in ["error", "reason", "mixer_refusal", "selection_check", "focus_guard"] {
                    if let code = answer?[key] as? String, code.range(of: #"^[a-z0-9_]{1,64}$"#, options: .regularExpression) != nil {
                        state += " \(label)_\(key)=\(code)"
                    }
                }
            }
            if let restored = body?["selection_restored"] as? Bool { state += " selection_restored=\(restored)" }
            // A setter can fail after the control moved. A later sample is diagnostic only.
            if let row = readHeader() {
                let sample: String?
                switch operation {
                case "mixer.set_volume": sample = row.levelDB
                case "track.set_mute": sample = row.muted.map { String($0) }
                default: sample = row.soloed.map { String($0) }
                }
                state += " header=\(sample ?? "unread")"
            }
            throw Self("\(operation) \(state) expected=\(value) actual=\(observed)", track)
        }
    }

    // A name for the time in which a new folder gets its level: short enough for the display of a control surface, and on no
    // other strip.
    static func interimName(besides taken: [String]) -> String? {
        (0..<100).lazy.map { "Lvl\(100 + $0)" }.first { name in !taken.contains { $0.hasPrefix(name) } }
    }

    // Flatten can retain a Mixer strip with the old name. Restore mute and solo before reusing that name, while the
    // new strip is still distinguishable.
    static func configureReplacement(_ made: ChannelResult, on surface: TrackStackSurface, index: Int, name: String,
                                     muted: Bool, solo: Bool, held: (String) throws -> TrackStackRow,
                                     select: (Int) async -> Bool,
                                     write: (String, [String: String]) async -> ChannelResult,
                                     rename: (Int, String) async -> Bool) async throws -> ChannelResult {
        var selected = false
        for (operation, field, value) in [("track.set_mute", "enabled", String(muted)),
                                          ("track.set_solo", "enabled", String(solo))] {
            let row = try held(operation)
            if operation == "track.set_mute" && row.muted == muted ||
                operation == "track.set_solo" && row.soloed == solo { continue }
            // Logic leaves all gathered tracks selected, and a control is written on one selected track only.
            if !selected {
                guard await select(index) else { throw RebuildFailure("control_selection_unverified", index) }
                selected = true
            }
            let result = await write(operation, ["index": String(index), field: value])
            try RebuildFailure.setter(operation, index, value, result) {
                guard let live = surface.rows(), live.indices.contains(index),
                      live[index].stillBound(to: row) else { return nil }
                return live[index]
            }
        }
        guard try held("before_rename").name != name else { return made }
        return await nameCreated(made, on: surface, name: name, rename: rename)
    }

    static func replaceFolder(index: Int, indices: [Int], action: String, consent: Bool,
                              router: ChannelRouter) async -> ChannelResult {
        func refuse(_ reason: String) -> ChannelResult {
            stateC(.unsupportedState, reason: reason,
                   hint: "Use a saved top-level folder in Read mode without automation. Stop transport and keep at least one member.",
                   action: action, written: false)
        }
        let runtime = AXLogicProElements.Runtime.production
        let reader = SavedTrackColor.Reader.live
        guard case .found(let owner) = AXLogicProElements.arrangeWindowRead(runtime: runtime),
              case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(owner, runtime: runtime),
              let watch = AccessibilityChannel.PanelWatch(owner: owner, runtime: runtime, kind: .stack),
              let path = reader.document()?.path else { return refuse("project_unreadable") }
        let surface = AXTrackStackSurface(runtime: runtime, watch: watch, project: (owner, document))
        guard surface.stopped(), let saved = try? reader.read(path), saved.visible.indices.contains(index),
              let object = saved.reading(index).object, let points = folderHasPoints(saved.data, object: object)
        else { return refuse("folder_unreadable") }
        guard !points else { return refuse("folder_automation") }
        func mode(_ i: Int) -> AutomationMode? {
            guard let rows = surface.rows(), rows.indices.contains(i),
                  let mixer = surface.mixerStrips(matching: rows) else { return nil }
            let modes = AXHelpers.getChildren(mixer.strips[i], runtime: runtime.ax).compactMap { element -> AutomationMode? in
                guard AXHelpers.getRole(element, runtime: runtime.ax) == kAXGroupRole as String else { return nil }
                return AccessibilityChannel.automationMode(named: AXHelpers.getDescription(element, runtime: runtime.ax))
            }
            return modes.count == 1 ? modes[0] : nil
        }
        guard case .success(let initial) = readStructure(surface, routing: true),
              let node = initial.stack(atVisible: index), node.position == saved.visible[index],
              initial.entries.count == saved.rows.count,
              zip(initial.entries, saved.rows).allSatisfy({ $0.depth == $1.depth && $0.row.name.utf8.elementsEqual($1.name.utf8) }),
              Set(initial.entries.map { $0.row.name }).count == initial.entries.count,
              indices.allSatisfy({ saved.visible.indices.contains($0) }),
              case let inRead = await AccessibilityChannel.isInReadMode(track: index, runtime: runtime),
              let change = folderChange(in: initial, header: node.position, positions: indices.map { saved.visible[$0] },
                  adding: action == "add", stopped: surface.stopped(), color: saved.reading(index).palette_index,
                  automation: inRead ? .read : nil, hasPoints: points),
              let level = change.header.levelDB, let muted = change.header.muted, let solo = change.header.soloed
        else { return refuse("unsupported_folder_change") }
        let names = initial.entries.map { $0.row.name }
        let members = change.members.map { names[$0] }
        let preview: [String: Any] = ["members": members, "header": node.header, "header_replaced": !change.unchanged]
        guard consent else {
            return stateC(.consentRequired, reason: "folder_replacement", hint: "Review the preview and supply confirmed and save.",
                          action: action, written: false, extras: ["preview": preview])
        }
        if change.unchanged {
            return .success(HonestContract.encodeStateA(extras: ["write_attempted": false, "members": members, "header_replaced": false]))
        }

        // Only visible peers participate in passes. Never select another folder or its members.
        let keys = change.original.filter { initial.entries[$0].visibleIndex != nil || change.previousMembers.contains($0) }
        let target = change.order.filter(keys.contains)
        func permitted(_ from: [Int], _ to: [Int]) -> Bool {
            guard let plan = passes(from: from, to: to) else { return false }
            return plan.joined().allSatisfy { key in
                let entry = initial.entries[key]
                return entry.row.isStackHeader == false && (entry.parent == nil || entry.parent == node.position)
            }
        }
        guard TrackDispatcher.renameNameFailure(node.header) == nil,
              permitted(keys, target), permitted(target, keys), surface.stopped(),
              let current = try? reader.read(path), current.sha == saved.sha,
              current.bundleID == saved.bundleID, mode(index) == .read else { return refuse("folder_changed_or_order_unavailable") }
        let save = OfflineProjectEditor.Session.live(router: router).save
        let oldMixer = surface.mixerNames()
        var unchecked = Set(["icon", "groups", "regions"])
        let flat = flatten(surface, index: index, approving: { before in
            guard let held = before.stack(atVisible: index), held == node,
                  before.entries.count == initial.entries.count, mode(index) == .read,
                  (try? reader.read(path))?.sha == saved.sha,
                  let checks = replacementChecks(initial, before, header: node.position) else { return false }
            unchecked.formUnion(checks.unread.dropFirst(2))
            return true
        })
        let flattened = channelResultIsVerified(flat)
        guard flattened || decodedJSONObject(flat.message)?["write_attempted"] as? Bool == true else { return flat }
        var replacement: (index: Int, receipt: UUID, identity: SavedTrackColor.Reading?)?
        var leftovers: [String] = []
        if let oldMixer, let now = surface.mixerNames() {
            if now.filter({ $0 == node.header }).count >= oldMixer.filter({ $0 == node.header }).count {
                leftovers.append(node.header)
            }
        } else { unchecked.insert("leftover_strips") }
        typealias FailureAt = RebuildFailure
        func observedKeys(_ rows: [TrackStackRow], stage: String) throws -> [Int] {
            let order = try rows.enumerated().map { i, row in
                guard let key = keys.first(where: { initial.entries[$0].row.sameProjectRow(row) }) else {
                    throw FailureAt("\(stage)_unknown_row", i)
                }
                return key
            }
            try FailureAt.compare("\(stage)_keys", index, keys.sorted(), order.sorted())
            return order
        }
        func arrange(_ desired: [Int]) throws -> [TrackStackRow] {
            guard surface.stopped() else { throw FailureAt("arrange_transport", index) }
            guard let rows = surface.rows() else { throw FailureAt("arrange_rows_unread", index) }
            let order = try observedKeys(rows, stage: "arrange")
            guard permitted(order, desired) else { throw FailureAt("order_not_permitted from=\(order) to=\(desired)", index) }
            if order == desired { return rows }
            let result = move(surface, from: rows, to: desired.compactMap { order.firstIndex(of: $0) }, preservingStacks: true)
            leftovers += decodedJSONObject(result.message)?["leftover_strips"] as? [String] ?? []
            guard channelResultIsVerified(result) else {
                let body = decodedJSONObject(result.message)
                let why = body?["observation"] as? String ?? body?["reason"] as? String ?? "no reason"
                throw FailureAt("move_unverified from=\(order) to=\(desired) why=\(why.prefix(400))", index)
            }
            guard let after = surface.rows() else { throw FailureAt("move_rows_unread", index) }
            try FailureAt.compare("move_order", index, desired, try observedKeys(after, stage: "move"))
            return after
        }
        func rebuild(_ order: [Int], _ group: [Int], _ full: [Int]) async throws {
            let rows = try arrange(order)
            let positions = group.compactMap { order.firstIndex(of: $0) }
            guard positions.count == group.count, let first = positions.first else {
                throw FailureAt("member_positions group=\(group) order=\(order)", index)
            }
            func fail(_ check: String) -> FailureAt { FailureAt(check, first) }
            func checkMode(_ stage: String) throws {
                try FailureAt.compare("\(stage)_automation", first, AutomationMode.read.rawValue, mode(first)?.rawValue)
            }
            func readSaved(_ stage: String) throws -> SavedTrackColor.Snapshot {
                guard let snapshot = try? reader.read(path) else { throw fail("\(stage)_read_failed") }
                guard snapshot.bundleID == saved.bundleID else { throw fail("\(stage)_bundle_changed") }
                return snapshot
            }
            func checkIdentity(_ snapshot: SavedTrackColor.Snapshot, _ stage: String) throws {
                guard let object = snapshot.reading(first).object else { throw fail("\(stage)_strip_unread") }
                try FailureAt.compare("\(stage)_automation_points", first, false, folderHasPoints(snapshot.data, object: object))
                guard snapshot.rows[snapshot.visible[first]].rowID != saved.rows[node.position].rowID else {
                    throw fail("\(stage)_old_header_id position=\(node.position)")
                }
            }
            let made = await AccessibilityChannel.trackStack(params: ["action": "create", "kind": "folder",
                "indices": positions.map(String.init).joined(separator: ",")], runtime: runtime, approvedRows: rows)
            guard channelResultIsVerified(made) else { throw fail("create_unverified positions=\(positions)") }
            guard let raw = decodedJSONObject(made.message)?["folder_receipt"] as? String,
                  let receipt = UUID(uuidString: raw) else { throw fail("create_receipt_invalid") }
            guard let rail = surface.rows() else { throw fail("create_rows_unread") }
            guard rail.indices.contains(first) else { throw fail("create_header_missing count=\(rail.count)") }
            guard surface.folders.matching(rail[first])?.id == receipt else { throw fail("create_receipt_mismatch") }
            // From here on the way back can take the new folder away, also when its first saved reading fails.
            replacement = (first, receipt, nil)
            try checkMode("create")
            guard await save(path) else { throw fail("baseline_save_failed") }
            let baseline = try readSaved("baseline")
            try checkIdentity(baseline, "baseline")
            replacement = (first, receipt, baseline.reading(first))
            var bound = rail[first]
            func held(_ stage: String) throws -> TrackStackRow {
                guard surface.stopped() else { throw fail("\(stage)_transport") }
                guard let live = surface.rows() else { throw fail("\(stage)_rows_unread") }
                guard live.indices.contains(first) else { throw fail("\(stage)_header_missing count=\(live.count)") }
                guard live[first].stillBound(to: bound) else {
                    try FailureAt.compare("\(stage)_is_header", first, bound.isStackHeader, live[first].isStackHeader)
                    try FailureAt.compare("\(stage)_collapsed", first, bound.collapsed, live[first].collapsed)
                    guard live[first].name.utf8.elementsEqual(bound.name.utf8) else { throw fail("\(stage)_name_changed") }
                    throw fail("\(stage)_binding_changed")
                }
                guard surface.mixerStrips(matching: live) != nil else { throw fail("\(stage)_mixer_mismatch") }
                try checkMode(stage)
                return live[first]
            }
            var renameCheck = "rename_precondition"
            func select(_ i: Int) async -> Bool {
                await ControlSelection.$selectingForRename.withValue(true) {
                    channelResultIsVerified(await router.route(operation: "track.select", params: ["index": String(i)]))
                }
            }
            func rename(_ i: Int, _ name: String) async -> Bool {
                renameCheck = "rename_selection_unverified"
                guard await select(i) else { return false }
                let accepted = await ControlSelection.$pressedTrack.withValue(i) {
                    channelResultIsVerified(await router.route(operation: "track.rename", params: ["index": String(i), "name": name]))
                }
                renameCheck = accepted ? "rename_readback" : "rename_write_unverified"
                return accepted
            }
            // While both strips carry the old name neither can be selected by it, and the surface finds a strip only by a
            // name on its display. So a folder with a level of its own gets that level under a name nobody else has.
            let levelled = try held("level").levelDB == level
            let strips = surface.mixerNames() ?? []
            // A temporary folder's leftover strip can carry the name Logic gives this one too ("서브 1" twice). Then mute
            // and solo need the name of its own first.
            let shared = strips.filter { $0.utf8.elementsEqual(rail[first].name.utf8) }.count != 1
                && (rail[first].muted != muted || rail[first].soloed != solo)
            guard let interim = levelled && !shared ? node.header : interimName(besides: strips + rail.map(\.name))
            else { throw fail("interim_name_unavailable") }
            var named = made
            if shared {
                named = await nameCreated(made, on: surface, name: interim, rename: rename)
                guard channelResultIsVerified(named) else { throw fail(renameCheck) }
                guard let live = surface.rows(), live.indices.contains(first), live[first].name == interim,
                      live[first].binding == bound.binding else { throw fail("interim_name_unread") }
                bound = live[first]
            }
            named = try await configureReplacement(named, on: surface, index: first, name: levelled ? node.header : interim,
                muted: muted, solo: solo, held: held, select: select, write: { operation, params in
                    await router.route(operation: operation, params: params)
                }, rename: rename)
            if !levelled {
                guard channelResultIsVerified(named) else { throw fail(renameCheck) }
                guard let interimRows = surface.rows(), interimRows.indices.contains(first),
                      interimRows[first].name == interim, interimRows[first].binding == rail[first].binding
                else { throw fail("interim_name_unread") }
                guard await select(first) else { throw fail("level_selection_unverified") }
                let written = await ChannelRouter.$newStrip.withValue(true) {
                    await router.route(operation: "mixer.set_volume", params: ["index": String(first), "level_db": level])
                }
                try FailureAt.setter("mixer.set_volume", first, level, written) {
                    guard let live = surface.rows(), live.indices.contains(first),
                          live[first].binding == interimRows[first].binding else { return nil }
                    return live[first]
                }
                named = await nameCreated(named, on: surface, name: node.header, rename: rename)
            }
            guard channelResultIsVerified(named) else { throw fail(renameCheck) }
            guard let renamed = surface.rows() else { throw fail("rename_rows_unread") }
            guard renamed.indices.contains(first) else { throw fail("rename_header_missing count=\(renamed.count)") }
            try FailureAt.compare("rename_is_header", first, true, renamed[first].isStackHeader)
            guard renamed[first].name == node.header else { throw fail("rename_name_changed") }
            guard renamed[first].binding == rail[first].binding else { throw fail("rename_binding_changed") }
            guard renamed[first].levelDB == level else { throw fail("level_changed_by_name") }
            guard surface.stopped() else { throw fail("color_transport") }
            guard surface.mixerStrips(matching: renamed) != nil else { throw fail("color_mixer_mismatch") }
            try checkMode("color")
            guard await save(path) else { throw fail("color_save_failed") }
            let snapshot = try readSaved("color")
            guard let color = snapshot.reading(first).palette_index else { throw fail("color_unread") }
            if color != change.color {
                let writer = SavedTrackColor.Writer(reader: reader, select: { AXTrackStackSurface(runtime: .production).select(rows: $0) },
                    selected: { AXLogicProElements.selectedTrackIndices() }, press: SavedTrackColor.pressSwatch,
                    save: save, clearRegions: SavedTrackColor.clearRegionSelection)
                let regions = ControlSelection.RegionLoan()
                regions.capture(.production)
                let outcome = await writer.apply(path: path, index: first, name: node.header, binding: snapshot.reading(first),
                    expected: color, color: change.color, expectedDigest: snapshot.sha)
                _ = regions.finish()
                guard outcome.verified else {
                    // Writer errors can include file paths. Keep only the diagnostic code.
                    let code = outcome.reason.range(of: #"^[a-z_]+(: [a-z_]+)?$"#, options: .regularExpression) != nil
                        ? outcome.reason : "unverified"
                    throw fail("color_write \(code) expected=\(change.color) actual=\(outcome.observed.map(String.init) ?? "unread")")
                }
            }
            let after: TrackStackStructure
            switch readStructure(surface, routing: true) {
            case .failure(let error): throw fail("structure \(error)")
            case .success(let structure): after = structure
            }
            try FailureAt.compare("entry_count", first, initial.entries.count, after.entries.count)
            guard let new = after.stack(atVisible: first) else { throw fail("stack_missing") }
            try FailureAt.compare("kind", first, TrackStackKind.folder.rawValue, new.kind?.rawValue)
            guard new.header == node.header else { throw fail("stack_name_changed") }
            let actualMembers = new.members.map { after.entries[$0].row.name }
            guard actualMembers == group.map({ names[$0] }) else {
                let keys = actualMembers.map { names.firstIndex(of: $0) ?? -1 }
                throw fail("members expected=\(group) actual=\(keys)")
            }
            try FailureAt.header(first, expected: change.header, actual: after.entries[new.position].row)
            try checkMode("final")
            let final = try readSaved("final")
            try FailureAt.compare("saved_count", first, initial.entries.count, final.rows.count)
            try FailureAt.compare("color", first, change.color, final.reading(first).palette_index)
            try FailureAt.compare("header_position", first, new.position, final.visible[first])
            try checkIdentity(final, "final")
            let peers = final.rows.indices.filter { $0 != new.position }
            for (i, key) in zip(peers, full) {
                let a = final.rows[i], b = saved.rows[key]
                let prior = initial.entries[key], live = after.entries[i]
                let depth = group.contains(key) ? 1 : (change.previousMembers.contains(key) ? 0 : prior.depth)
                if let object = b.uuid, let before = try? saved.data.routedChannel(uuid: object),
                   let current = try? final.data.routedChannel(uuid: object) {
                    try FailureAt.compare("saved_input", i, Data(before.input).base64EncodedString(), Data(current.input).base64EncodedString())
                    try FailureAt.compare("saved_output", i, Data(before.destination).base64EncodedString(), Data(current.destination).base64EncodedString())
                } else { unchecked.insert("saved_routes") }
                if let old = prior.row.route, let now = live.row.route, old.complete, now.complete {
                    if old != now {
                        try FailureAt.compare("mixer_input_bus", i, old.inputBus, now.inputBus)
                        try FailureAt.compare("mixer_output_bus", i, old.outputBus, now.outputBus)
                        try FailureAt.compare("mixer_send_buses", i, old.sendBuses, now.sendBuses)
                        try FailureAt.compare("mixer_send_levels", i, old.occupiedSends.map(\.levelRaw), now.occupiedSends.map(\.levelRaw))
                        let fields = [("name", old.name != now.name), ("input", old.input != now.input),
                                      ("output", old.output != now.output), ("sends", old.sends != now.sends),
                                      ("knobs", old.knobs != now.knobs), ("identifier", old.identifier != now.identifier)]
                        throw FailureAt("mixer_changed fields=\(fields.filter { $0.1 }.map { $0.0 })", i)
                    }
                } else { unchecked.insert("mixer_routes") }
                guard a.rowID == b.rowID else {
                    throw FailureAt("row_id expected=\(key) actual=\(saved.rows.firstIndex { $0.rowID == a.rowID } ?? -1)", i)
                }
                guard a.uuid == b.uuid else {
                    throw FailureAt("object_id expected=\(key) actual=\(saved.rows.firstIndex { $0.uuid == a.uuid } ?? -1)", i)
                }
                guard a.channel == b.channel else {
                    throw FailureAt("channel expected=\(key) actual=\(saved.rows.firstIndex { $0.channel == a.channel } ?? -1)", i)
                }
                guard a.name.utf8.elementsEqual(b.name.utf8) else { throw FailureAt("saved_name_changed source=\(key)", i) }
                try FailureAt.compare("peer_color", i, b.color, a.color)
                try FailureAt.compare("saved_depth", i, depth, a.depth)
                try FailureAt.compare("live_depth", i, depth, live.depth)
                guard live.row.name.utf8.elementsEqual(a.name.utf8) else { throw FailureAt("live_name_changed source=\(key)", i) }
            }
        }
        func attempt(_ phase: String, _ order: [Int], _ group: [Int], _ full: [Int]) async -> String? {
            do {
                try await rebuild(order, group, full)
                return nil
            } catch {
                let reason = (error as? FailureAt)?.reason ?? "track=\(index) unexpected_error"
                Log.info("Folder rebuild \(phase) \(reason)", subsystem: "ax")
                return reason
            }
        }
        let observation = flattened ? await attempt(action, target, change.members, change.order) : "flatten_unverified"
        guard let observation else {
            return .success(HonestContract.encodeStateA(extras: ["header_replaced": true, "members": members,
                "action": action, "write_attempted": true, "leftover_strips": leftovers,
                "not_checked": unchecked.sorted()]))
        }
        // A failure after creation is reversible only while the new header is still ours
        // and its own saved automation is proved empty too.
        if let replacement, let rail = surface.rows(), rail.indices.contains(replacement.index),
           surface.folders.matching(rail[replacement.index])?.id == replacement.receipt,
           mode(replacement.index) == .read {
            if let snapshot = await savedReplacement(path: path, reader: reader, save: save),
               ownsReplacement(snapshot, index: replacement.index, before: saved, made: replacement.identity) {
                _ = flattenReplacement(surface, index: replacement.index, receipt: replacement.receipt,
                    members: members, name: node.header) {
                    mode(replacement.index) == .read && (try? reader.read(path))?.sha == snapshot.sha
                }
            }
        }
        // Only a proved flat permutation of the original siblings is safe to rebuild.
        let recovery = await attempt("restore", keys, change.previousMembers, change.original)
        let actual: Any
        if case .success(let structure) = readStructure(surface) { actual = structure.json }
        else { actual = residualRows(surface) }
        return replacementFailure(observation, recovery: recovery, leftovers: leftovers, actual: actual)
    }

    static func replacementFailure(_ observation: String, recovery: String?, leftovers: [String], actual: Any) -> ChannelResult {
        var extras: [String: Any] = ["write_attempted": true, "original_restored": recovery == nil,
                                     "leftover_strips": leftovers, "residual_state": actual, "observation": observation]
        extras["restore_observation"] = recovery
        return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
    }

    static func savedReplacement(path: String, reader: SavedTrackColor.Reader,
                                 save: (String) async -> Bool) async -> SavedTrackColor.Snapshot? {
        guard let document = reader.document(), document.path.utf8.elementsEqual(path.utf8) else { return nil }
        if document.modified, !(await save(path)) { return nil }
        return try? reader.read(path)
    }

    static func flattenReplacement(_ surface: TrackStackSurface, index: Int, receipt: UUID,
                                   members: [String], name: String, verified: @escaping () -> Bool) -> ChannelResult {
        flatten(surface, index: index, approving: { structure in
            guard let folder = structure.stack(atVisible: index), folder.kind == .folder,
                  folder.members.map({ structure.entries[$0].row.name }) == members else { return false }
            let row = structure.entries[folder.position].row
            guard let owned = surface.folders.matching(row), owned.id == receipt, owned.position == folder.position,
                  row.binding != nil, row.binding == owned.grouped.entries[owned.position].row.binding,
                  verified() else { return false }
            // A rename can take even when its caller didn't receive confirmation.
            var expected = owned.grouped.entries[owned.position].row
            if row.name.utf8.elementsEqual(name.utf8) { expected.name = name }
            guard row.stillBound(to: expected) else { return false }
            var prior = owned.grouped
            prior.entries[owned.position].row.name = expected.name
            surface.folders.renamed(receipt, grouped: prior)
            return true
        })
    }

    static func transportFailure(_ action: String) -> ChannelResult {
        stateC(.unsupportedState, reason: "transport_not_stopped",
               hint: "Stop playback and recording before changing stacks.", action: action, written: false)
    }

    static func move(_ surface: TrackStackSurface, from initial: [TrackStackRow], to desired: [Int], preservingStacks: Bool = false,
                     continuing: () -> Bool = { !Task.isCancelled }) -> ChannelResult {
        var order = Array(initial.indices)
        guard let plan = passes(from: order, to: desired),
              preservingStacks ? plan.joined().allSatisfy({ initial[$0].isStackHeader == false })
                               : initial.allSatisfy({ $0.isStackHeader == false }),
              surface.completePopulation(initial) else {
            return stateC(.invalidParams, reason: "invalid_order", hint: "Use a flat list and keep the first track in place.",
                          action: "move", written: false)
        }
        guard surface.stopped() else { return transportFailure("move") }
        var held = initial, strips: [String] = [], unread: [String] = []
        var completed = 0
        func interrupted(_ reason: String, folder: String? = nil) -> ChannelResult {
            var extras: [String: Any] = ["write_attempted": true, "passes": plan, "leftover_strips": strips,
                "observation": reason, "residual_state": residualRows(surface)]
            extras["remaining_folder"] = folder
            return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
        }
        for pass in plan {
            let indices = pass.compactMap { order.firstIndex(of: $0) }
            guard continuing(), let anchor = indices.first, let current = surface.rows(),
                  current.elementsEqual(held, by: { $0.stillBound(to: $1) }) else {
                if completed > 0 { return interrupted("order_changed") }
                return stateC(.staleSnapshot, reason: "order_changed", hint: "Read the order again.", action: "move", written: false)
            }
            let priorMixer = surface.mixerNames()
            let made = create(surface, kind: .folder, indices: indices, held: held)
            guard channelResultIsVerified(made),
                  let body = decodedJSONObject(made.message), let stack = body["stack"] as? [String: Any],
                  let header = stack["header"] as? String else {
                return completed == 0 ? made : interrupted(made.message)
            }
            unread += body["unverified_strips"] as? [String] ?? []
            guard continuing(), let rail = surface.rows(), rail.indices.contains(anchor),
                  let receipt = surface.folders.matching(rail[anchor]), receipt.id.uuidString == body["folder_receipt"] as? String,
                  rail[anchor].stillBound(to: receipt.grouped.entries[receipt.position].row) else {
                return interrupted("stopped_before_flatten", folder: header)
            }
            let flat = flatten(surface, index: anchor)
            guard channelResultIsVerified(flat) else { return interrupted(flat.message, folder: header) }
            completed += 1
            if let priorMixer, let mixer = surface.mixerNames() {
                if mixer.filter({ $0 == header }).count > priorMixer.filter({ $0 == header }).count { strips.append(header) }
            } else { unread.append(header) }
            order = gathered(order, pass: pass)
            guard let after = surface.rows() else { return interrupted("order_unread") }
            let expected = order.map { initial[$0] }
            guard after.elementsEqual(expected, by: { $0.sameProjectRow($1) && $0.sameAttributes($1) }) else {
                let first = zip(expected, after).first { !($1.sameProjectRow($0) && $1.sameAttributes($0)) }
                return interrupted("order_changed" + (first.map { " expected=\($0.preserved) observed=\($1.preserved)" }
                    ?? " rows \(expected.count) to \(after.count)"))
            }
            held = after
        }
        // Flatten leaves the gathered rows selected. Return the prior selection
        // through the verified permutation, while that selection is still ours.
        var details: [String: Any] = ["action": "move", "passes": plan, "leftover_strips": strips,
            "unverified_strips": unread, "write_attempted": !plan.isEmpty, "order": order]
        let prior = order.indices.filter { initial[order[$0]].selected == true }
        if let last = plan.last, !prior.isEmpty, initial.allSatisfy({ $0.selected != nil }) {
            let gatheredRows = order.indices.filter { last.contains(order[$0]) }
            details["selection_restored"] = surface.holds(held, selected: prior)
                || (surface.holds(held, selected: gatheredRows) && surface.select(rows: prior))
        }
        return .success(HonestContract.encodeStateA(extras: details))
    }

    private static func returnFolderSelection(_ surface: TrackStackSurface, receipt: TrackFolderReceipts.Receipt,
                                              live: [TrackStackRow], borrowed: [Int]) {
        let visible = receipt.original.entries.filter { $0.visibleIndex != nil }.map(\.row)
        let prior = visible.filter { $0.selected == true }
        let targets = prior.compactMap { old in live.firstIndex { $0.stillBound(to: old) } }
        guard !prior.isEmpty, visible.allSatisfy({ $0.selected != nil }), targets.count == prior.count,
              surface.holds(live, selected: borrowed), surface.stopped() else { return }
        _ = surface.select(rows: targets)
    }

    /// Logic leaves the new main track and all its members selected. That is not what the user had selected, and an
    /// inspection needs one selected track. Only a selection within the new stack is Logic's to give back.
    static func returnSelection(_ surface: TrackStackSurface, from original: [TrackStackRow], header: Int, members: Int) {
        guard let live = surface.outline(), live.indices.contains(header), original.allSatisfy({ $0.selected != nil }),
              surface.stopped() else { return }
        let own = header...(header + members)
        let now = live.indices.filter { live[$0].selected == true }
        // Moving into a stack can give a track a new header, so a name that only it has finds it too.
        let targets = original.filter { $0.selected == true }.map { old in
            live.firstIndex { $0.stillBound(to: old) } ?? {
                let named = live.indices.filter { live[$0].sameProjectRow(old) }
                return named.count == 1 && original.filter { $0.name == old.name }.count == 1 ? named[0] : nil
            }()
        }
        guard !targets.isEmpty, !targets.contains(nil), !now.isEmpty, now.allSatisfy(own.contains),
              now != targets.compactMap({ $0 }).sorted() else { return }
        _ = surface.select(rows: targets.compactMap { $0 }.sorted())
    }

    static func nameCreated(_ result: ChannelResult, on surface: TrackStackSurface, name: String,
                            rename: (Int, String) async -> Bool) async -> ChannelResult {
        guard channelResultIsVerified(result) else { return result }
        var extras = honestContractExtras(from: result.message)
        func failed() -> ChannelResult {
            extras["reason"] = "stack_not_named"
            extras["write_attempted"] = true
            extras["tracks"] = residualRows(surface)
            return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
        }
        guard let stack = extras["stack"] as? [String: Any], let index = stack["header_index"] as? Int,
              let original = stack["header"] as? String, let before = surface.outline(),
              before.indices.contains(index), before[index].isStackHeader == true,
              before[index].name.utf8.elementsEqual(original.utf8), surface.stopped() else { return failed() }
        // A second folder borrows the first folder's selection, even when
        // the name editor fails to open. Only restore a surviving held row.
        defer {
            if let receipt = surface.folders.matching(before[index]),
               receipt.id.uuidString == extras["folder_receipt"] as? String,
               let live = surface.rows(), live.indices.contains(index),
               live[index].binding == before[index].binding, live[index].isStackHeader == true {
                returnFolderSelection(surface, receipt: receipt, live: live, borrowed: [index])
            }
        }
        let accepted = await TrackRailSession.$selection.withValue(TrackRailSession()) {
            await rename(index, name)
        }
        guard let rows = surface.outline(), rows.indices.contains(index), rows[index].isStackHeader == true else { return failed() }
        var actual = stack
        actual["header"] = rows[index].name
        extras["stack"] = actual
        var expected = before
        expected[index].name = name
        guard accepted, rows.elementsEqual(expected, by: { $0.sameProjectRow($1) }) else { return failed() }
        // The rows are the same but for this name, so the members proved by Create still are the members.
        if extras["folder_receipt"] == nil, let position = stack["header_position"] as? Int,
           let after = extras["after"] as? [String: Any], let named = renaming(after, at: position, to: name) {
            extras["after"] = named
            extras["tracks"] = named["tracks"]
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        guard case .success(let saved) = readStructure(surface, routing: true),
              let node = saved.stack(atVisible: index), node.header.utf8.elementsEqual(name.utf8),
              saved.entries.indices.contains(node.position), node.kind?.rawValue == stack["kind"] as? String,
              node.members.map({ saved.entries[$0].row.name }) == stack["members"] as? [String] else { return failed() }
        extras["stack"] = saved.nodeJSON(node)
        extras["after"] = saved.json
        extras["tracks"] = saved.json["tracks"]
        if let raw = extras["folder_receipt"] as? String, let id = UUID(uuidString: raw) {
            surface.folders.renamed(id, grouped: saved)
        }
        return .success(HonestContract.encodeStateA(extras: extras))
    }

    /// `TrackStackStructure.json` with another name for the stack at `position`.
    private static func renaming(_ structure: [String: Any], at position: Int, to name: String) -> [String: Any]? {
        guard var tracks = structure["tracks"] as? [[String: Any]], var stacks = structure["stacks"] as? [[String: Any]],
              tracks.indices.contains(position), tracks[position]["is_stack_header"] as? Bool == true,
              let stack = stacks.firstIndex(where: { $0["header_position"] as? Int == position }) else { return nil }
        tracks[position]["name"] = name
        for i in tracks.indices where tracks[i]["stack_header_position"] as? Int == position { tracks[i]["stack_header"] = name }
        for i in stacks.indices {
            guard var members = stacks[i]["members"] as? [String], let positions = stacks[i]["member_positions"] as? [Int],
                  let own = positions.firstIndex(of: position), members.indices.contains(own) else { continue }
            members[own] = name
            stacks[i]["members"] = members
        }
        stacks[stack]["header"] = name
        return ["tracks": tracks, "stacks": stacks]
    }

    static func create(_ surface: TrackStackSurface, kind: TrackStackKind, indices: [Int],
                       held: [TrackStackRow]? = nil, name: String? = nil) -> ChannelResult {
        switch beginCreate(surface, kind: kind, indices: indices, held: held, name: name) {
        case .finished(let result): return result
        case .created(let verify): return verify(surface)
        }
    }

    // All view can only be borrowed after the sheet has closed and the header has appeared.
    enum Creation {
        case finished(ChannelResult)
        case created((TrackStackSurface) -> ChannelResult)
    }

    static func beginCreate(_ surface: TrackStackSurface, kind: TrackStackKind, indices: [Int],
                            held: [TrackStackRow]?, name: String?) -> Creation {
        let action = "create"
        guard surface.stopped() else { return .finished(transportFailure(action)) }
        guard !indices.isEmpty, Set(indices).count == indices.count else {
            return .finished(stateC(.invalidParams, reason: "indices_invalid", hint: "indices must be unique track indices.", action: action, written: false))
        }
        let before: TrackStackStructure
        switch readStructure(surface, routing: true) {
        case .failure(let failure): return .finished(failureResult(failure, action: action, written: false, surface: surface))
        case .success(let s): before = s
        }
        if let name, TrackDispatcher.renameNameFailure(name) != nil || before.stacks.contains(where: { $0.header == name }) {
            return .finished(stateC(.invalidParams, reason: "stack_name_invalid", hint: "Supply a valid, unused stack name.",
                          action: action, written: false))
        }
        let targets = indices.sorted()
        let positions = targets.compactMap(before.position(ofVisible:))
        guard positions.count == targets.count else {
            return .finished(stateC(.elementNotFound, reason: "track_not_found", hint: "A requested track index is not a visible track.",
                          action: action, written: false))
        }
        if let held {
            for (index, position) in zip(targets, positions) {
                guard held.indices.contains(index), before.entries[position].row.stillBound(to: held[index]) else {
                    return .finished(stateC(.readbackMismatch, reason: "track_order_changed",
                                  hint: "Track \(index) changed during Mixer inspection.",
                                  action: action, written: false))
                }
            }
        }
        // Logic refuses tracks of different stack nesting levels; refuse here, before any change.
        let parents = Set(positions.map { before.entries[$0].parent ?? -1 })
        guard parents.count == 1 else {
            return .finished(stateC(.invalidParams, reason: "different_nesting_levels",
                          hint: "The requested tracks are not members of the same stack (or all top-level); nothing was changed.",
                          action: action, written: false))
        }
        // A gather among existing stacks also performs the planned move.
        let moving = held != nil && kind == .folder && !before.stacks.isEmpty
            && positions != Array(positions[0]..<(positions[0] + positions.count))
        let names = positions.map { before.entries[$0].row.name }
        guard before.entries.allSatisfy({ !$0.row.name.isEmpty && $0.row.isStackHeader != nil }) else {
            return .finished(failureResult(.railUnreadable, action: action, written: false, surface: surface))
        }
        if kind == .summing {
            let inputs = sources(positions, in: before)
            let outputs = inputs.compactMap { before.entries[$0].row.route?.outputAssignment }
            guard outputs.count == inputs.count, let first = outputs.first, first != .noOutput,
                  outputs.allSatisfy({ $0 == first }) else {
                return .finished(stateC(.unsupportedMode, reason: "no_common_output",
                              hint: "One summing channel cannot preserve these output assignments.",
                              action: action, written: false))
            }
        }
        let writes = performCreate(surface, kind: kind, rows: targets, before: before, action: action)
        if let failure = writes { return .finished(failure) }
        _ = surface.wait(3) {
            guard let rail = surface.outline(), let first = before.entries[positions[0]].visibleIndex,
                  rail.indices.contains(first) else { return false }
            return rail[first].isStackHeader == true
                && !rail[first].sameRow(before.entries[positions[0]].row)
        }
        return .created { current in
            verifyCreated(current, kind: kind, memberNames: names, positions: positions,
                          before: before, action: action, moving: moving, extras: ["requested_indices": targets])
        }
    }

    /// Select exactly `rows` and run Create Track Stack… with `kind`. Nil when Create was pressed.
    /// Restore only a selection still held on the original rail.
    private static func performCreate(_ surface: TrackStackSurface, kind: TrackStackKind, rows: [Int],
                                      before: TrackStackStructure, action: String) -> ChannelResult? {
        let expected = before.entries.filter { $0.visibleIndex != nil }.map(\.row)
        guard expected.first?.binding?.document?.isEmpty == false else {
            return failureResult(.projectUnreadable, action: action, written: false, surface: surface)
        }
        guard let initial = surface.outline(), initial.elementsEqual(expected, by: { $0.stillBound(to: $1) }) else {
            return stateC(.readbackMismatch, reason: "track_order_changed", hint: "The original track list changed before selection.",
                          action: action, written: false)
        }
        func restoreSelection() {
            let original = initial.indices.filter { initial[$0].selected == true }
            guard !original.isEmpty, initial.allSatisfy({ $0.selected != nil }),
                  surface.holds(initial, selected: rows) else { return }
            _ = surface.select(rows: original)
        }
        guard surface.completePopulation(initial), surface.select(rows: rows) else {
            restoreSelection()
            return stateC(.trackSelectionFailed, reason: "selection_not_exact",
                          hint: "The requested tracks could not be made the exact selection through the Mixer; no stack command was sent.",
                          action: action, written: true, residual: residualRows(surface))
        }
        guard let selected = surface.outline(), surface.completePopulation(selected),
              selected.elementsEqual(initial, by: { $0.stillBound(to: $1) }),
              selected.indices.allSatisfy({ selected[$0].selected == rows.contains($0) }) else {
            restoreSelection()
            return stateC(.trackSelectionFailed, reason: "selection_not_exact",
                          hint: "The selected headers changed.", action: action, written: true, residual: residualRows(surface))
        }
        // On a busy Mac the sheet has come after 3 s. Given up too early it stayed open behind the answer and blocked Logic (2026-12-31).
        guard surface.stopped(), surface.pressCreateTrackStack(), surface.wait(15, until: surface.sheetIsOpen) else {
            restoreSelection()
            return stateC(.dialogNotFound, reason: "create_sheet_not_shown",
                          hint: "Track > Create Track Stack… did not open its sheet; nothing was created.",
                          action: action, written: true, residual: residualRows(surface))
        }
        // The population was complete right before the sheet, which is modal for this window.
        guard surface.chooseInSheet(kind), surface.holds(initial, selected: rows), surface.pressSheetCreate() else {
            _ = surface.pressSheetCancel()
            let closed = surface.wait(2) { !surface.sheetIsOpen() }
            if closed { restoreSelection() }
            return stateC(.axWriteFailed, reason: "create_sheet_choice_failed",
                          hint: "The \(kind.rawValue) choice or Create could not be pressed."
                              + (closed ? " The sheet closed." : " The remaining panel was left open."),
                          action: action, written: true, residual: residualRows(surface))
        }
        guard surface.wait(15, until: { !surface.sheetIsOpen() }) else {
            _ = surface.pressSheetCancel()
            let closed = surface.wait(2) { !surface.sheetIsOpen() }
            if closed { restoreSelection() }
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
        before: TrackStackStructure, action: String, moving: Bool, extras: [String: Any]
    ) -> ChannelResult {
        let after: TrackStackStructure
        switch readStructure(surface, routing: true) {
        case .failure(let failure): return failureResult(failure, action: action, written: true, surface: surface)
        case .success(let s): after = s
        }
        let firstPosition = positions[0]
        let created = after.stacks.first { $0.position == firstPosition }
        guard let node = created, after.entries.count == before.entries.count + 1 else {
            var checks = Checks()
            checks.compare("rail", "row count", before.entries.count + 1, after.entries.count)
            if created == nil {
                checks.difference(memberNames[0], "new stack position", firstPosition, after.stacks.map(\.position))
            }
            return stateC(.readbackMismatch, reason: "created_stack_not_found",
                          hint: "The stack position or total row count differs from the requested result.",
                          action: action, written: true, residual: after.json, extras: ["failed_checks": checks.failed])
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
        let main = after.entries[firstPosition].row.route
        let bus = main?.inputBus
        let rerouted: Set<Int> = kind == .summing ? sources(positions, in: before) : []
        var checks = Checks()
        if header.isEmpty || header == "0" { checks.difference(node.header, "header", "nonempty name", header) }
        guard let observedKind = node.kind else {
            return stateC(.readbackUnavailable, reason: "stack_kind_unreadable",
                          hint: "Cannot establish the kind of '\(node.header)' after Create.",
                          action: action, written: true, residual: after.json, extras: body)
        }
        checks.compare(node.header, "kind", kind.rawValue, observedKind.rawValue)
        if !members.elementsEqual(memberNames, by: { $0.utf8.elementsEqual($1.utf8) }) {
            checks.difference(node.header, "members", memberNames, members)
        }
        checks.compare(node.header, "depth", before.entries[firstPosition].depth, after.entries[firstPosition].depth)
        if after.entries[firstPosition].visibleIndex == nil {
            checks.difference(node.header, "position", firstPosition, "not visible")
        }
        var unread: [String] = []
        for (current, index) in zip(survivors, order) {
            let original = before.entries[index]
            if moving, grouped.contains(index),
               original.row.route?.complete != true || current.element.row.route?.complete != true {
                unread.append(original.row.name)
            }
            checks.survivor(original, current.element, depth: original.depth + (grouped.contains(index) ? 1 : 0),
                            rerouted: rerouted.contains(index), main: main)
        }
        if moving { body["unverified_strips"] = unread }
        if kind == .folder {
            checks.unread.append("\(node.header): folder has no routing slots")
            if let main {
                if main.input != .unreadable && main.input != .noSlot { checks.difference(node.header, "input", "none", main.input) }
                if main.output != .unreadable && main.output != .noSlot { checks.difference(node.header, "output", "none", main.output) }
            }
        } else if let bus {
            if main?.outputBus == bus { checks.difference(node.header, "output", "non-feedback", bus) }
            for row in before.entries.map(\.row) where row.route?.inputBus == bus || row.route?.feeds(bus) == true {
                checks.difference(row.name, "bus already used", "unused", bus)
            }
        } else {
            checks.unread.append("\(node.header): summing bus unread")
            checks.routesVerified = false
        }
        if main == nil {
            checks.unread.append("\(node.header): Mixer strip unavailable")
            checks.routesVerified = false
        } else if let sends = main?.sends, !sends.contains(where: { $0.state == .unreadable }) {
            if let occupied = main?.occupiedSends, !occupied.isEmpty { checks.difference(node.header, "sends", "[]", occupied) }
        } else {
            checks.unread.append("\(node.header): sends unread")
            checks.routesVerified = false
        }
        checks.report(into: &body)
        guard checks.failed.isEmpty else {
            let fields = Dictionary(grouping: checks.failed, by: { $0["field"] ?? "" })
            Log.info("Created stack differs: " + fields.sorted { $0.key < $1.key }.prefix(6).map { field, rows in
                "\(field) x\(rows.count) \(rows[0]["before"]?.prefix(60) ?? "") -> \(rows[0]["after"]?.prefix(60) ?? "")"
            }.joined(separator: "; "), subsystem: "ax")
            return stateC(.readbackMismatch, reason: "created_stack_mismatch",
                          hint: "The created stack differs from the requested result. See failed_checks.",
                          action: action, written: true, residual: after.json, extras: body)
        }
        body["before"] = before.json
        body["after"] = after.json
        body["reread_required"] = true
        if kind == .folder, after.entries[firstPosition].row.binding != nil {
            let receipt = TrackFolderReceipts.Receipt(original: before, grouped: after, position: firstPosition)
            surface.folders.retain(receipt)
            body["folder_receipt"] = receipt.id.uuidString
        }
        if let bus, kind == .summing {
            body["summing_sources"] = rerouted.sorted().map { before.entries[$0].row.name }
            body["summing_bus"] = bus
            body["summing_output"] = main?.outputAssignment?.token
        }
        body["tracks"] = after.json["tracks"]
        return .success(HonestContract.encodeStateA(extras: body))
    }

    // MARK: Flatten

    static func flatten(_ surface: TrackStackSurface, index: Int, compensating id: UUID? = nil,
                        approving: ((TrackStackStructure) -> Bool)? = nil) -> ChannelResult {
        let action = "flatten"
        guard surface.stopped() else { return transportFailure(action) }
        let before: TrackStackStructure
        switch readStructure(surface, routing: true) {
        case .failure(let failure): return failureResult(failure, action: action, written: false, surface: surface)
        case .success(let s): before = s
        }
        guard let node = before.stack(atVisible: index) else {
            return stateC(.invalidParams, reason: "not_a_stack_header", hint: "Track \(index) is not a stack's main track.",
                          action: action, written: false)
        }
        if let approving, !approving(before) {
            return stateC(.unsupportedState, reason: "folder_changed", hint: "Read the folder again.", action: action, written: false)
        }
        if let refusal = refuseUnprovable(node, action: action) { return refusal }
        guard before.entries.allSatisfy({ !$0.row.name.isEmpty && $0.row.isStackHeader != nil }) else {
            return failureResult(.railUnreadable, action: action, written: false, surface: surface)
        }
        let header = before.entries[node.position].row
        let owned = surface.folders.matching(header)
        var restoreOrder: [Int]?
        if let id {
            guard let owned, owned.id == id, header.binding != nil,
                  let permutation = inverseOrder(original: owned.original, grouped: before, node: node) else {
                return stateC(.readbackMismatch, reason: "inverse_unavailable",
                              hint: "No owned folder with an exact in-place inverse.", action: action, written: false)
            }
            if permutation != Array(permutation.indices) { restoreOrder = permutation }
        }
        if let receipt = owned {
            // Preorder and relative depth describe this subtree even when
            // an unrelated edit moved it to another absolute position.
            func scope(_ structure: TrackStackStructure, at start: Int) -> ArraySlice<TrackStackStructure.Entry> {
                let entries = structure.entries
                if id != nil { return entries[...] }
                let end = entries.indices.dropFirst(start + 1).first { entries[$0].depth <= entries[start].depth }
                return entries[start..<(end ?? entries.count)]
            }
            let currentRows = scope(before, at: node.position)
            let priorRows = scope(receipt.grouped, at: receipt.position)
            let shift = before.entries[node.position].depth - receipt.grouped.entries[receipt.position].depth
            guard (id == nil || receipt.position == node.position),
                  currentRows.elementsEqual(priorRows, by: { current, prior in
                      var expected = prior.row
                      if prior.row.binding == header.binding { expected.collapsed = current.row.collapsed }
                      if id == nil {
                          return current.depth == prior.depth + shift
                              && current.row.sameProjectRow(expected)
                              && (current.kind == nil || prior.kind == nil || current.kind == prior.kind)
                      }
                      guard current.parent == prior.parent, current.kind == prior.kind else { return false }
                      return current.row.stillBound(to: expected) && current.row.sameAttributes(expected)
                          && current.row.route?.complete == true && current.row.route == prior.row.route
                  }) else {
                return stateC(.readbackMismatch, reason: "membership_changed",
                              hint: "The created folder or its hierarchy changed since creation.",
                              action: action, written: false)
            }
        }
        let result = flattenFolder(surface, node: node, index: index, before: before, action: action)
        guard channelResultIsVerified(result) else { return result }
        if id != nil, let owned, let live = surface.rows() {
            let members = node.members.map { before.entries[$0].row }
            let borrowed = members.compactMap { old in live.firstIndex { $0.stillBound(to: old) } }
            if borrowed.count == members.count {
                returnFolderSelection(surface, receipt: owned, live: live, borrowed: borrowed)
            }
        }
        guard let restoreOrder else { return result }
        let expected = before.entries.enumerated().filter {
            $0.offset != node.position && ($0.element.visibleIndex != nil || $0.element.parent == node.position)
        }.map { $0.element.row }
        guard let flat = surface.rows(), flat.elementsEqual(expected, by: { $0.sameProjectRow($1) }),
              channelResultIsVerified(move(surface, from: flat, to: restoreOrder, preservingStacks: true)) else {
            return .success(HonestContract.encodeStateB(reason: .readbackMismatch,
                extras: ["write_attempted": true, "residual_state": residualRows(surface)]))
        }
        return result
    }

    static func inverseOrder(original: TrackStackStructure, grouped: TrackStackStructure, node: TrackStackNode) -> [Int]? {
        let survivors = grouped.entries.enumerated().filter { $0.offset != node.position }
        let indices = survivors.compactMap { item in
            original.entries.firstIndex { item.element.row.stillBound(to: $0.row) }
        }
        guard indices.count == survivors.count, Set(indices) == Set(original.entries.indices) else { return nil }
        let visible = indices.filter { original.entries[$0].visibleIndex != nil }
        let desired = visible.sorted().compactMap { visible.firstIndex(of: $0) }
        guard let passes = passes(from: Array(visible.indices), to: desired),
              passes.joined().allSatisfy({ original.entries[visible[$0]].depth == 0 &&
                  original.entries[visible[$0]].row.isStackHeader == false }) else { return nil }
        return desired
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
        var preflight = Checks()
        var expandedByUs = false
        let visible = before.entries.filter { $0.visibleIndex != nil }.map(\.row)
        guard let original = surface.rows(), original.elementsEqual(visible, by: { $0.stillBound(to: $1) }) else {
            return stateC(.readbackUnavailable, reason: "track_rail_unreadable", hint: "The track headers did not read whole.",
                          action: action, written: false)
        }
        // Undo an expansion this request made; the result says whether the rail came back.
        func close(_ reason: String, _ error: HonestContract.FailureError, _ hint: String, written: Bool) -> ChannelResult {
            var extras: [String: Any] = [:]
            if !preflight.failed.isEmpty { preflight.report(into: &extras) }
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
        guard var rail = surface.rows(), rail.indices.contains(index), rail[index].isStackHeader == true else {
            return close("track_rail_unreadable", .readbackUnavailable, "The track headers did not read whole.", written: false)
        }
        let visibleMembers = visibleDescendants(node, in: before)
        let descendants = visibleMembers.map { before.entries[$0].row }
        var expanded = original
        if expandedByUs {
            expanded[index].collapsed = false
            expanded.insert(contentsOf: descendants, at: index + 1)
        }
        guard rail.elementsEqual(expanded, by: { $0.sameProjectRow($1) }) else {
            return close("membership_changed", .readbackMismatch, "The folder or surrounding tracks changed.", written: false)
        }
        // LB-199: under a muted folder the member mute may be -1 for
        // 730 ms. Wait for its own readable value before authorizing Flatten.
        let range = (index + 1)..<(index + 1 + descendants.count)
        if rail[index].muted == true, rail[range].contains(where: { $0.muted == nil }) {
            let held = rail
            _ = surface.wait(1) {
                guard let fresh = surface.rows(), fresh.elementsEqual(held, by: { $0.sameProjectRow($1) }),
                      fresh[index].sameAttributes(held[index]) else { return true }
                rail = fresh
                return !fresh[range].contains(where: { $0.muted == nil })
            }
        }
        let members = Array(rail.dropFirst(index + 1).prefix(descendants.count))
        // Keep the original visible-member control requirement. Controls of
        // deeper, still folded descendants are supplementary observations.
        for (member, position) in zip(members, visibleMembers) {
            let prior = before.entries[position]
            guard member.observed(kind: prior.kind) else {
                return close("member_attributes_unreadable", .readbackUnavailable,
                             "The visible controls of '\(member.name)' did not read before Flatten.", written: false)
            }
            preflight.attributes(prior.row, member, kind: prior.kind)
        }
        guard preflight.failed.isEmpty else {
            return close("member_attributes_changed", .readbackMismatch, "Member controls changed before selection.", written: false)
        }
        guard surface.completePopulation(rail), surface.select(rows: [index]), let selected = surface.rows(), surface.completePopulation(selected),
              selected.elementsEqual(rail, by: { $0.stillBound(to: $1) }),
              selected.indices.allSatisfy({ selected[$0].selected == ($0 == index) }) else {
            return close("selection_not_exact", .trackSelectionFailed,
                         "The stack's main track could not be made the only selection; Flatten Stack was not sent.", written: true)
        }
        // Selection can move the membership boundary without changing a
        // single visible row. Recheck the hierarchy, without polling routes.
        guard case .success(let check) = readStructure(surface),
              check.entries.elementsEqual(before.entries, by: { current, prior in
                  var expected = prior.row
                  if prior.visibleIndex == index { expected.collapsed = false }
                  if prior.row.isStackHeader == true {
                      preflight.compare(prior.row.name, "kind", prior.kind, current.kind)
                  }
                  preflight.attributes(prior.row, current.row, kind: prior.kind)
                  return current.row.sameProjectRow(expected) && current.parent == prior.parent
              }), preflight.failed.isEmpty, let final = surface.rows(), surface.completePopulation(final),
              final.elementsEqual(selected, by: { $0.sameProjectRow($1) && $0.selected == $1.selected }),
              final[index].stillBound(to: selected[index]), kind(of: final[index], among: check.entries.map(\.row)) == .folder else {
            return close("membership_changed", .readbackMismatch, "The selected hierarchy changed.", written: true)
        }
        guard surface.stopped(), surface.pressFlattenStack() else {
            return close("flatten_menu_unavailable", .elementNotFound,
                         "Track > Flatten Stack was not found or not pressable; nothing was flattened.", written: true)
        }
        _ = surface.wait(3) { (surface.rows()?.count ?? rail.count) == rail.count - 1 }
        guard let now = surface.rows() else {
            return stateC(.readbackUnavailable, reason: "track_rail_unreadable", hint: "The track headers did not read after Flatten Stack.",
                          action: action, written: true)
        }
        var body: [String: Any] = [
            "operation": "track.stack", "action": action, "stack": before.nodeJSON(node),
            "members_before": members.map(\.preserved),
            "members_after": Array(now[min(index, now.count)...].prefix(members.count)).map(\.preserved),
        ]
        let survivors = before.entries.indices.filter { $0 != node.position }
        let after: TrackStackStructure
        switch readStructure(surface, routing: true) {
        case .failure(let failure): return failureResult(failure, action: action, written: true, surface: surface)
        case .success(let structure): after = structure
        }
        var checks = Checks()
        checks.unread += preflight.unread.dropFirst(2).map { "before Flatten: " + $0 }
        checks.compare(node.header, "row count", survivors.count, after.entries.count)
        for (entry, position) in zip(after.entries, survivors) {
            let prior = before.entries[position]
            let promoted = isDescendant(position, of: node.position, in: before)
            checks.survivor(prior, entry, depth: prior.depth - (promoted ? 1 : 0))
        }
        checks.report(into: &body)
        guard checks.failed.isEmpty else {
            return stateC(.readbackMismatch, reason: "flatten_readback_mismatch",
                          hint: "The flattened hierarchy or observed relationships changed. See failed_checks.",
                          action: action, written: true, residual: after.json, extras: body)
        }
        body["before"] = before.json
        body["after"] = after.json
        body["reread_required"] = true
        surface.folders.remove(before.entries[node.position].row)
        body["tracks"] = residualRows(surface)
        return .success(HonestContract.encodeStateA(extras: body))
    }

    /// Rows of the stack that are visible once the stack itself is expanded: its descendants,
    /// except those inside a nested stack that is collapsed.
    private static func visibleDescendants(_ node: TrackStackNode, in structure: TrackStackStructure) -> [Int] {
        structure.entries.indices.filter { position in
            guard isDescendant(position, of: node.position, in: structure) else { return false }
            var parent = structure.entries[position].parent
            while let p = parent, p != node.position {
                if structure.entries[p].row.collapsed == true { return false }
                parent = structure.entries[p].parent
            }
            return true
        }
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
    var drawnPeers = AccessibilityChannel.AuxPeers()
    var project: (owner: AXUIElement, document: String)? = nil

    private var ax: AXHelpers.Runtime { runtime.ax }

    func mixerNames() -> [String]? {
        guard let owner = window(), case .found(let mixer) = AXLogicProElements.mixerAreaLookup(in: owner, runtime: runtime),
              let strips = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: ax)?.strips else { return nil }
        let names = strips.compactMap { AXPluginInstanceIdentity.nameForComparison($0, runtime: ax) }
        return names.count == strips.count ? names : nil
    }

    func stopped() -> Bool {
        guard let owner = window(), let activity = try? AXLogicProElements.observedTransportActivity(
            in: owner, runtime: runtime, checking: { try Task.checkCancellation() }) else { return false }
        return !activity.isPlaying && !activity.isRecording
    }

    private func window() -> AXUIElement? {
        guard case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime) else { return nil }
        if let project {
            guard CFEqual(window, project.owner),
                  case .success(.some(let current)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime),
                  current == project.document else { return nil }
        }
        return window
    }

    func rows() -> [TrackStackRow]? { rows(controls: true) }
    func outline() -> [TrackStackRow]? { rows(controls: false) }

    private func rows(controls: Bool) -> [TrackStackRow]? {
        guard let owner = window(),
              case .read(let headers) = AXLogicProElements.allTrackHeadersRead(in: owner, runtime: runtime) else { return nil }
        let document: String?
        if let project { document = project.document }
        else { document = try? AXLogicProElements.projectPickerDocumentRead(owner, runtime: runtime).get() }
        var out: [TrackStackRow] = []
        for (index, header) in headers.enumerated() {
            guard controls else {
                let name = AXValueExtractors.extractTrackName(from: header, runtime: ax)
                guard name.liveIdentityBacked else { return nil }
                let stack = AXValueExtractors.extractTrackStackState(from: header, runtime: ax)
                var row = TrackStackRow(name: name.name, isStackHeader: stack.isStackHeader, collapsed: stack.collapsed,
                                        checkBoxes: 0, sliders: 0, selected: AXValueExtractors.extractSelectedState(header, runtime: ax),
                                        muted: nil, soloed: nil, levelDB: nil, pan: nil)
                row.binding = .init(window: owner, document: document, header: header)
                row.controlsReadable = false
                out.append(row)
                continue
            }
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
            row.binding = .init(window: owner, document: document, header: header)
            row.controlsReadable = readable
            out.append(row)
        }
        return out
    }

    /// While Logic shows a sheet every Accessibility answer takes 6 ms instead of 0.03 (13.0.1, 30 tracks): a whole
    /// reading of the rail then costs a second per track. The elements and their selection are what can have changed.
    func holds(_ rows: [TrackStackRow], selected: [Int]) -> Bool {
        let held = rows.compactMap { $0.binding?.header }
        guard window() != nil, held.count == rows.count, let first = held.first,
              let rail: AXUIElement = AXHelpers.getAttribute(first, kAXParentAttribute as String, runtime: ax),
              case .success(let children) = AXHelpers.childrenResult(rail, runtime: ax) else { return false }
        let live = children.filter { child in
            held.contains { CFEqual($0, child) } || [nil, kAXLayoutItemRole as String].contains(AXHelpers.getRole(child, runtime: ax))
        }
        return live.elementsEqual(held, by: { CFEqual($0, $1) })
            && held.indices.allSatisfy { AXValueExtractors.extractSelectedState(held[$0], runtime: ax) == selected.contains($0) }
    }

    private static let createdFolders = TrackFolderReceipts()
    var folders: TrackFolderReceipts { Self.createdFolders }

    func populationFailure(_ rows: [TrackStackRow]) -> TrackStackEngine.Failure? {
        let headers = rows.compactMap { $0.binding?.header }
        guard headers.count == rows.count, let owner = window(), let first = rows.first?.binding,
              CFEqual(first.window, owner) else { return .hiddenTracksUnreadable }
        switch AXLogicProElements.hiddenTrackVisibility(headers: headers, in: owner, runtime: runtime) {
        case .absent: return nil
        case .button(let view): return view.shown ? nil : .hiddenTracksOutOfSight
        case .unknown: return .hiddenTracksUnreadable
        }
    }

    func routes(for rail: [TrackStackRow], range: Range<Int>) -> [AuxBus.Strip]? {
        guard let mixer = mixerStrips(matching: rail) else { return nil }
        let routes = mixer.strips[range].map { strip in
            let route = AccessibilityChannel.routing(of: strip, runtime: ax)
            return Self.drawn(drawnPeers.shownRoute(route, on: strip))
        }
        guard let fresh = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer.mixer, runtime: ax),
              fresh.strips.elementsEqual(mixer.strips, by: { CFEqual($0, $1) }) else { return nil }
        return routes
    }

    /// A strip that Logic has not drawn yet, as after a sort, says "output" there (LB-204). That is no destination.
    static func drawn(_ route: AuxBus.Strip) -> AuxBus.Strip {
        guard case .destination(let label) = route.output, AccessibilityChannel.isGenericOutputCaption(label) else { return route }
        var undrawn = route
        undrawn.output = .unreadable
        return undrawn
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
        guard let rows = outline(), rows.indices.contains(row), rows[row].binding?.document?.isEmpty == false,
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
        guard !wanted.isEmpty, Set(wanted).count == wanted.count,
              let rows = outline(), wanted.allSatisfy(rows.indices.contains), let mixer = mixerStrips(matching: rows),
              AXHelpers.isAttributeSettable(mixer.mixer, kAXSelectedChildrenAttribute, runtime: ax) == true else { return false }
        let target = Set(wanted)
        func exact(_ current: [TrackStackRow]) -> Bool {
            // LB-172: selection redraws strips, including the selected one. Hold the
            // physical headers and match the fresh strip census to those same rows.
            guard current.elementsEqual(rows, by: { $0.stillBound(to: $1) }),
                  current.indices.allSatisfy({ current[$0].selected == target.contains($0) }),
                  let fresh = mixerStrips(matching: current), CFEqual(fresh.mixer, mixer.mixer),
                  fresh.strips.count == mixer.strips.count,
                  let live = ControlSelection.Mixer.read(runtime), CFEqual(live.owner, mixer.mixer),
                  live.strips.elementsEqual(fresh.strips, by: { CFEqual($0, $1) }) else { return false }
            return Set(live.selected) == target
        }
        if exact(rows) { return true }
        // Undo can leave extra selected strips behind the exact requested rail.
        ControlSelection.regions?.prepare(runtime)
        guard let ready = outline(), ready.elementsEqual(rows, by: { $0.stillBound(to: $1) }),
              let current = mixerStrips(matching: ready), CFEqual(current.mixer, mixer.mixer),
              current.strips.elementsEqual(mixer.strips, by: { CFEqual($0, $1) }),
              permittingWrite(), Self.actuate({
            ControlSelection.regions?.capture(runtime)
            _ = AXHelpers.setAttribute(mixer.mixer, kAXSelectedChildrenAttribute, wanted.map { mixer.strips[$0] } as CFArray, runtime: ax)
            return true
        }) else { return false }
        return wait(1.5) {
            guard let now = outline(), now.count == rows.count else { return false }
            return exact(now)
        }
    }

    private func pressMenu(_ item: AXLocalePolicy.LabelSet) -> Bool {
        guard project == nil || window() != nil,
              let element = AXLogicProElements.menuItem(labelPath: [AXLocalePolicy.trackMenuBar, item], runtime: runtime),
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
        guard project == nil || window() != nil,
              let sheet = sheet(), case .success(let children) = AXHelpers.childrenResult(sheet, runtime: ax) else { return nil }
        let found = children.filter {
            AXHelpers.getRole($0, runtime: ax) == role && label.matches(AXHelpers.getTitle($0, runtime: ax))
        }
        return found.count == 1 ? found[0] : nil
    }

    func chooseInSheet(_ kind: TrackStackKind) -> Bool {
        // On a busy Mac the sheet can stand before its controls read; it was then neither used nor cancelled (2026-12-31).
        guard wait(10, until: { sheet() != nil }) else { return false }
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

    func pressSheetCancel() -> Bool {
        _ = wait(2) { !sheetIsOpen() || sheet() != nil }
        return watch?.close() == true
    }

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
    struct StackRestoration {
        private var fields: [String: Bool] = [:]
        var unreadStrips: [[String: Any]] = []
        var unverified: [String] = []
        var drawnPeers = AuxPeers()

        private(set) var scrollEffects: SessionPopulationObservation.UIEffects?

        mutating func recordScroll(_ restored: Bool, _ effects: SessionPopulationObservation.UIEffects) {
            if effects.restoration == "partially_restored" {
                let before = scrollEffects?.mixerOriginBefore
                scrollEffects = effects
                scrollEffects?.mixerOriginBefore = before ?? effects.mixerOriginBefore
            }
            fields["mixer_scroll_restored"] = (fields["mixer_scroll_restored"] ?? true) && restored
        }

        mutating func record(_ result: ChannelResult) {
            let report = SagaWire.jsonObject(result.message) as? [String: Any]
            for key in ["mixer_view_restored", "selection_restored"] {
                let restored = report?[key] as? Bool ?? false
                fields[key] = (fields[key] ?? true) && restored
            }
        }

        var restored: Bool { !fields.isEmpty && fields.values.allSatisfy { $0 } }
        /// What keeps `restored` from being true, as a short code for an answer.
        var refusedChecks: String {
            fields.isEmpty ? "view_unread" : fields.filter { !$0.value }.keys.sorted().joined(separator: "+")
        }

        func reporting(_ result: ChannelResult) -> ChannelResult {
            var extras: [String: Any] = fields
            if let scrollEffects { extras.merge(AccessibilityChannel.scrollFields(scrollEffects)) { _, new in new } }
            AuxBus.reportUnverified(unverified, into: &extras)
            if !unreadStrips.isEmpty { extras["strips"] = unreadStrips }
            return extras.isEmpty ? result : AccessibilityChannel.mergingInventoryExtras(extras, into: result)
        }
    }

    /// The Tracks presentation omits Mixer-only receivers. Borrow #967's
    /// complete presentation on each side of the one host Create action.
    static func stackDrawing(_ runtime: AXLogicProElements.Runtime, owner: AXUIElement,
                             restoration: inout StackRestoration, stackRead: Bool = true,
                             timing: MixerPopupTiming = .live) async -> AuxBus.Drawing? {
        var drawing: AuxBus.Drawing?
        restoration.drawnPeers = AuxPeers()
        restoration.unreadStrips = []
        let result = await WholeMixer.withView(runtime: runtime, timing: timing, stackRead: stackRead,
            refusing: { _, restored in .error(restored ? #"{"mixer_view_restored":true}"# : "{}") },
            body: { whole in
                guard CFEqual(owner, whole.window) else { return .error("{}") }
                let read = await readMixerRoutes(whole, runtime: runtime, timing: timing,
                    project: document(of: owner, runtime: runtime), stackRead: stackRead,
                    scrollResult: { restoration.recordScroll($0, $1) },
                    onFailure: { _, _, details in
                        restoration.unreadStrips = details["strips"] as? [[String: Any]] ?? []
                    })
                guard let read else { return .error("{}") }
                let missing = AuxBus.unverified(read.0.routes)
                AuxBus.includeUnverified(missing, in: &restoration.unverified)
                ApprovedSessionRepair.current?.recordUnverifiedMixer(read.0.routes)
                drawing = read.0
                restoration.drawnPeers = read.1
                return .success("{}")
            })
        restoration.record(result)
        return drawing
    }

    static func commonStackOutput(rows: [TrackStackRow], indices: [Int], routes: [AuxBus.Strip]) -> OutputAssignment? {
        guard indices.allSatisfy(rows.indices.contains) else { return nil }
        return commonStackOutput(names: indices.map { rows[$0].name }, routes: routes)
    }

    static func commonStackOutput(names: [String], routes: [AuxBus.Strip]) -> OutputAssignment? {
        guard Set(names).count == names.count else { return nil }
        var common: OutputAssignment?
        for name in names {
            let matches = routes.filter { $0.name?.utf8.elementsEqual(name.utf8) == true }
            guard matches.count == 1, let output = matches.first?.outputAssignment, output != .noOutput,
                  common == nil || common == output else { return nil }
            common = output
        }
        return common
    }

    static func sameStackRoutes(_ a: [AuxBus.Strip], _ b: [AuxBus.Strip]) -> Bool {
        guard a.count == b.count else { return false }
        for (now, prior) in zip(a, b) {
            guard now.matchesPeer(prior, summing: true) else { return false }
            if prior.outputBus != nil, now.outputBus != prior.outputBus { return false }
            if prior.inputBus != nil, now != prior { return false }
        }
        return true
    }

    // Create Track Stack takes no bus argument. Logic chose it, and only the
    // new main strip and the members' read-back outputs identify that bus.
    static func stackReceiver(before: [AuxBus.Strip], after: [AuxBus.Strip], bus: Int,
                              name: String, sources: [String]) -> Int? {
        let receivers = AuxBus.receivers(of: bus, in: after)
        guard after.count == before.count + 1, receivers.count == 1, let receiver = receivers.first,
              before.allSatisfy({ $0.inputBus != bus && !$0.feeds(bus) }),
              after[receiver].complete, after[receiver].name?.utf8.elementsEqual(name.utf8) == true,
              !sources.isEmpty, Set(sources).count == sources.count else { return nil }
        let survivors = after.indices.filter { $0 != receiver }
        var connected: [String] = []
        for (old, index) in zip(before, survivors) {
            let new = after[index]
            guard !new.sendBuses.contains(bus) else { return nil }
            if new.outputBus == bus {
                guard let label = old.name, old.matchesPeer(new, summing: true, rerouted: true),
                      let output = old.outputAssignment, output != .noOutput,
                      output == after[receiver].outputAssignment else { return nil }
                connected.append(label)
            } else if !old.matchesPeer(new, summing: true) { return nil }
        }
        guard connected.count == sources.count, Set(connected) == Set(sources) else { return nil }
        return receiver
    }

    static func receiverChecks(before: [AuxBus.Strip], after: [AuxBus.Strip], bus: Int,
                               name: String, sources: [String]) -> TrackStackEngine.Checks {
        var checks = TrackStackEngine.Checks()
        let receivers = AuxBus.receivers(of: bus, in: after)
        checks.compare(name, "Mixer strip count", before.count + 1, after.count)
        checks.compare(name, "Bus \(bus) receivers", [name], receivers.compactMap { after[$0].name })
        for strip in before where strip.inputBus == bus || strip.feeds(bus) {
            checks.difference(strip.name ?? name, "bus already used", "unused", bus)
        }
        guard receivers.count == 1, let index = receivers.first else { return checks }
        for (a, i) in zip(before, after.indices.filter({ $0 != index })) {
            let b = after[i], label = a.name ?? "strip \(i)"
            checks.compare(label, "Mixer order", a.name, b.name)
            checks.routes(label, a, b, rerouted: sources.contains(label), main: after[index])
        }
        return checks
    }

    /// Stack commands take visible indices on the current project rail.
    static func trackStack(params: [String: String], runtime: AXLogicProElements.Runtime,
                           rename: ((Int, String) async -> Bool)? = nil,
                           approvedRows: [TrackStackRow]? = nil,
                           priorMixer: AuxBus.Drawing? = nil,
                           reportScroll: ((SessionPopulationObservation.UIEffects?) -> Void)? = nil,
                           verifiedMixer: (@Sendable (AuxBus.Drawing) -> Void)? = nil) async -> ChannelResult {
        var surface = AXTrackStackSurface(runtime: runtime)
        let action = params["action"] ?? ""
        if case .found(let owner) = AXLogicProElements.arrangeWindowRead(runtime: runtime),
           case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(owner, runtime: runtime),
           !document.isEmpty {
            surface.project = (owner, document)
        } else if ["create", "flatten", "move"].contains(action) {
            return TrackStackEngine.failureResult(.projectUnreadable, action: action, written: false, surface: surface)
        }
        // No frontmost gate: every actuation here is an AX setter or AXPress (Mixer selection,
        // Track menu, sheet), measured to act with Logic in the background, and each is read back.
        func int(_ key: String) -> Int? { params[key].flatMap { Int($0) } }
        switch action {
        case "read":
            return TrackStackEngine.read(surface)
        case "move":
            guard params["confirmed"] == "true", let after = int("after_index"),
                  let rows = surface.rows(), let owner = surface.project?.owner,
                  let watch = PanelWatch(owner: owner, runtime: runtime, kind: .stack),
                  let desired = TrackStackEngine.moving(Array(rows.indices),
                      indices: (params["indices"] ?? "").split(separator: ",").compactMap({ Int($0) }), after: after) else {
                return TrackStackEngine.stateC(.invalidParams, reason: "invalid_move", hint: "Use distinct indices and keep the first track.",
                                               action: action, written: false)
            }
            surface.watch = watch
            return TrackStackEngine.move(surface, from: rows, to: desired)
        case "create":
            guard let kind = params["kind"].flatMap(TrackStackKind.init(rawValue:)) else {
                return TrackStackEngine.stateC(.invalidParams, reason: "kind_invalid", hint: "kind must be folder or summing.",
                                               action: action, written: false)
            }
            let indices = (params["indices"] ?? "").split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard let owner = surface.project?.owner,
                  let watch = PanelWatch(owner: owner, runtime: runtime, kind: .stack) else {
                return TrackStackEngine.stateC(.readbackUnavailable, reason: "sheet_baseline",
                    hint: "The project window must be readable and free of sheets.", action: action, written: false)
            }
            var restoration = StackRestoration()
            defer { reportScroll?(restoration.scrollEffects) }
            let held: [TrackStackRow]?
            let before: AuxBus.Drawing?
            if kind == .summing {
                guard let rows = surface.outline() else {
                    return TrackStackEngine.failureResult(.railUnreadable, action: action, written: false, surface: surface)
                }
                held = rows
                before = await stackDrawing(runtime, owner: owner, restoration: &restoration)
                guard let census = before, restoration.restored,
                      priorMixer.map({ sameStackRoutes(census.routes, $0.routes) && census.follows($0) }) ?? true,
                      commonStackOutput(rows: rows, indices: indices, routes: census.routes) != nil else {
                    let members = Set(indices.filter(rows.indices.contains).map { rows[$0].name })
                    let unread = before?.routes.enumerated().filter { members.contains($0.element.name ?? "") && $0.element.outputAssignment == nil }
                        .map { "\($0.offset):\($0.element.unknown)" }
                    Log.info("Track stack census refused: strips=\(before?.routes.count ?? -1) unread=\(unread ?? []) "
                        + "view=\(restoration.refusedChecks) strips=\(restoration.unreadStrips.count)", subsystem: "ax")
                    return restoration.reporting(TrackStackEngine.stateC(.readbackUnavailable, reason: "receiver_census",
                        hint: "Cannot prove the Mixer population and common member output.", action: action, written: false))
                }
            } else {
                held = nil
                before = nil
            }
            var creating = AXTrackStackSurface(runtime: runtime, watch: watch, project: surface.project)
            if let approvedRows, let held, !held.elementsEqual(approvedRows, by: { $0.stillBound(to: $1) }) {
                return restoration.reporting(TrackStackEngine.failureResult(.railUnreadable, action: action, written: false, surface: surface))
            }
            guard params["name"] == nil || rename != nil else {
                return TrackStackEngine.stateC(.invalidParams, reason: "rename_unavailable", hint: "No rename route.",
                                               action: action, written: false)
            }
            creating.drawnPeers = restoration.drawnPeers
            let result: ChannelResult
            var after: AuxBus.Drawing?
            switch TrackStackEngine.beginCreate(creating, kind: kind, indices: indices,
                                               held: approvedRows ?? held, name: params["name"]) {
            case .finished(let failure): result = failure
            case .created(let verify):
                if kind == .summing, before != nil, watch.additions()?.isEmpty == true {
                    after = await stackDrawing(runtime, owner: owner, restoration: &restoration)
                }
                creating.drawnPeers = after == nil ? AuxPeers() : restoration.drawnPeers
                result = verify(creating)
                creating.drawnPeers = AuxPeers()
            }
            func finish(_ verified: ChannelResult) async -> ChannelResult {
                guard let name = params["name"], let rename else { return restoration.reporting(verified) }
                return restoration.reporting(await TrackStackEngine.nameCreated(verified, on: creating, name: name, rename: rename))
            }
            defer {
                if let held, let header = indices.min(), channelResultIsVerified(result) {
                    TrackStackEngine.returnSelection(creating, from: held, header: header, members: indices.count)
                }
            }
            guard watch.additions()?.isEmpty == true else {
                let failure = result.isSuccess ? TrackStackEngine.stateC(.readbackUnavailable,
                    reason: "sheet_state_changed", hint: "Could not confirm the final sheet state.",
                    action: action, written: true, residual: TrackStackEngine.residualRows(surface)) : result
                return restoration.reporting(watch.reporting(failure, key: "sheet_closed", closed: watch.close()))
            }
            guard result.isSuccess, kind == .summing,
                  let body = SagaWire.jsonObject(result.message) as? [String: Any],
                  let stack = body["stack"] as? [String: Any], let name = stack["header"] as? String else { return await finish(result) }
            func unverified(_ reason: String) async -> ChannelResult {
                Log.info("Track stack not proved: \(reason)", subsystem: "ax")
                let unread = (body["unverified_relationships"] as? [String] ?? []) + ["\(name): \(reason)"]
                let answer = mergingInventoryExtras(["unverified_relationships": unread, "track_routes_verified": false,
                                                     "aux_removal_authorized": false], into: result)
                return await finish(answer)
            }
            guard let before, let bus = body["summing_bus"] as? Int, let sources = body["summing_sources"] as? [String],
                  let after else {
                return await unverified("complete Mixer receiver census unavailable")
            }
            guard let index = stackReceiver(before: before.routes, after: after.routes, bus: bus, name: name, sources: sources) else {
                let checks = receiverChecks(before: before.routes, after: after.routes, bus: bus, name: name, sources: sources)
                guard !checks.failed.isEmpty else { return await unverified("Mixer receiver continuity unread") }
                let mismatch = TrackStackEngine.stateC(.readbackMismatch, reason: "summing_receiver_mismatch",
                    hint: "The Mixer differs from the expected single new receiver. See failed_checks.",
                    action: action, written: true, residual: body["after"], extras: ["failed_checks": checks.failed,
                        "unverified_relationships": (body["unverified_relationships"] as? [String] ?? []) + Array(checks.unread.dropFirst(2))])
                return restoration.reporting(mismatch)
            }
            guard after.follows(before, inserted: index) else { return await unverified("Mixer elements remapped") }
            // Re-read the receiver after a requested header rename. A strip can
            // retain its original label, but no other change belongs to this step.
            let created: [String: Any] = ["strip_index": index, "bus": bus, "name": name, "creator": "track.stack"]
            let named = await finish(mergingInventoryExtras(["created_aux": created, "aux_removal_authorized": false], into: result))
            guard restoration.restored, channelResultIsVerified(named) else { return named }
            guard let requested = params["name"] else {
                verifiedMixer?(after)
                return named
            }
            // The rail read back the new name, and the strips under their own view carry the names of the rail: a name
            // changes no route, so the census after Create still holds with that name in it.
            if let rail = surface.outline(), surface.mixerStrips(matching: rail) != nil {
                var routes = after.routes
                let old = routes[index]
                routes[index] = .init(name: requested, input: old.input, output: old.output, sends: old.sends,
                                      knobs: old.knobs, identifier: old.identifier)
                verifiedMixer?(.init(elements: after.elements, routes: routes))
                var receiver = created
                receiver["name"] = requested
                return restoration.reporting(mergingInventoryExtras(["created_aux": receiver], into: named))
            }
            guard let fresh = await stackDrawing(runtime, owner: owner, restoration: &restoration),
                  restoration.restored, fresh.follows(after), fresh.routes.count == after.routes.count,
                  fresh.routes.indices.allSatisfy({ i in
                      let old = after.routes[i], new = fresh.routes[i]
                      if i == index { return old == new || (new.name == requested && old.changes(to: new) == ["name"]) }
                      return old.matchesPeer(new, summing: true) && (!sources.contains(old.name ?? "") || new.outputBus == bus)
                  }) else {
                Log.info("Track stack not proved: Mixer receiver after stack rename", subsystem: "ax")
                return restoration.reporting(mergingInventoryExtras(["track_routes_verified": false,
                    "unverified_relationships": ["Mixer receiver after stack rename"]], into: named))
            }
            verifiedMixer?(fresh)
            var receiver = created
            receiver["name"] = fresh.routes[index].name
            return restoration.reporting(mergingInventoryExtras(["created_aux": receiver], into: named))
        case "flatten":
            guard let index = int("stack_index") else {
                return TrackStackEngine.stateC(.invalidParams, reason: "index_invalid", hint: "flatten requires stack_index.", action: action, written: false)
            }
            return TrackStackEngine.flatten(surface, index: index)
        default:
            return TrackStackEngine.stateC(.invalidParams, reason: "action_invalid",
                hint: "action must be read, create, move or flatten.", action: action, written: false)
        }
    }
}
