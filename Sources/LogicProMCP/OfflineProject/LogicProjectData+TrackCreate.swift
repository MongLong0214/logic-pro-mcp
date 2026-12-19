// Ported from logicxkit (https://github.com/phierceweb/logicxkit, Apache-2.0), modified.
// Source: src/logicxkit/logic/services/arrange/{reorder,tracklist,stacks,selection,addtrack,addtrack_pattern,stack_create}.py, regions/regions.py, stream/{registry,recbuild,sequence}.py at 6713ad3.
import Foundation

/// #1906 phase 3: the arrange track list of a closed project, and moving a row in it.
///
/// The track list is `karT` records in runs split by zero-size `karT` markers. A row: +0 flags
/// (0x10000 on the selected row of an instrument, aux or Sub track), +8 the object id, +14 the
/// nesting depth, +24 the row UUID, +40 bit 0x80 expanded and 0x20 selected, +43 bit 0x40 the
/// selection mark, +51 the row type. A row's header key is its display position. The arrange
/// list is the first multi-row run whose objects all sit in a longer run (the mixer-order list),
/// else the longest run. Its last row is the Output track that closes it.
///
/// A move within one parent is what Logic's own drag writes (logicxkit `reorder.py`, re-saved by
/// Logic 13.0 as written, `reorder-ours-resave-13-0-logic`): the rows spliced (a stack header
/// with every row it holds), the run's keys renumbered, every region placement's row number
/// (song container `qSvE`, 80-byte entries: object at +16, 1-based row at +20) synced, and the
/// moved track selected in the rows, the Environment objects (+80) and the `gnoS` registry
/// (+94 object, +210/+214 and +910/+914 the row number).
///
/// Adding, duplicating and stacking tracks are refused: see `createTrack`.
extension LogicProjectData {
    enum Rows {
        static let tag = "karT", keyAt = 18
        static let flagAt = 0, objectAt = 8, depthAt = 14, expandedAt = 40, markAt = 43, typeAt = 51
        static let selectedBit: UInt8 = 0x20, selectedMark: UInt8 = 0x40, selectedFlag = 0x10000
        static let minPayload = 52
        /// The channel kinds whose selected row takes `selectedFlag`.
        static let flaggedKinds = ["Inst ", "Aux ", "Sub "]
        static let objectKindAt = 154, objectSelectedAt = 80
        static let maxStackLevels = 2
    }

    enum SongEntries {
        static let entry = 80, tail = 16, line = 16, objectAt = 16, rowAt = 20
        static let markerKindAt = 7, markerKind: UInt8 = 0xAA, extends: UInt8 = 0x80
    }

    enum Registry {
        static let tag = "gnoS", objectAt = 94, rowAt = 210, row2At = 214, openedRowAt = 910, openedRow2At = 914
    }

    enum TrackKind: String, Equatable {
        case audio, softwareInstrument
        var prefix: String { self == .audio ? "Audio " : "Inst " }
    }

    struct ArrangeRow: Equatable {
        let key: Int
        let objectID: Int
        let depth: Int
        let name: String?
        let label: String?
        let grouping: Bool
    }

    struct TrackStack: Equatable {
        let objectID: Int
        let key: Int
        let depth: Int
        let summing: Bool
        /// The header keys of the rows directly under it, a nested header included.
        var members: [Int]
    }

    // MARK: - Reading

    /// The object id a row points at; -1 for a row too short to hold one.
    func rowObject(_ r: Record) -> Int {
        r.payloadSize >= Rows.objectAt + 4 ? Self.u32(bytes, r.payload + Rows.objectAt) : -1
    }

