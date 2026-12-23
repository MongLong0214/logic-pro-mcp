import Foundation

/// What the file says a track plays, whatever its name is and whatever language Logic ran in (#1688).
extension LogicProjectData {
    private enum StripReference {
        static let tag = "UCuA", kindAt = 4, kind = 5, nameAt = 16, folderAt = 80, end = 144
    }

    /// The settings of a Session Player region: a JSON document behind a head that names what it
    /// belongs to, as a registry type and id. All 116 on hand name their region's sequence.
    private enum PlayerRecord {
        static let tag = "MneG", ownerTypeAt = 8, ownerAt = 12, lengthAt = 28, jsonAt = 36
        static let sequenceType = 0x17, typeKey = "RegionType"
    }

    struct StripPatch: Equatable {
        let name: String
        /// The Library folder it was loaded from, an English name in every language of Logic.
        let folder: String
    }

    /// The Library setting or patch each channel was loaded from, by owner; none for a channel that never was.
    func stripPatches() -> [Int: StripPatch] {
        func text(_ from: Int, _ to: Int) -> String {
            String(decoding: bytes[from..<to].prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }
        var out: [Int: StripPatch] = [:]
        for r in records where r.tag == StripReference.tag && r.payloadSize >= StripReference.end
            && Self.u16(bytes, r.payload + StripReference.kindAt) == StripReference.kind && out[r.owner] == nil {
            var name = text(r.payload + StripReference.nameAt, r.payload + StripReference.folderAt)
            for ending in [".cst", ".patch"] where name.hasSuffix(ending) { name.removeLast(ending.count) }
            let folder = text(r.payload + StripReference.folderAt, r.payload + StripReference.end)
            if !name.isEmpty { out[r.owner] = StripPatch(name: name, folder: folder) }      // without a name nothing was loaded
        }
        return out
    }

    /// The player type of each Session Player region (`Type_AcousticDrummerV2`), by its sequence's slot.
    func sessionPlayerTypes() -> [Int: String] {
        var out: [Int: String] = [:]
        for r in records where r.tag == PlayerRecord.tag && r.payloadSize > PlayerRecord.jsonAt
            && Self.u32(bytes, r.payload + PlayerRecord.ownerTypeAt) == PlayerRecord.sequenceType {
            let start = r.payload + PlayerRecord.jsonAt, length = Self.u32(bytes, r.payload + PlayerRecord.lengthAt)
            guard length > 0, start + length <= r.end,
                  let json = try? JSONSerialization.jsonObject(with: Data(bytes[start..<(start + length)])) as? [String: Any],
                  let type = json[PlayerRecord.typeKey] as? String else { continue }
            out[Self.u32(bytes, r.payload + PlayerRecord.ownerAt)] = type
        }
        return out
    }
}
