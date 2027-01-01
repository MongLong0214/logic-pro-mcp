// Ported from logicxkit (https://github.com/phierceweb/logicxkit, Apache-2.0), modified.
// Source: src/logicxkit/logic/services/regions/automation.py, automation_write.py, automation_names.py,
// services/mixer/slider.py, services/song/signature.py at 6713ad3.
import Foundation

/// Track automation in a closed project (#884, #1723).
///
/// The sequence named `Track Automation Root Folder` references one folder per track; the folder's
/// `qeSM` names the track's object 204 bytes past its padded name. The folder's own name is in
/// Logic's language ("*Automation", "*오토메이션"), so a folder is found by the reference and never
/// by its name (1,872 saves, 12.3 to 13.0). A point is a 16-byte line: type at +0, 1/65536 tick at
/// +2, tick at +4. Type 0x50 is a fader (value byte +11, fader number +12; bit 15: the relative
/// lane), 0x51 to 0x5F a parameter of insert 1 to 15 (value u32 at +8 over 2^31, parameter +12).
extension LogicProjectData {
    enum AutomationFormat {
        static let objectAfterName = 204, numberAt = 12, kindAt = 15
        static let node: UInt8 = 0xa1, generated: UInt8 = 0x40
        static let faderUnit = Double(1 << 24)
        static let volume = 7, pan = 10, mute = 9, solo = 3
        static let flag = 0x4000
        static let valueUnit = Double(1 << 31), faderMax = 127.0
        static func parameterWord(_ value: Double) -> Int {
            min(Int((value * valueUnit).rounded()), (1 << 31) - 1)
        }
        /// Logic's own point at a region's border lies half a tick before it.
        static let edge = 0x8000, tickUnit = 0x10000
    }

    enum LaneID: Hashable {
        case fader(number: Int, relative: Bool)
        case parameter(slot: Int, index: Int)
    }

    /// `position` counts 1/65536 ticks; `value` is what the file holds: 0-127 for a fader, 0...1 for a parameter.
    struct LanePoint: Equatable {
        let position: Int
        let value: Double
        var kind: UInt8 = 0
        var tick: Int { position >> 16 }
        var generated: Bool { kind == AutomationFormat.generated }
        var node: Bool { kind == AutomationFormat.node }
    }

    // LB-193: the event word is fixed point, including the low 24 bits of a fader.
    static func lineEvents(_ id: LaneID, _ a: LanePoint, _ b: LanePoint) throws -> [LanePoint] {
        let stride = 15 * AutomationFormat.tickUnit
        let length = b.position - a.position
        guard length > 0 else { throw Failure.outOfRange("two points at tick \(a.tick); one position holds one point") }
        guard length / stride <= 1_000_000 else { throw Failure.outOfRange("automation line exceeds one million events") }
        let unit: Double
        switch id {
        case .fader: unit = AutomationFormat.faderUnit
        case .parameter: unit = AutomationFormat.valueUnit
        }
        let start = min(Int((a.value * unit).rounded()), Int(Int32.max))
        let end = min(Int((b.value * unit).rounded()), Int(Int32.max))
        var result = [LanePoint(position: a.position, value: a.value, kind: AutomationFormat.node)]
        for offset in Swift.stride(from: stride, to: length, by: stride) {
            // Logic truncates the signed delta toward zero, not the resulting word.
            let delta = length.dividingFullWidth((end - start).multipliedFullWidth(by: offset)).quotient
            let value = Double(start + delta) / unit
            result.append(.init(position: a.position + offset, value: value, kind: AutomationFormat.generated))
        }
        result.append(.init(position: b.position, value: b.value, kind: AutomationFormat.node))
        return result
    }

    /// Only hide samples that can be reconstructed from the two advertised nodes.
    static func verifiedLines(_ id: LaneID, _ points: [LanePoint]) -> Bool {
        var left: Int?
        for i in points.indices where !points[i].generated {
            if let a = left {
                if points[a].node && points[i].node {
                    let length = points[i].position - points[a].position
                    guard length > 0, (length - 1) / (15 * AutomationFormat.tickUnit) == i - a - 1,
                          let line = try? lineEvents(id, points[a], points[i]),
                          points[a...i].elementsEqual(line) else { return false }
                } else if i != a + 1 { return false }
            } else if i != 0 { return false }
            left = i
        }
        return points.last?.generated != true
    }

