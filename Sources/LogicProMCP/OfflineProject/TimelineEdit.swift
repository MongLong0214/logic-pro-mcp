import Foundation

/// Edits of what lies on the time line of a closed project: automation points (#884, #1723),
/// selected notes (#302, #303) and tempo events (#304).
enum TimelineEdit: Equatable {
    typealias Data = LogicProjectData
    typealias Failure = LogicProjectData.Failure

    /// A place on the time line, resolved against the project it is used on.
    enum Place: Equatable {
        case tick(Int), bar(Double), marker(String)

        func position(in d: Data) throws -> Int {
            let t: Int
            switch self {
            case .tick(let v): t = v
            case .bar(let b):
                guard b.isFinite, b >= 1, b < 100_000 else { throw Failure.outOfRange("a bar is a number from 1") }
                t = Data.tick(bar: b, d.timeSignatures())
            case .marker(let m): t = try d.marker(m).tick
            }
            guard t >= 0, t < Data.Regions.maxTick else { throw Failure.outOfRange("tick \(t) is outside the project's time line") }
            return t
        }
    }

    enum FlexLimit {
        /// Gain and vibrato stop there in Logic; drift and formant are values Logic was seen to write.
        static let gain = -30.0...30.0, vibrato = 0.0...600.0, drift = -5.0...5.0, formant = -100.0...500.0
    }

    struct Span: Equatable {
        let from: Place, to: Place

        func ticks(in d: Data) throws -> (from: Int, to: Int) {
            let a = try from.position(in: d), b = try to.position(in: d)
            guard a < b else { throw Failure.outOfRange("the range ends at tick \(b), not after its start at tick \(a)") }
            return (a, b)
        }
    }

    struct Lane: Equatable {
        let channel: String, parameter: String
        let slot: Int?
        /// Values are the file's own numbers instead of the parameter's unit.
        let raw: Bool
        var interpolation: String? = nil

        /// Replaying the opposite offset cannot remove boundary points or undo rounding.
        func restoreEdit(in d: Data) throws -> [String: Any] {
            let target = try d.laneTarget(channel: channel, parameter: parameter, slot: slot)
            let points = d.lanes(of: try d.automationHome(channel: channel)).first { $0.id == target.id }?.points ?? []
            let visible = points.filter { !$0.generated }
            let nodes = visible.filter { $0.node }
            var snapshot = points
            if nodes.count == 2, target.scale.line, let first = visible.firstIndex(of: nodes[0]), visible[first + 1] == nodes[1],
               let line = try? Data.lineEvents(target.id, nodes[0], nodes[1]),
               points.filter({ $0.position >= nodes[0].position && $0.position <= nodes[1].position }) == line {
                snapshot = visible
            }
            var edit: [String: Any] = ["field": "automation_set", "channel": channel, "parameter": parameter, "unit": "raw",
                                      "points": snapshot.map { p -> [String: Any] in
                                          ["tick": p.tick, "tick_fraction": p.position & 0xffff, "value": p.value, "event_kind": Int(p.kind)]
                                      }]
            if snapshot.count < points.count { edit["interpolation"] = "line" }
            if let slot { edit["slot"] = slot }
            return edit
        }
    }

    enum TrimScope: Equatable {
        case whole, range(Span), sections(String)
    }

    struct Point: Equatable {
        let at: Place
        let value: Double
        var fraction = 0
        var kind: UInt8? = nil
    }

    enum NoteChange: Equatable {
        case velocity(Int), velocityBy(Int), velocityScale(Double)
        case pitch(Int), pitchBy(Int)
        case move(Int), length(Int), lengthBy(Int), lengthScale(Double)
        case quantize(Int), delete
    }

    /// In the units Logic shows: semitones, percent, dB; a pitch may have a fraction.
    enum FlexChange: Equatable {
        case pitch(Double), pitchBy(Double), correction(Double), gain(Double), vibrato(Double)
        case driftIn(Double), driftOut(Double), formant(Double), reset
    }

    struct NoteSelection: Equatable {
        var span: Span?
        var pitches: ClosedRange<Int> = 0...127
        var velocities: ClosedRange<Int> = 0...127
        var channel: Int?
    }

    case automationSet(Lane, [Point])
    case automationAdd(Lane, Point)
    case automationChange(Lane, Point)
    case automationDelete(Lane, Place)
    case automationClear(Lane, Span?)
    case automationFade(Lane, Span, from: Double?, to: Double)
    case automationTrim(Lane, TrimScope, by: Double)
    case notes(region: String, NoteSelection, [NoteChange])
    case tempoDelete(Int)
    case flexNotes(region: String, NoteSelection, number: Int?, [FlexChange])
    case flexTiming(region: String, note: Int, LogicProjectData.FlexTimingEdit)

    static let fields = ["automation_set", "automation_add", "automation_change", "automation_delete", "automation_clear",
                         "automation_fade", "automation_trim", "notes", "tempo_delete", "flex_notes",
                         "flex_move", "flex_resize", "flex_split", "flex_merge"]

    var lane: Lane? {
        switch self {
        case let .automationSet(l, _), let .automationAdd(l, _), let .automationChange(l, _), let .automationDelete(l, _),
             let .automationClear(l, _), let .automationFade(l, _, _, _), let .automationTrim(l, _, _): return l
        case .notes, .tempoDelete, .flexNotes, .flexTiming: return nil
        }
    }

    // MARK: - Parameters

