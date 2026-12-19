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
        let own = try routedChannel(label).own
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
        guard (0...255).contains(colour) else { throw Failure.outOfRange("a track colour is a palette index 0-255") }
        let object = try trackObject(forChannel: label)
        bytes[object.record.payload + Env.colourAt] = UInt8(colour)
    }
}

/// Track and plug-in edits not ported yet: refused (State C, `not_implemented`, nothing written)
/// rather than guessed.
extension OfflineProjectEditor {
    static let unconfirmedTrackFields: [String: String] = [
        "track_create": "creating a track (cloning the records Logic wrote for one) is not ported to this editor yet",
        "track_duplicate": "duplicating a track (cloning the records Logic wrote for one) is not ported to this editor yet",
        "track_delete": "no measured format for deleting a track exists: removing exactly its records, and keeping stacks and the last remaining track consistent, has never been confirmed on a Logic save",
        "track_sort": "reordering tracks (the karT arrange list, its stacks and region track words) is not ported to this editor yet",
        "track_stack": "creating a track stack is not ported to this editor yet",
        "plugin_remove": "removing a plug-in slot block Logic wrote (with its automation lanes and Smart Controls) is not ported to this editor yet",
        "plugin_replace": "replacing a plug-in with a slot block Logic wrote (a donor) is not ported to this editor yet",
        "plugin_insert": "plug-in blocks are never synthesized (#1906 rule): an insert copies a slot block Logic wrote (a donor), and that copy is not ported to this editor yet",
        "instrument": "plug-in blocks are never synthesized (#1906 rule): setting an instrument copies a slot block Logic wrote (a donor), and that copy is not ported to this editor yet",
        "midi_effect": "MIDI effect slots have no measured format; inserting or removing one is refused",
    ]
}