    struct AutomationHome {
        let object: Int
        let events: Record
        /// False for a region's own automation, which is read only.
        let isTrack: Bool
    }

    func automationHomes() -> [AutomationHome] {
        OfflinePlugins.automationSequences(OfflinePlugins.records(bytes)).map {
            AutomationHome(object: $0.object, events: records[$0.end], isTrack: $0.folder)
        }
    }

    static func laneID(_ head: [UInt8]) -> LaneID? {
        let type = u16(head, 0), number = Int(head[AutomationFormat.numberAt])
        if type & ~OfflinePlugins.relative == OfflinePlugins.faderPoint { return .fader(number: number, relative: type & OfflinePlugins.relative != 0) }
        return OfflinePlugins.paramSlot(type).map { .parameter(slot: $0, index: number) }
    }

    static func lanePoint(_ head: [UInt8], _ id: LaneID) -> LanePoint {
        let value: Double
        switch id {
        case .fader: value = Double(u32(head, 8)) / AutomationFormat.faderUnit
        case .parameter: value = Double(u32(head, 8)) / AutomationFormat.valueUnit
        }
        return LanePoint(position: u32(head, 4) << 16 | u16(head, 2), value: value, kind: head[AutomationFormat.kindAt])
    }

    static func laneLine(_ id: LaneID, _ p: LanePoint) throws -> EventLines {
        guard p.tick >= 0, p.tick < Regions.maxTick else { throw Failure.outOfRange("an automation point lies at tick 0 to \(Regions.maxTick - 1)") }
        var head = [UInt8](repeating: 0, count: 16)
        put32(&head, 4, p.tick)
        head[2] = UInt8(p.position & 0xFF); head[3] = UInt8((p.position >> 8) & 0xFF)
        let type: Int, number: Int
        switch id {
        case let .fader(n, relative):
            (type, number) = (OfflinePlugins.faderPoint | (relative ? OfflinePlugins.relative : 0), n)
            guard (0...AutomationFormat.faderMax).contains(p.value) else { throw Failure.outOfRange("an automation value is 0 to 127 in Logic's own steps, not \(p.value)") }
            put32(&head, 8, Int((p.value * AutomationFormat.faderUnit).rounded()))
        case let .parameter(slot, index):
            (type, number) = (OfflinePlugins.faderPoint + slot, index)
            guard (0...1).contains(p.value) else { throw Failure.outOfRange("a plug-in parameter point is 0 to 1, not \(p.value)") }
            put32(&head, 8, AutomationFormat.parameterWord(p.value))
        }
        head[0] = UInt8(type & 0xFF); head[1] = UInt8(type >> 8)
        head[AutomationFormat.numberAt] = UInt8(number)
        head[AutomationFormat.kindAt] = p.kind
        return (head, [])
    }

    func lanes(of home: AutomationHome) -> [(id: LaneID, points: [LanePoint])] {
        var order: [LaneID] = [], found: [LaneID: [LanePoint]] = [:]
        for e in events(of: home.events) {
            let head = Array(bytes[e.head..<(e.head + 16)])
            guard let id = Self.laneID(head) else { continue }
            if found[id] == nil { order.append(id) }
            found[id, default: []].append(Self.lanePoint(head, id))
        }
        return order.map { id in (id, (found[id] ?? []).sorted { $0.position < $1.position }) }
    }

    /// The folder of the track a channel belongs to.
    func automationHome(channel: String) throws -> AutomationHome {
        try automationHome(of: trackObject(forChannel: channel), channel: channel)
    }

    func automationHome(uuid: [UInt8]) throws -> AutomationHome {
        try automationHome(of: trackObject(uuid: uuid), channel: routedChannel(uuid: uuid).label)
    }

    private func automationHome(of object: TrackObject, channel: String) throws -> AutomationHome {
        let hits = automationHomes().filter { $0.isTrack && $0.object == object.objectID }
        guard hits.count == 1, let home = hits.first else {
            throw Failure.outOfRange("channel \(channel) has \(hits.count) automation folders; Logic makes one for every track")
        }
        return home
    }

