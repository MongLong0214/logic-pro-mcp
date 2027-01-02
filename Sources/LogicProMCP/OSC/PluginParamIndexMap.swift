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

    /// Every parameter on the surface pages once, in page and slot order. A parameter Logic shows
    /// again on its clamped last page (see `parameterIndex`) is listed once.
    var parameterNames: [String] {
        var seen = Set<Int>()
        return pages.keys.sorted().flatMap { page in
            (pages[page] ?? [:]).keys.sorted().compactMap { slot -> String? in
                guard let name = pages[page]?[slot],
                      seen.insert(parameterIndex(of: Location(page: page, slot: slot))).inserted else { return nil }
                return name
            }
        }
    }

    /// The plug-in parameter (1-based) a slot shows. Logic 13 pages by 16, but clamps the last
    /// page to the plug-in's last 16 parameters: Compressor's 20 parameters show as 1…16 on
    /// page 1 and 5…20 on page 2, so Knee (parameter 9) is page 1 slot 9 and page 2 slot 5, the
    /// same parameter with the same value (live1906/p2 osctee16.bin, LB-43). A full page whose
    /// leading names repeat the previous page's trailing names in order is that clamped page.
    func parameterIndex(of location: Location) -> Int {
        pageStart(location.page) + location.slot
    }

    /// Parameters before `page`'s first slot.
    private func pageStart(_ page: Int) -> Int {
        guard page > 1 else { return 0 }
        let previous = pageStart(page - 1)
        return previous + (overlapShift(page) ?? OSCChannel.parameterSlotCount)
    }

    /// How many new parameters a clamped last page adds; nil: it repeats nothing of the page before. The page
    /// ends with the plug-in's last parameter, so its last slot is named; a slot in between can be blank
    /// (Channel EQ, parameter 39 of 42), and a blank one has to be blank on both pages.
    func overlapShift(_ page: Int) -> Int? {
        guard let current = pages[page], let before = pages[page - 1], current[OSCChannel.parameterSlotCount] != nil else { return nil }
        return (1..<OSCChannel.parameterSlotCount).first { shift in
            let shared = 1...(OSCChannel.parameterSlotCount - shift)
            return shared.contains { current[$0] != nil } && shared.allSatisfy { slot in
                current[slot].map(Self.normalized) == before[slot + shift].map(Self.normalized)
            }
        }
    }

    /// Nothing comes after this page: it is the clamped one. A page with empty slots proves nothing, a plug-in
    /// can leave a parameter blank anywhere.
    func isLast(_ page: Int) -> Bool { page > 1 && overlapShift(page) != nil }

    func lookup(_ names: [String]) -> Lookup {
        let wanted = Set(names.map(Self.normalized).filter { !$0.isEmpty })
        var hits: [Location] = []
        for (page, slots) in pages {
            for (slot, name) in slots where wanted.contains(Self.normalized(name)) {
                hits.append(Location(page: page, slot: slot))
            }
        }
        hits.sort { ($0.page, $0.slot) < ($1.page, $1.slot) }
        // The same parameter shown on two pages is one target: its first slot.
        var parameters = Set<Int>()
        hits = hits.filter { parameters.insert(parameterIndex(of: $0)).inserted }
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

    /// The plug-in's name for a slot that shows `shown`, which may be a cut of it.
    func fullName(shown: String) -> String { matches(surfaceName: shown) ? OSCChannel.unbypassedName(shown) : name }

    func matches(surfaceName: String) -> Bool {
        let shown = OSCChannel.unbypassedName(surfaceName.trimmingCharacters(in: .whitespaces))
        guard !shown.isEmpty else { return false }
        if let pluginID { return VerifiedPluginCatalog.pluginID(forObservedName: shown) == pluginID }
        // A non-catalog name must not be a catalog plug-in's name either.
        return VerifiedPluginCatalog.pluginID(forObservedName: shown) == nil
            && PluginParamIndexMap.normalized(shown) == PluginParamIndexMap.normalized(name)
    }

    /// Logic cuts a long name in the insert slots ("Guitar Rig") and writes it in full for the focused plug-in
    /// ("Guitar Rig 7 FX (m/s)"). The full name, when this one is a cut of it and neither is in the catalog.
    /// `others`: the names of the strip's other inserts, none of which may stand for the same plug-in.
    func completed(by focusedName: String, others: [String]) -> OSCPluginTarget? {
        let full = OSCChannel.unbypassedName(focusedName.trimmingCharacters(in: .whitespaces))
        guard pluginID == nil, name.count >= 10, full.count > name.count, full.hasPrefix(name),
              let target = OSCPluginTarget(requested: full), target.pluginID == nil,
              !others.map(OSCChannel.unbypassedName).contains(where: { $0.hasPrefix(name) || full.hasPrefix($0) })
        else { return nil }
        return target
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
