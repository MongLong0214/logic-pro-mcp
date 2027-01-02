// Ported from logicxkit (https://github.com/phierceweb/logicxkit, Apache-2.0), modified.
// Source: src/logicxkit/logic/services/mixer/{add_plugin,remove_plugin,insert,slots,slot_identity,
// slot_width,chain_width,channel_width,shown,key_range,transplant,plugins,plugin_library,plugin_names,
// smart_controls,sidechain,mixer,binding}.py, services/stream/{keyflags,recbuild,stream}.py,
// logic/_binary.py, logic/_add_plugin_cmd.py and logic/_plugin_settings.py (replace_slot) at 6713ad3.
import CryptoKit
import Foundation

/// #1906: plug-in insert, replace and remove, and the instrument, in a closed project.
///
/// A channel's insert slots are `UCuA` records under its owner at keys from the slot base (channel
/// record +28) up to the `.cst` reference key; a slot's position is key - base + 1 (empty slots
/// counted), its payload +6 repeats key - base, +4 is its kind (1 a plug-in, 2 a MIDI effect). Every
/// slot written is a copy of a block Logic itself saved — one of logicxkit's bundled donors
/// (`OfflineDonors`) or a slot of another Logic-saved project — re-stamped as logicxkit stamps it:
/// owner, key, index, width for Logic's own effects, an instance id at measured offsets from
/// SHA-256("owner:key"), the side chain cleared. Nothing is synthesized. The slots after an insert
/// move down a key and after a removal up a key, with their Smart Control mappings (the channel's
/// first keyed archive); the shown-slot count, the key range, the channel's key flags and its
/// width follow as logicxkit has them follow.
///
/// The channel's plug-in automation lanes move with its slots and are dropped with a removed or
/// replaced plug-in (`LogicProjectData+PluginLanes.swift`). Refused rather than ported: a MIDI effect, a v5 -> v3 retarget, `--set`
/// parameter values, side chains and translation, and factory `.pst` presets as donors (a `.pst` is
/// a parameter preset, not a slot record; logicxkit reads them only to name type ids).
extension LogicProjectData {
    /// Where a plug-in's slot block comes from. Both are blocks Logic itself wrote.
    enum PluginDonorSource {
        /// logicxkit's bundled donors (`OfflineDonors`), by plug-in name or type id.
        case bundled
        /// The plug-in in slot `slot` (from 1, empty slots counted) of `channel` in another
        /// Logic-saved project.
        case project(LogicProjectData, channel: String, slot: Int)
        /// The plug-in of that name in a channel strip setting (`.cst`) Logic saved, as logicxkit
        /// `donors <strip.cst>` harvests it: Logic's own plug-ins with a state, at the strip's class
        /// version (Logic 13 projects write v5; Logic's factory strips are v1-v4 and are refused).
        case channelStrip(path: String)
    }

    struct InsertSlot: Equatable {
        let position: Int        // from 1, empty slots counted
        let key: Int
        let name: String         // Logic's name where known (bundled donor table), else the slot header's
        let shortName: String    // the slot header's 12-byte name ("Space D")
        let maker: String        // "EMAG" Logic's own, "CLEM" Logic's four-letter coded, else the AU maker
        let instrument: Bool
        let bypassed: Bool
    }

    /// The channel's insert slots in key order, read back from the records.
    func insertSlots(_ channel: String) throws -> [InsertSlot] {
        let owner = try self.channel(channel).owner
        return try insertSlotsByOwner(includingIdentity: false)[owner] ?? []
    }

    /// The occupied insert slots of every channel, by owner, in slot order: one pass over the file.
    func insertSlotsByOwner(includingIdentity: Bool = true) throws -> [Int: [InsertSlot]] {
        let recs = OfflinePlugins.records(bytes)
        let first = OfflinePlugins.slotIndexBase(recs), base = try OfflinePlugins.propertyKeyBase(recs)
        let slots = Dictionary(grouping: recs.filter { OfflinePlugins.isPluginSlot($0, base: base, first: first) }, by: \.owner)
        return slots.mapValues { $0.sorted { $0.key < $1.key }.map { r in
            let p = r.payload
            let head = OfflinePlugins.slotHeader(p)
            // Save comparisons must distinguish components with the same display name.
            var name = OfflinePlugins.displayName(p)
            if includingIdentity, let identity = OfflinePlugins.pluginIdentity(p) {
                name += " [\(identity)]"
            }
            return InsertSlot(position: r.key - first + 1, key: r.key, name: name,
                              shortName: head?.name ?? "", maker: head?.maker ?? "",
                              instrument: OfflinePlugins.isInstrumentPlugin(p), bypassed: p.count > OfflinePlugins.bypassAt && p[OfflinePlugins.bypassAt] == 1)
        } }
    }

    /// The names `.bundled` resolves, each once.
    static var bundledPluginNames: [String] { Array(Set(OfflinePlugins.bundledDonors.map(\.name))).sorted() }

    /// `plugin` into slot `slot` (from 1, empty slots counted; nil: after the last) of `channel`,
    /// the occupied slots from there moved down a key (logicxkit `add-plugin`).
    mutating func insertPlugin(channel: String, at slot: Int?, plugin: String,
                               from source: PluginDonorSource = .bundled, bypass: Bool = false) throws {
        try requireSupportedFormat()
        if let slot, slot < 1 { throw Failure.outOfRange("slot \(slot) does not exist; slots count from 1") }
        let owner = try self.channel(channel).owner
        let donor = try OfflinePlugins.resolve(bytes, owner: owner, plugin: plugin, source: source)
        let out = try OfflinePlugins.addPlugin(bytes, owner: owner, donor: donor.raw, at: slot, idOffsets: donor.idOffsets,
                                   typeID: donor.typeID, bypass: bypass, keepRange: false,
                                   laneObject: try pluginLaneObject(channel))
        self = try LogicProjectData(bytes: out)
    }

    /// The plug-in in slot `slot` of `channel` replaced by `plugin`; nothing else moves
    /// (logicxkit `replace-plugin` without `--translate`, `--set` or `--keep-automation`).
    mutating func replacePlugin(channel: String, at slot: Int, plugin: String,
                                from source: PluginDonorSource = .bundled, bypass: Bool = false) throws {
        try requireSupportedFormat()
        guard slot >= 1 else { throw Failure.outOfRange("slot \(slot) does not exist; slots count from 1") }
        let owner = try self.channel(channel).owner
        let donor = try OfflinePlugins.resolve(bytes, owner: owner, plugin: plugin, source: source)
        let lanes = try pluginLaneObject(channel)
        var out = try OfflinePlugins.removePlugin(bytes, owner: owner, at: slot, closeUp: false, laneObject: lanes)
        out = try OfflinePlugins.addPlugin(out, owner: owner, donor: donor.raw, at: slot, idOffsets: donor.idOffsets,
                               typeID: donor.typeID, bypass: bypass, keepRange: true, laneObject: lanes)
        self = try LogicProjectData(bytes: out)
    }

    /// The plug-in in slot `slot` of `channel` removed, the slots after it moved up a key; an
    /// instrument channel's slot 1 is left empty (logicxkit `remove-plugin`).
    mutating func removePlugin(channel: String, at slot: Int) throws {
        try requireSupportedFormat()
        guard slot >= 1 else { throw Failure.outOfRange("slot \(slot) does not exist; slots count from 1") }
        let owner = try self.channel(channel).owner
        self = try LogicProjectData(bytes: try OfflinePlugins.removePlugin(bytes, owner: owner, at: slot, closeUp: true,
                                                                                laneObject: try pluginLaneObject(channel)))
    }

    /// `instrument` into an instrument channel's slot 1, replacing the one there. The channel's
    /// input (and, with no effect after it, its width) follows the instrument's, as logicxkit has
    /// it. Smart Controls are not mapped for the new instrument: logicxkit leaves the channel's
    /// archives as they are (Logic maps none for ES2, ES M, Drum Kit Designer or Sampler either way).
    mutating func setInstrument(channel: String, instrument: String, from source: PluginDonorSource = .bundled) throws {
        try requireSupportedFormat()
        let owner = try self.channel(channel).owner
        let recs = OfflinePlugins.records(bytes)
        guard OfflinePlugins.isInstrumentChannel(recs, owner) else {
            throw Failure.outOfRange("an instrument goes into an instrument channel's slot 1; \(channel) is not an instrument channel")
        }
        let donor = try OfflinePlugins.resolve(bytes, owner: owner, plugin: instrument, source: source)
        guard OfflinePlugins.isInstrumentPlugin(Array(donor.raw[OfflinePlugins.header...])) else {
            throw Failure.outOfRange("\(instrument) is not an instrument; it goes into an audio effect slot")
        }
        let first = OfflinePlugins.slotIndexBase(recs), base = try OfflinePlugins.propertyKeyBase(recs)
        let occupied = OfflinePlugins.channelSlots(recs, owner, base: base, first: first).contains { $0.key == first }
        if occupied {
            try replacePlugin(channel: channel, at: 1, plugin: instrument, from: source)
        } else {
            try insertPlugin(channel: channel, at: 1, plugin: instrument, from: source)
        }
    }
}