    /// Replaces one lane's points and keeps every other line of the folder as it is.
    mutating func setLane(channel: String, _ id: LaneID, _ points: [LanePoint]) throws {
        let home = try automationHome(channel: channel)
        let (evs, tail) = try split(home.events)
        let mine = evs.filter { Self.laneID($0.head) == id }
        guard mine.allSatisfy({ $0.lines.isEmpty && Self.u16($0.head, 0) & AutomationFormat.flag == 0 }) else {
            throw Failure.outOfRange("this lane holds points of a kind whose meaning is not known; it is read but not edited")
        }
        let sorted = points.sorted { $0.position < $1.position }
        for (a, b) in zip(sorted, sorted.dropFirst()) where a.position == b.position {
            throw Failure.outOfRange("two points at tick \(a.tick); one position holds one point")
        }
        guard Self.verifiedLines(id, sorted) else {
            throw Failure.outOfRange("automation samples do not match the line between nodes")
        }
        let merged = evs.filter { Self.laneID($0.head) != id } + (try sorted.map { try Self.laneLine(id, $0) })
        let ordered = merged.enumerated().sorted { a, b in
            OfflinePlugins.laneOrderLess(a.element.head, b.element.head)
                || (!OfflinePlugins.laneOrderLess(b.element.head, a.element.head) && a.offset < b.offset)
        }.map(\.element)
        self = try replacingPayload(of: home.events, with: Self.joined(ordered, tail))
    }

    // MARK: - What a lane addresses

    struct LaneTarget {
        let id: LaneID
        let name: String
        let plugin: String?
        let scale: AutomationScale
    }

    private func slotPayload(channel: String, position: Int) throws -> [UInt8]? {
        let owner = try self.channel(channel).owner, recs = OfflinePlugins.records(bytes)
        let first = OfflinePlugins.slotIndexBase(recs), base = try OfflinePlugins.propertyKeyBase(recs)
        let matches = recs.filter { $0.tagged(OfflinePlugins.ucua) && $0.owner == owner && $0.key - first + 1 == position }
        guard !matches.isEmpty else { return nil }
        guard matches.count == 1, let record = matches.first,
              OfflinePlugins.isPluginSlot(record, base: base, first: first),
              OfflinePlugins.pluginIdentity(record.payload) != nil else {
            throw Failure.outOfRange("cannot identify one plug-in in slot \(position) of \(channel)")
        }
        return record.payload
    }

    func laneTarget(channel: String?, _ id: LaneID) -> LaneTarget {
        switch id {
        case .fader(AutomationFormat.volume, false): return LaneTarget(id: id, name: "volume", plugin: nil, scale: .volume)
        case .fader(AutomationFormat.volume, true): return LaneTarget(id: id, name: "volume_relative", plugin: nil, scale: .fader(line: true))
        case .fader(AutomationFormat.pan, false): return LaneTarget(id: id, name: "pan", plugin: nil, scale: .pan)
        case .fader(AutomationFormat.mute, false): return LaneTarget(id: id, name: "mute", plugin: nil, scale: .fader(line: false))
        case .fader(AutomationFormat.solo, false): return LaneTarget(id: id, name: "solo", plugin: nil, scale: .fader(line: false))
        case let .fader(n, relative):
            return LaneTarget(id: id, name: "fader \(n)" + (relative ? " relative" : ""), plugin: nil, scale: .fader(line: false))
        case let .parameter(slot, index):
            guard let channel, let p = try? slotPayload(channel: channel, position: slot) else {
                return LaneTarget(id: id, name: "parameter \(index)", plugin: nil, scale: .fraction(line: false))
            }
            let plugin = OfflinePlugins.displayName(p)
            guard let row = OfflinePluginParameters.rows(for: p).first(where: { $0.index == index }) else {
                return LaneTarget(id: id, name: "parameter \(index)", plugin: plugin, scale: .fraction(line: false))
            }
            return LaneTarget(id: id, name: row.name, plugin: plugin, scale: row.scale)
        }
    }