    static func parse(field: String, _ e: [String: Any], project: String? = nil) throws -> TimelineEdit? {
        guard fields.contains(field) else { return nil }
        func fail(_ s: String) -> Failure { .outOfRange("\(field) \(s)") }
        if field.hasPrefix("flex_"), e.keys.contains(where: { $0.hasSuffix("_ref") }) {
            throw fail("unresolved Flex reference")
        }
        func number(_ d: [String: Any], _ k: String) throws -> Double? {
            guard let v = d[k] else { return nil }
            if let i = v as? Int { return Double(i) }
            if let x = v as? Double, x.isFinite { return x }
            if v as? String == "-inf" { return -.infinity }
            throw fail("needs a number for \(k)")
        }
        func integer(_ d: [String: Any], _ k: String) throws -> Int? {
            guard let x = try number(d, k) else { return nil }
            guard let i = Int(exactly: x), i >= -Data.Regions.maxTick, i <= Data.Regions.maxTick else { throw fail("needs a whole number for \(k)") }
            return i
        }
        func place(_ d: [String: Any], _ prefix: String = "") throws -> Place? {
            var found: [Place] = []
            if let t = try integer(d, prefix + "tick") { found.append(.tick(t)) }
            if let b = try number(d, prefix + "bar") { found.append(.bar(b)) }
            if let m = d[prefix + "marker"] as? String { found.append(.marker(m)) }
            guard found.count <= 1 else { throw fail("takes one of \(prefix)tick, \(prefix)bar and \(prefix)marker") }
            return found.first
        }
        func span(_ d: [String: Any]) throws -> Span? {
            switch (try place(d, "from_"), try place(d, "to_")) {
            case (nil, nil): return nil
            case let (a?, b?): return Span(from: a, to: b)
            default: throw fail("needs both ends of the range: from_bar and to_bar, from_tick and to_tick, or from_marker and to_marker")
            }
        }
        func needed<T>(_ v: T?, _ what: String) throws -> T {
            guard let v else { throw fail("needs \(what)") }
            return v
        }
        let rangeText = "a range (from_bar and to_bar, from_tick and to_tick, or from_marker and to_marker)"
        func point(_ d: [String: Any]) throws -> Point {
            let fraction = try integer(d, "tick_fraction") ?? 0
            guard fraction == 0 || (field == "automation_set" && d["tick"] != nil && (1..<65536).contains(fraction)) else {
                throw fail("tick_fraction needs automation_set with tick and a fraction from 0 to 65535")
            }
            let kind = try integer(d, "event_kind")
            if let kind {
                guard field == "automation_set", e["unit"] as? String == "raw", [0, 1, 0x80, 0x81, 0xa1, 0x40].contains(kind) else {
                    throw fail("event_kind requires a raw automation_set snapshot")
                }
            }
            return Point(at: try needed(try place(d), "tick, bar or marker"), value: try needed(try number(d, "value"), "a value"), fraction: fraction, kind: kind.flatMap { UInt8(exactly: $0) })
        }
        func lane() throws -> Lane {
            let parameter = (e["parameter"] as? String) ?? (e["parameter"] as? Int).map(String.init)
            let unit = e["unit"] as? String
            guard unit == nil || unit == "raw" else { throw fail("takes unit \"raw\" or none") }
            if let mode = e["interpolation"] {
                guard field == "automation_set", let text = mode as? String, ["line", "step"].contains(text) else {
                    throw fail("interpolation must be line or step on automation_set")
                }
            }
            return Lane(channel: try needed(e["channel"] as? String, "channel"), parameter: try needed(parameter, "parameter"),
                        slot: try integer(e, "slot"), raw: unit == "raw", interpolation: e["interpolation"] as? String)
        }
        switch field {
        case "automation_set":
            guard let list = e["points"] as? [[String: Any]], !list.isEmpty else { throw fail("needs points: [{bar or tick, value}]; automation_clear empties a lane") }
            return .automationSet(try lane(), try list.map(point))
        case "automation_add": return .automationAdd(try lane(), try point(e))
        case "automation_change": return .automationChange(try lane(), try point(e))
        case "automation_delete": return .automationDelete(try lane(), try needed(try place(e), "tick, bar or marker"))
        case "automation_clear": return .automationClear(try lane(), try span(e))
        case "automation_fade":
            return .automationFade(try lane(), try needed(try span(e), rangeText), from: try number(e, "from_value"), to: try needed(try number(e, "to_value"), "to_value"))
        case "automation_trim":
            let by = try needed(try number(e, "by"), "by")
            guard by.isFinite, by != 0 else { throw fail("needs a finite by other than 0") }
            let keys: Set<String> = ["field", "channel", "slot", "parameter", "unit", "by", "marker",
                                     "from_marker", "to_marker", "from_tick", "to_tick", "from_bar", "to_bar"]
            if let unknown = e.keys.sorted().first(where: { !keys.contains($0) }) { throw fail("does not take \(unknown)") }
            for key in ["marker", "from_marker", "to_marker"] where e[key] != nil {
                guard let name = e[key] as? String, !name.isEmpty else { throw fail("needs a name for \(key)") }
            }
            let range = try span(e)
            if let marker = e["marker"] as? String {
                guard range == nil else { throw fail("takes marker or a range, not both") }
                return .automationTrim(try lane(), .sections(marker), by: by)
            }
            return .automationTrim(try lane(), range.map(TrimScope.range) ?? .whole, by: by)
        case "tempo_delete": return .tempoDelete(try needed(try integer(e, "point"), "point: the 1-based tempo event number"))
        case "flex_move", "flex_resize", "flex_split", "flex_merge":
            let region = try needed(e["region"] as? String, "region (a unique name or #N)"), note = try needed(try integer(e, "note"), "note: its number in offline_read")
            switch field {
            case "flex_move": return .flexTiming(region: region, note: note, .move(by: try needed(try integer(e, "by_ticks"), "by_ticks (960 per quarter)")))
            case "flex_resize":
                switch (try integer(e, "start_by_ticks"), try integer(e, "end_by_ticks")) {
                case let (by?, nil): return .flexTiming(region: region, note: note, .start(by: by))
                case let (nil, by?): return .flexTiming(region: region, note: note, .end(by: by))
                default: throw fail("needs start_by_ticks or end_by_ticks, one of them")
                }
            case "flex_split": return .flexTiming(region: region, note: note, .split(try needed(try place(e), "tick, bar or marker"), project: project))
            default: return .flexTiming(region: region, note: note, .merge(project: project))
            }
        case "flex_notes":
            var select = NoteSelection(span: try span(e))
            let low = try integer(e, "pitch_from") ?? 0, high = try integer(e, "pitch_to") ?? 127
            guard low >= 0, high <= 127, low <= high else { throw fail("needs pitch_from and pitch_to from 0 to 127, the lower one first") }
            select.pitches = low...high
            guard let set = e["change"] as? [String: Any], !set.isEmpty else { throw fail("needs change: an object such as {\"pitch_by\": 1}") }
            let limits: [(String, ClosedRange<Double>, (Double) -> FlexChange)] = [
                ("pitch", 0...127, FlexChange.pitch), ("pitch_by", -127...127, FlexChange.pitchBy), ("correction_percent", 0...100, FlexChange.correction),
                ("gain_db", FlexLimit.gain, FlexChange.gain), ("vibrato_percent", FlexLimit.vibrato, FlexChange.vibrato),
                ("drift_in", FlexLimit.drift, FlexChange.driftIn), ("drift_out", FlexLimit.drift, FlexChange.driftOut), ("formant", FlexLimit.formant, FlexChange.formant),
            ]
            if let odd = set.keys.sorted().first(where: { k in k != "reset" && !limits.contains { $0.0 == k } }) {
                throw fail("does not know the change \(odd); it knows \((limits.map(\.0) + ["reset"]).joined(separator: ", "))")
            }
            if [set["pitch"], set["pitch_by"], set["correction_percent"]].compactMap({ $0 }).count > 1 { throw fail("takes one of pitch, pitch_by and correction_percent") }
            var changes: [FlexChange] = []
            if let reset = set["reset"] {
                guard reset as? Bool == true, set.count == 1 else { throw fail("takes reset: true alone") }
                changes = [.reset]
            }
            for (key, range, make) in limits {
                guard let v = try number(set, key) else { continue }
                guard range.contains(v) else { throw fail("needs \(key) from \(range.lowerBound) to \(range.upperBound)") }
                changes.append(make(v))
            }
            return .flexNotes(region: try needed(e["region"] as? String, "region (a unique name or #N)"), select, number: try integer(e, "note"), changes)
        default:
            var select = NoteSelection(span: try span(e), channel: try integer(e, "midi_channel"))
            func bounds(_ low: String, _ high: String) throws -> ClosedRange<Int> {
                let a = try integer(e, low) ?? 0, b = try integer(e, high) ?? 127
                guard a <= b, a >= 0, b <= 127 else { throw fail("needs \(low) and \(high) from 0 to 127, the lower one first") }
                return a...b
            }
            select.pitches = try bounds("pitch_from", "pitch_to")
            select.velocities = try bounds("velocity_from", "velocity_to")
            guard let set = e["change"] as? [String: Any], !set.isEmpty else { throw fail("needs change: an object such as {\"velocity_by\": -10}") }
            let known: Set = ["velocity", "velocity_by", "velocity_scale", "pitch", "pitch_by", "move_ticks", "length_ticks", "length_by", "length_scale", "quantize_ticks", "delete"]
            if let odd = set.keys.sorted().first(where: { !known.contains($0) }) { throw fail("does not know the change \(odd); it knows \(known.sorted().joined(separator: ", "))") }
            for (a, b) in [("velocity", "velocity_by"), ("velocity", "velocity_scale"), ("velocity_by", "velocity_scale"), ("pitch", "pitch_by"),
                           ("length_ticks", "length_by"), ("length_ticks", "length_scale"), ("length_by", "length_scale")] where set[a] != nil && set[b] != nil {
                throw fail("takes \(a) or \(b), not both")
            }
            func factor(_ k: String) throws -> Double? {
                guard let f = try number(set, k) else { return nil }
                guard f.isFinite, f > 0, f <= 100 else { throw fail("needs \(k) above 0, 1 leaves the value") }
                return f
            }
            var changes: [NoteChange] = []
            if let gone = set["delete"] {
                guard gone as? Bool == true, set.count == 1 else { throw fail("takes delete: true alone") }
                changes = [.delete]
            }
            if let v = try integer(set, "velocity") { changes.append(.velocity(v)) }
            if let v = try integer(set, "velocity_by") { changes.append(.velocityBy(v)) }
            if let v = try factor("velocity_scale") { changes.append(.velocityScale(v)) }
            if let v = try integer(set, "pitch") { changes.append(.pitch(v)) }
            if let v = try integer(set, "pitch_by") { changes.append(.pitchBy(v)) }
            if let v = try integer(set, "move_ticks") { changes.append(.move(v)) }
            if let v = try integer(set, "quantize_ticks") {
                guard (1...4 * Data.Regions.ppq * 16).contains(v) else { throw fail("needs quantize_ticks from 1 to \(4 * Data.Regions.ppq * 16)") }
                changes.append(.quantize(v))
            }
            if let v = try integer(set, "length_ticks") { changes.append(.length(v)) }
            if let v = try integer(set, "length_by") { changes.append(.lengthBy(v)) }
            if let v = try factor("length_scale") { changes.append(.lengthScale(v)) }
            return .notes(region: try needed(e["region"] as? String, "region (a unique name or #N)"), select, changes)
        }
    }

