@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

// #1906 phase 1: writes that need neither a click nor Logic frontmost go first. These pin the
// order per command, the fallback to AX when the preferred channel is absent or refuses without
// sending, and that an MCU write is State A only on an independent readback.

private func decode(_ s: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? [:]
}

@Test(arguments: [
    ("transport.play", [ChannelID.accessibility, .mcu]),
    ("transport.stop", [ChannelID.accessibility, .mcu]),
    ("transport.record", [ChannelID.accessibility, .mcu]),
    ("transport.toggle_cycle", [ChannelID.mcu, .accessibility]),
    ("transport.toggle_metronome", [ChannelID.mcu, .accessibility, .midiKeyCommands]),
    ("track.select", [ChannelID.mcu, .accessibility]),
    ("track.set_mute", [ChannelID.mcu, .accessibility]),
    ("track.set_solo", [ChannelID.mcu, .accessibility]),
    ("track.set_arm", [ChannelID.mcu, .accessibility]),
    ("mixer.set_volume", [ChannelID.mcu, .accessibility]),
    ("mixer.set_master_volume", [ChannelID.accessibility]),
    ("mixer.set_pan", [ChannelID.mcu, .accessibility]),
    ("transport.goto_position", [ChannelID.accessibility, .mcu, .cgEvent]),
    ("plugin.get_param_verified", [ChannelID.osc, .accessibility]),
    ("plugin.get_channel_eq_state_verified", [ChannelID.osc, .accessibility]),
    ("plugin.plan_parameter_changes", [ChannelID.osc]),
    ("plugin.get_inventory", [ChannelID.osc, .accessibility]),
    ("mixer.set_send_level_verified", [ChannelID.osc, .accessibility]),
])
func issue1906RouteOrder(operation: String, expected: [ChannelID]) {
    #expect(ChannelRouter.v2RoutingTable[operation] == expected)
}

@Test func issue1906TrackMuteFallsBackToAXWhenMCUIsAbsent() async {
    let router = ChannelRouter()
    let accessibility = MockChannel(id: .accessibility)
    let mcu = MockChannel(id: .mcu, available: false)
    await router.register(accessibility)
    await router.register(mcu)

    let result = await router.route(operation: "track.set_mute", params: ["index": "1", "enabled": "true"])
    #expect(result.isSuccess)
    #expect(await accessibility.executedOps.map(\.0) == ["track.set_mute"])
}

// MARK: - MCU handler: readback and strip binding still required

private func bindingChannel(
    _ helper: WriteFollowingAXReadback
) async -> (MCUChannel, MockMCUTransport) {
    let transport = MockMCUTransport()
    helper.sent = { await transport.sentBytes }
    let channel = await singleBankMCU(
        transport: transport, cache: StateCache(), axReadback: helper.readback, sleep: { _ in }
    )
    return (channel, transport)
}

@Test func issue1906MCUSelectWithoutSelectionReadingSendsNothing() async throws {
    let transport = MockMCUTransport()
    let channel = MCUChannel(transport: transport, cache: StateCache())

    let result = await channel.execute(operation: "track.select", params: ["index": "2"])
    #expect(!result.isSuccess)
    let obj = decode(result.message)
    #expect(obj["error"] as? String == "track_state_unreadable")
    #expect(!(try #require(obj["write_attempted"] as? Bool)))
    #expect(await transport.sentBytes.isEmpty)
}

@Test func issue1906MCUSelectOnAWrongTrackRestoresAndFallsThrough() async throws {
    let (channel, transport) = await bindingChannel(WriteFollowingAXReadback(stripOffset: 1))

    let result = await channel.execute(operation: "track.select", params: ["index": "2"])
    #expect(!result.isSuccess)
    let obj = decode(result.message)
    #expect(obj["error"] as? String == "bank_walk_unverified")
    #expect(obj["observed_selected_track"] as? Int == 3)
    #expect(try #require(obj["selection_restored"] as? Bool))

    // AX anchored zero and the MCU restore landed on the original track.
    // Preserve that anchor, but still verify the next press independently.
    let before = await transport.sentBytes.count
    let again = await channel.execute(operation: "track.select", params: ["index": "2"])
    #expect(!again.isSuccess)
    #expect(decode(again.message)["observed_selected_track"] as? Int == 3)
    #expect(await transport.sentBytes.count > before)
}