    /// `parameter` is volume, pan, mute, solo or volume_relative; with a slot, the plug-in's parameter name or number.
    func laneTarget(channel: String, parameter: String, slot: Int?) throws -> LaneTarget {
        guard let slot else {
            let faders: [String: LaneID] = [
                "volume": .fader(number: AutomationFormat.volume, relative: false), "volume_relative": .fader(number: AutomationFormat.volume, relative: true),
                "pan": .fader(number: AutomationFormat.pan, relative: false), "mute": .fader(number: AutomationFormat.mute, relative: false),
                "solo": .fader(number: AutomationFormat.solo, relative: false),
            ]
            guard let id = faders[parameter.lowercased()] else {
                throw Failure.outOfRange("no automation parameter \(parameter); use volume, pan, mute, solo or volume_relative, or give slot for a plug-in parameter")
            }
            return laneTarget(channel: channel, id)
        }
        guard (1...15).contains(slot) else { throw Failure.outOfRange("automation addresses insert slots 1 to 15") }
        guard let p = try slotPayload(channel: channel, position: slot) else { throw Failure.outOfRange("channel \(channel) has no plug-in in slot \(slot)") }
        if let n = Int(parameter) {
            guard (0...255).contains(n) else { throw Failure.outOfRange("a parameter number is 0 to 255") }
            return laneTarget(channel: channel, .parameter(slot: slot, index: n))
        }
        let rows = OfflinePluginParameters.rows(for: p), wanted = OfflinePluginParameters.key(parameter)
        guard let row = rows.first(where: { OfflinePluginParameters.key($0.name) == wanted }) else {
            throw Failure.outOfRange("\(OfflinePlugins.displayName(p)) in slot \(slot) has no parameter named \(parameter)"
                + (rows.isEmpty ? "; its parameter names are not known, give the number offline_read lists" : "; it has: " + rows.map(\.name).joined(separator: ", ")))
        }
        return laneTarget(channel: channel, .parameter(slot: slot, index: row.index))
    }

    /// The value Logic draws at `position`: a straight line between two points in what the file
    /// holds, the nearest point's value outside them. A stepped lane keeps the earlier point's value.
    static func laneValue(_ points: [LanePoint], at position: Int, line: Bool, name: String) throws -> Double {
        guard let after = points.firstIndex(where: { $0.position >= position }) else {
            guard let last = points.last else { throw Failure.outOfRange("\(name) has no automation points") }
            return last.value
        }
        let b = points[after]
        if b.position == position || after == 0 { return b.value }
        let a = points[after - 1]
        if a.value == b.value { return a.value }
        guard line else {
            throw Failure.outOfRange("the value of \(name) at tick \(position >> 16) lies between two points of a parameter that may move in steps; add a point there first")
        }
        return a.value + (b.value - a.value) * Double(position - a.position) / Double(b.position - a.position)
    }

    // MARK: - Bars

    struct TimeSignature: Equatable {
        let tick: Int
        let numerator: Int
        let denominator: Int
        var barTicks: Int { Regions.ppq * 4 * numerator / denominator }
    }

    /// The project's time signatures in time order; 4/4 when the file holds none.
    func timeSignatures() -> [TimeSignature] {
        for s in sequences().prefix(6) {
            let evs = events(of: s.events)
            guard evs.contains(where: { $0.type == 0x30 || $0.type == 0x32 }) else { continue }
            let found = evs.filter { $0.type == 0x30 && bytes[$0.head + 12] > 0 && bytes[$0.head + 11] <= 6 }
                .map { TimeSignature(tick: $0.tick, numerator: Int(bytes[$0.head + 12]), denominator: 1 << Int(bytes[$0.head + 11])) }
                .sorted { $0.tick < $1.tick }
            if !found.isEmpty { return found }
            break
        }
        return [TimeSignature(tick: 0, numerator: 4, denominator: 4)]
    }

