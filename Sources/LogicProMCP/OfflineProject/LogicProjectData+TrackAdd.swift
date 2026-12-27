// Ported from logicxkit (https://github.com/phierceweb/logicxkit, Apache-2.0), modified.
// Source: src/logicxkit/logic/services/arrange/{addtrack,addtrack_pattern,environment,tracklist,stack_ids,stack_create,stack_pattern,selection}.py, mixer/{channel_alloc,channel_stubs,route_words}.py, stream/{sequence,registry,recbuild,table_index}.py, regions/regions.py, data/logic/{stack-folder,inst-track}-12.3.1.json at 6713ad3.
import Foundation

/// #1906 phase 3: adding tracks and folder stacks to a closed Logic 13.0 project the way Logic does
/// (logicxkit `add_track` and `create_stack`, each re-saved by Logic 13.0 as written:
/// `add-track-ours-resave-13-0-logic`, `add-track-instrument-ours-resave-13-0-logic`,
/// `stack-create-ours-resave-13-0-logic`).
///
/// Every new record is a clone of one Logic wrote, in this project or packaged below:
///
/// * the `ivnE` object: the highest-id track of the kind's (or a given one's, for a duplicate), new
///   id (next multiple of 4 past every object and row id), name, stamp minted from the pattern's,
///   parent cleared, selected, bound channel index, fresh UUID; an audio track takes colour 16 and
///   icon 0x1223; appended after the last `ivnE`
/// * the arrange row: the pattern's row (base flags, fresh UUID, expanded, type 0x07 audio or 0x85
///   instrument) after a top-level anchor (after everything it holds when it is a stack header)
/// * the mixer-order row: the last row of the kind on a lower strip, cloned with `+2 |= 0x14`
/// * the sequence triple and index-table entry, cloned from the pattern's (`plan_sequence`)
/// * the `gnoS` object and slot entries and the list stamps (`register_object`)
/// * the channel: an audio track binds the lowest free `Audio` strip a track has used (in-use
///   flags, mono width, own UUID, Input 1, Output 1-2 when unrouted); an instrument track gets a
///   channel cloned from the pattern's right after it, with Logic's default instrument slot records,
///   every later channel record's owner and `Inst` number moved up, every object bound above it
///   re-indexed and every object stamped above the pattern's moved up 66, the count record bumped
///
/// then the key flags and shown slots (instrument), the song row count, the region rows, the
/// selection, the route words and the index-table places synced. An audio add onto a stub adds no
/// keyed record and keeps the strip's size, so logicxkit's key-flag and shown-slot syncs are no-ops
/// there and are not repeated.
///
/// With no used stub free, an audio track gets Logic's fresh channel at the first unused stub's
/// place (`fresh_audio_owner`), shifting later channels as an instrument add does.
///
/// Not ported (refused): stereo or other inputs,
/// an aux track, placing a track inside a stack (and a summing stack's bus) and a summing stack (each
/// inserts a channel or takes paths not measured here).
extension LogicProjectData {
    enum TrackAdd {
        static let objectTypeByFormat: [Int: Int] = [2513: 1800, 2514: 1312]
        static let secondTypeAt = 114, parentAt = 38, iconAt = 148, stampAt = 82, stampStepAt = 86
        static let freshStep = 0x42, defaultIcon = 0x1223, defaultColour: UInt8 = 16, idStep = 4
        static let instrumentRowType: UInt8 = 0x85, stampShift = 66, countInstAt = 34, numberAt = 6, instNumber2At = 128
        static let labelLength = 16, keyAt = 18, slotIndexAt = 6, instSlotClose = 4
        static let instFresh: [(Int, UInt8)] = [(78, 243), (81, 0), (86, 0), (92, 0), (123, 1), (188, 0)]
        /// Logic Pro 12.3.1's Inst 1 slot records on a blank project (logicxkit
        /// `data/logic/inst-track-12.3.1.json`, public corpus `arrangement-section-1-selected-logic`
        /// -> `tracks-instrument-logic`): the default instrument slot and its keyed archive,
        /// Logic-written bytes; owner, key and id re-stamped on use.
        static let instrumentRecords = [
            "5543754105000e000000240000000a000000020000000200000002009002000000000000a801000001000000000035120000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000100010100000000000000000000000000000000000000000000000000000000000000fe1400014155417564696f46696c65006c7070616e6775616c7066610000a50100000008d0010000000000000000000000003436696104003c3f786d6c2076657273696f6e3d22312e302220656e636f64696e673d225554462d38223f3e0a3c21444f435459504520706c697374205055424c494320222d2f2f4170706c652f2f44544420504c49535420312e302f2f454e222022687474703a2f2f7777772e6170706c652e636f6d2f445444732f50726f70657274794c6973742d312e302e647464223e0a3c706c6973742076657273696f6e3d22312e30223e0a3c646963743e0a093c6b65793e646174613c2f6b65793e0a093c646174613e0a093c2f646174613e0a093c6b65793e6d616e7566616374757265723c2f6b65793e0a093c696e74656765723e313633343735383736343c2f696e74656765723e0a093c6b65793e6e616d653c2f6b65793e0a093c737472696e673e556e7469746c65643c2f737472696e673e0a093c6b65793e737562747970653c2f6b65793e0a093c696e74656765723e313633343130333430343c2f696e74656765723e0a093c6b65793e747970653c2f6b65793e0a093c696e74656765723e313633353038343134323c2f696e74656765723e0a093c6b65793e76657273696f6e3c2f6b65793e0a093c696e74656765723e303c2f696e74656765723e0a3c2f646963743e0a3c2f706c6973743e0a00e4faf63eaf4811f19296edaf0ffcf60d00000000",
            "5543754105000e000000240000000a000000080000000200000002005c01000000000000400000000700020000003512000000003801000062706c6973743030d4010203040506070a582476657273696f6e592461726368697665725424746f7058246f626a6563747312000186a05f100f4e534b657965644172636869766572d108095a64696374696f6e6172798001a50b0c15161755246e756c6cd30d0e0f101214574e532e6b6579735a4e532e6f626a656374735624636c617373a1118002a113800380045f1014636f6e74656e745461674c61796f75744e616d65594175746f6d61746963d218191a1b5a24636c6173736e616d655824636c61737365735f10134e534d757461626c6544696374696f6e617279a31a1c1d5c4e5344696374696f6e617279584e534f626a65637408111a24293237494c57595f656c747f86888a8c8e90a7b1b6c1cae0e4f10000000000000101000000000000001e000000000000000000000000000000fae4fb02aaaf4811f1b040a1de6f5b64ca",
        ]
        static let audioRowType: UInt8 = 0x07, expandedBit: UInt8 = 0x80, rowUUIDAt = 24, contentFlag: UInt8 = 0x14
        static let inUseAt = 24, stackIndexAt = 110, width: [(Int, UInt8)] = [(78, 211), (86, 0), (123, 1)]
        static let shapedStub = 240, bareStub = 201, countAudioAt = 28, projectWords = [28, 30, 34, 36, 38, 42]
        /// Logic Pro 12.3.1's fresh audio channel on a blank project (logicxkit
        /// `data/logic/audio-channel-12.3.1.json`): Logic-written bytes, re-stamped on use.
        static let audioChannelHeader = "4f43754107000e0000002400000001000000ffffffff020000000200c900000000000000"
        static let audioChannelPayload = "f8000000400001000000351200000000f80000000000010001010000020002000200000000000000000000000000000000000000000000000000000020417564696f20320000000000000000abf7d3cf00000000005a0000004000000000000000000000000000000000000000000000001000000000005a06007f0100000000000000000000000000000000000000000000000000000000ff38c48bfaae6711f18756533212b77e3cee00000000008000800c000000000000ee000000000080008001000000000000"
        // sequence.py
        static let seqIDAt = 8, seqKindAt = 39, trackKind: UInt8 = 9, seqObjectAt = 234, seqIndexAt = 242, seqFreshAt = 300, seqFresh = 382
        static let groupKindAt = 6, groupKind: UInt8 = 0x11, slotAt = 10, ownerAt = 14, eventLength = 16
        static let entry = 80, entryIDAt = 16, entryIndexAt = 20, entrySlotAt = 32, firstSlot = 20, slotStep = 4, maxSeqID = 512
        // registry.py
        static let objectType = 0x14, slotType = 0x17, uuidStride = 24, timeStride = 16, maxEntryID = 4096
        static let listIDs = [4, 8]
        // regions.py
        static let rowCountFromEnd = 269, rowUnit = 60
    }

    struct Triple {
        let start: Int, marker: Int?, end: Int, slot: Int, seqID: Int
    }

    struct SequencePlan {
        let index: Int, slot: Int, insertAfter: Int, new: [[UInt8]], tableAt: Int, table: [UInt8]
        let decremented: [Int: Int]
    }

    // MARK: - Reading

    func raw(_ i: Int) -> [UInt8] { Array(bytes[records[i].start..<records[i].end]) }

    /// The object id of a channel-type `ivnE` record (environment `object_id_of`).
    func channelObjectID(_ r: Record) -> Int? {
        guard r.tag == Env.tag, let types = Env.channelTypes[recordClass(r)],
              r.payloadSize > Env.nameAt + 2 + Env.uuidLength,
              types.contains(Self.u32(bytes, r.payload) & 0xFFFF) else { return nil }
        return Self.u32(bytes, r.payload + Env.objectIDAt)
    }

    /// object id -> owner of the channel whose own UUID the object carries (`bound_channels`).
    func boundOwners(_ chans: [RoutedChannel]) -> [Int: Int] {
        var byUUID: [[UInt8]: Int] = [:]
        for o in trackObjects() where o.uuid.contains(where: { $0 != 0 }) { byUUID[o.uuid] = o.objectID }
        var out: [Int: Int] = [:]
        for c in chans { if let id = byUUID[c.own] { out[id] = c.owner } }
        return out
    }

    func sequenceTriples() -> [Triple] {
        var out: [Triple] = [], start: Int?
        for (i, r) in records.enumerated() {
            if r.tag == "qeSM" {
                start = i
            } else if r.tag == "qSvE", let s = start {
                let marker = s + 1 < i && records[s + 1].tag == Rows.tag && records[s + 1].payloadSize == 0 ? s + 1 : nil
                out.append(Triple(start: s, marker: marker, end: i, slot: Self.u16(bytes, records[s].start + TrackAdd.slotAt),
                                  seqID: Self.u32(bytes, records[s].payload + TrackAdd.seqIDAt)))
                start = nil
            }
        }
        return out
    }