/// Logic moves the fader of a strip that was just made, but does not answer the surface (2026-12-31).
@Test(arguments: ["mixer.set_volume", "mixer.set_pan"], [true, false])
func aLevelForANewStripStaysOffTheSurface(operation: String, newStrip: Bool) async {
    let transport = MockMCUTransport(), router = ChannelRouter()
    let ax = MockChannel(id: .accessibility)
    await router.register(MCUChannel(transport: transport, cache: StateCache()))
    await router.register(ax)
    _ = await ChannelRouter.$newStrip.withValue(newStrip) {
        await router.route(operation: operation, params: ["index": "0", "level_db": "-6.0", "pan": "0.5"])
    }
    #expect(await ax.executedOps.map(\.0) == [operation])
    #expect(await transport.startCount == (newStrip ? 0 : 1))
}

@Test(arguments: [true, false])
func onlyRestoredMCUSelectMayContinueToAX(restored: Bool) async {
    let router = ChannelRouter()
    let message = HonestContract.encodeStateC(error: .bankWalkUnverified, hint: "stale bank", extras: [
        "operation": "track.select", "selection_probe_attempted": true,
        "selection_before": 2, "selection_restored": restored, "write_attempted": true])
    let ax = MockChannel(id: .accessibility)
    await router.register(MockChannel(id: .mcu, failWith: message))
    await router.register(ax)
    let result = await router.route(operation: "track.select", params: ["index": "3"])
    do {
        let held = result.isSuccess == restored
        #expect(held)
    }
    let calls = await ax.executedOps
    #expect(calls.count == (restored ? 1 : 0))
}

@Test func verifiedZeroAnchorResumesStripAddressingWithoutAnExtraPress() async throws {
    let reader = WriteFollowingAXReadback(originalSelection: 2, stripOffset: 1)
    let (channel, transport) = await bindingChannel(reader)
    // The offset sends strip 1 to 2, even after the one focus detour.
    // Being back on 2 proves restoration, never the zero anchor.
    let mismatch = await channel.execute(operation: "track.select", params: ["index": "1"])
    do {
        let held = decode(mismatch.message)["selection_restored"] as? Bool == true
        #expect(held)
    }
    let before = await transport.sentBytes.count
    #expect(before == 6) // Select 1, 2, 1, each with its release.
    await channel.observeAXBankZero()
    _ = await channel.execute(operation: "track.select", params: ["index": "1"])
    #expect(await transport.sentBytes.count == before)
    let select = try #require(reader.readback.selectTrack)
    #expect(channelResultIsVerified(await select(0)))
    await channel.observeAXBankZero()
    #expect(await transport.sentBytes.count == before)
    _ = await channel.execute(operation: "track.select", params: ["index": "1"])
    #expect(await transport.sentBytes.count > before)
}

@Test func issue1906MCUSelectConfirmedIsStateA() async throws {
    let (channel, _) = await bindingChannel(WriteFollowingAXReadback())

    let result = await channel.execute(operation: "track.select", params: ["index": "2"])
    let obj = decode(result.message)
    #expect(result.isSuccess)
    #expect(try #require(obj["verified"] as? Bool))
    #expect(obj["verification_source"] as? String == "ax_selected_track")
}

