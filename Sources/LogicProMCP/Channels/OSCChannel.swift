@preconcurrency import ApplicationServices
import Foundation

/// #1906 Phase 2: plug-in parameters, Channel EQ bands and insert bypass through Logic's
/// TouchOSC control-surface plug-in, so they need no click, no plug-in window and no focus.
///
/// The surface acts on the SELECTED track. Every operation proves, before it sends a value, that
/// the selected track, the insert and the parameter are the requested ones, from what Logic
/// itself reports. Anything it cannot prove is refused with `surface_not_applicable`; any
/// selection, plug-in focus or parameter page it moved is walked back, and the router goes on to
/// the Accessibility channel. A write is reported only from the value Logic echoes back after it,
/// never from the send.
///
/// Reading rules (#1911 review):
/// - Logic sends every address as its own datagram, de-duplicated against what it last sent.
///   After any action the channel waits for the action's own echo, then for a quiet window in
///   which nothing more arrives, so every message the action caused is in before anything is read.
/// - An identity reading (track name, plug-in name, parameter name) counts only when it arrived
///   after the action that should have changed it, and agrees with its sibling (the track name
///   must be the header at the reported track number).
/// - A value write counts only when Logic echoes the control value that was sent; a different
///   control value (automation, another surface, a late echo) is a conflict, never a success.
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

    struct ParameterSpec: Sendable {
        let displayName: String
        let unit: String
        let tolerance: Double
    }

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
        /// How long an action's own echo may take.
        var echoTimeoutMs: Int
        /// After an action's echo, no further message for this long means Logic has finished.
        var quietMs: Int = 40
        /// The longest Logic takes to send everything one action causes. A navigation step is not
        /// read before this has passed, so a late message from it cannot be taken for the next one's.
        var latencyBoundMs: Int = 120
        var disable: @Sendable () -> Void = {}
        /// Closes Logic's Control Surface Setup window if it is open (it opens when a new surface
        /// connects). nil: none was open; false: it did not close.
        var closeSetupWindow: @Sendable () -> Bool? = { nil }
        /// Whether Logic's Control Surface Setup window is open; one the user opened is left alone.
        var setupWindowOpen: @Sendable () -> Bool = { false }
        /// Catalog facts for a plug-in parameter OSC can read back: display unit and tolerance.
        var parameterSpec: @Sendable (_ pluginID: String, _ paramKey: String) -> ParameterSpec? = OSCChannel.catalogParameterSpec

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
            echoTimeoutMs: 800,
            quietMs: 150,
            latencyBoundMs: 300,
            disable: { try? FileManager.default.removeItem(at: enableMarker) },
            closeSetupWindow: {
                var runtime = ControlSurfaceSetup.Runtime.production()
                runtime.sleep = { Thread.sleep(forTimeInterval: $0) }
                return ControlSurfaceSetup.closeSetupWindowIfOpen(runtime: runtime)
            },
            setupWindowOpen: { ControlSurfaceSetup.setupWindowIsOpen(runtime: .production()) }
        )
    }

    /// Units Logic renders as a number the surface shows; normalized, index and raw AX units
    /// have no OSC display to compare with.
    static let displayUnits: Set<String> = ["dB", "Hz", "ms", "%", "Q", "ratio", ":1"]

    @Sendable static func catalogParameterSpec(pluginID: String, paramKey: String) -> ParameterSpec? {
        guard let metadata = VerifiedPluginCatalog.productionEntryLookup(pluginID)?
                .parameters.first(where: { $0.id == paramKey }),
              let tolerance = metadata.tolerance, let unit = metadata.unit, displayUnits.contains(unit) else {
            return nil
        }
        return ParameterSpec(displayName: metadata.displayName, unit: unit, tolerance: tolerance)
    }

    static let insertSlotCount = 12
    static let parameterSlotCount = 16
    private static let parameterPageLimit = 8
    /// A sent 0…1 control value and Logic's echo of it agree to this much.
    static let controlEchoTolerance = 0.005

    private let link: any OSCSurfaceLink
    private let host: Host
    private var started = false
    private var startFailure: String?
    /// Bringing the link up spawns ps, ipconfig and dns-sd; it runs beside the server's startup
    /// so `initialize` is never held behind it. Everything that needs the link awaits it.
    private var linkStart: Task<Void, Never>?
    private var page: Int?
    /// Inverse presses of every selection / focus / parameter-page move this operation made,
    /// in order, so a refusal can walk Logic back to where it was.
    private var undo: [(page: Int, address: String, echo: String)] = []
    /// A step that had to move went unanswered: where Logic's selection is cannot be proved.
    private var navigationUnproved = false
    /// Sequence number when the current operation started: a no-op is only read from after it.
    private var operationStart: UInt64 = 0
    private var closestReading: String?
    /// Sequence mark of the last plug-in focus move in this operation (operation start if none).
    private var focusMark: UInt64 = 0
    private var lastWriteAt: Int?

    init(link: any OSCSurfaceLink = UDPOSCSurface(), host: Host = .production) {
        self.link = link
        self.host = host
    }

    // MARK: - Channel

    func start() async throws {
        guard host.enabled() else { return }
        _ = beginLinkStart()
    }

    func stop() async {
        await linkStart?.value
        guard started else { return }
        await link.stop()
        started = false
    }

    func healthCheck() async -> ChannelHealth {
        await linkStart?.value
        guard started else {
            return .unavailable(startFailure ?? "OSC surface not set up (logic_system setup_control_surface surface=osc)")
        }
        guard await link.isConnected() else {
            return .unavailable("OSC surface advertised but Logic has not connected to it")
        }
        return .healthy(detail: "OSC surface connected")
    }

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        undo = []
        navigationUnproved = false
        operationStart = await link.sequence()
        focusMark = operationStart
        let result: ChannelResult
        switch operation {
        case "plugin.set_eq_band_verified": result = await setEQBand(params)
        case "plugin.set_param_verified": result = await setParameter(params)
        case "plugin.set_bypass_verified": result = await setBypass(params)
        default: return refuse(operation, "OSC does not carry \(operation)")
        }
        guard !result.isSuccess, !undo.isEmpty || navigationUnproved else { return result }
        // Anything but success hands Logic back as it was found: selection, plug-in focus and
        // parameter page. The report says whether that was proved.
        let restored = await walkBack() && !navigationUnproved
        guard restored else {
            // Logic may be left on another track, plug-in or page: nothing else may act on it.
            return .error(HonestContract.encodeStateC(error: .readbackUnavailable,
                hint: "The surface's selection, plug-in focus or page could not be proved restored after: \(result.message)",
                extras: ["operation": operation, "channel": ChannelID.osc.rawValue, "navigation_restored": false,
                         "fallback_unsafe": true, "write_attempted": true]))
        }
        return .error(Self.merging(["navigation_restored": true], into: result.message))
    }

    // MARK: - Setup

    enum SetupOutcome: Equatable, Sendable {
        /// `setupWindowClosed`: nil when Logic opened no Control Surface Setup window.
        case connected(messages: UInt64, setupWindowClosed: Bool?)
        case waitingForConnect
        case failed(String)
    }

    /// Enables the surface (persisted), advertises it and presses a view-only control until Logic
    /// answers. The first time, Logic asks once to connect the surface and someone must confirm
    /// it; after that Logic re-binds by itself.
    func setUp(timeoutMs: Int = 20_000) async -> SetupOutcome {
        host.enable()
        await startLink()
        guard started else { return .failed(startFailure ?? "OSC surface did not start") }
        let before = await link.sequence()
        let setupWindowWasOpen = host.setupWindowOpen()
        let deadline = await link.milliseconds() + timeoutMs
        while await link.milliseconds() < deadline {
            // bank- is view-only, and a no-op at the first bank; a press is what raises the alert.
            _ = await link.send("/1/bank-", [.float(1)])
            for _ in 0..<15 {
                let now = await link.sequence()
                if now > before {
                    // Logic opens its Control Surface Setup window for a newly connected surface;
                    // the setup that caused it closes it.
                    await link.pause(milliseconds: host.latencyBoundMs)
                    // Only a window this setup caused is closed; one the user had open stays.
                    return .connected(messages: now - before,
                                      setupWindowClosed: setupWindowWasOpen ? nil : host.closeSetupWindow())
                }
                await link.pause(milliseconds: 100)
            }
        }
        return .waitingForConnect
    }

    /// Turns the surface off: removes the persisted enable and closes the socket.
    func disable() async {
        host.disable()
        await stop()
    }

    private func startLink() async {
        await beginLinkStart().value
    }

    private func beginLinkStart() -> Task<Void, Never> {
        if let pending = linkStart { return pending }
        let task = Task { await self.bringUpLink() }
        linkStart = task
        return task
    }

    private func bringUpLink() async {
        defer { linkStart = nil }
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
        guard let selected = await selectTrack(index: track, expectedName: params["expected_track_name"]) else {
            return refuse(operation, "the selected track could not be proved to be track \(track)")
        }
        guard await insertHolds(pluginID: channelEQ, at: insert) else {
            return refuse(operation, "insert \(insert) is not the only Channel EQ on '\(selected.name)'")
        }
        let pageMark = await link.sequence()
        await showPage(4, force: true)
        await quiet(after: pageMark)
        guard await latestText("/4/trackname") == selected.name,
              await latestNumber("/4/track#").map({ Int($0) }) ?? selected.number == selected.number else {
            return refuse(operation, "the Channel EQ page does not show '\(selected.name)'")
        }
        let identity: [String: Any] = [
            "track_index": track, "track_name": selected.name, "insert_index": insert,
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
              let spec = host.parameterSpec(pluginID, paramKey),
              (params["unit"] ?? spec.unit) == spec.unit else {
            return refuse(operation, "the parameter has no display unit and tolerance OSC can read back")
        }
        if let refusal = await modeAndPathRefusal(operation, params) { return refusal }
        guard let selected = await selectTrack(index: track, expectedName: params["expected_track_name"]) else {
            return refuse(operation, "the selected track could not be proved to be track \(track)")
        }
        guard await insertHolds(pluginID: pluginID, at: insert) else {
            return refuse(operation, "insert \(insert) is not the only \(pluginID) on '\(selected.name)'")
        }
        guard await focusPlugin(pluginID) else {
            return refuse(operation, "the surface's plug-in focus could not be moved to insert \(insert)")
        }
        let names = OSCParameterNames.names(pluginID: pluginID, paramKey: paramKey, displayName: spec.displayName)
        guard let slot = await findParameterSlot(names: names) else {
            return refuse(operation, "no surface parameter named \(names) on \(pluginID)")
        }
        let identity: [String: Any] = [
            "track_index": track, "track_name": selected.name, "insert_index": insert,
            "plugin_id": pluginID, "param": paramKey, "surface_parameter_slot": slot,
        ]
        return await drive(operation: operation, control: "/3/par\(slot)", display: "/3/value\(slot)",
                           target: value, tolerance: spec.tolerance, unit: spec.unit, identity: identity)
    }

    /// Moves the surface's plug-in focus until Logic reports, after the move, the plug-in's name.
    private func focusPlugin(_ pluginID: String) async -> Bool {
        await showPage(3)
        if let name = await latestText("/3/pluginname"), Self.pluginID(forSurfaceName: name) == pluginID,
           await isFresh("/3/pluginname", since: operationStart) {
            return true
        }
        for (direction, inverse) in [("/2/slot+", "/2/slot-"), ("/2/slot-", "/2/slot+")] {
            var moved = 0
            for _ in 0..<Self.insertSlotCount {
                guard let mark = await press(direction, onPage: 2, waitingFor: "/3/pluginname", readOnPage: 3) else { break }
                focusMark = mark
                moved += 1
                undo.append((2, inverse, "/3/pluginname"))
                if let name = await latestText("/3/pluginname"), await isFresh("/3/pluginname", since: mark),
                   Self.pluginID(forSurfaceName: name) == pluginID {
                    return true
                }
            }
            for _ in 0..<moved {
                let mark = await press(inverse, onPage: 2, waitingFor: "/3/pluginname", readOnPage: 3)
                if let mark { focusMark = mark }
                undo.removeLast()
                if let mark, let name = await latestText("/3/pluginname"), await isFresh("/3/pluginname", since: mark),
                   Self.pluginID(forSurfaceName: name) == pluginID {
                    return true
                }
            }
        }
        return false
    }

    /// Finds the one parameter slot named `names` on the focused plug-in. Names are read only from
    /// messages Logic sent after the last page move, once that page has finished arriving.
    private func findParameterSlot(names: [String]) async -> Int? {
        let wanted = Set(names.map(Self.normalizedName))
        // Names are read only after the last focus move: the previous plug-in's names do not count.
        var pageMark = focusMark
        for _ in 0..<Self.parameterPageLimit {
            guard let current = await latestNumber("/3/page#"), current > 1 else { break }
            guard let mark = await press("/3/page-", onPage: 3, waitingFor: "/3/page#", readOnPage: 3) else { return nil }
            undo.append((3, "/3/page+", "/3/page#"))
            pageMark = mark
        }
        for index in 0..<Self.parameterPageLimit {
            var hits: [Int] = []
            var stale = false
            for slot in 1...Self.parameterSlotCount {
                guard let name = await latestText("/3/parname\(slot)"), wanted.contains(Self.normalizedName(name)) else { continue }
                if await isFresh("/3/parname\(slot)", since: pageMark) { hits.append(slot) } else { stale = true }
            }
            // A matching name that Logic did not send for this page may be the previous page's.
            if stale { return nil }
            if hits.count == 1 { return hits[0] }
            if hits.count > 1 || index == Self.parameterPageLimit - 1 { return nil }
            guard let mark = await press("/3/page+", onPage: 3, waitingFor: "/3/page#", readOnPage: 3) else { return nil }
            undo.append((3, "/3/page-", "/3/page#"))
            pageMark = mark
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
        guard let selected = await selectTrack(index: nil, expectedName: strip.name) else {
            return refuse(operation, "the selected track could not be proved to be '\(strip.name)'")
        }
        // The surface's insert names must equal the Mixer strip's, slot for slot: that ties the
        // surface's insert numbering to the physical slot the caller named.
        for index in 0..<Self.insertSlotCount {
            let surface = await latestText("/3/insertname\(index + 1)").map(Self.unbypassedName) ?? ""
            guard surface == (strip.inserts[index] ?? "") else {
                return refuse(operation, "the surface's inserts on '\(selected.name)' differ from the Mixer strip's at slot \(index)")
            }
        }
        guard strip.inserts[slot] != nil else {
            return refuse(operation, "slot \(slot) on '\(selected.name)' is empty")
        }
        let address = Self.insertBypassAddress(slot: slot)
        guard let active = await latestNumber(address) else {
            return refuse(operation, "the bypass state of slot \(slot) has not been reported by Logic")
        }
        let identity: [String: Any] = ["track_name": selected.name, "slot": slot, "plugin_name": strip.inserts[slot] ?? ""]
        if (active < 0.5) == desired {
            // Only a state Logic sent during this operation proves the no-op.
            guard await isFresh(address, since: operationStart) else {
                return refuse(operation, "slot \(slot)'s bypass state was not reported during this operation")
            }
            return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: identity, extras: [
                "bypassed": desired, "no_op": true, "write_attempted": false,
            ])))
        }
        let others = await bypassStates(excluding: slot)
        let before = await link.sequence()
        _ = await link.send(address, [.float(1)])
        let echo = await link.echo(address, after: before, timeoutMs: host.echoTimeoutMs * 2)
        // Let every message the press caused arrive before anything is compared.
        await quiet(after: before)
        guard echo != nil, let now = await latestNumber(address) else {
            // The press may still land. Trying Accessibility now could toggle it a second time.
            return unconfirmed(operation, identity: identity,
                               detail: "Logic did not echo the bypass of slot \(slot); the press may still take effect")
        }
        let changed = await bypassStates(excluding: slot).filter { others[$0.key] != $0.value }.keys.sorted()
        guard changed.isEmpty else {
            return .error(HonestContract.encodeStateC(error: .unexpectedSideEffect,
                hint: "other insert slots changed while slot \(slot) was pressed: \(changed)",
                extras: ["operation": operation, "channel": ChannelID.osc.rawValue, "target_identity": identity,
                         "write_attempted": true, "fallback_unsafe": true]))
        }
        guard (now < 0.5) == desired else {
            if (now < 0.5) == (active < 0.5) {
                // Logic reports the state it had before: nothing changed, Accessibility may try.
                return mismatch(operation, identity: identity, detail: "slot \(slot) stayed \(now)", restored: true)
            }
            return unconfirmed(operation, identity: identity, detail: "slot \(slot) reported \(now)")
        }
        return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: identity, extras: [
            "bypassed": desired, "observed_active": now, "write_attempted": true,
        ])))
    }

    /// Physical insert slot `slot` (0-based; surface insert `slot + 1`) is column `12 - slot` of
    /// the surface's bypass grid: insert 1 echoes as `/3/insertbypass/12/1`.
    static func insertBypassAddress(slot: Int) -> String {
        "/3/insertbypass/\(insertSlotCount - slot)/1"
    }

    private func bypassStates(excluding slot: Int) async -> [Int: Double] {
        var states: [Int: Double] = [:]
        for other in 0..<Self.insertSlotCount where other != slot {
            states[other] = await latestNumber(Self.insertBypassAddress(slot: other)) ?? -1
        }
        return states
    }

    // MARK: - Target proof

    /// Selects the track named `expectedName` (or the header name at `index`) by stepping the
    /// surface's selection. A position counts only when Logic sent the track name after that step
    /// and it is the header at the track number Logic reports with it. The name must be unique
    /// among the Arrange headers so a name match is the track itself.
    private func selectTrack(index: Int?, expectedName: String?) async -> (name: String, number: Int)? {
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
        guard headers.values.filter({ $0 == name }).count == 1,
              let wantedNumber = headers.first(where: { $0.value == name }).map({ $0.key + 1 }) else { return nil }
        func landed(since mark: UInt64) async -> Bool {
            guard await latestText("/3/trackname") == name, await isFresh("/3/trackname", since: mark),
                  let number = await latestNumber("/3/track#").map({ Int($0) }) else { return false }
            return number == wantedNumber && headers[number - 1] == name
        }
        let mark = await link.sequence()
        await showPage(3, force: true)
        await quiet(after: mark)
        if await landed(since: operationStart) { return (name, wantedNumber) }
        let currentNumber = await latestNumber("/3/track#").map { Int($0) }
        if currentNumber == wantedNumber {
            // Probably already there, but Logic did not resend what it sent before: step away and
            // back so the name arrives fresh.
            for (away, back) in [("/3/track+", "/3/track-"), ("/3/track-", "/3/track+")] {
                guard await press(away, onPage: 3, waitingFor: "/3/track#", readOnPage: 3) != nil else { continue }
                undo.append((3, back, "/3/track#"))
                guard let backMark = await press(back, onPage: 3, waitingFor: "/3/track#", readOnPage: 3) else { break }
                undo.append((3, away, "/3/track#"))
                if await landed(since: backMark) { return (name, wantedNumber) }
                break
            }
        }
        var directions = [("/3/track+", "/3/track-"), ("/3/track-", "/3/track+")]
        if let currentNumber, wantedNumber < currentNumber { directions.reverse() }
        for (direction, inverse) in directions {
            var moved = 0
            // With the current position known, the headers say how many steps this direction has:
            // inside that range every step moves, so a late echo is slowness, never the list's end.
            let room = currentNumber.map { direction == "/3/track+" ? headers.count - $0 : $0 - 1 }
            while moved < (room ?? headers.count) {
                let mustMove = room != nil
                guard let stepMark = await press(direction, onPage: 3, waitingFor: "/3/track#", readOnPage: 3,
                                                 mustMove: mustMove) else {
                    if mustMove { navigationUnproved = true; return nil }
                    break
                }
                moved += 1
                undo.append((3, inverse, "/3/track#"))
                if await landed(since: stepMark) { return (name, wantedNumber) }
            }
            for _ in 0..<moved {
                _ = await press(inverse, onPage: 3, waitingFor: "/3/track#", readOnPage: 3, mustMove: true)
                undo.removeLast()
            }
        }
        return nil
    }

    /// The surface's insert at `insert` (0-based physical slot = surface insert `insert + 1`)
    /// resolves to `pluginID`, and no other insert does.
    private func insertHolds(pluginID: String, at insert: Int) async -> Bool {
        guard insert < Self.insertSlotCount else { return false }
        await showPage(3)
        var matches: [Int] = []
        for slot in 0..<Self.insertSlotCount {
            if let name = await latestText("/3/insertname\(slot + 1)"), Self.pluginID(forSurfaceName: name) == pluginID {
                matches.append(slot)
            }
        }
        return matches == [insert]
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

    private enum Probe {
        /// Logic echoed the control value that was sent; `display` is the display after it
        /// (`echoed` false when Logic did not resend it because it did not change).
        case reading(text: String, value: Double, echoed: Bool)
        /// No echo of the sent control value: the write's effect is unknown.
        case unconfirmed
        /// Logic reported a control value that was not sent: something else moved it.
        case conflict(Double)
    }

    /// Moves `control` (0…1) until Logic's `display` reads `target` within `tolerance`.
    /// Starts from the current position and widens its step, so the parameter is never thrown to
    /// an extreme it does not need to reach.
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
        let startIsFresh = await isFresh(display, since: operationStart)
        if within(startValue), startIsFresh {
            base["observed_display"] = startText
            base["observed_value"] = startValue
            base["no_op"] = true
            base["write_attempted"] = false
            return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: identity, extras: base)))
        }

        closestReading = nil
        func probe(_ norm: Double) async -> Probe {
            let sent = min(1, max(0, norm))
            let before = await link.sequence()
            _ = await link.send(control, [.float(Float(sent))])
            lastWriteAt = await link.milliseconds()
            // This write's own echo: the control value it sent, received after it.
            let deadline = await link.milliseconds() + host.echoTimeoutMs
            var echoed = false
            while await link.milliseconds() < deadline {
                if let echo = await link.latest(control), echo.sequence > before, let value = echo.arguments.first?.number {
                    if abs(value - sent) <= Self.controlEchoTolerance { echoed = true; break }
                }
                await link.pause(milliseconds: 5)
            }
            guard echoed else { return .unconfirmed }
            await quiet(after: before)
            guard let now = await latestNumber(control) else { return .unconfirmed }
            guard abs(now - sent) <= Self.controlEchoTolerance else { return .conflict(now) }
            guard let text = await latestText(display), let value = OSCDisplayValue.number(text) else { return .unconfirmed }
            let fresh = await isFresh(display, since: before)
            if fresh { closestReading = text }
            return .reading(text: text, value: value, echoed: fresh)
        }
        func fail(_ detail: String) async -> ChannelResult {
            // Put the control back where it was and prove it from the display.
            if case .reading(let text, _, _) = await probe(startNorm), text == startText {
                return mismatch(operation, identity: identity, detail: detail, restored: true, extras: base)
            }
            return unconfirmed(operation, identity: identity, detail: detail + "; the start value could not be restored",
                               extras: base)
        }
        func read(_ norm: Double) async -> (text: String, value: Double, echoed: Bool)? {
            switch await probe(norm) {
            case .reading(let text, let value, let echoed): return (text, value, echoed)
            case .unconfirmed, .conflict: return nil
            }
        }
        func abort(_ norm: Double) async -> ChannelResult {
            // One more probe tells a lost echo from an outside change; neither is a success.
            if case .conflict(let other) = await probe(norm) {
                return unconfirmed(operation, identity: identity,
                                   detail: "\(control) was moved to \(other) by something other than this write", extras: base)
            }
            let last = await link.latest(control)
            return await fail("Logic did not echo the value written to \(control) "
                + "(last control report \(last?.arguments.first?.number.map { String($0) } ?? "none"), sequence \(last?.sequence ?? 0))")
        }

        if within(startValue), !startIsFresh {
            // The cached value already matches but Logic did not send it during this call: nudge the
            // control away and back so Logic reports it fresh, then decide from that report.
            let away = startNorm + 0.01 <= 1 ? startNorm + 0.01 : startNorm - 0.01
            guard await read(away) != nil else { return await abort(away) }
            guard let back = await read(startNorm) else { return await abort(startNorm) }
            if back.echoed, within(back.value) {
                return await confirm(operation, identity, base, control: control, norm: startNorm, display: display,
                                     text: back.text, value: back.value)
            }
        }

        // Direction: the smallest step that changes the display.
        var rising: Bool?
        for delta in [0.01, 0.04, 0.15] {
            let signed = startNorm + delta <= 1 ? delta : -delta
            guard let reading = await read(startNorm + signed) else { return await abort(startNorm + signed) }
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
            guard let reading = await read(next) else { return await abort(next) }
            if reading.echoed, within(reading.value) {
                return await confirm(operation, identity, base, control: control, norm: next, display: display, text: reading.text, value: reading.value)
            }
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
            guard let reading = await read(mid) else { return await abort(mid) }
            if reading.echoed, within(reading.value) {
                return await confirm(operation, identity, base, control: control, norm: mid, display: display, text: reading.text, value: reading.value)
            }
            if (reading.value - target).sign == (low.value - target).sign {
                low = (mid, reading.value)
            } else {
                high = (mid, reading.value)
            }
            if abs(high.norm - low.norm) < 1e-6 { break }
        }
        return await fail("closest reading \(closestReading ?? "none") does not match \(target) \(unit)")
    }

    /// The reading is accepted only if, once everything the last write can still cause has
    /// arrived (the latency bound, then a quiet window), Logic still holds the control value written
    /// and the display read. A display that was an earlier write's late echo is replaced by this
    /// write's own by then; an outside change in between is a conflict.
    private func confirm(_ operation: String, _ identity: [String: Any], _ base: [String: Any],
                         control: String, norm: Double, display: String, text: String, value: Double) async -> ChannelResult {
        let now = await link.milliseconds()
        let remaining = lastWriteAt.map { host.latencyBoundMs - (now - $0) } ?? 0
        if remaining > 0 { await link.pause(milliseconds: remaining) }
        await quiet(after: await link.sequence())
        guard let held = await latestNumber(control), abs(held - norm) <= Self.controlEchoTolerance,
              await latestText(display) == text else {
            return unconfirmed(operation, identity: identity,
                               detail: "\(control) changed after the write was read back", extras: base)
        }
        var extras = base
        extras["observed_display"] = text
        extras["observed_value"] = value
        extras["write_attempted"] = true
        return .success(HonestContract.encodeV2StateA(extras: stateAExtras(operation, identity: identity, extras: extras)))
    }

    // MARK: - Surface state

    /// Presses `address` on `onPage`, waits for Logic's echo of `waitingFor` (sent after the press)
    /// on `readOnPage` and then for a quiet window. Returns the press's sequence mark, or nil when
    /// Logic did not answer.
    /// `mustMove`: the press is known to change what Logic shows, so a missing echo can only be a
    /// slow one and is waited for longer instead of being read as "nothing happened".
    private func press(_ address: String, onPage: Int, waitingFor: String, readOnPage: Int,
                       mustMove: Bool = false) async -> UInt64? {
        await showPage(onPage)
        let mark = await link.sequence()
        _ = await link.send(address, [.float(1)])
        if onPage != readOnPage { await showPage(readOnPage) }
        let pressedAt = await link.milliseconds()
        let echoWait = mustMove ? host.echoTimeoutMs * 4 + host.latencyBoundMs : host.echoTimeoutMs
        guard await link.echo(waitingFor, after: mark, timeoutMs: echoWait) != nil else { return nil }
        if waitingFor == "/3/track#" {
            // A step lands as two datagrams: track# first, the name later. Adjacent names differ
            // (names are unique), so every step resends the name; the step is complete only when
            // its own name has arrived, never the previous step's late one.
            guard await link.echo("/3/trackname", after: mark, timeoutMs: echoWait + host.latencyBoundMs) != nil
            else { return nil }
        }
        let remaining = host.latencyBoundMs - (await link.milliseconds() - pressedAt)
        if remaining > 0 { await link.pause(milliseconds: remaining) }
        await quiet(after: mark)
        return mark
    }

    /// Replays the inverse of every move this operation made, newest first.
    private func walkBack() async -> Bool {
        var proved = true
        while let move = undo.popLast() {
            if await press(move.address, onPage: move.page, waitingFor: move.echo, readOnPage: 3) == nil { proved = false }
        }
        return proved
    }

    /// Waits until Logic has sent nothing for `quietMs`, at most `echoTimeoutMs` beyond `after`.
    private func quiet(after mark: UInt64) async {
        let deadline = await link.milliseconds() + host.echoTimeoutMs + host.quietMs
        var last = await link.sequence()
        var lastChange = await link.milliseconds()
        while await link.milliseconds() < deadline {
            await link.pause(milliseconds: max(1, host.quietMs / 4))
            let now = await link.sequence()
            if now != last {
                last = now
                lastChange = await link.milliseconds()
            } else if await link.milliseconds() - lastChange >= host.quietMs {
                return
            }
        }
    }

    private func isFresh(_ address: String, since mark: UInt64) async -> Bool {
        (await link.latest(address)?.sequence ?? 0) > mark
    }

    private func showPage(_ number: Int, force: Bool = false) async {
        guard force || page != number else { return }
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

    /// The write was proved not to have changed anything it was not undone from: Accessibility
    /// may run next.
    private func mismatch(_ operation: String, identity: [String: Any], detail: String, restored: Bool,
                          extras: [String: Any] = [:]) -> ChannelResult {
        var fields = extras
        fields["operation"] = operation
        fields["channel"] = ChannelID.osc.rawValue
        fields["target_identity"] = identity
        fields["write_attempted"] = true
        fields["restored"] = restored
        return .error(HonestContract.encodeStateC(error: .readbackMismatch, hint: detail, extras: fields))
    }

    /// The write may have taken effect and its outcome is unknown: terminal, so no other channel
    /// acts on a state nobody has read.
    private func unconfirmed(_ operation: String, identity: [String: Any], detail: String,
                             extras: [String: Any] = [:]) -> ChannelResult {
        var fields = extras
        fields["operation"] = operation
        fields["channel"] = ChannelID.osc.rawValue
        fields["target_identity"] = identity
        fields["write_attempted"] = true
        fields["fallback_unsafe"] = true
        fields["safe_to_retry"] = false
        return .error(HonestContract.encodeStateC(error: .readbackUnavailable, hint: detail, extras: fields))
    }

    static func merging(_ extras: [String: Any], into message: String) -> String {
        guard var object = (try? JSONSerialization.jsonObject(with: Data(message.utf8))) as? [String: Any] else {
            return message
        }
        for (key, value) in extras { object[key] = value }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return message }
        return text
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