    // MARK: - Applying

    func apply(to d: inout Data, addedPoint: ([String: Any]) -> Void = { _ in }) throws {
        switch self {
        case let .notes(region, selection, changes): try d.changeNotes(region, selection, changes)
        case let .tempoDelete(n): try d.deleteTempoPoint(n)
        case let .flexNotes(region, selection, number, changes): try d.changeFlexNotes(region, selection, number: number, changes)
        case let .flexTiming(region, note, edit): try d.changeFlexTiming(region, note: note, edit)
        default:
            guard let lane else { return }
            let target = try d.laneTarget(channel: lane.channel, parameter: lane.parameter, slot: lane.slot)
            let home = try d.automationHome(channel: lane.channel)
            let old = d.lanes(of: home).first { $0.id == target.id }?.points ?? []
            guard Data.verifiedLines(target.id, old) else {
                throw Failure.outOfRange("automation samples do not match the line between nodes")
            }
            var new = try points(from: old, target: target, lane: lane, in: d)
            // Logic retains the last playback level until it crosses a point, even
            // for a delayed fade. Raw sets replay exact saved snapshots.
            let start = Data.Regions.barOne << 16
            let fade: Bool
            switch self {
            case .automationSet(_, let list): fade = list.count == 2 && list.first?.kind == nil && (!lane.raw || lane.interpolation == "line")
            case .automationFade: fade = true
            default: fade = false
            }
            let addStart = fade && target.id == .fader(number: Data.AutomationFormat.volume, relative: false)
                && new.allSatisfy { $0.position > start }
            if addStart {
                let level: Double
                if let held = old.last(where: { $0.position <= start }) {
                    level = held.value
                } else {
                    level = try target.scale.raw(d.channel(lane.channel).faderDB ?? -.infinity)
                }
                new.append(.init(position: start, value: level))
            }
            try d.setLane(channel: lane.channel, target.id, new)
            // What was written is read back from the new bytes before anything goes on.
            let back = d.lanes(of: try d.automationHome(channel: lane.channel)).first { $0.id == target.id }?.points ?? []
            guard back.count == new.count, zip(back, new.sorted { $0.position < $1.position }).allSatisfy({ actual, wanted in
                guard actual.position == wanted.position, actual.kind == wanted.kind else { return false }
                if case .fader = target.id { return actual.value * Data.AutomationFormat.faderUnit == (wanted.value * Data.AutomationFormat.faderUnit).rounded() }
                return actual.value * Data.AutomationFormat.valueUnit == Double(Data.AutomationFormat.parameterWord(wanted.value))
            }) else {
                throw Failure.outOfRange("the automation of \(target.name) did not read back as written")
            }
            if addStart, let point = back.first {
                let shown = target.scale.shown(point.value)
                let value: Any = shown == -.infinity ? "-inf" : (shown * 1e4).rounded() / 1e4
                addedPoint(["channel": lane.channel, "parameter": target.name, "tick": point.tick,
                            "raw": point.value, "unit": target.scale.unit, "value": value])
            }
        }
    }