@Test(arguments: [false, true])
func issue1906BackgroundSeekStopsOnUnexpectedMovement(drift: Bool) async throws {
    let p = Issue1516ViewTests.Position(1, 1)
    let runtime = p.b.makeLogicRuntime(appElement: p.app, setAttributeHandler: { _, _, _ in
        p.writes += 1
        p.at.bar += drift ? 2 : 1
        p.show()
        return true
    }, performActionHandler: { _, _ in
        p.writes += 1
        p.at.bar += 10
        p.show()
        return true
    })
    let result = await AccessibilityChannel.backgroundSeek("14.1.1.1", runtime: runtime, clear: { true })
    #expect(result.isSuccess == !drift)
    #expect(decode(result.message)["state"] as? String == "B")
    let seekVerified = try #require(decode(result.message)["verified"] as? Bool)
    #expect(!seekVerified)
    #expect(decode(result.message)["observed"] as? String == (drift ? "13.1" : "14.1"))
    #expect(p.at.bar == (drift ? 13 : 14))
    #expect(p.writes == (drift ? 2 : 4))
    let seekWriteAttempted = try #require(decode(result.message)["write_attempted"] as? Bool)
    #expect(seekWriteAttempted)
}

@Test(arguments: ["3.1.2.1", "3.1.1.2", "3.1.1.1"])
func issue1906BackgroundSeekRefusesUnknownOrPlaying(position: String) async throws {
    let p = Issue1516ViewTests.Position(1, 1, playing: position == "3.1.1.1")
    let runtime = p.b.makeLogicRuntime(appElement: p.app)
    let result = await AccessibilityChannel.backgroundSeek(position, runtime: runtime, clear: { true })
    #expect(!result.isSuccess)
    let seekWriteAttempted = try #require(decode(result.message)["write_attempted"] as? Bool)
    #expect(!seekWriteAttempted)
}

@Test func issue1906BackgroundSeekRefusesUnknownVersionBeforeActivation() async throws {
    let p = Issue1516ViewTests.Position(1, 1)
    let fake = p.b.makeLogicRuntime(appElement: p.app)
    let runtime = AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: fake.ax, focusedApplicationPID: { 6000 })
    let result = await AccessibilityChannel.gotoPositionViaBarSlider(
        params: ["bar": "4"], runtime: runtime, isFrontmost: { false },
        activateLogic: { Issue.record("took focus for an unproved background seek"); return false },
        sleepMicros: { _ in })
    #expect(!result.isSuccess)
    let seekWriteAttempted = try #require(decode(result.message)["write_attempted"] as? Bool)
    #expect(!seekWriteAttempted)
}

@Test func issue1906BackgroundLongSeek() async {
    let p = Issue1516ViewTests.Position(1, 1)
    let runtime = p.b.makeLogicRuntime(appElement: p.app, setAttributeHandler: nil, performActionHandler: { _, _ in
        p.writes += 1
        p.at.bar += 10
        p.show()
        return true
    })
    let result = await AccessibilityChannel.backgroundSeek("1291.1.1.1", runtime: runtime, clear: { true })
    #expect(p.writes == 129)
    #expect(decode(result.message)["observed"] as? String == "1291.1")
    #expect(decode(result.message)["state"] as? String == "B")
}

@Test func issue1906LostFocusAfterStep() async {
    let p = Issue1516ViewTests.Position(1, 1)
    let runtime = p.b.makeLogicRuntime(appElement: p.app, setAttributeHandler: { _, _, _ in
        p.writes += 1
        p.at.bar += 1
        p.show()
        return true
    }, performActionHandler: nil)
    let result = await AccessibilityChannel.backgroundSeek("4.1.1.1", runtime: runtime, clear: { p.writes == 0 })
    #expect(p.writes == 1)
    #expect(!result.isSuccess)
    #expect(decode(result.message)["state"] as? String == "B")
    #expect(decode(result.message)["observed"] as? String == "2.1")
}

