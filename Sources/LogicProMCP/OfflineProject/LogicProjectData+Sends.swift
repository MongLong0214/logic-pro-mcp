// Ported from logicxkit (https://github.com/phierceweb/logicxkit, Apache-2.0), modified.
// Source: src/logicxkit/logic/services/mixer/{sends,sends_write,slotkeys}.py, stream/{keyflags,recbuild}.py at 6713ad3.
import Foundation

/// #1906 phase 3: adding and removing a send, and a send's mode and bypass, in a closed project.
///
/// Nothing is synthesised: a new send is a clone of one the project already carries (the
/// channel's own, else the project's first), else of the send Logic made on a blank project.
/// Only the fields the files prove are set — owner, key, slot word +4, bus word +20, a fresh
/// instance UUID at +44 and the bus channel's UUID at +60, the class word +0 by the project's
/// format — and the level, mode, bypass and independent pan of the send Logic adds, unless given.
/// The channel's own `OCuA` flags one u32 per satellite key from +132 (sends at keys 0-2:
/// +132, +136, +140); every writer that adds or drops a satellite re-syncs them.
///
/// Payload bytes: +16 1 in Post Pan mode, +17 the level's high byte, +18 1 in Pre Fader mode
/// (Post Fader is +16 and +18 both 0), +19 1 when bypassed, +22 bit 4 Independent Pan.
extension LogicProjectData {
    enum SendWrite {
        static let classAt = 0, postPanAt = 16, preFaderAt = 18, bypassAt = 19
        static let optionsAt = 22, independentPan: UInt8 = 4, instanceUUIDAt = 44
        static let modes: [String: (postPan: UInt8, preFader: UInt8)] = [
            "post pan": (1, 0), "post fader": (0, 0), "pre fader": (0, 1),
        ]
        /// The class word at +0 by the project's file format: 72 on every 12.x save, 68 on every
        /// Logic 13.0 save on hand. A format outside it keeps the template's word.
        static let classByFormat: [Int: Int] = [2513: 72, 2514: 68]
        /// The send Logic Pro 12.3.1 wrote on a blank project (logicxkit `data/logic/send-12.3.1.json`,
        /// public corpus levels-resave-logic -> send-bus-1-logic): Logic-written bytes, 36-byte
        /// header then the 76-byte payload. Cloned only when the project carries no send.
        static let packagedHeader = "5543754105000e0000002400000000000000000000000200000002004c00000000000000"
        static let packagedPayload = "48000000000000000000351200000000010000000200000000000000400000000000000000000000000000006a9d70e8aec511f1ab102ee3480567b36a9d70deaec511f1adf519f96a473e87"
        static let channelBaseAt = 28, slotBases: Set<Int> = [2, 3, 4], leastBase = 2
        static let baseLoweredOn: Set<Int> = [2513, 2514]
    }

    enum KeyFlags {
        static let flagsAt = 132, countAt = 26, mixerMin = 160
        static let baseByVersion: [Int: Int] = [7: 132 + 20 + 1 + 48, 6: 169]
    }

    // MARK: - Public edits

