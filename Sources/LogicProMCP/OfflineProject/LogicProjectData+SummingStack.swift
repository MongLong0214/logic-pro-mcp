import Foundation

/// A summing stack of tracks at the top level: a port of logicxkit's `stack_summing` and
/// `stack_reuse` (Apache-2.0), measured there on Logic's own Track > Create Track Stack (Summing)
/// and on Logic's saves of what they write.
///
/// The header is an aux track, on the lowest `Aux` strip out of use or on one inserted after the
/// highest, fed from the lowest bus nothing uses. Every member outputs to that bus. The stack
/// outputs where every member did, or to Output 1-2 when they differed. Members that are the only
/// channels on a bus get no new aux: the bus's own becomes the main track, under its own name.
extension LogicProjectData {
    enum SummingStack {
        static let rowWordAt = 52, countAuxAt = 32, icon = 0x1224, sequenceWord = 360, sequenceKind: UInt8 = 5
        static let unity: UInt8 = 90, unityAt = [85, 119], freshZeroAt = 94, afterNameAt = [10, 12]
        static let stereo: [(Int, UInt8)] = [(78, 215), (86, 1), (123, 2)]
        /// How the own UUID of a bus nothing has used starts: ee000000-0000-8000-8005-<bus, from 0>.
        static let placeholder: [UInt8] = [0xEE, 0, 0, 0, 0, 0, 0x80, 0, 0x80]
        /// Logic Pro 12.3.1's summing stack on a blank project (logicxkit
        /// `data/logic/stack-summing-12.3.1.json`) and its strip (`aux-track-12.3.1.json`):
        /// Logic-written bytes, re-stamped on use.
        static let object = "69766e450c001400000068000000ffffffffffffffff020000000200d50100000000000008070000000000000000000000000000680000000000000000000000000000003eff000000000000000000000100000000000000000000000000ffffffff00010000000000000000000000000000000001117501190040009b010400000000004000000000000000000000000000000000000807000000000000000000000000000000000000000000000000000000000000000024120000000000100000050053756d203100090000ff0001000000000200fa0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000010000000000000000000000000000000600000000068a0000000000000000007f017f000000000000000000000000000000000000000000000000000000000000000000000000000000000000000003b2105d36ae6711f1b6a4d9fb036a729f"
        static let row = "6b61725406001700000004000000ffffffff000000000200000002003a00000000000000010001000000000068000000000000000000000000000000b2105b6aae6711f1b59826eed11f703ae00010400000500700005007000000000000"
        static let flatRow = "6b61725406001700000008000000ffffffff050000000200000002003a00000000000000010014000000000068000000000000000000000000000000b2106236ae6711f18ec3ab3491f0fa6200001000000000000000000000000000ff00"
        static let strip = "4f43754107000e0000002400000008000000ffffffff020000000200c900000000000000f8000000420000000000351200000000f80000000000010001010000020002000200000000000000000000000000000000000000000000000000000020417578203100000000000000000000abf5d7cf00000000005a0100004000000000010000000000000000000000000000000000001000000000005a06007f0200000000000000000000000000000000000000000000000000000000ffb2105d36ae6711f1b6a4d9fb036a729fee00000000008000800c000000000000b2105bc4ae6711f185dde41e6af36388"
    }

