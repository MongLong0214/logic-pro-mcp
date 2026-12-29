@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

// The public path for `mixer.bank` (#862): MixerDispatcher -> ChannelRouter -> the real MCUChannel,
// over the LCDBankSurface and CountingSleeper that MCUBankWindowTests.swift keeps at file scope.
// MCUBankWindowTests proves what the channel decides. This file proves that decision survives the
// dispatcher's validation, the router's health gate and the tool-result encoding, and that the one
// refusal which must precede any byte still does so when the request arrives the way a caller
// sends it — as `logic_mixer bank {direction}` — rather than as a pre-stringified channel call.
//
// The router gates `.mcu` on MCUChannel.healthCheck, which needs the cache's MCU connection to read
// `isConnected`. MCUFeedbackParser sets that on ANY well-formed feedback, so every rig here earns
// its health the way a live server does: by receiving a frame through the channel's own feedback
// path, never by writing the flag into the cache directly.

// MARK: - Fixtures

/// Eight six-character names plus a separator each: the 56-character upper row Logic draws.
private func lcdRow(_ names: [String]) -> String {
    precondition(names.count == 8)
    return names.map { $0.padding(toLength: 7, withPad: " ", startingAt: 0) }.joined()
}

private let bank0Names = ["Kick", "Snare", "HiHat", "Bass", "Keys", "Gtr L", "Gtr R", "Vox"]
private let bank1Names = ["Bass 2", "Synth", "Pad", "Lead", "Strngs", "Brass", "Perc", "FX"]
private let bank2Names = ["Choir", "Organ", "Piano", "Rhodes", "Clav", "Sub", "Arp", "Ride"]
private let bank0Row = lcdRow(bank0Names)
private let bank1Row = lcdRow(bank1Names)
private let bank2Row = lcdRow(bank2Names)
/// What Logic draws on the LOWER row: values, not names. Offset 0x38 is the first lower-row cell.
private let lowerRowValues = lcdRow(["-3.0dB", "-6.0dB", "0.0dB", "-inf", "-1.5dB", "-2.0dB", "-2.0dB", "-4.5dB"])
private let lowerRowOffset: UInt8 = 0x38

private let bankRightPress = MCUProtocol.encodeButton(.bankRight, on: true)
private let bankRightRelease = MCUProtocol.encodeButton(.bankRight, on: false)

private struct PublicPathRig {
    let router: ChannelRouter
    let cache: StateCache
    let surface: LCDBankSurface
    let sleeper: CountingSleeper
    let channel: MCUChannel
}

private func makePublicPathRig(response: LCDBankSurface.Response) async -> PublicPathRig {
    let surface = LCDBankSurface(response: response)
    let sleeper = CountingSleeper()
    let cache = StateCache()
    let channel = MCUChannel(transport: surface, cache: cache, sleep: sleeper.closure)
    await surface.attach(channel: channel)
    let router = ChannelRouter()
    await router.register(channel)
    return PublicPathRig(router: router, cache: cache, surface: surface, sleeper: sleeper, channel: channel)
}

/// The call a client makes: tool `logic_mixer`, command `bank`, MCP-typed params.
private func publicBank(_ rig: PublicPathRig, params: [String: Value]) async -> CallTool.Result {
    await MixerDispatcher.handle(command: "bank", params: params, router: rig.router, cache: rig.cache, verifiedGate: VerifiedOpGate())
}

private func envelope(_ result: CallTool.Result) throws -> [String: Any] {
    let text = sharedToolText(result)
    return try #require(sharedJSONObject(text), "tool result must be a JSON object: \(text)")
}

// MARK: - Tests

@Suite("MCUBankPublicPathTests")
struct MCUBankPublicPathTests {
    // Positive: the redrawn row, not the press, is what the caller's State A rests on.
    @Test func bankRightThroughTheDispatcherIsStateAFromTheRedrawnRow() async throws {
        let rig = await makePublicPathRig(response: .redraw(row: bank1Row))
        await rig.surface.seedUpperRow(bank0Row)
        // The seed frame is also what makes the router willing to dispatch to this channel.
        let health = await rig.channel.healthCheck()
        #expect(health.ready, "\(health.detail)")

        let result = await publicBank(rig, params: ["direction": .string("right")])

        let isError = try #require(result.isError as Bool?)
        #expect(!isError, "\(sharedToolText(result))")
        let obj = try envelope(result)
        #expect(obj["state"] as? String == "A")
        let success = try #require(obj["success"] as? Bool)
        #expect(success)
        let verified = try #require(obj["verified"] as? Bool)
        #expect(verified)
        #expect(obj["operation"] as? String == "mixer.bank")
        #expect(obj["channel"] as? String == "MCU")
        #expect(obj["direction"] as? String == "right")
        #expect(obj["verify_source"] as? String == "mcu_lcd_upper_row")
        #expect(obj["window_before"] as? String == bank0Row)
        #expect(obj["window_after"] as? String == bank1Row)
        #expect(obj["strips"] as? [String] == bank1Names)
        #expect(obj["bank_presses_sent"] as? Int == 1)
        #expect(obj["upper_row_writes_observed"] as? Int == 1)
        #expect(obj["bank_bookkeeping_before"] as? Int == 0)
        #expect(obj["bank_bookkeeping_after"] as? Int == 1)
        // A single-channel chain walks past nothing, so the router must not decorate the receipt.
        #expect(obj["fallback_from_channel"] == nil)
        #expect(obj["last_error"] == nil)
        #expect(await rig.channel.currentBank == 1)

        let sent = await rig.surface.sentBytes
        #expect(sent == [bankRightPress, bankRightRelease])
        #expect(await rig.sleeper.count(of: .milliseconds(25)) == 2)
        #expect(await rig.sleeper.requested.count == 2)
    }