// MARK: - The port

/// logicxkit's functions over a whole project's bytes, record for record. Each takes and returns
/// the file (24-byte header and records) as logicxkit's do.
enum OfflinePlugins {
    static let header = 36, bodyStart = 24, noKey = 0xFFFF, totalAt = 0x10
    static let ucua = Array("UCuA".utf8), ocua = Array("OCuA".utf8), ncua = Array("nCuA".utf8), qsve = Array("qSvE".utf8)
    static let gametspp = Array("GAMETSPP".utf8), plistMark = Array("<plist".utf8)
    static let bplist = Array("bplist".utf8), cst = Array(".cst".utf8)

    // slots.py / slot_identity.py / mixer.py / shown.py / keyflags.py offsets (payload-relative)
    static let slotIndexAt = 6, kindAt = 4, slotKind = 1, midiKind = 2, bypassAt = 112, sideChainAt = 144
    static let channelBaseAt = 28, shownAt = 30, labelAt = 60, labelMax = 32, stereoInputAt = 86
    static let channelFmtAt = 123, stereoBitAt = 78, stereoBit: UInt8 = 0x04, channelMin = 200
    static let shownMirrorAt = 61, leastShown = 2, mostShown = 15
    static let flagsAt = 132, keyCountAt = 26, flagBase = [7: 132 + 20 + 1 + 48, 6: 169]
    static let mono = 1, stereo = 2
    static let defaultSlotBase = 4, defaultPropertyKey = 10
    static let paramPoint = 0x51, paramLast = 0x5F, faderPoint = 0x50, relative = 0x8000
    static let nativeMaker = "EMAG", codedMaker = "CLEM"

    struct Rec {
        let tag: [UInt8]
        let ver: Int
        let owner: Int
        let key: Int
        let raw: [UInt8]
        var payload: [UInt8] { Array(raw[OfflinePlugins.header...]) }
        var plen: Int { raw.count - OfflinePlugins.header }
        func p(_ i: Int) -> Int { Int(raw[OfflinePlugins.header + i]) }
        func p16(_ i: Int) -> Int { OfflinePlugins.u16(raw, OfflinePlugins.header + i) }
        func p32(_ i: Int) -> Int { OfflinePlugins.u32(raw, OfflinePlugins.header + i) }
        func tagged(_ t: [UInt8]) -> Bool { tag == t }
    }

    static func fail(_ why: String) -> LogicProjectData.Failure { .outOfRange(why) }

    // MARK: stream.py, recbuild.py

    static func records(_ data: [UInt8], start: Int = bodyStart) -> [Rec] {
        var out: [Rec] = []
        var pos = start
        while pos + header <= data.count {
            let end = pos + header + u32(data, pos + 28)
            guard end <= data.count else { break }
            out.append(Rec(tag: Array(data[pos..<pos + 4]), ver: u16(data, pos + 4), owner: u16(data, pos + 14),
                           key: u16(data, pos + 18), raw: Array(data[pos..<end])))
            pos = end
        }
        return out
    }

    static func reassemble(_ data: [UInt8], _ raws: [[UInt8]]) -> [UInt8] {
        var out = Array(data[0..<bodyStart])
        out.reserveCapacity(bodyStart + raws.reduce(0) { $0 + $1.count })
        for r in raws { out += r }
        put32(&out, totalAt, out.count - bodyStart)
        return out
    }

    static func withKey(_ raw: [UInt8], _ key: Int) throws -> [UInt8] {
        guard (0...0xFFFF).contains(key) else { throw fail("a record key would leave 0-65535") }
        var b = raw
        put16(&b, 18, key)
        return b
    }

    static func withPayload(_ raw: [UInt8], _ payload: [UInt8]) -> [UInt8] {
        var head = Array(raw[0..<header])
        put32(&head, 28, payload.count)
        return head + payload
    }

    // MARK: _binary.py

    static func find(_ needle: [UInt8], in hay: [UInt8], from: Int = 0, to: Int? = nil) -> Int? {
        let end = min(to ?? hay.count, hay.count)
        guard !needle.isEmpty, end - needle.count >= from else { return nil }
        var i = max(0, from)
        while i <= end - needle.count {
            if hay[i] == needle[0] {
                var k = 1
                while k < needle.count && hay[i + k] == needle[k] { k += 1 }
                if k == needle.count { return i }
            }
            i += 1
        }
        return nil
    }

    static func contains(_ hay: [UInt8], _ needle: [UInt8], to: Int? = nil) -> Bool { find(needle, in: hay, to: to) != nil }

    struct Block { let idx: Int; let type: Int; let floats: Int }

    static func findBlocks(_ p: [UInt8]) -> [Block] {
        var out: [Block] = []
        var pos = 0
        while let idx = find(gametspp, in: p, from: pos) {
            pos = idx + 1
            let type = idx + 12 <= p.count ? u32(p, idx + 8) : 0
            out.append(Block(idx: idx, type: type, floats: floatCount(p, idx)))
        }
        return out
    }

    private static func floatCount(_ p: [UInt8], _ idx: Int) -> Int {
        let avail = max(0, (p.count - (idx + 12)) / 4)
        if idx >= 12 {
            let total = u32(p, idx - 12), n = u32(p, idx - 4)
            if n >= 0 && n <= avail && total >= 24 + n * 4 { return n }
        }
        return avail
    }

    // MARK: slot_identity.py

    struct SlotHeader {
        let name: String
        let maker: String
        let wordInt: Int?        // Logic's own: the variant word
        let codeInt: Int?        // EMAG: the type id
        let codeLetters: String  // CLEM / an Audio Unit: four letters
        let instrument: Bool
        let midi: Bool
    }

    static func latin1(_ b: ArraySlice<UInt8>) -> String { String(String.UnicodeScalarView(b.map { Unicode.Scalar($0) })) }

    static func slotHeader(_ p: [UInt8]) -> SlotHeader? {
        guard p.count > 151 else { return nil }
        let kind = u16(p, kindAt)
        guard kind == slotKind || kind == midiKind else { return nil }
        let name = latin1(p[120..<132].prefix { $0 != 0 })
        let maker = latin1(ArraySlice(p[132..<136].reversed()))
        let own = maker == nativeMaker || maker == codedMaker
        return SlotHeader(name: name, maker: maker, wordInt: own ? u32(p, 136) : nil,
                          codeInt: maker == nativeMaker ? u32(p, 140) : nil,
                          codeLetters: latin1(ArraySlice(p[140..<144].reversed())),
                          instrument: p[151] & 0x08 != 0, midi: kind == midiKind)
    }

    // MARK: binding.py, mixer.py

