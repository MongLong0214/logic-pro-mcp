import Darwin
import Foundation

/// #1906 phase 3: edit a closed project's file, then prove the edit in Logic.
///
/// Both modes verify a copy. For owned edits one exchange installs that copy
/// and leaves the previous project beside it as the backup.
/// Success is reported only after two round trips: Logic opens the edited project, the live
/// readback (tempo, through the product's transport read) matches, Logic saves it, and the file
/// Logic wrote reads back every edited value; then the same again from that save.
enum OfflineProjectEditor {
    enum Operation: Equatable {
        case fader(channel: String, decibels: Double)
        case pan(channel: String, value: Int)
        case mute(channel: String, on: Bool)
        case solo(channel: String, on: Bool)
        case tempo(bpm: Double)
        case transpose(region: String, semitones: Int)
        case velocity(region: String, value: Int)
        case markerMove(marker: String, tick: Int)
        case markerRename(marker: String, name: String)
        case markerDelete(marker: String)
        case markerCreate(name: String, tick: Int)
        case regionMove(region: String, tick: Int)
        case regionRename(region: String, name: String)
        case regionQuantize(region: String, grid: Int)
        case regionNotes(region: String, notes: [LogicProjectData.ImportedNote], sourceBPM: Double?)
        case tempoPoint(number: Int, bpm: Double)
        case tempoAdd(tick: Int, bpm: Double)
        case regionDuplicate(region: String, tick: Int)
        case midiRegionImport(region: String, tick: Int, notes: [LogicProjectData.ImportedNote], sourceBPM: Double?)
        /// A WAV placed on the track of audio region `region`; `folder` is the edited bundle's
        /// `Media/Audio Files`, where the run copies the file.
        case audioImport(region: String, tick: Int, wav: String, folder: String, contents: Data)
        case trackName(channel: String, name: String)
        case trackColour(channel: String, index: Int)
        case output(channel: String, destination: String)
        case input(channel: String, source: String?)
        case sendLevel(channel: String, slot: Int, decibels: Double)
        case sendBus(channel: String, slot: Int, bus: Int)
        case sendAdd(channel: String, bus: Int, decibels: Double?, mode: String?, bypassed: Bool?)
        case sendRemove(channel: String, slot: Int)
        case sendMode(channel: String, slot: Int, mode: String)
        case trackDelete(channel: String)
        case trackMove(channel: String, target: String, before: Bool)
        case pluginInsert(channel: String, slot: Int?, plugin: String, donor: PluginDonor?)
        case pluginReplace(channel: String, slot: Int, plugin: String, donor: PluginDonor?)
        case pluginRemove(channel: String, slot: Int)
        case trackCreate(kind: String, after: String, name: String)
        case trackDuplicate(channel: String, name: String?)
        case trackStack(name: String, members: [String], summing: Bool = false)
        case instrument(channel: String, name: String, donor: PluginDonor?)
        case timeline(TimelineEdit)

        func apply(to data: inout LogicProjectData, addedPoint: ([String: Any]) -> Void = { _ in }) throws {
            switch self {
            case let .fader(c, db): try data.setFader(c, decibels: db)
            case let .pan(c, v): try data.setPan(c, v)
            case let .mute(c, on): try data.setMute(c, on)
            case let .solo(c, on): try data.setSolo(c, on)
            case let .tempo(bpm): try data.setTempo(bpm)
            case let .transpose(r, s): try data.transposeNotes(region: r, semitones: s)
            case let .velocity(r, v): try data.setNoteVelocity(region: r, velocity: v)
            case let .markerMove(m, t): try data.moveMarker(m, toTick: t)
            case let .markerRename(m, n): try data.renameMarker(m, to: n)
            case let .markerDelete(m): try data.deleteMarker(m)
            case let .markerCreate(n, t): try data.createMarker(named: n, atTick: t)
            case let .regionMove(r, t): try data.moveRegion(r, toTick: t)
            case let .regionRename(r, n): try data.renameRegion(r, to: n)
            case let .regionQuantize(r, g): try data.quantizeRegion(r, grid: g)
            case let .regionNotes(r, n, _): try data.replaceNotes(r, with: n)
            case let .tempoPoint(n, b): try data.setTempoPoint(n, bpm: b)
            case let .tempoAdd(t, b): try data.addTempo(atTick: t, bpm: b)
            case let .regionDuplicate(r, t): try data.duplicateRegion(r, toTick: t)
            case let .midiRegionImport(r, t, n, _): try data.importMIDIRegion(onTrackOf: r, atTick: t, notes: n)
            case let .audioImport(r, t, w, f, raw):
                try data.importWAV(onTrackOf: r, atTick: t, name: URL(fileURLWithPath: w).lastPathComponent, wav: [UInt8](raw), folder: f)
            case let .trackName(c, n): try data.renameTrack(c, to: n)
            case let .trackColour(c, i): try data.setTrackColour(c, i)
            case let .output(c, d):
                _ = try data.channel(c)
                var next = data
                try next.prepareReturn(for: d)
                try next.setOutput(c, to: d)
                data = next
            case let .input(c, s): try data.setInput(c, from: s)
            case let .sendLevel(c, k, db): try data.setSendLevel(c, slot: k, decibels: db)
            case let .sendBus(c, k, b):
                _ = try data.send(c, slot: k)
                var next = data
                try next.prepareReturn(for: "Bus \(b)")
                try next.setSendBus(c, slot: k, bus: b)
                data = next
            case let .sendAdd(c, b, db, m, by):
                _ = try data.channel(c)
                var next = data
                try next.prepareReturn(for: "Bus \(b)")
                try next.addSend(c, bus: b, decibels: db, mode: m, bypassed: by)
                data = next
            case let .sendRemove(c, k): try data.removeSend(c, slot: k)
            case let .sendMode(c, k, m): try data.setSendMode(c, slot: k, mode: m)
            case let .trackDelete(c): try data.deleteTrack(c)
            case let .trackMove(c, t, before):
                if before { try data.moveTrack(c, before: t) } else { try data.moveTrack(c, after: t) }
            case let .pluginInsert(c, k, n, d): try data.insertPlugin(channel: c, at: k, plugin: n, from: try d?.source() ?? .bundled)
            case let .pluginReplace(c, k, n, d): try data.replacePlugin(channel: c, at: k, plugin: n, from: try d?.source() ?? .bundled)
            case let .pluginRemove(c, k): try data.removePlugin(channel: c, at: k)
            case let .trackCreate(kind, after, name):
                let k: LogicProjectData.TrackKind
                switch kind {
                case "audio": k = .audio
                case "instrument": k = .softwareInstrument
                case "external_midi": try data.createExternalMIDI(after: after, name: name); return
                case "drummer":
                    throw LogicProjectData.Failure.outOfRange("Session Player kit and generated region need Logic; use tracks.create_drummer in open Logic")
                default: throw LogicProjectData.Failure.outOfRange("a track kind is audio, instrument or external_midi")
                }
                try data.createTrack(k, after: after, name: name)
            case let .trackDuplicate(c, n): try data.duplicateTrack(c, name: n)
            case let .trackStack(n, m, summing): try data.createTrackStack(name: n, members: m, summing: summing)
            case let .instrument(c, n, d): try data.setInstrument(channel: c, instrument: n, from: try d?.source() ?? .bundled)
            case let .timeline(e): try e.apply(to: &data, addedPoint: addedPoint)
            }
        }
    }

    /// A slot of another Logic-saved project to copy a plug-in block from.
    enum PluginDonor: Equatable {
        /// `donor_project` + `donor_channel` + `donor_slot`: a slot of another Logic-saved project.
        case project(String, channel: String, slot: Int)
        /// `donor_cst`: a channel strip setting Logic saved.
        case channelStrip(String)

        init(project: String, channel: String, slot: Int) { self = .project(project, channel: channel, slot: slot) }

        func source() throws -> LogicProjectData.PluginDonorSource {
            switch self {
            case let .project(project, channel, slot):
                guard project.hasPrefix("/"), project.hasSuffix(".logicx") else {
                    throw LogicProjectData.Failure.outOfRange("donor_project must be an absolute .logicx path")
                }
                let data = try OfflineProjectEditor.load(URL(fileURLWithPath: project))
                try data.requireSupportedFormat()
                return .project(data, channel: channel, slot: slot)
            case let .channelStrip(path):
                guard path.hasPrefix("/"), path.lowercased().hasSuffix(".cst") else {
                    throw LogicProjectData.Failure.outOfRange("donor_cst must be an absolute .cst path")
                }
                return .channelStrip(path: path)
            }
        }
    }

    struct Request: Equatable {
        let source: String
        let destination: String?
        let owned: Bool
        let operations: [Operation]
        /// Set when the edits come from an organize plan: the file must still be the one planned.
        var organize: OfflineOrganize.Plan?
        var automationRefs: [String: String] = [:]
        var flexProof: FlexPitchProof?
        var flexSource: String?
    }

    /// Logic, driven by document path only. Production uses AppleScript; tests inject a fake.
    struct Session: Sendable {
        /// Paths of Logic's open documents; nil when unreadable. Empty when Logic is not running.
        var openDocuments: @Sendable () async -> [String]?
        var open: @Sendable (String) async -> Bool
        /// Path of the front document; nil when there is none or it is unreadable.
        var frontDocument: @Sendable () async -> String?
        var save: @Sendable (String) async -> Bool
        /// Closes the open document with this path without saving. Nil when it is closed, else why it is not.
        var close: @Sendable (String) async -> String?
        /// The product's live tempo read while the document is open; nil when unreadable.
        var liveTempo: @Sendable () async -> Double?
        var sleep: @Sendable (Double) async -> Void
        var exchange: @Sendable (URL, URL) -> Int32 = { a, b in
            renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 ? 0 : errno
        }
        var openTimeout: Double = 60
        var watchOpen: @Sendable () -> (@Sendable () -> Int?) = { { nil } }
        /// Where the editor records the projects it created (see `defaultOwnershipLedger`).
        var ownershipLedger: URL = OfflineProjectEditor.defaultOwnershipLedger
        /// The installed Logic's version for the version gate (`OfflineVersionGate`); nil when the
        /// session does not drive a real Logic and the installed version is not checked.
        var logicVersion: (@Sendable () -> String?)? = nil
        var flexBounce: (@Sendable (String, Int, Int) async -> FlexPitchTone.Render?)? = nil
    }

