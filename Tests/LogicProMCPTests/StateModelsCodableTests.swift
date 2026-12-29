import Foundation
import Testing
@testable import LogicProMCP

// WS8b (AC5) — wire-format round-trip lock for the `State/StateModels.swift`
// Codable value types. Every model that crosses the JSON wire is encoded,
// decoded, and re-encoded; the two encodings must be byte-identical (a stable
// round-trip that needs no `Equatable`). This pins the wire shape so a field
// rename, a CodingKeys drift, or a custom (de)coder regression fails loudly.
// Also covers the two decode-time back-compat contracts (MarkerState omitted
// positionSource → .unknown; TrackState omitted placeholder → nil) and the
// snake_case CodingKeys on ChannelStripState.
@Suite("StateModels Codable round-trip")
struct StateModelsCodableTests {
    private func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    private func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    /// encode(x) == encode(decode(encode(x))) — a stable wire round-trip without
    /// requiring the type to be Equatable.
    private func assertRoundTrips<T: Codable>(_ value: T, _ label: String) throws {
        let e = encoder()
        let first = try e.encode(value)
        let decoded = try decoder().decode(T.self, from: first)
        let second = try e.encode(decoded)
        #expect(first == second, "\(label): re-encoded wire bytes drifted across a decode round-trip")
    }