    private func points(from old: [Data.LanePoint], target: Data.LaneTarget, lane: Lane, in d: Data) throws -> [Data.LanePoint] {
        typealias Format = Data.AutomationFormat
        let name = target.name, scale = target.scale
        let isFader: Bool = { if case .fader = target.id { return true }; return false }()
        func raw(_ v: Double) throws -> Double {
            guard lane.raw else { return try scale.raw(v) }
            guard (0...(isFader ? Format.faderMax : 1)).contains(v) else { throw Failure.outOfRange("a raw value of \(name) is 0 to \(isFader ? "127" : "1")") }
            return isFader ? v.rounded() : v
        }
        func position(_ p: Place) throws -> Int { try p.position(in: d) << 16 }
        func made(_ p: Point) throws -> Data.LanePoint { .init(position: try position(p.at) + p.fraction, value: try raw(p.value)) }
        func hit(_ p: Place) throws -> Int {
            let t = try p.position(in: d), hits = old.indices.filter { !old[$0].generated && old[$0].tick == t }
            guard hits.count == 1, let k = hits.first else { throw Failure.outOfRange("\(name) has \(hits.count) points at tick \(t); offline_read lists them") }
            return k
        }
        let visible = old.filter { !$0.generated }
        func segmentValue(_ pos: Int) throws -> Data.LanePoint {
            let prior = visible.last { $0.position <= pos }
            if let prior, prior.position == pos { return prior }
            if let prior, prior.node, let next = visible.first(where: { $0.position > pos }), next.node {
                let level = prior.value + (next.value - prior.value) * Double(pos - prior.position) / Double(next.position - prior.position)
                return .init(position: pos, value: level, kind: Format.node)
            }
            guard let held = prior ?? visible.first else { throw Failure.outOfRange("\(name) has no automation points") }
            return .init(position: pos, value: held.value)
        }
        func rebuilt(_ controls: [Data.LanePoint]) throws -> [Data.LanePoint] {
            var result: [Data.LanePoint] = []
            for point in controls.sorted(by: { $0.position < $1.position }) {
                if let prior = result.last, prior.node && point.node {
                    result += try Data.lineEvents(target.id, prior, point).dropFirst()
                } else {
                    result.append(point)
                }
            }
            return result
        }
        /// A half tick before the range, so the lane keeps its course up to there; none when a point is already in that gap.
        func before(_ start: Int) throws -> [Data.LanePoint] {
            let at = start - Format.edge
            guard start > Data.Regions.barOne << 16, !old.contains(where: { $0.position >= at && $0.position < start }) else { return [] }
            return [.init(position: at, value: try value(at: at))]
        }
        func value(at p: Int) throws -> Double {
            let v = try Data.laneValue(old, at: p, line: scale.line, name: name)
            return isFader ? v.rounded() : v
        }
        // Keep the existing range-trim behaviour for legacy lanes without nodes.
        func filled(_ points: [Data.LanePoint], _ start: Int, _ end: Int) -> [Data.LanePoint] {
            let sorted = points.sorted { $0.position < $1.position }
            var out = sorted
            for (p, q) in zip(sorted, sorted.dropFirst()) where q.position >= start - Format.edge && p.position <= end + Format.edge {
                let long = q.position - p.position, high = q.value - p.value
                let steps = min(Int((abs(high) * (isFader ? 1 : 256)).rounded(.up)), long / (10 * Format.tickUnit))
                guard long > Format.edge, steps > 1 else { continue }
                for i in 1..<steps {
                    let part = Double(i) / Double(steps), v = p.value + high * part
                    out.append(.init(position: p.position + Int(Double(long) * part), value: isFader ? v.rounded() : v))
                }
            }
            return out
        }
        // Only regenerate spans incident to the edited node. Other spans can
        // have native fractional positions or a different sampling interval.
        func replaceNode(_ k: Int, with replacement: Data.LanePoint?) throws -> [Data.LanePoint] {
            let left = old[..<k].lastIndex { !$0.generated }
            let right = old[(k + 1)...].firstIndex { !$0.generated }
            var result = Array(old.prefix((left ?? -1) + 1))
            let previous = left.map { old[$0] }
            let next = right.map { old[$0] }
            if let replacement {
                if let previous, previous.node {
                    result += try Data.lineEvents(target.id, previous, replacement).dropFirst()
                } else {
                    result.append(replacement)
                }
                if let next, next.node {
                    result += try Data.lineEvents(target.id, replacement, next).dropFirst().dropLast()
                }
            } else if let previous, previous.node, let next, next.node {
                result += try Data.lineEvents(target.id, previous, next).dropFirst().dropLast()
            }
            if let right { result += old[right...] }
            return result
        }
        switch self {
        case let .automationSet(_, list):
            if list.contains(where: { $0.kind != nil }) {
                guard lane.raw, lane.interpolation != "step", list.allSatisfy({ $0.kind != nil }) else {
                    throw Failure.outOfRange("incomplete automation snapshot")
                }
                let snapshot: [Data.LanePoint] = try list.map { p in
                    _ = try raw(p.value)
                    return .init(position: try position(p.at) + p.fraction, value: p.value, kind: p.kind ?? 0)
                }
                guard lane.interpolation == "line" else { return snapshot }
                let nodes = snapshot.filter { $0.node }
                guard nodes.count == 2, scale.line, snapshot.allSatisfy({ $0.node || $0.position < nodes[0].position || $0.position > nodes[1].position }) else {
                    throw Failure.outOfRange("invalid line snapshot")
                }
                return try snapshot.filter { !$0.node } + Data.lineEvents(target.id, nodes[0], nodes[1])
            }
            let pair = try list.map(made).sorted { $0.position < $1.position }
            let automatic = !lane.raw && target.id == .fader(number: Format.volume, relative: false)
                && pair.count == 2 && pair[0].value != pair[1].value
            if lane.interpolation == "line" || (lane.interpolation == nil && automatic) {
                guard pair.count == 2, scale.line else { throw Failure.outOfRange("a line needs two points on a continuous lane") }
                return try Data.lineEvents(target.id, pair[0], pair[1])
            }
            return pair
        case let .automationAdd(_, p):
            var new = try made(p)
            guard !old.contains(where: { !$0.generated && $0.position == new.position }) else { throw Failure.outOfRange("\(name) already has a point at tick \(new.tick); use automation_change") }
            if let left = old.last(where: { !$0.generated && $0.position < new.position }), left.node,
               let right = old.first(where: { !$0.generated && $0.position > new.position }), right.node {
                new.kind = Format.node
                let first = try Data.lineEvents(target.id, left, new)
                let second = try Data.lineEvents(target.id, new, right)
                let outside = old.filter { $0.position < left.position || $0.position > right.position }
                return outside + first + Array(second.dropFirst())
            }
            return old + [new]
        case let .automationChange(_, p):
            let k = try hit(p.at)
            let updated = Data.LanePoint(position: old[k].position, value: try raw(p.value), kind: old[k].kind)
            if old[k].node { return try replaceNode(k, with: updated) }
            var out = old
            out[k] = updated
            return out
        case let .automationDelete(_, at):
            let k = try hit(at)
            if old[k].node { return try replaceNode(k, with: nil) }
            var out = old
            out.remove(at: k)
            return out
        case let .automationClear(_, span):
            guard let span else {
                guard !old.isEmpty else { throw Failure.outOfRange("\(name) has no automation points") }
                return []
            }
            let (a, b) = try span.ticks(in: d)
            let start = a << 16, end = b << 16
            guard old.contains(where: { !$0.generated && (start...end).contains($0.position) }) else { throw Failure.outOfRange("\(name) has no automation points from tick \(a) to \(b)") }
            let left = old.lastIndex { !$0.generated && $0.position < start }
            let right = old.firstIndex { !$0.generated && $0.position > end }
            var kept = Array(old.prefix((left ?? -1) + 1))
            if let left, let right, old[left].node, old[right].node {
                kept += try Data.lineEvents(target.id, old[left], old[right]).dropFirst().dropLast()
            }
            if let right { kept += old[right...] }
            return kept
        case let .automationFade(_, span, from, to):
            guard scale.line || lane.raw else { throw Failure.outOfRange("\(name) moves in steps or its course between points is not known; set points instead") }
            let (a, b) = try span.ticks(in: d), start = a << 16, end = b << 16
            let first: Double
            if let from {
                first = try raw(from)
            } else {
                guard !old.isEmpty else { throw Failure.outOfRange("\(name) has no automation yet, so from_value is needed") }
                first = try segmentValue(start).value
            }
            var controls = visible.filter { $0.position < start || $0.position > end }
            if start > Data.Regions.barOne << 16, let prior = visible.last(where: { $0.position < start }),
               prior.position < start - Format.edge {
                controls.append(try segmentValue(start - Format.edge))
            }
            controls.append(.init(position: start, value: first, kind: Format.node))
            controls.append(.init(position: end, value: try raw(to), kind: Format.node))
            return try rebuilt(controls)
        case let .automationTrim(_, scope, by):
            guard let first = old.first else { throw Failure.outOfRange("\(name) has no automation to trim; change the parameter itself, or add points first") }
            guard scale.line else { throw Failure.outOfRange("\(name) moves in steps or its course is unknown; set points instead") }
            var changed = false
            func shifted(_ point: Data.LanePoint) throws -> Data.LanePoint {
                let v = point.value
                if !lane.raw && scale.shown(v) == -.infinity { return point }
                let next = lane.raw ? try raw(v + by) : try scale.raw(scale.shown(v) + by)
                let stored = isFader ? next : Double(Format.parameterWord(next)) / Format.valueUnit
                guard lane.raw ? stored != v : scale.shown(stored) != scale.shown(v) else {
                    throw Failure.outOfRange("a change of \(by) \(scale.unit) is smaller than one step of \(name)")
                }
                changed = true
                return .init(position: point.position, value: stored, kind: point.kind)
            }
            func checked(_ points: [Data.LanePoint]) throws -> [Data.LanePoint] {
                guard changed else { throw Failure.outOfRange("\(name) has only silence to trim") }
                return points
            }
            if visible.contains(where: { $0.node }) {
                // Mark both sides of each switch. The half-tick gap preserves the
                // untrimmed slope and keeps a subsequent endpoint edit local.
                var switches: [(position: Int, active: Bool)] = []
                var active = false
                switch scope {
                case .whole: active = true
                case .range(let range):
                    let (a, b) = try range.ticks(in: d)
                    switches = [(a << 16, true), ((b << 16) + Format.edge, false)]
                case .sections(let marker):
                    let markers = d.markers()
                    guard markers.contains(where: { $0.name == marker }) else { throw Failure.outOfRange("no marker named \(marker)") }
                    for (i, m) in markers.enumerated() where (m.name == marker) != (switches.last?.active ?? false) {
                        guard i == 0 || markers[i - 1].tick < m.tick else { throw Failure.outOfRange("ambiguous markers at tick \(m.tick)") }
                        switches.append((try position(.tick(m.tick)), m.name == marker))
                    }
                }
                var controls = visible
                for change in switches {
                    let pos = change.position
                    if pos > Data.Regions.barOne << 16,
                       !visible.contains(where: { $0.position >= pos - Format.edge && $0.position < pos }) {
                        controls.append(try segmentValue(pos - Format.edge))
                    }
                    if !visible.contains(where: { $0.position == pos }) { controls.append(try segmentValue(pos)) }
                }
                var index = 0
                let moved = try controls.sorted(by: { $0.position < $1.position }).map { point in
                    while index < switches.count && switches[index].position <= point.position {
                        active = switches[index].active
                        index += 1
                    }
                    if active { return try shifted(point) }
                    return point
                }
                return try rebuilt(checked(moved))
            }
            let span: Span
            switch scope {
            case .whole: return try checked(old.map(shifted))
            case .sections(let marker):
                // Logic holds each point until the next. Switch at each section boundary
                // using the original held value, even when no point falls in the section.
                let markers = d.markers()
                guard markers.contains(where: { $0.name == marker }) else { throw Failure.outOfRange("no marker named \(marker)") }
                var out: [Data.LanePoint] = [], active = false, index = 0
                var held = first.value
                for (i, m) in markers.enumerated() {
                    let match = m.name == marker
                    guard match != active else { continue }
                    guard i == 0 || markers[i - 1].tick < m.tick else { throw Failure.outOfRange("ambiguous markers at tick \(m.tick)") }
                    let pos = try position(.tick(m.tick))
                    while index < old.count && old[index].position < pos {
                        held = old[index].value
                        out.append(active ? try shifted(old[index]) : old[index])
                        index += 1
                    }
                    if out.isEmpty && pos > Data.Regions.barOne << 16 {
                        out.append(.init(position: pos - Format.edge, value: held))
                    }
                    active = match
                    if index == old.count || old[index].position != pos {
                        let edge = Data.LanePoint(position: pos, value: held)
                        out.append(active ? try shifted(edge) : edge)
                    }
                }
                for p in old.dropFirst(index) { out.append(active ? try shifted(p) : p) }
                return try checked(out)
            case .range(let range): span = range
            }
            let (a, b) = try span.ticks(in: d), start = a << 16, end = b << 16
            let inside = old.filter { $0.position > start && $0.position < end }
            let edges = [Data.LanePoint(position: start, value: try value(at: start)), .init(position: end, value: try value(at: end))]
            let moved = try checked((edges + inside).map(shifted))
            let after = end + Format.edge
            let tail = old.contains { $0.position > end && $0.position <= after } ? [] : [Data.LanePoint(position: after, value: try value(at: after))]
            return filled(old.filter { $0.position < start || $0.position > end } + (try before(start)) + moved + tail, start, end)
        case .notes, .tempoDelete, .flexNotes, .flexTiming: return old
        }
    }

