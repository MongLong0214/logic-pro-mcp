import Foundation

/// #1906 Phase 2: the OSC surface's echo cache published beside the AX readings of
/// `logic://mixer`, `logic://mixer/{strip}` and `logic://transport/state`. Absent when the surface
/// is off or Logic has not connected to it; every value carries its age and a `stale` flag.
extension ResourceHandlers {
    static func oscEcho(router: ChannelRouter) async -> [String: Any]? {
        guard let osc = await router.channel(.osc) as? OSCChannel else { return nil }
        guard let text = await osc.echoSnapshot() else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    /// Never associate new feedback with the last strip seen before a page or bank change.
    static func oscStripEcho(_ echo: [String: Any], trackIndex: Int, name: String?) -> [String: Any]? {
        guard let name, !name.isEmpty, trackIndex >= 0, trackIndex < Int.max else { return nil }
        func current(_ field: Any?) -> Any? {
            guard let field = field as? [String: Any], field["stale"] as? Bool == false else { return nil }
            return field["value"]
        }
        func matchesNumber(_ row: [String: Any]) -> Bool {
            guard let n = current(row["track_number"]) as? NSNumber,
                  CFGetTypeID(n) != CFBooleanGetTypeID() else { return false }
            return Int(exactly: n.doubleValue) == trackIndex + 1
        }
        if let selected = echo["selected_strip"] as? [String: Any], matchesNumber(selected) {
            guard current(selected["name"]) as? String == name else { return nil }
            return ["source": "osc_echo", "selected": true, "strip": selected]
        }
        guard let bank = echo["bank"] as? [[String: Any]] else { return nil }
        let matches = bank.filter(matchesNumber)
        guard matches.count == 1, let entry = matches.first, current(entry["name"]) as? String == name else { return nil }
        return ["source": "osc_echo", "selected": false, "strip": entry]
    }
}