    // Slot numbers are local to the record group. Logic can save a 0x0e
    // sequence and a track sequence (0x17) with the same slot.
    func indexedSequences(_ triples: [Triple], table: Record) -> [Triple] {
        let group = Self.u32(bytes, table.start + TrackAdd.groupKindAt)
        return triples.filter { Self.u32(bytes, records[$0.start].start + TrackAdd.groupKindAt) == group }
    }

    /// `(offset, object id, index, slot)` per 80-byte entry, the tail excluded.
    static func tableEntries(_ t: [UInt8]) -> [(at: Int, id: Int, index: Int, slot: Int)] {
        (0..<(t.count / TrackAdd.entry)).map { k in
            let at = TrackAdd.entry * k
            return (at, u32(t, at + TrackAdd.entryIDAt), Int(t[at + TrackAdd.entryIndexAt]), u16(t, at + TrackAdd.entrySlotAt))
        }
    }

    /// Record index of the index table: the `qSvE` whose entries name the most distinct channel
    /// objects with a real slot word, less repeated ids; the shorter on a tie, the first after that.
    func indexTable() throws -> Int {
        let ids = Set(records.compactMap { channelObjectID($0) })
        var best: (score: Int, length: Int, at: Int)?
        for (i, r) in records.enumerated() where r.tag == "qSvE" && r.payloadSize >= TrackAdd.entry + 16 {
            let p = Array(bytes[r.payload..<r.end])
            var score = -1
            if [0, 16].contains(p.count % TrackAdd.entry) {
                let e = Self.tableEntries(p)
                let named = Set(e.filter { ids.contains($0.id) && $0.slot > 0 && $0.slot < 0x8000 && $0.slot % TrackAdd.slotStep == 0 }.map(\.id))
                score = named.count - (e.count - Set(e.map(\.id)).count)
            }
            if best == nil || score > best!.score || (score == best!.score && -(r.end - r.start) > best!.length) {
                best = (score, -(r.end - r.start), i)
            }
        }
        guard let best else { throw Failure.outOfRange("the project has no sequence index table") }
        return best.at
    }

    private static func entry(_ t: [UInt8], _ id: Int) -> (index: Int, slot: Int, raw: [UInt8])? {
        tableEntries(t).first { $0.id == id }.map { ($0.index, $0.slot, Array(t[$0.at..<($0.at + TrackAdd.entry)])) }
    }

    /// Logic stores a byte count and an even-padded title before a 279-byte tail.
    /// Region automation only reads the object. Index entries also need a known
    /// layout for the kind, index and fresh word. An unnamed 345-byte header
    /// reserves the same space as a 12-byte title.
    static func sequenceObjectOffset(size: Int, nameLength: Int, indexEntry: Bool) -> Int? {
        let padded = nameLength + (nameLength & 1)
        let end = Regions.nameAt + 2 + padded
        switch (size, padded) {
        case (345, 0): return TrackAdd.seqObjectAt
        case (345, 12), (345, 16), (320, 12): break
        default:
            if indexEntry && size - end != 279 { return nil }
        }
        let offset = end + AutomationFormat.objectAfterName
        return offset + 4 <= size ? offset : nil
    }

    func sequenceShift(_ q: Record) throws -> Int {
        guard q.tag == "qeSM", q.payloadSize >= Regions.nameAt + 2 else {
            throw Failure.outOfRange("invalid sequence header")
        }
        let length = Self.u16(bytes, q.payload + Regions.nameAt)
        guard let offset = Self.sequenceObjectOffset(size: q.payloadSize, nameLength: length, indexEntry: true) else {
            throw Failure.outOfRange("unknown sequence layout for index-table entry")
        }
        return offset - TrackAdd.seqObjectAt
    }

    /// Whether `id`'s table entry leads to a track triple carrying `id` (`_sound_entry`).
    func soundEntry(_ t: [UInt8], _ seqs: [Triple], _ id: Int) throws -> Bool {
        guard let e = Self.entry(t, id), let tr = seqs.first(where: { $0.slot == e.slot }) else { return false }
        let q = records[tr.start]
        guard bytes[q.start + TrackAdd.groupKindAt] != TrackAdd.groupKind else { return false }
        let shift = try sequenceShift(q)
        return Self.u16(bytes, q.payload + TrackAdd.seqObjectAt + shift) == id
    }

    // MARK: - Sequence (sequence.plan_sequence, the fresh-object case)

    func planSequence(like: Int, objectID: Int, reuse: Bool = false, freshWord: Int = TrackAdd.seqFresh, kindByte: UInt8? = nil) throws -> SequencePlan {
        let all = sequenceTriples(), tableAt = try indexTable()
        let seqs = indexedSequences(all, table: records[tableAt])
        var table = Array(bytes[records[tableAt].payload..<records[tableAt].end])
        guard let found = Self.entry(table, like) else { throw Failure.outOfRange("object \(like) has no index-table entry") }
        guard let ref = seqs.first(where: { $0.slot == found.slot }) else {
            throw Failure.outOfRange("object \(like)'s sequence triple (slot \(found.slot)) is missing")
        }
        if reuse { return try planReuse(seqs, tableAt: tableAt, table: table, objectID: objectID, index: found.index + 1) }
        guard !Self.tableEntries(table).contains(where: { $0.index == 255 }) else {
            throw Failure.outOfRange("an occupied index-table place is 255; the next place does not fit the entry's byte")
        }
        let index = found.index + 1
        let used = Set(Self.tableEntries(table).map(\.slot)).union(all.map(\.slot))
        var slot = TrackAdd.firstSlot
        while used.contains(slot) { slot += TrackAdd.slotStep }
        let ids = Set(all.map(\.seqID))
        guard let seqID = (1..<TrackAdd.maxSeqID).first(where: { !ids.contains($0) }) else {
            throw Failure.outOfRange("no free sequence id")
        }

        let base = Self.recordHeader + (try sequenceShift(records[ref.start]))
        var qesm = raw(ref.start)
        Self.put16(&qesm, TrackAdd.slotAt, slot)
        Self.put32(&qesm, Self.recordHeader + TrackAdd.seqIDAt, seqID)
        Self.put16(&qesm, base + TrackAdd.seqObjectAt, objectID)
        Self.put16(&qesm, base + TrackAdd.seqIndexAt, -index)
        if qesm.count >= base + TrackAdd.seqFreshAt + 4 {
            Self.put32(&qesm, base + TrackAdd.seqFreshAt, freshWord)
        }
        if let kindByte { qesm[base + TrackAdd.seqKindAt] = kindByte }
        guard let markerSource = ref.marker ?? seqs.first(where: { $0.marker != nil })?.marker else {
            throw Failure.outOfRange("no sequence marker to clone")
        }
        var marker = raw(markerSource)
        Self.put16(&marker, TrackAdd.slotAt, slot)
        let end = raw(ref.end)
        guard end.count >= Self.recordHeader + TrackAdd.eventLength else {
            throw Failure.outOfRange("object \(like)'s sequence end record is shorter than one event")
        }
        var qsve = Array(end[..<Self.recordHeader]) + Array(end[(end.count - TrackAdd.eventLength)...])
        Self.put32(&qsve, 28, TrackAdd.eventLength)
        Self.put16(&qsve, TrackAdd.ownerAt, seqID)
        Self.put16(&qsve, TrackAdd.slotAt, slot)

        var bumped: [Int] = []
        for e in Self.tableEntries(table) where index <= e.index {
            table[e.at + TrackAdd.entryIndexAt] += 1
            bumped.append(e.slot)
        }
        var newEntry = found.raw
        Self.put32(&newEntry, TrackAdd.entryIDAt, objectID)
        newEntry[TrackAdd.entryIndexAt] = UInt8(index)
        Self.put16(&newEntry, TrackAdd.entrySlotAt, slot)
        table.insert(contentsOf: newEntry, at: (table.count / TrackAdd.entry) * TrackAdd.entry)

        var decremented: [Int: Int] = [:]
        for s in bumped {
            if let t = seqs.first(where: { $0.slot == s }) {
                let q = records[t.start], shift = try sequenceShift(q)
                decremented[t.start] = Self.s16(bytes, q.payload + TrackAdd.seqIndexAt + shift) - 1
            }
        }
        let size = records[ref.start].end - records[ref.start].start
        let peers = seqs.filter { records[$0.start].end - records[$0.start].start == size && bytes[records[$0.start].start + TrackAdd.groupKindAt] != TrackAdd.groupKind }
        let insertAfter: Int
        if let after = peers.first(where: { $0.slot > slot }) {
            insertAfter = after.start - 1
        } else {
            insertAfter = peers.last?.end ?? ref.end
        }
        return SequencePlan(index: index, slot: slot, insertAfter: insertAfter, new: [qesm, marker, qsve],
                            tableAt: tableAt, table: table, decremented: decremented)
    }

    /// sequence._plan_reuse: a gone object's id taken again. Its entry and triple are still there
    /// (parked low by Logic's delete or convert); no record is added, the entry moves to its place
    /// after the pattern's, the entries it passes shift the other way, and every shifted triple's
    /// `+242` follows (`stackid-c2-logic`, `stackid-s3-logic`).
    private func planReuse(_ seqs: [Triple], tableAt: Int, table: [UInt8], objectID: Int, index: Int) throws -> SequencePlan {
        var table = table, index = index
        guard let own = Self.entry(table, objectID) else {
            throw Failure.outOfRange("object \(objectID) has no index-table entry to take again")
        }
        guard seqs.contains(where: { $0.slot == own.slot }) else {
            throw Failure.outOfRange("object \(objectID)'s sequence triple (slot \(own.slot)) is missing")
        }
        let old = own.index
        if old < index { index -= 1 }
        var renumbered: [Int: Int] = [:]
        for e in Self.tableEntries(table) {
            let new: Int
            if e.id == objectID { new = index }
            else if old < e.index && e.index <= index { new = e.index - 1 }
            else if index <= e.index && e.index < old { new = e.index + 1 }
            else { continue }
            guard let place = UInt8(exactly: new) else { throw Failure.outOfRange("mixer place exceeds 255") }
            table[e.at + TrackAdd.entryIndexAt] = place
            if let t = seqs.first(where: { $0.slot == e.slot }) {
                renumbered[t.start] = -new
            }
        }
        return SequencePlan(index: index, slot: own.slot, insertAfter: -1, new: [], tableAt: tableAt, table: table, decremented: renumbered)
    }