    // MARK: - Proof

    /// The `state` keys this edit may change.
    func touchedKeys(in d: Data) throws -> [String] {
        switch self {
        case .notes(let region, _, _): return ["region:\(try d.regionEntry(region).slot)"]
        case .tempoDelete: return ["tempo_map"]
        case .flexNotes(let region, _, _, _), .flexTiming(let region, _, _): return [d.flexKey(try d.regionEntry(region))]
        default:
            guard let lane else { return [] }
            var keys = ["automation:\(lane.channel)"]
            if lane.slot != nil { keys.append("plugins:\(lane.channel)#0") }
            return keys
        }
    }

    /// Each track's automation and each MIDI region's other events, for the comparison of what an
    /// edit must leave alone. Ignore selection changes but verify line nodes and generated event kinds.
    static func state(_ d: Data) -> [String: String] {
        var out = d.flexState()
        let labels = d.channelLabelsByObject()
        func hex(_ b: ArraySlice<UInt8>) -> String { b.map { String(format: "%02x", $0) }.joined() }
        for home in d.automationHomes() {
            // An unreferenced sequence can also be the one that places the regions: only its points count here.
            let points = d.events(of: home.events).filter { home.isTrack || Data.laneID(Array(d.bytes[$0.head..<($0.head + 16)])) != nil }
            let text = points.map { event in
                let kind = d.bytes[event.head + 15]
                let size = kind == Data.AutomationFormat.node || kind == Data.AutomationFormat.generated ? 16 : 15
                return hex(d.bytes[event.head..<(event.head + size)])
            }.joined(separator: ",")
            guard !text.isEmpty else { continue }
            let key = (home.isTrack ? "automation:" : "region_automation:") + (labels[home.object] ?? "object \(home.object)")
            out[key] = out[key].map { $0 + ";" + text } ?? text
        }
        for s in d.sequences() {
            guard let content = d.midiContent(s) else { continue }
            let others = content.events.filter { $0.type & 0xF0 != Data.Regions.note }
            guard !others.isEmpty else { continue }
            let slot = Data.u16(d.bytes, s.header.start + Data.Markers.slotAt)
            out["events:\(slot)"] = others.map { "\($0.type):\($0.tick):\(d.bytes[$0.head + 11]):\(d.bytes[$0.head + 12])" }.joined(separator: ",")
        }
        return out
    }

