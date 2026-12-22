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

    /// The echo for one strip: the selected strip's block when the surface's selected track is this
    /// one (track number `trackIndex + 1` and, when both are known, the same name), else the bank
    /// entry with that track number. nil when the surface reports nothing for it.
    static func oscStripEcho(_ echo: [String: Any], trackIndex: Int, name: String?) -> [String: Any]? {
        // Which strip an entry is about may rest on what Logic last sent; its values say `stale`.
        func value(_ field: Any?) -> Any? {
            guard let field = field as? [String: Any] else { return nil }
            return field["last_value"] ?? field["value"]
        }
        func number(_ field: Any?) -> Int? { (value(field) as? Double).map { Int($0) } ?? (value(field) as? Int) }
        func agrees(_ field: Any?) -> Bool {
            guard let name, let shown = value(field) as? String else { return true }
            return shown == name
        }
        let wanted = trackIndex + 1
        if let selected = echo["selected_strip"] as? [String: Any],
           number(selected["track_number"]) == wanted, agrees(selected["name"]) {
            return ["source": "osc_echo", "selected": true, "strip": selected]
        }
        if let bank = echo["bank"] as? [[String: Any]],
           let entry = bank.first(where: { number($0["track_number"]) == wanted && agrees($0["name"]) }) {
            return ["source": "osc_echo", "selected": false, "strip": entry]
        }
        return nil
    }
}