    /// owner -> label, from each owner's longest channel record (logicxkit `binding.channels`).
    static func labels(_ recs: [Rec]) -> [Int: String] {
        var best: [Int: Rec] = [:]
        for r in recs where r.tagged(ocua) && r.key == noKey && r.plen > channelMin {
            if let b = best[r.owner], b.raw.count >= r.raw.count { continue }
            best[r.owner] = r
        }
        return best.mapValues { r in
            let raw = r.raw[(header + labelAt)..<(header + labelAt + labelMax)]
            return latin1(raw.prefix { $0 != 0 }).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    static func isAudio(_ recs: [Rec], _ owner: Int) -> Bool { labels(recs)[owner]?.hasPrefix("Audio ") ?? false }
    static func isInstrumentChannel(_ recs: [Rec], _ owner: Int) -> Bool { labels(recs)[owner]?.hasPrefix("Inst ") ?? false }

    static func channelFormats(_ recs: [Rec]) -> [Int: Int] {
        var out: [Int: Int] = [:], best: [Int: Int] = [:]
        for r in recs where r.tagged(ocua) && r.key == noKey && r.plen > channelFmtAt {
            if r.plen > (best[r.owner] ?? -1) {
                best[r.owner] = r.plen
                out[r.owner] = r.p(channelFmtAt)
            }
        }
        return out.filter { $0.value == mono || $0.value == stereo }
    }

    static func isChannelCount(_ r: Rec) -> Bool {
        guard r.tagged(ncua), r.plen >= 132 else { return false }
        let total = r.p16(26)
        return total > 0 && r.plen == 132 + 4 * total
    }

    // MARK: slots.py

    static func slotIndexBase(_ recs: [Rec]) -> Int {
        let words = Set(recs.filter { $0.tagged(ocua) && $0.plen > channelBaseAt + 2 }.map { $0.p16(channelBaseAt) })
        if words.count == 1, let w = words.first, (2...4).contains(w) { return w }
        var votes: [Int: Int] = [:], order: [Int] = []
        for r in recs where r.tagged(ucua) && (contains(r.raw, gametspp) || contains(r.raw, plistMark)) {
            let p = r.payload
            guard p.count > slotIndexAt, !findBlocks(p).isEmpty || !contains(p, gametspp) else { continue }
            let b = r.key - Int(p[slotIndexAt])
            if votes[b] == nil { order.append(b) }
            votes[b, default: 0] += 1
        }
        var best: Int?
        for b in order where best == nil || votes[b]! > votes[best!]! { best = b }
        return best ?? defaultSlotBase
    }

    static func archiveIndex(_ raw: [UInt8]) -> Int? {
        let n = raw.count - header
        guard n >= 8, raw[header + 4] == 7, raw[header + 5] == 0, raw[header + 7] == 0,
              contains(Array(raw[header..<(header + min(40, n))]), bplist) else { return nil }
        return Int(raw[header + 6])
    }

    static func propertyKeyBase(_ recs: [Rec]) throws -> Int {
        let u = recs.filter { $0.tagged(ucua) }
        let refs = u.filter { $0.plen < 400 && contains($0.raw, cst) }.map(\.key)
        if let k = refs.min() { return k }
        var archives: [Int: Set<Int>] = [1: [], 2: []]
        for r in u { if let n = archiveIndex(r.raw), n == 1 || n == 2 { archives[n]!.insert(r.key) } }
        if let k = archives[1]!.filter({ archives[2]!.contains($0 + 1) }).min() { return k - 2 }
        let lone = [1, 2].flatMap { n in archives[n]!.map { $0 - 1 - n } }
        if let k = lone.min() { return k }
        if let k = try baseFromWords(recs), k != 0 { return k }
        return defaultPropertyKey
    }

    private static func baseFromWords(_ recs: [Rec]) throws -> Int? {
        struct Pair: Hashable { let a: Int; let b: Int }
        let words = Set(recs.filter { $0.tagged(ocua) && $0.plen >= shownAt + 2 }.map { Pair(a: $0.p16(channelBaseAt), b: $0.p16(shownAt)) })
        guard words.count == 1, let w = words.first else { return nil }
        var midi: [Int: Int] = [:]
        for r in recs where r.tagged(ucua) && r.plen > kindAt + 1 && r.p16(kindAt) == midiKind { midi[r.owner, default: 0] += 1 }
        let most = midi.values.max() ?? 0
        if most > 2 { throw fail("a channel carries \(most) MIDI effects; where their keys sit past two is not measured") }
        return (2...4).contains(w.a) && w.b >= 2 ? w.a + w.b + 1 + max(0, most - 1) : nil
    }

    static func carriesReference(_ recs: [Rec], base: Int) -> Bool { recs.contains { $0.tagged(ucua) && $0.key == base } }

    static func isPluginSlot(_ r: Rec, base: Int, first: Int) -> Bool {
        r.tagged(ucua) && first <= r.key && r.key < base && r.plen > slotIndexAt
            && r.p(slotIndexAt) == r.key - first && r.p16(kindAt) != midiKind
    }

    static func isMidi(_ r: Rec, first: Int, base: Int) -> Bool {
        r.tagged(ucua) && first <= r.key && r.key < base && r.plen > kindAt + 2 && r.p16(kindAt) == midiKind
    }

    // MARK: transplant.py

    static func channelSlots(_ recs: [Rec], _ owner: Int, base: Int, first: Int) -> [Rec] {
        recs.filter { $0.owner == owner && isPluginSlot($0, base: base, first: first) }.sorted { $0.key < $1.key }
    }

    static func slotClassVersion(_ recs: [Rec], base: Int, first: Int) -> Int? {
        let v = Set(recs.filter { isPluginSlot($0, base: base, first: first) }.map(\.ver))
        return v.count == 1 ? v.first : nil
    }

    static func refuseWidth(_ raw: [UInt8], _ dst: Int?) throws {
        let w = slotFormat(raw)
        if let dst, let w, w != dst, findBlocks(Array(raw[header...])).isEmpty {
            let names = [mono: "mono", stereo: "stereo"]
            throw fail("\(displayName(Array(raw[header...]))) was saved \(names[w] ?? "\(w)") and this channel is \(names[dst] ?? "\(dst)"); a third-party plug-in keeps the width it was saved at. Take it from a \(names[dst] ?? "\(dst)") track")
        }
    }

    /// Instance-id offsets measured against the project's other instances of the plug-in (logicxkit
    /// `transplant.id_offsets`); nil when there is none to measure against.
    static func idOffsets(_ recs: [Rec], _ raw: [UInt8]) throws -> [Int]? {
        let p = Array(raw[header...])
        guard let identity = pluginIdentity(p), !headerOnly(p) else { return nil }
        let base = try propertyKeyBase(recs), first = slotIndexBase(recs)
        let others = recs.filter { isPluginSlot($0, base: base, first: first) && $0.raw != raw && $0.raw.count == raw.count
            && pluginIdentity($0.payload) == identity }.map(\.payload)
        return others.isEmpty ? nil : windowOffsets(p, others)
    }

    static func windowOffsets(_ p: [UInt8], _ others: [[UInt8]]) -> [Int] {
        var lower = p.count - 20
        let end = p.count - 4
        if let b = findBlocks(p).first { lower = max(lower, b.idx + 12 + b.floats * 4) }
        var set = Set<Int>()
        for o in others {
            let n = min(p.count, o.count)
            if lower < n { for i in max(0, lower)..<n where p[i] != o[i] { set.insert(i) } }
        }
        return set.filter { $0 < end }.sorted()
    }

    // MARK: plugins.py, plugin_names.py

    enum Identity: Hashable {
        case native(Int, Int?)
        case nativeType(Int)
        case coded(String, Int?)
        case au(type: String, subtype: String, manufacturer: String)   // a third-party slot (PluginLibrary)
    }

    static let pluginVariants: Set<Int> = [147, 273]
    static let nativeInstruments: Set<Int> = [158]
    /// The type numbers of Logic's older instruments with one clear use: the number in the slot of saved projects
    /// (Logic's own, 13.0.1) is the one in the instrument's setting files. Synthesizers with many uses are left out.
    static let nativeInstrumentNames: [Int: String] = [
        213: "Vintage Electric Piano", 216: "Vintage B3 Organ", 223: "Vintage Clav", 238: "Ultrabeat", 281: "Drum Synth",
    ]
    static let codedNames: [String: String] = [
        "ANML0": "Drum Kit Designer", "SAM10": "Sampler", "PRRT0": "Quick Sampler", "ExI20": "External Instrument",
        "InWr1": "Vintage Mellotron", "InWr2": "Studio Horns", "InWr3": "Studio Strings", "InWr4": "Studio Piano",
        "InWr5": "Studio Bass", "_AS_0": "Auto Sampler", "_IO_0": "I/O",
    ]

    private static func nativeIdentity(_ type: Int, _ p: [UInt8]) -> Identity {
        pluginVariants.contains(type) ? .native(type, pluginVariant(p)) : .nativeType(type)
    }

    /// What a slot holds (logicxkit `plugins.plugin_identity`): Logic's own by header or block, a
    /// third-party one by the AU component its embedded preset names.
    static func pluginIdentity(_ p: [UInt8]) -> Identity? {
        let head = slotHeader(p)
        if let head, head.maker == nativeMaker, let code = head.codeInt, code != 0 { return nativeIdentity(code, p) }
        if let head, head.maker == codedMaker { return .coded(head.codeLetters, head.wordInt) }
        if let b = findBlocks(p).first { return nativeIdentity(b.type, p) }
        return auComponent(p).map { .au(type: $0.type, subtype: $0.subtype, manufacturer: $0.manufacturer) }
    }

    /// One of Logic's own known by its header alone, with no float block (logicxkit `header_only`).
    static func headerOnly(_ p: [UInt8]) -> Bool {
        switch pluginIdentity(p) {
        case .native?, .nativeType?, .coded?: return findBlocks(p).isEmpty
        default: return false
        }
    }

    static func isInstrumentPlugin(_ p: [UInt8]) -> Bool {
        if let head = slotHeader(p) { return head.instrument }
        switch pluginIdentity(p) {
        case .native(let t, _)?, .nativeType(let t)?: return nativeInstruments.contains(t)
        case .au(let type, _, _)?: return type == "aumu" || type == "augn"
        default: return false
        }
    }

    static func typeID(_ p: [UInt8]) -> Int? {
        if let head = slotHeader(p), head.maker == nativeMaker || head.maker == codedMaker {
            return head.maker == nativeMaker ? head.codeInt : nil
        }
        return findBlocks(p).first?.type
    }

    /// Logic's name for a slot: the bundled donor of its type (and variant where a type is shared),
    /// the coded instrument's name, else the slot header's short name.
    static func displayName(_ p: [UInt8]) -> String {
        let head = slotHeader(p)
        if let head, head.maker == codedMaker, let name = codedNames[head.codeLetters + "\(head.wordInt ?? 0)"] { return name }
        if let t = typeID(p) {
            let same = bundledDonors.filter { $0.typeID == t }
            let variant = pluginVariant(p)
            if let d = same.first(where: { OfflineDonors.info[$0.key]?.variant == variant && variant != nil }) { return d.name }
            if Set(same.map(\.name)).count == 1, let d = same.first { return d.name }
        }
        return head?.name ?? "unknown plug-in"
    }

    // MARK: slot_width.py

    static let slotCountAt = [84, 118, 119], slotCfgAt = 81, slotVariantAt = 116, slotBusAt = (156, 157)
    static let monoToStereo: Set<Int> = [221, 230]
    static let pluginCfg: [Int: (Int, Int)] = [      // type -> (mono index, stereo index)
        236: (1, 2), 154: (1, 2), 157: (1, 2), 199: (1, 2), 183: (1, 3), 147: (1, 2), 243: (1, 2), 194: (1, 2),
        193: (1, 2), 179: (1, 2), 284: (1, 2), 286: (1, 2), 311: (1, 2), 150: (1, 3), 166: (1, 3), 231: (1, 9),
        248: (1, 3), 287: (1, 3), 246: (1, 2), 148: (1, 3), 259: (1, 3), 299: (1, 10), 145: (1, 3), 146: (1, 3),
        152: (1, 3), 161: (1, 3), 181: (1, 3), 185: (1, 3), 229: (1, 3), 252: (1, 3), 258: (1, 3), 162: (1, 3),
        163: (1, 2), 164: (1, 2), 165: (1, 2), 191: (1, 2), 196: (1, 2), 221: (1, 2), 228: (1, 2), 159: (1, 2),
        187: (1, 2), 197: (1, 2), 249: (1, 2), 274: (1, 2), 297: (1, 2), 242: (1, 2), 253: (1, 2), 255: (1, 2),
        288: (1, 3), 289: (1, 3), 301: (1, 2), 314: (1, 2), 156: (1, 2), 291: (1, 2), 235: (1, 2), 239: (1, 2),
        240: (1, 2), 315: (1, 2), 285: (1, 2), 155: (1, 2), 168: (1, 2), 230: (1, 2),
    ]
    static let pluginCfgByVariant: [Int: [Int: (Int, Int)]] = [273: [1623: (1, 3)]]   // Pedalboard

    static func slotFormat(_ raw: [UInt8]) -> Int? {
        let n = raw.count - header
        var seen = Set(slotCountAt.filter { $0 < n }.map { Int(raw[header + $0]) })
        seen.remove(0)
        return seen.count == 1 ? seen.first : nil
    }

    static func pluginVariant(_ p: [UInt8]) -> Int? {
        guard p.count > slotVariantAt + 1 else { return nil }
        let v = u16(p, slotVariantAt)
        return v != 0 ? v - Int(p[slotCfgAt]) : nil
    }

    static func setSlotFormat(_ raw: [UInt8], _ fmt: Int, _ typeID: Int?) throws -> [UInt8] {
        if slotFormat(raw) == fmt { return raw }
        let p = Array(raw[header...])
        let type = typeID ?? findBlocks(p).first?.type
        var cfg: (Int, Int)?
        if let type, let v = pluginVariant(p), let c = pluginCfgByVariant[type]?[v] { cfg = c }
        if cfg == nil, let type { cfg = pluginCfg[type] }
        guard let cfg else {
            throw fail("plug-in type \(type.map(String.init) ?? "None") has no measured width config for a \(fmt == stereo ? "stereo" : "mono") channel; it goes onto a channel of the width it was saved at")
        }
        var b = raw
        let oldCfg = Int(b[header + slotCfgAt]), newCfg = fmt == mono ? cfg.0 : cfg.1
        let counts = fmt == mono && type.map({ monoToStereo.contains($0) }) == true ? [stereo, mono, stereo] : [fmt, fmt, fmt]
        for (off, count) in zip(slotCountAt, counts) where header + off < b.count && (b[header + off] == 1 || b[header + off] == 2) {
            b[header + off] = UInt8(count)
        }
        b[header + slotCfgAt] = UInt8(newCfg)
        let at = header + slotVariantAt
        if at + 1 < b.count {
            let v = u16(b, at)
            if v != 0 { put16(&b, at, v - oldCfg + newCfg) }
        }
        let main = header + slotBusAt.0, side = header + slotBusAt.1
        let oldMain = main < b.count ? Int(b[main]) : 0
        if main < b.count && (b[main] == 1 || b[main] == 2) { b[main] = UInt8(fmt) }
        if side < b.count && (b[side] == 1 || b[side] == 2) && Int(b[side]) == oldMain { b[side] = UInt8(fmt) }
        return b
    }

    // MARK: chain_width.py, channel_width.py

    static func isNative(_ raw: [UInt8]) -> Bool { contains(raw, gametspp) && !findBlocks(Array(raw[header...])).isEmpty }

    static func keptStereo(_ raw: [UInt8]) -> Bool {
        guard contains(raw, gametspp), let b = findBlocks(Array(raw[header...])).first else { return false }
        return [155, 168, 230].contains(b.type) && slotFormat(raw) == stereo
    }

    static func widens(_ raw: [UInt8]) -> Bool {
        isNative(raw) && (keptStereo(raw) || (raw.count - header > 119 && raw[header + 118] == 1 && raw[header + 119] == 2))
    }

    static func monoEffect(_ raw: [UInt8]) -> Bool { isNative(raw) && slotFormat(raw) == mono }

    static func fedMono(_ recs: [Rec]) -> Set<Int> {
        var best: [Int: [UInt8]] = [:]
        for r in recs where r.tagged(ocua) && r.key == noKey && r.plen > channelFmtAt && r.raw.count > (best[r.owner]?.count ?? 0) {
            best[r.owner] = r.raw
        }
        let audio = Array(" Audio ".utf8)
        return Set(best.filter { _, raw in
            raw.count >= header + labelAt + audio.count && Array(raw[(header + labelAt)..<(header + labelAt + audio.count)]) == audio
                && raw[header + stereoInputAt] == 0
        }.keys)
    }

    static func turn(_ slots: [Rec]) -> Int? { slots.filter { widens($0.raw) }.map(\.key).min() }

    static func chain(_ recs: [Rec], _ owner: Int) throws -> [Rec] {
        let first = slotIndexBase(recs), base = try propertyKeyBase(recs)
        return recs.filter { $0.owner == owner && isPluginSlot($0, base: base, first: first) }
    }

    static func widthAt(_ recs: [Rec], _ owner: Int, _ key: Int) throws -> Int? {
        let width = channelFormats(recs)[owner]
        guard fedMono(recs).contains(owner) else { return width }
        let slots = try chain(recs, owner)
        guard let first = turn(slots), key <= first else { return width }
        let ahead = slots.filter { $0.key < first }
        if ahead.contains(where: { isNative($0.raw) && slotFormat($0.raw) == stereo }) { return width }
        let since = ahead.filter { $0.key < key && !isNative($0.raw) }.map(\.key).max()
        let known = since == nil || ahead.contains { monoEffect($0.raw) && $0.key > since! }
        return known ? mono : width
    }

    static func setChannelFormat(_ raw: [UInt8], _ fmt: Int) -> [UInt8] {
        guard raw.count - header > channelFmtAt, Int(raw[header + channelFmtAt]) != fmt else { return raw }
        var b = raw
        if fmt == stereo { b[header + stereoBitAt] |= stereoBit } else { b[header + stereoBitAt] &= ~stereoBit }
        b[header + stereoInputAt] = fmt == stereo ? 1 : 0
        b[header + channelFmtAt] = UInt8(fmt)
        return b
    }

    static func withChannelIO(_ data: [UInt8], _ owner: Int, stereoInput: Bool, output: Int?) -> [UInt8] {
        reassemble(data, records(data).map { r in
            guard r.tagged(ocua), r.key == noKey, r.owner == owner, r.plen > channelFmtAt else { return r.raw }
            var b = output.map { setChannelFormat(r.raw, $0) } ?? r.raw
            b[header + stereoInputAt] = stereoInput ? 1 : 0
            return b
        })
    }

    static func followChain(_ before: [UInt8], _ after: [UInt8], _ owner: Int) throws -> [UInt8] {
        let afterRecs = records(after)
        guard fedMono(afterRecs).contains(owner) else { return after }
        let was = turn(try chain(records(before), owner)), now = try chain(afterRecs, owner)
        let width = channelFormats(afterRecs)[owner]
        if was == nil && turn(now) != nil && width == mono {
            return withChannelIO(after, owner, stereoInput: false, output: stereo)
        }
        if was != nil && turn(now) == nil && width == stereo && now.allSatisfy({ monoEffect($0.raw) }) {
            return withChannelIO(after, owner, stereoInput: false, output: mono)
        }
        return after
    }

    // MARK: shown.py

    static func shownSlots(_ recs: [Rec]) -> Int {
        let owners = Set(labels(recs).keys)
        return recs.filter { $0.tagged(ocua) && owners.contains($0.owner) && $0.plen >= shownAt + 2 }.map { $0.p16(shownAt) }.max() ?? 0
    }

    static func neededShown(_ recs: [Rec], _ highest: [Int: Int], _ first: Int) -> Int {
        let l = labels(recs)
        return highest.map { owner, key in key - first + ((l[owner] ?? "").hasPrefix("Inst ") ? 1 : 2) }.max() ?? 0
    }

    static func chainsNeed(_ recs: [Rec], _ first: Int, _ base: Int) -> Int {
        var highest: [Int: Int] = [:]
        for r in recs where isPluginSlot(r, base: base, first: first) { highest[r.owner] = max(highest[r.owner] ?? 0, r.key) }
        return min(max(neededShown(recs, highest, first), leastShown), mostShown)
    }

    static func showSlots(_ data: [UInt8], _ shown: Int, lower: Bool = false) -> [UInt8] {
        let recs = records(data)
        let owners = Set(labels(recs).keys)
        let result = reassemble(data, recs.map { r in
            guard r.tagged(ocua), owners.contains(r.owner), r.plen >= shownAt + 2 else { return r.raw }
            let w = r.p16(shownAt)
            guard w < shown || (lower && w > shown) else { return r.raw }
            var b = r.raw
            put16(&b, header + shownAt, shown)
            return b
        })
        let after = records(result)
        let project = shownSlots(after)
        if project > 0xFF { return result }
        return reassemble(result, after.map { r in
            guard isChannelCount(r) else { return r.raw }
            var b = r.raw
            b[header + shownMirrorAt] = UInt8(project)
            return b
        })
    }

    // MARK: key_range.py

    static func headroom(_ recs: [Rec], _ first: Int, _ base: Int) -> Int {
        var keys: [Int] = [], midi: [Int: Int] = [:]
        for r in recs {
            if isPluginSlot(r, base: base, first: first) { keys.append(r.key) }
            else if isMidi(r, first: first, base: base) { midi[r.owner, default: 0] += 1 }
        }
        let taken = max(0, (midi.values.max() ?? 0) - 1)
        guard let top = keys.max() else { return 3 }
        return max(3, base - top - taken)
    }

    static func growth(_ recs: [Rec], ends: [Int: Int], first: Int, base: Int) -> Int {
        let referenced = carriesReference(recs, base: base)
        if referenced && recs.contains(where: { isMidi($0, first: first, base: base) }) {
            let highest = recs.filter { isPluginSlot($0, base: base, first: first) }.map(\.key).max()
            let last = ends.values.max() ?? 0
            if let highest, last <= highest { return 0 }
            return max(0, last + headroom(recs, first, base) - base)
        }
        var highest: [Int: Int] = [:]
        for r in recs where isPluginSlot(r, base: base, first: first) { highest[r.owner] = max(highest[r.owner] ?? 0, r.key) }
        let before = max(min(shownSlots(recs), mostShown), chainsNeed(recs, first, base))
        let merged = highest.merging(ends) { _, new in new }
        let after = max(before, min(max(neededShown(recs, merged, first), leastShown), mostShown))
        var clear = 0
        for (owner, last) in ends {
            let movers = recs.filter { $0.owner == owner && $0.tagged(ucua) && $0.key != noKey && $0.key >= base - 2
                && !isPluginSlot($0, base: base, first: first) }.map(\.key)
            if let m = movers.min() { clear = max(clear, last - m + 1) }
        }
        let heldByMidi = recs.contains { $0.tagged(ucua) && $0.key == base - 1 && $0.plen > kindAt + 2 && $0.p16(kindAt) == midiKind }
        let kept = heldByMidi ? 0 : after - before
        return max(0, kept, referenced ? 0 : first + after + 1 - base, clear)
    }

    static func refusePastFifteenth(_ recs: [Rec], ends: [Int: Int], first: Int) throws {
        let l = labels(recs)
        for (owner, last) in ends {
            let inst = (l[owner] ?? "").hasPrefix("Inst ")
            if last - first + 1 > mostShown + (inst ? 1 : 0) {
                throw fail("slot \(last - first + 1) is past the fifteen audio effect slots a channel has" + (inst ? "; an instrument channel's are slots 2 to 16" : ""))
            }
        }
    }

    static func refuseReachingMidi(_ recs: [Rec], ends: [Int: Int], first: Int, base: Int) throws {
        let l = labels(recs)
        for (owner, last) in ends {
            let midi = recs.filter { $0.owner == owner && $0.tagged(ucua) && first <= $0.key && $0.key < base - 2
                && $0.plen > kindAt + 2 && $0.p16(kindAt) == midiKind }.map(\.key)
            if let m = midi.min(), last >= m {
                throw fail("\(l[owner] ?? "\(owner)"): slot \(last - first + 1) would land on or past one of the channel's MIDI effects, which this write does not move")
            }
        }
    }

    static func growRange(_ data: [UInt8], base: Int, by: Int, first: Int) throws -> [UInt8] {
        let recs = records(data)
        let owners = Set(labels(recs).keys)
        var out: [[UInt8]] = []
        for r in recs {
            if r.tagged(ucua) && owners.contains(r.owner) && r.key >= base - 2 && !isPluginSlot(r, base: base, first: first) {
                out.append(try withKey(r.raw, r.key + by))
            } else {
                out.append(r.raw)
            }
        }
        return reassemble(data, out)
    }

    static func atRest(_ recs: [Rec], first: Int, base: Int) -> Bool {
        !recs.contains { isMidi($0, first: first, base: base) } && shownSlots(recs) == chainsNeed(recs, first, base)
    }

    static func settleRange(_ data: [UInt8], first: Int, base: Int) throws -> [UInt8] {
        let recs = records(data)
        let needed = chainsNeed(recs, first, base)
        let by = shownSlots(recs) - needed
        guard by > 0 else { return data }
        let owners = Set(labels(recs).keys)
        let moving = recs.map { r in
            r.tagged(ucua) && owners.contains(r.owner) && r.key != noKey && r.key >= base - 2 && !isPluginSlot(r, base: base, first: first)
        }
        struct OK: Hashable { let o: Int; let k: Int }
        let held = Set(zip(recs, moving).filter { $0.0.tagged(ucua) && !$0.1 }.map { OK(o: $0.0.owner, k: $0.0.key) })
        if zip(recs, moving).contains(where: { $0.1 && (held.contains(OK(o: $0.0.owner, k: $0.0.key - by)) || $0.0.key - by < first) }) {
            return data
        }
        var shiftedDown: [[UInt8]] = []
        for (r, moves) in zip(recs, moving) { shiftedDown.append(try moves ? withKey(r.raw, r.key - by) : r.raw) }
        let moved = reassemble(data, shiftedDown)
        let lowered = Set(zip(recs, moving).filter { $0.1 }.map { $0.0.owner })
        return trimKeyFlags(try syncKeyFlags(showSlots(moved, needed, lower: true)), by: by, owners: lowered)
    }

    // MARK: keyflags.py

    private static func isFlagChannel(_ r: Rec) -> Bool {
        r.tagged(ocua) && r.key == noKey && r.plen > 160 && flagBase[r.ver] != nil
    }

    private static func wellSized(_ r: Rec) -> Bool {
        guard let base = flagBase[r.ver], r.plen > keyCountAt + 1 else { return false }
        return r.plen == base + 4 * r.p16(keyCountAt)
    }

    /// The unkeyed UCuA sentinel has no flag. The count itself is a UInt16.
    static func keyFlagCount(_ keys: Set<Int>) throws -> Int {
        guard let last = keys.lazy.filter({ $0 != noKey }).max() else { return 0 }
        guard last < Int(UInt16.max) else { throw fail("mixer key flag count exceeds UInt16") }
        return last + 1
    }

    static func syncKeyFlags(_ data: [UInt8]) throws -> [UInt8] {
        let recs = records(data)
        var keys: [Int: Set<Int>] = [:]
        for r in recs where r.tagged(ucua) { keys[r.owner, default: []].insert(r.key) }
        return reassemble(data, try recs.map { r in
            guard isFlagChannel(r), wellSized(r) else { return r.raw }
            var p = r.payload
            let want = keys[r.owner] ?? []
            var n = u16(p, keyCountAt)
            let need = try keyFlagCount(want)
            if need > n {
                p.insert(contentsOf: [UInt8](repeating: 0, count: 4 * (need - n)), at: flagsAt + 4 * n)
                n = need
                put16(&p, keyCountAt, n)
            }
            for k in 0..<n { put32(&p, flagsAt + 4 * k, want.contains(k) ? 1 : 0) }
            return withPayload(r.raw, p)
        })
    }

    static func trimKeyFlags(_ data: [UInt8], by: Int, owners: Set<Int>) -> [UInt8] {
        reassemble(data, records(data).map { r in
            guard owners.contains(r.owner), isFlagChannel(r), wellSized(r) else { return r.raw }
            var p = r.payload
            let n = u16(p, keyCountAt)
            var drop = 0
            while drop < min(by, n) && u32(p, flagsAt + 4 * (n - 1 - drop)) != 1 { drop += 1 }
            guard drop > 0 else { return r.raw }
            p.removeSubrange((flagsAt + 4 * (n - drop))..<(flagsAt + 4 * n))
            put16(&p, keyCountAt, n - drop)
            return withPayload(r.raw, p)
        })
    }

    // MARK: smart_controls.py

    private static let plistSizeAt = 16, plistAt = 20, mappingClass = "MAPlugInParameterMapping"

    private struct Archive {
        var plist: BinaryPlist
        let objects: Int

        init(_ raw: [UInt8]) throws {
            let p = Array(raw[OfflinePlugins.header...])
            guard p.count >= OfflinePlugins.plistAt else { throw OfflinePlugins.fail("a Smart Controls archive record is too short") }
            let size = OfflinePlugins.u32(p, OfflinePlugins.plistSizeAt)
            let body = Array(p[OfflinePlugins.plistAt..<min(p.count, OfflinePlugins.plistAt + size)])
            do { plist = try BinaryPlist(body) } catch {
                throw OfflinePlugins.fail("the channel's Smart Controls archive is not a property list this editor reads")
            }
            guard let o = plist.value(plist.top, "$objects"), case .array = plist.nodes[o] else {
                throw OfflinePlugins.fail("the channel's Smart Controls archive has no object table")
            }
            objects = o
        }

        var items: [Int] { if case .array(let a) = plist.nodes[objects] { return a }; return [] }

        func isMapping(_ node: Int) throws -> Bool {
            guard case .dict = plist.nodes[node], let cls = plist.value(node, "$class") else { return false }
            guard case .uid(let u) = plist.nodes[cls], Int(u) < items.count else {
                throw OfflinePlugins.fail("a Smart Controls mapping names its class by something other than an archive UID")
            }
            let c = items[Int(u)]
            guard case .dict = plist.nodes[c], let name = plist.value(c, "$classname"),
                  case .string(let s) = plist.nodes[name] else { return false }
            return s == OfflinePlugins.mappingClass && plist.value(node, "slot") != nil
        }

        func mappings() throws -> [Int] { try items.filter { try isMapping($0) } }

        func slotValue(_ mapping: Int) throws -> Int? {
            guard let v = plist.value(mapping, "slot") else { return nil }
            var node = v
            if case .uid(let u) = plist.nodes[v] {
                guard Int(u) < items.count else { throw OfflinePlugins.fail("a Smart Controls mapping's slot points outside the archive") }
                node = items[Int(u)]
            }
            if case .int(let i) = plist.nodes[node] { return Int(i) }
            return nil
        }

        func rewritten(_ raw: [UInt8]) throws -> [UInt8] {
            let body: [UInt8]
            do { body = try plist.serialized() } catch { throw OfflinePlugins.fail("the Smart Controls archive could not be rewritten") }
            var p = Array(raw[OfflinePlugins.header...])
            let old = OfflinePlugins.u32(p, OfflinePlugins.plistSizeAt)
            p.replaceSubrange(OfflinePlugins.plistAt..<min(p.count, OfflinePlugins.plistAt + old), with: body)
            OfflinePlugins.put32(&p, OfflinePlugins.plistSizeAt, body.count)
            return OfflinePlugins.withPayload(raw, p)
        }
    }

    /// Every mapping at a slot index >= `from` moved `by`; a moved mapping gets an int of its own.
    static func shiftMappingSlots(_ raw: [UInt8], from: Int, by: Int) throws -> [UInt8] {
        var a = try Archive(raw)
        var changed = false
        for m in try a.mappings() {
            guard let slot = try a.slotValue(m), slot >= from else { continue }
            let n = a.plist.add(.int(Int64(slot + by)))
            a.plist.nodes[a.objects] = .array(a.items + [n])
            let uid = a.plist.add(.uid(UInt64(a.items.count - 1)))
            a.plist.set(m, "slot", uid)
            changed = true
        }
        return try changed ? a.rewritten(raw) : raw
    }

    /// The mappings of slot index `index` dropped (their plug-in is gone); a knob left with none
    /// keeps an empty array, as Logic writes one.
    static func dropMappingSlot(_ raw: [UInt8], index: Int) throws -> [UInt8] {
        var a = try Archive(raw)
        var doomed = Set<Int>()
        for (i, o) in a.items.enumerated() {
            if try a.isMapping(o), try a.slotValue(o) == index { doomed.insert(i) }
        }
        guard !doomed.isEmpty else { return raw }
        for o in a.items {
            guard case .dict = a.plist.nodes[o], let list = a.plist.value(o, "NS.objects") else { continue }
            guard case .array(let elems) = a.plist.nodes[list] else {
                throw OfflinePlugins.fail("a Smart Controls knob holds its mappings in something other than an array")
            }
            let kept = elems.filter { e in
                if case .uid(let u) = a.plist.nodes[e], u <= UInt64(Int.max), doomed.contains(Int(u)) { return false }
                return true
            }
            let fresh = a.plist.add(.array(kept))
            a.plist.set(o, "NS.objects", fresh)
        }
        var items = a.items
        for i in doomed { items[i] = a.plist.add(.string("$null")) }
        a.plist.nodes[a.objects] = .array(items)
        return try a.rewritten(raw)
    }

    // MARK: sidechain.py, insert.py `_stamp`

    static func clearSideChain(_ raw: [UInt8]) -> [UInt8] {
        guard header + sideChainAt + 2 <= raw.count else { return raw }
        var b = raw
        b[header + sideChainAt] = 0
        b[header + sideChainAt + 1] = 0
        return b
    }

    static func stamp(_ donor: [UInt8], owner: Int, key: Int, fmt: Int?, idOffsets: [Int], typeID: Int?,
                      bypass: Bool, first: Int, others: [[UInt8]] = []) throws -> [UInt8] {
        var b = donor
        if let fmt, typeID != nil || !findBlocks(Array(b[header...])).isEmpty { b = try setSlotFormat(b, fmt, typeID) }
        if bypass, header + bypassAt < b.count { b[header + bypassAt] = 1 }
        put16(&b, 14, owner)
        put16(&b, 18, key)
        if header + slotIndexAt < b.count { b[header + slotIndexAt] = UInt8(clamping: max(0, key - first)) }
        // The id is SHA-256("owner:key"); a slot moved down by an earlier insert at this key still
        // carries that id, so a seed whose id another instance already holds takes a suffix.
        let offs = idOffsets.filter { $0 >= 0 && $0 < b.count - header }
        for attempt in 0..<64 {
            let seed = attempt == 0 ? "\(owner):\(key)" : "\(owner):\(key):\(attempt)"
            let digest = Array(SHA256.hash(data: Data(seed.utf8)))
            for (i, off) in idOffsets.enumerated() where off >= 0 && off < b.count - header {
                b[header + off] = digest[i % digest.count]
            }
            let taken = !offs.isEmpty && others.contains { o in
                o.count == b.count && offs.allSatisfy { o[header + $0] == b[header + $0] }
            }
            if !taken { return b }
        }
        throw fail("no free instance id for the plug-in in slot key \(key)")
    }

    static func rekey(_ raw: [UInt8], _ key: Int, first: Int) throws -> [UInt8] {
        var b = try withKey(raw, key)
        b[header + slotIndexAt] = UInt8(clamping: key - first)
        return b
    }

    // MARK: add_plugin.py

    static func keyFor(_ recs: [Rec], owner: Int, donor: [UInt8], existing: [Rec], at: Int?, first: Int) throws -> Int {
        let instChannel = isInstrumentChannel(recs, owner)
        let p = Array(donor[header...])
        let instrument = isInstrumentPlugin(p)
        if let head = slotHeader(p), head.midi {
            throw fail("a MIDI effect goes into a channel's MIDI FX slots, which are not audio effect slots; this writes instruments and audio effects")
        }
        if instrument && !instChannel {
            throw fail("an instrument goes into an instrument channel's slot 1, not into an audio effect slot")
        }
        if instrument {
            if let at, at != 1 { throw fail("an instrument goes into slot 1 of an instrument channel, not slot \(at)") }
            if existing.contains(where: { $0.key == first }) {
                throw fail("slot 1 already holds this channel's instrument; replace it instead")
            }
            return first
        }
        if let at {
            if at < 1 { throw fail("slot \(at) does not exist; slots count from 1") }
            if at == 1 && instChannel { throw fail("slot 1 of an instrument channel is its instrument; its first audio effect slot is 2") }
            return first + at - 1
        }
        let key = existing.last.map { $0.key + 1 } ?? first
        return instChannel ? max(key, first + 1) : key
    }

    static func addPlugin(_ input: [UInt8], owner: Int, donor input2: [UInt8], at: Int?, idOffsets: [Int],
                          typeID: Int?, bypass: Bool, keepRange: Bool, laneObject: Int?) throws -> [UInt8] {
        var data = input, donor = input2
        var recs = records(data)
        let first = slotIndexBase(recs)
        var base = try propertyKeyBase(recs)
        var existing = channelSlots(recs, owner, base: base, first: first)
        let key = try keyFor(recs, owner: owner, donor: donor, existing: existing, at: at, first: first)
        let position = key - first + 1
        var width = channelFormats(recs)[owner]
        let atSlot = try isAudio(recs, owner) ? widthAt(recs, owner, key) : nil
        let own = slotFormat(donor)
        if isInstrumentPlugin(Array(donor[header...])), let own, own == mono || own == stereo {
            // as Logic's own load from the slot menu: the channel's input is the instrument's, and
            // with no effect after it so is its width; a chain keeps its own
            let alone = !existing.contains { $0.key != key }
            data = withChannelIO(data, owner, stereoInput: own == stereo, output: alone ? own : nil)
            recs = records(data)
            existing = channelSlots(recs, owner, base: base, first: first)
            width = alone ? own : nil
        }
        let occupied = existing.contains { $0.key == key }
        let moved: [(Int, Int)] = occupied ? existing.filter { $0.key >= key }.map { ($0.key, $0.key + 1) } : []
        // logicxkit `_refuse`: the class version, and a third-party width on an audio channel
        if let version = slotClassVersion(recs, base: base, first: first), u16(donor, 4) != version {
            throw fail("the donor is v\(u16(donor, 4)) and this project writes v\(version): a record cannot be legalised across class versions")
        }
        if isAudio(recs, owner) { try refuseWidth(donor, width) }
        if !moved.isEmpty {
            if let over = moved.map({ $0.1 - first + 1 }).first(where: { $0 > paramLast - faderPoint }) {
                throw fail("insert \(over) has no automation address (1 to \(paramLast - faderPoint)); a slot moved there is not written offline")
            }
        }
        let last = ([key] + moved.map { $0.1 }).max()!
        let end = ([last] + existing.map(\.key)).max()!
        try refusePastFifteenth(recs, ends: [owner: end], first: first)
        try refuseReachingMidi(recs, ends: [owner: end], first: first, base: base)
        let grown = keepRange ? 0 : growth(recs, ends: [owner: end], first: first, base: base)
        if grown > 0 {
            data = try growRange(data, base: base, by: grown, first: first)
            base += grown
        }
        if !keepRange {
            data = showSlots(data, min(neededShown(records(data), [owner: last], first), mostShown))
            if shownSlots(records(data)) > mostShown { data = showSlots(data, mostShown, lower: true) }
        }
        donor = clearSideChain(donor)
        if existing.isEmpty {
            let out = try insertSlots(data, owner: owner, donor: donor, key: key, idOffsets: idOffsets, typeID: typeID,
                                      bypass: bypass, keepShown: keepRange)
            return try followChain(data, out, owner)
        }
        let stamped: [UInt8]
        do {
            stamped = try stamp(donor, owner: owner, key: key, fmt: atSlot ?? width, idOffsets: idOffsets,
                                typeID: typeID, bypass: bypass, first: first,
                                others: records(data).filter { $0.tagged(ucua) }.map(\.raw))
        } catch let e as LogicProjectData.Failure {
            if atSlot == nil || atSlot == width { throw e }
            throw fail("slot \(position) is ahead of the channel's Mono → Stereo plug-in, where the chain is mono: \(e)")
        }
        recs = records(data)
        if widens(stamped) && fedMono(recs).contains(owner) {
            let late = existing.filter { $0.key >= key && monoEffect($0.raw) }.map { String($0.key - first + 1) }
            if !late.isEmpty {
                throw fail("a Mono → Stereo plug-in in slot \(position) would have the mono effect(s) now in slot(s) \(late.joined(separator: ", ")) after it; it goes after the channel's mono effects")
            }
            if let second = existing.first(where: { $0.key >= key && widens($0.raw) && !keptStereo($0.raw) }) {
                throw fail("a Mono → Stereo plug-in in slot \(position) would be ahead of the one now in slot \(second.key - first + 1), which takes one channel")
            }
        }
        let shifted = Dictionary(uniqueKeysWithValues: moved)
        var run: [(Int, [UInt8])] = try existing.map { r in
            guard let to = shifted[r.key] else { return (r.key, r.raw) }
            let rekeyed = try rekey(r.raw, to, first: first)
            return (to, rekeyed)
        }
        run.append((key, stamped))
        run.sort { $0.0 < $1.0 }
        let old = Set(recs.indices.filter { recs[$0].owner == owner && isPluginSlot(recs[$0], base: base, first: first) })
        var kept: [[UInt8]] = []
        for (i, r) in recs.enumerated() where !old.contains(i) {
            if !moved.isEmpty && r.owner == owner && archiveIndex(r.raw) == 1 {
                kept.append(try shiftMappingSlots(r.raw, from: key - first, by: 1))
            } else {
                kept.append(r.raw)
            }
        }
        let start = old.min()!
        var out = try syncKeyFlags(reassemble(data, Array(kept[..<start]) + run.map { $0.1 } + Array(kept[start...])))
        if !moved.isEmpty {
            out = try moveLanes(out, object: laneObject,
                                moves: Dictionary(uniqueKeysWithValues: moved.map { ($0.0 - first + 1, Optional($0.1 - first + 1)) })).out
        }
        out = try followChain(data, out, owner)
        return out
    }

    /// logicxkit `insert.insert_slots` for one slot onto a channel holding none.
    static func insertSlots(_ data: [UInt8], owner: Int, donor: [UInt8], key: Int, idOffsets: [Int], typeID: Int?,
                            bypass: Bool, keepShown: Bool) throws -> [UInt8] {
        let recs = records(data)
        let first = slotIndexBase(recs)
        guard recs.contains(where: { $0.tagged(ocua) && $0.owner == owner }) else { throw fail("no channel record for owner \(owner)") }
        let base = try propertyKeyBase(recs)
        let keptKeys = recs.filter { $0.owner == owner && isPluginSlot($0, base: base, first: first) }.map(\.key)
        let end = (keptKeys + [key]).max()!
        try refusePastFifteenth(recs, ends: [owner: end], first: first)
        try refuseReachingMidi(recs, ends: [owner: end], first: first, base: base)
        let clone = try stamp(donor, owner: owner, key: key, fmt: channelFormats(recs)[owner], idOffsets: idOffsets,
                              typeID: typeID, bypass: bypass, first: first,
                              others: recs.filter { $0.tagged(ucua) && !($0.owner == owner && $0.key == key) }.map(\.raw))
        // before the owner's first satellite, else after its longest channel record
        var anchor = recs.firstIndex { $0.owner == owner && $0.tagged(ucua) }
        if anchor == nil {
            var best: Int?
            for (i, r) in recs.enumerated() where r.owner == owner && r.tagged(ocua) {
                if best == nil || r.raw.count > recs[best!].raw.count { best = i }
            }
            anchor = best.map { $0 + 1 }
        }
        guard let anchor else { throw fail("no channel record for owner \(owner)") }
        var out: [[UInt8]] = []
        for (i, r) in recs.enumerated() {
            if i == anchor { out.append(clone) }
            if r.owner == owner && r.key == key { continue }
            out.append(r.raw)
        }
        if anchor >= recs.count { out.append(clone) }
        var result = reassemble(data, out)
        if !keepShown {
            let needed = neededShown(records(result), [owner: key], first)
            result = showSlots(result, min(needed, mostShown))
            if shownSlots(records(result)) > mostShown { result = showSlots(result, mostShown, lower: true) }
        }
        return try syncKeyFlags(result)
    }

    // MARK: remove_plugin.py

    static func removePlugin(_ data: [UInt8], owner: Int, at: Int, closeUp requested: Bool, laneObject: Int?) throws -> [UInt8] {
        let recs = records(data)
        let first = slotIndexBase(recs), base = try propertyKeyBase(recs)
        let rested = atRest(recs, first: first, base: base)
        let existing = channelSlots(recs, owner, base: base, first: first)
        guard at >= 1, let gone = existing.first(where: { $0.key == first + at - 1 }) else {
            let held = existing.map { String($0.key - first + 1) }.joined(separator: ", ")
            throw fail("slot \(at) holds no plug-in; the channel's plug-ins are in slot(s) \(held.isEmpty ? "none" : held)")
        }
        let refilled = !requested
        let closeUp = requested && !(at == 1 && isInstrumentChannel(recs, owner))
        let moved: [(Int, Int)] = closeUp ? existing.filter { $0.key > gone.key }.map { ($0.key, $0.key - 1) } : []
        let shifted = Dictionary(uniqueKeysWithValues: moved)
        let run: [[UInt8]] = try existing.filter { $0.key != gone.key }.map { r in
            if let to = shifted[r.key] { return try rekey(r.raw, to, first: first) }
            return r.raw
        }
        let old = Set(recs.indices.filter { recs[$0].owner == owner && isPluginSlot(recs[$0], base: base, first: first) })
        var kept: [[UInt8]] = []
        for (i, r) in recs.enumerated() where !old.contains(i) {
            var raw = r.raw
            if r.owner == owner && archiveIndex(raw) == 1 {
                raw = try dropMappingSlot(raw, index: gone.key - first)
                if closeUp { raw = try shiftMappingSlots(raw, from: gone.key - first + 1, by: -1) }
            }
            kept.append(raw)
        }
        let start = old.min()!
        var out = try syncKeyFlags(reassemble(data, Array(kept[..<start]) + run + Array(kept[start...])))
        var moves: [Int: Int?] = [at: nil]
        for (k, new) in moved { moves[k - first + 1] = new - first + 1 }
        out = try moveLanes(out, object: laneObject, moves: moves).out
        out = try followChain(data, out, owner)
        if !refilled && rested { out = try settleRange(out, first: first, base: base) }
        return out
    }

    // MARK: Donors (plugin_library.py, _add_plugin_cmd.py)

    struct Donor {
        let key: String
        let raw: [UInt8]
        let name: String
        let typeID: Int?
        let width: Int?
        let version: Int
        let idOffsets: [Int]
    }

    struct Resolved {
        let raw: [UInt8]
        let typeID: Int?
        let idOffsets: [Int]
    }

    static let bundledDonors: [Donor] = OfflineDonors.records.keys.sorted().compactMap { key in
        guard let b64 = OfflineDonors.records[key], let info = OfflineDonors.info[key],
              let data = Data(base64Encoded: b64) else { return nil }
        let raw = [UInt8](data)
        guard raw.count > header, u32(raw, 28) == raw.count - header else { return nil }
        return Donor(key: key, raw: raw, name: info.name, typeID: typeID(Array(raw[header...])),
                     width: info.width, version: u16(raw, 4), idOffsets: info.idOffsets)
    }

    /// logicxkit `plugin_library.find_donor` over the bundled donors.
    static func findDonor(_ name: String, width: Int?, version: Int?) throws -> Donor {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var named = bundledDonors.filter { $0.name.lowercased() == wanted || $0.typeID.map(String.init) == wanted }
        guard !named.isEmpty else {
            throw fail("no plug-in named '\(name)' among the bundled Logic-written donors (\(Set(bundledDonors.map(\.name)).sorted().joined(separator: ", "))); take it from a project that holds it")
        }
        if let version {
            let exact = named.filter { $0.version == version }
            if exact.isEmpty {
                let have = Set(named.map { "v\($0.version)" }).sorted().joined(separator: ", ")
                throw fail("\(name) is bundled at \(have) and this project writes v\(version)" + (version == 3 ? "; retargeting a v5 record to v3 is not supported offline" : ""))
            }
            named = exact
        }
        if let width {
            let fitting = named.filter { $0.width == nil || $0.width == width }
            if fitting.isEmpty { throw fail("\(name) is bundled only at another width than this channel's") }
            named = fitting
        }
        return named.sorted { a, b in
            let x = (a.width != width ? 1 : 0, a.width ?? 0), y = (b.width != width ? 1 : 0, b.width ?? 0)
            return x != y ? x < y : a.key < b.key
        }[0]
    }

    static func resolve(_ data: [UInt8], owner: Int, plugin: String, source: LogicProjectData.PluginDonorSource) throws -> Resolved {
        let recs = records(data)
        let first = slotIndexBase(recs), base = try propertyKeyBase(recs)
        switch source {
        case .bundled:
            let d = try findDonor(plugin, width: channelFormats(recs)[owner], version: slotClassVersion(recs, base: base, first: first))
            // logicxkit `_offsets`: measured against the project's own instances when they tell the
            // id apart, else the library's measurement (the bundled library holds no second record
            // of one length to measure between, so its fallback is always empty)
            let measured = try idOffsets(recs, d.raw)
            return Resolved(raw: d.raw, typeID: d.typeID, idOffsets: measured?.isEmpty == false ? measured! : d.idOffsets)
        case .project(let src, let channel, let slot):
            let srcOwner = try src.channel(channel).owner
            let srcRecs = records(src.bytes)
            let sFirst = slotIndexBase(srcRecs), sBase = try propertyKeyBase(srcRecs)
            let wanted = plugin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            func named(_ r: Rec) -> Bool {
                displayName(r.payload).lowercased() == wanted || (slotHeader(r.payload)?.name.lowercased() == wanted)
            }
            let audio = channelSlots(srcRecs, srcOwner, base: sBase, first: sFirst).first { $0.key == sFirst + slot - 1 }
            let midi = srcRecs.first { $0.owner == srcOwner && $0.tagged(ucua) && slotHeader($0.payload)?.midi == true && named($0) }
            guard let r = audio.flatMap({ named($0) ? $0 : nil }) ?? midi else {
                let held = audio.map { "holds \(displayName($0.payload))" } ?? "holds no plug-in"
                throw fail("slot \(slot) of \(channel) in the donor project \(held), not \(plugin)")
            }
            let measured = try idOffsets(recs, r.raw)
            let fromSource = try idOffsets(srcRecs, r.raw)
            let ids = measured?.isEmpty == false ? measured! : fromSource ?? []
            return Resolved(raw: r.raw, typeID: typeID(r.payload), idOffsets: ids)
        case .channelStrip(let path):
            let r = try stripDonor(path, plugin: plugin)
            // logicxkit `_offsets` for a harvested native donor: the project's own instances, else
            // (`harvest_donors` files no id offsets for Logic's own) the library's other records
            let measured = try idOffsets(recs, r.raw)
            return Resolved(raw: r.raw, typeID: typeID(r.payload),
                            idOffsets: measured?.isEmpty == false ? measured! : libraryOffsets(r.raw))
        }
    }

    // MARK: Bytes

    static func u16(_ b: [UInt8], _ at: Int) -> Int { Int(b[at]) | Int(b[at + 1]) << 8 }
    static func u32(_ b: [UInt8], _ at: Int) -> Int {
        Int(b[at]) | Int(b[at + 1]) << 8 | Int(b[at + 2]) << 16 | Int(b[at + 3]) << 24
    }
    static func put16(_ b: inout [UInt8], _ at: Int, _ v: Int) {
        b[at] = UInt8(v & 0xFF); b[at + 1] = UInt8((v >> 8) & 0xFF)
    }
    static func put32(_ b: inout [UInt8], _ at: Int, _ v: Int) {
        for k in 0..<4 { b[at + k] = UInt8((v >> (8 * k)) & 0xFF) }
    }
}
