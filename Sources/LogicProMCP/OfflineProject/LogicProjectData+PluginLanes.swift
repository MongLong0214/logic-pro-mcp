// Ported from logicxkit (https://github.com/phierceweb/logicxkit, Apache-2.0), modified.
// Source: src/logicxkit/logic/services/mixer/insert_lanes.py (channel_object, move_lanes,
// _sequence_ends), services/regions/automation.py (named, param_slot), automation_write.py
// (_order), services/song/events.py (events), services/stream/sequence.py (sequences),
// services/mixer/binding.py (bound_objects) at 6713ad3.
import Foundation

/// #1906: a channel's plug-in parameter lanes follow its slots. A point's type word names its
/// insert (0x50 + the slot position, empty slots counted), so a write that moves a slot moves the
/// points on it and one that removes a plug-in takes its points out. They sit in the automation
/// folder of the Environment object the channel is bound to, and in any region automation (an
/// unreferenced sequence) naming that object.
extension LogicProjectData {
    /// The Environment object `channel` is bound to (logicxkit `channel_object`); nil when it is
    /// bound to none, in which case no lane moves.
    func pluginLaneObject(_ channel: String) throws -> Int? {
        let own = try routedChannel(channel).own
        guard own.contains(where: { $0 != 0 }) else { return nil }
        let hits = trackObjects().filter { $0.uuid == own }
        if hits.count > 1 {
            throw Failure.outOfRange("channel \(channel) is bound to \(hits.count) track objects; its automation lanes have no one home")
        }
        return hits.first?.objectID
    }

    /// The inserts (from 1) the channel's own parameter lanes name, each once, sorted.
    func automatedInserts(_ channel: String) throws -> [Int] {
        guard let obj = try pluginLaneObject(channel) else { return [] }
        let recs = OfflinePlugins.records(bytes)
        var out = Set<Int>()
        for (end, folder) in OfflinePlugins.sequenceEnds(recs, object: obj) where folder {
            for e in OfflinePlugins.laneEvents(recs[end].payload) {
                if let s = OfflinePlugins.paramSlot(e.type) { out.insert(s) }
            }
        }
        return out.sorted()
    }
}

extension OfflinePlugins {
    static let seqTag = Array("qeSM".utf8), qesmObjectAt = 234, qesmNameAt = 18, slotOff = 10
    static let referenceType = 0x20, endType = 0xF1, line = 16, dataLine: UInt8 = 0x88
    static let folderName = Array("*Automation".utf8), rootName = Array("Track Automation Root Folder".utf8)

    struct LaneEvent {
        let type: Int
        let head: [UInt8]
        let lines: [[UInt8]]
        var data: [UInt8] { lines.first { $0[7] == dataLine } ?? [UInt8](repeating: 0, count: line) }
        var raw: [UInt8] { head + lines.joined() }
    }

    /// events.py `events`: every event before the end marker, with its continuation lines.
    static func laneEvents(_ payload: [UInt8]) -> [LaneEvent] {
        var out: [LaneEvent] = []
        var head: [UInt8]?, lines: [[UInt8]] = []
        var off = 0
        while off + line <= payload.count {
            let ln = Array(payload[off..<off + line])
            off += line
            if ln[7] & 0x80 != 0 {
                if head != nil { lines.append(ln) }
                continue
            }
            if let h = head { out.append(LaneEvent(type: u16(h, 0), head: h, lines: lines)) }
            if u16(ln, 0) == endType { return out }
            head = ln
            lines = []
        }
        if let h = head { out.append(LaneEvent(type: u16(h, 0), head: h, lines: lines)) }
        return out
    }

    /// automation.py `param_slot`: the insert a parameter point's type word names.
    static func paramSlot(_ type: Int) -> Int? {
        let low = type & 0xFF
        return (paramPoint...paramLast).contains(low) && type & relative == 0 ? low - faderPoint : nil
    }

    /// automation.py `named`: whether the sequence's name field is exactly `name`.
    static func named(_ qesm: [UInt8], _ name: [UInt8]) -> Bool {
        let end = qesmNameAt + name.count + 1
        return qesm.count >= end && Array(qesm[qesmNameAt..<end]) == name + [0]
    }

    /// insert_lanes.py `_sequence_ends`: (the points record, is the track's folder) of every
    /// sequence holding `object`'s automation — its folder, and an unreferenced sequence naming it.
    static func sequenceEnds(_ recs: [Rec], object: Int) -> [(Int, Bool)] {
        var triples: [(start: Int, end: Int, slot: Int)] = []
        var start: Int?
        for (i, r) in recs.enumerated() {
            if r.tagged(seqTag) { start = i } else if r.tagged(qsve), let s = start {
                triples.append((s, i, u16(recs[s].raw, slotOff)))
                start = nil
            }
        }
        var referenced = Set<Int>()
        for t in triples {
            for e in laneEvents(recs[t.end].payload) where e.type == referenceType { referenced.insert(u32(e.data, 0)) }
        }
        var out: [(Int, Bool)] = []
        for t in triples {
            let q = recs[t.start].payload
            guard q.count >= qesmObjectAt + 4, u32(q, qesmObjectAt) == object else { continue }
            let folder = named(q, folderName)
            if folder || !(referenced.contains(t.slot) || named(q, rootName)) { out.append((t.end, folder)) }
        }
        return out
    }

    /// automation_write.py `_order`, compared as Python compares the tuples.
    static func laneOrderLess(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        func key(_ r: [UInt8]) -> [Int] {
            let kind = u16(r, 0)
            return [u32(r, 4), u16(r, 2), kind & 0xFF, Int(r[12]), kind & relative != 0 ? 1 : 0]
        }
        return key(a).lexicographicallyPrecedes(key(b))
    }

    /// insert_lanes.py `move_lanes`: the channel's parameter points on insert `i` moved to
    /// `moves[i]`, dropped where that is nil; points on other inserts stay.
    static func moveLanes(_ data: [UInt8], object: Int?, moves: [Int: Int?]) throws -> (out: [UInt8], moved: Int, dropped: Int) {
        guard let object, !moves.isEmpty else { return (data, 0, 0) }
        let last = paramLast - faderPoint
        for case let to? in moves.values where !(1...last).contains(to) {
            throw fail("insert \(to) has no automation address (1 to \(last)); its lanes cannot follow it")
        }
        let recs = records(data)
        var out = recs.map(\.raw)
        var moved = 0, dropped = 0
        for (end, folder) in sequenceEnds(recs, object: object) {
            let payload = recs[end].payload
            let evs = laneEvents(payload)
            let body = evs.reduce(0) { $0 + line + line * $1.lines.count }
            var kept: [[UInt8]] = [], changed = false
            for e in evs {
                var raw = e.raw
                if let slot = paramSlot(e.type), let to = moves[slot] {
                    changed = true
                    guard let to else { dropped += 1; continue }
                    let word = (e.type & ~0xFF) | (faderPoint + to)
                    raw[0] = UInt8(word & 0xFF)
                    raw[1] = UInt8(word >> 8)
                    moved += 1
                }
                kept.append(raw)
            }
            guard changed else { continue }
            if folder {   // a folder keeps Logic's order (Python's sort is stable: ties keep their order)
                kept = kept.enumerated().sorted { a, b in
                    laneOrderLess(a.element, b.element) || (!laneOrderLess(b.element, a.element) && a.offset < b.offset)
                }.map(\.element)
            }
            out[end] = withPayload(recs[end].raw, Array(kept.joined()) + Array(payload[min(body, payload.count)...]))
        }
        return (moved + dropped > 0 ? reassemble(data, out) : data, moved, dropped)
    }
}