@Test func issue1906UnknownFocusedAppCannotActivate() async throws {
    let p = Issue1516ViewTests.Position(1, 1)
    let fake = p.b.makeLogicRuntime(appElement: p.app)
    let runtime = AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: fake.ax,
        focusedApplicationPID: { nil }, observeFrontmost: { ProcessUtils.keyboardOwnershipObservation() })
    let result = await AccessibilityChannel.gotoPositionViaBarSlider(
        params: ["bar": "4"], runtime: runtime, isFrontmost: { false },
        activateLogic: { Issue.record("activation without a focused PID"); return false },
        sleepMicros: { _ in })
    #expect(!result.isSuccess)
    let seekWriteAttempted = try #require(decode(result.message)["write_attempted"] as? Bool)
    #expect(!seekWriteAttempted)
}

private actor MixerEchoPort: MCUTransportProtocol {
    var sink: MCUChannel?
    var packets: [[UInt8]] = []
    func attach(_ channel: MCUChannel) { sink = channel }
    func start(onReceive: @escaping @Sendable (MIDIFeedback.Event) -> Void) async throws {}
    func stop() { sink = nil }
    func send(_ bytes: [UInt8]) async {
        packets.append(bytes)
        if bytes.first == 0xE0 {
            await sink?.handleFeedback(.pitchBend(channel: 0, value: UInt16(bytes[1]) | (UInt16(bytes[2]) << 7)))
        } else if bytes.first == 0xB0 {
            await sink?.handleFeedback(.controlChange(channel: 0, controller: 0x30, value: 6))
        }
    }
}

@Test(arguments: ["volume", "pan", "wrongLCD", "unreadRail", "lostEcho"])
func issue1906MCUMixerProof(scenario: String) async {
    let port = MixerEchoPort(), cache = StateCache()
    let ax = MCUChannel.AXReadback(readSelectedTrack: { 0 }, mixerReading: { _, pan, _ in
        let moved = await !port.packets.isEmpty
        return pan ? (moved ? 0 : -1.0 / 64) : (moved ? -6 : -6.2)
    }, readTrackName: { _ in "Keys" })
    let names = (0..<9).map { $0 == 0 || (scenario == "duplicate" && $0 == 8) ? "Keys" : "Row\($0)" }
    let channel = MCUChannel(transport: port, cache: cache, axReadback: ax,
        stripNames: { Dictionary(uniqueKeysWithValues: names.enumerated().map { ($0.offset, $0.element) }) },
        sleep: { _ in })
    if scenario != "lostEcho" { await port.attach(channel) }
    let row = LCDBankSurface.stripsRow([scenario == "wrongLCD" ? "Drums" : "Keys"], from: 0)
    if scenario == "oldConnection" {
        await cache.updateMCUDisplayRow(upper: true, text: row, offset: 0)
    } else {
        await channel.handleFeedback(.sysEx(LCDBankSurface.lcdFrame(row, offset: 0)))
    }
    await channel.handleFeedback(.noteOn(channel: 0, note: 0x18, velocity: 127))
    await channel.handleFeedback(.noteOn(channel: 0, note: 0x2A, velocity: 127))
    await channel.handleFeedback(.noteOff(channel: 0, note: 0x32, velocity: 0))
    await channel.handleFeedback(.pitchBend(channel: 0, value: 8192))
    await channel.handleFeedback(.controlChange(channel: 0, controller: 0x30, value: 6))
    let pan = scenario == "pan"
    let result = await ControlSelection.$headerOnly.withValue(scenario == "unreadRail") {
        await channel.execute(operation: pan ? "mixer.set_pan" : "mixer.set_volume",
                                       params: ["index": "0", pan ? "pan" : "level_db": pan ? "0" : "-6"])
    }
    let declined = scenario == "wrongLCD" || scenario == "unreadRail"
    let packets = await port.packets
    #expect(packets.count == (declined ? 0 : 1))
    let expected = declined ? "C" : scenario == "lostEcho" ? "B" : "A"
    #expect(decode(result.message)["state"] as? String == expected)
    await port.stop()
}