    /// `members`: object ids of tracks at the top level, none of them a stack's header.
    mutating func addSummingStack(name: String, members: [Int], rows: [ArrangeRow], stacks: [TrackStack]) throws {
        try requireSupportedFormat()
        let chans = routedChannels()
        guard Set(records.filter { isMixerRecord($0) }.map { recordClass($0) }) == [Route.mixerClass] else {
            throw Failure.outOfRange("a summing stack needs class-7 channel records; open and save the project in Logic 13 first")
        }
        let wanted = Set(members)
        let ordered = rows.map(\.objectID).filter { wanted.contains($0) }
        guard !stacks.contains(where: { wanted.contains($0.objectID) }) else {
            throw Failure.outOfRange("a stack inside a summing stack is not supported offline")
        }
        let owners = boundOwners(chans)
        let feeders = try ordered.map { id -> RoutedChannel in
            guard let o = owners[id], let c = chans.first(where: { $0.owner == o }),
                  c.label.hasPrefix("Audio ") || c.label.hasPrefix("Inst ") else {
                throw Failure.outOfRange("only audio and software instrument tracks go into a summing stack offline")
            }
            return c
        }
        func unused(_ c: RoutedChannel) -> Bool { c.own.starts(with: SummingStack.placeholder) }

        // where every member outputs, when it is one place and not a bus still on its placeholder
        let sentTo = Set(sendsByOwner().values.flatMap { $0 }.map { "Bus \($0.bus)" })
        var target = "Output 1-2"
        if Set(feeders.map(\.destination)).count == 1,
           let shared = chans.first(where: { $0.own == feeders[0].destination && $0.own.contains { $0 != 0 } }),
           !(shared.label.hasPrefix("Bus ") && unused(shared)) {
            target = shared.label
            if target.hasPrefix("Bus ") {
                let onBus = Set(chans.filter { $0.inUse && $0.destination == shared.own }.map(\.owner))
                let fed = chans.filter { $0.inUse && $0.label.hasPrefix("Aux ") && $0.input == shared.own }
                if onBus == Set(feeders.map(\.owner)), fed.count == 1, !sentTo.contains(shared.label) {
                    return try makeMainTrack(ofAux: fed[0], name: name, bus: shared.label, members: ordered, rows: rows)
                }
            }
        }

        // the lowest bus nothing outputs to, is fed from or sends to
        let routed = Set(chans.flatMap { [$0.destination, $0.input] })
        let buses = chans.filter { $0.label.hasPrefix("Bus ") && $0.own.contains { $0 != 0 } }
            .compactMap { c in Int(c.label.dropFirst(4)).map { (number: $0, channel: c) } }.sorted { $0.number < $1.number }
        guard let bus = buses.first(where: { !routed.contains($0.channel.own) && !sentTo.contains($0.channel.label) })?.channel else {
            throw Failure.outOfRange("every bus is in use; a summing stack needs a free one")
        }

        let colour = trackObjects().first { $0.objectID == ordered[0] }?.colour ?? Int(TrackAdd.defaultColour)
        let aux = try addAux(name: name, members: ordered, colour: UInt8(colour))
        if unused(bus), let owner = routedChannels().first(where: { $0.label == bus.label })?.owner {
            let own = Self.freshUUID()
            for r in records where isMixerRecord(r) && r.owner == owner {
                bytes.replaceSubrange((r.end - 48)..<(r.end - 32), with: own)
            }
        }
        try setInput(aux, from: bus.label)      // first: an output goes only to a bus that feeds an aux
        for c in feeders { try setOutput(c.label, to: bus.label) }
        try setOutput(aux, to: target)
    }

    /// Only a never-used bus with its original placeholder can acquire a new return.
    /// Logic's send-ours and route-output-ours saves add a mixer row but no Arrange row.
    mutating func prepareReturn(for label: String) throws {
        guard label.hasPrefix("Bus ") else { return }
        let channels = routedChannels()
        let hits = channels.filter { $0.label == label }
        guard hits.count == 1, let bus = hits.first, bus.own.starts(with: SummingStack.placeholder) else { return }
        guard let number = Int(label.dropFirst(4)), (1...256).contains(number),
              bus.own == SummingStack.placeholder + [5, 0, UInt8(number - 1), 0, 0, 0, 0],
              channels.filter({ $0.own == bus.own }).count == 1 else {
            throw Failure.outOfRange("the bus placeholder does not uniquely identify this bus")
        }
        // An existing bound return needs no allocation proof. The original
        // route writer still checks the bus and the receiving Aux.
        if channels.contains(where: { $0.inUse && $0.label.hasPrefix("Aux ") && $0.input == bus.own }) { return }
        guard fileFormat == 2514,
              channels.allSatisfy({ $0.isClass7 && $0.destination != bus.own && $0.input != bus.own }),
              !sendsByOwner().values.joined().contains(where: { $0.bus == number }),
              records.filter(isChannelCountRecord).count == 1,
              deviceInputs() != nil else {
            throw Failure.outOfRange("the bus is not proved unused on a Logic 13 mixer")
        }
        let auxes = channels.filter { $0.label.hasPrefix("Aux ") }
        guard let last = auxes.last, let n = Int(last.label.dropFirst(4)),
              auxes.enumerated().allSatisfy({ $0.element.label == "Aux \($0.offset + 1)" }) else {
            throw Failure.outOfRange("the mixer has no unambiguous Aux order")
        }
        let free = auxes.first { !$0.inUse }
        if let free {
            guard stubSize(free.owner) == TrackAdd.bareStub,
                  !records.contains(where: { $0.tag == Send.tag && $0.owner == free.owner }),
                  !trackObjects().contains(where: { $0.uuid == free.own }) else {
                throw Failure.outOfRange("the unused Aux is not an empty strip")
            }
        }
        let name = free?.label ?? "Aux \(n + 1)"
        let uuid = Self.freshUUID()
        for r in records where isMixerRecord(r) && r.owner == bus.owner {
            bytes.replaceSubrange((r.end - 48)..<(r.end - 32), with: uuid)
        }
        let made = try addAux(name: name, members: [], colour: 5)
        guard made == name else { throw Failure.outOfRange("the new return has the wrong strip") }
        try setFader(made, decibels: 0)
        try setInput(made, from: label)
        try setOutput(made, to: "Output 1-2")
    }

