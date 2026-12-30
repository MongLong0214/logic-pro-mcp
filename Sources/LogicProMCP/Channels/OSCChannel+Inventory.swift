import Foundation

/// #1906 Phase 2 (WP3): insert inventory and the echo cache the mixer and transport
/// resources read, all through Logic's TouchOSC surface (no click, no focus, no window).
///
/// Surface addresses used here, beyond the ones `OSCChannel` documents (rosasynthesiz/logic-pro-mcp
/// docs/osc.md and channels/osc.py, measured on Logic 12.3):
/// - `/3/sendnameN`, `/3/sendlevelN` (0…1) and `/3/sendvalN` (display) for send N in 1…8 of the
///   selected strip; `/3/trkvolval`, `/3/trkpanval` its volume and pan displays.
/// - `/1/play`, `/1/record`, `/1/cycle`, `/1/click` (0/1), `/1/bar`, `/1/time` (display text).
/// - `/1/tracknameN`, `/1/track#N`, `/1/volumeN`, `/1/select/1/N`, `/1/mute/1/N`, `/1/solo/1/N`
///   for the 8 strips of the current bank.
extension OSCChannel {
    static let sendSlotCount = 8

    // MARK: - plugin.get_inventory

    func getInventory(_ params: [String: String]) async -> ChannelResult {
        let operation = "logic_plugins.get_inventory"
        guard let raw = params["track"] ?? params["track_index"] ?? params["index"],
              let track = Int(raw), track >= 0 else {
            return refuse(operation, "missing or invalid 'track' (expected Int >= 0)")
        }
        if let refusal = await preflight(operation, params, write: false, project: false) { return refusal }
        let project = await host.project()
        guard let selected = await selectTrack(index: track, expectedName: params["expected_track_name"]) else {
            return refuse(operation, selectionRefusal ?? "the surface could not be proved to have track \(track) selected")
        }
        await showPage(3)
        var names: [String?] = []
        var active: [Double?] = []
        for slot in 0..<Self.insertSlotCount {
            // Untrimmed text: an empty slot is "" (Logic's "--" is folded on receipt), which `latestText` folds into "not reported".
            names.append(await link.latest("/3/insertname\(slot + 1)")?.arguments.first?.text)
            active.append(await latestNumber(Self.insertBypassAddress(slot: slot)))
        }
        guard let items = Self.inventoryItems(names: names, bypassActive: active) else {
            return refuse(operation, "Logic has not reported every insert of '\(selected.name)', or its bypass grid disagrees with the names")
        }
        var extras: [String: Any] = [
            "operation": operation,
            "track": track,
            "track_name": selected.name,
            // The surface does not say which Mixer strip this is; it says which track.
            "mixer_strip_index": NSNull(),
            "surface_track_number": selected.number,
            "plugins_source": "osc",
            "plugins_fetched_at": ISO8601DateFormatter.cacheFormatter.string(from: Date()),
            "plugins_unknown_reason": NSNull(),
            "complete": true,
            "plugins": items,
            "verify_source": "osc_echo",
            "write_attempted": false,
        ]
        if let project, await host.project() == project {
            extras.merge(AccessibilityChannel.inventoryProjectFields(project)) { _, new in new }
        } else if let path = await host.frontDocumentPath(), !path.isEmpty {
            extras["project_file_path"] = path
        }
        return .success(HonestContract.encodeV2StateA(extras: extras))
    }

    /// The `plugins[]` items (same fields as the Accessibility inventory) for the surface's 12
    /// inserts. nil when any insert name is unreported, or when a bypass state Logic reported
    /// contradicts the name's `*` prefix: an inventory is either whole or not given.
    static func inventoryItems(names: [String?], bypassActive: [Double?]) -> [[String: Any]]? {
        guard names.count == insertSlotCount else { return nil }
        var items: [[String: Any]] = []
        for (slot, reported) in names.enumerated() {
            guard let reported else { return nil }
            let name = reported.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else {
                items.append(["insert": slot, "read_status": AXLogicProElements.SlotReadStatus.empty.rawValue, "occupied": false,
                              "name": NSNull(), "plugin_id": NSNull(), "bypassed": NSNull()])
                continue
            }
            let starred = name.hasPrefix("*")
            if slot < bypassActive.count, let active = bypassActive[slot], (active < 0.5) != starred { return nil }
            let plain = unbypassedName(name)
            items.append(["insert": slot, "read_status": AXLogicProElements.SlotReadStatus.occupiedReadable.rawValue,
                          "occupied": true, "name": plain,
                          "plugin_id": VerifiedPluginCatalog.pluginID(forObservedName: plain) ?? NSNull(),
                          "bypassed": starred])
        }
        return items
    }

    // MARK: - Echo cache for logic://mixer* and logic://transport/state