    /// Logic sets a channel's own fader or pan from its lane when it saves (measured on 13.0), so
    /// after an edit of such a lane that one value is not held against the save; the rest is.
    static func relaxed(_ expected: [String: String], for edits: [TimelineEdit], in d: Data) -> [String: String] {
        var out = expected
        for lane in edits.compactMap(\.lane) where out["automation:\(lane.channel)"] == nil { out["automation:\(lane.channel)"] = "missing" }
        for lane in edits.compactMap(\.lane) where lane.slot == nil {
            guard let c = try? d.channel(lane.channel), out.removeValue(forKey: "ch:\(lane.channel)#0") != nil else { continue }
            let own = Set(edits.compactMap(\.lane).filter { $0.channel == lane.channel && $0.slot == nil }.map { $0.parameter.lowercased() })
            if !own.contains("volume"), !own.contains("volume_relative") { out["fader_word:\(c.label)"] = "\(c.faderWord)" }
            if !own.contains("pan") { out["pan:\(c.label)"] = "\(c.pan)" }
            if !own.contains("mute") { out["mute:\(c.label)"] = "\(c.mute)" }
            if !own.contains("solo") { out["solo:\(c.label)"] = "\(c.solo)" }
        }
        return out
    }
}

extension LogicProjectData {
    /// Changes the selected notes of a MIDI region; every other line keeps its bytes. A note is
    /// selected by where it starts: at or after the range's start and before its end.
    mutating func changeNotes(_ which: String, _ select: TimelineEdit.NoteSelection, _ changes: [TimelineEdit.NoteChange]) throws {
        let r = try editableRegion(which, "changing notes", needsNoOffset: true)
        guard let s = r.sequence, let length = r.length else { throw Failure.unknownRegion(which) }
        let span = try select.span?.ticks(in: self)
        let (evs, tail) = try split(s.events)
        func kind(_ e: EventLines) -> Int { Int(e.head[0]) & 0xF0 }
        guard !evs.contains(where: { kind($0) == Regions.noteOff }) else { throw Failure.outOfRange("a note-off line (0x80) in region \(which): unmeasured, not edited") }
        var selected = 0
        var out: [EventLines] = []
        for e in evs {
            let local = Self.tick(e.head), start = r.start + local - Regions.barOne
            guard kind(e) == Regions.note, span.map({ start >= $0.from && start < $0.to }) ?? true,
                  select.pitches.contains(Int(e.head[12])), select.velocities.contains(Int(e.head[11])),
                  select.channel.map({ $0 == Int(e.head[0]) & 0x0F + 1 }) ?? true else { out.append(e); continue }
            selected += 1
            if changes == [.delete] { continue }
            guard let k = e.lines.firstIndex(where: { $0[7] == Regions.lengthLine }) else {
                throw Failure.outOfRange("a note at tick \(start) in region \(which) has no length line; not edited")
            }
            var at = start, pitch = Int(e.head[12]), velocity = Double(e.head[11]), long = Double(Self.u32(e.lines[k], 12))
            for c in changes {
                switch c {
                case .velocity(let v): velocity = Double(v)
                case .velocityBy(let v): velocity += Double(v)
                case .velocityScale(let f): velocity = (velocity * f).rounded()
                case .pitch(let v): pitch = v
                case .pitchBy(let v): pitch += v
                case .move(let v): at += v
                case .quantize(let g): at = Regions.barOne + Int((Double(at - Regions.barOne) / Double(g) + 0.5).rounded(.down)) * g
                case .length(let v): long = Double(v)
                case .lengthBy(let v): long += Double(v)
                case .lengthScale(let f): long = (long * f).rounded()
                case .delete: break
                }
            }
            guard (0...127).contains(pitch) else { throw Failure.outOfRange("the note at tick \(start) would get pitch \(pitch); a pitch is 0 to 127") }
            guard (1...127).contains(velocity) else { throw Failure.outOfRange("the note at tick \(start) would get velocity \(Int(velocity)); a velocity is 1 to 127") }
            guard long >= 1, long < Double(Regions.maxTick) else { throw Failure.outOfRange("the note at tick \(start) would get a length of \(Int(long)) ticks") }
            guard at == start || (at >= r.start && at < r.start + length) else {
                throw Failure.outOfRange("the note at tick \(start) would move to tick \(at), outside region \(which); not supported")
            }
            var head = Self.withTick(e.head, at - r.start + Regions.barOne), lines = e.lines
            if velocity != Double(e.head[11]) { Self.put32(&head, 8, Self.velocityWord(Int(velocity))) }
            head[12] = UInt8(pitch)
            Self.put32(&lines[k], 12, Int(long))
            out.append((head, lines))
        }
        guard selected > 0 else { throw Failure.outOfRange("no note of region \(which) matches the selection; nothing to change") }
        if evs.contains(where: { kind($0) == 0xA0 }) {
            throw Failure.outOfRange("region \(which) holds polyphonic aftertouch, which belongs to single notes; not edited")
        }
        guard !out.isEmpty else { throw Failure.outOfRange("this would leave region \(which) empty; delete the region in Logic instead") }
        self = try replacingPayload(of: s.events, with: Self.joined(try Self.loggedOrder(out), tail))
    }