    /// Adds a send from channel `label` to `Bus bus` in the lowest free slot and returns that slot
    /// (1-based). `decibels`, `mode` and `bypassed` default to those of the send Logic adds
    /// (-inf, post pan, not bypassed).
    @discardableResult
    mutating func addSend(_ label: String, bus: Int, decibels: Double? = nil, mode: String? = nil,
                          bypassed: Bool? = nil) throws -> Int {
        guard (1...256).contains(bus) else { throw Failure.outOfRange("a send bus is 1 to 256") }
        if let mode, SendWrite.modes[mode] == nil {
            throw Failure.outOfRange("a send's mode is post pan, post fader or pre fader")
        }
        let level = try decibels.map { try Self.sendLevelWord(decibels: $0) }
        let owner = try channel(label).owner
        let mine = sends(owner: owner)
        let used = Set(mine.map(\.record.key))
        guard let key = Send.keys.first(where: { !used.contains($0) }) else {
            throw Failure.outOfRange("channel \(label) already carries three sends")
        }
        if let twin = mine.first(where: { $0.bus == bus }) {
            throw Failure.outOfRange("channel \(label) already sends to Bus \(bus) (slot \(twin.slot + 1)); set that one instead")
        }
        let b = try auxFedBus(bus)
        if key == 2, slotBaseNeedsMove(rebaseFrom: 2) {
            var next = self
            try next.moveSlotBase(from: 2, to: 4)
            let slot = try next.addSend(label, bus: bus, decibels: decibels, mode: mode, bypassed: bypassed)
            self = next
            return slot
        }

        var (head, payload) = sendTemplate(owner: owner)
        if let word = SendWrite.classByFormat[fileFormat] { Self.put32(&payload, SendWrite.classAt, word) }
        Self.put32(&payload, Send.slotAt, key << 16)
        let busWord = bus + sendBase()
        payload[Send.busAt] = UInt8(busWord & 0xFF)
        payload[Send.busAt + 1] = UInt8((busWord >> 8) & 0xFF)
        payload.replaceSubrange(SendWrite.instanceUUIDAt..<(SendWrite.instanceUUIDAt + Route.uuidLength), with: Self.freshUUID())
        payload.replaceSubrange(Send.destUUIDAt..<(Send.destUUIDAt + Route.uuidLength), with: b)
        // As Logic adds a send: its level, mode, bypass and independent pan.
        let logic = Self.hexBytes(SendWrite.packagedPayload)
        for at in [SendWrite.postPanAt, Send.levelAt, SendWrite.preFaderAt, SendWrite.bypassAt] { payload[at] = logic[at] }
        payload[SendWrite.optionsAt] = payload[SendWrite.optionsAt] & ~SendWrite.independentPan
            | logic[SendWrite.optionsAt] & SendWrite.independentPan
        payload.replaceSubrange(Send.levelWordAt..<(Send.levelWordAt + 4), with: logic[Send.levelWordAt..<(Send.levelWordAt + 4)])
        Self.applySettings(&payload, at: 0, level: level, mode: mode, bypassed: bypassed)

        head.replaceSubrange(0..<4, with: Array(Send.tag.utf8))
        Self.put32(&head, 28, payload.count)
        Self.put16(&head, 14, owner)
        Self.put16(&head, 18, key)

        var chunks = records.map { Array(bytes[$0.start..<$0.end]) }
        chunks.insert(head + payload, at: try placement(owner: owner, key: key))
        self = try Self.rebuilt(prefix: Array(bytes[0..<Self.bodyStart]), chunks)
        try syncKeyFlags()
        return key + 1
    }

    /// Removes the send in slot `slot` (1-3) of channel `label`; the channel's flag for it clears.
    mutating func removeSend(_ label: String, slot: Int) throws {
        guard Send.keys.contains(slot - 1) else { throw Failure.outOfRange("a send slot is 1 to 3") }
        let s = try send(label, slot: slot)
        let baseBefore = slotIndexBase()
        let chunks = records.filter { $0 != s.record }.map { Array(bytes[$0.start..<$0.end]) }
        var next = try Self.rebuilt(prefix: Array(bytes[0..<Self.bodyStart]), chunks)
        try next.syncKeyFlags()
        if next.wouldSettleBase(restedAt: baseBefore, project: self) {
            guard let baseBefore, next.sendsNeedBase() == 2 else {
                throw Failure.outOfRange("no measured slot layout for this removal")
            }
            try next.moveSlotBase(from: baseBefore, to: 2)
        }
        self = next
    }

    /// Sets a send's mode: "post pan", "post fader" or "pre fader".
    mutating func setSendMode(_ label: String, slot: Int, mode: String) throws {
        guard SendWrite.modes[mode] != nil else {
            throw Failure.outOfRange("a send's mode is post pan, post fader or pre fader")
        }
        let s = try send(label, slot: slot)
        Self.applySettings(&bytes, at: s.record.payload, level: nil, mode: mode, bypassed: nil)
    }

