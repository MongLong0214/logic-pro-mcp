import Foundation

/// Where each parameter of one plug-in sits on Logic's OSC plug-in pages (`/3/parnameN` on
/// parameter page `/3/page#`), keyed by the name Logic shows there.
///
/// The map is read from Logic itself: walking the focused plug-in's pages records every name
/// Logic sent for every slot. It covers every parameter Logic puts on its surface pages, not only
/// the catalog's. It is a hint for navigation only: a write or read still proves the name at the
/// slot from a fresh echo before it acts.
struct PluginParamIndexMap: Equatable, Sendable {
    struct Location: Equatable, Hashable, Sendable {
        /// 1-based parameter page, as Logic reports it in `/3/page#`.
        let page: Int
        /// 1-based slot on the page (`/3/parnameN`, N in 1…16).
        let slot: Int
    }

    enum Lookup: Equatable, Sendable {
        case found(Location)
        /// The same name sits in more than one slot: no single target.
        case ambiguous([Location])
        case unknown
    }

    /// The plug-in name Logic shows in `/3/pluginname`, unbypassed.
    let pluginName: String
    /// Page number → slot → name. Empty slots are not stored.
    private(set) var pages: [Int: [Int: String]]

    init(pluginName: String, pages: [Int: [Int: String]] = [:]) {
        self.pluginName = OSCChannel.unbypassedName(pluginName)
        self.pages = pages.mapValues { $0.filter { !Self.normalized($0.value).isEmpty } }
    }

    /// Records the names Logic sent for one page. A page Logic left blank is stored as empty.
    mutating func record(page: Int, names: [Int: String]) {
        pages[page] = names.filter { !Self.normalized($0.value).isEmpty }
    }

    var pageCount: Int { pages.keys.max() ?? 0 }

    /// Every name on every page, in page and slot order.
    var parameterNames: [String] {
        pages.keys.sorted().flatMap { page in
            (pages[page] ?? [:]).keys.sorted().compactMap { pages[page]?[$0] }
        }
    }

    func lookup(_ names: [String]) -> Lookup {
        let wanted = Set(names.map(Self.normalized).filter { !$0.isEmpty })
        var hits: [Location] = []
        for (page, slots) in pages {
            for (slot, name) in slots where wanted.contains(Self.normalized(name)) {
                hits.append(Location(page: page, slot: slot))
            }
        }
        hits.sort { ($0.page, $0.slot) < ($1.page, $1.slot) }
        switch hits.count {
        case 0: return .unknown
        case 1: return .found(hits[0])
        default: return .ambiguous(hits)
        }
    }

    /// Case, white space and Logic's surface padding do not distinguish names.
    static func normalized(_ name: String) -> String {
        name.lowercased().filter { !$0.isWhitespace }
    }
}

/// Plug-in identity on the surface: a catalog plug-in by its catalog id, any other plug-in by the
/// exact name Logic shows for it. Linear Phase EQ is never Channel EQ.
struct OSCPluginTarget: Equatable, Sendable {
    let pluginID: String?
    let name: String

    init?(requested: String) {
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        pluginID = VerifiedPluginCatalog.canonicalPluginID(from: trimmed)
        name = trimmed
    }

    /// The identity reported in responses: the catalog id, or the surface name.
    var identity: String { pluginID ?? name }

    func matches(surfaceName: String) -> Bool {
        let shown = OSCChannel.unbypassedName(surfaceName.trimmingCharacters(in: .whitespaces))
        guard !shown.isEmpty else { return false }
        if let pluginID { return VerifiedPluginCatalog.pluginID(forObservedName: shown) == pluginID }
        // A non-catalog name must not be a catalog plug-in's name either.
        return VerifiedPluginCatalog.pluginID(forObservedName: shown) == nil
            && PluginParamIndexMap.normalized(shown) == PluginParamIndexMap.normalized(name)
    }
}

enum PluginParamIndexMaps {
    /// Plug-ins whose parameters Logic's OSC pages have not been shown to reach (#1906: "Sampler
    /// and ChromaVerb parameters … OSC page access unverified"). Refused before anything is sent.
    static let unverifiedPageAccess: Set<String> = [
        "sampler", "logic.stock.instrument.sampler", "chromaverb", "logic.stock.effect.chromaverb",
    ]

    static func pageAccessUnverified(_ target: OSCPluginTarget) -> Bool {
        unverifiedPageAccess.contains(PluginParamIndexMap.normalized(target.name))
            || target.pluginID.map { unverifiedPageAccess.contains($0) } == true
    }
}