    /// (bar, its tick, the bar length from there) where a signature starts, bar 1 first.
    private static func barSpans(_ signatures: [TimeSignature]) -> [(bar: Double, tick: Int, length: Int)] {
        let first = signatures.last { $0.tick <= Regions.barOne } ?? signatures[0]
        var out = [(bar: 1.0, tick: Regions.barOne, length: first.barTicks)]
        for s in signatures where s.tick > Regions.barOne {
            let p = out[out.count - 1]
            out.append((p.bar + Double(s.tick - p.tick) / Double(p.length), s.tick, s.barTicks))
        }
        return out
    }

    static func tick(bar: Double, _ signatures: [TimeSignature]) -> Int {
        let spans = barSpans(signatures), s = spans.last { $0.bar <= bar } ?? spans[0]
        return Int((Double(s.tick) + (bar - s.bar) * Double(s.length)).rounded())
    }

    static func bar(tick: Double, _ signatures: [TimeSignature]) -> Double {
        let spans = barSpans(signatures), s = spans.last { Double($0.tick) <= tick } ?? spans[0]
        return s.bar + (tick - Double(s.tick)) / Double(s.length)
    }

    // MARK: - Reading

    /// A closed file has no live session registry. Bind references to the exact ProjectData read.
    func automationRefs(labels: [Int: String]? = nil) -> [String: String] {
        let digest = OfflineOrganize.sha256(bytes)
        var refs: [String: String] = [:]
        for (object, label) in labels ?? channelLabelsByObject() {
            refs[label] = "offline_\(digest)_\(object)"
        }
        return refs
    }

    func automationSnapshot() -> [[String: Any]] {
        let labels = channelLabelsByObject(), signatures = timeSignatures()
        let refs = automationRefs(labels: labels)
        let names = Dictionary(trackObjects().map { ($0.objectID, $0.name ?? "") }, uniquingKeysWith: { a, _ in a })
        return automationHomes().compactMap { home in
            let found = lanes(of: home)
            guard !found.isEmpty, home.isTrack || names[home.object] != nil else { return nil }
            let label = labels[home.object]
            return [
                "channel": label as Any? ?? NSNull(), "track": names[home.object] as Any? ?? NSNull(),
                "target_ref": (home.isTrack ? label.flatMap { refs[$0] } : nil) as Any? ?? NSNull(),
                "track_object": home.object, "source": home.isTrack ? "track" : "region",
                "lanes": found.map { id, events -> [String: Any] in
                    let verified = Self.verifiedLines(id, events)
                    let points = verified ? events.filter { !$0.generated } : events
                    let t = laneTarget(channel: label, id)
                    var lane: [String: Any] = [
                        "parameter": t.name, "unit": t.scale.unit, "point_count": points.count,
                        "points": points.enumerated().map { i, p -> [String: Any] in
                            var o: [String: Any] = ["tick": p.tick, "raw": (p.value * 1e6).rounded() / 1e6,
                                                    "bar": (Self.bar(tick: Double(p.position) / Double(AutomationFormat.tickUnit), signatures) * 1e4).rounded() / 1e4]
                            if verified && p.node && i + 1 < points.count && points[i + 1].node { o["interpolation"] = "line" }
                            if p.position & 0xFFFF != 0 { o["tick_fraction"] = p.position & 0xFFFF }
                            let shown = t.scale.shown(p.value)
                            o["value"] = shown == -.infinity ? "-inf" : (shown * 1e4).rounded() / 1e4
                            return o
                        },
                    ]
                    if verified, points.count == 3, points[0].kind == 0, points[0].position == Regions.barOne << 16,
                       points[1].node, points[2].node, var rows = lane["points"] as? [[String: Any]] {
                        lane["start_point"] = rows.removeFirst()
                        lane["points"] = rows
                        lane["point_count"] = rows.count
                    }
                    if case let .parameter(slot, index) = id { lane["slot"] = slot; lane["parameter_number"] = index }
                    if let plugin = t.plugin { lane["plugin"] = plugin }
                    return lane
                },
            ]
        }
    }

    /// Track object to channel label, for the channels bound to exactly one object by a unique label.
    func channelLabelsByObject() -> [Int: String] {
        let used = Dictionary(grouping: channels(), by: \.label)
        let own = Dictionary(routedChannels().map { ($0.owner, $0.own) }, uniquingKeysWith: { a, _ in a })
        var out: [Int: String] = [:]
        let objects = Dictionary(grouping: trackObjects(), by: \.uuid)
        for (label, list) in used where list.count == 1 {
            guard let u = own[list[0].owner], u.contains(where: { $0 != 0 }), let hits = objects[u], hits.count == 1 else { continue }
            out[hits[0].objectID] = label
        }
        return out
    }
}