    mutating func setSendBypass(_ label: String, slot: Int, bypassed: Bool) throws {
        let s = try send(label, slot: slot)
        Self.applySettings(&bytes, at: s.record.payload, level: nil, mode: nil, bypassed: bypassed)
    }

    /// A send's mode as its bytes say ("post pan" for a pair no mode has).
    func sendMode(_ s: SendState) -> String {
        let p = s.record.payload
        let pair = (bytes[p + SendWrite.postPanAt], bytes[p + SendWrite.preFaderAt])
        return SendWrite.modes.first { $0.value == pair }?.key ?? "post pan"
    }

    func sendBypassed(_ s: SendState) -> Bool { bytes[s.record.payload + SendWrite.bypassAt] == 1 }

    // MARK: - Helpers

    private static func applySettings(_ b: inout [UInt8], at p: Int, level: Int?, mode: String?, bypassed: Bool?) {
        if let level {
            put32(&b, p + Send.levelWordAt, level)
            b[p + Send.levelAt] = b[p + Send.levelWordAt + 3]
        }
        if let mode, let m = SendWrite.modes[mode] {
            b[p + SendWrite.postPanAt] = m.postPan
            b[p + SendWrite.preFaderAt] = m.preFader
        }
        if let bypassed { b[p + SendWrite.bypassAt] = bypassed ? 1 : 0 }
    }

    private func isSendRecord(_ r: Record) -> Bool {
        r.tag == Send.tag && Send.keys.contains(r.key) && (Send.minPayload..<Send.maxPayload).contains(r.payloadSize)
    }

    /// The UUID of `Bus bus`, which must have its own UUID and feed an in-use aux (as `setSendBus`).
    private func auxFedBus(_ bus: Int) throws -> [UInt8] {
        let chans = routedChannels()
        let hits = chans.filter { $0.label == "Bus \(bus)" && $0.own.contains { $0 != 0 } }
        guard hits.count == 1, let b = hits.first else {
            throw Failure.outOfRange("the project has no bus channel labelled Bus \(bus) to route to")
        }
        guard chans.contains(where: { $0.label.hasPrefix("Aux ") && $0.inUse && $0.input == b.own }) else {
            throw Failure.outOfRange("Bus \(bus) feeds no aux strip; no empty return was proved for this bus")
        }
        return b.own
    }

    /// A send to clone, header and payload: the channel's own, else the project's first, else Logic's packaged one.
    private func sendTemplate(owner: Int) -> ([UInt8], [UInt8]) {
        let all = records.filter(isSendRecord)
        if let r = all.first(where: { $0.owner == owner }) ?? all.first {
            return (Array(bytes[r.start..<r.payload]), Array(bytes[r.payload..<r.end]))
        }
        return (Self.hexBytes(SendWrite.packagedHeader), Self.hexBytes(SendWrite.packagedPayload))
    }

    /// Where a new satellite of `owner` at `key` goes (logicxkit `_place`): before the first of the
    /// owner's `UCuA` records with a higher key or a non-send at its own, else after the last one,
    /// else right after the owner's longest channel record.
    private func placement(owner: Int, key: Int) throws -> Int {
        let sats = records.indices.filter { records[$0].owner == owner && records[$0].tag == Send.tag }
        if let at = sats.first(where: { records[$0].key > key || (records[$0].key == key && !isSendRecord(records[$0])) }) {
            return at
        }
        if let last = sats.last { return last + 1 }
        let chans = records.indices.filter { records[$0].owner == owner && records[$0].tag == Channel.tag }
        guard let longest = chans.max(by: { records[$0].payloadSize < records[$1].payloadSize }) else {
            throw Failure.outOfRange("no channel record for owner \(owner)")
        }
        return longest + 1
    }