    // The dispatcher stringifies `count`; the channel parses it back. DispatcherTests shows the string
    // reaching a mock; this shows the real channel walking that many witnessed steps.
    @Test func countThroughTheDispatcherIsThatManyPresses() async throws {
        let rig = await makePublicPathRig(response: .windows([bank0Row, bank1Row, bank2Row]))
        await rig.surface.seedUpperRow(bank0Row)

        let result = await publicBank(rig, params: ["direction": .string("right"), "count": .int(2)])

        let isError = try #require(result.isError as Bool?)
        #expect(!isError, "\(sharedToolText(result))")
        let obj = try envelope(result)
        #expect(obj["state"] as? String == "A")
        #expect(obj["bank_presses_sent"] as? Int == 2)
        #expect(obj["banks_moved"] as? Int == 2)
        #expect(obj["banks_requested"] as? Int == 2)
        #expect(obj["step_windows"] as? [String] == [bank1Row, bank2Row])
        #expect(obj["bank_bookkeeping_after"] as? Int == 2)
        #expect(obj["strips"] as? [String] == bank2Names)
        let sent = await rig.surface.sentBytes
        #expect(sent == [bankRightPress, bankRightRelease, bankRightPress, bankRightRelease])
        #expect(await rig.sleeper.count(of: .milliseconds(25)) == 4)
        #expect(await rig.sleeper.requested.count == 4)
    }

    // Negative, pre-write: a connected surface that has drawn values but never names. The health
    // gate passes (feedback arrived), the upper-row sequence is still 0, and the refusal must be the
    // channel's own — before any byte — not the router's exhaustion wrapper.
    @Test func neverReceivedUpperRowRefusesThroughTheDispatcherBeforeAnyByte() async throws {
        // `.redraw` on purpose: without the pre-write guard this rig would answer State A from a row
        // the server had never seen before the press, which is exactly the receipt #862 forbids.
        let rig = await makePublicPathRig(response: .redraw(row: bank1Row))
        await rig.channel.handleFeedback(.sysEx(LCDBankSurface.lcdFrame(lowerRowValues, offset: lowerRowOffset)))
        #expect(await rig.cache.mcuUpperRowWriteSequence == 0)
        let health = await rig.channel.healthCheck()
        #expect(health.ready, "\(health.detail)")

        // Count 2, so `banks_requested` is the count the dispatcher carried, not the default.
        let result = await publicBank(rig, params: ["direction": .string("right"), "count": .int(2)])

        let isError = try #require(result.isError as Bool?)
        #expect(isError, "\(sharedToolText(result))")
        let obj = try envelope(result)
        #expect(obj["state"] as? String == "C")
        let success = try #require(obj["success"] as? Bool)
        #expect(!success)
        #expect(obj["error"] as? String == "readback_unavailable")
        #expect(obj["operation"] as? String == "mixer.bank")
        #expect(obj["channel"] as? String == "MCU")
        #expect(obj["verify_source"] as? String == "mcu_lcd_upper_row")
        let writeAttempted = try #require(obj["write_attempted"] as? Bool)
        #expect(!writeAttempted)
        #expect(try #require(obj["terminal"] as? Bool))
        #expect(!(try #require(obj["human_intervention_required"] as? Bool)))
        #expect(!(try #require(obj["safe_to_retry"] as? Bool)))
        #expect(try #require(obj["automatic_precondition_attempts_exhausted"] as? Bool))
        let hint = try #require(obj["hint"] as? String)
        #expect(hint.contains("never been received"))
        for request in ["install", "confirm", "retry", "manual"] {
            #expect(!hint.localizedCaseInsensitiveContains(request))
        }
        #expect(obj["bank_presses_sent"] as? Int == 0)
        #expect(obj["banks_moved"] as? Int == 0)
        #expect(obj["banks_requested"] as? Int == 2)
        let stepWindows = try #require(obj["step_windows"] as? [String])
        #expect(stepWindows.isEmpty)
        #expect(obj["last_error"] == nil)
        #expect(await rig.channel.currentBank == 0)

        let sent = await rig.surface.sentBytes
        #expect(sent.isEmpty)
        #expect(await rig.sleeper.requested.isEmpty)
    }

    // Control for the test above: with NO feedback ever received the router's health gate answers,
    // not the channel — the channels_exhausted shape EndToEndTests records for set_master_volume.
    // It shows the lower-row frame above is load-bearing, and that this path sends nothing either.
    @Test func unavailableMCUIsChannelsExhaustedAndSendsNothing() async throws {
        let rig = await makePublicPathRig(response: .redraw(row: bank1Row))
        let health = await rig.channel.healthCheck()
        #expect(!health.available, "\(health.detail)")

        let result = await publicBank(rig, params: ["direction": .string("right")])

        let isError = try #require(result.isError as Bool?)
        #expect(isError, "\(sharedToolText(result))")
        let obj = try envelope(result)
        #expect(obj["state"] as? String == "C")
        #expect(obj["error"] as? String == "channels_exhausted")
        #expect(obj["operation"] as? String == "mixer.bank")
        let lastError = try #require(obj["last_error"] as? String)
        #expect(lastError.contains("MCU feedback not detected"))
        #expect(obj["bank_presses_sent"] == nil)

        let sent = await rig.surface.sentBytes
        #expect(sent.isEmpty)
        #expect(await rig.sleeper.requested.isEmpty)
    }
}