@Test(arguments: ["mixer.set_volume", "mixer.set_pan"])
func issue1906SingleHeaderNeedsNoSecondView(operation: String) async {
    let f = ControlSelectionTests().fixture(.single)
    let channel = AccessibilityChannel(runtime: .axBacked(
        isTrusted: { true }, isLogicProRunning: { true }, hasVisibleWindow: { true },
        logicRuntime: f.runtime, processRuntime: f.processRuntime, canPostEvents: { false }))
    let field: ControlSelection.Field = operation == "mixer.set_volume" ? .volume : .pan
    let result = await channel.protectSurfaceChain(field, operation: operation, params: ["index": "0"]) {
        #expect(ControlSelection.covered == field)
        return .success(HonestContract.encodeStateA())
    }
    #expect(result.isSuccess)
}

@Test(arguments: ["older", "playing", "subdivision"])
func issue1906InapplicableSliderUsesDialog(_ scenario: String) async throws {
    let p = Issue1516ViewTests.Position(1, 1, playing: scenario == "playing")
    let fake = p.b.makeLogicRuntime(appElement: p.app)
    let runtime = AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: fake.ax,
        focusedApplicationPID: { 6000 }, observeHost: { _ in
            .init(logicVersion: scenario == "older" ? "12.3" : "13.0", logicBuild: "7801")
        })
    let result = await AccessibilityChannel.gotoPositionViaBarSlider(
        params: ["position": scenario == "subdivision" ? "3.1.2.1" : "3.1.1.1"],
        runtime: runtime, isFrontmost: { true }, activateLogic: { false }, sleepMicros: { _ in },
        executeDialogScript: { _ in .success(#"{"result":"OK"}"#) })
    #expect(decode(result.message)["via"] as? String == "dialog")
    #expect(p.writes == 0)
}

@Test(arguments: ["firstRead", "preparation", "document"])
func issue1906SeekKeepsOriginalProject(_ change: String) async throws {
    let p = Issue1516ViewTests.Position(1, 1, playing: true)
    p.b.setAttribute(p.app, "AXWindows", [p.window, p.b.element(90)])
    p.b.setAttribute(p.window, "AXDocument", "file:///A.logicx/")
    let fake = p.b.makeLogicRuntime(appElement: p.app, attributeValueHandler: { element, attribute in
        if change == "firstRead", CFEqual(element, p.play), attribute == "AXValue" {
            p.b.setAttribute(p.app, "AXMainWindow", p.b.element(90))
            p.b.setAttribute(p.app, "AXWindows", [p.b.element(90), p.window])
        }
        return nil
    }, setAttributeHandler: nil, performActionHandler: nil)
    let runtime = AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: fake.ax,
        focusedApplicationPID: { 6000 }, observeHost: { _ in .init(logicVersion: "13.0", logicBuild: "7801") })
    let result = await AccessibilityChannel.gotoPositionViaBarSlider(
        params: ["position": "3.1.1.1"], runtime: runtime, isFrontmost: {
            if change == "preparation" { p.b.setAttribute(p.app, "AXMainWindow", p.b.element(90)) }
            if change == "document" { p.b.setAttribute(p.window, "AXDocument", "file:///B.logicx/") }
            return true
        }, activateLogic: { false }, sleepMicros: { _ in }, executeDialogScript: { _ in
            Issue.record("dialog sought another project")
            return .success(#"{"result":"OK"}"#)
        })
    let attempted = try #require(decode(result.message)["write_attempted"] as? Bool)
    #expect(!attempted)
}

@Test func issue1906ForegroundSeekWithUnreadPID() async throws {
    typealias Fixture = Issue942PostLeafSettlementTests
    let server = Issue942ScriptedWindowServer([Fixture.Screen.logicFront.windows])
    let result = await AccessibilityChannel.gotoPositionViaBarSlider(
        params: ["position": "5.1.1.1"], runtime: Fixture.runtime(server), isFrontmost: { true },
        activateLogic: { Issue.record("unexpected activation"); return false }, sleepMicros: { _ in },
        executeDialogScript: { _ in .success(#"{"result":"OK"}"#) })
    let reply = try Fixture.envelope(result)
    #expect(result.isSuccess)
    #expect(reply["via"] as? String == "dialog")
    #expect(reply["focus_pid_unread"] != nil)
}

@Test(arguments: ["OK", "DIALOG_SUBMISSION_ISSUED: failure after opening"])
func issue1906DialogStillPresentAfterScript(output: String) async throws {
    typealias Fixture = Issue942PostLeafSettlementTests
    let server = Issue942ScriptedWindowServer([Fixture.Screen.logicFront.windows])
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(19061), modal = builder.element(19062)
    builder.setAttribute(modal, "AXTitle", Fixture.ourDialogTitle)
    let base = builder.makeLogicRuntime(pid: Fixture.logicPID, appElement: app)
    let runtime = AXLogicProElements.Runtime(logicProPID: base.logicProPID, ax: base.ax,
        onScreenWindowList: { server.windowList() }, postPopupMenuEscape: { server.postEscape() })
    let result = await AccessibilityChannel.gotoPositionViaBarSlider(
        params: ["bar": "5"], runtime: runtime, isFrontmost: { true },
        activateLogic: { false }, sleepMicros: { _ in },
        executeDialogScript: { _ in
            builder.setAttribute(builder.element(19061), "AXFocusedWindow", builder.element(19062))
            let dialog = Fixture.Screen.appearedOnly(name: Fixture.ourDialogTitle).windows
            server.replaceSequence([dialog, dialog, dialog, Fixture.Screen.logicFront.windows])
            return .success(#"{"result":""# + output + #""}"#)
        })
    let reply = try Fixture.envelope(result)
    #expect(server.escapeCount == 1)
    let settlement = try #require(reply["post_leaf_settlement"] as? [String: Any])
    let settled = try #require(settlement["settled"] as? Bool)
    #expect(settled)
}

@Test func issue1906BackgroundSelectKeepsTypingAppFrontmost() async {
    let f = ControlSelectionTests().fixture(.single)
    f.frontmost = false
    let runtime = AXLogicProElements.Runtime(logicProPID: { f.pid }, ax: f.runtime.ax,
        focusedApplicationPID: { 24600 }, observeHost: { _ in .init(logicVersion: "13.0", logicBuild: "7801") })
    let result = await AccessibilityChannel.defaultSelectTrack(params: ["index": "2"],
        runtime: runtime, processRuntime: f.processRuntime)
    #expect(result.isSuccess)
    #expect(f.selectedRow == 2)
    #expect(f.activations == 0)
}

@Test(arguments: [UIFlow.mute.canonical, UIFlow.solo.canonical, AXLocalePolicy.trackRecordButton.canonical])
func issue1906BackgroundToggleDoesNotUseGlobalKeys(name: String) {
    let f = ControlSelectionTests().fixture(.single)
    let control = f.b.element(1_603_000)
    f.b.setAttribute(control, "AXRole", "AXButton")
    f.b.setAttribute(control, "AXDescription", name)
    f.b.setAttribute(control, "AXValue", "off")
    f.b.setChildren(f.strips[0], [f.b.element(1_600_400), control])
    let runtime = AXLogicProElements.Runtime(logicProPID: { f.pid }, ax: f.runtime.ax,
        focusedApplicationPID: { 24600 }, observeHost: { _ in .init(logicVersion: "13.0", logicBuild: "7801") })
    let target = ControlSelection.directedButton(0, name: name, runtime: runtime)
    let matches = target.map { CFEqual($0, control) } == true
    #expect(matches)
    let ladder = AccessibilityChannel.trackToggleLadder(button: control, buttonName: name, index: 0,
        desired: true, readValue: { false }, runtime: runtime, keyRuntime: .production,
        processRuntime: f.processRuntime, includePress: false)
    #expect(ladder.map { $0.name } == ["press"])
}

@Test(arguments: ["on", "off", "mixed", "absent"])
func issue1906DirectedMuteReadsPressedButton(_ value: String) throws {
    let f = ControlSelectionTests().fixture(.single)
    let control = f.b.element(1_603_000)
    f.b.setAttribute(control, "AXRole", "AXButton")
    f.b.setAttribute(control, "AXDescription", UIFlow.mute.canonical)
    f.b.setChildren(f.strips[0], [f.b.element(1_600_400), control])
    let runtime = AXLogicProElements.Runtime(logicProPID: { f.pid }, ax: f.runtime.ax,
        focusedApplicationPID: { 24600 }, observeHost: { _ in .init(logicVersion: "13.0", logicBuild: "7801") })
    let ladder = AccessibilityChannel.trackToggleLadder(button: f.b.element(1_603_001),
        buttonName: UIFlow.mute.canonical, index: 0, desired: true, readValue: { nil },
        runtime: runtime, keyRuntime: .production, processRuntime: f.processRuntime)
    let rung = try #require(ladder.first)
    if value != "absent" { f.b.setAttribute(control, "AXValue", value) }
    let outcome = rung.actuate({ _ in false })
    switch (value, outcome) {
    case ("on", .alreadyLanded), ("off", .actuated), ("mixed", .refused), ("absent", .refused): break
    default: Issue.record("incorrect directed mute outcome for \(value)")
    }
    #expect(f.b.allActionCalls.count == (value == "off" ? 1 : 0))
}

@Test func issue1906ArmKeepsAttemptAndMCURefusal() async throws {
    let router = ChannelRouter()
    let refusal = HonestContract.encodeStateC(error: .bankWalkUnverified, hint: "unproven strip")
    let press = HonestContract.encodeStateB(reason: .readbackUnavailable,
        extras: ["write_attempted": true, "observed": false, "safe_to_retry": false])
    await router.register(MockChannel(id: .mcu, notSent: refusal))
    await router.register(MockChannel(id: .accessibility, failWith: press))
    let result = await router.route(operation: "track.set_arm", params: ["index": "3", "enabled": "true"])
    let body = decode(result.message)
    #expect(!result.isSuccess)
    #expect(body["state"] as? String == "B")
    #expect(body["fallback_from_hint"] as? String == "unproven strip")
    let observed = try #require(body["observed"] as? Bool)
    #expect(!observed)
}

@Test func issue1906BackgroundArmPrimesTheHeaderSwitch() throws {
    let f = ControlSelectionTests().fixture(.single)
    let b = FakeAXRuntimeBuilder()
    let button = b.element(900)
    b.setAttribute(button, "AXValue", 0)
    let ax = b.makeAXRuntime(attributeValueHandler: { element, key in
        if key == "AXHelp" { b.setAttribute(element, "primed", 1) }
        return nil
    }, setAttributeHandler: nil, performActionHandler: { element, action in
        if action == "AXPress", b.attributeValue(element, "primed") as? Int == 1 {
            b.setAttribute(element, "AXValue", 1)
        }
        return true
    })
    let runtime = AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: ax,
        focusedApplicationPID: { 24600 }, observeHost: { _ in .init(logicVersion: "13.0", logicBuild: "7801") })
    let ladder = AccessibilityChannel.trackToggleLadder(button: button,
        buttonName: AXLocalePolicy.trackRecordButton.canonical, index: 0, desired: true,
        readValue: { false }, runtime: runtime, keyRuntime: .production, processRuntime: f.processRuntime,
        backgroundOnly: true)
    let press = try #require(ladder.first)
    _ = press.actuate({ _ in false })
    #expect(b.attributeValue(button, "AXValue") as? Int == 1)
    #expect(b.allActionCalls.count == 1)
}