    /// No members means a mixer-only bus return. A stack also needs a selected Arrange header.
    private mutating func addAux(name: String, members: [Int], colour: UInt8) throws -> String {
        let hdr = Self.recordHeader, encoded = try Self.trackNameBytes(name)
        let chans = routedChannels(), byOwner = Dictionary(chans.map { ($0.owner, $0) }, uniquingKeysWith: { a, _ in a })
        let objectIDs = Set(trackObjects().map(\.objectID)), owners = boundOwners(chans)
        func label(_ id: Int) -> String { owners[id].flatMap { byOwner[$0]?.label } ?? "" }
        func isAux(_ id: Int) -> Bool { label(id).hasPrefix("Aux ") }

        // the pattern: the aux track on the highest strip; with none, Logic's packaged rows
        guard let top = objectIDs.max() else { throw Failure.outOfRange("the project has no track objects") }
        let auxes = objectIDs.filter(isAux)
        let patternAux = auxes.max { owners[$0]! < owners[$1]! }
        let tableAt = try indexTable(), seqs = indexedSequences(sequenceTriples(), table: records[tableAt])
        let table = Array(bytes[records[tableAt].payload..<records[tableAt].end])
        let candidates = [patternAux ?? top] + auxes.sorted(by: >) + objectIDs.sorted(by: >)
        guard let like = try candidates.first(where: { try soundEntry(table, seqs, $0) }) else {
            throw Failure.outOfRange("no track object with an index-table entry to clone")
        }
        let run = try arrangeRun()
        var free = try freeObjectID(objectIDs, run: run)
        if free.reused { free = (try freeObjectID([], run: run).id, false) }   // taking a gone id is measured on audio tracks only
        let objectID = free.id
        let plan = try planSequence(like: like, objectID: objectID, freshWord: SummingStack.sequenceWord, kindByte: SummingStack.sequenceKind)

        let strips = chans.filter { $0.label.hasPrefix("Aux ") }.sorted { $0.owner < $1.owner }
        guard let last = strips.last, let source = chans.first(where: { $0.label == "Input 1-2" }) else {
            throw Failure.outOfRange("the mixer has no Aux strip or no Input 1-2 to place the stack's strip by")
        }
        let stub = strips.first { !$0.inUse && stubSize($0.owner) > Channel.minPayload }?.owner
        let owner = stub ?? last.owner + 1, inserting = stub == nil
        let output = chans.first { $0.label == "Output 1-2" }?.own

        // the header object: Logic's own summing header, stamped past every object
        let packaged = Self.hexBytes(SummingStack.object), p = Array(packaged[hdr...]), n = Self.u16(p, Env.nameAt)
        let stamp = records.filter { channelObjectID($0) != nil }.map { Self.u32(bytes, $0.payload + TrackAdd.stampAt) }.max() ?? 0
        var body = Array(p[..<Env.nameAt]) + [UInt8(encoded.count & 0xFF), UInt8(encoded.count >> 8)]
            + encoded + (encoded.count % 2 == 1 ? [0] : []) + Array(p[(Env.nameAt + 2 + n + n % 2)...])
        if let want = TrackAdd.objectTypeByFormat[fileFormat] {
            let have = Self.u16(body, 0)
            if have != want, TrackAdd.objectTypeByFormat.values.contains(have) {
                for at in [0, TrackAdd.secondTypeAt] { Self.put16(&body, at, Self.u16(body, at) + want - have) }
            }
        }
        let end = Env.nameAt + 2 + encoded.count + encoded.count % 2
        for at in SummingStack.afterNameAt { body[end + at] = 0 }
        Self.put32(&body, Env.objectIDAt, objectID)
        Self.put32(&body, TrackAdd.parentAt, 0)
        let plain = name.range(of: #"^(Audio|Inst|Aux) [0-9]+$"#, options: .regularExpression) != nil
        body[Env.stateAt] = plain ? 0 : Env.namedBit
        body[Rows.objectSelectedAt] = members.isEmpty ? 0 : 1
        if members.isEmpty { Self.put16(&body, TrackAdd.stampStepAt, TrackAdd.freshStep) }
        Self.put32(&body, TrackAdd.stampAt, stamp + Self.u16(p, TrackAdd.stampStepAt))
        body[Env.colourAt] = colour
        Self.put16(&body, TrackAdd.iconAt, SummingStack.icon)
        Self.put16(&body, end, owner + 1)
        let objectUUID = Self.freshUUID()
        body.replaceSubrange((body.count - Env.uuidLength)..., with: objectUUID)
        var newObject = Array(packaged[..<hdr]) + body
        Self.put32(&newObject, 28, body.count)
        Self.put16(&newObject, TrackAdd.slotAt, objectID)
        guard let lastEnv = records.lastIndex(where: { $0.tag == Env.tag }) else { throw Failure.outOfRange("no environment objects") }

        // the arrange rows: the header where the first member sat
        let runRows = run.map { raw($0) }
        func rowID(_ r: [UInt8]) -> Int { Self.u32(r, hdr + Rows.objectAt) }
        var header = Self.hexBytes(SummingStack.row)
        if patternAux != nil, let r = runRows.first(where: { rowID($0) == like }) ?? runRows.last(where: { isAux(rowID($0)) })
            ?? runRows.first(where: { rowID($0) == members.last }) { header = r }
        header[hdr + Rows.typeAt] = TrackAdd.audioRowType
        Self.put32(&header, hdr + SummingStack.rowWordAt, 0)
        let newRows = members.isEmpty ? runRows : try Self.stackRows(runRows, header: header, objectID: objectID, members: Set(members))

        // the mixer-order row
        let flat = try flatRun(run)
        let below = flat.indices.filter { k in
            let id = rowObject(records[flat[k]])
            return isAux(id) && owners[id]! < owner
        }
        let sources = flat.indices.filter { k in
            let l = label(rowObject(records[flat[k]]))
            return l.hasPrefix("Audio ") || l.hasPrefix("Inst ")
        }
        guard let flatPos = below.max() ?? (patternAux == nil ? sources.max() : flat.firstIndex { rowObject(records[$0]) == like }) else {
            throw Failure.outOfRange("the mixer-order list has no row to place the stack's strip after")
        }
        var flatRow = patternAux == nil ? Self.hexBytes(SummingStack.flatRow) : raw(flat[flatPos])
        Self.put32(&flatRow, hdr + Rows.objectAt, objectID)
        flatRow[hdr + 2] |= TrackAdd.contentFlag
        flatRow.replaceSubrange((hdr + TrackAdd.rowUUIDAt)..<(hdr + TrackAdd.rowUUIDAt + 16), with: Self.freshUUID())

        // the strip, brought into use or inserted
        func bind(_ b: inout [UInt8], routed: Bool) {
            b[hdr + TrackAdd.inUseAt] = 1
            b[hdr + TrackAdd.inUseAt + 1] = 1
            b[hdr + TrackAdd.stackIndexAt] = 0
            for (at, v) in SummingStack.stereo { b[hdr + at] = v }
            for at in SummingStack.unityAt { b[hdr + at] = SummingStack.unity }
            let e = b.count
            b.replaceSubrange((e - 48)..<(e - 32), with: objectUUID)
            if !routed { b.replaceSubrange((e - 32)..<(e - 16), with: output ?? [UInt8](repeating: 0, count: 16)) }
            b.replaceSubrange((e - 16)..<e, with: source.own)
        }
        var newStrip: [UInt8] = [], stripBefore: Int?
        if inserting {
            let number = strips.compactMap { Int($0.label.dropFirst(4)) }.max() ?? 0
            newStrip = Self.hexBytes(SummingStack.strip)
            for (at, v) in try projectWords() { Self.put16(&newStrip, hdr + at, v) }
            newStrip[hdr + SummingStack.freshZeroAt] = 0
            Self.put16(&newStrip, hdr + TrackAdd.numberAt, number)
            Self.writeLabel(&newStrip, "Aux \(number + 1)")
            Self.put16(&newStrip, TrackAdd.ownerAt, owner)
            bind(&newStrip, routed: false)
            stripBefore = records.lastIndex { isChannelRecord($0) && $0.owner == last.owner }
        }

        let registryUUID = Self.freshUUID(), runSet = Set(run), memberSet = Set(members)
        var out = Array(bytes[0..<Self.bodyStart])
        out.reserveCapacity(bytes.count + 4096)
        for (i, r) in records.enumerated() {
            if runSet.contains(i) {
                if i == run[0] { for row in newRows { out += row } }
                continue
            }
            var chunk = raw(i)
            if let v = plan.decremented[i] { Self.put16(&chunk, hdr + TrackAdd.seqIndexAt + (try sequenceShift(r)), v) }
            if i == plan.tableAt {
                chunk = Array(chunk[..<hdr]) + plan.table
                Self.put32(&chunk, 28, plan.table.count)
            }
            if let id = channelObjectID(r) {
                if inserting, let bound = owners[id], bound >= owner {
                    let n = Self.u16(chunk, hdr + Env.nameAt), at = hdr + Env.nameAt + 2 + n + (n & 1)
                    Self.put16(&chunk, at, Self.u16(chunk, at) + 1)
                }
                if memberSet.contains(id) { Self.put32(&chunk, hdr + TrackAdd.parentAt, objectID) }
            } else if inserting, isChannelRecord(r), r.owner >= owner {
                chunk = Self.shiftedChannel(chunk, mixer: isMixerRecord(r), prefix: "Aux ")
            } else if !inserting, isMixerRecord(r), r.owner == owner {
                bind(&chunk, routed: chunk[(chunk.count - 32)..<(chunk.count - 16)].contains { $0 != 0 })
            } else if inserting, isChannelCountRecord(r) {
                for at in [Route.countTotalAt, SummingStack.countAuxAt] { Self.put16(&chunk, hdr + at, Self.u16(chunk, hdr + at) + 1) }
                chunk += [1, 0, 0, 0]
                Self.put32(&chunk, 28, chunk.count - hdr)
            } else if r.tag == Registry.tag {
                let g = try Self.registerObject(Array(chunk[hdr...]), objectID: objectID, top: top, uuid: registryUUID, slot: plan.slot)
                chunk = Array(chunk[..<hdr]) + g
                Self.put32(&chunk, 28, g.count)
            }
            out += chunk
            if i == stripBefore { out += newStrip }
            if i == flat[flatPos] { out += flatRow }
            if i == plan.insertAfter { for c in plan.new { out += c } }
            if i == lastEnv { out += newObject }
        }
        Self.put32(&out, 0x10, out.count - Self.bodyStart)
        var next = try LogicProjectData(bytes: out)
        next.renumberTrackRuns()
        next = try LogicProjectData(bytes: OfflinePlugins.syncKeyFlags(next.bytes))
        let shown = OfflinePlugins.shownSlots(OfflinePlugins.records(next.bytes))
        next = try LogicProjectData(bytes: OfflinePlugins.showSlots(next.bytes, shown))
        if !members.isEmpty {
            try next.syncSongRowCount()
            try next.syncRegionTracks()
            try next.selectTrack(objectID, flagged: true)
        }
        try next.syncIndexPlaces()
        self = next
        guard let made = routedChannels().first(where: { $0.owner == owner })?.label else {
            throw Failure.outOfRange("the stack's strip was not made")
        }
        return made
    }

    /// The arrange rows with `header`, made fresh, where the first member sat and the members one level deeper.
    private static func stackRows(_ rows: [[UInt8]], header: [UInt8], objectID: Int, members: Set<Int>) throws -> [[UInt8]] {
        let hdr = recordHeader
        func rowID(_ r: [UInt8]) -> Int { u32(r, hdr + Rows.objectAt) }
        guard let at = rows.firstIndex(where: { members.contains(rowID($0)) }) else { throw Failure.outOfRange("a member has no arrange row") }
        var head = header
        put32(&head, hdr + Rows.flagAt, 1)
        put32(&head, hdr + 4, 0)
        put32(&head, hdr + Rows.objectAt, objectID)
        head[hdr + Rows.depthAt] = 0
        head.replaceSubrange((hdr + TrackAdd.rowUUIDAt)..<(hdr + TrackAdd.rowUUIDAt + 16), with: freshUUID())
        head[hdr + Rows.expandedAt] = TrackAdd.expandedBit
        head[hdr + Rows.markAt] = 0
        let moved = rows.filter { members.contains(rowID($0)) }.map { row -> [UInt8] in
            var r = row
            r[hdr + Rows.depthAt] = 1
            r[hdr + Rows.expandedAt] &= ~TrackAdd.expandedBit
            return r
        }
        let stays: ([UInt8]) -> Bool = { !members.contains(rowID($0)) && rowID($0) != objectID }
        return rows[..<at].filter(stays) + [head] + moved + rows[at...].filter(stays)
    }

    /// `stack_reuse`: the aux only the members feed becomes the main track; no channel, route or
    /// sequence changes. Measured with the aux's own track, if any, at the top level and holding nothing.
    private mutating func makeMainTrack(ofAux aux: RoutedChannel, name: String, bus: String, members: [Int], rows: [ArrangeRow]) throws {
        let hdr = Self.recordHeader, header = try trackObject(forChannel: aux.label).objectID
        let table = records[try indexTable()]
        guard Self.tableEntries(Array(bytes[table.payload..<table.end])).contains(where: { $0.id == header }) else {
            throw Failure.outOfRange("\(aux.label) has no sequence of its own: what Logic makes of it as a stack's main track is not measured")
        }
        if let k = rows.firstIndex(where: { $0.objectID == header }),
           rows[k].depth > 0 || (k + 1 < rows.count && rows[k + 1].depth > rows[k].depth) {
            throw Failure.outOfRange("only the members feed \(bus), and \(aux.label)'s own track sits inside a stack or heads one: what Logic does then is not measured")
        }
        let run = try arrangeRun(), runRows = run.map { raw($0) }
        let own = runRows.first { Self.u32($0, hdr + Rows.objectAt) == header }
        let newRows = try Self.stackRows(runRows, header: own ?? Self.hexBytes(SummingStack.row), objectID: header, members: Set(members))
        let colour = trackObjects().first { $0.objectID == members[0] }?.colour ?? Int(TrackAdd.defaultColour), runSet = Set(run)
        var out = Array(bytes[0..<Self.bodyStart])
        for (i, r) in records.enumerated() {
            if runSet.contains(i) {
                if i == run[0] { for row in newRows { out += row } }
                continue
            }
            var chunk = raw(i)
            if let id = channelObjectID(r) {
                if members.contains(id) { Self.put32(&chunk, hdr + TrackAdd.parentAt, header) }
                if id == header { chunk[hdr + Env.colourAt] = UInt8(colour) }
            }
            out += chunk
        }
        Self.put32(&out, 0x10, out.count - Self.bodyStart)
        var next = try LogicProjectData(bytes: out)
        next.renumberTrackRuns()
        try next.syncSongRowCount()
        try next.syncRegionTracks()
        try next.renameTrack(aux.label, to: name)
        try next.selectTrack(header, flagged: true)
        self = next
    }
}