private actor PluginSurface862: MCUTransportProtocol {
    enum Fault: CaseIterable, Sendable {
        case changedValue, wrongDocument, switched, split, replacedSlot, lostSlotAfterWrite, restoreFailed
        case lateTrackOverlay, stuckTrackOverlay, missThenUser, delayedSelection, shifted
        case rememberedChannelView, rememberedHighBands, rememberedFrequencyGainMixer, rememberedFrequencyGainChannel
        case bandSteps, allGains, stuckMixerView, stuckPage, foreignAssignment, unknownPage, zoomLit
        case twin, staleName, equalGain, unknownPeer, wrongGain, missingGain
        case nonadjacent, cancelAfterPan, reordered, emptyStart, selectToast, translatedToast, stuckToast, wrongReturn, transientRebank
        case none, duplicate, offscreen, wrongCell, missing, partial, rebank, wrongTrack
        case wrongMixer, stalePage, lostAfterPush, ignoredWrite, partialPage
    }
    let fault: Fault
    var recorded: Bool {
        [Fault.selectToast, .translatedToast, .stuckToast, .wrongReturn, .transientRebank].contains(fault)
    }
    var trackTicks: Int?
    var waitingForName = false
    var ticks = 0
    func tick(_ duration: Duration) async {
        if let elapsed = trackTicks, duration == .milliseconds(50) {
            trackTicks = elapsed + 1
            if elapsed == 39 && fault == .lateTrackOverlay {
                await draw(String(bank0Row.dropFirst(21).prefix(34)), offset: 21)
                trackTicks = nil
            }
        }
        guard waitingForName, duration == .milliseconds(50) else { return }
        ticks += 1
        guard ticks == 2, fault != .stuckToast else { return }
        waitingForName = false
        await draw(fault == .wrongReturn ? "T00019" : "T00018", offset: 14)
        await draw("+0.0dB", offset: 70)
    }
    var header: Int { fault == .shifted && selection == 18 ? 19 : selection }
    var sampledAnchor = false
    var selection = 18
    func membership() -> MCUChannel.Membership {
        if fault == .delayedSelection && selection == 18 && !pushed && restoreCalls == 0 {
            if !sampledAnchor { sampledAnchor = true; return .init(headers: [0], strips: [0]) }
        }
        let seen = selection
        if fault == .missThenUser && seen == 10 { selection = 3 }
        return .init(headers: [fault == .shifted && seen == 18 ? 19 : seen], strips: [seen])
    }
    var channel: MCUChannel?
    var parameterMessages = [[UInt8]]()
    var pushed = false
    var bank = 0
    var raw = 240.0
    var commands = [[UInt8]]()
    var restoreCalls = 0
    func front() -> Bool { fault != .wrongDocument && !(fault == .switched && pushed) }
    func originalSelected() -> Bool {
        selection == 18 && !(fault == .delayedSelection && pushed && restoreCalls == 0) && fault != .split && !(fault == .restoreFailed && pushed)
            && !(fault == .reordered && pushed)
    }
    func restore() async -> Bool {
        restoreCalls += 1
        guard fault != .reordered && fault != .restoreFailed else { return false }
        return await select(18)
    }
    func reading() -> Double? {
        if fault == .lostSlotAfterWrite && !parameterMessages.isEmpty { return nil }
        if fault == .nonadjacent { return 230 }
        return raw
    }

    init(_ fault: Fault) {
        self.fault = fault
        if fault == .twin { raw = 250 }
    }
    func start(onReceive: @escaping @Sendable (MIDIFeedback.Event) -> Void) async throws {}
    func stop() {}
    private(set) var fineHeld = false
    func attach(_ channel: MCUChannel) async {
        self.channel = channel
        await draw(bank2Row)
    }
    func selected() -> Bool {
        !waitingForName && selection == 18 && fault != .wrongMixer && fault != .replacedSlot && !(fault == .reordered && pushed) && !(pushed && fault == .lostAfterPush)
    }
    func select(_ track: Int) async -> Bool {
        selection = track
        bank = track / 8
        await draw(fault == .emptyStart ? String(repeating: " ", count: 56) : (bank == 0 ? bank0Row : bank2Row))
        return true
    }
    func draw(_ row: String, offset: UInt8 = 0) async {
        let bytes = MCUProtocol.sysExHeader + [0x12, offset] + Array(row.utf8) + [0xF7]
        await channel?.handleFeedback(.sysEx(bytes))
    }
    func send(_ bytes: [UInt8]) async {
        commands.append(bytes)
        if bytes == [0x90, 0x49, 127] || bytes == [0x90, 0x49, 0] {
            fineHeld = bytes[2] == 127
        } else if bytes.contains(0xB0) {
            // Without CMD/ALT, or with it in the same packet, one detent is three steps (13.0.1).
            parameterMessages.append(bytes)
            let cell = bytes.count == 3 ? Int(bytes[1]) - 0x10 : -1
            if fault != .ignoredWrite, page.indices.contains(cell), page[cell] == "Pea1Ga" { raw += fineHeld ? 1 : 3 }
            else if cell < 0 { raw += 3 }
        } else if bytes == MCUProtocol.encodeButton(.assignTrack, on: true),
                  fault == .lateTrackOverlay || fault == .stuckTrackOverlay {
            await draw(bank0Row)
            await draw("   Channel Strip parameter: Volume", offset: 21)
            trackTicks = 0
        } else if bytes == bankRightPress {
            bank += 1
            if fault == .changedValue { raw = 241 }
            if bank == 1 { await draw(bank1Row); return }
            if recorded {
                await draw("T00016 T00017 T00018 T00019 T00020 T00021 T00022 T00023 ")
                return
            }
            var names = bank2Names
            names[2] = "PianoA"
            switch fault {
            case .missing: return
            case .partial: await draw("Choir  "); return
            case .staleName: names[2] = "OLD862"
            case .duplicate, .twin: names[3] = "PianoA"
            case .wrongCell: names.swapAt(1, 2)
            default: break
            }
            await draw(lcdRow(names))
        } else if bytes == MCUProtocol.encodeButton(.assignEQ, on: true) {
            pushed = true
            eqPresses += 1
            await showEQ()
        } else if bytes == MCUProtocol.encodeButton(.cursorRight, on: true)
                    || bytes == MCUProtocol.encodeButton(.cursorLeft, on: true) {
            guard fault != .stuckPage else { return }
            let step = fault == .bandSteps ? 1 : 2
            band = min(max(band + (bytes[1] == 0x63 ? step : -step), 0), 6)
            await showPage()
        } else if bytes == MCUProtocol.encodeButton(.select, strip: 2, on: true) {
            selection = fault == .wrongTrack || fault == .missThenUser ? 10 : 18
            await channel?.handleFeedback(.noteOn(channel: 0, note: 0x1A, velocity: 127))
            if fault == .rebank { await draw(bank1Row) }
            if recorded {
                if fault == .transientRebank {
                    await draw("T00009", offset: 7)
                    await draw("T00017", offset: 7)
                }
                // Logic 13.0 recorded two overlays on the upper and lower third cells.
                if fault == .selectToast {
                    await draw("Select", offset: 14)
                    await draw("T00018", offset: 70)
                    await draw("T00018", offset: 14)
                    await draw("+0.0dB", offset: 70)
                }
                await draw(fault == .translatedToast ? "Wahlen" : "Select", offset: 14)
                await draw("T00018", offset: 70)
                waitingForName = true
            }
        }
    }

    // The views Logic goes through, one per press of EQ, from the remembered one.
    var views: [String] {
        switch fault {
        case .rememberedChannelView, .rememberedHighBands, .allGains: return ["EQ."]
        case .rememberedFrequencyGainMixer: return ["F1", "E1", "EQ."]
        case .rememberedFrequencyGainChannel: return ["FG.", "E1", "EQ."]
        case .stuckMixerView: return ["E1"]
        case .foreignAssignment: return ["P1."]
        default: return ["E1", "EQ."]
        }
    }
    var eqPresses = 0
    lazy var band = fault == .rememberedHighBands ? 6 : 0
    static let bands = ["LoCut", "LoSh", "Pea1", "Pea2", "Pea3", "Pea4", "HiSh", "HiCut"]
    static let allGains = ["LoCutS", "LoShGa", "Pea1Ga", "Pea2Ga", "Pea3Ga", "Pea4Ga", "HiShGa", "HiCutS"]
    var page: [String] {
        if fault == .allGains { return Self.allGains }
        if fault == .unknownPage { return ["Thresh", "Ratio", "Attack", "Releas", "Knee", "Gain", "Mix", "Pea1Ga"] }
        // As read on 13.0.1: LoCutF LoCutS LoCutQ LCO/Of and Peak1F Pea1Ga Peak1Q Pe1On/.
        return Self.bands[band...(band + 1)].flatMap { (name: String) -> [String] in
            guard name.hasPrefix("Pea"), let number = name.last else {
                return [name + "F", name + (name.hasSuffix("Cut") ? "S" : "Ga"), name + "Q", "\(name.prefix(1))\(name.suffix(1))O/Of"]
            }
            return ["Peak\(number)F", "Pea\(number)Ga", "Peak\(number)Q", "Pe\(number)On/"]
        }
    }
    func digits(_ text: String) async {
        let codes = text.replacingOccurrences(of: ".", with: "").utf8.map { $0 & 0x3F }
        await channel?.handleFeedback(.controlChange(channel: 0, controller: 0x4B, value: codes[0]))
        await channel?.handleFeedback(.controlChange(channel: 0, controller: 0x4A, value: codes[1] | (text.hasSuffix(".") ? 0x40 : 0)))
    }
    func showEQ() async {
        guard fault != .stalePage else { return }
        await draw(String(repeating: " ", count: 56) + lcdRow(["Freq", "Gain", "", "Bypass", "", "CStrip", "Fr/GnM", "Fr/GnC"]))
        await digits("E_")
        let view = views[min(eqPresses, views.count) - 1]
        if view == "EQ." {
            await showPage()
        } else {
            await draw((bank == 0 ? bank0Row : bank2Row) + lcdRow(Array(repeating: "20.0Hz", count: 8)))
            await draw(" EQ 1 Parameter: Low Cut Frequency", offset: 21)
        }
        await digits(view)
        if fault == .zoomLit { await channel?.handleFeedback(.noteOn(channel: 0, note: 0x64, velocity: 127)) }
    }
    func showPage() async {
        if fault == .partialPage { await draw("Pea1Ga ", offset: 14); return }
        await draw(lcdRow(page))
        var values = Array(repeating: "1.00", count: 8)
        if let cell = page.firstIndex(of: "Pea1Ga") {
            values[cell] = fault == .wrongGain ? "-1.0dB" : String(format: "%+.1fdB", (raw - 240) / 10)
            if fault == .missingGain { values[cell] = "" }
        }
        await draw(lcdRow(values), offset: 56)
    }
}

