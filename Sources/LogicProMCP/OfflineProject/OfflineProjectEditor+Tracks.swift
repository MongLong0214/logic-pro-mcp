// Ported from logicxkit (https://github.com/phierceweb/logicxkit, Apache-2.0), modified.
// Source: src/logicxkit/logic/services/arrange/environment.py and names.py at 6713ad3.
import Foundation

/// #1906 phase 3: track names and colours in a closed project.
///
/// A track is the Environment object (`ivnE`) its mixer channel is bound to: the channel's own
/// UUID (the last 48 to 32 bytes of a class-7 `OCuA`) is the object's last 16 bytes. In the object:
/// +16 the object id, +45 bit 0 "the name is the user's", +155 the colour (a palette index),
/// +158 the name's byte length then the UTF-8 name padded to an even length. A rename changes the
/// record's length and nothing after the name moves within it. Logic's own rename and recolour
/// change only these fields (logicxkit's measurements, Logic 12.3.1 to 13.0).
extension LogicProjectData {
    enum Env {
        static let tag = "ivnE"
        static let objectIDAt = 16, stateAt = 45, namedBit: UInt8 = 1, colourAt = 155, nameAt = 158
        static let uuidLength = 16, nameMax = 127
        /// The channel-object type word (`+0`'s low half) by the record's class version.
        static let channelTypes: [Int: Set<Int>] = [11: [1728], 12: [1312, 1760, 1800]]
    }

    struct TrackObject: Equatable {
        let objectID: Int
        let name: String?
        let colour: Int
        let uuid: [UInt8]
        let record: Record
    }

    func recordClass(_ r: Record) -> Int { Self.u16(bytes, r.start + 4) }

    /// Every channel-type Environment object with a name field.
    func trackObjects() -> [TrackObject] {
        records.compactMap { r in
            guard r.tag == Env.tag, let types = Env.channelTypes[recordClass(r)],
                  r.payloadSize > Env.nameAt + 2 + Env.uuidLength,
                  types.contains(Self.u32(bytes, r.payload) & 0xFFFF) else { return nil }
            let p = r.payload, n = Self.u16(bytes, p + Env.nameAt)
            guard n > 0, Env.nameAt + 2 + n <= r.payloadSize else { return nil }
            let raw = Array(bytes[(p + Env.nameAt + 2)..<(p + Env.nameAt + 2 + n)])
            return TrackObject(objectID: Self.u32(bytes, p + Env.objectIDAt),
                               name: String(bytes: raw, encoding: .utf8), colour: Int(bytes[p + Env.colourAt]),
                               uuid: Array(bytes[(r.end - Env.uuidLength)..<r.end]), record: r)
        }
    }

    /// The one track object the in-use channel `label` is bound to.
    func trackObject(forChannel label: String) throws -> TrackObject {
        try trackObject(boundTo: routedChannel(label))
    }

    /// The one track object of the in-use channel with this UUID. A label can stand twice: Logic numbers a new folder's
    /// strip by its localized type name and saves the English one, so a leftover "Sub 1" does not stop a second (#969).
    func trackObject(uuid: [UInt8]) throws -> TrackObject {
        try trackObject(boundTo: routedChannel(uuid: uuid))
    }

    private func trackObject(boundTo channel: RoutedChannel) throws -> TrackObject {
        let own = channel.own, label = channel.label
        guard own.contains(where: { $0 != 0 }) else {
            throw Failure.outOfRange("channel \(label) is bound to no track object")
        }
        let hits = trackObjects().filter { $0.uuid == own }
        guard hits.count == 1, let one = hits.first else {
            throw Failure.outOfRange("channel \(label) is bound to \(hits.count) track objects; edit its track in Logic")
        }
        return one
    }

    /// `name` as the bytes to store: 1-127 bytes of UTF-8, no control character, line separator
    /// or direction control, and at least one visible character.
    static func trackNameBytes(_ name: String) throws -> [UInt8] {
        let bytes = Array(name.utf8)
        let turnsTheLine: Set<UInt32> = [0x2028, 0x2029, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069]
        let blank: Set<UInt32> = [0x115F, 0x1160, 0x3164, 0xFFA0, 0x2800]
        let scalars = name.unicodeScalars
        let control = scalars.contains { $0.value < 32 || (127..<160).contains($0.value) }
        guard !bytes.isEmpty, bytes.count <= Env.nameMax, !control else {
            throw Failure.outOfRange("a track name is 1-\(Env.nameMax) bytes of UTF-8 with no control character")
        }
        let invisible = scalars.allSatisfy { s in
            if blank.contains(s.value) { return true }
            switch s.properties.generalCategory {
            case .spaceSeparator, .lineSeparator, .paragraphSeparator, .control, .format, .surrogate, .privateUse, .unassigned:
                return true
            default: return false
            }
        }
        guard !scalars.contains(where: { turnsTheLine.contains($0.value) }), !invisible else {
            throw Failure.outOfRange("a track name needs a visible character and takes no line separator or direction control")
        }
        return bytes
    }