    /// stack_ids.free_object_id: `(id, reused)`, the lowest gone id when it keeps an index-table
    /// entry and a parked mixer-order row (Logic gives it to the next object it makes), else the
    /// next multiple of four past every object and row id.
    func freeObjectID(_ objectIDs: Set<Int>, run: [Int]) throws -> (id: Int, reused: Bool) {
        var ids = records.filter { $0.tag == Env.tag && $0.payloadSize > Env.nameAt }.map { Self.u32(bytes, $0.payload + Env.objectIDAt) }
        ids += records.filter { $0.tag == Rows.tag && $0.payloadSize >= Rows.objectAt + 4 }.map { rowObject($0) }
        let fresh = ((ids.max() ?? 0) / TrackAdd.idStep + 1) * TrackAdd.idStep
        guard let g = records.first(where: { $0.tag == Registry.tag }), let low = objectIDs.min(),
              let lowest = Self.goneObjectIDs(Array(bytes[g.payload..<g.end]), floor: low).first(where: { !objectIDs.contains($0) })
        else { return (fresh, false) }
        let table = Array(bytes[records[try indexTable()].payload..<records[try indexTable()].end])
        let parked = Set(try flatRun(run).map { rowObject(records[$0]) })
        return Self.entry(table, lowest) != nil && parked.contains(lowest) ? (lowest, true) : (fresh, false)
    }

    /// stack_ids.gone_triple_kind: the kind byte (`qeSM +39`: 9 on a track) of a gone object's kept triple.
    func goneTripleKind(_ id: Int) throws -> UInt8? {
        let record = records[try indexTable()]
        let table = Array(bytes[record.payload..<record.end])
        guard let e = Self.entry(table, id), let t = indexedSequences(sequenceTriples(), table: record).first(where: { $0.slot == e.slot }) else { return nil }
        let shift = try sequenceShift(records[t.start])
        return bytes[records[t.start].payload + TrackAdd.seqKindAt + shift]
    }

    static func s16(_ b: [UInt8], _ at: Int) -> Int { Int(Int16(bitPattern: UInt16(u16(b, at)))) }

    // MARK: - Registry (registry.register_object)

    private static func isEntry(_ g: [UInt8], _ at: Int, _ kind: Int) -> Bool {
        at >= 0 && at + 8 <= g.count && u32(g, at) == kind && u32(g, at + 4) < TrackAdd.maxEntryID
    }

    /// Offsets of the longest chain (two or more) of `kind` entries exactly `stride` apart.
    static func registryRun(_ g: [UInt8], _ kind: Int, _ stride: Int) -> [Int] {
        var best: [Int] = [], s = 0
        while s + stride <= g.count {
            if isEntry(g, s, kind) && !isEntry(g, s - stride, kind) {
                var chain = [s]
                while isEntry(g, chain[chain.count - 1] + stride, kind) { chain.append(chain[chain.count - 1] + stride) }
                if chain.count >= 2 {
                    if chain.count > best.count { best = chain }
                    s = chain[chain.count - 1] + stride
                    continue
                }
            }
            s += 4
        }
        return best
    }

    private static func registryEntries(_ g: [UInt8], _ kind: Int, _ stride: Int) -> [(at: Int, id: Int)] {
        registryRun(g, kind, stride).map { ($0, u32(g, $0 + 4)) }
    }

    private static func registryEntry(_ g: [UInt8], _ kind: Int, _ id: Int, _ stride: Int) -> Int? {
        if let hit = registryEntries(g, kind, stride).first(where: { $0.id == id }) { return hit.at }
        if !registryRun(g, kind, stride).isEmpty { return nil }
        var s = 0
        while s + 8 <= g.count {
            if u32(g, s) == kind && u32(g, s + 4) == id { return s }
            s += 4
        }
        return nil
    }

    static func stampEntry(_ g: inout [UInt8], _ kind: Int, _ id: Int, _ value: [UInt8], _ stride: Int) throws {
        guard let at = registryEntry(g, kind, id, stride) else { return }
        guard at + 8 + value.count <= g.count else {
            throw Failure.outOfRange("gnoS: the entry for \(id) runs past the registry's end")
        }
        g.replaceSubrange((at + 8)..<(at + 8 + value.count), with: value)
    }

    /// The 60-bit v1 timestamp of `uuid` as the 8-byte `gnoS` stamp (recbuild `time_fields`).
    static func timeFields(_ u: [UInt8]) -> [UInt8] {
        let hi = (Int(u[6]) << 8 | Int(u[7])) & 0x0FFF
        return [u[3], u[2], u[1], u[0], u[5], u[4], UInt8(hi & 0xFF), UInt8(hi >> 8)]
    }

    private static func le(_ words: [Int]) -> [UInt8] {
        words.flatMap { w in [0, 8, 16, 24].map { UInt8(truncatingIfNeeded: w >> $0) } }
    }

    private static func slotValue(_ slot: Int, _ uuid: [UInt8], _ stride: Int) -> [UInt8] {
        le([TrackAdd.slotType, slot]) + (stride == TrackAdd.uuidStride ? uuid : timeFields(uuid))
    }

    static func registerObject(_ payload: [UInt8], objectID: Int, top: Int, uuid: [UInt8], slot: Int) throws -> [UInt8] {
        var g = payload
        for (step, value) in [(TrackAdd.uuidStride, uuid), (TrackAdd.timeStride, timeFields(uuid))] {
            if registryEntry(g, TrackAdd.objectType, objectID, step) != nil {
                try stampEntry(&g, TrackAdd.objectType, objectID, value, step)
            } else {
                guard let at = registryEntry(g, TrackAdd.objectType, top, step) else {
                    throw Failure.outOfRange("gnoS: no \(step)-byte registry entry for object \(top)")
                }
                g.insert(contentsOf: le([TrackAdd.objectType, objectID]) + value, at: at + step)
            }
        }
        let slotUUID = freshUUID()
        for step in [TrackAdd.uuidStride, TrackAdd.timeStride] {
            let run = registryEntries(g, TrackAdd.slotType, step)
            if run.contains(where: { $0.id == slot }) {
                try stampEntry(&g, TrackAdd.slotType, slot, Array(slotValue(slot, slotUUID, step)[8...]), step)
            } else {
                guard let last = run.last else { throw Failure.outOfRange("gnoS: no slot-entry run to extend") }
                if slot > last.id {
                    let new = stride(from: last.id + 4, through: slot, by: 4).flatMap { s in
                        slotValue(s, s == slot ? slotUUID : freshUUID(), step)
                    }
                    g.insert(contentsOf: new, at: last.at + step)
                } else {
                    guard let at = run.first(where: { $0.id > slot })?.at else {
                        throw Failure.outOfRange("gnoS: the slot run has no place for slot \(slot)")
                    }
                    g.insert(contentsOf: slotValue(slot, slotUUID, step), at: at)
                }
            }
        }
        for list in TrackAdd.listIDs { try stampEntry(&g, TrackAdd.slotType, list, timeFields(freshUUID()), TrackAdd.timeStride) }
        return g
    }

    /// Object entries from `floor` up whose UUID is zero: ids Logic removed and gives to the next
    /// object it makes (`gone_object_ids`).
    static func goneObjectIDs(_ g: [UInt8], floor: Int) -> [Int] {
        registryEntries(g, TrackAdd.objectType, TrackAdd.uuidStride)
            .filter { $0.id >= floor && !g[($0.at + 8)..<($0.at + 24)].contains { $0 != 0 } }.map(\.id).sorted()
    }

    // MARK: - The add