    /// Record indices of every `karT` run, split on the zero-size markers.
    func trackRuns() -> [[Int]] {
        var runs: [[Int]] = [], current: [Int] = []
        for (i, r) in records.enumerated() where r.tag == Rows.tag {
            if r.payloadSize == 0 {
                if !current.isEmpty { runs.append(current); current = [] }
            } else {
                current.append(i)
            }
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    /// The arrange list's record indices.
    func arrangeRun() throws -> [Int] {
        let runs = trackRuns()
        guard let longest = runs.max(by: { $0.count < $1.count }) else {
            throw Failure.outOfRange("the project has no track list")
        }
        let objects = runs.map { run in Set(run.map { rowObject(records[$0]) }) }
        var found = longest
        for (k, run) in runs.enumerated() where run.count > 1 {
            if objects.indices.contains(where: { $0 != k && objects[k].isStrictSubset(of: objects[$0]) }) {
                found = run
                break
            }
        }
        guard found.allSatisfy({ records[$0].payloadSize >= Rows.minPayload }) else {
            throw Failure.outOfRange("the arrange list holds a row shorter than Logic writes; open and save the project in Logic first")
        }
        return found
    }

    /// The arrange list in display order, each row with its object's name and bound channel.
    func arrangeRows(_ run: [Int]) -> [ArrangeRow] {
        var objects: [Int: TrackObject] = [:]
        for o in trackObjects() { objects[o.objectID] = o }
        var labelByUUID: [[UInt8]: String] = [:]
        for c in routedChannels() where c.own.contains(where: { $0 != 0 }) { labelByUUID[c.own] = c.label }
        return run.map { i in
            let r = records[i], id = rowObject(r), o = objects[id]
            return ArrangeRow(
                key: r.key, objectID: id, depth: Int(bytes[r.payload + Rows.depthAt]),
                name: o?.name, label: o.flatMap { labelByUUID[$0.uuid] },
                grouping: o.map { bytes[$0.record.payload + Rows.objectKindAt] == 0 } ?? false)
        }
    }

    /// The stacks in the arrange list: a grouping object bound to a `Sub` strip (folder), or a row
    /// bound to an `Aux` strip with a deeper row after it (summing). A header at depth d holds the
    /// rows after it at depth d+1.
    static func trackStacks(_ rows: [ArrangeRow]) -> [TrackStack] {
        var stacks: [TrackStack] = [], open: [Int] = []
        for (i, row) in rows.enumerated() {
            if open.count > row.depth { open.removeSubrange(row.depth...) }
            let label = row.label ?? ""
            let deeperNext = i + 1 < rows.count && rows[i + 1].depth > row.depth
            let summing = label.hasPrefix("Aux ") && deeperNext
            let folder = row.grouping && label.hasPrefix("Sub ")
            if summing || folder {
                let nested = !open.isEmpty && row.depth == open.count
                if nested, let p = open.last { stacks[p].members.append(row.key) }
                stacks.append(TrackStack(objectID: row.objectID, key: row.key, depth: row.depth, summing: summing, members: []))
                if row.depth == open.count { open.append(stacks.count - 1) }
            } else if let p = open.last, row.depth == open.count, let name = row.name, !name.isEmpty {
                stacks[p].members.append(row.key)
            }
        }
        return stacks
    }

    /// The index after the last row a header at `start` holds: every following row deeper than it.
    static func spanEnd(_ depths: [Int], _ start: Int) -> Int {
        var end = start + 1
        while end < depths.count, depths[end] > depths[start] { end += 1 }
        return end
    }

    /// The arrange row of the track bound to channel `label`.
    private func arrangeRow(_ label: String, in rows: [ArrangeRow]) throws -> ArrangeRow {
        let id = try trackObject(forChannel: label).objectID
        guard let row = rows.first(where: { $0.objectID == id }) else {
            throw Failure.outOfRange("\(label)'s track has no row in the arrange list")
        }
        return row
    }

    // MARK: - Reorder

    /// Moves the track bound to channel `label` (a stack header with every row it holds) to just
    /// before the row of the track bound to `target`, under the same parent.
    mutating func moveTrack(_ label: String, before target: String) throws {
        try moveTrack(label, beside: target, before: true)
    }

    /// Moves the track bound to channel `label` to just after the row of `target` (after every row
    /// `target` holds when it is a stack header), under the same parent.
    mutating func moveTrack(_ label: String, after target: String) throws {
        try moveTrack(label, beside: target, before: false)
    }

    private mutating func moveTrack(_ label: String, beside target: String, before: Bool) throws {
        let run = try arrangeRun()
        let rows = arrangeRows(run)
        let source = try arrangeRow(label, in: rows), anchor = try arrangeRow(target, in: rows)
        guard source.objectID != anchor.objectID else { throw Failure.outOfRange("a track cannot move beside itself") }
        guard let last = rows.last, source.objectID != last.objectID, before || anchor.objectID != last.objectID else {
            throw Failure.outOfRange("the arrange list's last row (\(rows.last?.name ?? "Output")) closes the list; it does not move and nothing goes after it")
        }
        let stacks = Self.trackStacks(rows)
        let headers = Set(stacks.map(\.objectID))
        var parent: [Int: Int] = [:]
        for s in stacks { for k in s.members { parent[k] = s.objectID } }
        guard parent[source.key] == parent[anchor.key] else {
            throw Failure.outOfRange("\(label) and \(target) sit under different parents; moving a track into or out of a stack is not supported offline")
        }

        var raws = run.map { Array(bytes[records[$0].start..<records[$0].end]) }
        var order = run.map { rowObject(records[$0]) }
        func block(_ id: Int, _ order: [Int], _ raws: [[UInt8]]) -> Range<Int>? {
            guard let start = order.firstIndex(of: id) else { return nil }
            guard headers.contains(id) else { return start..<(start + 1) }
            let depths = raws.map { Int($0[Self.recordHeader + Rows.depthAt]) }
            return start..<Self.spanEnd(depths, start)
        }
        guard let moved = block(source.objectID, order, raws) else { throw Failure.outOfRange("\(label) has no arrange row") }
        let movingRows = Array(raws[moved]), movingIDs = Array(order[moved])
        raws.removeSubrange(moved)
        order.removeSubrange(moved)
        guard let beside = block(anchor.objectID, order, raws) else {
            throw Failure.outOfRange("\(target) sits inside the stack being moved")
        }
        let at = before ? beside.lowerBound : beside.upperBound
        raws.insert(contentsOf: movingRows, at: at)
        order.insert(contentsOf: movingIDs, at: at)
        for k in raws.indices {
            raws[k][Rows.keyAt] = UInt8(k & 0xFF)
            raws[k][Rows.keyAt + 1] = UInt8((k >> 8) & 0xFF)
        }

        var replace: [Int: [UInt8]] = [:]
        for (k, i) in run.enumerated() { replace[i] = raws[k] }
        var out = Array(bytes[0..<Self.bodyStart])
        out.reserveCapacity(bytes.count)
        for (i, r) in records.enumerated() {
            if let row = replace[i] { out += row } else { out += bytes[r.start..<r.end] }
        }
        Self.put32(&out, 0x10, out.count - Self.bodyStart)
        var next = try LogicProjectData(bytes: out)
        try next.syncRegionTracks()
        // A dragged header keeps the selection it had (Logic's save).
        if !headers.contains(source.objectID) {
            try next.selectTrack(source.objectID, flagged: Rows.flaggedKinds.contains { label.hasPrefix($0) })
        }
        self = next
    }

    // MARK: - What follows the rows

    /// Offsets (absolute) of the region entries in a song container's events: an entry is 80
    /// bytes; 16-byte lines marked at byte 7 after it belong to it, a flex marker block (0xAA there)
    /// is 80 bytes and no entry.
    func songEntryOffsets(_ events: Record) -> [Int] {
        var out: [Int] = []
        let base = events.payload, end = events.payloadSize - SongEntries.tail
        var off = 0
        while off + SongEntries.entry <= end {
            let start = off
            off += SongEntries.entry
            while off + SongEntries.line <= end, bytes[base + off + SongEntries.markerKindAt] & SongEntries.extends != 0 {
                if bytes[base + off + SongEntries.markerKindAt] == SongEntries.markerKind, off + SongEntries.entry <= end {
                    off += SongEntries.entry
                } else {
                    off += SongEntries.line
                }
            }
            out.append(base + start)
        }
        return out
    }

    /// Every region placement renumbered to the 1-based row its track sits on now (the object's
    /// first row). Lengths do not change.
    mutating func syncRegionTracks() throws {
        let run = try arrangeRun()
        guard let first = run.first else { return }
        var open: Int?, songEnd: Int?
        for (i, r) in records.enumerated() {
            if r.tag == "qeSM" {
                open = i
            } else if r.tag == "qSvE", let s = open {
                if s < first, first < i { songEnd = i; break }
                open = nil
            }
        }
        guard let songEnd else { return }
        var rowOf: [Int: Int] = [:]
        for (k, i) in run.enumerated() {
            let id = rowObject(records[i])
            if rowOf[id] == nil { rowOf[id] = k + 1 }
        }
        for off in songEntryOffsets(records[songEnd]) {
            if let row = rowOf[Self.u16(bytes, off + SongEntries.objectAt)] {
                Self.put16(&bytes, off + SongEntries.rowAt, row)
            }
        }
    }

    /// Selects track object `id` everywhere Logic records it: its row (and no other), the
    /// Environment objects' +80, the registry's object and row number. `flagged`: the track's
    /// channel is an instrument, aux or Sub strip.
    mutating func selectTrack(_ id: Int, flagged: Bool) throws {
        let run = try arrangeRun()
        guard let pos = run.firstIndex(where: { rowObject(records[$0]) == id }) else {
            throw Failure.outOfRange("track object \(id) is not in the arrange list")
        }
        for i in run {
            let p = records[i].payload, selected = rowObject(records[i]) == id
            var flag = Self.u32(bytes, p + Rows.flagAt) & ~Rows.selectedFlag
            if selected && flagged { flag |= Rows.selectedFlag }
            Self.put32(&bytes, p + Rows.flagAt, flag)
            if selected { bytes[p + Rows.expandedAt] |= Rows.selectedBit } else { bytes[p + Rows.expandedAt] &= ~Rows.selectedBit }
            bytes[p + Rows.markAt] = (bytes[p + Rows.markAt] & ~Rows.selectedMark) | (selected ? Rows.selectedMark : 0)
        }
        for r in records where r.tag == Env.tag {
            guard let types = Env.channelTypes[recordClass(r)], r.payloadSize > Env.nameAt + 2 + Env.uuidLength,
                  types.contains(Self.u32(bytes, r.payload) & 0xFFFF) else { continue }
            bytes[r.payload + Rows.objectSelectedAt] = Self.u32(bytes, r.payload + Env.objectIDAt) == id ? 1 : 0
        }
        for r in records where r.tag == Registry.tag && r.payloadSize >= Registry.row2At + 4 {
            Self.put32(&bytes, r.payload + Registry.objectAt, id)
            Self.put16(&bytes, r.payload + Registry.rowAt, pos + 1)
            Self.put32(&bytes, r.payload + Registry.row2At, pos + 1)
            if r.payloadSize >= Registry.openedRow2At + 4 {
                Self.put16(&bytes, r.payload + Registry.openedRowAt, pos + 1)
                Self.put32(&bytes, r.payload + Registry.openedRow2At, pos + 1)
            }
        }
    }

    static func put16(_ b: inout [UInt8], _ at: Int, _ v: Int) {
        b[at] = UInt8(v & 0xFF)
        b[at + 1] = UInt8((v >> 8) & 0xFF)
    }

    // MARK: - Add, duplicate, stack (refused)

    /// What a track add or a folder stack writes besides its rows, none of it ported yet: the
    /// sequence triple and index-table entry with every later index moved (`sequence.plan_sequence`),
    /// the `gnoS` registry entries (`registry.register_object`), the channel (a free stub bound or
    /// a channel record inserted with every later owner and bound object shifted, the count record
    /// bumped: `channel_alloc`, `channel_stubs`), the channels' key flags and shown-slot word, the
    /// route words and the song container's row count.
    static let trackAddUnported = "the sequence triple and index table, the gnoS registry entries, the channel allocation (stub binding or an inserted channel shifting every later owner), key flags, shown slots and the song row count are not ported to this editor yet"

    /// Adds a `kind` track named `name` after the track of channel `anchor`, cloned from a track of
    /// the same kind Logic wrote. Refused: the anchor, the name and a Logic-written pattern are
    /// checked, then the add is refused because its other writes are not ported (`trackAddUnported`).
    mutating func createTrack(_ kind: TrackKind, after anchor: String, name: String) throws {
        _ = try Self.trackNameBytes(name)
        let rows = arrangeRows(try arrangeRun())
        let row = try arrangeRow(anchor, in: rows)
        guard row.objectID != rows.last?.objectID else {
            throw Failure.outOfRange("the arrange list's last row closes the list; nothing goes after it")
        }
        try requirePattern(kind)
        throw Failure.outOfRange("creating a track is not supported offline: \(Self.trackAddUnported)")
    }

    /// The highest-id track object of `kind` bound to an in-use channel: what an add clones.
    func trackPattern(_ kind: TrackKind) -> TrackObject? {
        let inUse = routedChannels().filter { $0.inUse && $0.label.hasPrefix(kind.prefix) && $0.own.contains(where: { $0 != 0 }) }
        let owns = Set(inUse.map(\.own))
        return trackObjects().filter { owns.contains($0.uuid) }.max { $0.objectID < $1.objectID }
    }

    private func requirePattern(_ kind: TrackKind) throws {
        guard trackPattern(kind) != nil else {
            throw Failure.outOfRange("the project has no \(kind == .audio ? "audio" : "software instrument") track Logic wrote to clone; tracks are never synthesized, so add one in Logic first")
        }
    }

    /// Duplicates the track of channel `label`. Refused: logicxkit measured no duplicate, and a copy
    /// of a track is not what Logic's New Track writes (that clones the shape only).
    mutating func duplicateTrack(_ label: String) throws {
        let run = try arrangeRun()
        _ = try arrangeRow(label, in: arrangeRows(run))
        throw Failure.outOfRange("duplicating a track is not supported offline: no Logic save measures what Duplicate Track writes (its regions, plug-in state and automation copied), and \(Self.trackAddUnported)")
    }

    /// Makes a folder stack `name` of the tracks of channels `members`, all at the top level or all
    /// direct members of one stack. Refused after the members are checked: a summing stack also
    /// takes a bus, an aux and every member's output, and either kind writes what a track add does.
    mutating func createTrackStack(name: String, members: [String], summing: Bool = false) throws {
        _ = try Self.trackNameBytes(name)
        guard !members.isEmpty else { throw Failure.outOfRange("a stack needs at least one member") }
        let run = try arrangeRun()
        let rows = arrangeRows(run)
        let picked = try members.map { try arrangeRow($0, in: rows) }
        guard !picked.contains(where: { $0.objectID == rows.last?.objectID }) else {
            throw Failure.outOfRange("the arrange list's last row closes the list and goes in no stack")
        }
        let stacks = Self.trackStacks(rows)
        var holder: [Int: Int] = [:]
        for s in stacks { for k in s.members { holder[k] = s.objectID } }
        let places = Set(picked.map { "\($0.depth):\(holder[$0.key].map(String.init) ?? "top")" })
        guard places.count == 1, let one = picked.first else {
            throw Failure.outOfRange("the members sit in more than one stack or level; a stack is made at the top level or from direct members of one stack")
        }
        let inside = holder[one.key]
        if one.depth > 0 && inside == nil { throw Failure.outOfRange("the members sit under a row that is not read as a stack") }
        // Logic nests stacks two deep and offers no third level.
        let byKey = Dictionary(stacks.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        func levels(_ keys: [Int]) -> Int {
            keys.compactMap { byKey[$0] }.map { 1 + levels($0.members) }.max() ?? 0
        }
        var around = 0
        var at = inside.flatMap { id in stacks.first { $0.objectID == id }?.key }
        while let k = at {
            around += 1
            at = holder[k].flatMap { id in stacks.first { $0.objectID == id }?.key }
        }
        guard around + 1 + levels(picked.map(\.key)) <= Rows.maxStackLevels else {
            throw Failure.outOfRange("Logic nests stacks two deep and makes no third level")
        }
        if summing {
            throw Failure.outOfRange("a summing stack is not supported offline: it also takes a free bus and an aux and replaces every member's output, and \(Self.trackAddUnported)")
        }
        throw Failure.outOfRange("creating a track stack is not supported offline: its Sub strip, header object and \(Self.trackAddUnported)")
    }
}