    /// Deletes the `number`th tempo event (1-based, time order; not the first). Later events' time
    /// words move by what the deletion does to the stepped map; a drawn curve is refused.
    mutating func deleteTempoPoint(_ number: Int) throws {
        guard let (track, _) = tempoTrack() else { throw Failure.unsupportedTempoMap("the project has no tempo track") }
        func word(_ e: EventLines, _ at: Int) -> Int { Self.u32(e.lines.first { $0[7] == Regions.dataLine } ?? [UInt8](repeating: 0, count: 16), at) }
        var (evs, tail) = try split(track)
        let order = evs.indices.filter { Self.u16(evs[$0].head, 0) == Tempo.eventType }.sorted { Self.tick(evs[$0].head) < Self.tick(evs[$1].head) }
        guard number != 1 else { throw Failure.outOfRange("the first tempo event is the project's tempo and cannot be deleted; change it with tempo_point") }
        guard number > 1, number <= order.count else { throw Failure.outOfRange("there is no tempo event #\(number); the map has \(order.count)") }
        guard order.allSatisfy({ evs[$0].lines.count == 1 && evs[$0].lines[0][7] == Regions.dataLine }) else {
            throw Failure.unsupportedTempoMap("the tempo map holds a drawn curve; deleting one of its events is not supported")
        }
        let before = order.map { (tick: Self.tick(evs[$0].head), bpm: Double(word(evs[$0], 0)) / Tempo.scale) }
        var after = before
        after.remove(at: number - 1)
        let origin = (tick: before[0].tick, word: word(evs[order[0]], TempoMapLayout.timeAt))
        for k in order.dropFirst(number) {
            let t = Self.tick(evs[k].head), old = word(evs[k], TempoMapLayout.timeAt), was = Self.timeWord(before, origin: origin, at: t)
            guard abs(old - was) <= TempoMapLayout.modelSlack else {
                throw Failure.unsupportedTempoMap("the later tempo events' time words do not fit a stepped map (a drawn curve); deleting an earlier event is not supported")
            }
            Self.put32(&evs[k].lines[0], TempoMapLayout.timeAt, old + Self.timeWord(after, origin: origin, at: t) - was)
        }
        evs.remove(at: order[number - 1])
        self = try replacingPayload(of: track, with: Self.joined(evs, tail))
    }
}