    struct Outcome {
        let success: Bool
        let json: [String: Any]
    }

    // MARK: - Parameters

    static func parse(_ params: [String: Any]) throws -> Request {
        func fail(_ s: String) -> LogicProjectData.Failure { .outOfRange(s) }
        guard let source = params["source"] as? String, !source.isEmpty else { throw fail("source is required") }
        let destination = params["destination"] as? String
        let owned = params["owned"] as? Bool ?? false
        guard (destination == nil) == owned else {
            throw fail("give destination (a new copy this tool creates) or owned: true (replace your own project after verification), not both")
        }
        guard let raw = params["edits"] as? [[String: Any]], !raw.isEmpty else { throw fail("edits must be a non-empty array") }
        var refs: [String: String] = [:]
        if raw.contains(where: { $0["target_ref"] != nil }) {
            guard source.hasPrefix("/"), source.hasSuffix(".logicx") else { throw fail("target_ref needs an absolute .logicx source") }
            refs = try load(URL(fileURLWithPath: source)).automationRefs()
        }
        var flexProof: FlexPitchProof?
        let ops: [Operation] = try raw.map { edit in
            var e = edit
            let field = e["field"] as? String ?? ""
            if field.hasPrefix("flex_") || e["saved_note_ref"] != nil || e["region_ref"] != nil, e.keys.contains(where: { $0.hasSuffix("_ref") && $0 != "target_ref" && $0 != "note_ref" }) {
                throw fail("unsupported reference parameter")
            }
            if e["note_ref"] != nil {
                guard field.hasPrefix("flex_"), raw.count == 1, destination != nil,
                      let reference = e.removeValue(forKey: "note_ref") as? String, reference.hasPrefix("fp_"), reference.count == 67,
                      let region = e["region"] as? String, source.hasPrefix("/"), source.hasSuffix(".logicx"),
                      e["note"] == nil else { throw fail("a Flex edit needs a live note_ref instead of an ordinal, one region and a destination") }
                let change = e["change"] as? [String: Any]
                var delta: Double?
                if field == "flex_notes" {
                    guard Set(e.keys) == ["field", "region", "change"], let change else { throw fail("unexpected Flex selector") }
                    if let value = change["pitch_by"] {
                        guard change.count == 1, let number = value as? NSNumber, number.doubleValue.isFinite else { throw fail("pitch_by must be a single shift") }
                        delta = number.doubleValue
                    }
                }
                let url = canonical(URL(fileURLWithPath: source))
                let proof = try FlexPitchProof.resolve(url, data: load(url), region: region, reference: reference, number: nil, delta: delta)
                flexProof = proof
                e["note"] = proof.number
            }
            if let ref = e.removeValue(forKey: "target_ref") {
                guard field.hasPrefix("automation_"), e["channel"] == nil else { throw fail("use target_ref alone for an automation lane") }
                guard let ref = ref as? String, let label = refs.first(where: { $0.value == ref })?.key else {
                    throw fail("unknown or stale target_ref; use the track's target_ref from offline_read")
                }
                e["channel"] = label
            }
            let channel = e["channel"] as? String
            let region = e["region"] as? String
            func number(_ k: String = "value") throws -> Double {
                if let d = e[k] as? Double { return d }
                if let i = e[k] as? Int { return Double(i) }
                if let s = e[k] as? String, s == "-inf" { return -.infinity }
                throw fail("\(field) needs a numeric \(k)")
            }
            func integer() throws -> Int {
                let d = try number()
                guard let i = Int(exactly: d), i >= -Int(UInt32.max), i <= Int(UInt32.max) else {
                    throw fail("\(field) needs an integer value from -\(UInt32.max) to \(UInt32.max)")
                }
                return i
            }
            func flag() throws -> Bool {
                guard let b = e["value"] as? Bool else { throw fail("\(field) needs a boolean value") }
                return b
            }
            func slot() throws -> Int {
                guard let k = e["slot"] as? Int, (1...3).contains(k) else { throw fail("\(field) needs slot 1 to 3") }
                return k
            }
            func pluginSlot() throws -> Int {
                guard let k = e["slot"] as? Int, (1...16).contains(k) else { throw fail("\(field) needs slot 1 to 16") }
                return k
            }
            func donor() throws -> PluginDonor? {
                if let cst = e["donor_cst"] as? String {
                    guard e["donor_project"] == nil else { throw fail("\(field) takes donor_cst or donor_project, not both") }
                    return .channelStrip(cst)
                }
                guard let p = e["donor_project"] as? String else { return nil }
                guard let c = e["donor_channel"] as? String, let k = e["donor_slot"] as? Int else {
                    throw fail("\(field) with donor_project also needs donor_channel and donor_slot")
                }
                return PluginDonor(project: p, channel: c, slot: k)
            }
            func need(_ s: String?, _ what: String) throws -> String {
                guard let s, !s.isEmpty else { throw fail("\(field) needs \(what)") }
                return s
            }
            if let edit = try TimelineEdit.parse(field: field, e, project: source) { return .timeline(edit) }
            switch field {
            case "fader_db": return .fader(channel: try need(channel, "channel"), decibels: try number())
            case "pan": return .pan(channel: try need(channel, "channel"), value: try integer())
            case "mute": return .mute(channel: try need(channel, "channel"), on: try flag())
            case "solo": return .solo(channel: try need(channel, "channel"), on: try flag())
            case "tempo": return .tempo(bpm: try number())
            case "transpose": return .transpose(region: try need(region, "region"), semitones: try integer())
            case "velocity": return .velocity(region: try need(region, "region"), value: try integer())
            case "marker_tick": return .markerMove(marker: try need(e["marker"] as? String, "marker"), tick: try integer())
            case "marker_name": return .markerRename(marker: try need(e["marker"] as? String, "marker"), name: try need(e["value"] as? String, "a string value"))
            case "marker_delete": return .markerDelete(marker: try need(e["marker"] as? String, "marker"))
            case "marker_create":
                guard let t = e["tick"] as? Int else { throw fail("marker_create needs an integer tick") }
                return .markerCreate(name: try need(e["value"] as? String, "a string value (the name)"), tick: t)
            case "region_tick": return .regionMove(region: try need(region, "region (a unique name or #N)"), tick: try integer())
            case "region_name": return .regionRename(region: try need(region, "region (a unique name or #N)"), name: try need(e["value"] as? String, "a string value"))
            case "quantize": return .regionQuantize(region: try need(region, "region (a unique name or #N)"), grid: try integer())
            case "import_midi":
                let path = try need(e["value"] as? String, "value: an absolute .mid path")
                guard path.hasPrefix("/"), let data = FileManager.default.contents(atPath: path) else {
                    throw fail("import_midi needs value: an existing absolute .mid path")
                }
                let imported = try LogicProjectData.importedNotes(smf: data)
                if let t = e["tick"] as? Int {      // a new region at tick, on the named region's track
                    return .midiRegionImport(region: try need(region, "region (a MIDI region on the target track)"), tick: t,
                                             notes: imported.notes, sourceBPM: imported.bpm)
                }
                return .regionNotes(region: try need(region, "region (a unique name or #N)"), notes: imported.notes, sourceBPM: imported.bpm)
            case "tempo_point":
                guard let n = e["point"] as? Int else { throw fail("tempo_point needs point: the 1-based tempo event number") }
                return .tempoPoint(number: n, bpm: try number())
            case "tempo_add":
                guard let t = e["tick"] as? Int else { throw fail("tempo_add needs an integer tick") }
                return .tempoAdd(tick: t, bpm: try number())
            case "import_wav":
                let path = try need(e["value"] as? String, "value: an absolute .wav path")
                guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path) else { throw fail("import_wav needs value: an existing absolute .wav path") }
                guard let t = e["tick"] as? Int else { throw fail("import_wav needs an integer tick") }
                let bundle: URL
                if let destination {
                    let raw = URL(fileURLWithPath: destination).standardizedFileURL
                    bundle = canonical(raw.deletingLastPathComponent()).appendingPathComponent(raw.lastPathComponent)
                } else {
                    bundle = canonical(URL(fileURLWithPath: source))
                }
                guard let contents = FileManager.default.contents(atPath: path) else {
                    throw fail("the WAV at \(path) could not be read")
                }
                return .audioImport(region: try need(region, "region: an audio region (#N) on the target track"), tick: t, wav: path,
                                    folder: bundle.appendingPathComponent("Media/Audio Files").path, contents: contents)
            case "region_duplicate":
                return .regionDuplicate(region: try need(region, "region (a unique name or #N)"), tick: try integer())
            case "track_name": return .trackName(channel: try need(channel, "channel"), name: try need(e["value"] as? String, "a string value"))
            case "track_color": return .trackColour(channel: try need(channel, "channel"), index: try integer())
            case "output": return .output(channel: try need(channel, "channel"), destination: try need(e["value"] as? String, "a channel label value"))
            case "input":
                let v = try need(e["value"] as? String, "a channel label value, or none")
                return .input(channel: try need(channel, "channel"), source: v == "none" ? nil : v)
            case "send_level": return .sendLevel(channel: try need(channel, "channel"), slot: try slot(), decibels: try number())
            case "send_destination": return .sendBus(channel: try need(channel, "channel"), slot: try slot(), bus: try integer())
            case "send_add":
                let db: Double? = e["level_db"] == nil ? nil : try number("level_db")
                return .sendAdd(channel: try need(channel, "channel"), bus: try integer(), decibels: db,
                                mode: e["mode"] as? String, bypassed: e["bypass"] as? Bool)
            case "track_delete" where Set(e.keys) == ["field", "channel"]:
                return .trackDelete(channel: try need(channel, "channel"))
            case "track_sort":
                let before = e["before"] as? String, after = e["after"] as? String
                guard (before == nil) != (after == nil), let t = before ?? after, !t.isEmpty else {
                    throw fail("track_sort needs exactly one of before or after (a channel label)")
                }
                return .trackMove(channel: try need(channel, "channel"), target: t, before: before != nil)
            case "plugin_insert":
                return .pluginInsert(channel: try need(channel, "channel"), slot: e["slot"] == nil ? nil : try pluginSlot(),
                                     plugin: try need(e["value"] as? String, "a plug-in name value"), donor: try donor())
            case "plugin_replace":
                return .pluginReplace(channel: try need(channel, "channel"), slot: try pluginSlot(),
                                      plugin: try need(e["value"] as? String, "a plug-in name value"), donor: try donor())
            case "track_create":
                return .trackCreate(kind: try need(e["value"] as? String, "a kind value (audio, instrument or external_midi)"),
                                    after: try need(e["after"] as? String, "after (a channel label)"),
                                    name: try need(e["name"] as? String, "name"))
            case "track_duplicate": return .trackDuplicate(channel: try need(channel, "channel"), name: e["name"] as? String)
            case "track_stack":
                guard let m = e["members"] as? [String], !m.isEmpty else { throw fail("track_stack needs members (channel labels)") }
                guard e["stack"] == nil || ["folder", "summing"].contains(e["stack"] as? String) else { throw fail("track_stack: stack is folder (default) or summing") }
                return .trackStack(name: try need(e["value"] as? String, "a stack name value"), members: m, summing: e["stack"] as? String == "summing")
            case "plugin_remove": return .pluginRemove(channel: try need(channel, "channel"), slot: try pluginSlot())
            case "instrument":
                return .instrument(channel: try need(channel, "channel"), name: try need(e["value"] as? String, "an instrument name value"),
                                   donor: try donor())
            case "send_remove": return .sendRemove(channel: try need(channel, "channel"), slot: try slot())
            case "send_mode": return .sendMode(channel: try need(channel, "channel"), slot: try slot(), mode: try need(e["value"] as? String, "a mode value"))
            default:
                if let refusal = unconfirmedField(field) { throw refusal }
                throw fail("unsupported field \(field.isEmpty ? "(none)" : field); supported: fader_db, pan, mute, solo, tempo, tempo_point, tempo_add, transpose, velocity, quantize, import_midi, import_wav, region_tick, region_name, region_duplicate, marker_tick, marker_name, marker_delete, marker_create, track_name, track_color, output, input, send_level, send_destination, send_add, send_remove, send_mode, track_sort, plugin_insert, plugin_replace, plugin_remove, instrument, track_create, track_duplicate, track_stack, \(TimelineEdit.fields.joined(separator: ", "))")
            }
        }
        var flexSource: String?
        if flexProof == nil, raw.contains(where: { ($0["field"] as? String)?.hasPrefix("flex_") == true }) {
            let url = canonical(URL(fileURLWithPath: source))
            guard source.hasPrefix("/"), source.hasSuffix(".logicx"), let data = try? load(url) else {
                throw fail("cannot identify the saved Flex source")
            }
            let digest = OfflineOrganize.sha256(data.bytes)
            // The source generation is fixed here. Later edits may target notes
            // created by earlier edits, so resolve them only on the working data.
            if params["confirmed"] != nil, raw.contains(where: {
                ($0["field"] as? String)?.hasPrefix("flex_") == true && $0["note"] != nil
            }), !FlexPitchSavedReads.matches(url, digest: digest) {
                throw fail("missing or stale saved Flex target; read the project again")
            }
            flexSource = digest
        }
        return Request(source: source, destination: destination, owned: owned, operations: ops,
                       automationRefs: refs, flexProof: flexProof, flexSource: flexSource)
    }

    // MARK: - Files

    static func itemID(_ url: URL, directory: Bool, exclusive: Bool = false) throws -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              !exclusive || info.st_nlink == 1 else {
            throw LogicProjectData.Failure.notAProject("missing, linked or unexpected package item: \(url.path)")
        }
        return "\(info.st_dev):\(info.st_ino)"
    }

    static func projectDataURL(_ bundle: URL) throws -> URL {
        let alts = bundle.appendingPathComponent("Alternatives")
        _ = try itemID(bundle, directory: true)
        _ = try itemID(alts, directory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: alts.path))?
            .filter { !$0.hasPrefix(".") } ?? []
        guard names.count == 1, let only = names.first else {
            throw LogicProjectData.Failure.notAProject("expected exactly one alternative, found \(names.count)")
        }
        let alternative = alts.appendingPathComponent(only)
        _ = try itemID(alternative, directory: true)
        let file = alternative.appendingPathComponent("ProjectData")
        _ = try itemID(file, directory: false)
        return file
    }

    // Anchor staging and replacement to the same verified alternative directory.
    private static func replaceProjectData(_ contents: Data, in bundle: URL, identity: String,
                                           inventory: @Sendable () async -> [String]?,
                                           validate: () throws -> Void) async throws {
        let output = try projectDataURL(bundle)
        let base = Darwin.open(bundle.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard base >= 0 else { throw LogicProjectData.Failure.notAProject("Cannot open project directory") }
        defer { close(base) }
        var root = stat()
        guard fstat(base, &root) == 0, "\(root.st_dev):\(root.st_ino)" == identity else {
            throw LogicProjectData.Failure.notAProject("Project directory changed")
        }
        let alternative = output.deletingLastPathComponent().lastPathComponent
        let dir = try SecureFD.walkVerified(baseFD: base, ["Alternatives", alternative]).fd
        defer { close(dir) }
        let old = try SecureFD.openRead(parentFD: dir, name: "ProjectData")
        defer { close(old) }
        let temp = ".ProjectData-" + UUID().uuidString
        var previous = stat()
        guard fstat(old, &previous) == 0 else { throw LogicProjectData.Failure.notAProject("Cannot identify ProjectData") }
        let fd = try SecureFD.createFile(parentFD: dir, name: temp, mode: previous.st_mode & 0o777)
        defer { close(fd); _ = unlinkat(dir, temp, 0) }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: contents)
        guard await inventory() == [] else {
            throw LogicProjectData.Failure.outOfRange("cannot establish that Logic is still empty")
        }
        try validate()
        guard try itemID(bundle, directory: true) == identity,
              try itemID(projectDataURL(bundle), directory: false, exclusive: true) == "\(previous.st_dev):\(previous.st_ino)",
              renameat(dir, temp, dir, "ProjectData") == 0 else {
            throw LogicProjectData.Failure.notAProject("ProjectData changed or could not be replaced")
        }
    }

    static func load(_ bundle: URL) throws -> LogicProjectData {
        try LogicProjectData(bytes: [UInt8](Data(contentsOf: projectDataURL(bundle))))
    }

    static func read(path: String) -> Outcome {
        do {
            let project = canonical(URL(fileURLWithPath: path))
            let data = try load(project)
            let result = snapshot(data, project: project)
            if data.regions().contains(where: { $0.kind == .audio }) {
                FlexPitchSavedReads.remember(project, data: data)
            }
            return Outcome(success: true, json: ["success": true, "path": path, "file_format": data.fileFormat,
                                                "editable_format": LogicProjectData.supportedFileFormats.contains(data.fileFormat),
                                                "project": result, "write_attempted": false])
        } catch {
            return Outcome(success: false, json: ["success": false, "verified": false, "state": "C", "error": "element_not_found",
                                                 "hint": "\(error)", "write_attempted": false])
        }
    }

    static func snapshot(_ data: LogicProjectData, project: URL? = nil) -> [String: Any] {
        var out: [String: Any] = [
            "channels": data.channels().map { c -> [String: Any] in
                ["channel": c.label, "fader_db": c.faderDB.map { ($0 * 100).rounded() / 100 } as Any? ?? "-inf",
                 "pan": c.pan, "mute": c.mute, "solo": c.solo]
            },
            "midi_regions": data.midiRegions().map { r -> [String: Any] in
                ["region": r.name, "note_count": r.notes.count, "slot": r.slot,
                 "placements": data.placements(ofSlot: r.slot).map { p -> [String: Any] in
                     ["container": p.container, "entry_tick": p.entryTick, "length": p.length as Any? ?? NSNull(),
                      "track_object": p.trackObject]
                 },
                 "notes": r.notes.map { ["tick": $0.tick, "pitch": $0.pitch, "velocity": $0.velocity,
                                         "channel": $0.channel, "length": $0.length] }]
            },
        ]
        if let t = data.tempo() { out["tempo"] = ["bpm": t.bpm, "events": t.eventCount] }
        out["tempo_map"] = data.tempoEvents().map { ["tick": $0.tick, "bpm": $0.bpm] }
        out["markers"] = data.markers().map { ["name": $0.name, "tick": $0.tick] }
        out["time_signatures"] = data.timeSignatures().map { ["tick": $0.tick, "numerator": $0.numerator, "denominator": $0.denominator] }
        out["automation"] = data.automationSnapshot()
        out["regions"] = data.regions().map { r -> [String: Any] in
            var o: [String: Any] = ["index": r.index, "kind": r.kind.rawValue, "name": r.name, "start_tick": r.start, "slot": r.slot,
                                    "track_object": r.trackObject, "muted": r.muted, "looped": r.looped, "aliases": r.aliases,
                                    "length": r.length as Any? ?? NSNull(),
                                    "editable": r.kind == .midi && r.aliases == 1 && !r.keyEvent]
            if r.kind == .midi { o["events"] = data.regionEvents(r) }
            if r.kind == .audio {
                let notes = data.flexNotes(entryHead: r.entryHead, regionStart: r.start)
                let issue = data.flexAnalysisIssue(r, notes: notes)
                var rows = data.flexSnapshot(r)
                if let issue {
                    o["flex_partial_reason"] = issue
                    for i in rows.indices {
                        rows[i]["region_ref"] = nil
                        rows[i]["saved_note_ref"] = nil
                        rows[i]["saved_analysis_complete"] = false
                        rows[i]["partial_reason"] = issue
                    }
                }
                o["flex_analysis_status"] = issue == nil ? "saved" : (issue == "no_saved_analysis" ? "absent" : "partial")
                if issue == nil, let project {
                    switch FlexPitchLive.observe(project, data: data, region: r) {
                    case .success(let generation):
                        for i in rows.indices {
                            if let saved = rows[i]["saved_note_ref"] as? String {
                                rows[i]["note_ref"] = FlexPitchLive.token(generation, saved)
                            }
                        }
                        o["flex_analysis_status"] = "editor_bound"
                    case .failure(let unread):
                        o["flex_editor_unread"] = "No stable clean editor and packaged media binding for this saved region (\(unread.step))"
                    }
                }
                o["flex_notes"] = rows
            }
            return o
        }
        return out
    }

    // MARK: - Expectations

    /// Everything the editor reads in a project, by key: each in-use channel, the tempo map,
    /// the markers and each MIDI region (by slot). An edit may change only the keys its own
    /// operations touch, and Logic's save must leave every key as the edit wrote it.
    static func state(_ data: LogicProjectData) -> [String: String] {
        var out: [String: String] = [:]
        var seen: [String: Int] = [:]
        let routed = Dictionary(data.routedChannels().map { ($0.owner, $0) }, uniquingKeysWith: { a, _ in a })
        let objects = data.trackObjects()
        var tracks: [Int: LogicProjectData.TrackObject] = [:]
        for r in routed.values where r.own.contains(where: { $0 != 0 }) {
            let hits = objects.filter { $0.uuid == r.own }
            if hits.count == 1 { tracks[r.owner] = hits[0] }
        }
        // Each of these reads the whole file: once, not once per channel.
        var labelOf: [[UInt8]: String] = [:]
        for r in data.routedChannels() where r.own.contains(where: { $0 != 0 }) && labelOf[r.own] == nil { labelOf[r.own] = r.label }
        func routeName(_ u: [UInt8]) -> String { u.contains { $0 != 0 } ? labelOf[u] ?? "unknown" : "none" }
        let sendsOf = data.sendsByOwner(), slotsOf = try? data.insertSlotsByOwner()
        let channels = data.channels()
        let labelCount = Dictionary(channels.map { ($0.label, 1) }, uniquingKeysWith: +)
        for c in channels {
            let k = seen[c.label, default: 0]
            seen[c.label] = k + 1
            out["ch:\(c.label)#\(k)"] = "\(c.faderWord):\(c.pan):\(c.mute):\(c.solo)"
            if let r = routed[c.owner] {
                out["route:\(c.label)#\(k)"] = "\(routeName(r.destination))|\(routeName(r.input))"
            }
            if let t = tracks[c.owner] { out["track:\(c.label)#\(k)"] = "\(t.name ?? "?")|\(t.colour)" }
            if let slotsOf, labelCount[c.label] == 1 {
                let slots = slotsOf[c.owner] ?? []
                out["plugins:\(c.label)#\(k)"] = slots.map { "\($0.position):\($0.name):\($0.bypassed)" }.joined(separator: ",")
            }
            let sends = sendsOf[c.owner] ?? []
            out["sends:\(c.label)#\(k)"] = sends.map { "\($0.slot):\($0.bus):\($0.levelWord):\(data.sendMode($0)):\(data.sendBypassed($0))" }.joined(separator: ",")
        }
        if let run = try? data.arrangeRun() {
            let rows = data.arrangeRows(run)
            if rows.contains(where: { $0.objectID == 104 }) { out["external_midi:104"] = data.externalMIDIState() }
            out["track_order"] = rows.map { "\($0.objectID)" }.joined(separator: ",")
            let objectAt = Dictionary(rows.map { ($0.key, $0.objectID) }, uniquingKeysWith: { a, _ in a })
            out["track_stacks"] = LogicProjectData.trackStacks(rows).map { s in
                "\(s.objectID):\(s.members.map { "\(objectAt[$0] ?? -1)" }.joined(separator: "+"))"
            }.joined(separator: ",")
        }
        out["tempo_map"] = data.tempoEvents().map { "\($0.tick):\($0.bpm)" }.joined(separator: ",")
        out["markers"] = data.markers().map { "\($0.tick):\($0.name)" }.joined(separator: ",")
        // Sorted: Logic's save puts regions that start at the same tick in an order of its own (2026-12-31).
        out["regions"] = data.regions().map { "\($0.kind.rawValue):\($0.slot):\($0.start):\($0.muted):\($0.name)" }.sorted().joined(separator: ",")
        for r in data.midiRegions() {
            out["region:\(r.slot)"] = r.name + "|" + r.notes.map { "\($0.tick):\($0.pitch):\($0.velocity):\($0.channel):\($0.length)" }.joined(separator: ",")
        }
        return out.merging(TimelineEdit.state(data)) { a, _ in a }
    }

    /// The value each operation asked for, keyed so it can be read back from any save
    /// (`requestedValue`), resolved in order on a scratch copy so a later operation sees the
    /// earlier ones. Also the `state` keys the operations may change.
    static func requested(_ ops: [Operation], from original: LogicProjectData) throws
        -> (values: [String: String], touched: Set<String>) {
        var scratch = original
        var values: [String: String] = [:]
        var touched: Set<String> = []
        func channelKeys(_ label: String) {
            for k in 0..<scratch.channels().filter({ $0.label == label }).count {
                for kind in ["ch", "route", "track", "sends", "plugins"] { touched.insert("\(kind):\(label)#\(k)") }
            }
        }
        // A marker is tracked by its name record's slot, which moves, renames and other deletes
        // leave alone; its place in time order is taken from the state after every operation.
        var markerTick: [Int: Int] = [:], markerName: [Int: String] = [:]
        func slot(_ m: String) throws -> Int { try scratch.marker(m).textSlot }
        var structural = false
        var verifyInserts = false
        for op in ops {
            switch op {
            case let .fader(c, db):
                let word = try LogicProjectData.faderWord(decibels: db)
                values["fader_word:\(c)"] = String(word)
                if values["return_fader:\(c)"] != nil { values["return_fader:\(c)"] = String(word >> 24) }
                channelKeys(c)
            case let .pan(c, v): values["pan:\(c)"] = "\(v)"; channelKeys(c)
            case let .mute(c, on): values["mute:\(c)"] = "\(on)"; channelKeys(c)
            case let .solo(c, on): values["solo:\(c)"] = "\(on)"; channelKeys(c)
            case let .tempo(bpm):
                values["tempo"] = String(format: "%.4f", (bpm * LogicProjectData.Tempo.scale).rounded() / LogicProjectData.Tempo.scale)
                touched.insert("tempo_map")
            case let .transpose(r, _), let .velocity(r, _): touched.insert("region:\(try scratch.region(r).slot)")
            case let .markerMove(m, t): markerTick[try slot(m)] = t; touched.insert("markers")
            case let .markerRename(m, n): markerName[try slot(m)] = n; touched.insert("markers")
            case .markerCreate:
                values["marker_count"] = "\(scratch.markers().count + 1)"; touched.insert("markers")
            case let .regionMove(r, t):
                values["region_start:\(try scratch.regionEntry(r).slot)"] = "\(t)"; touched.insert("regions")
            case let .regionRename(r, n):
                let e = try scratch.regionEntry(r)
                values["region_name:\(e.slot)"] = n; touched.insert("regions"); touched.insert("region:\(e.slot)")
            case let .regionQuantize(r, _), let .regionNotes(r, _, _):
                touched.insert("region:\(try scratch.regionEntry(r).slot)")
            case let .timeline(e): touched.formUnion(try e.touchedKeys(in: scratch))
            case .tempoPoint, .tempoAdd: touched.insert("tempo_map")
            case .regionDuplicate, .audioImport, .midiRegionImport:
                var probe = scratch
                try op.apply(to: &probe)
                touched.formUnion(Set(state(probe).keys).subtracting(state(scratch).keys)); touched.insert("regions")
                values["region_count"] = "\(probe.regions().count)"
            case let .trackName(c, n): values["track_name:\(c)"] = n; channelKeys(c)
            case let .trackColour(c, i): values["track_color:\(c)"] = "\(i)"; channelKeys(c)
            case let .output(c, d): values["output:\(c)"] = d; channelKeys(c)
            case let .input(c, s): values["input:\(c)"] = s ?? "none"; channelKeys(c)
            case let .sendLevel(c, k, db): values["send_level:\(k):\(c)"] = "\(try LogicProjectData.sendLevelWord(decibels: db))"; channelKeys(c)
            case let .sendBus(c, k, b): values["send_bus:\(k):\(c)"] = "\(b)"; channelKeys(c)
            case let .sendAdd(c, _, _, _, _), let .sendRemove(c, _), let .sendMode(c, _, _): channelKeys(c)
            case let .trackDelete(c):
                let id = try scratch.trackObject(forChannel: c).objectID
                values["deleted:\(id):\(c)"] = c.hasPrefix("Audio ") ? "released" : "retained"
                channelKeys(c)
                touched.formUnion(["track_order", "track_stacks"])
            case let .trackMove(c, _, _): channelKeys(c); touched.formUnion(["track_order", "track_stacks"])
            case .trackCreate, .trackDuplicate, .trackStack: touched.insert("track_order")
            case let .pluginInsert(c, _, _, _), let .pluginReplace(c, _, _, _), let .pluginRemove(c, _), let .instrument(c, _, _): channelKeys(c)
                touched.formUnion(["automation:\(c)", "region_automation:\(c)"])   // lanes follow their plug-ins
            case let .markerDelete(m):
                let gone = try slot(m)
                markerTick[gone] = nil; markerName[gone] = nil
                values["marker_count"] = "\(scratch.markers().count - 1)"; touched.insert("markers")
            }
            if case .trackCreate = op { structural = true }
            if case .trackDuplicate = op { structural = true }
            if case .trackStack = op { structural = true }
            let previousChannels: Set<String>
            switch op {
            case .sendAdd, .sendBus, .output: previousChannels = Set(scratch.channels().map(\.label))
            default: previousChannels = []
            }
            let beforeOp = structural ? state(scratch) : [:]
            let oldBase: Int?
            switch op {
            case .sendAdd, .sendRemove: oldBase = scratch.slotIndexBase()
            default: oldBase = nil
            }
            try op.apply(to: &scratch)
            if let oldBase, scratch.slotIndexBase() != oldBase { verifyInserts = true }
            if !previousChannels.isEmpty {
                for c in scratch.channels() where c.label.hasPrefix("Aux ") && !previousChannels.contains(c.label) {
                    channelKeys(c.label)
                    values["return_fader:\(c.label)"] = "90"
                }
            }
            if structural {
                // A new track adds channels, rows and objects: every key the op changed or made is its own.
                let afterOp = state(scratch)
                for (k, v) in afterOp where beforeOp[k] != v { touched.insert(k) }
                // Later channels take the next number (Inst 256 becomes Inst 257), so a label can go too.
                touched.formUnion(Set(beforeOp.keys).subtracting(afterOp.keys))
                structural = false
            }
        }
        if verifyInserts {
            // Rebasing also moved keys on channels the caller never edited. Require their
            // inserts to survive both Logic saves without exempting them from collateral checks.
            _ = try scratch.insertSlotsByOwner()
            values["send_layout"] = sendLayout(scratch)
            for (key, value) in state(scratch) where key.hasPrefix("plugins:") { values[key] = value }
        }
        let final = scratch.markers()
        for (slot, tick) in markerTick {
            if let k = final.firstIndex(where: { $0.textSlot == slot }) { values["marker_tick:#\(k + 1)"] = "\(tick)" }
        }
        for (slot, name) in markerName {
            if let k = final.firstIndex(where: { $0.textSlot == slot }) { values["marker_name:#\(k + 1)"] = name }
        }
        if values["marker_count"] != nil { values["marker_count"] = "\(final.count)" }
        return (values, touched)
    }

    /// Routing, track-object and send keys Logic's own re-save may legitimately rewrite (index
    /// words, stamps, normalised routes) on channels no edit targeted.
    static let editScopedKeyKinds = ["external_midi:", "route:", "track:", "sends:", "plugins:", "track_order", "track_stacks"]

    /// What each Logic save must read back: every requested value, every key of the kinds the
    /// editor has always held fixed, and the routing/track/send keys only of the channels an
    /// edit touched. Our own write is still checked against every key before it is written.
    static func resaveExpectation(after: [String: String], requested: [String: String], touched: Set<String>) -> [String: String] {
        after.filter { k, _ in touched.contains(k) || !editScopedKeyKinds.contains(where: { k.hasPrefix($0) }) }
            .merging(requested) { a, _ in a }
    }

    // Distinguish padding changes from properties Logic added or removed on
    // re-save. The failure report is the last chance to inspect the copy.
    static func sendPropertyKeys(_ data: LogicProjectData) -> [String: [Int]] {
        var keys: [String: [Int]] = [:]
        for record in data.records where record.tag == LogicProjectData.Send.tag && record.key != 0xFFFF {
            keys[String(record.owner), default: []].append(record.key)
        }
        return keys.mapValues { $0.sorted() }
    }

    /// Only the rebase fields. Other mixer bytes can change on a normal Logic save.
    private static func sendLayout(_ data: LogicProjectData) -> String {
        var fields: [String] = []
        for r in data.records {
            if data.isChannelCountRecord(r) {
                fields.append("count=\(data.bytes[r.payload + 60])")
            } else if data.isMixerRecord(r) {
                let n = LogicProjectData.u16(data.bytes, r.payload + 26)
                let base = LogicProjectData.u16(data.bytes, r.payload + 28)
                guard r.payloadSize == 201 + 4 * n else {
                    fields.append("\(r.owner)=\(base)/invalid-\(n)-\(r.payloadSize)")
                    continue
                }
                let flags = (0..<n).map { String(LogicProjectData.u32(data.bytes, r.payload + 132 + 4 * $0)) }
                fields.append("\(r.owner)=\(base)/" + flags.joined(separator: ","))
            }
        }
        return fields.joined(separator: "|")
    }

    // Logic 13.0 (7801), R11 and its unedited save: on the first save Gain and
    // Klopfgeist can gain a spare zero word. Logic also creates the two missing
    // Klopfgeist properties. Neither change may mask a moved insert or a send.
    private static func savedLayoutMatches(_ expected: String, _ observed: String, in data: LogicProjectData) -> Bool {
        let old = expected.components(separatedBy: "|"), new = observed.components(separatedBy: "|")
        guard data.fileFormat == 2514, old.count == new.count, old.contains("count=4") else { return false }
        let properties = sendPropertyKeys(data)
        for (before, after) in zip(old, new) where before != after {
            guard let owner = Int(after.prefix(while: { $0 != "=" })),
                  properties[String(owner)] == [4, 12, 13],
                  let slot = data.records.first(where: { $0.tag == LogicProjectData.Send.tag && $0.owner == owner && $0.key == 4 }),
                  let component = OfflinePlugins.pluginIdentity(Array(data.bytes[slot.payload..<slot.end])),
                  component == .nativeType(183) || component == .nativeType(158) else { return false }
            let flags = (0..<15).map { [4, 12, 13].contains($0) ? "1" : "0" }
            let prefix = "\(owner)=4/"
            guard after == prefix + flags.joined(separator: ","),
                  before == prefix + flags.prefix(14).joined(separator: ",") ||
                    (component == .nativeType(158) && before == prefix + flags.prefix(5).joined(separator: ","))
            else { return false }
        }
        return true
    }

    /// What a `requested` or `state` key reads in `data`.
    static func observe(_ keys: some Sequence<String>, in data: LogicProjectData) -> [String: String] {
        let full = state(data)
        let markers = data.markers()
        func marker(_ key: String) -> LogicProjectData.Marker? {
            guard let n = key.split(separator: "#").last.flatMap({ Int($0) }), (1...markers.count).contains(n) else { return nil }
            return markers[n - 1]
        }
        var out: [String: String] = [:]
        for key in keys {
            let label = key.split(separator: ":", maxSplits: 1).last.map(String.init) ?? ""
            let value: String?
            switch key.split(separator: ":", maxSplits: 1).first.map(String.init) ?? key {
            case "deleted":
                let parts = label.split(separator: ":", maxSplits: 1)
                if parts.count == 2, let id = Int(parts[0]), let run = try? data.arrangeRun(), let flat = try? data.flatRun(run),
                   let channel = data.routedChannels().first(where: { $0.label == String(parts[1]) }),
                   !run.contains(where: { data.rowObject(data.records[$0]) == id }),
                   flat.filter({ data.rowObject(data.records[$0]) == id }).count == 1,
                   let registry = data.records.first(where: { $0.tag == LogicProjectData.Registry.tag }) {
                    let gone = LogicProjectData.goneObjectIDs(Array(data.bytes[registry.payload..<registry.end]), floor: id)
                    let objects = data.trackObjects().filter { $0.objectID == id }
                    if gone.contains(id), objects.isEmpty, !channel.inUse, channel.own.allSatisfy({ $0 == 0 }) {
                        value = "released"
                    } else if !gone.contains(id), channel.inUse, objects.count == 1, objects.first?.uuid == channel.own {
                        value = "retained"
                    } else { value = nil }
                } else { value = nil }
            case "send_layout": value = sendLayout(data)
            case "return_fader":
                if let channel = try? data.channel(label) {
                    let rows = data.records.filter { data.isMixerRecord($0) && $0.owner == channel.owner }
                    let bytes = Set(rows.map { data.bytes[$0.payload + LogicProjectData.Channel.faderByteAt] })
                    value = bytes.count == 1 ? bytes.first.map { String($0) } : nil
                } else { value = nil }
            case "fader_word": value = (try? data.channel(label)).map { "\($0.faderWord)" }
            case "pan": value = (try? data.channel(label)).map { "\($0.pan)" }
            case "mute": value = (try? data.channel(label)).map { "\($0.mute)" }
            case "solo": value = (try? data.channel(label)).map { "\($0.solo)" }
            case "tempo": value = data.tempo().map { String(format: "%.4f", $0.bpm) }
            case "marker_tick": value = marker(key).map { "\($0.tick)" }
            case "marker_name": value = marker(key).map(\.name)
            case "marker_count": value = "\(markers.count)"
            case "region_count": value = "\(data.regions().count)"
            case "region_start": value = data.regions().first { "\($0.slot)" == label && $0.kind == .midi }.map { "\($0.start)" }
            case "region_name": value = data.regions().first { "\($0.slot)" == label && $0.kind == .midi }.map(\.name)
            case "track_name": value = (try? data.trackObject(forChannel: label))?.name
            case "track_color": value = (try? data.trackObject(forChannel: label)).map { "\($0.colour)" }
            case "output": value = (try? data.routedChannel(label)).map { data.routing(of: $0).output }
            case "input": value = (try? data.routedChannel(label)).map { data.routing(of: $0).input }
            case "send_level", "send_bus":
                // key is send_level:<slot>:<channel>
                let rest = label.split(separator: ":", maxSplits: 1).map(String.init)
                let s = rest.count == 2 ? Int(rest[0]).flatMap { try? data.send(rest[1], slot: $0) } : nil
                value = s.map { key.hasPrefix("send_level") ? "\($0.levelWord)" : "\($0.bus)" }
            default: value = full[key]
            }
            out[key] = value ?? "missing"
        }
        return out
    }

    // MARK: - Run

    /// Projects this editor created, by canonical path: the only ones `owned: true` may replace.
    /// A caller's word that it owns a path is not proof.
    static let defaultOwnershipLedger = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/LogicProMCP/offline-owned-projects.txt")

    static func canonical(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    /// The ownership token the editor writes inside a bundle it created.
    static let ownerTokenName = ".lpm-offline-owner"

    /// A ledger line: canonical path, the token written inside that bundle, and the bundle's
    /// creation time. A project later made at the same path carries neither.
    struct OwnedEntry: Equatable {
        let path: String
        let token: String
        let created: Int
        var line: String { "\(path)\t\(token)\t\(created)" }
        init(path: String, token: String, created: Int) { self.path = path; self.token = token; self.created = created }
        init?(line: Substring) {
            let f = line.split(separator: "\t").map(String.init)
            guard f.count == 3, let c = Int(f[2]) else { return nil }
            self.init(path: f[0], token: f[1], created: c)
        }
    }

    static func creationTime(_ bundle: URL) -> Int? {
        ((try? FileManager.default.attributesOfItem(atPath: bundle.path))?[.creationDate] as? Date)
            .map { Int($0.timeIntervalSince1970) }
    }

    /// True when the bundle at the entry's path is the one the editor created: same token inside,
    /// same creation time.
    static func identityHolds(_ e: OwnedEntry) -> Bool {
        let bundle = URL(fileURLWithPath: e.path)
        guard let token = try? String(contentsOf: bundle.appendingPathComponent(ownerTokenName), encoding: .utf8),
              token == e.token, creationTime(bundle) == e.created else { return false }
        return true
    }

    /// Valid entries only: one per path, each still naming the bundle it was written for.
    static func ownedEntries(_ ledger: URL, where keep: (OwnedEntry) -> Bool = identityHolds) -> [OwnedEntry] {
        guard let text = try? String(contentsOf: ledger, encoding: .utf8) else { return [] }
        var byPath: [String: OwnedEntry] = [:]
        for line in text.split(separator: "\n") { if let e = OwnedEntry(line: line) { byPath[e.path] = e } }
        return byPath.values.filter(keep).sorted { $0.path < $1.path }
    }

    static func isOwned(_ path: URL, ledger: URL) -> Bool {
        let p = canonical(path).path
        return ownedEntries(ledger).contains { $0.path == p }
    }

    static func writeLedger(_ entries: [OwnedEntry], to ledger: URL) {
        try? FileManager.default.createDirectory(at: ledger.deletingLastPathComponent(), withIntermediateDirectories: true)
        let text = entries.map(\.line).joined(separator: "\n") + (entries.isEmpty ? "" : "\n")
        try? Data(text.utf8).write(to: ledger, options: .atomic)
    }

    /// Marks `path` as created by the editor: a fresh token inside the bundle, then the ledger
    /// rewritten atomically with stale and duplicate entries pruned. A project whose folder is
    /// not there now, such as one on a disconnected disk, keeps its entry.
    @discardableResult
    static func recordOwned(_ path: URL, ledger: URL) -> Bool {
        let bundle = canonical(path)
        let token = UUID().uuidString
        guard (try? Data(token.utf8).write(to: bundle.appendingPathComponent(ownerTokenName), options: .atomic)) != nil,
              let created = creationTime(bundle) else { return false }
        var entries = ownedEntries(ledger) {
            $0.path != bundle.path && (identityHolds($0)
                || !FileManager.default.fileExists(atPath: URL(fileURLWithPath: $0.path).deletingLastPathComponent().path))
        }
        entries.append(OwnedEntry(path: bundle.path, token: token, created: created))
        writeLedger(entries, to: ledger)
        return isOwned(bundle, ledger: ledger)
    }

    /// Every visible file of a bundle with its identity, size and time of change. A recording that
    /// somebody replaces leaves ProjectData as it was, so ProjectData alone does not show it.
    static func files(_ bundle: URL) -> [String: String] {
        let fm = FileManager.default
        var found: [String: String] = [:]
        for name in fm.subpaths(atPath: bundle.path) ?? [] where !name.split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
            guard let a = try? fm.attributesOfItem(atPath: bundle.appendingPathComponent(name).path),
                  a[.type] as? FileAttributeType != .typeDirectory else { continue }
            let changed = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            found[name] = "\(a[.systemFileNumber] ?? "") \(a[.size] ?? "") \(changed)"
        }
        return found
    }

    static func run(_ request: Request, session: Session, now: @Sendable () -> Date = Date.init) async -> Outcome {
        let ownershipLedger = session.ownershipLedger
        func refuse(_ error: String, _ hint: String, _ extra: [String: Any] = [:]) -> Outcome {
            var j: [String: Any] = ["success": false, "verified": false, "state": "C", "error": error, "hint": hint, "write_attempted": false]
            for (k, v) in extra { j[k] = v }
            return Outcome(success: false, json: j)
        }
        let fm = FileManager.default
        let source = canonical(URL(fileURLWithPath: request.source))
        guard request.source.hasPrefix("/"), source.pathExtension == "logicx", fm.fileExists(atPath: source.path) else {
            // A missing project is the world's state, not a malformed parameter.
            return refuse("element_not_found", "source must be an existing absolute .logicx path")
        }
        let target: URL
        if let d = request.destination {
            let raw = URL(fileURLWithPath: d).standardizedFileURL
            target = canonical(raw.deletingLastPathComponent()).appendingPathComponent(raw.lastPathComponent)
            guard d.hasPrefix("/"), target.pathExtension == "logicx", !fm.fileExists(atPath: target.path),
                  fm.fileExists(atPath: target.deletingLastPathComponent().path), target.path != source.path else {
                return refuse("invalid_params", "destination must be a new absolute .logicx path in an existing folder; the tool creates it")
            }
        } else {
            guard isOwned(source, ledger: ownershipLedger) else {
                return refuse("invalid_params", "owned: true edits only a project this editor created (a destination copy of an earlier offline_edit); give destination for any other project")
            }
            let stamp = Int(now().timeIntervalSince1970)
            target = source.deletingLastPathComponent().appendingPathComponent(
                "\(source.deletingPathExtension().lastPathComponent).offline-copy-\(stamp)-\(UUID().uuidString.prefix(8)).logicx")
        }

        guard let sourceID = try? itemID(URL(fileURLWithPath: request.source), directory: true),
              sourceID == (try? itemID(source, directory: true)) else {
            return refuse("invalid_params", "Cannot identify an unlinked source bundle")
        }
        let ownedBytes = request.destination == nil ? (try? load(source).bytes) : nil
        func sourceBound() -> Bool {
            (try? itemID(source, directory: true)) == sourceID &&
                (request.destination != nil || (ownedBytes != nil && isOwned(source, ledger: ownershipLedger)))
        }

        // Logic must hold no document: the verification opens, saves and closes the edited
        // project by front-document path, and must never touch anything else.
        guard let open = await session.openDocuments() else {
            return refuse("readback_unavailable", "Logic's open documents could not be read; nothing was written")
        }
        guard open.isEmpty else {
            return refuse("invalid_params", "Logic has \(open.count) document(s) open; close them first. Offline edits run only with no project open",
                          ["open_document_count": open.count])
        }

        // Plan the edit on the source bytes before touching any file.
        var inverse: [[String: Any]] = []
        var addedPoints: [[String: Any]] = []
        var edited: LogicProjectData
        let original: LogicProjectData
        let before = request.destination == nil ? files(source) : [:]
        do {
            guard sourceBound() else { return refuse("stale_snapshot", "The source bundle or ownership changed") }
            original = try load(source)
            if let ownedBytes, ownedBytes != original.bytes {
                return refuse("stale_snapshot", "Owned project changed during document inventory")
            }
            try original.requireSupportedFormat()
            if let digest = request.flexSource, digest != OfflineOrganize.sha256(original.bytes) {
                return refuse("stale_snapshot", "Saved Flex source changed before planning")
            }
            if let plan = request.organize, OfflineOrganize.sha256(original.bytes) != plan.sourceSHA256 {
                return refuse("stale_snapshot", "the project file changed after it was planned; run organize_plan again. Nothing was written")
            }
            if !request.automationRefs.isEmpty, request.automationRefs != original.automationRefs() {
                return refuse("stale_snapshot", "the project changed after target_ref resolution; run offline_read again")
            }
            edited = original
            for op in request.operations {
                switch op {
                case let .timeline(.flexTiming(region, _, _)):
                    let entry = try edited.regionEntry(region)
                    guard entry.kind == .audio else { throw LogicProjectData.Failure.outOfRange("Flex needs an audio region") }
                    let notes = edited.flexNotes(entryHead: entry.entryHead, regionStart: entry.start)
                    if let reason = edited.flexAnalysisIssue(entry, notes: notes) {
                        // An end mismatch still forbids the edit. The note spans have
                        // passed structural validation, so report an unsafe gap first.
                        if reason == "flex_end_outside_region", case .timeline(.flexTiming(_, _, .merge)) = op {
                            var probe = edited
                            try op.apply(to: &probe)
                        }
                        throw LogicProjectData.Failure.outOfRange(reason)
                    }
                case .timeline(.automationTrim(let lane, _, _)), .timeline(.automationChange(let lane, _)),
                     .timeline(.automationDelete(let lane, _)):
                    inverse.append(try lane.restoreEdit(in: edited))
                default: break
                }
                try op.apply(to: &edited, addedPoint: { addedPoints.append($0) })
            }
            _ = try LogicProjectData(bytes: edited.bytes)
        } catch {
            return refuse("invalid_params", "\(error)")
        }
        // The edit must read back as requested, and change nothing its operations do not touch.
        let expected: [String: String]
        do {
            let want = try requested(request.operations, from: original)
            let got = observe(want.values.keys, in: edited)
            let wrong = want.values.keys.sorted().filter { got[$0] != want.values[$0] }
            guard wrong.isEmpty else {
                return refuse("invalid_params", "the edit would not hold the requested value for \(wrong.joined(separator: ", ")): \(wrong.map { "\(got[$0] ?? "missing") instead of \(want.values[$0] ?? "")" }.joined(separator: "; "))")
            }
            let old = state(original), after = state(edited)
            let collateral = Set(old.keys).union(after.keys).filter { old[$0] != after[$0] && !want.touched.contains($0) }
            guard collateral.isEmpty else {
                return refuse("invalid_params", "the edit would also change \(collateral.sorted().joined(separator: ", ")); nothing was written")
            }
            let edits = request.operations.compactMap { op -> TimelineEdit? in if case .timeline(let e) = op { return e }; return nil }
            expected = TimelineEdit.relaxed(resaveExpectation(after: after, requested: want.values, touched: want.touched), for: edits, in: edited)
        } catch {
            return refuse("invalid_params", "\(error)")
        }

        let owned = request.destination == nil
        let result = owned ? source : target
        let cancellationError = request.organize == nil ? "timeout" : "cancelled"
        if let plan = request.organize {
            guard let identity = try? OfflineOrganize.identity(request.source),
                  identity == plan.json["bundle_identity"], canonical(URL(fileURLWithPath: request.source)) == source,
                  let current = try? load(source), OfflineOrganize.sha256(current.bytes) == plan.sourceSHA256 else {
                return refuse("stale_snapshot", "The source bundle changed before writing.")
            }
            if Task.isCancelled { return refuse("cancelled", "Cancelled before creating the copy.") }
        }
        var copied = false
        let targetID: String
        var beforeRender: FlexPitchTone.Render?
        let proof = request.flexProof
        let sound = proof.flatMap { binding in
            request.operations.first.flatMap { FlexNoteSound.plan($0, proof: binding, original: original, edited: edited) }
        }
        let needsRender = proof?.delta != nil || sound != nil
        let flex = request.operations.contains { op in
            switch op {
            case .timeline(.flexNotes), .timeline(.flexTiming): return true
            default: return false
            }
        }
        if flex, proof == nil, request.flexSource == nil {
            return refuse("invalid_params", "Flex requires a bound saved target or live note_ref")
        }
        do {
            var imports: [String: Data] = [:]
            for case let .audioImport(_, _, wav, folder, contents) in request.operations {
                let input = URL(fileURLWithPath: wav)
                let name = input.lastPathComponent.decomposedStringWithCanonicalMapping
                guard folder == result.appendingPathComponent("Media/Audio Files").path,
                      imports[name] == nil || imports[name] == contents else {
                    throw LogicProjectData.Failure.outOfRange("Conflicting WAV destination: \(name)")
                }
                imports[name] = contents
            }
            // Check the entire batch against the existing package before copying anything.
            if !imports.isEmpty {
                for part in ["Media", "Media/Audio Files"] {
                    let dir = source.appendingPathComponent(part)
                    if fm.fileExists(atPath: dir.path) { _ = try itemID(dir, directory: true) }
                }
                for (name, contents) in imports {
                    let file = source.appendingPathComponent("Media/Audio Files").appendingPathComponent(name)
                    var info = stat()
                    if lstat(file.path, &info) == 0 {
                        _ = try itemID(file, directory: false)
                        guard fm.contents(atPath: file.path) == contents else {
                            throw LogicProjectData.Failure.outOfRange("Conflicting WAV destination: \(name)")
                        }
                    } else if errno != ENOENT { throw LogicProjectData.Failure.outOfRange("Unreadable WAV destination") }
                }
            }
            guard sourceBound(), try load(source).bytes == original.bytes else {
                throw LogicProjectData.Failure.outOfRange("Source changed before copy")
            }
            if flex {
                try proof?.validate(source, expected: original)
            }
            try Task.checkCancellation()
            try fm.copyItem(at: source, to: target)
            copied = true
            targetID = try itemID(target, directory: true)
            guard targetID != sourceID else { throw LogicProjectData.Failure.outOfRange("Copy aliases source") }
            if let proof {
                try proof.checkCopy(target, expected: original)
                if needsRender, proof.renderUnread == nil {
                    beforeRender = try await proof.measure(target, expected: original, session: session)
                    if let hz = beforeRender?.hz, !(abs(69 + 12 * log2(hz / 440) - proof.pitch) <= 0.15) {
                        throw LogicProjectData.Failure.outOfRange("before render disagrees with the analysed note")
                    }
                }
            }
            let media = target.appendingPathComponent("Media/Audio Files")
            if !imports.isEmpty {
                guard sourceBound(), try itemID(target, directory: true) == targetID else {
                    throw LogicProjectData.Failure.outOfRange("Media target changed")
                }
                for dir in [media.deletingLastPathComponent(), media] {
                    if !fm.fileExists(atPath: dir.path) {
                        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
                    }
                    _ = try itemID(dir, directory: true)
                }
                let root = Darwin.open(target.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard root >= 0 else { throw LogicProjectData.Failure.outOfRange("Media bundle unavailable") }
                defer { close(root) }
                let dir = try SecureFD.walkVerified(baseFD: root, ["Media", "Audio Files"]).fd
                defer { close(dir) }
                for (name, contents) in imports {
                    let dest = media.appendingPathComponent(name)
                    if !fm.fileExists(atPath: dest.path) {
                        let fd = try SecureFD.createFile(parentFD: dir, name: name, mode: 0o644)
                        defer { close(fd) }
                        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: contents)
                    }
                }
            }
            try Task.checkCancellation()
            try await replaceProjectData(Data(edited.bytes), in: target, identity: targetID, inventory: session.openDocuments) {
                try proof?.checkCopy(target, expected: original)
                try proof?.validate(source, expected: original)
                for (name, contents) in imports {
                    let dest = media.appendingPathComponent(name)
                    _ = try itemID(dest, directory: false)
                    guard fm.contents(atPath: dest.path) == contents else {
                        throw LogicProjectData.Failure.outOfRange("WAV destination changed: \(name)")
                    }
                }
                guard try load(source).bytes == original.bytes,
                      try load(target).bytes == original.bytes, sourceBound() else {
                    throw LogicProjectData.Failure.outOfRange("Project identity, ownership or content changed")
                }
                try Task.checkCancellation()
            }
            if request.destination != nil { recordOwned(target, ledger: ownershipLedger) }
        } catch {
            var report: [String: Any] = ["write_attempted": copied, "path": result.path,
                                        "copy_retained": copied, "safe_to_retry": false]
            if owned {
                report["project_unchanged"] = true
                if copied { report["copy"] = target.path }
            }
            if flex {
                report["document_left_open"] = copied ? await isOpen(target, session) != false : false
                report["source_unchanged"] = (try? load(source).bytes) == original.bytes
            }
            if Task.isCancelled { return refuse(cancellationError, "Cancelled before writing edits.", report) }
            return refuse("ax_write_failed", "Writing the copy failed: \(error)", report)
        }

        var rounds: [[String: Any]] = []
        var failure: String?
        var leftOpen = false
        var verified: LogicProjectData?
        for round in 1...2 where failure == nil {
            if Task.isCancelled {
                failure = "Cancelled before verification round \(round)"
                break
            }
            let r = await roundTrip(target: target, targetID: targetID, ops: request.operations, expected: expected,
                                    session: session, verified: &verified)
            rounds.append(r.report.merging(["round": round]) { a, _ in a })
            failure = r.failure
            leftOpen = r.stillOpen
        }

        var json: [String: Any] = [
            "path": result.path, "source": source.path, "write_attempted": true,
            "edits": request.operations.count, "rounds": rounds, "expected": expected,
        ]
        let times = rounds.compactMap { $0["front_taken_ms"] as? Int }
        if !times.isEmpty && times.count == rounds.count { json["front_taken_ms"] = times.reduce(0, +) }
        else {
            json["front_taken_ms"] = NSNull()
            json["front_watch"] = "unavailable"
        }
        if flex {
            json["safe_to_retry"] = false
            if failure == nil, needsRender, let proof, let verified {
                do {
                    let actualRegion = try verified.regionEntry(proof.region)
                    let expectedRegion = try edited.regionEntry(proof.region)
                    guard actualRegion.trackObject == expectedRegion.trackObject, actualRegion.start == expectedRegion.start,
                          actualRegion.name == expectedRegion.name, verified.flexKey(actualRegion) == edited.flexKey(expectedRegion),
                          verified.flexState() == edited.flexState() else {
                        throw LogicProjectData.Failure.outOfRange("saved Flex target changed")
                    }
                    var afterRender: FlexPitchTone.Render?
                    if proof.renderUnread == nil {
                        afterRender = try await proof.measure(target, expected: verified, session: session)
                    }
                    try proof.validate(source, expected: original)
                    if let sound, let before = beforeRender?.audio, let after = afterRender?.audio {
                        json["flex_render"] = try sound.compare(before, after)
                    } else if let delta = proof.delta, let beforeHz = beforeRender?.hz, let afterHz = afterRender?.hz {
                        json["flex_render"] = ["before_hz": beforeHz, "after_hz": afterHz, "delta_semitones": 12 * log2(afterHz / beforeHz)]
                        if !FlexPitchProof.matches(beforeHz, afterHz, pitch: proof.pitch, delta: delta) {
                            failure = "rendered pitch does not match the selected note shift"
                        }
                    } else if let delta = proof.delta, let afterHz = afterRender?.hz, !(abs(69 + 12 * log2(afterHz / 440) - proof.pitch - delta) <= 0.15) {
                        failure = "after render disagrees with the edited note"
                    }
                } catch {
                    failure = "Flex render failed: \(error)"
                    leftOpen = await isOpen(target, session) != false
                }
            }
            if Task.isCancelled {
                failure = "Flex edit cancelled after writing"
                leftOpen = await isOpen(target, session) != false
            }
            if failure != nil {
                json["source_unchanged"] = (try? load(source).bytes) == original.bytes
                json["copy_retained"] = copied
            } else if json["flex_render"] == nil {
                if request.operations.contains(where: { op in
                    guard case let .timeline(.flexNotes(_, _, _, changes)) = op else { return false }
                    return changes.contains { if case .formant = $0 { return true }; return false }
                }) {
                    json["flex_render_unread"] = "Formant changes timbre, which has no agreed numeric measure."
                } else if proof == nil {
                    json["flex_render_unread"] = "Saved edit only. Request note_ref for render verification."
                } else if let reason = proof?.renderUnread {
                    json["flex_render_unread"] = reason
                } else if proof?.delta == nil {
                    json["flex_render_unread"] = sound == nil ? "No isolated measurement for this edit."
                        : "No clear isolated note, audible boundary or measurable change in the paired bounces."
                } else {
                    let phase = beforeRender?.hz == nil ? "before" : "after"
                    json["flex_render_unread"] = "No stable isolated F0 in the verified \(phase) bounce"
                }
            }
        }

        func failed(_ error: String, _ hint: String, unchanged: Bool = true) -> Outcome {
            if owned {
                json["project_unchanged"] = unchanged
                json["restored_from_backup"] = false
                json["copy"] = target.path
            }
            json["state_after"] = (try? load(result)).map { snapshot($0) } ?? NSNull()
            return refuse(error, hint, json)
        }

        // A MIDI import keeps its notes' bars and beats; a file tempo that differs is reported, not applied.
        let imports = request.operations.compactMap { op -> [String: Any]? in
            let r: String, n: [LogicProjectData.ImportedNote], bpm: Double?
            switch op {
            case let .regionNotes(a, b, c): (r, n, bpm) = (a, b, c)
            case let .midiRegionImport(a, _, b, c): (r, n, bpm) = (a, b, c)
            default: return nil
            }
            let project = (try? load(target))?.tempo()?.bpm
            return ["region": r, "notes": n.count, "file_bpm": bpm as Any? ?? NSNull(), "project_bpm": project as Any? ?? NSNull(),
                    "tempo_mismatch": bpm.flatMap { b in project.map { abs($0 - b) >= 0.01 } } ?? false]
        }
        if !imports.isEmpty { json["imports"] = imports }
        if failure == nil, !addedPoints.isEmpty { json["added_points"] = addedPoints }
        if failure == nil, inverse.count == request.operations.count, !inverse.isEmpty {
            let refs = verified?.automationRefs() ?? [:]
            for i in inverse.indices {
                guard let channel = inverse[i].removeValue(forKey: "channel") as? String, let ref = refs[channel] else {
                    failure = "the saved automation track could not be identified for restore"
                    break
                }
                inverse[i]["target_ref"] = ref
            }
        }
        if let failure {
            // Sorted JSON previews otherwise end in the full expected snapshot, before the hint.
            json["diagnostic"] = "Round \(rounds.count): \(failure)"
            if leftOpen {
                json["document_left_open"] = true
                json["restored_from_backup"] = false
            }
            if Task.isCancelled { return failed(cancellationError, failure) }
            return failed(leftOpen ? "document_left_open" : "readback_mismatch", failure)
        }
        if !owned && Task.isCancelled { return failed(cancellationError, "Cancelled after verification.") }
        if owned {
            let documents = await session.openDocuments()
            let finished = "The finished edit is at \(target.path)."
            guard documents == [] else {
                return failed(documents == nil ? "readback_unavailable" : "invalid_params",
                              "Cannot confirm that all documents are closed. \(finished)")
            }
            // Only the displaced bundle tells us what was actually at the path at commit.
            func bytes(_ url: URL) -> Data? { try? Data(contentsOf: projectDataURL(url)) }
            guard let verified, (try? itemID(target, directory: true)) == targetID,
                  bytes(target) == Data(verified.bytes) else {
                return failed("stale_snapshot", "The verified copy at \(target.path) changed before it was installed.")
            }
            // Past the deadline the caller has its answer and would never learn of the exchange.
            guard !Task.isCancelled else {
                return failed(cancellationError, "The call ended before the edit was installed. \(finished)")
            }
            let code = session.exchange(source, target)
            guard code == 0 else {
                return failed("ax_write_failed", "Cannot exchange projects: \(String(cString: strerror(code))). \(finished)")
            }
            guard bytes(target) == Data(original.bytes), files(target) == before else {
                let back = session.exchange(source, target)
                let hint = back == 0
                    ? "Project changed. The displaced project is back at \(source.path). The exchanged copy is at \(target.path)."
                    : "Swap back failed: \(String(cString: strerror(back))). The displaced project is at \(target.path). The installed edit is at \(source.path)."
                return failed("stale_snapshot", hint, unchanged: back == 0)
            }
            json["backup"] = target.path
            guard bytes(source) == Data(verified.bytes) else {
                return failed("stale_snapshot", "The installed project changed at \(source.path). Backup kept at \(target.path).", unchanged: false)
            }
            json["ownership_kept"] = recordOwned(source, ledger: ownershipLedger)
        }
        if inverse.count == request.operations.count, !inverse.isEmpty { json["inverse_edits"] = Array(inverse.reversed()) }
        json["state_after"] = verified.map { snapshot($0) } ?? NSNull()
        if flex && json["flex_render"] == nil {
            json.merge(["success": true, "verified": false, "state": "B", "saved_values_verified": true]) { _, new in new }
        } else {
            json.merge(["success": true, "verified": true, "state": "A"]) { _, b in b }
        }
        return Outcome(success: true, json: json)
    }

    static func isOpen(_ target: URL, _ session: Session) async -> Bool? {
        guard let docs = await session.openDocuments() else { return nil }
        return docs.contains { canonical(URL(fileURLWithPath: $0)).path == canonical(target).path }
    }

    static func isFront(_ target: URL, _ session: Session) async -> Bool {
        guard let f = await session.frontDocument() else { return false }
        return canonical(URL(fileURLWithPath: f)).path == canonical(target).path
    }

    /// After a failure with the document possibly open: close it unsaved, then prove it is no longer
    /// open. `open` is true when it is (or may be) still open; `why` says why it was not closed.
    static func abandon(_ target: URL, _ session: Session, targetID: String? = nil) async -> (open: Bool, why: String?) {
        guard await isOpen(target, session) != false else { return (false, nil) }
        if let targetID, (try? itemID(target, directory: true)) != targetID { return (true, "Project bundle changed") }
        let why = await session.close(target.path)
        return (await isOpen(target, session) != false, why)
    }

    /// Open in Logic, read live, save, close, then read the file Logic wrote.
    static func roundTrip(target: URL, targetID: String, ops: [Operation], expected: [String: String],
                          session: Session, verified: inout LogicProjectData?) async -> (report: [String: Any], failure: String?, stillOpen: Bool) {
        let dataURL = (try? projectDataURL(target))
        var report: [String: Any] = [:]
        func fail(_ why: String) async -> (report: [String: Any], failure: String?, stillOpen: Bool) {
            let left = await abandon(target, session, targetID: targetID)
            report["document_left_open"] = left.open
            return (report, [why, left.open ? left.why : nil].compactMap { $0 }.joined(separator: ". "), left.open)
        }
        func bound() -> Bool { (try? itemID(target, directory: true)) == targetID }
        let before = dataURL.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
        if Task.isCancelled { return (report, "cancelled before open", false) }
        guard bound() else { return (report, "Project bundle changed before open", false) }
        // Match the independent HID sender's timestamps without logging document paths.
        func phase(_ name: String) {
            Log.debug("verification_phase=\(name) at=\(Date().timeIntervalSince1970)", subsystem: "project")
        }
        phase("opening")
        let finishWatch = session.watchOpen()
        func finishOpening() { report["front_taken_ms"] = finishWatch() as Any? ?? NSNull() }
        guard await session.open(target.path) else {
            finishOpening()
            return await fail("Logic did not accept the open request")
        }
        phase("waiting_for_document")
        var waited = 0.0
        while !(await isFront(target, session)) {
            if Task.isCancelled { finishOpening(); return await fail("cancelled during open") }
            if waited >= session.openTimeout {
                finishOpening()
                return await fail("the edited project did not become Logic's front document within \(Int(session.openTimeout)) s")
            }
            await session.sleep(1)
            waited += 1
        }
        finishOpening()
        phase("reading")
        report["opened"] = true
        if let want = ops.compactMap({ op -> Double? in if case let .tempo(b) = op { return b }; return nil }).last {
            let live = await session.liveTempo()
            report["live_tempo"] = live as Any? ?? NSNull()
            guard let live, abs(live - want) < 0.01 else {
                return await fail("live_tempo after opening: expected \(want), observed \(live.map { "\($0)" } ?? "unreadable")")
            }
        }
        // Save only while the front document is still ours.
        guard let front = await session.frontDocument() else {
            return await fail("Front document unreadable before save")
        }
        guard canonical(URL(fileURLWithPath: front)).path == canonical(target).path else {
            return await fail("Front document changed before save")
        }
        if Task.isCancelled { return await fail("cancelled before save") }
        phase("saving")
        guard bound(), await session.save(target.path) else {
            return await fail("Logic did not save the edited project")
        }
        guard bound() else { return (report, "Project bundle changed before close", true) }
        // One close, not repeated: its result is read, and a refusal or an unknown result leaves the document as it is.
        phase("closing")
        let notClosed = await session.close(target.path)
        let stillOpen = await isOpen(target, session) != false
        phase("closed")
        guard notClosed == nil, !stillOpen else {
            report["document_left_open"] = stillOpen
            return (report, "Logic did not close the edited project" + (notClosed.map { ". \($0)" } ?? ""), stillOpen)
        }
        guard bound() else { return (report, "Project bundle changed during close", false) }
        report["saved_and_closed"] = true
        let after = dataURL.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
        guard let after, before.map({ after > $0 }) ?? true else {
            return (report, "Logic's save did not rewrite the project file, so it proves nothing", false)
        }
        guard let resaved = try? load(target) else { return (report, "the file Logic saved could not be read", false) }
        guard (try? resaved.requireSupportedFormat()) != nil else {
            return (report, "Logic saved the project in file format \(resaved.fileFormat), not one these edits were measured on", false)
        }
        let got = observe(expected.keys, in: resaved)
        report["readback"] = got
        let wrong = expected.keys.sorted().filter { key in
            guard key == "send_layout", let layout = expected[key], let saved = got[key] else {
                return got[key] != expected[key]
            }
            if let verified, sendLayout(verified) != saved { return true }
            return layout != saved && !savedLayoutMatches(layout, saved, in: resaved)
        }
        guard wrong.isEmpty else {
            if wrong.contains("send_layout") {
                report["saved_property_keys_by_owner"] = sendPropertyKeys(resaved)
            }
            let differences = wrong.map { key in
                "\(key) expected \(expected[key] ?? "missing"), observed \(got[key] ?? "missing")"
            }
            return (report, "Logic's save changed " + differences.joined(separator: " | "), false)
        }
        verified = resaved
        return (report, nil, false)
    }
}