    private func string(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

    @Test func onlyObservedValuesReachTheWire() throws {
        func object(_ value: some Encodable) throws -> [String: Any] {
            let data = try encoder().encode(value)
            return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        let partial = try JSONDecoder().decode(TransportState.self, from: Data(#"{"lastUpdated":42,"isPlaying":false}"#.utf8))
        #expect(partial.lastUpdated == .distantPast)
        let cold = try object(TransportState())
        for key in ["isPlaying", "isRecording", "tempo", "position", "timePosition", "isCycleEnabled", "sampleRate"] {
            #expect(cold[key] == nil)
        }
        let read = try object(TransportState(observedCycleEnabled: false, observedTempo: 120,
            positionReadback: .init(value: "1.1.1.1", observedComponents: TransportPositionComponent.allCases),
            timePosition: "00:00:00.000", lastUpdated: Date()))
        for key in ["isPlaying", "isRecording", "isCycleEnabled"] {
            let value = try #require(read[key] as? Bool)
            #expect(!value)
        }
        #expect(read["tempo"] as? Double == 120)
        #expect(read["position"] as? String == "1.1.1.1")
        #expect(read["timePosition"] as? String == "00:00:00.000")
        #expect(read["sampleRate"] == nil)
        var track = TrackState(id: 0, name: "Bass", type: .audio, selectionUnread: true, panObserved: false)
        let row = try object(track)
        for key in ["isSelected", "pan", "automationMode"] { #expect(row[key] == nil) }
        try assertRoundTrips(track, "unread")
        track.selectionUnread = false
        track.panObserved = true
        track.automationMode = .off
        let known = try object(track)
        let selected = try #require(known["isSelected"] as? Bool)
        #expect(!selected)
        #expect(known["pan"] as? Double == 0)
        #expect(known["automationMode"] as? String == "off")
        let strip = try object(ChannelStripState(trackIndex: 0))
        #expect(strip["eqEnabled"] == nil)
        #expect(strip["pan"] == nil)
        let centred = try object(ChannelStripState(trackIndex: 0, pan: 0))
        #expect(centred["pan"] as? Double == 0)
        let info = try object(ProjectInfo())
        for key in ["tempo", "timeSignature", "trackCount", "bitDepth"] { #expect(info[key] == nil) }
    }

    @Test func transportStateRoundTrips() throws {
        try assertRoundTrips(
            TransportState(isPlaying: true, isRecording: false, observedCycleEnabled: false,
                tempo: 128.5, observedTempo: 128.5, position: "5.2.1.1",
                positionReadback: .init(value: "5.2.1.1", observedComponents: TransportPositionComponent.allCases),
                lastUpdated: Date()),
            "TransportState"
        )
    }

    @Test func trackStateRoundTrips() throws {
        try assertRoundTrips(
            TrackState(id: 3, name: "Bass", type: .softwareInstrument, isMuted: true, levelDB: "-3.0", color: "#FF0000"),
            "TrackState (real row)"
        )
        try assertRoundTrips(
            TrackState(id: 0, name: "Track 1", type: .audio, placeholder: true),
            "TrackState (placeholder row)"
        )
    }

    /// #448's two fields, carried as VALUES rather than as absences.
    ///
    /// The round-trip above leaves both `nil`, and `nil` is omitted on both sides — so it would pass
    /// unchanged if the keys were misspelled or dropped from `CodingKeys`. Only a row that sets them
    /// tests the wire. Found by blind review of the commit that added them.
    @Test func trackStackFieldsSurviveTheWire() throws {
        let stackRow = TrackState(
            id: 0, name: "Absolute Zero", type: .softwareInstrument,
            isStackHeader: true, stackCollapsed: true
        )
        try assertRoundTrips(stackRow, "TrackState (stack header row)")
        let wire = string(try encoder().encode(stackRow))
        #expect(wire.contains("\"is_stack_header\":true"))
        #expect(wire.contains("\"stack_collapsed\":true"))
        #expect(!wire.contains("\"isStackHeader\""))
        #expect(!wire.contains("\"stackCollapsed\""))

        // `false` has to reach the wire as `false`. Pinning only `true` would pass an encoder that
        // dropped `false` the way it drops `nil` — and a consumer reading an absent key cannot tell
        // "this stack is open" from "this row was never examined", which is the whole distinction.
        let openStack = string(try encoder().encode(TrackState(
            id: 0, name: "Absolute Zero", type: .softwareInstrument,
            isStackHeader: true, stackCollapsed: false)))
        #expect(openStack.contains("\"is_stack_header\":true"))
        #expect(openStack.contains("\"stack_collapsed\":false"))

        // A plain row must not emit the keys at all: an omitted key is how a consumer tells "not
        // examined" from `false`, and an always-present `false` would erase that difference.
        let plain = string(try encoder().encode(TrackState(id: 1, name: "Studio Grand", type: .audio)))
        #expect(!plain.contains("is_stack_header"))
        #expect(!plain.contains("stack_collapsed"))
    }

    @Test func channelStripStateUsesSnakeCaseCodingKeys() throws {
        let strip = ChannelStripState(
            trackIndex: 2,
            levelDB: "-6.0",
            pan: 0.25,
            sends: [SendState(index: 0, destination: "Bus 1", levelDB: "-6.0", isPreFader: false)],
            plugins: [PluginSlotState(index: 0, name: "Gain", isBypassed: false)],
            pluginsSource: "ax",
            pluginsReadError: nil
        )
        try assertRoundTrips(strip, "ChannelStripState")
        let wire = string(try encoder().encode(strip))
        // CodingKeys map two fields to snake_case; the wire must use them.
        #expect(wire.contains("\"plugins_source\""))
        #expect(!wire.contains("\"pluginsSource\""))
    }

    @Test func channelStripOutputObservationKeepsUnknownSeparateFromNoSlot() throws {
        var observed = ChannelStripState(trackIndex: 2, output: "Stereo Output")
        observed.outputObservation = .init(
            state: .observedDestination, destination: "Stereo Output")
        try assertRoundTrips(observed, "ChannelStripState (observed output destination)")
        let observedWire = string(try encoder().encode(observed))
        #expect(observedWire.contains("\"output_observation\""))
        #expect(observedWire.contains("\"state\":\"observed_destination\""))
        #expect(observedWire.contains("\"destination\":\"Stereo Output\""))

        var noSlot = ChannelStripState(trackIndex: 20)
        noSlot.outputObservation = .init(state: .noSlot, destination: nil)
        let noSlotWire = string(try encoder().encode(noSlot))
        #expect(noSlotWire.contains("\"state\":\"no_slot\""))
        #expect(!noSlotWire.contains("\"destination\""))

        let legacy = #"{"trackIndex":0,"level_db":"0.0","pan":0,"eqEnabled":false,"plugins":[]}"#
        let decoded = try decoder().decode(ChannelStripState.self, from: Data(legacy.utf8))
        #expect(decoded.outputObservation == nil,
                "an old missing field is not positive no-output-slot evidence")
    }

    @Test func sendLevelComesOnlyFromTheDisplay() throws {
        var slot = SendSlotObservation(ordinal: 0, state: .occupiedUnknownDestination, levelRaw: 0.5)
        for (label, expected) in [("−6,0 dB", "-6.0"), ("-∞", "-∞"), ("unreadable", nil), (nil, nil)] as [(String?, String?)] {
            slot.levelDescription = label
            let wire = try #require(JSONSerialization.jsonObject(with: encoder().encode(slot)) as? [String: Any])
            #expect(wire["level_db"] as? String == expected)
            let hasLevel = wire.keys.contains("level_db")
            if expected != nil { #expect(hasLevel) } else { #expect(!hasLevel) }
        }
    }

    @Test func sendAndPluginSlotRoundTrip() throws {
        try assertRoundTrips(SendState(index: 1, destination: "Reverb", levelDB: "-∞", isPreFader: true), "SendState")
        try assertRoundTrips(PluginSlotState(index: 2, name: "Channel EQ", isBypassed: true), "PluginSlotState")
    }

    /// #291's `send_slots`, carried as VALUES so the keys are on the wire. `sends` stays absent
    /// beside it: occupancy is not a send list, and the two must not be confused by a consumer.
    ///
    /// Kills: renaming any of the four snake_case keys, or dropping `sendSlots` from CodingKeys.
    @Test func channelStripSendSlotsUseSnakeCaseKeys() throws {
        var strip = ChannelStripState(trackIndex: 3)
        strip.sendSlots = [
            SendSlotObservation(ordinal: 0, state: .occupiedUnknownDestination, levelRaw: 0.5, levelDescription: "-6.0 dB"),
            SendSlotObservation(ordinal: 1, state: .observedEmpty),
            SendSlotObservation(ordinal: 2, state: .unreadable),
        ]
        try assertRoundTrips(strip, "ChannelStripState (send slots)")
        let wire = string(try encoder().encode(strip))
        #expect(wire.contains("\"send_slots\":[{"))
        #expect(wire.contains("\"level_raw\":0.5"))
        #expect(wire.contains("\"level_description\":\"-6.0 dB\""))
        #expect(wire.contains("\"state\":\"occupied_unknown_destination\""))
        #expect(wire.contains("\"state\":\"observed_empty\""))
        #expect(wire.contains("\"state\":\"unreadable\""))
        #expect(!wire.contains("\"sendSlots\""))
        #expect(!wire.contains("\"levelRaw\""))
        #expect(!wire.contains("\"sends\""))
        let decoded = try decoder().decode(ChannelStripState.self, from: try encoder().encode(strip))
        #expect(decoded.sendSlots == strip.sendSlots)
        #expect(decoded.sends == nil)
    }

    /// A payload written before the field existed decodes with `sendSlots == nil`, and an empty
    /// list on the wire stays an empty list: "nobody looked" and "looked, none" survive the wire
    /// as different values.
    ///
    /// Kills: defaulting a missing key to `[]`.
    @Test func channelStripOmittedSendSlotsDecodesAsNil() throws {
        let legacy = #"{"trackIndex":0,"level_db":"0.0","pan":0,"eqEnabled":false,"plugins":[]}"#
        let strip = try decoder().decode(ChannelStripState.self, from: Data(legacy.utf8))
        #expect(strip.sendSlots == nil)
        let empty = #"{"trackIndex":0,"level_db":"0.0","pan":0,"eqEnabled":false,"plugins":[],"send_slots":[]}"#
        let read = try decoder().decode(ChannelStripState.self, from: Data(empty.utf8))
        #expect(read.sendSlots == [])
        #expect(string(try encoder().encode(read)).contains("\"send_slots\":[]"))
        #expect(!string(try encoder().encode(strip)).contains("send_slots"))
    }

    /// The four occupancy states are the wire contract ADR-008 section 5's endpoint-and-edge-observations requirement names; a rename would change
    /// what every consumer of `send_slots` reads.
    @Test func sendSlotStateRawValuesAreStable() {
        #expect(SendSlotState.observedEmpty.rawValue == "observed_empty")
        #expect(SendSlotState.occupiedUnknownDestination.rawValue == "occupied_unknown_destination")
        #expect(SendSlotState.occupiedKnownDestination.rawValue == "occupied_known_destination")
        #expect(SendSlotState.unreadable.rawValue == "unreadable")
    }

    @Test func regionStateRoundTrips() throws {
        try assertRoundTrips(
            RegionState(id: "0:1:2:Intro", name: "Intro", trackIndex: 0, startPosition: "1 1", endPosition: "2 1", length: "1 0", isLooped: true),
            "RegionState"
        )
    }

    @Test func regionInfoRoundTrips() throws {
        try assertRoundTrips(
            RegionInfo(name: "Imported MIDI", trackIndex: 1, startBar: 1, endBar: 2, kind: "midi", rawHelp: "raw"),
            "RegionInfo"
        )
    }

    @Test func projectInfoRoundTrips() throws {
        try assertRoundTrips(
            ProjectInfo(name: "Song", trackCount: 4, filePath: "/tmp/x.logicx", source: "project_file", lastSavedAgeSec: 12.0),
            "ProjectInfo"
        )
    }

    // MARK: - MCU structs made Codable in WS6/audit #25 (lock the new wire form)

    @Test func mcuConnectionStateRoundTrips() throws {
        try assertRoundTrips(
            MCUConnectionState(isConnected: true, registeredAsDevice: true, lastFeedbackAt: Date(timeIntervalSince1970: 1000), portName: "LogicProMCP-MCU-Internal"),
            "MCUConnectionState"
        )
        // nil lastFeedbackAt must round-trip too (no feedback yet).
        try assertRoundTrips(MCUConnectionState(), "MCUConnectionState (empty)")
    }

    @Test func mcuDisplayStateRoundTrips() throws {
        try assertRoundTrips(MCUDisplayState(upperRow: String(repeating: "A", count: 56), lowerRow: String(repeating: "B", count: 56)), "MCUDisplayState")
    }

    // MARK: - Enum raw-value wire lock

    @Test func enumRawValuesAreStableOnTheWire() throws {
        // The snake_case rawValues are the wire contract; a rename would break
        // every persisted snapshot and every consumer.
        #expect(TrackType.softwareInstrument.rawValue == "software_instrument")
        #expect(TrackType.externalMIDI.rawValue == "external_midi")
        #expect(AutomationMode.latch.rawValue == "latch")
        #expect(PositionSource.parser.rawValue == "parser")
    }

    // MARK: - Decode-time back-compat contracts

    @Test func markerStateOmittedPositionSourceDecodesAsUnknown() throws {
        // A v3.1.x snapshot has no positionSource field — it must decode to
        // .unknown (never a silent false .parser provenance).
        let legacy = #"{"id":2,"name":"Chorus","position":"5.1.1.1"}"#
        let marker = try decoder().decode(MarkerState.self, from: Data(legacy.utf8))
        #expect(marker.positionSource == .unknown)
        #expect(marker.id == 2)
        #expect(marker.name == "Chorus")
        // Full (new) form round-trips and preserves an explicit provenance.
        let modern = MarkerState(id: 2, name: "Chorus", position: "5.1.1.1", positionSource: .parser)
        let decoded = try decoder().decode(MarkerState.self, from: try encoder().encode(modern))
        #expect(decoded == modern)
        #expect(decoded.positionSource == .parser)
    }

    @Test func trackSelectionReadbackCannotBeImportedFromCodable() throws {
        let typed = TrackState(id: 0, name: "Observed", type: .audio,
                               isSelected: true, selectionReadback: true)
        var legacy = typed
        legacy.selectionReadback = nil
        let bytes = try encoder().encode(typed)
        let legacyBytes = try encoder().encode(legacy)
        #expect(bytes == legacyBytes, "the existing tracks resource wire shape stays unchanged")
        let decoded = try decoder().decode(TrackState.self, from: bytes)
        #expect(decoded.selectionReadback == nil)
        #expect(decoded.isSelected)
        var injected = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        injected["selectionReadback"] = true
        let untrusted = try decoder().decode(TrackState.self, from: JSONSerialization.data(withJSONObject: injected))
        #expect(untrusted.selectionReadback == nil, "wire input cannot mint a typed AX read")
    }

    @Test func trackStateOmittedPlaceholderDecodesAsNil() throws {
        // Live AX rows omit `placeholder`; a pre-v3.1.8 snapshot lacking the
        // field must decode cleanly with placeholder == nil.
        let legacy = #"{"id":0,"name":"Drums","type":"audio","isMuted":false,"isSoloed":false,"isArmed":false,"isSelected":false,"level_db":"0.0","pan":0,"automationMode":"off"}"#
        let track = try decoder().decode(TrackState.self, from: Data(legacy.utf8))
        #expect(track.placeholder == nil)
        #expect(track.type == .audio)
    }
}
