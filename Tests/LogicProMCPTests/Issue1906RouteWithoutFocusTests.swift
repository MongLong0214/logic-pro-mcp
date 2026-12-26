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
    ("mixer.set_volume", [ChannelID.accessibility]),
    ("mixer.set_master_volume", [ChannelID.accessibility]),
    ("mixer.set_pan", [ChannelID.accessibility]),
    ("transport.goto_position", [ChannelID.accessibility, .mcu, .cgEvent]),
    ("plugin.get_param_verified", [ChannelID.osc, .accessibility]),
    ("plugin.get_channel_eq_state_verified", [ChannelID.osc, .accessibility]),
    ("plugin.plan_parameter_changes", [ChannelID.osc]),
    ("plugin.get_inventory", [ChannelID.osc, .accessibility]),
    ("mixer.set_send_level_verified", [ChannelID.accessibility]),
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
