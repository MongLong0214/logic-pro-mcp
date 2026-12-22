import Foundation

/// #1906 Phase 2 (WP3): insert inventory, send level and the echo cache the mixer and transport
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
        guard let selected = await selectTrack(index: track, expectedName: nil) else {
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

    // MARK: - mixer.set_send_level_verified

    func setSendLevel(_ params: [String: String]) async -> ChannelResult {
        let operation = "mixer.set_send_level_verified"
        guard let ordinal = params["ordinal"].flatMap(Int.init), (0..<Self.sendSlotCount).contains(ordinal),
              let target = params["level_db"].flatMap(Self.sendLevel) else {
            return refuse(operation, "ordinal 0…7 and a numeric level_db (or -∞) are required")
        }
        let expected = params["expected_current"].flatMap(Self.sendLevel)
        if params["expected_current"] != nil, expected == nil {
            return refuse(operation, "expected_current is not a level")
        }
        if let refusal = await preflight(operation, params, write: false, project: false) { return refusal }
        guard let strip = await host.boundStrip() else {
            return refuse(operation, "the bound Mixer strip's name could not be read")
        }
        guard let slots = await host.boundSends() else {
            return refuse(operation, "the sends of '\(strip.name)' could not be read in the Mixer")
        }
        guard let slot = slots.first(where: { $0.ordinal == ordinal }), slot.state != .observedEmpty else {
            return refuse(operation, "send \(ordinal) on '\(strip.name)' is empty")
        }
        guard let selected = await selectTrack(index: nil, expectedName: strip.name) else {
            return refuse(operation, selectionRefusal ?? "the selected track could not be proved to be '\(strip.name)'")
        }
        await showPage(3)
        var shown: [Int: Double] = [:]
        for n in 1...Self.sendSlotCount {
            if let level = await latestText("/3/sendval\(n)").flatMap(OSCDisplayValue.number) { shown[n] = level }
        }
        guard let n = Self.surfaceSend(of: slot, among: slots, shown: shown) else {
            return refuse(operation, "send \(ordinal) on '\(selected.name)' could not be told apart on the surface: "
                + "it shows \(shown.count) send(s), and not exactly one at \(slot.levelDescription ?? "an unread level")")
        }
        let control = "/3/sendlevel\(n)", display = "/3/sendval\(n)"
        // A send to the stereo output has no name on the surface.
        let identity: [String: Any] = ["track_name": selected.name, "send_ordinal": ordinal, "surface_send": n,
                                       "send_name": await latestText("/3/sendname\(n)") ?? NSNull()]
        guard let currentText = await latestText(display), let current = OSCDisplayValue.number(currentText) else {
            return refuse(operation, "Logic has not reported the level of send \(ordinal)")
        }
        if let expected, !Self.sameLevel(expected, current) {
            return .error(HonestContract.encodeStateC(error: .staleSnapshot,
                hint: "send \(ordinal) reads \(currentText), not the expected \(params["expected_current"] ?? "")",
                extras: ["operation": operation, "channel": ChannelID.osc.rawValue, "target_identity": identity,
                         "write_attempted": false, "observed_display": currentText]))
        }
        guard let startNorm = await latestNumber(control) else {
            return refuse(operation, "Logic has not reported the level control of send \(ordinal)")
        }
        let result = target.isFinite
            ? await drive(operation: operation, control: control, display: display, target: target,
                          tolerance: 0.05, unit: "dB", identity: identity)
            : await silenceSend(operation, control: control, display: display, identity: identity, currentText: currentText)
        guard result.isSuccess else { return result }
        // Equal levels singled the surface send out, and equal levels can be a coincidence. The Mixer
        // decides whose send was written: the addressed one shows the new level, the others are as before.
        if await mixerSends({ after in
            after.count == slots.count && zip(slots, after).allSatisfy { old, new in
                old.ordinal == ordinal
                    ? new.ordinal == ordinal && new.levelDescription.flatMap(OSCDisplayValue.number).map { Self.sameLevel($0, target) } == true
                    : new == old
            }
        }) {
            return .success(Self.merging(["mixer_send_confirmed": true], into: result.message))
        }
        let before = await link.sequence()
        _ = await link.send(control, [.float(Float(startNorm))])
        _ = await link.echo(control, after: before, timeoutMs: host.echoTimeoutMs)
        await quiet(after: before)
        let detail = "wrong send slot: surface send \(n) took the level, but the Mixer does not show it on send \(ordinal) alone"
        guard await latestText(display) == currentText, await mixerSends({ $0 == slots }) else {
            return unconfirmed(operation, identity: identity, detail: detail + "; the start levels could not be proved restored")
        }
        return mismatch(operation, identity: identity, detail: detail, restored: true)
    }

    /// Whether the strip's Mixer sends come to satisfy `holds`, read through AX for at most 1 s.
    private func mixerSends(_ holds: ([SendSlotObservation]) -> Bool) async -> Bool {
        let deadline = await link.milliseconds() + 1_000
        while true {
            if let sends = await host.boundSends(), holds(sends) { return true }
            if await link.milliseconds() >= deadline { return false }
            await link.pause(milliseconds: 25)
        }
    }

    /// The surface's number for a Mixer send slot. The surface numbers occupied sends only, while the
    /// Mixer's ordinal counts empty slots too, so the number is not derived from it: both must show
    /// the same count of sends, and exactly one on the surface the level the Mixer shows for this one.
    static func surfaceSend(of slot: SendSlotObservation, among slots: [SendSlotObservation], shown: [Int: Double]) -> Int? {
        guard slots.filter({ $0.state != .observedEmpty }).count == shown.count,
              let level = slot.levelDescription.flatMap(OSCDisplayValue.number) else { return nil }
        let matches = shown.filter { sameLevel($0.value, level) }.map(\.key)
        return matches.count == 1 ? matches[0] : nil
    }

    /// -∞ is the control's bottom: one write of 0 and the display must then read -∞.
    private func silenceSend(_ operation: String, control: String, display: String, identity: [String: Any],
                             currentText: String) async -> ChannelResult {
        let base: [String: Any] = ["requested": "-∞", "unit": "dB", "control_address": control, "display_address": display]
        if OSCDisplayValue.number(currentText) == -.infinity, await isFresh(display, since: operationStart) {
            return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: identity, extras: base
                .merging(["observed_display": currentText, "no_op": true, "write_attempted": false]) { $1 })))
        }
        let startNorm = await latestNumber(control)
        let before = await link.sequence()
        _ = await link.send(control, [.float(0)])
        let echo = await link.echo(control, after: before, timeoutMs: host.echoTimeoutMs)
        await quiet(after: before)
        guard echo != nil, let held = await latestNumber(control) else {
            return unconfirmed(operation, identity: identity, detail: "Logic did not echo the write to \(control)", extras: base)
        }
        guard held <= Self.controlEchoTolerance else {
            return unconfirmed(operation, identity: identity, detail: "\(control) was moved to \(held) by something else", extras: base)
        }
        guard let text = await latestText(display), OSCDisplayValue.number(text) == -.infinity else {
            if let startNorm {
                _ = await link.send(control, [.float(Float(startNorm))])
                await quiet(after: await link.sequence())
            }
            let after = await latestText(display)
            return mismatch(operation, identity: identity,
                            detail: "send display reads \(after ?? "nothing") after the bottom write",
                            restored: after == currentText, extras: base)
        }
        return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: identity, extras: base
            .merging(["observed_display": text, "write_attempted": true]) { $1 })))
    }

    /// `-∞`, `-inf` or a dB number (an optional `dB` suffix is accepted).
    static func sendLevel(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if ["-∞", "-inf", "-infinity"].contains(trimmed.lowercased()) { return -.infinity }
        let number = trimmed.lowercased().hasSuffix("db") ? String(trimmed.dropLast(2)).trimmingCharacters(in: .whitespaces) : trimmed
        guard let value = Double(number), value.isFinite else { return nil }
        return value
    }

    static func sameLevel(_ lhs: Double, _ rhs: Double) -> Bool {
        if lhs.isInfinite || rhs.isInfinite { return lhs == rhs }
        return abs(lhs - rhs) <= 0.05 + 1e-9
    }

    // MARK: - Echo cache for logic://mixer* and logic://transport/state

    /// What Logic last sent this surface for transport, the current bank and the selected strip.
    /// nil when the surface is not connected: no stale cache is published as a reading.
    /// Returned as JSON text so it can leave the actor.
    func echoSnapshot(now: Date = Date()) async -> String? {
        guard (await healthCheck()).available else { return nil }
        var values: [String: OSCEcho] = [:]
        for address in Self.echoAddresses {
            if let echo = await link.latest(address) { values[address] = echo }
        }
        let snapshot = Self.echoSnapshot(values, maxAgeMs: host.echoMaxAgeMs, now: now)
        guard let data = try? JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys]) else { return nil }
        return String(data: data, encoding: .utf8)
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
            if flag, let number = argument.number { value = number >= 0.5 }
            else if let number = argument.number { value = number }
            else if let text = argument.text { value = text }
            else { value = NSNull() }
            return age > maxAgeMs ? ["value": NSNull(), "last_value": value, "age_ms": age, "stale": true]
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