/// What a point's number means. Without a measured scale the file's own number is given.
enum AutomationScale: Equatable {
    case volume, pan
    /// A fader number 0-127 with no measured unit; `line` when it moves continuously.
    case fader(line: Bool)
    /// A plug-in parameter, 0...1.
    case fraction(line: Bool)
    case onOff
    case slider(Slider, unit: String)

    /// A Controls slider as measured: an automation point lands on position floor(value x per + offset).
    struct Slider: Equatable {
        let points: [(position: Double, value: Double)]
        let per: Double, offset: Double, tiesUp: Bool

        static func == (a: Self, b: Self) -> Bool {
            a.per == b.per && a.offset == b.offset && a.tiesUp == b.tiesUp && a.points.count == b.points.count
                && zip(a.points, b.points).allSatisfy { $0.position == $1.position && $0.value == $1.value }
        }

        /// The value at a position; between samples a line, for a frequency-like range in octaves.
        func value(at position: Double) -> Double {
            guard let k = points.firstIndex(where: { $0.position >= position }) else { return points[points.count - 1].value }
            if points[k].position == position || k == 0 { return points[k].value }
            let a = points[k - 1], b = points[k], f = (position - a.position) / (b.position - a.position)
            let low = points.map(\.value).min() ?? 0, high = points.map(\.value).max() ?? 0
            if low > 0, high / low > 20 { return a.value * pow(b.value / a.value, f) }
            return a.value + (b.value - a.value) * f
        }

        func shown(_ raw: Double) -> Double {
            value(at: max(0, min((raw * per + offset + 1e-9).rounded(.down), points[points.count - 1].position)))
        }

        /// The 0...1 in the middle of the position whose value is nearest.
        func raw(_ wanted: Double) -> Double {
            var best = 0, distance = Double.infinity
            for u in 0...Int(points[points.count - 1].position) where (Double(u) - offset) / per <= 1 {
                let d = (abs(value(at: Double(u)) - wanted) * 1e6).rounded() / 1e6
                if d < distance || (d == distance && tiesUp) { (best, distance) = (u, d) }
            }
            return min(1, max(0, (Double(best) + 0.5 - offset) / per))
        }

        var range: ClosedRange<Double> {
            let v = points.map(\.value)
            return (v.min() ?? 0)...(v.max() ?? 0)
        }
    }

    var unit: String {
        switch self {
        case .volume: return "dB"
        case .pan: return "pan"
        case .fader: return "0_to_127"
        case .fraction: return "0_to_1"
        case .onOff: return "off_0_on_1"
        case .slider(_, let unit): return unit.isEmpty ? "plugin_value" : unit
        }
    }

    /// Whether the parameter moves continuously, so a slope between two points means something.
    var line: Bool {
        switch self {
        case .volume, .pan, .slider: return true
        case .fader(let line), .fraction(let line): return line
        case .onOff: return false
        }
    }

    func shown(_ raw: Double) -> Double {
        switch self {
        case .volume: return raw <= 0 ? -.infinity : 40 * log10(raw / LogicProjectData.Channel.unity)
        case .pan: return raw - 64
        case .fader, .fraction: return raw
        case .onOff: return raw * 128 >= 0.5 ? 1 : 0
        case .slider(let s, _): return s.shown(raw)
        }
    }

    func raw(_ shown: Double) throws -> Double {
        func check(_ r: ClosedRange<Double>) throws {
            guard r.contains(shown) else { throw LogicProjectData.Failure.outOfRange("\(shown) \(unit) is outside \(r.lowerBound) to \(r.upperBound)") }
        }
        switch self {
        case .volume:
            if shown == -.infinity { return 0 }
            guard shown.isFinite, shown <= LogicProjectData.Channel.topDB else { throw LogicProjectData.Failure.outOfRange("a volume is -inf or a number of dB up to 6") }
            return min((LogicProjectData.Channel.unity * pow(10, shown / 40)).rounded(), AutomationFormat.faderMax)
        case .pan: try check(-64...63); return (shown + 64).rounded()
        case .fader: try check(0...127); return shown.rounded()
        case .fraction: try check(0...1); return shown
        case .onOff: try check(0...1); return shown >= 0.5 ? 1 : 0
        case .slider(let s, _): try check(s.range); return s.raw(shown)
        }
    }