    /// Every mixer channel's key flags recomputed from the `UCuA` records its owner carries
    /// (logicxkit `sync_key_flags`); a record whose size disagrees with its +26 is left alone.
    private mutating func syncKeyFlags(trim: Int = 0, moved: Set<Int> = []) throws {
        var keys: [Int: Set<Int>] = [:]
        for r in records where r.tag == Send.tag && r.key != 0xFFFF { keys[r.owner, default: []].insert(r.key) }
        var changed = false
        var chunks: [[UInt8]] = []
        for r in records {
            var raw = Array(bytes[r.start..<r.end])
            let version = recordClass(r)
            if r.tag == Channel.tag, r.key == 0xFFFF, r.payloadSize > KeyFlags.mixerMin,
               let base = KeyFlags.baseByVersion[version] {
                var p = Array(raw[Self.recordHeader...])
                var n = Self.u16(p, KeyFlags.countAt)
                if p.count == base + 4 * n {
                    let want = keys[r.owner] ?? []
                    let need = (want.max() ?? -1) + 1
                    if need > n {
                        p.insert(contentsOf: [UInt8](repeating: 0, count: 4 * (need - n)), at: KeyFlags.flagsAt + 4 * n)
                        n = need
                        Self.put16(&p, KeyFlags.countAt, n)
                    }
                    for k in 0..<n { Self.put32(&p, KeyFlags.flagsAt + 4 * k, want.contains(k) ? 1 : 0) }
                    if moved.contains(r.owner), n > need, trim > 0 {
                        let keep = max(need, n - trim)
                        p.removeSubrange((KeyFlags.flagsAt + 4 * keep)..<(KeyFlags.flagsAt + 4 * n))
                        Self.put16(&p, KeyFlags.countAt, keep)
                    }
                    var head = Array(raw[..<Self.recordHeader])
                    Self.put32(&head, 28, p.count)
                    let next = head + p
                    if next != raw { changed = true; raw = next }
                }
            }
            chunks.append(raw)
        }
        if changed { self = try Self.rebuilt(prefix: Array(bytes[0..<Self.bodyStart]), chunks) }
    }

    // logicxkit v0.22.0 slotkeys.py: the base lives in both the mixer and the count record.
    // Move every owner's properties along with its inserts. Never shift send keys.
    private mutating func moveSlotBase(from old: Int, to new: Int) throws {
        let counts = records.filter(isChannelCountRecord)
        let mixers = records.filter(isMixerRecord)
        guard fileFormat == 2514, slotIndexBase() == old, counts.count == 1, let count = counts.first,
              bytes[count.payload + 60] == old, mixers.allSatisfy({ recordClass($0) == Route.mixerClass }) else {
            throw Failure.outOfRange("the project does not prove one Logic 13 slot base")
        }
        // The base changes on every strip, even when it owns only sends.
        guard mixers.allSatisfy({ $0.payloadSize == 201 + 4 * Self.u16(bytes, $0.payload + KeyFlags.countAt) }) else {
            throw Failure.outOfRange("the channel's flag count disagrees with its size")
        }
        let delta = new - old
        var moved = Set<Int>()
        for r in records where r.tag == Send.tag && r.key != 0xFFFF && !isSendRecord(r) {
            guard r.key >= old, r.key + delta < 0xFFFF,
                  mixers.contains(where: { $0.owner == r.owner }) else {
                throw Failure.outOfRange("an unbound or out-of-range property key cannot move")
            }
            moved.insert(r.owner)
            Self.put16(&bytes, r.start + TrackAdd.keyAt, r.key + delta)
        }
        for r in mixers {
            Self.put16(&bytes, r.payload + SendWrite.channelBaseAt, new)
        }
        bytes[count.payload + 60] = UInt8(new)
        self = try LogicProjectData(bytes: bytes)
        try syncKeyFlags(trim: max(0, -delta), moved: moved)
    }

    /// The key slot index 0 sits at, when every channel record's +28 agrees on 2, 3 or 4
    /// (logicxkit `slot_index_base`; its fallback vote over plug-in slot records is not ported).
    func slotIndexBase() -> Int? {
        let words = Set(records.filter { $0.tag == Channel.tag && $0.payloadSize > SendWrite.channelBaseAt + 2 }
            .map { Self.u16(bytes, $0.payload + SendWrite.channelBaseAt) })
        guard words.count == 1, let w = words.first, SendWrite.slotBases.contains(w) else { return nil }
        return w
    }