    /// Renames the track bound to channel `label`: the name field and the user-named bit.
    mutating func renameTrack(_ label: String, to name: String) throws {
        let encoded = try Self.trackNameBytes(name)
        let object = try trackObject(forChannel: label)
        let r = object.record
        var payload = Array(bytes[r.payload..<r.end])
        let n = Self.u16(payload, Env.nameAt)
        let oldField = n + (n % 2)
        let field = encoded + (encoded.count % 2 == 1 ? [0] : [])
        payload.replaceSubrange((Env.nameAt + 2)..<(Env.nameAt + 2 + oldField), with: field)
        payload[Env.nameAt] = UInt8(encoded.count & 0xFF)
        payload[Env.nameAt + 1] = UInt8(encoded.count >> 8)
        payload[Env.stateAt] |= Env.namedBit
        self = try replacingPayload(of: r, with: payload)
    }

    /// Recolours the track bound to channel `label` (a palette index 0-255).
    mutating func setTrackColour(_ label: String, _ colour: Int) throws {
        try setTrackColour(of: trackObject(forChannel: label), colour)
    }

    mutating func setTrackColour(of object: TrackObject, _ colour: Int) throws {
        guard (0...255).contains(colour) else { throw Failure.outOfRange("a track colour is a palette index 0-255") }
        bytes[object.record.payload + Env.colourAt] = UInt8(colour)
    }
}

/// Track and plug-in edits not ported yet: refused (State C, `not_implemented`, nothing written)
/// rather than guessed.
extension OfflineProjectEditor {
    static let unconfirmedTrackFields: [String: String] = [
        "track_delete": "track_delete accepts only a channel label. Deleting by another selector or with additional options is unconfirmed.",
        "midi_effect": "no measured format: logicxkit lists MIDI effects but refuses to add them, and no Logic-written MIDI effect slot block has been measured to copy",
    ]
}