    /// What Logic last sent this surface for transport, the current bank and the selected strip.
    /// nil when the surface is not connected: no stale cache is published as a reading.
    /// Returned as JSON text so it can leave the actor.
    func echoSnapshot(now: Date? = nil) async -> String? {
        guard (await healthCheck()).available, !feedbackPending else { return nil }
        guard let values = await link.resourceValues(Self.echoAddresses), !feedbackPending else { return nil }
        let snapshot = Self.echoSnapshot(values, maxAgeMs: host.echoMaxAgeMs, now: now ?? Date())
        guard let data = try? JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // A hidden header can omit the sliders. Read page 3 without moving
    // selection, and require the display echo to postdate the MCU packet.
    func selectedMixerReading(track: Int, pan: Bool, since: Date) async -> Double? {
        let field = pan ? "/3/trkpanval" : "/3/trkvolval"
        let addresses = ["/3/trackname", "/3/track#", field]
        guard (await healthCheck()).available, !feedbackPending,
              let headers = await host.trackNames(), let name = headers[track], !name.isEmpty,
              headers.values.filter({ $0 == name }).count == 1,
              let page = await link.resourceValues(addresses), page.count == addresses.count,
              page["/3/trackname"]?.arguments.first?.text == name,
              let number = page["/3/track#"]?.arguments.first, Self.trackNumber(number) == track + 1,
              let echo = page[field], echo.receivedAt > since, let text = echo.arguments.first?.text,
              let value = AccessibilityChannel.level(text) else { return nil }
        let now = Date()
        for item in page.values {
            let age = now.timeIntervalSince(item.receivedAt) * 1000
            guard age >= 0, age <= Double(host.echoMaxAgeMs) else { return nil }
        }
        if !pan { return value }
        guard (-64...63).contains(value), value.rounded() == value else { return nil }
        return value / (value < 0 ? 64 : 63)
    }

    static let echoAddresses: [String] = {
        var list = ["/1/play", "/1/record", "/1/cycle", "/1/click", "/1/bar", "/1/time",
                    "/3/trackname", "/3/track#", "/3/trkvolval", "/3/trkpanval"]
        for n in 1...8 {
            list += ["/1/trackname\(n)", "/1/track#\(n)", "/1/volume\(n)", "/1/select/1/\(n)",
                     "/1/mute/1/\(n)", "/1/solo/1/\(n)"]
        }
        for n in 1...sendSlotCount { list += ["/3/sendname\(n)", "/3/sendlevel\(n)", "/3/sendval\(n)"] }
        return list
    }()

    /// Pure: builds the published echo block. Every value carries its age. Logic sends an address only
    /// while its page is shown, so a value older than `maxAgeMs` says nothing about now: `value` is
    /// null then, `stale` is true and what Logic last sent moves to `last_value`.
    static func echoSnapshot(_ values: [String: OSCEcho], maxAgeMs: Int, now: Date) -> [String: Any] {
        func entry(_ address: String, flag: Bool = false) -> Any {
            guard let echo = values[address], let argument = echo.arguments.first else { return NSNull() }
            let age = Int(now.timeIntervalSince(echo.receivedAt) * 1_000)
            let value: Any
            if address.hasPrefix("/3/track#") || address.hasPrefix("/1/track#") {
                guard let number = trackNumber(argument) else { return NSNull() }
                value = number
            } else if flag {
                guard let number = argument.number, number == 0 || number == 1 else { return NSNull() }
                value = number == 1
            } else if let number = argument.number { value = number }
            else if let text = argument.text { value = text }
            else { value = NSNull() }
            return echo.receivedAt > now || age > maxAgeMs ? ["value": NSNull(), "last_value": value, "age_ms": age, "stale": true]
                : ["value": value, "age_ms": age, "stale": false]
        }
        let transport: [String: Any] = [
            "playing": entry("/1/play", flag: true), "recording": entry("/1/record", flag: true),
            "cycle": entry("/1/cycle", flag: true), "metronome": entry("/1/click", flag: true),
            "bar": entry("/1/bar"), "time": entry("/1/time"),
        ]
        var bank: [[String: Any]] = []
        for n in 1...8 where values["/1/trackname\(n)"] != nil {
            bank.append(["bank_strip": n, "name": entry("/1/trackname\(n)"), "track_number": entry("/1/track#\(n)"),
                         "volume_norm": entry("/1/volume\(n)"), "selected": entry("/1/select/1/\(n)", flag: true),
                         "mute": entry("/1/mute/1/\(n)", flag: true), "solo": entry("/1/solo/1/\(n)", flag: true)])
        }
        var sends: [[String: Any]] = []
        for n in 1...sendSlotCount {
            // A send is there when it shows a level; one to the stereo output has no name.
            guard ["/3/sendname\(n)", "/3/sendval\(n)"].contains(where: {
                !(values[$0]?.arguments.first?.text ?? "").trimmingCharacters(in: .whitespaces).isEmpty
            }) else { continue }
            sends.append(["ordinal": n - 1, "name": entry("/3/sendname\(n)"),
                          "level_norm": entry("/3/sendlevel\(n)"), "level_display": entry("/3/sendval\(n)")])
        }
        let selected: [String: Any] = [
            "name": entry("/3/trackname"), "track_number": entry("/3/track#"),
            "volume_display": entry("/3/trkvolval"), "pan_display": entry("/3/trkpanval"), "sends": sends,
        ]
        return ["source": "osc_echo", "transport": transport, "bank": bank, "selected_strip": selected]
    }
}
