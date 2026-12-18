import Foundation

/// #1906 phase 3: edit a closed project's file, then prove the edit in Logic.
///
/// The edit goes to a copy this editor makes (`destination`), or, with `owned: true`, to the
/// caller's own project after a backup beside it. It never runs while Logic has a document open.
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

        func apply(to data: inout LogicProjectData) throws {
            switch self {
            case let .fader(c, db): try data.setFader(c, decibels: db)
            case let .pan(c, v): try data.setPan(c, v)
            case let .mute(c, on): try data.setMute(c, on)
            case let .solo(c, on): try data.setSolo(c, on)
            case let .tempo(bpm): try data.setTempo(bpm)
            case let .transpose(r, s): try data.transposeNotes(region: r, semitones: s)
            case let .velocity(r, v): try data.setNoteVelocity(region: r, velocity: v)
            }
        }
    }

    struct Request: Equatable {
        let source: String
        let destination: String?
        let owned: Bool
        let operations: [Operation]
    }

    /// Logic, driven by document path only. Production uses AppleScript; tests inject a fake.
    struct Session: Sendable {
        /// Paths of Logic's open documents; nil when unreadable. Empty when Logic is not running.
        var openDocuments: @Sendable () async -> [String]?
        var open: @Sendable (String) async -> Bool
        /// Path of the front document; nil when there is none or it is unreadable.
        var frontDocument: @Sendable () async -> String?
        var saveFront: @Sendable () async -> Bool
        var closeFront: @Sendable () async -> Bool
        /// The product's live tempo read while the document is open; nil when unreadable.
        var liveTempo: @Sendable () async -> Double?
        var sleep: @Sendable (Double) async -> Void
        var openTimeout: Double = 60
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
            throw fail("give destination (a new copy this tool creates) or owned: true (edit your own project in place), not both")
        }
        guard let raw = params["edits"] as? [[String: Any]], !raw.isEmpty else { throw fail("edits must be a non-empty array") }
        let ops: [Operation] = try raw.map { e in
            let field = e["field"] as? String ?? ""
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
                guard d.isFinite, d == d.rounded() else { throw fail("\(field) needs an integer value") }
                return Int(d)
            }
            func flag() throws -> Bool {
                guard let b = e["value"] as? Bool else { throw fail("\(field) needs a boolean value") }
                return b
            }
            func need(_ s: String?, _ what: String) throws -> String {
                guard let s, !s.isEmpty else { throw fail("\(field) needs \(what)") }
                return s
            }
            switch field {
            case "fader_db": return .fader(channel: try need(channel, "channel"), decibels: try number())
            case "pan": return .pan(channel: try need(channel, "channel"), value: try integer())
            case "mute": return .mute(channel: try need(channel, "channel"), on: try flag())
            case "solo": return .solo(channel: try need(channel, "channel"), on: try flag())
            case "tempo": return .tempo(bpm: try number())
            case "transpose": return .transpose(region: try need(region, "region"), semitones: try integer())
            case "velocity": return .velocity(region: try need(region, "region"), value: try integer())
            default:
                throw fail("unsupported field \(field.isEmpty ? "(none)" : field); supported: fader_db, pan, mute, solo, tempo, transpose, velocity")
            }
        }
        return Request(source: source, destination: destination, owned: owned, operations: ops)
    }

    // MARK: - Files

    static func projectDataURL(_ bundle: URL) throws -> URL {
        let alts = bundle.appendingPathComponent("Alternatives")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: alts.path))?
            .filter { !$0.hasPrefix(".") } ?? []
        guard names.count == 1, let only = names.first else {
            throw LogicProjectData.Failure.notAProject("expected exactly one alternative, found \(names.count)")
        }
        return alts.appendingPathComponent(only).appendingPathComponent("ProjectData")
    }

    static func load(_ bundle: URL) throws -> LogicProjectData {
        try LogicProjectData(bytes: [UInt8](Data(contentsOf: projectDataURL(bundle))))
    }

    static func read(path: String) -> Outcome {
        do {
            let data = try load(URL(fileURLWithPath: path))
            return Outcome(success: true, json: ["success": true, "path": path, "file_format": data.fileFormat,
                                                "editable_format": LogicProjectData.supportedFileFormats.contains(data.fileFormat),
                                                "state": snapshot(data)])
        } catch {
            return Outcome(success: false, json: ["success": false, "verified": false, "state": "C", "error": "element_not_found",
                                                 "hint": "\(error)"])
        }
    }

    static func snapshot(_ data: LogicProjectData) -> [String: Any] {
        var out: [String: Any] = [
            "channels": data.channels().map { c -> [String: Any] in
                ["channel": c.label, "fader_db": c.faderDB.map { ($0 * 100).rounded() / 100 } as Any? ?? "-inf",
                 "pan": c.pan, "mute": c.mute, "solo": c.solo]
            },
            "midi_regions": data.midiRegions().map { r -> [String: Any] in
                ["region": r.name, "note_count": r.notes.count,
                 "notes": r.notes.map { ["tick": $0.tick, "pitch": $0.pitch, "velocity": $0.velocity,
                                         "channel": $0.channel, "length": $0.length] }]
            },
        ]
        if let t = data.tempo() { out["tempo"] = ["bpm": t.bpm, "events": t.eventCount] }
        return out
    }

    // MARK: - Expectations

    /// What the edited fields read in `data`; compared before writing and after each Logic save.
    static func fieldValues(_ ops: [Operation], in data: LogicProjectData) -> [String: String] {
        var out: [String: String] = [:]
        for op in ops {
            switch op {
            case let .fader(c, _): out["fader_word:\(c)"] = (try? data.channel(c)).map { "\($0.faderWord)" } ?? "missing"
            case let .pan(c, _): out["pan:\(c)"] = (try? data.channel(c)).map { "\($0.pan)" } ?? "missing"
            case let .mute(c, _): out["mute:\(c)"] = (try? data.channel(c)).map { "\($0.mute)" } ?? "missing"
            case let .solo(c, _): out["solo:\(c)"] = (try? data.channel(c)).map { "\($0.solo)" } ?? "missing"
            case .tempo: out["tempo"] = data.tempo().map { String(format: "%.4f", $0.bpm) } ?? "missing"
            case let .transpose(r, _), let .velocity(r, _):
                out["notes:\(r)"] = (try? data.region(r)).map { $0.notes.map { "\($0.tick):\($0.pitch):\($0.velocity):\($0.length)" }.joined(separator: ",") } ?? "missing"
            }
        }
        return out
    }

    // MARK: - Run

    static func run(_ request: Request, session: Session, now: @Sendable () -> Date = Date.init) async -> Outcome {
        func refuse(_ error: String, _ hint: String, _ extra: [String: Any] = [:]) -> Outcome {
            var j: [String: Any] = ["success": false, "verified": false, "state": "C", "error": error, "hint": hint, "write_attempted": false]
            for (k, v) in extra { j[k] = v }
            return Outcome(success: false, json: j)
        }
        let fm = FileManager.default
        let source = URL(fileURLWithPath: request.source).standardizedFileURL
        guard request.source.hasPrefix("/"), source.pathExtension == "logicx", fm.fileExists(atPath: source.path) else {
            // A missing project is the world's state, not a malformed parameter.
            return refuse("element_not_found", "source must be an existing absolute .logicx path")
        }
        let target: URL
        if let d = request.destination {
            target = URL(fileURLWithPath: d).standardizedFileURL
            guard d.hasPrefix("/"), target.pathExtension == "logicx", !fm.fileExists(atPath: target.path),
                  fm.fileExists(atPath: target.deletingLastPathComponent().path), target != source else {
                return refuse("invalid_params", "destination must be a new absolute .logicx path in an existing folder; the tool creates it")
            }
        } else {
            target = source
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
        var edited: LogicProjectData
        let original: LogicProjectData
        do {
            original = try load(source)
            try original.requireSupportedFormat()
            edited = original
            for op in request.operations { try op.apply(to: &edited) }
            _ = try LogicProjectData(bytes: edited.bytes)
        } catch {
            return refuse("invalid_params", "\(error)")
        }
        let expected = fieldValues(request.operations, in: edited)

        // Write: a copy we create, or the owned project after a backup beside it.
        var backup: URL?
        do {
            if request.destination != nil {
                try fm.copyItem(at: source, to: target)
            } else {
                let stamp = Int(now().timeIntervalSince1970)
                let b = source.deletingLastPathComponent().appendingPathComponent(
                    "\(source.deletingPathExtension().lastPathComponent).offline-backup-\(stamp).logicx")
                try fm.copyItem(at: source, to: b)
                backup = b
            }
            try Data(edited.bytes).write(to: projectDataURL(target), options: .atomic)
        } catch {
            return refuse("ax_write_failed", "writing the project failed: \(error.localizedDescription)")
        }

        var rounds: [[String: Any]] = []
        var failure: String?
        for round in 1...2 where failure == nil {
            let r = await roundTrip(target: target, ops: request.operations, expected: expected, session: session)
            rounds.append(r.report.merging(["round": round]) { a, _ in a })
            failure = r.failure
        }

        var json: [String: Any] = [
            "path": target.path, "source": source.path, "write_attempted": true,
            "edits": request.operations.count, "rounds": rounds, "expected": expected,
            "state_after": snapshot((try? load(target)) ?? edited),
        ]
        if let backup { json["backup"] = backup.path }
        if let failure {
            if let backup {
                // An owned project that failed verification goes back to what it was.
                _ = try? fm.removeItem(at: target)
                _ = try? fm.copyItem(at: backup, to: target)
                json["restored_from_backup"] = true
            }
            json.merge(["success": false, "verified": false, "state": "C", "error": "readback_mismatch", "hint": failure]) { _, b in b }
            return Outcome(success: false, json: json)
        }
        json.merge(["success": true, "verified": true, "state": "A"]) { _, b in b }
        return Outcome(success: true, json: json)
    }

    /// Open in Logic, read live, save, close, then read the file Logic wrote.
    static func roundTrip(target: URL, ops: [Operation], expected: [String: String],
                          session: Session) async -> (report: [String: Any], failure: String?) {
        var report: [String: Any] = [:]
        let dataURL = (try? projectDataURL(target))
        let before = dataURL.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
        guard await session.open(target.path) else { return (report, "Logic did not accept the open request") }
        var waited = 0.0
        while await session.frontDocument() != target.path {
            if waited >= session.openTimeout {
                return (report, "the edited project did not become Logic's front document within \(Int(session.openTimeout)) s; it may still be open")
            }
            await session.sleep(1)
            waited += 1
        }
        report["opened"] = true
        if let want = ops.compactMap({ op -> Double? in if case let .tempo(b) = op { return b }; return nil }).last {
            let live = await session.liveTempo()
            report["live_tempo"] = live as Any? ?? NSNull()
            guard let live, abs(live - want) < 0.01 else {
                _ = await session.closeFront()
                return (report, "Logic's tempo read \(live.map { "\($0)" } ?? "nothing") after opening, expected \(want)")
            }
        }
        // Save only while the front document is still ours.
        guard await session.frontDocument() == target.path, await session.saveFront() else {
            return (report, "Logic did not save the edited project")
        }
        guard await session.frontDocument() == target.path, await session.closeFront() else {
            return (report, "Logic did not close the edited project; it is still open")
        }
        report["saved_and_closed"] = true
        let after = dataURL.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
        guard let after, before.map({ after > $0 }) ?? true else {
            return (report, "Logic's save did not rewrite the project file, so it proves nothing")
        }
        guard let resaved = try? load(target) else { return (report, "the file Logic saved could not be read") }
        let got = fieldValues(ops, in: resaved)
        report["readback"] = got
        let wrong = expected.keys.sorted().filter { got[$0] != expected[$0] }
        return wrong.isEmpty ? (report, nil) : (report, "Logic's save changed \(wrong.joined(separator: ", "))")
    }
}