extension LogicProjectData {
    // Logic 13.0.1 gone-t01 ... gone-t04. Only the Arrange row goes away for
    // an instrument. An empty audio track also releases the channel and object,
    // leaving the flat row and sequence triple available for reuse.
    mutating func deleteTrack(_ label: String) throws {
        let channel = try routedChannel(label), object = try trackObject(forChannel: label)
        let id = object.objectID, audio = label.hasPrefix("Audio ")
        let run = try arrangeRun(), rows = arrangeRows(run), flat = try flatRun(run)
        func refusal(_ why: String) -> Failure { .outOfRange("track_delete \(label): \(why)") }
        guard fileFormat == 2514 else { throw refusal("file format \(fileFormat), expected 2514") }
        guard channel.isClass7 else { throw refusal("not a class-7 strip") }
        guard audio || label.hasPrefix("Inst ") else { throw refusal("not an audio or instrument channel") }
        guard run.count > 2 else { throw refusal("no surviving track") }
        let matches = rows.filter { $0.objectID == id }
        guard matches.count == 1 else { throw refusal("object \(id) has \(matches.count) Arrange rows") }
        guard let pos = rows.firstIndex(where: { $0.label == label && $0.objectID == id }), pos < rows.count - 1
        else { throw refusal("no editable Arrange row for object \(id)") }
        let flatCount = flat.filter { rowObject(records[$0]) == id }.count
        guard flatCount == 1 else { throw refusal("object \(id) has \(flatCount) mixer rows") }
        guard rows[pos + 1].depth <= rows[pos].depth else { throw refusal("row has stack members") }
        let objects = trackObjects().filter { $0.objectID == id }
        guard objects.count == 1 else { throw refusal("\(objects.count) Environment objects with id \(id)") }
        let channels = routedChannels()
        guard channels.filter({ $0.own == channel.own }).count == 1 else { throw refusal("shared strip UUID") }
        let registries = records.filter { $0.tag == Registry.tag }
        guard registries.count == 1, let registry = registries.first else { throw refusal("\(registries.count) registries") }
        guard registry.payloadSize > Registry.row2At + 4 else { throw refusal("short registry (\(registry.payloadSize) bytes)") }
        guard let song = sequenceTriples().first(where: { $0.start < run[pos] && $0.end > run[pos] })
        else { throw refusal("no song enclosing row \(pos)") }
        guard records[song.start].payloadSize >= TrackAdd.rowCountFromEnd else { throw refusal("short song header") }
        let size = Self.u32(bytes, records[song.start].end - TrackAdd.rowCountFromEnd)
        guard size == TrackAdd.rowUnit * run.count else { throw refusal("song row size \(size) for \(run.count) rows") }
        try requireEmptyTrack(id, song: records[song.end], objects: rows.map(\.objectID))
        if rows[pos].depth != 0 {
            guard audio, rows[pos].depth == 1,
                  Self.trackStacks(rows).contains(where: { $0.summing && $0.members.count > 1 && $0.members.contains(rows[pos].key) })
            else { throw refusal("unsupported stack membership at depth \(rows[pos].depth)") }
        }
        let table = records[try indexTable()]
        let linked = Self.tableEntries(Array(bytes[table.payload..<table.end])).filter { $0.id == id }
        guard linked.count == 1, let slot = linked.first?.slot else { throw refusal("\(linked.count) index entries for object \(id)") }
        // The automation sequence title varies with Logic's locale. The object
        // and index are relative to the end (309 bytes in English, 313 in Korean).
        let triples = indexedSequences(sequenceTriples(), table: table).filter { $0.slot == slot }
        guard triples.count == 1, let triple = triples.first else { throw refusal("\(triples.count) sequences for slot \(slot)") }
        let seq = records[triple.start]
        let shift = try sequenceShift(seq)
        guard bytes[seq.start + TrackAdd.groupKindAt] != TrackAdd.groupKind else { throw refusal("group sequence at slot \(slot)") }
        guard seq.payloadSize == 309 + shift else { throw refusal("sequence size \(seq.payloadSize), expected \(309 + shift)") }
        let bound = Self.u16(bytes, seq.payload + TrackAdd.seqObjectAt + shift)
        guard bound == id else { throw refusal("sequence points to object \(bound), expected \(id)") }
        let remaining = rows.filter { $0.objectID != id }
        let old = Self.u32(bytes, registry.payload + Registry.objectAt)
        let selection = old == id ? remaining[min(pos, remaining.count - 2)].objectID : old
        guard let chosen = remaining.first(where: { $0.objectID == selection })?.label else { throw refusal("unresolved surviving selection \(selection)") }

        var out = bytes
        var removed = [records[run[pos]]]
        if audio {
            let strips = records.filter { isMixerRecord($0) && $0.owner == channel.owner }
            let payload = Array(bytes[registry.payload..<registry.end])
            let entries = Self.registryRun(payload, TrackAdd.objectType, TrackAdd.uuidStride).filter { Self.u32(payload, $0 + 4) == id }
            guard entries.count == 1, let entry = entries.first else { throw refusal("\(entries.count) registry entries for \(id)") }
            guard entry + 24 <= payload.count else { throw refusal("truncated registry entry for \(id)") }
            guard payload[(entry + 8)..<(entry + 24)].contains(where: { $0 != 0 }) else { throw refusal("empty registry UUID for \(id)") }
            guard strips.count == 1, let strip = strips.first else { throw refusal("\(strips.count) mixer records") }
            guard strip.payloadSize == TrackAdd.bareStub else { throw refusal("strip size \(strip.payloadSize), expected \(TrackAdd.bareStub)") }
            guard !records.contains(where: { $0.tag == "UCuA" && $0.owner == channel.owner })
            else { throw refusal("strip has a UCuA record") }
            if let other = channels.first(where: { $0.destination == channel.own || $0.input == channel.own }) {
                throw refusal("referenced by \(other.label)")
            }
            let outputs = channels.filter { $0.label == "Output 1-2" }
            guard outputs.count == 1, let output = outputs.first else { throw refusal("\(outputs.count) Output 1-2 strips") }
            guard output.own.contains(where: { $0 != 0 }) else { throw refusal("empty Output 1-2 UUID") }
            let zero = [UInt8](repeating: 0, count: 16)
            let name = "Input \(channel.owner + 1)"
            let inputs = channels.filter { $0.label == name }
            let inputWord: Int, inputUUID: [UInt8]
            if inputs.isEmpty, label == "Audio \(channel.owner + 1)",
               records.filter(isChannelCountRecord).count == 1, let count = deviceInputs(), channel.owner >= count {
                // gone-t01 ... t04: unused audio strips beyond the interface
                // have no input (0xffff and a zero UUID). Never invent an input.
                inputWord = Route.noRoute
                inputUUID = zero
            } else {
                guard inputs.count == 1, let input = inputs.first else { throw refusal("\(inputs.count) \(name) strips") }
                guard input.own != zero else { throw refusal("empty \(name) UUID") }
                inputWord = channel.owner
                inputUUID = input.own
            }
            let at = registry.payload + entry + 8
            out.replaceSubrange(at..<(at + 16), with: zero)
            Self.put16(&out, strip.payload + Channel.inUseAt, 0)
            out[strip.payload + 81] = 8
            Self.put16(&out, strip.payload + Route.outputWordAt, 0)
            Self.put16(&out, strip.payload + Route.inputWordAt, inputWord)
            out.replaceSubrange((strip.end - 48)..<strip.end, with: zero + output.own + inputUUID)
            removed.append(object.record)
        }
        for r in removed.sorted(by: { $0.start > $1.start }) { out.removeSubrange(r.start..<r.end) }
        Self.put32(&out, 0x10, out.count - Self.bodyStart)
        var next = try LogicProjectData(bytes: out)
        next.renumberTrackRuns()
        try next.syncSongRowCount()
        try next.syncRegionTracks()
        try next.selectTrack(selection, flagged: !chosen.hasPrefix("Audio "))
        guard next.arrangeRows(try next.arrangeRun()).map(\.objectID) == remaining.map(\.objectID) else { throw refusal("surviving Arrange order changed") }
        self = next
    }
}