    private typealias AutomationFormat = LogicProjectData.AutomationFormat
}

/// Names and scales of the parameters of Logic's own plug-ins, by the number a lane carries.
enum OfflinePluginParameters {
    struct Row {
        let index: Int
        let name: String
        let scale: AutomationScale
    }

    static func rows(for payload: [UInt8]) -> [Row] {
        guard let type = OfflinePlugins.findBlocks(payload).max(by: { $0.floats < $1.floats })?.type else { return [] }
        let same = OfflinePluginParameterData.tables.filter { $0.type == type }, variant = OfflinePlugins.pluginVariant(payload)
        let table: OfflinePluginParameterData.Table?
        if let variant, same.contains(where: { $0.variant != nil }) {
            table = same.first { $0.variant == variant }
        } else {
            table = same.first { $0.plain }
        }
        return table.map { parse($0.rows) } ?? []
    }

    static func parse(_ rows: String) -> [Row] {
        rows.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count == 5, let index = Int(f[0]) else { return nil }
            if f[3] == "switch" { return Row(index: index, name: f[1], scale: .onOff) }
            if f[3] == "choice" { return Row(index: index, name: f[1], scale: .fraction(line: false)) }
            let s = f[4].split(separator: ",").compactMap { Double($0) }
            guard s.count == 4 else { return Row(index: index, name: f[1], scale: .fraction(line: true)) }
            let points = OfflinePluginParameterData.curves[Int(s[0])].split(separator: ",").compactMap { pair -> (position: Double, value: Double)? in
                let v = pair.split(separator: ":").compactMap { Double($0) }
                return v.count == 2 ? (v[0], v[1]) : nil
            }
            return Row(index: index, name: f[1], scale: .slider(.init(points: points, per: s[1], offset: s[2], tiesUp: s[3] == 1), unit: f[2]))
        }
    }

    /// A name's letters and digits, with sharps and flats kept, so spelling and spacing do not matter.
    static func key(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: "♯", with: "sharp").replacingOccurrences(of: "#", with: "sharp")
            .replacingOccurrences(of: "♭", with: "flat").replacingOccurrences(of: "∞", with: "inf")
            .filter { $0.isLetter || $0.isNumber }
    }
}

extension OfflinePlugins {
    /// Every sequence holding automation: the folders the root folder references, and the
    /// unreferenced sequences naming a track object (a region's own automation).
    static func automationSequences(_ recs: [Rec]) -> [(end: Int, object: Int, folder: Bool)] {
        var triples: [(start: Int, end: Int, slot: Int)] = []
        var start: Int?
        for (i, r) in recs.enumerated() {
            if r.tagged(seqTag) { start = i } else if r.tagged(qsve), let s = start {
                triples.append((s, i, u16(recs[s].raw, slotOff)))
                start = nil
            }
        }
        var referenced = Set<Int>(), folders = Set<Int>()
        for t in triples {
            let slots = laneEvents(recs[t.end].payload).filter { $0.type == referenceType }.map { u32($0.data, 0) }
            referenced.formUnion(slots)
            if named(recs[t.start].payload, rootName) { folders.formUnion(slots) }
        }
        return triples.compactMap { t in
            let q = recs[t.start].payload
            guard q.count >= qesmNameAt, !named(q, rootName),
                  let at = LogicProjectData.sequenceObjectOffset(size: q.count, nameLength: u16(q, qesmNameAt - 2),
                                                                indexEntry: false) else { return nil }
            let folder = folders.contains(t.slot) || named(q, folderName)
            guard folder || !referenced.contains(t.slot) else { return nil }
            return (t.end, u32(q, at), folder)
        }
    }
}
