@preconcurrency import ApplicationServices
import Foundation

/// #1906 Phase 2: plug-in parameters, Channel EQ bands and insert bypass through Logic's
/// TouchOSC control-surface plug-in, so they need no click, no plug-in window and no focus.
///
/// The surface acts on the SELECTED track. Every operation therefore proves, before it sends a
/// value, that the selected track, the insert and the parameter are the requested ones, from
/// what Logic itself reports. Anything it cannot prove is refused with `surface_not_applicable`
/// and nothing sent, and the router goes on to the Accessibility channel. A write is reported
/// only from the value Logic echoes back after it, never from the send.
///
/// Surface pages (fixed address map of Logic's TouchOSC plug-in, see #1906):
/// - `/2`: `slot+` / `slot-` move the plug-in focus along the selected strip's inserts.
/// - `/3`: the selected strip. `trackname`, `track#`, `track+`/`track-`, `insertnameN` and
///   `insertbypass/(13-N)/1` for insert N in 1…12 (a bypassed name echoes with a `*` prefix),
///   and the focused plug-in: `pluginname`, `page#`, `page+`/`page-`, 16 `parnameN` / `parN`
///   (0…1) / `valueN` (display) slots.
/// - `/4`: the selected strip's Channel EQ: per band `<b>frq`, `<b>q` and gain, each with a
///   `…val` display address.
actor OSCChannel: Channel {
    nonisolated let id: ChannelID = .osc

    struct Host: Sendable {
        /// The surface is opt-in: it advertises a Bonjour service and opens a UDP port.
        var enabled: @Sendable () -> Bool
        /// Arrange track names by header index (AX read, no focus or click).
        var trackNames: @Sendable () async -> [Int: String]?
        /// Name and occupied insert names (by physical slot index) of the strip bound by the
        /// dispatcher in `AXMixerStripBinding.current` (AX read).
        var boundStrip: @Sendable () async -> (name: String, inserts: [Int: String])?
        var frontDocumentPath: @Sendable () async -> String?
        var enable: @Sendable () -> Void
        /// Wait after a page switch for Logic's page push.
        var pageSettleMs: Int
        var echoTimeoutMs: Int

        static let enableMarker: URL = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LogicProMCP/osc-surface-enabled")

        static let production = Host(
            enabled: {
                ProcessInfo.processInfo.environment["LOGIC_MCP_OSC_SURFACE"] == "1"
                    || FileManager.default.fileExists(atPath: enableMarker.path)
            },
            trackNames: { AXLogicProElements.trackNames() },
            boundStrip: {
                guard let binding = AXMixerStripBinding.current,
                      let name = AXPluginInstanceIdentity.stripName(binding.strip, runtime: .production),
                      let slots = AXLogicProElements.pluginSlots(in: binding.strip) else { return nil }
                return (name, Dictionary(slots.map { ($0.index, $0.name) }) { first, _ in first })
            },
            frontDocumentPath: { await AppleScriptChannel.currentDocumentPath() },
            enable: {
                try? FileManager.default.createDirectory(
                    at: enableMarker.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: enableMarker.path, contents: Data())
            },
            pageSettleMs: 450,
            echoTimeoutMs: 800
        )
    }

    static let insertSlotCount = 12
    static let parameterSlotCount = 16
    private static let parameterPageLimit = 8

    private let link: any OSCSurfaceLink
    private let host: Host
    private var started = false
    private var startFailure: String?
    private var page: Int?
    private var lastEchoText: String?

    init(link: any OSCSurfaceLink = UDPOSCSurface(), host: Host = .production) {
        self.link = link
        self.host = host
    }

    // MARK: - Channel

    func start() async throws {
        guard host.enabled() else { return }
        await startLink()
    }

    func stop() async {
        guard started else { return }
        await link.stop()
        started = false
    }

    func healthCheck() async -> ChannelHealth {
        guard started else {
            return .unavailable(startFailure ?? "OSC surface not set up (logic_system setup_control_surface surface=osc)")
        }
        guard await link.isConnected() else {
            return .unavailable("OSC surface advertised but Logic has not connected to it")
        }
        return .healthy(detail: "OSC surface connected")
    }

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        switch operation {
        case "plugin.set_eq_band_verified": return await setEQBand(params)
        case "plugin.set_param_verified": return await setParameter(params)
        case "plugin.set_bypass_verified": return await setBypass(params)
        default:
            return refuse(operation, "OSC does not carry \(operation)")
        }
    }

    // MARK: - Setup

    enum SetupOutcome: Equatable, Sendable {
        case connected(messages: UInt64)
        case waitingForConnect
        case failed(String)
    }

    /// Enables the surface (persisted), advertises it and presses a view-only control until Logic
    /// answers. The first time, Logic asks "OSC app … wants to connect" and someone must click
    /// Connect once; after that Logic re-binds by itself.
    func setUp(timeoutMs: Int = 20_000) async -> SetupOutcome {
        host.enable()
        await startLink()
        guard started else { return .failed(startFailure ?? "OSC surface did not start") }
        let before = await link.sequence()
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1_000)
        while Date() < deadline {
            // bank- is view-only, and a no-op at the first bank; a press is what raises the alert.
            _ = await link.send("/1/bank-", [.float(1)])
            for _ in 0..<15 {
                let now = await link.sequence()
                if now > before { return .connected(messages: now - before) }
                await link.pause(milliseconds: 100)
            }
        }
        return .waitingForConnect
    }

    private func startLink() async {
        guard !started else { return }
        do {
            try await link.start()
            started = true
            startFailure = nil
        } catch {
            startFailure = "OSC surface failed to start: \(error.localizedDescription)"
            Log.warn(startFailure ?? "", subsystem: "osc")
        }
    }

    // MARK: - Channel EQ band

    private func setEQBand(_ params: [String: String]) async -> ChannelResult {
        let operation = "logic_plugins.set_eq_band_verified"
        guard let track = params["track"].flatMap(Int.init), track >= 0,
              let insert = params["insert"].flatMap(Int.init), insert >= 0,
              let band = params["band"], let parameter = params["parameter"],
              let value = params["value"].flatMap(Double.init), value.isFinite,
              let entry = ChannelEQBandCatalog.parameter(bandName: band, parameterName: parameter),
              let unit = entry.displayUnit, params["unit"] == unit,
              let addresses = Self.eqAddresses(band: entry.bandName, parameter: entry.parameterName) else {
            return refuse(operation, "only Hz, dB and Q values of a named Channel EQ band are set through OSC")
        }
        if let refusal = await modeAndPathRefusal(operation, params) { return refusal }
        let channelEQ = "logic.stock.effect.channel_eq"
        guard let trackName = await selectTrack(index: track, expectedName: params["expected_track_name"]) else {
            return refuse(operation, "the selected track could not be proved to be track \(track)")
        }
        guard await insertHolds(pluginID: channelEQ, at: insert, uniquely: true) else {
            return refuse(operation, "insert \(insert) is not the only Channel EQ on '\(trackName)'")
        }
        await showPage(4)
        guard await latestText("/4/trackname") == trackName else {
            return refuse(operation, "the Channel EQ page does not show '\(trackName)'")
        }
        let identity: [String: Any] = [
            "track_index": track, "track_name": trackName, "insert_index": insert,
            "plugin_id": channelEQ, "band": entry.bandName, "parameter": entry.parameterName,
        ]
        return await drive(operation: operation, control: addresses.control, display: addresses.display,
                           target: value, tolerance: 0, unit: unit, identity: identity)
    }

    /// Control and display addresses on page 4. Gain is `/4/gain/<band-1>`, and the first peak
    /// names its Q `lowq` / `loqval` where every other band uses `<b>q` / `<b>qval`.
    static func eqAddresses(band: String, parameter: String) -> (control: String, display: String)? {
        let prefixes = ["Low Cut": "hpf", "Low Shelf": "loslv", "Peak 1": "lo", "Peak 2": "lomid",
                        "Peak 3": "himid", "Peak 4": "hi", "High Shelf": "hislv", "High Cut": "lpf"]
        let ordinals = ["Low Cut": 1, "Low Shelf": 2, "Peak 1": 3, "Peak 2": 4, "Peak 3": 5,
                        "Peak 4": 6, "High Shelf": 7, "High Cut": 8]
        guard let prefix = prefixes[band], let ordinal = ordinals[band] else { return nil }
        switch parameter {
        case "Frequency":
            return ("/4/\(prefix)frq", "/4/\(prefix)frqval")
        case "Q":
            return prefix == "lo" ? ("/4/lowq", "/4/loqval") : ("/4/\(prefix)q", "/4/\(prefix)qval")
        case "Gain":
            guard (2...7).contains(ordinal) else { return nil }
            return ("/4/gain/\(ordinal - 1)", "/4/\(prefix)gainval")
        default:
            return nil
        }
    }

    // MARK: - Plug-in parameter

    private func setParameter(_ params: [String: String]) async -> ChannelResult {
        let operation = "logic_plugins.set_param_verified"
        guard let track = params["track"].flatMap(Int.init), track >= 0,
              let insert = params["insert"].flatMap(Int.init), insert >= 0,
              let value = params["value"].flatMap(Double.init), value.isFinite,
              let pluginID = params["plugin"].flatMap(VerifiedPluginCatalog.canonicalPluginID(from:)),
              let paramKey = params["param"].flatMap({ VerifiedPluginCatalog.canonicalParamKey(pluginID: pluginID, alias: $0) }),
              let metadata = VerifiedPluginCatalog.productionEntryLookup(pluginID)?
                .parameters.first(where: { $0.id == paramKey }),
              let tolerance = metadata.tolerance,
              let unit = metadata.unit, Self.displayUnits.contains(unit),
              (params["unit"] ?? unit) == unit else {
            return refuse(operation, "the parameter has no display unit and tolerance OSC can read back")
        }
        if let refusal = await modeAndPathRefusal(operation, params) { return refusal }
        guard let trackName = await selectTrack(index: track, expectedName: params["expected_track_name"]) else {
            return refuse(operation, "the selected track could not be proved to be track \(track)")
        }
        guard await insertHolds(pluginID: pluginID, at: insert, uniquely: true) else {
            return refuse(operation, "insert \(insert) is not the only \(pluginID) on '\(trackName)'")
        }
        guard await focusPlugin(pluginID) else {
            return refuse(operation, "the surface's plug-in focus could not be moved to insert \(insert)")
        }
        let names = OSCParameterNames.names(pluginID: pluginID, paramKey: paramKey, displayName: metadata.displayName)
        guard let slot = await findParameterSlot(names: names) else {
            return refuse(operation, "no surface parameter named \(names) on \(pluginID)")
        }
        let identity: [String: Any] = [
            "track_index": track, "track_name": trackName, "insert_index": insert,
            "plugin_id": pluginID, "param": paramKey, "surface_parameter_slot": slot,
        ]
        return await drive(operation: operation, control: "/3/par\(slot)", display: "/3/value\(slot)",
                           target: value, tolerance: tolerance, unit: unit, identity: identity)
    }

    /// Units Logic renders as a number the surface shows; normalized, index and raw AX units
    /// have no OSC display to compare with.
    static let displayUnits: Set<String> = ["dB", "Hz", "ms", "%", "Q", "ratio", ":1"]

    private func focusPlugin(_ pluginID: String) async -> Bool {
        await showPage(3)
        for direction in ["/2/slot+", "/2/slot-"] {
            for _ in 0...Self.insertSlotCount {
                if let name = await latestText("/3/pluginname"), Self.pluginID(forSurfaceName: name) == pluginID {
                    return true
                }
                await showPage(2)
                let before = await link.sequence()
                _ = await link.send(direction, [.float(1)])
                await showPage(3)
                guard await link.echo("/3/pluginname", after: before, timeoutMs: host.echoTimeoutMs) != nil else { break }
            }
        }
        return false
    }

    private func findParameterSlot(names: [String]) async -> Int? {
        let wanted = Set(names.map(Self.normalizedName))
        for _ in 0..<Self.parameterPageLimit {
            guard let page = await latestNumber("/3/page#"), page > 1 else { break }
            let before = await link.sequence()
            _ = await link.send("/3/page-", [.float(1)])
            guard await link.echo("/3/page#", after: before, timeoutMs: host.echoTimeoutMs) != nil else { return nil }
        }
        for _ in 0..<Self.parameterPageLimit {
            var hits: [Int] = []
            for slot in 1...Self.parameterSlotCount {
                if let name = await latestText("/3/parname\(slot)"), wanted.contains(Self.normalizedName(name)) {
                    hits.append(slot)
                }
            }
            if hits.count == 1 { return hits[0] }
            if hits.count > 1 { return nil }
            let before = await link.sequence()
            _ = await link.send("/3/page+", [.float(1)])
            guard await link.echo("/3/page#", after: before, timeoutMs: host.echoTimeoutMs) != nil else { return nil }
        }
        return nil
    }

    // MARK: - Insert bypass

    private func setBypass(_ params: [String: String]) async -> ChannelResult {
        let operation = "plugins.set_bypass_verified"
        guard let slot = params["slot"].flatMap(Int.init), (0..<Self.insertSlotCount).contains(slot),
              let desired = params["bypassed"].flatMap(Bool.init) else {
            return refuse(operation, "slot 0…11 and a Boolean bypassed are required")
        }
        guard let strip = await host.boundStrip() else {
            return refuse(operation, "the bound Mixer strip's name and inserts could not be read")
        }
        guard let trackName = await selectTrack(index: nil, expectedName: strip.name) else {
            return refuse(operation, "the selected track could not be proved to be '\(strip.name)'")
        }
        // The surface's insert names must equal the Mixer strip's, slot for slot: that ties the
        // surface's insert numbering to the physical slot the caller named.
        for index in 0..<Self.insertSlotCount {
            let surface = await latestText("/3/insertname\(index + 1)").map(Self.unbypassedName) ?? ""
            guard surface == (strip.inserts[index] ?? "") else {
                return refuse(operation, "the surface's inserts on '\(trackName)' differ from the Mixer strip's at slot \(index)")
            }
        }
        guard strip.inserts[slot] != nil else {
            return refuse(operation, "slot \(slot) on '\(trackName)' is empty")
        }
        let address = Self.insertBypassAddress(slot: slot)
        guard let active = await latestNumber(address) else {
            return refuse(operation, "the bypass state of slot \(slot) has not been reported by Logic")
        }
        let identity: [String: Any] = ["track_name": trackName, "slot": slot, "plugin_name": strip.inserts[slot] ?? ""]
        if (active < 0.5) == desired {
            return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: identity, extras: [
                "bypassed": desired, "no_op": true, "write_attempted": false,
            ])))
        }
        let before = await link.sequence()
        _ = await link.send(address, [.float(1)])
        guard let echo = await link.echo(address, after: before, timeoutMs: host.echoTimeoutMs * 2),
              let echoed = echo.arguments.first?.number else {
            return mismatch(operation, identity: identity, detail: "Logic did not echo the bypass of slot \(slot)", restored: nil)
        }
        let others = await otherInsertBypassEchoes(excluding: slot, after: before)
        guard (echoed < 0.5) == desired, others.isEmpty else {
            return mismatch(operation, identity: identity,
                            detail: "slot \(slot) echoed \(echoed); other slots changed: \(others)", restored: nil)
        }
        return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: identity, extras: [
            "bypassed": desired, "observed_active": echoed, "write_attempted": true,
        ])))
    }

    /// Physical insert slot `slot` (0-based; surface insert `slot + 1`) is column `12 - slot` of
    /// the surface's bypass grid: insert 1 echoes as `/3/insertbypass/12/1`.
    static func insertBypassAddress(slot: Int) -> String {
        "/3/insertbypass/\(insertSlotCount - slot)/1"
    }

    private func otherInsertBypassEchoes(excluding slot: Int, after sequence: UInt64) async -> [Int] {
        var changed: [Int] = []
        for other in 0..<Self.insertSlotCount where other != slot {
            if let echo = await link.latest(Self.insertBypassAddress(slot: other)), echo.sequence > sequence {
                changed.append(other)
            }
        }
        return changed
    }

    // MARK: - Target proof

    /// Selects the track named `expectedName` (or the header name at `index`) by stepping the
    /// surface's selection, and returns the name once the surface reports it. The name must be
    /// unique among the Arrange headers so a name match is the track itself.
    private func selectTrack(index: Int?, expectedName: String?) async -> String? {
        guard let headers = await host.trackNames() else { return nil }
        let name: String
        if let index {
            guard let header = headers[index] else { return nil }
            if let expectedName, expectedName != header { return nil }
            name = header
        } else {
            guard let expectedName else { return nil }
            name = expectedName
        }
        guard headers.values.filter({ $0 == name }).count == 1 else { return nil }
        await showPage(3)
        if await latestText("/3/trackname") == nil { await hopSelection() }
        if await latestText("/3/trackname") == name { return name }
        let wantedNumber = headers.first(where: { $0.value == name }).map { $0.key + 1 }
        let currentNumber = await latestNumber("/3/track#").map { Int($0) }
        var directions = ["/3/track+", "/3/track-"]
        if let wantedNumber, let currentNumber, wantedNumber < currentNumber { directions.reverse() }
        for direction in directions {
            var steps = 0
            while steps < headers.count {
                guard await step(direction) else { break }
                steps += 1
                if await latestText("/3/trackname") == name { return name }
            }
            // Walk back to where the search started before trying the other way.
            let back = direction == "/3/track+" ? "/3/track-" : "/3/track+"
            for _ in 0..<steps { _ = await step(back) }
        }
        return nil
    }

    private func step(_ address: String) async -> Bool {
        let before = await link.sequence()
        _ = await link.send(address, [.float(1)])
        return await link.echo("/3/track#", after: before, timeoutMs: host.echoTimeoutMs) != nil
    }

    /// Logic only sends values that changed since it last sent them to this device, so a fresh
    /// process can hold an empty cache. Moving the selection away and back makes Logic resend.
    private func hopSelection() async {
        if await step("/3/track+") {
            _ = await step("/3/track-")
        } else if await step("/3/track-") {
            _ = await step("/3/track+")
        }
    }

    /// The surface's insert at `insert` (0-based physical slot = surface insert `insert + 1`)
    /// resolves to `pluginID`, and, when `uniquely`, no other insert does.
    private func insertHolds(pluginID: String, at insert: Int, uniquely: Bool) async -> Bool {
        guard insert < Self.insertSlotCount else { return false }
        await showPage(3)
        var matches: [Int] = []
        for slot in 0..<Self.insertSlotCount {
            if let name = await latestText("/3/insertname\(slot + 1)"), Self.pluginID(forSurfaceName: name) == pluginID {
                matches.append(slot)
            }
        }
        return uniquely ? matches == [insert] : matches.contains(insert)
    }

    private func modeAndPathRefusal(_ operation: String, _ params: [String: String]) async -> ChannelResult? {
        // The Accessibility channel reports these refusals in their canonical form.
        guard params["mode"] == "duplicate_applyback",
              let expected = params["project_expected_path"], !expected.isEmpty,
              let observed = await host.frontDocumentPath(),
              AppleScriptChannel.projectPathsMatch(expected, observed) else {
            return refuse(operation, "mode or project path not proved for OSC")
        }
        return nil
    }

    // MARK: - Closed-loop write

    /// Moves `control` (0…1) until Logic's `display` reads `target` within `tolerance`.
    /// Starts from the current position and widens its step, so the parameter is never thrown to
    /// an extreme it does not need to reach. Every reading is an echo Logic sent after the write.
    private func drive(operation: String, control: String, display: String, target: Double,
                       tolerance: Double, unit: String, identity: [String: Any]) async -> ChannelResult {
        guard let startNorm = await latestNumber(control),
              let startText = await latestText(display),
              let startValue = OSCDisplayValue.number(startText) else {
            return refuse(operation, "Logic has not reported the current value of \(display)")
        }
        func within(_ value: Double) -> Bool { abs(value - target) <= tolerance + 1e-9 }
        var base: [String: Any] = [
            "requested": target, "unit": unit, "tolerance": tolerance,
            "control_address": control, "display_address": display,
        ]
        if within(startValue) {
            base["observed_display"] = startText
            base["observed_value"] = startValue
            base["no_op"] = true
            base["write_attempted"] = false
            return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: identity, extras: base)))
        }

        lastEchoText = nil
        /// Logic sends a display value only when it changed, so a write whose display did not
        /// move gets no echo; that reading is the cached value, marked `echoed: false`, and is
        /// never accepted as the result.
        func probe(_ norm: Double) async -> (text: String, value: Double, echoed: Bool)? {
            let clamped = min(1, max(0, norm))
            let before = await link.sequence()
            _ = await link.send(control, [.float(Float(clamped))])
            if let echo = await link.echo(display, after: before, timeoutMs: host.echoTimeoutMs),
               let text = echo.arguments.first?.text, let value = OSCDisplayValue.number(text) {
                lastEchoText = text
                return (text, value, true)
            }
            guard let text = await latestText(display), let value = OSCDisplayValue.number(text) else { return nil }
            return (text, value, false)
        }
        func fail(_ detail: String) async -> ChannelResult {
            // Put the control back where it was and prove it from the display.
            let restored = await probe(startNorm).map { $0.text == startText }
            return mismatch(operation, identity: identity, detail: detail, restored: restored, extras: base)
        }

        // Direction: the smallest step that changes the display.
        var rising: Bool?
        for delta in [0.01, 0.04, 0.15] {
            let signed = startNorm + delta <= 1 ? delta : -delta
            guard let reading = await probe(startNorm + signed) else { return await fail("no echo from \(display)") }
            if reading.value != startValue {
                rising = (reading.value > startValue) == (signed > 0)
                break
            }
        }
        guard let rising else { return await fail("\(display) did not move") }
        let upward = (target > startValue) == rising

        // Widen from the start until the target lies between two readings.
        var low = (norm: startNorm, value: startValue)
        var high: (norm: Double, value: Double)?
        var stepSize = 0.02
        while high == nil {
            let next = min(1, max(0, low.norm + (upward ? stepSize : -stepSize)))
            guard let reading = await probe(next) else { return await fail("no echo from \(display)") }
            if reading.echoed, within(reading.value) { return reached(operation, identity, base, reading.text, reading.value) }
            if (reading.value - target).sign != (low.value - target).sign {
                high = (next, reading.value)
            } else if next == 0 || next == 1 {
                return await fail("\(target) \(unit) is outside the range Logic reports")
            } else {
                low = (next, reading.value)
                stepSize *= 2
            }
        }
        guard var high else { return await fail("no bracket") }
        for _ in 0..<24 {
            let mid = (low.norm + high.norm) / 2
            guard let reading = await probe(mid) else { return await fail("no echo from \(display)") }
            if reading.echoed, within(reading.value) { return reached(operation, identity, base, reading.text, reading.value) }
            if (reading.value - target).sign == (low.value - target).sign {
                low = (mid, reading.value)
            } else {
                high = (mid, reading.value)
            }
            if abs(high.norm - low.norm) < 1e-6 { break }
        }
        return await fail("closest reading \(lastEchoText ?? "none") does not match \(target) \(unit)")
    }

    private func reached(_ operation: String, _ identity: [String: Any], _ base: [String: Any],
                         _ text: String, _ value: Double) -> ChannelResult {
        var extras = base
        extras["observed_display"] = text
        extras["observed_value"] = value
        extras["write_attempted"] = true
        return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: identity, extras: extras)))
    }

    // MARK: - Surface state

    private func showPage(_ number: Int) async {
        guard page != number else { return }
        _ = await link.send("/\(number)", [])
        page = number
        await link.pause(milliseconds: host.pageSettleMs)
    }

    private func latestText(_ address: String) async -> String? {
        guard let text = await link.latest(address)?.arguments.first?.text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func latestNumber(_ address: String) async -> Double? {
        guard let argument = await link.latest(address)?.arguments.first else { return nil }
        return argument.number ?? argument.text.flatMap(OSCDisplayValue.number)
    }

    static func unbypassedName(_ name: String) -> String {
        name.hasPrefix("*") ? String(name.dropFirst()) : name
    }

    static func pluginID(forSurfaceName name: String) -> String? {
        VerifiedPluginCatalog.pluginID(forObservedName: unbypassedName(name))
    }

    static func normalizedName(_ name: String) -> String {
        name.lowercased().filter { !$0.isWhitespace }
    }

    // MARK: - Envelopes

    private func stateAExtras(_ operation: String, identity: [String: Any], extras: [String: Any]) -> [String: Any] {
        var result = extras
        result["operation"] = operation
        result["target_identity"] = identity
        result["write_source"] = "osc_surface"
        result["verify_source"] = "osc_echo"
        return result
    }

    private func refuse(_ operation: String, _ detail: String) -> ChannelResult {
        .error(HonestContract.encodeStateC(
            error: .surfaceNotApplicable, hint: detail,
            extras: ["operation": operation, "channel": ChannelID.osc.rawValue, "write_attempted": false]
        ))
    }

    private func mismatch(_ operation: String, identity: [String: Any], detail: String, restored: Bool?,
                          extras: [String: Any] = [:]) -> ChannelResult {
        var fields = extras
        fields["operation"] = operation
        fields["channel"] = ChannelID.osc.rawValue
        fields["target_identity"] = identity
        fields["write_attempted"] = true
        fields["restored"] = restored ?? NSNull()
        return .error(HonestContract.encodeStateC(error: .readbackMismatch, hint: detail, extras: fields))
    }
}

/// The names Logic's surface shows for a catalog parameter. Logic abbreviates on control
/// surfaces, so a parameter missing here is matched by its catalog display name only, and
/// anything that matches no surface slot stays on the Accessibility channel.
enum OSCParameterNames {
    /// pluginID → paramKey → surface names. Add a row only from a live reading of `/3/parnameN`.
    static let measured: [String: [String: [String]]] = [:]

    static func names(pluginID: String, paramKey: String, displayName: String) -> [String] {
        (measured[pluginID]?[paramKey] ?? []) + [displayName]
    }
}
