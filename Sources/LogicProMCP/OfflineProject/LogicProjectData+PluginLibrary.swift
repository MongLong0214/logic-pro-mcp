// Ported from logicxkit (https://github.com/phierceweb/logicxkit, Apache-2.0), modified.
// Source: src/logicxkit/logic/services/mixer/donors.py (_filed_as, harvest_donors from a `.cst`),
// logic/_donors_cmd.py (a strip read from offset 0), services/mixer/plugins.py (_ref,
// plugin_identity's third-party branch), au/services/embed.py (find_au_plists, fourcc) and
// au/services/aupreset.py (parse_au_state's identity keys), plugin_library.py (library_offsets)
// and _add_plugin_cmd.py (_offsets) at 6713ad3.
import Foundation

/// #1906: plug-in donors from a channel strip setting Logic saved, and a third-party slot's
/// identity — the AU component (type, subtype, manufacturer) its embedded preset names.
extension OfflinePlugins {
    static let stateless = 192, appleMaker = "appl"

    /// donors.py `_filed_as`: whether a strip's record is a slot of Logic's own with a state to give
    /// (a header and more than 192 bytes, maker EMAG or CLEM; a headerless one by its block).
    static func fileable(_ p: [UInt8]) -> Bool {
        guard let head = slotHeader(p) else { return !findBlocks(p).isEmpty }
        return p.count > stateless && (head.maker == nativeMaker || head.maker == codedMaker)
    }

    /// The first slot in the `.cst` at `path` that logicxkit's harvest would file and that is named
    /// `plugin` (its Logic name, slot-header name or type id). A strip is its records from offset 0.
    static func stripDonor(_ path: String, plugin: String) throws -> Rec {
        guard path.lowercased().hasSuffix(".cst") else { throw fail("\(path) is not a channel strip setting (.cst)") }
        guard let data = FileManager.default.contents(atPath: path) else { throw fail("cannot read the channel strip \(path)") }
        let slots = records([UInt8](data), start: 0).filter { $0.tagged(ucua) && $0.plen > 0 && fileable($0.payload) }
        let wanted = plugin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hit = slots.first { r in
            let p = r.payload
            return displayName(p).lowercased() == wanted || slotHeader(p)?.name.lowercased() == wanted
                || typeID(p).map(String.init) == wanted
        }
        guard let hit else {
            let held = slots.map { displayName($0.payload) }
            throw fail("the channel strip \((path as NSString).lastPathComponent) holds no \(plugin) of Logic's own with a state to give; it holds \(held.isEmpty ? "none" : held.joined(separator: ", "))")
        }
        return hit
    }

    /// plugin_library.py `library_offsets` over the bundled donors: the donor's instance-id bytes,
    /// measured against every other bundled record of its plug-in and length.
    static func libraryOffsets(_ raw: [UInt8]) -> [Int] {
        let p = Array(raw[header...])
        guard let identity = pluginIdentity(p), !headerOnly(p) else { return [] }
        let others = bundledDonors.map { Array($0.raw[header...]) }
            .filter { $0 != p && $0.count == p.count && pluginIdentity($0) == identity }
        return others.isEmpty ? [] : windowOffsets(p, others)
    }

    /// embed.py `fourcc`: a four-character code, or its hex where it is not printable ASCII.
    static func fourcc(_ n: Int64) -> String {
        let v = UInt32(truncatingIfNeeded: n)
        let b = [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        if b.allSatisfy({ (0x20...0x7E).contains($0) }) { return String(decoding: b, as: UTF8.self) }
        return String(format: "0x%08X", v)
    }

    /// embed.py `find_au_plists`: every embedded XML plist that parses to a dictionary, in order.
    static func auPlists(_ p: [UInt8]) -> [[String: Any]] {
        let decl = Array("<?xml".utf8), close = Array("</plist>".utf8)
        func find(_ needle: [UInt8], from: Int, to: Int) -> Int? {
            guard to - needle.count >= from else { return nil }
            var i = from
            while i <= to - needle.count {
                if p[i] == needle[0] && Array(p[i..<i + needle.count]) == needle { return i }
                i += 1
            }
            return nil
        }
        var out: [[String: Any]] = []
        var pos = 0
        while let i = find(decl, from: pos, to: p.count), let end = find(close, from: i, to: p.count) {
            var start = i                                  // the last declaration before this </plist>
            while let next = find(decl, from: start + 1, to: end) { start = next }
            let stop = end + close.count
            if let plist = try? PropertyListSerialization.propertyList(from: Data(p[start..<stop]), format: nil),
               let dict = plist as? [String: Any] {
                out.append(dict)
            }
            pos = stop
        }
        return out
    }

    struct AUComponent: Equatable {
        let type: String
        let subtype: String
        let manufacturer: String
    }

    /// plugins.py `_ref`'s third-party branch: the component of the first embedded preset naming a
    /// manufacturer, for a slot with no name of Logic's own and no float block; nil otherwise.
    static func auComponent(_ p: [UInt8]) -> AUComponent? {
        if let head = slotHeader(p), head.maker == nativeMaker || head.maker == codedMaker { return nil }
        guard findBlocks(p).isEmpty else { return nil }
        for plist in auPlists(p) where plist["manufacturer"] != nil {
            func code(_ k: String) -> String { fourcc((plist[k] as? NSNumber)?.int64Value ?? 0) }
            return AUComponent(type: code("type"), subtype: code("subtype"), manufacturer: code("manufacturer"))
        }
        return nil
    }
}