    /// Adds an audio track named `name` after the track of channel `anchor` (a top-level row). See
    /// the type comment for what is written; `NumberOfTracks` in MetaData.plist is the caller's.
    /// `patternObjectID` names the `ivnE` record the new object is cloned from in place of the
    /// highest-id audio track's (logicxkit `pattern_object`); rows, sequence and channel still
    /// follow the add's own pattern.
    mutating func addTrack(_ kind: TrackKind, after anchor: String, name: String, patternObjectID: Int? = nil) throws {
        try requireSupportedFormat()
        let encoded = try Self.trackNameBytes(name)
        let anchorID = try trackObject(forChannel: anchor).objectID
        let chans = routedChannels()
        var chanByOwner: [Int: RoutedChannel] = [:]
        for c in chans { chanByOwner[c.owner] = c }
        let objects = trackObjects()
        let objectIDs = Set(objects.map(\.objectID))
        let owners = boundOwners(chans)
        func label(_ id: Int) -> String { owners[id].flatMap { chanByOwner[$0]?.label } ?? "" }

        let prefix = kind.prefix, instrument = kind == .softwareInstrument
        let audio = owners.keys.filter { objectIDs.contains($0) && label($0).hasPrefix(prefix) }
        guard var like = audio.max(), let likeOwner = owners[like] else {
            throw Failure.outOfRange("the project has no \(instrument ? "software instrument" : "audio") track Logic wrote to clone; tracks are never synthesized, so add one in Logic first")
        }
        let tableAt = try indexTable(), seqs = indexedSequences(sequenceTriples(), table: records[tableAt])
        let table = Array(bytes[records[tableAt].payload..<records[tableAt].end])
        if try !soundEntry(table, seqs, like) {
            guard let other = try audio.sorted(by: >).first(where: { try soundEntry(table, seqs, $0) })
                    ?? objectIDs.sorted(by: >).first(where: { try soundEntry(table, seqs, $0) }) else {
                throw Failure.outOfRange("no track object with an index-table entry to clone")
            }
            like = other
        }
        let run = try arrangeRun()
        var (objectID, reused) = try freeObjectID(objectIDs, run: run)
        // measured: an audio track takes a deleted audio or instrument track's id (`gone-d3-logic`,
        // `gone-i2-logic`); anything else, or a gone id of another kind, takes the next one
        if try reused && (instrument || goneTripleKind(objectID) != TrackAdd.trackKind) {
            objectID = try freeObjectID([], run: run).id
            reused = false
        }
        guard let top = objectIDs.max() else { throw Failure.outOfRange("the project has no track objects") }
        let outputUUID = chans.first { $0.label == "Output 1-2" }?.own

        let owner: Int, source: RoutedChannel?
        var created = false
        if instrument {
            // channel_alloc.require_packaged_class: the inserted channel renumbers those behind it,
            // measured on class-7 records only; it goes right after the pattern's channel
            guard Set(records.filter { isMixerRecord($0) }.map { recordClass($0) }) == [Route.mixerClass] else {
                throw Failure.outOfRange("an instrument track needs class-7 channel records; open and save the project in Logic 13 first")
            }
            owner = likeOwner + 1
            source = nil
        } else {
            // channel_stubs.free_audio_stub: a shaped strip first, then a used bare one; never an unused stub
            let free = chans.filter { c in
                c.label.hasPrefix("Audio ") && !c.inUse && stubSize(c.owner) > Channel.minPayload
                    && !(stubSize(c.owner) <= TrackAdd.bareStub && c.own.contains { $0 != 0 })
            }
            guard let input = chans.first(where: { $0.label == "Input 1" }) else { throw Failure.outOfRange("no Input 1 channel") }
            if let stub = free.first(where: { stubSize($0.owner) >= TrackAdd.shapedStub })?.owner ?? free.first?.owner {
                guard chanByOwner[stub]?.isClass7 == true else {
                    throw Failure.outOfRange("the free Audio strip is not a class-7 channel record; open and save the project in Logic 13 first")
                }
                owner = stub
            } else {
                // addtrack_pattern.fresh_audio_owner: Logic inserts a fresh strip at the first stub no
                // track has used; with none, before the Preview strip, else after the last Audio strip
                guard Set(records.filter { isMixerRecord($0) }.map { recordClass($0) }) == [Route.mixerClass] else {
                    throw Failure.outOfRange("an audio track on a fresh channel needs class-7 channel records; open and save the project in Logic 13 first")
                }
                let strips = chans.filter { $0.label.hasPrefix("Audio ") }.map(\.owner).sorted()
                guard let last = strips.last else { throw Failure.outOfRange("the mixer has no Audio strip to place a fresh one by") }
                let unused = strips.first { o in
                    let c = chanByOwner[o]!
                    return !c.inUse && stubSize(o) <= TrackAdd.bareStub && c.own.contains { $0 != 0 }
                }
                let preview = objects.first { $0.name == "Preview" }.flatMap { owners[$0.objectID] }
                owner = unused ?? (preview == last ? last : last + 1)
                created = true
            }
            source = input
        }
        let inserting = instrument || created

        let plan = try planSequence(like: like, objectID: objectID, reuse: reused)

        // environment.typed_for_format + clone_object
        let objectSource = patternObjectID ?? like
        guard let patternRecord = records.first(where: { $0.tag == Env.tag && $0.payloadSize > Env.nameAt && Self.u32(bytes, $0.payload + Env.objectIDAt) == objectSource }) else {
            throw Failure.outOfRange("no environment object \(objectSource)")
        }
        var pattern = Array(bytes[patternRecord.start..<patternRecord.end])
        let hdr = Self.recordHeader
        if let want = TrackAdd.objectTypeByFormat[fileFormat] {
            let have = Self.u16(pattern, hdr)
            if have != want, TrackAdd.objectTypeByFormat.values.contains(have) {
                for at in [0, TrackAdd.secondTypeAt] { Self.put16(&pattern, hdr + at, Self.u16(pattern, hdr + at) + want - have) }
            }
        }
        let patternStamp = Self.u32(pattern, hdr + TrackAdd.stampAt)
        let p = Array(pattern[hdr...])
        let n = Self.u16(p, Env.nameAt)
        let named = name.range(of: #"^(Audio|Inst|Aux) [0-9]+$"#, options: .regularExpression) == nil
        var body = Array(p[..<Env.nameAt]) + [UInt8(encoded.count & 0xFF), UInt8(encoded.count >> 8)]
            + encoded + (encoded.count % 2 == 1 ? [0] : []) + Array(p[(Env.nameAt + 2 + n + n % 2)...])
        Self.put32(&body, Env.objectIDAt, objectID)
        Self.put32(&body, TrackAdd.parentAt, 0)
        body[Env.stateAt] = named ? Env.namedBit : 0
        body[Rows.objectSelectedAt] = 1
        Self.put32(&body, TrackAdd.stampAt, Self.u32(p, TrackAdd.stampAt) + Self.u16(p, TrackAdd.stampStepAt))
        Self.put16(&body, TrackAdd.stampStepAt, TrackAdd.freshStep)
        if !instrument {                                  // an instrument keeps the pattern's colour and icon
            body[Env.colourAt] = TrackAdd.defaultColour
            Self.put16(&body, TrackAdd.iconAt, TrackAdd.defaultIcon)
        }
        let length = Self.u16(body, Env.nameAt)
        Self.put16(&body, Env.nameAt + 2 + length + (length & 1), owner + 1)
        let objectUUID = Self.freshUUID()
        body.replaceSubrange((body.count - Env.uuidLength)..., with: objectUUID)
        var newObject = Array(pattern[..<hdr]) + body
        Self.put32(&newObject, 28, body.count)
        Self.put16(&newObject, TrackAdd.slotAt, objectID)
        guard let lastEnv = records.lastIndex(where: { $0.tag == Env.tag }) else { throw Failure.outOfRange("no environment objects") }

        // the arrange row (tracklist.new_row), beside a top-level anchor, after all it holds
        func position(_ list: [Int], _ id: Int) -> Int? { list.firstIndex { rowObject(records[$0]) == id } }
        guard var refPos = position(run, anchorID) else { throw Failure.outOfRange("\(anchor)'s track has no row in the arrange list") }
        guard anchorID != rowObject(records[run[run.count - 1]]) else {
            throw Failure.outOfRange("the arrange list's last row closes the list; nothing goes after it")
        }
        let depths = run.map { Int(bytes[records[$0].payload + Rows.depthAt]) }
        guard depths[refPos] == 0 else {
            throw Failure.outOfRange("\(anchor) sits inside a stack; adding a track into a stack is not supported offline")
        }
        let likePos = position(run, like) ?? (0..<run.count).reversed().first { k in
            let id = rowObject(records[run[k]])
            return owners[id] != nil && label(id).hasPrefix(prefix)
        } ?? refPos
        refPos = Self.spanEnd(depths, refPos) - 1
        var row = raw(run[likePos])
        Self.put32(&row, hdr + Rows.flagAt, 1)
        Self.put32(&row, hdr + 4, 0)
        Self.put32(&row, hdr + Rows.objectAt, objectID)
        row[hdr + Rows.depthAt] = 0
        row.replaceSubrange((hdr + TrackAdd.rowUUIDAt)..<(hdr + TrackAdd.rowUUIDAt + 16), with: Self.freshUUID())
        row[hdr + Rows.expandedAt] = TrackAdd.expandedBit
        row[hdr + Rows.markAt] = 0
        row[hdr + Rows.typeAt] = instrument ? TrackAdd.instrumentRowType : TrackAdd.audioRowType

        // the mixer-order row (addtrack_pattern._flat_anchor, tracklist.clone_flat_row)
        let flat = try flatRun(run)
        let below = flat.indices.filter { k in
            let id = rowObject(records[flat[k]])
            guard let o = owners[id] else { return false }
            return o < owner && (chanByOwner[o]?.label.hasPrefix(prefix) ?? false)
        }
        guard let flatPos = below.max() ?? position(flat, like) else {
            throw Failure.outOfRange("the pattern track has no row in the mixer-order list")
        }
        var flatRow = raw(flat[flatPos])
        Self.put32(&flatRow, hdr + Rows.objectAt, objectID)
        flatRow[hdr + 2] |= TrackAdd.contentFlag
        flatRow.replaceSubrange((hdr + TrackAdd.rowUUIDAt)..<(hdr + TrackAdd.rowUUIDAt + 16), with: Self.freshUUID())

        // an instrument's channel records (addtrack_pattern.channel_records_for)
        var channelRecords: [[UInt8]] = [], lastLikeRecord: Int?
        if inserting {
            let lower = records.filter { isMixerRecord($0) && $0.owner < owner }.map(\.owner)
            if let lo = lower.max(), var i = records.firstIndex(where: { isMixerRecord($0) && $0.owner == lo }) {
                while i + 1 < records.count, isChannelRecord(records[i + 1]), records[i + 1].owner == lo { i += 1 }
                lastLikeRecord = i
            } else {
                lastLikeRecord = (records.firstIndex { isMixerRecord($0) } ?? 0) - 1
            }
        }
        if created, let source {
            let number = 1 + chans.filter { $0.label.hasPrefix(prefix) && $0.owner < owner }.count
            channelRecords = [try newAudioChannel(number: number, owner: owner, objectUUID: objectUUID, outputUUID: outputUUID, inputUUID: source.own)]
        } else if instrument {
            guard let template = records.firstIndex(where: { isMixerRecord($0) && $0.owner == likeOwner }) else {
                throw Failure.outOfRange("no mixer channel record for the pattern track")
            }
            channelRecords = [Self.newInstrumentChannel(raw(template), owner: owner, objectUUID: objectUUID, outputUUID: outputUUID)]
            let plugins = OfflinePlugins.records(bytes)
            let slotBase = OfflinePlugins.slotIndexBase(plugins), propertyBase = try OfflinePlugins.propertyKeyBase(plugins)
            channelRecords += Self.defaultInstrumentRecords(owner: owner, slotBase: slotBase, propertyBase: propertyBase)
        }

        let registryUUID = Self.freshUUID()
        var out = Array(bytes[0..<Self.bodyStart])
        out.reserveCapacity(bytes.count + 4096)
        let flatSet = Set(flat)
        for (i, r) in records.enumerated() {
            if reused && flatSet.contains(i) && rowObject(r) == objectID {     // the gone object's parked row leaves
                if i == flat[flatPos] { out += flatRow }
                continue
            }
            var chunk = raw(i)
            if let v = plan.decremented[i] { Self.put16(&chunk, hdr + TrackAdd.seqIndexAt + (try sequenceShift(r)), v) }
            if i == plan.tableAt {
                chunk = Array(chunk[..<hdr]) + plan.table
                Self.put32(&chunk, 28, plan.table.count)
            }
            let envID = channelObjectID(r)
            if !inserting && isMixerRecord(r) && r.owner == owner, let source {
                chunk[hdr + TrackAdd.inUseAt] = 1
                chunk[hdr + TrackAdd.inUseAt + 1] = 1
                chunk[hdr + TrackAdd.stackIndexAt] = 0
                for (at, v) in TrackAdd.width { chunk[hdr + at] = v }
                let e = chunk.count
                let routed = chunk[(e - 32)..<(e - 16)].contains { $0 != 0 }
                chunk.replaceSubrange((e - 48)..<(e - 32), with: objectUUID)
                chunk.replaceSubrange((e - 16)..<e, with: source.own)
                if !routed, let outputUUID { chunk.replaceSubrange((e - 32)..<(e - 16), with: outputUUID) }
            } else if inserting && isChannelRecord(r) && r.owner >= owner {
                chunk = Self.shiftedChannel(chunk, mixer: isMixerRecord(r), prefix: prefix)
            } else if inserting && isChannelCountRecord(r) {
                var count = Array(chunk[hdr...])
                for at in [Route.countTotalAt, instrument ? TrackAdd.countInstAt : TrackAdd.countAudioAt] { Self.put16(&count, at, Self.u16(count, at) + 1) }
                count += [1, 0, 0, 0]
                chunk = Array(chunk[..<hdr]) + count
                Self.put32(&chunk, 28, count.count)
            } else if inserting, let id = envID {
                if let bound = owners[id], bound >= owner {
                    let n = Self.u16(chunk, hdr + Env.nameAt), at = hdr + Env.nameAt + 2 + n + (n & 1)
                    Self.put16(&chunk, at, Self.u16(chunk, at) + 1)
                }
                let stamp = Self.u32(chunk, hdr + TrackAdd.stampAt)
                if stamp > patternStamp { Self.put32(&chunk, hdr + TrackAdd.stampAt, stamp + TrackAdd.stampShift) }
            } else if r.tag == Registry.tag {
                let g = try Self.registerObject(Array(chunk[hdr...]), objectID: objectID, top: top, uuid: registryUUID, slot: plan.slot)
                chunk = Array(chunk[..<hdr]) + g
                Self.put32(&chunk, 28, g.count)
            }
            out += chunk
            if i == run[refPos] { out += row }
            if i == flat[flatPos] { out += flatRow }
            if i == plan.insertAfter { for c in plan.new { out += c } }
            if i == lastEnv { out += newObject }
            if i == lastLikeRecord { for c in channelRecords { out += c } }
        }
        Self.put32(&out, 0x10, out.count - Self.bodyStart)
        var next = try LogicProjectData(bytes: out)
        next.renumberTrackRuns()
        if inserting {
            // a cloned channel carries its pattern's key flags; a fresh record its template's shown slots
            next = try LogicProjectData(bytes: OfflinePlugins.syncKeyFlags(next.bytes))
            let shown = OfflinePlugins.shownSlots(OfflinePlugins.records(next.bytes))
            next = try LogicProjectData(bytes: OfflinePlugins.showSlots(next.bytes, shown))
        }
        try next.syncSongRowCount()
        try next.syncRegionTracks()
        try next.selectTrack(objectID, flagged: instrument)
        next.syncRouteWordsForTrackAdd(owner)
        try next.syncIndexPlaces()
        self = next
    }

    func isChannelRecord(_ r: Record) -> Bool { r.tag == Channel.tag || r.tag == Send.tag }

    func isChannelCountRecord(_ r: Record) -> Bool {
        guard r.tag == Route.countTag, r.payloadSize >= Route.countHead else { return false }
        let total = Self.u16(bytes, r.payload + Route.countTotalAt)
        return total > 0 && r.payloadSize == Route.countHead + 4 * total
    }

    /// A channel record moved up one owner; a strip of the inserted channel's class (`prefix`)
    /// renumbered with it (`shifted_channel`).
    static func shiftedChannel(_ raw: [UInt8], mixer: Bool, prefix: String = "Inst ") -> [UInt8] {
        var b = raw
        put16(&b, TrackAdd.ownerAt, u16(b, TrackAdd.ownerAt) + 1)
        guard mixer else { return b }
        let p = recordHeader
        let label = String(decoding: b[(p + Channel.labelAt)..<(p + Channel.labelAt + Channel.labelMax)].prefix { $0 != 0 }, as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        guard label.hasPrefix(prefix) else { return b }
        let number = u16(b, p + TrackAdd.numberAt) + 1
        put16(&b, p + TrackAdd.numberAt, number)
        writeLabel(&b, "\(prefix.trimmingCharacters(in: .whitespaces)) \(number + (prefix == "Sub " ? 0 : 1))")
        return b
    }

    /// Logic's fresh audio channel as `Audio number` (`new_audio_channel`, mono): the packaged
    /// record with the project's words, in use, stack 0, bound to the new object, Input 1 and
    /// Output 1-2.
    func newAudioChannel(number: Int, owner: Int, objectUUID: [UInt8], outputUUID: [UInt8]?, inputUUID: [UInt8]) throws -> [UInt8] {
        var p = Self.hexBytes(TrackAdd.audioChannelPayload)
        for (at, v) in try projectWords() { Self.put16(&p, at, v) }
        Self.put16(&p, TrackAdd.numberAt, number - 1)
        var label = Array(" Audio \(number)".utf8)
        label += [UInt8](repeating: 0, count: max(0, TrackAdd.labelLength - label.count))
        p.replaceSubrange(Channel.labelAt..<(Channel.labelAt + TrackAdd.labelLength), with: label.prefix(TrackAdd.labelLength))
        p[TrackAdd.inUseAt] = 1
        p[TrackAdd.inUseAt + 1] = 1
        p[TrackAdd.stackIndexAt] = 0
        for (at, v) in TrackAdd.width { p[at] = v }
        let e = p.count, zero = [UInt8](repeating: 0, count: 16)
        p.replaceSubrange((e - 48)..<(e - 32), with: objectUUID)
        p.replaceSubrange((e - 32)..<(e - 16), with: outputUUID ?? zero)
        p.replaceSubrange((e - 16)..<e, with: inputUUID)
        var b = Self.hexBytes(TrackAdd.audioChannelHeader) + p
        Self.put32(&b, 28, p.count)
        Self.put16(&b, TrackAdd.ownerAt, owner)
        return b
    }

    /// channel_alloc.project_words: per word, the value most channel records hold (the first seen on a tie).
    func projectWords() throws -> [(Int, Int)] {
        let mixers = records.filter { isMixerRecord($0) && $0.payloadSize >= (TrackAdd.projectWords.max() ?? 0) + 2 }
        guard !mixers.isEmpty else { throw Failure.outOfRange("no channel record to take the project's words from") }
        return TrackAdd.projectWords.map { at in
            var count: [Int: Int] = [:], order: [Int] = []
            for r in mixers {
                let v = Self.u16(bytes, r.payload + at)
                if count[v] == nil { order.append(v) }
                count[v, default: 0] += 1
            }
            var best = order[0]
            for v in order where count[v]! > count[best]! { best = v }
            return (at, best)
        }
    }

    static func writeLabel(_ b: inout [UInt8], _ label: String) {
        let at = recordHeader + Channel.labelAt
        var field = Array(" \(label)".utf8)
        field += [UInt8](repeating: 0, count: max(0, TrackAdd.labelLength - field.count))
        b.replaceSubrange(at..<(at + TrackAdd.labelLength), with: field.prefix(TrackAdd.labelLength))
    }

    /// A fresh instrument channel numbered after `template`'s (`new_inst_channel`, mono): the
    /// numbers up one, Logic's fresh-instrument bytes, stack 0, the label, bound to the new object
    /// and sent to Output 1-2, no input.
    static func newInstrumentChannel(_ template: [UInt8], owner: Int, objectUUID: [UInt8], outputUUID: [UInt8]?) -> [UInt8] {
        var b = template
        let p = recordHeader
        for at in [TrackAdd.numberAt, TrackAdd.instNumber2At] { put16(&b, p + at, u16(b, p + at) + 1) }
        for (at, v) in TrackAdd.instFresh { b[p + at] = v }
        b[p + TrackAdd.stackIndexAt] = 0
        writeLabel(&b, "Inst \(u16(b, p + TrackAdd.numberAt) + 1)")
        put16(&b, TrackAdd.ownerAt, owner)
        let e = b.count
        b.replaceSubrange((e - 48)..<(e - 32), with: objectUUID)
        if let outputUUID { b.replaceSubrange((e - 32)..<(e - 16), with: outputUUID) }
        b.replaceSubrange((e - 16)..<e, with: [UInt8](repeating: 0, count: 16))
        return b
    }

    /// Logic's default instrument-slot records keyed to the project (`default_inst_records`, mono):
    /// the instrument at slot base + its index, the keyed archive at the property base + 3, each
    /// with a fresh id before its closing word.
    static func defaultInstrumentRecords(owner: Int, slotBase: Int, propertyBase: Int) -> [[UInt8]] {
        TrackAdd.instrumentRecords.map { hex in
            var b = hexBytes(hex)
            let archive = OfflinePlugins.archiveIndex(b) == 2
            put16(&b, TrackAdd.ownerAt, owner)
            put16(&b, TrackAdd.keyAt, archive ? propertyBase + 3 : slotBase + Int(b[recordHeader + TrackAdd.slotIndexAt]))
            let end = b.count - (archive ? 0 : TrackAdd.instSlotClose)
            b.replaceSubrange((end - 16)..<end, with: freshUUID())
            return b
        }
    }

    /// The payload size of an owner's longest mixer record (what `Channel.size` reads).
    func stubSize(_ owner: Int) -> Int {
        records.filter { isMixerRecord($0) && $0.owner == owner }.map(\.payloadSize).max() ?? 0
    }

    /// The mixer-order list: the longest run that is not the arrange list.
    func flatRun(_ arrange: [Int]) throws -> [Int] {
        guard let run = trackRuns().max(by: { $0.count < $1.count }), run != arrange else {
            throw Failure.outOfRange("cannot tell the mixer-order track list from the arrange list")
        }
        return run
    }

    // MARK: - What follows (tracklist.renumbered, regions.sync_row_count, route_words, table_index)

    /// Every multi-row track list's keys renumbered 0..n.
    mutating func renumberTrackRuns() {
        for run in trackRuns() where run.count > 1 {
            for (k, i) in run.enumerated() { Self.put16(&bytes, records[i].start + Rows.keyAt, k) }
        }
    }

    /// The song container's row count (60 per row, a u32 269 bytes before its `qeSM`'s end) set to
    /// the arrange rows.
    mutating func syncSongRowCount() throws {
        let run = try arrangeRun()
        guard let first = run.first, let song = sequenceTriples().first(where: { $0.start < first && first < $0.end }) else { return }
        let at = records[song.start].end - TrackAdd.rowCountFromEnd
        if Self.u32(bytes, at) / TrackAdd.rowUnit != run.count { Self.put32(&bytes, at, TrackAdd.rowUnit * run.count) }
    }

    /// An audio or instrument channel's output word, and an audio channel's input word, written from
    /// what its UUIDs name (`with_words`).
    mutating func syncRouteWordsForTrackAdd(_ owner: Int) {
        let chans = routedChannels()
        guard let inputs = deviceInputs(), let c = chans.first(where: { $0.owner == owner }), c.isClass7,
              c.label.hasPrefix("Audio ") || c.label.hasPrefix("Inst ") else { return }
        func label(_ u: [UInt8]) -> String? { chans.first { $0.own == u }?.label }
        let zero = { (u: [UInt8]) in !u.contains { $0 != 0 } }
        let outWord: Int? = zero(c.destination) ? Route.noRoute : label(c.destination).flatMap { Self.outputWord($0, inputs: inputs) }
        let inWord: Int? = !c.label.hasPrefix("Audio ") ? nil : zero(c.input) ? Route.noRoute
            : label(c.input).flatMap { $0.hasPrefix("Input ") ? Self.inputWord($0, inputs: inputs, stereo: c.stereoInput, aux: false) : nil }
        for r in records where isMixerRecord(r) && r.owner == owner {
            if let outWord { Self.put16(&bytes, r.payload + Route.outputWordAt, outWord) }
            if let inWord { Self.put16(&bytes, r.payload + Route.inputWordAt, inWord) }
        }
    }

    /// Each index-table entry's index set to its object's 1-based place in the mixer-order list, and
    /// its own triple's `+242` with it (`sync_indices`).
    mutating func syncIndexPlaces() throws {
        let run = try arrangeRun()
        var places: [Int: Int] = [:]
        if let flat = try? flatRun(run), flat.count > run.count {
            for (k, i) in flat.enumerated() where places[rowObject(records[i])] == nil {
                places[rowObject(records[i])] = k + 1
            }
        }
        let tableAt = try indexTable(), base = records[tableAt].payload
        let triples = Dictionary(grouping: indexedSequences(sequenceTriples(), table: records[tableAt]), by: \.slot)
        var ids = Set<Int>(), indices: [Int: Int] = [:], slots: [Int: Int] = [:]
        for e in Self.tableEntries(Array(bytes[base..<records[tableAt].end])) {
            let place = places[e.id] ?? e.index
            guard (1...255).contains(place) else {
                throw Failure.outOfRange("object \(e.id) has mixer place \(place) outside 1...255 (index \(e.index), slot \(e.slot))")
            }
            guard ids.insert(e.id).inserted else {
                throw Failure.outOfRange("duplicate index-table object \(e.id) at slot \(e.slot)")
            }
            if let other = indices.updateValue(e.id, forKey: place) {
                throw Failure.outOfRange("objects \(other) and \(e.id) share mixer place \(place) (flat rows \(places[other] ?? 0), \(places[e.id] ?? 0), index \(e.index), slot \(e.slot))")
            }
            if let other = slots.updateValue(e.id, forKey: e.slot) {
                throw Failure.outOfRange("object \(e.id) shares sequence slot \(e.slot) with object \(other)")
            }
            let matches = triples[e.slot] ?? []
            guard matches.count == 1, let triple = matches.first else {
                throw Failure.outOfRange("object \(e.id) has \(matches.count) sequences at slot \(e.slot), expected one")
            }
            let q = records[triple.start], shift = try sequenceShift(q)
            let indexAt = q.payload + TrackAdd.seqIndexAt + shift
            guard Self.u16(bytes, q.payload + TrackAdd.seqObjectAt + shift) == e.id,
                  Self.s16(bytes, indexAt) == -e.index else {
                throw Failure.outOfRange("index-table object or place disagrees with its sequence")
            }
            if place != e.index {
                bytes[base + e.at + TrackAdd.entryIndexAt] = UInt8(place)
                Self.put16(&bytes, indexAt, -place)
            }
        }
    }

    // MARK: - Folder stack (stack_create.create_stack)

    enum FolderStack {
        static let colour: UInt8 = 20, stackNumberAfterName = 3, unity: UInt8 = 90, faderAt = 85, faderFixedAt = 116
        static let muteAt = 90, soloAt = 88, stampShift = 66, countAt = 40
        /// Logic Pro 12.3.1's own first folder stack on a blank project (logicxkit
        /// `data/logic/stack-folder-12.3.1.json`, public corpus `tracks-three-audio-logic` ->
        /// `stack-folder-logic`): the header object and its arrange row, Logic-written bytes, the
        /// pattern for a project that has no folder stack of its own.
        static let packagedObject = "69766e450c001400000064000000ffffffffffffffff020000000200d50100000000000008070000000000000000000000000000640000000000000000000000000000003eff000000000000000000000100000000000000000000000000ffffffff00010000000000000000000000000000000001110b02190040009b01040000000000400000000000000000000000000000000000080700000000000000000000000000000000000000000000000000000000000000002312000000000014000005005375622031000f0100010001000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000600000000068a0000000000000000007f017f000000000000000000000000000000000000000000000000000000000000000000000000000000000000000003863404baae6711f184ef5d921e9cdca9"
        static let packagedStrip = "4f43754107000e000000240000000e010000ffffffff020000000200c900000000000000f8000000460001000000351200000000f800000000000100010100000200020002000000000000000000000000000000000000000000000000000000205375622031000000000000000000008975d1c500000000005a0000004000000000ffff00000000000000000000000000000000001000000000005a0000000100000000000000000000000000000000000000000000000000000000ff863404baae6711f184ef5d921e9cdca90000000000000000000000000000000000000000000000000000000000000000"
        static let packagedRow = "6b61725406001700000004000000ffffffff000000000200000002003a0000000000000001000100000000006400000000000000000000000000000086340208ae6711f1aaa90d6a08d4d0cf200010400000500700005007000000000000"
    }

    /// Makes a folder stack `name` over the arrange rows of `members` (object ids, already checked to
    /// sit side by side at depth `depth` under one parent and within Logic's two levels), the
    /// header bound to the lowest `Sub` strip out of use. With no free `Sub` strip one is inserted after
    /// the highest (after Master with none), as Logic does, and every later channel moves up one
    /// owner. A free strip that is soloed is refused. The reused
    /// strip's inserts and sends are dropped, as Logic's reuse drops them, and the key flags synced.
    mutating func addFolderStack(name: String, members: [Int], depth: Int, rows: [ArrangeRow], stacks: [TrackStack]) throws {
        try requireSupportedFormat()
        let encoded = try Self.trackNameBytes(name)
        let hdr = Self.recordHeader
        let chans = routedChannels()
        let objects = trackObjects()
        let objectIDs = Set(objects.map(\.objectID))
        let owners = boundOwners(chans)
        let run = try arrangeRun()
        let runRows = run.map { raw($0) }
        func rowID(_ r: [UInt8]) -> Int { Self.u32(r, hdr + Rows.objectAt) }
        var keyOf: [Int: Int] = [:]
        for row in rows where keyOf[row.objectID] == nil { keyOf[row.objectID] = row.key }
        let ordered = Array(Set(members)).sorted { (keyOf[$0] ?? 0) < (keyOf[$1] ?? 0) }
        guard let first = ordered.first else { throw Failure.outOfRange("a stack needs at least one member") }
        let tableAt = try indexTable()

        func envRecord(_ id: Int) throws -> [UInt8] {
            guard let r = records.first(where: { $0.tag == Env.tag && $0.payloadSize > Env.nameAt && Self.u32(bytes, $0.payload + Env.objectIDAt) == id }) else {
                throw Failure.outOfRange("no environment object \(id)")
            }
            return Array(bytes[r.start..<r.end])
        }
        func subNumber(_ label: String?) -> Int? {
            guard let label, label.hasPrefix("Sub ") else { return nil }
            return Int(label.dropFirst(4))
        }
        let like: Int, patternObject: [UInt8], rowTemplate: [UInt8]
        let labelByID = Dictionary(rows.map { ($0.objectID, $0.label) }, uniquingKeysWith: { a, _ in a })
        if let pattern = stacks.filter({ !$0.summing }).max(by: { (subNumber(labelByID[$0.objectID] ?? nil) ?? 0) < (subNumber(labelByID[$1.objectID] ?? nil) ?? 0) }) {
            like = pattern.objectID
            patternObject = try envRecord(like)
            guard let r = runRows.first(where: { rowID($0) == like }) else { throw Failure.outOfRange("the pattern stack has no arrange row") }
            rowTemplate = r
        } else {
            // stack_pattern.first_stack: the packaged pieces, the object stamped past every existing one,
            // the sequence shaped like the highest-indexed object's
            let table = Array(bytes[records[tableAt].payload..<records[tableAt].end])
            guard let highest = Self.tableEntries(table).max(by: { $0.index < $1.index }) else {
                throw Failure.outOfRange("the index table is empty")
            }
            like = highest.id
            var o = Self.hexBytes(FolderStack.packagedObject)
            let stamps = records.filter { channelObjectID($0) != nil }.map { Self.u32(bytes, $0.payload + TrackAdd.stampAt) }
            Self.put32(&o, hdr + TrackAdd.stampAt, stamps.max() ?? 0)
            patternObject = o
            rowTemplate = Self.hexBytes(FolderStack.packagedRow)
        }

        var subs: [Int: RoutedChannel] = [:]
        for c in chans { if let n = subNumber(c.label) { subs[n] = c } }
        let number: Int, owner: Int, reused: Bool
        if let free = subs.keys.filter({ !(subs[$0]!.inUse) }).min() {
            (number, owner, reused) = (free, subs[free]!.owner, true)
        } else {
            // the insertion renumbers the channels behind it, measured on class-7 records only
            guard Set(records.filter { isMixerRecord($0) }.map { recordClass($0) }) == [Route.mixerClass] else {
                throw Failure.outOfRange("a new stack strip needs class-7 channel records; open and save the project in Logic 13 first")
            }
            guard let last = subs.keys.max().map({ ($0, subs[$0]!.owner) }) ?? chans.first(where: { $0.label == "Master" }).map({ (0, $0.owner) }) else {
                throw Failure.outOfRange("the mixer has no Master strip to place Sub 1 after")
            }
            (number, owner, reused) = (last.0 + 1, last.1 + 1, false)
        }
        let longest = records.filter { isMixerRecord($0) && $0.owner == owner }.max { $0.payloadSize < $1.payloadSize }
        if reused, let longest, bytes[longest.payload + FolderStack.soloAt] & 1 != 0 {
            throw Failure.outOfRange("Sub \(number) is out of use and is the strip Logic would take, but it is soloed: what Logic's reuse does with that is not measured")
        }
        // a gone object's id: its entries kept, its parked row dropped
        let (objectID, reusedID) = try freeObjectID(objectIDs, run: run)
        guard let top = objectIDs.max() else { throw Failure.outOfRange("the project has no track objects") }
        let plan = try planSequence(like: like, objectID: objectID, reuse: reusedID)
        let patternStamp = Self.u32(patternObject, hdr + TrackAdd.stampAt)

        var parents = Set<Int>()
        for r in records { if let id = channelObjectID(r), ordered.contains(id) { parents.insert(Self.u32(bytes, r.payload + TrackAdd.parentAt)) } }
        guard parents.count <= 1 else { throw Failure.outOfRange("the members sit under different parents; Logic's create would not offer this") }

        // clone_object (icon kept, Sub number after the name), set_parent, typed_for_format
        let p = Array(patternObject[hdr...])
        let n = Self.u16(p, Env.nameAt)
        var body = Array(p[..<Env.nameAt]) + [UInt8(encoded.count & 0xFF), UInt8(encoded.count >> 8)]
            + encoded + (encoded.count % 2 == 1 ? [0] : []) + Array(p[(Env.nameAt + 2 + n + n % 2)...])
        Self.put32(&body, Env.objectIDAt, objectID)
        body[Env.stateAt] = Env.namedBit
        body[Rows.objectSelectedAt] = 1
        Self.put32(&body, TrackAdd.stampAt, Self.u32(p, TrackAdd.stampAt) + Self.u16(p, TrackAdd.stampStepAt))
        Self.put16(&body, TrackAdd.stampStepAt, TrackAdd.freshStep)
        body[Env.colourAt] = FolderStack.colour
        let length = Self.u16(body, Env.nameAt)
        let end = Env.nameAt + 2 + length + (length & 1)
        Self.put16(&body, end, owner + 1)
        body[end + FolderStack.stackNumberAfterName] = UInt8(number)
        body.replaceSubrange((body.count - Env.uuidLength)..., with: Self.freshUUID())
        Self.put32(&body, TrackAdd.parentAt, parents.first ?? 0)
        if let want = TrackAdd.objectTypeByFormat[fileFormat] {
            let have = Self.u16(body, 0)
            if have != want, TrackAdd.objectTypeByFormat.values.contains(have) {
                for at in [0, TrackAdd.secondTypeAt] { Self.put16(&body, at, Self.u16(body, at) + want - have) }
            }
        }
        var newObject = Array(patternObject[..<hdr]) + body
        Self.put32(&newObject, 28, body.count)
        Self.put16(&newObject, TrackAdd.slotAt, objectID)
        let objectUUID = Array(body[(body.count - Env.uuidLength)...])
        guard let lastEnv = records.lastIndex(where: { $0.tag == Env.tag }) else { throw Failure.outOfRange("no environment objects") }

        // a strip to insert (channel_alloc.new_sub_channel): the pattern stack's, or Logic's packaged one
        var newStrip: [UInt8] = [], stripBefore: Int?
        if !reused {
            let template = owners[like].flatMap { o in stacks.contains { $0.objectID == like } ? records.first { isMixerRecord($0) && $0.owner == o } : nil }
            newStrip = template.map { Array(bytes[$0.start..<$0.end]) } ?? Self.hexBytes(FolderStack.packagedStrip)
            for (at, v) in try projectWords() { Self.put16(&newStrip, hdr + at, v) }
            Self.put16(&newStrip, hdr + TrackAdd.numberAt, number)
            Self.writeLabel(&newStrip, "Sub \(number)")
            Self.put16(&newStrip, TrackAdd.ownerAt, owner)
            newStrip[hdr + TrackAdd.stackIndexAt] = 0
            newStrip.replaceSubrange((newStrip.count - 48)..<(newStrip.count - 32), with: objectUUID)
            stripBefore = records.lastIndex { isChannelRecord($0) && $0.owner == owner - 1 }
            guard stripBefore != nil else { throw Failure.outOfRange("the mixer has no strip to place Sub \(number) after") }
        }

        // rows: the header where the first member sat, the members (with what they hold) one deeper
        var header = rowTemplate
        Self.put32(&header, hdr + Rows.flagAt, 1)
        Self.put32(&header, hdr + 4, 0)
        Self.put32(&header, hdr + Rows.objectAt, objectID)
        header[hdr + Rows.depthAt] = UInt8(depth)
        header.replaceSubrange((hdr + TrackAdd.rowUUIDAt)..<(hdr + TrackAdd.rowUUIDAt + 16), with: Self.freshUUID())
        header[hdr + Rows.expandedAt] = TrackAdd.expandedBit
        header[hdr + Rows.markAt] = 0
        let headers = Set(stacks.map(\.objectID)), memberSet = Set(ordered)
        let depths = runRows.map { Int($0[hdr + Rows.depthAt]) }
        var moved: [[UInt8]] = [], taken = Set<Int>()
        for k in runRows.indices where memberSet.contains(rowID(runRows[k])) {
            for j in k..<Self.spanEnd(depths, k) {
                var r = runRows[j]
                r[hdr + Rows.depthAt] = UInt8(depths[j] + 1)
                if !headers.contains(rowID(r)) { r[hdr + Rows.expandedAt] &= ~TrackAdd.expandedBit }
                moved.append(r)
                taken.insert(rowID(r))
            }
        }
        guard let at = runRows.firstIndex(where: { rowID($0) == first }) else { throw Failure.outOfRange("a member has no arrange row") }
        let kept = runRows.filter { !taken.contains(rowID($0)) }
        let newRows = Array(kept[..<at]) + [header] + moved + Array(kept[at...])

        // the mixer-order row after the last lower Sub's (stack_create._flat_place)
        let flat = try flatRun(run)
        var chanByOwner: [Int: RoutedChannel] = [:]
        for c in chans { chanByOwner[c.owner] = c }
        var subRows: [(k: Int, n: Int)] = []
        for (k, i) in flat.enumerated() {
            if let o = owners[rowObject(records[i])], let s = subNumber(chanByOwner[o]?.label) { subRows.append((k, s)) }
        }
        let flatPos = subRows.filter { $0.n < number }.map(\.k).max() ?? (subRows.map(\.k).min().map { $0 - 1 } ?? flat.count - 1)
        var flatRow = raw(flat[max(flatPos, 0)])
        Self.put32(&flatRow, hdr + Rows.objectAt, objectID)
        flatRow[hdr + 2] |= TrackAdd.contentFlag
        flatRow.replaceSubrange((hdr + TrackAdd.rowUUIDAt)..<(hdr + TrackAdd.rowUUIDAt + 16), with: Self.freshUUID())
        let memberOwners = Set(ordered.compactMap { owners[$0] })
        let registryUUID = Self.freshUUID(), runSet = Set(run), flatSet = Set(flat)

        var out = Array(bytes[0..<Self.bodyStart])
        out.reserveCapacity(bytes.count + 4096)
        for (i, r) in records.enumerated() {
            if runSet.contains(i) {
                if i == run[0] { for row in newRows { out += row } }
                continue
            }
            // the reused strip's inserts and sends go, as Logic's reuse drops them
            // (`stack-sub-settings-reused-after-logic`)
            if reused && r.owner == owner && (r.tag == "UCuA" || r.tag == Send.tag) { continue }
            if reusedID && flatSet.contains(i) && rowObject(r) == objectID {
                if flatPos >= 0 && i == flat[flatPos] { out += flatRow }
                continue
            }
            if flatPos < 0 && i == flat[0] { out += flatRow }
            var chunk = raw(i)
            if let v = plan.decremented[i] { Self.put16(&chunk, hdr + TrackAdd.seqIndexAt + (try sequenceShift(r)), v) }
            if i == plan.tableAt {
                chunk = Array(chunk[..<hdr]) + plan.table
                Self.put32(&chunk, 28, plan.table.count)
            }
            if let id = channelObjectID(r) {
                if !reused, let bound = owners[id], bound >= owner {
                    let n = Self.u16(chunk, hdr + Env.nameAt), at = hdr + Env.nameAt + 2 + n + (n & 1)
                    Self.put16(&chunk, at, Self.u16(chunk, at) + 1)
                }
                let stamp = Self.u32(chunk, hdr + TrackAdd.stampAt)
                if stamp > patternStamp { Self.put32(&chunk, hdr + TrackAdd.stampAt, stamp + FolderStack.stampShift) }
            } else if isMixerRecord(r) && memberOwners.contains(r.owner) {
                if r.payloadSize > TrackAdd.stackIndexAt { chunk[hdr + TrackAdd.stackIndexAt] = UInt8(number) }
            } else if reused && isMixerRecord(r) && r.owner == owner {
                chunk[hdr + TrackAdd.inUseAt] = 1
                chunk[hdr + TrackAdd.inUseAt + 1] = 1
                chunk[hdr + FolderStack.faderAt] = FolderStack.unity
                Self.put32(&chunk, hdr + FolderStack.faderFixedAt, Int(FolderStack.unity) << 24)
                chunk[hdr + FolderStack.muteAt] &= 0xFE
                let fromEnd: Int? = recordClass(r) == 7 ? 48 : recordClass(r) == 6 ? 16 : nil
                guard let fromEnd else { throw Failure.outOfRange("Sub \(number)'s channel record is of a class whose binding is not measured") }
                chunk.replaceSubrange((chunk.count - fromEnd)..<(chunk.count - fromEnd + 16), with: objectUUID)
            } else if r.tag == Registry.tag {
                let g = try Self.registerObject(Array(chunk[hdr...]), objectID: objectID, top: top, uuid: registryUUID, slot: plan.slot)
                chunk = Array(chunk[..<hdr]) + g
                Self.put32(&chunk, 28, g.count)
            } else if !reused && isChannelCountRecord(r) {
                for at in [Route.countTotalAt, FolderStack.countAt] { Self.put16(&chunk, hdr + at, Self.u16(chunk, hdr + at) + 1) }
                chunk += [1, 0, 0, 0]
                Self.put32(&chunk, 28, chunk.count - hdr)
            }
            if !reused && isChannelRecord(r) && r.owner >= owner {
                chunk = Self.shiftedChannel(chunk, mixer: isMixerRecord(r), prefix: "Sub ")
            }
            out += chunk
            if i == stripBefore { out += newStrip }
            if flatPos >= 0 && i == flat[flatPos] { out += flatRow }
            if i == plan.insertAfter { for c in plan.new { out += c } }
            if i == lastEnv { out += newObject }
        }
        Self.put32(&out, 0x10, out.count - Self.bodyStart)
        var next = try LogicProjectData(bytes: out)
        next.renumberTrackRuns()
        next = try LogicProjectData(bytes: OfflinePlugins.syncKeyFlags(next.bytes))   // the dropped inserts' flags
        try next.syncSongRowCount()
        try next.syncRegionTracks()
        try next.selectTrack(objectID, flagged: true)
        try next.syncIndexPlaces()
        self = next
    }
}

extension LogicProjectData {
    /// Logic 13's first Virtual Out on the two inactive banks. Device 100 owns
    /// channels 104...164. The second bank is cloned to leave another bank free.
    mutating func createExternalMIDI(after anchor: String, name: String) throws {
        typealias D = ExternalMIDIDonor
        try requireSupportedFormat()
        let encoded = try Self.trackNameBytes(name)
        let id = try trackObject(forChannel: anchor).objectID
        let run = try arrangeRun(), flat = try flatRun(run)
        let rows = arrangeRows(run)
        let positions = rows.indices.filter { rows[$0].objectID == id }
        let unsupported = Failure.outOfRange("external_midi requires Logic 13's unused Virtual Out bank and device slot; use tracks.create_external_midi in open Logic")
        let env = records.indices.filter { records[$0].tag == Env.tag }
        guard positions.count == 1, let pos = positions.first, rows[pos].depth == 0,
              pos + 1 < rows.count, rows[pos + 1].depth == 0,
              let first = flat.first, first > 0, records[first - 1].tag == "qeSM",
              records[first - 1].payloadSize == 325, Self.u32(bytes, records[first - 1].payload + 56) == flat.count * 60,
              flat.allSatisfy({ records[$0].payloadSize >= Rows.minPayload && !(100...228).contains(rowObject(records[$0])) }),
              env.allSatisfy({ records[$0].payloadSize >= 20 }),
              let last = env.last, Self.u32(bytes, records[last].payload + 16) == 232 else { throw unsupported }
        let byID = Dictionary(grouping: env, by: { Self.u32(bytes, records[$0].payload + 16) })
        guard byID[100] == nil, byID.keys.allSatisfy({ $0 <= 232 }),
              let start = byID[104]?.first, raw(start) == D.inactive else { throw unsupported }
        var spare = [UInt8]()
        for k in 0..<32 {
            let object = 104 + k * 4
            guard byID[object] == [start + k] else { throw unsupported }
            var channel = raw(start + k)
            guard channel.count == 298, Self.u32(channel, 36) == 468, Self.u32(channel, 10) == object,
                  Self.u32(channel, 292) == 100, Self.u16(channel, 214) == k % 16 else { throw unsupported }
            if k >= 16 {
                Self.put32(&channel, 10, object + 68)
                Self.put32(&channel, 52, object + 68)
                spare += channel
            }
        }
        let index = try indexTable(), table = records[index]
        let all = sequenceTriples(), local = indexedSequences(all, table: table)
        let seqIDs = Set(all.map(\.seqID))
        guard table.payloadSize % 80 == 16, Self.u32(bytes, table.start + 6) == 23,
              local.contains(where: { $0.start == first - 1 && $0.end == index && $0.slot == 8 }),
              let tail = local.last, local.allSatisfy({ $0.slot < 44 }),
              let seqID = (1..<TrackAdd.maxSeqID).first(where: { !seqIDs.contains($0) }),
              records.filter({ $0.tag == Registry.tag }).count == 1 else { throw unsupported }
        // The MIDI region's sequence carries a negative Arrange row, unlike
        // its track automation sequence which carries a negative Mixer place.
        guard let song = local.first(where: { $0.start < run[0] && run[0] < $0.end }),
              song.slot == 4 else { throw unsupported }
        var regionRows: [Int: (offset: Int, row: Int)] = [:]
        for at in songEntryOffsets(records[song.end]) where Self.u16(bytes, at) == Regions.midiEntry {
            let slot = Self.u32(bytes, at + Regions.slotAt)
            let matches = local.filter { $0.slot == slot }
            let row = Self.u16(bytes, at + SongEntries.rowAt)
            let object = Self.u16(bytes, at + Regions.objectAt)
            guard matches.count == 1, let region = matches.first, rows.indices.contains(row - 1),
                  rows[row - 1].objectID == object else { throw unsupported }
            let q = records[region.start], shift = try sequenceShift(q)
            let offset = TrackAdd.seqIndexAt + shift
            guard Self.u16(bytes, q.payload + TrackAdd.seqObjectAt + shift) == object,
                  Self.s16(bytes, q.payload + offset) == -row else { throw unsupported }
            if row > pos + 1 { regionRows[region.start] = (Self.recordHeader + offset, row + 1) }
        }
        var sequence = D.sequence, end = D.end
        Self.put32(&sequence, 44, seqID)
        Self.put32(&end, 14, seqID)
        func row(_ template: [UInt8], _ object: Int) -> [UInt8] {
            var result = template
            Self.put32(&result, 44, object)
            result.replaceSubrange(60..<76, with: Self.freshUUID())
            return result
        }
        var out = Array(bytes.prefix(Self.bodyStart))
        for (i, r) in records.enumerated() {
            var chunk = raw(i)
            if i == start {
                out += D.device
                chunk = D.active
                chunk.replaceSubrange(196..<214, with: encoded + (encoded.count % 2 == 1 ? [0] : []))
                Self.put16(&chunk, 194, encoded.count)
                chunk[81] |= Env.namedBit
            } else if let region = regionRows[i] {
                Self.put16(&chunk, region.offset, -region.row)
            } else if i == first - 1 {
                Self.put32(&chunk, 92, (flat.count + 16) * 60)
            } else if i == first {
                for k in 0..<16 { out += row(k == 0 ? D.first : D.other, 104 + 4 * k) }
            } else if i == index {
                chunk.insert(contentsOf: D.entry, at: chunk.count - 16)
            } else if r.tag == Registry.tag {
                let g = Array(bytes[r.payload..<r.end])
                guard Self.goneObjectIDs(g, floor: 100).contains(100) else { throw unsupported }
                var updated = try Self.registerObject(g, objectID: 100, top: 232, uuid: Self.freshUUID(), slot: 44)
                let uuids = (0..<16).map { _ in Self.freshUUID() }
                for step in [24, 16] {
                    guard let top = Self.registryEntries(updated, 20, step).last, top.id == 232 else { throw unsupported }
                    var entries = [UInt8]()
                    for (k, uuid) in uuids.enumerated() {
                        entries += Self.le([20, 236 + 4 * k]) + (step == 24 ? uuid : Self.timeFields(uuid))
                    }
                    updated.insert(contentsOf: entries, at: top.at + step)
                }
                guard updated.count == g.count + 680 else { throw unsupported }
                chunk = Array(chunk.prefix(Self.recordHeader)) + updated
            }
            Self.put32(&chunk, 28, chunk.count - Self.recordHeader)
            out += chunk
            if i == last { out += spare }
            if i == run[pos] { out += row(D.arrange, 104) }
            if i == tail.end { out += sequence + D.marker + end }
        }
        Self.put32(&out, 16, out.count - Self.bodyStart)
        var next = try LogicProjectData(bytes: out)
        next.renumberTrackRuns()
        next = try LogicProjectData(bytes: next.bytes)
        try next.syncSongRowCount()
        try next.syncRegionTracks()
        try next.selectTrack(104, flagged: true)
        try next.syncIndexPlaces()
        guard next.externalMIDIState() == "Logic Pro Virtual Out|1|" + name else { throw unsupported }
        self = next
    }

    func externalMIDIState() -> String? {
        func object(_ id: Int, _ type: Int) -> Record? {
            let hits = records.filter { $0.tag == Env.tag && $0.payloadSize >= 20 && Self.u32(bytes, $0.payload + 16) == id }
            guard hits.count == 1, let r = hits.first, Self.u32(bytes, r.payload) == type else { return nil }
            return r
        }
        guard let device = object(100, 496), device.payloadSize >= 181,
              Self.u16(bytes, device.payload + 158) == 21,
              bytes[(device.payload + 160)..<(device.payload + 181)].elementsEqual("Logic Pro Virtual Out".utf8),
              let channel = object(104, 468), channel.payloadSize >= 244,
              Self.u32(bytes, channel.end - 6) == 100, Self.u16(bytes, channel.end - 84) == 0,
              let index = try? indexTable(), let run = try? arrangeRun(), let flat = try? flatRun(run),
              run.filter({ rowObject(records[$0]) == 104 }).count == 1,
              flat.prefix(16).map({ rowObject(records[$0]) }) == Array(stride(from: 104, through: 164, by: 4))
        else { return nil }
        let n = Self.u16(bytes, channel.payload + 158), start = channel.payload + 160
        let table = Array(bytes[records[index].payload..<records[index].end])
        let entries = Self.tableEntries(table).filter { $0.id == 104 }
        let sequences = indexedSequences(sequenceTriples(), table: records[index])
        guard entries.count == 1, let entry = entries.first, entry.index == 1,
              sequences.filter({ $0.slot == entry.slot }).count == 1,
              channel.payloadSize == 244 + n + n % 2,
              let name = String(bytes: bytes[start..<(start + n)], encoding: .utf8),
              (try? soundEntry(table, sequences, 104)) == true else { return nil }
        return "Logic Pro Virtual Out|1|" + name
    }
}