    /// Plug-in slot and property records: `UCuA` with a key that are not sends.
    private func hasKeyedSatellites() -> Bool {
        records.contains { $0.tag == Send.tag && $0.key != 0xFFFF && !isSendRecord($0) && $0.key >= SendWrite.leastBase }
    }

    /// Whether logicxkit would rebase the project (base 2 with a send at key 2), or, with the base
    /// unknown, whether there are keyed records such a move would touch.
    private func slotBaseNeedsMove(rebaseFrom old: Int) -> Bool {
        guard let base = slotIndexBase() else { return hasKeyedSatellites() }
        return base == old
    }

    /// Whether logicxkit's `settle_base` would lower the slot base after a removal: the base stood
    /// where the sends put it before, the sends left need less, the format is one whose lowered base
    /// a Logic save holds, and every channel's sends sit on keys 0 upward.
    private func wouldSettleBase(restedAt rested: Int?, project old: LogicProjectData) -> Bool {
        guard let base = rested else {
            return hasKeyedSatellites() && old.sendsNeedBase() != sendsNeedBase()
        }
        guard base == old.sendsNeedBase() else { return false }
        guard sendsNeedBase() < base, SendWrite.baseLoweredOn.contains(fileFormat) else { return false }
        var held: [Int: [Int]] = [:]
        for r in records where isSendRecord(r) { held[r.owner, default: []].append(r.key) }
        return held.values.allSatisfy { $0.sorted() == Array(0..<$0.count) }
    }

    /// One past the most sends any channel carries, never under 2 (logicxkit `base_for_sends`).
    private func sendsNeedBase() -> Int {
        var held: [Int: Int] = [:]
        for r in records where isSendRecord(r) { held[r.owner, default: 0] += 1 }
        return max(SendWrite.leastBase, (held.values.max() ?? 0) + 1)
    }

    private static func rebuilt(prefix: [UInt8], _ chunks: [[UInt8]]) throws -> LogicProjectData {
        var out = prefix
        for c in chunks { out += c }
        put32(&out, 0x10, out.count - bodyStart)
        return try LogicProjectData(bytes: out)
    }

    static func put16(_ b: inout [UInt8], _ at: Int, _ v: Int) {
        b[at] = UInt8(v & 0xFF)
        b[at + 1] = UInt8((v >> 8) & 0xFF)
    }

    static func hexBytes(_ hex: String) -> [UInt8] {
        var out: [UInt8] = []
        var it = hex.makeIterator()
        while let hi = it.next(), let lo = it.next() {
            out.append(UInt8(String([hi, lo]), radix: 16) ?? 0)
        }
        return out
    }

    /// A version-1 (time-based, like Logic's) UUID with a random clock sequence and a random node
    /// with the multicast bit set, so never a real MAC (logicxkit `fresh_uuid`).
    static func freshUUID(now: Date = Date()) -> [UInt8] {
        // 100 ns intervals since 1582-10-15, the Gregorian epoch.
        let gregorianOffset: UInt64 = 0x01B2_1DD2_1381_4000
        let t = UInt64(max(0, now.timeIntervalSince1970) * 10_000_000) &+ gregorianOffset
        let clock = UInt16.random(in: 0...0x3FFF)
        let node = UInt64.random(in: 0...0xFFFF_FFFF_FFFF) | (1 << 40)
        let timeLow = UInt32(truncatingIfNeeded: t)
        let timeMid = UInt16(truncatingIfNeeded: t >> 32)
        let timeHi = UInt16(truncatingIfNeeded: t >> 48) & 0x0FFF | 0x1000
        var u: [UInt8] = []
        u += [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: timeLow >> $0) }
        u += [8, 0].map { UInt8(truncatingIfNeeded: timeMid >> $0) }
        u += [8, 0].map { UInt8(truncatingIfNeeded: timeHi >> $0) }
        u += [UInt8(truncatingIfNeeded: clock >> 8) & 0x3F | 0x80, UInt8(truncatingIfNeeded: clock)]
        u += [40, 32, 24, 16, 8, 0].map { UInt8(truncatingIfNeeded: node >> UInt64($0)) }
        return u
    }
}