extension MCUBankPublicPathTests {
    @Test func selectionMayRebuildOnlyTheMixerRow() {
        func binding(row: pid_t, header: pid_t = 60001, window: pid_t = 60002,
                     index: Int = 18) -> AXPluginTrackBinding.Binding {
            .init(trackIndex: index, trackName: "PianoA", mixerStripIndex: 18, ambiguousEditorTitle: false,
                  window: AXUIElementCreateApplication(window), header: AXUIElementCreateApplication(header),
                  mixer: AXUIElementCreateApplication(60003), strip: AXUIElementCreateApplication(row))
        }
        let held = binding(row: 60004)
        #expect(MCUChannel.PluginTarget.sameChannel(held, binding(row: 60005)))
        #expect(!MCUChannel.PluginTarget.sameChannel(held, binding(row: 60005, header: 60006)))
        #expect(!MCUChannel.PluginTarget.sameChannel(held, binding(row: 60005, window: 60007)))
        #expect(!MCUChannel.PluginTarget.sameChannel(held, binding(row: 60005, index: 17)))
    }

    private final class DrawnMixer: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        func call() { lock.withLock { calls += 1 } }
        var count: Int { lock.withLock { calls } }
    }

    // The scroll makes the peers readable; one still unread refuses. Either way the reply says
    // whether the Mixer stands where it stood.
    @Test(arguments: [true, false], [true, false])
    func undrawnPeersAreDrawnBeforeTheScan(named: Bool, restored: Bool) async throws {
        let surface = PluginSurface862(.none), cache = StateCache(), drawn = DrawnMixer()
        let channel = MCUChannel(transport: surface, cache: cache, axReadback: .init(
            readSelectedTrack: { await surface.header },
            selectTrack: { await surface.select($0) ? .success(HonestContract.encodeStateA()) : .notSent("AX refused") }
        ), pluginTarget: { _, _, _ in
            .init(name: "PianoA", otherNames: [], peers: { _ in
                guard named, drawn.count > 0 else {
                    throw MCUChannel.PluginTarget.PeerFailure(position: 24, detail: "unread insert: 0=occupiedUnreadable")
                }
                return [230]
            }, selected: { await surface.selected() }, read: { await surface.reading() },
               front: { await surface.front() }, originalSelected: { await surface.originalSelected() },
               restore: { await surface.restore() }, mixerPosition: 18, membership: { await surface.membership() })
        }, drawMixer: { path in
            #expect(path == "/tmp/862.logicx")
            drawn.call()
            // The first call scrolled. By the second everything is named and nothing moves.
            return drawn.count == 1 ? .init(before: [92, 356], after: [restored ? 92 : -610, 356], restored: restored) : nil
        }, sleep: { await surface.tick($0) })
        await surface.attach(channel)
        let router = ChannelRouter()
        await router.register(channel)
        let result = await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(), command: "set_param_verified",
            params: ["track": .int(18), "insert": .int(0), "plugin": .string("Channel EQ"), "param": .string("peak_1_gain"),
                     "value": .int(241), "unit": .string("mcu_raw_ax_value"), "mode": .string("duplicate_applyback"),
                     "project_expected_path": .string("/tmp/862.logicx")], router: router, cache: cache)
        let body = try envelope(result)
        #expect(drawn.count == 2)
        #expect(body["state"] as? String == (named ? "A" : "C"), "\(body)")
        #expect(await surface.parameterMessages.count == (named ? 1 : 0))
        if !named { #expect(body["peer_mixer_index"] as? Int == 24) }
        let back = try #require(body["mixer_scroll_restored"] as? Bool)
        #expect(restored ? back : !back)
        #expect(body["mixer_origin_before"] as? [Double] == (restored ? nil : [92, 356]))
        #expect(body["mixer_origin_after"] as? [Double] == (restored ? nil : [-610, 356]))
    }

    /// Logic scrolled the Mixer by itself to show the selected strip; the answer did not say so (13.0.1, 12-28).
    @Test(arguments: [true, false])
    func ownScrollOfLogicIsReported(moves: Bool) async throws {
        let surface = PluginSurface862(.none), cache = StateCache(), looks = DrawnMixer()
        let channel = MCUChannel(transport: surface, cache: cache, axReadback: .init(
            readSelectedTrack: { await surface.header },
            selectTrack: { await surface.select($0) ? .success(HonestContract.encodeStateA()) : .notSent("AX refused") }
        ), pluginTarget: { _, _, _ in
            .init(name: "PianoA", otherNames: [], peers: { _ in [230] },
               selected: { await surface.selected() }, read: { await surface.reading() },
               front: { await surface.front() }, originalSelected: { await surface.originalSelected() },
               restore: { await surface.restore() }, mixerPosition: 18, membership: { await surface.membership() })
        }, mixerOrigin: {
            looks.call()
            return looks.count == 1 || !moves ? [-245, 350] : [47, 350]
        }, sleep: { await surface.tick($0) })
        await surface.attach(channel)
        let router = ChannelRouter()
        await router.register(channel)
        let body = try envelope(await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(), command: "set_param_verified",
            params: ["track": .int(18), "insert": .int(0), "plugin": .string("Channel EQ"), "param": .string("peak_1_gain"),
                     "value": .int(241), "unit": .string("mcu_raw_ax_value"), "mode": .string("duplicate_applyback"),
                     "project_expected_path": .string("/tmp/862.logicx")], router: router, cache: cache))
        #expect(body["state"] as? String == "A", "\(body)")
        #expect((body["mixer_scroll_restored"] as? NSNumber)?.intValue == (moves ? 0 : nil))
        #expect(body["mixer_origin_before"] as? [Double] == (moves ? [-245, 350] : nil))
        #expect(body["mixer_origin_after"] as? [Double] == (moves ? [47, 350] : nil))
    }

    // Shapes and positions of the 12-28 dump, cut to five strips in a view of three.
    @Test(arguments: ["left", "right", "middle", "visible", "refused", "never", "foreign_home"])
    func mixerStripsAreDrawnAtBothEndsAndReturned(_ mode: String) async throws {
        let b = FakeAXRuntimeBuilder(), mixer = b.element(1), pane = b.element(2), bar = b.element(3), view = b.element(4)
        let root = b.element(5), scroll = b.element(6), sub = b.element(7), outputs = b.element(8), audio = b.element(9)
        let strips = (0..<5).map { b.element(20 + $0) }
        for node in [mixer, pane, bar] { b.setRole(node, kAXGroupRole as String) }
        for strip in strips { b.setRole(strip, kAXLayoutItemRole as String) }
        for (node, role, title) in [(view, kAXMenuButtonRole, AXLocalePolicy.viewMenuBar.canonical), (root, kAXMenuRole, ""),
            (scroll, kAXMenuItemRole, AXLocalePolicy.mixerScrollToMenuItem.canonical), (sub, kAXMenuRole, ""),
            (outputs, kAXMenuItemRole, AXLocalePolicy.mixerScrollToOutputsMenuItem.canonical),
            (audio, kAXMenuItemRole, AXLocalePolicy.mixerTypeFilterAudio.canonical)] {
            b.setRole(node, role as String)
            b.setAttribute(node, kAXTitleAttribute as String, title)
            b.setAttribute(node, kAXEnabledAttribute as String, true)
        }
        b.setChildren(mixer, strips); b.setChildren(bar, [view]); b.setChildren(pane, [bar, mixer])
        b.setChildren(sub, [outputs, audio]); b.setChildren(scroll, [sub]); b.setChildren(root, [scroll])
        b.setFrame(mixer, x: 0, y: 356, width: mode == "visible" ? 500 : 300, height: 707)
        let place: @Sendable (CGFloat) -> Void = { x in
            for (i, strip) in strips.enumerated() { b.setFrame(strip, x: x + CGFloat(i) * 100, y: 356, width: 100, height: 707) }
        }
        let start: CGFloat = mode == "right" ? -200 : (mode == "middle" ? -100 : 0)
        place(start)
        let drawn = DrawnMixer()
        let ax = b.makeAXRuntime(setAttributeHandler: nil, performActionHandler: { element, _ in
            if CFEqual(element, view) { b.setChildren(view, [root]) }
            if CFEqual(element, outputs) { place(-200) }
            if CFEqual(element, audio) { place(0) }
            if !CFEqual(element, view) { b.setChildren(view, []) }
            if CFEqual(element, outputs) || CFEqual(element, audio) { drawn.call() }
            return true
        })
        let result = await AccessibilityChannel.drawMixerStrips(mixer, unread: { mode == "never" || drawn.count == 0 },
            permitted: { homeward in mode != "refused" && !(mode == "foreign_home" && homeward) }, runtime: ax, timing: .init(popup: 0.05, landing: 0.05, poll: 0.001))
        let pressed = b.allActionCalls.map(\.elementID).filter { [b.elementID(outputs), b.elementID(audio)].contains($0) }
        switch mode {
        case "visible", "refused":
            #expect(result == nil)
            #expect(pressed.isEmpty)
        case "left", "never":
            #expect(result == .init(before: [0, 356], after: [0, 356], restored: true))
            #expect(pressed == [b.elementID(outputs), b.elementID(audio)])
        case "right":
            #expect(result == .init(before: [-200, 356], after: [-200, 356], restored: true))
            #expect(pressed == [b.elementID(audio), b.elementID(outputs)])
        case "middle":
            #expect(result == .init(before: [-100, 356], after: [-200, 356], restored: false))
        default:
            #expect(result == .init(before: [0, 356], after: [-200, 356], restored: false))
            #expect(pressed == [b.elementID(outputs)])
        }
    }

    // Live 12-28: strip 24 published "audio plug-in" for an occupied insert. It could be an EQ
    // with the target's gain, so only a named or empty insert may be passed over.
    @Test func onlyAKnownInsertRulesAPeerOut() throws {
        func slot(_ index: Int, _ name: String?, _ status: AXLogicProElements.SlotReadStatus) -> AXLogicProElements.PluginInsertSlot {
            .init(index: index, element: AXUIElementCreateApplication(pid_t(60100 + index)), name: name,
                  isBypassed: nil, readStatus: status)
        }
        let empty = slot(1, nil, .empty)
        #expect(try MCUChannel.PluginTarget.peerEQ([slot(0, nil, .empty), empty], position: 24)?.index == nil)
        #expect(try MCUChannel.PluginTarget.peerEQ([slot(0, "Compressor", .occupiedReadable), empty], position: 24)?.index == nil)
        #expect(try MCUChannel.PluginTarget.peerEQ([slot(0, "Channel EQ", .occupiedReadable), empty], position: 24)?.index == 0)
        for (slots, detail) in [
            ([slot(0, nil, .occupiedUnreadable), empty], "unread insert: 0=occupiedUnreadable, 1=empty"),
            ([slot(0, "Channel EQ", .occupiedReadable), slot(1, nil, .occupiedUnreadable)],
             "unread insert: 0=Channel EQ, 1=occupiedUnreadable"),
            ([slot(0, "Compressor", .unclassified)], "unread insert: 0=Compressor"),
            ([slot(0, "Compressor", .occupiedReadable), slot(1, "Channel EQ", .occupiedReadable)],
             "EQ outside insert 0: 0=Compressor, 1=Channel EQ"),
        ] {
            do {
                _ = try MCUChannel.PluginTarget.peerEQ(slots, position: 24)
                Issue.record("\(detail) must refuse")
            } catch let failure as MCUChannel.PluginTarget.PeerFailure {
                #expect(failure.position == 24)
                #expect(failure.detail == detail)
            }
        }
    }

    @Test func mackieUnitIsExclusiveAndOrdinaryRawWritesKeepTheirRoute() async {
        let router = ChannelRouter()
        let mcu = MockChannel(id: .mcu, notSent: "unbound strip")
        let osc = MockChannel(id: .osc, notSent: "no surface")
        let ax = MockChannel(id: .accessibility)
        await router.register(mcu)
        await router.register(osc)
        await router.register(ax)
        let operation = "plugin.set_param_verified"
        let refused = await router.route(operation: operation, params: ["unit": "mcu_raw_ax_value"])
        #expect(!refused.isSuccess)
        #expect(await mcu.executedOps.count == 1)
        #expect(await osc.executedOps.isEmpty)
        #expect(await ax.executedOps.isEmpty)
        let normal = await router.route(operation: operation, params: ["unit": "raw_ax_value"])
        #expect(normal.isSuccess)
        #expect(await mcu.executedOps.count == 1)
        #expect(await osc.executedOps.count == 1)
        #expect(await ax.executedOps.count == 1)
    }

    @Test func pluginEditRequiresFreshOrderedWindowsAndPhysicalSelection() async throws {
        for fault in PluginSurface862.Fault.allCases {
            let surface = PluginSurface862(fault)
            let recorded = await surface.recorded
            let cache = StateCache()
            let channel = MCUChannel(transport: surface, cache: cache, axReadback: .init(
                readSelectedTrack: { await surface.header }, selectTrack: {
                    await surface.select($0) ? .success(HonestContract.encodeStateA()) : .notSent("AX refused")
                }
            ), pluginTarget: { _, _, _ in
                .init(name: recorded ? "T00018" : "PianoA", otherNames: fault == .offscreen ? ["PianoA Two"] : (fault == .twin ? ["PianoA"] : []),
                      peers: { baseline in
                          switch fault {
                          case .unknownPeer:
                              throw MCUChannel.PluginTarget.PeerFailure(position: 25, detail: "insert census unread")
                          case .duplicate, .wrongCell, .offscreen, .equalGain: return [baseline]
                          default: return [230]
                          }
                      },
                      selected: { await surface.selected() }, read: { await surface.reading() },
                      front: { await surface.front() }, originalSelected: { await surface.originalSelected() },
                      restore: { await surface.restore() }, mixerPosition: 18,
                      membership: { await surface.membership() })
            }, sleep: { duration in
                await surface.tick(duration)
                if fault == .cancelAfterPan { withUnsafeCurrentTask { $0?.cancel() } }
            })
            await surface.attach(channel)
            let router = ChannelRouter()
            await router.register(channel)
            let request = Task { await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(), command: "set_param_verified",
                params: ["track": .int(fault == .shifted ? 19 : 18), "insert": .int(0),
                         "plugin": .string("Channel EQ"), "param": .string("peak_1_gain"),
                         "value": .int(fault == .twin ? 251 : 241), "unit": .string("mcu_raw_ax_value"), "mode": .string("duplicate_applyback"),
                         "project_expected_path": .string("/tmp/862.logicx")], router: router, cache: cache) }
            let result = await request.value
            let body = try envelope(result)
            let sent = await surface.parameterMessages
            if fault == .missThenUser {
                #expect(await surface.selection == 3)
                #expect(await surface.restoreCalls == 0)
                #expect(sent.isEmpty)
                #expect(body["state"] as? String == "B")
                #expect(body["reason"] as? String == "selection_changed")
                #expect(body["observed_selected_track"] as? Int == 3)
                continue
            }
            #expect(await surface.selection == 18)
            if fault == .wrongDocument || fault == .split {
                #expect(await surface.commands.isEmpty)
                #expect(body["state"] as? String == "C")
                continue
            }
            let restored = ![PluginSurface862.Fault.switched, .restoreFailed, .reordered].contains(fault)
            let bodySelectionRestored = try #require(body["selection_restored"] as? Bool)
            #expect(restored ? bodySelectionRestored : !bodySelectionRestored)
            if fault == .nonadjacent {
                #expect(!(await channel.bankPositionUntrusted))
                #expect(await surface.commands.isEmpty)
                #expect(await surface.restoreCalls == 0)
            }
            if fault == .switched { #expect(await surface.restoreCalls == 0) }
            if fault == .cancelAfterPan {
                #expect(await surface.commands == [MCUProtocol.encodeButton(.assignPan, on: true),
                                                   MCUProtocol.encodeButton(.assignPan, on: false)])
            }
            if fault == .stuckToast { #expect(await surface.ticks == 60) }
            if fault == .wrongReturn { #expect(await surface.ticks == 2) }
            if fault == .lateTrackOverlay { #expect(body["window_before"] as? String == bank0Row) }
            if fault == .stuckTrackOverlay { #expect(!(await surface.commands.contains(bankRightPress))) }
            let commands = await surface.commands
            // A V-Pot is turned, never pressed, and the walk to the page is bounded.
            #expect(!commands.contains(where: { $0[0] == 0x90 && (0x20...0x27).contains($0[1]) }), "\(fault)")
            let eqPresses = commands.filter { $0 == MCUProtocol.encodeButton(.assignEQ, on: true) }.count
            let cursors = commands.filter { $0[0] == 0x90 && (0x62...0x63).contains($0[1]) && $0[2] > 0 }.count
            #expect(eqPresses <= 3 && cursors <= 4, "\(fault)")
            if eqPresses > 0, fault != .switched {
                #expect(commands.last(where: { $0[0] == 0x90 && (0x28...0x2D).contains($0[1]) })
                        == MCUProtocol.encodeButton(.assignPan, on: false), "\(fault)")
            }
            let hint = body["hint"] as? String ?? ""
            switch fault {
            case .stuckMixerView: #expect(eqPresses == 3 && cursors == 0 && hint.contains("assignment E1"))
            case .foreignAssignment: #expect(eqPresses == 1 && hint.contains("assignment P1."))
            case .unknownPage: #expect(cursors == 0 && hint.contains("Thresh"))
            case .stuckPage: #expect(cursors == 1 && hint.contains("LoCutF"))
            case .zoomLit: #expect(cursors == 0)
            case .rememberedChannelView: #expect(eqPresses == 1 && cursors == 1)
            case .rememberedHighBands: #expect(eqPresses == 1 && cursors == 2)
            case .rememberedFrequencyGainMixer, .rememberedFrequencyGainChannel: #expect(eqPresses == 3 && cursors == 1)
            case .allGains: #expect(eqPresses == 1 && cursors == 0)
            default: break
            }
            if [PluginSurface862.Fault.duplicate, .wrongCell, .offscreen, .equalGain, .staleName, .twin, .none].contains(fault) {
                let matches = try #require(body["lcd_name_matches"] as? Bool)
                if fault == .equalGain || fault == .none {
                    #expect(matches)
                } else {
                    #expect(!matches)
                }
            }
            if fault == .unknownPeer {
                #expect(body["peer_mixer_index"] as? Int == 25)
                #expect(body["hint"] as? String == "Cannot prove a unique Peak 1 Gain: Mixer strip 25: insert census unread")
                #expect(!(await surface.commands.contains(MCUProtocol.encodeButton(.assignEQ, on: true))))
            }
            if fault == .equalGain {
                #expect(await surface.commands.contains(MCUProtocol.encodeButton(.select, strip: 2, on: true)))
                #expect(body["hint"] as? String == "Peak 1 Gain is not unique across Channel EQ strips")
            }
            let verified = [PluginSurface862.Fault.twin, .staleName, .none, .rememberedChannelView, .rememberedHighBands,
                            .rememberedFrequencyGainMixer, .rememberedFrequencyGainChannel, .bandSteps, .allGains,
                            .selectToast, .translatedToast, .lateTrackOverlay, .delayedSelection, .shifted].contains(fault)
            if verified || fault == .ignoredWrite || fault == .restoreFailed || fault == .lostSlotAfterWrite {
                let pot: UInt8 = fault == .allGains ? 0x12 : (fault == .bandSteps ? 0x15 : 0x11)
                #expect(sent == [[0xB0, pot, 1]], "\(fault): \(body)")
                var last = recorded ? "T00016 T00017 T00018 T00019 T00020 T00021 T00022 T00023 "
                    : bank2Row.replacingOccurrences(of: "Piano  ", with: "PianoA ")
                if fault == .twin { last = last.replacingOccurrences(of: "Rhodes ", with: "PianoA ") }
                if fault == .staleName { last = last.replacingOccurrences(of: "PianoA ", with: "OLD862 ") }
                #expect(body["requested_step_windows"] as? [String] == [bank1Row, last])
                #expect(body["state"] as? String == (verified ? "A" : "B"))
            } else {
                #expect(sent.isEmpty, "\(fault)")
                if ![PluginSurface862.Fault.stalePage, .wrongGain, .missingGain, .partialPage, .lostAfterPush, .changedValue, .switched, .reordered,
                     .stuckMixerView, .stuckPage, .foreignAssignment, .unknownPage, .zoomLit].contains(fault) {
                    let pushed = await surface.pushed
                    #expect(!pushed, "\(fault)")
                }
                #expect(body["state"] as? String == "C", "\(fault): \(body)")
                let bodyWriteAttempted = try #require(body["write_attempted"] as? Bool)
                #expect(!bodyWriteAttempted)
            }
        }
    }
}
