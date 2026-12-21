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
    ("transport.play", [ChannelID.appleScript, .mcu, .accessibility, .coreMIDI, .cgEvent]),
    ("transport.stop", [ChannelID.mcu, .cgEvent, .accessibility, .coreMIDI, .appleScript]),
    ("transport.record", [ChannelID.mcu, .appleScript, .accessibility, .coreMIDI, .cgEvent]),
    ("transport.toggle_cycle", [ChannelID.mcu, .accessibility, .midiKeyCommands, .cgEvent]),
    ("transport.toggle_metronome", [ChannelID.mcu, .accessibility, .midiKeyCommands, .cgEvent]),
    ("track.select", [ChannelID.mcu, .accessibility]),
    ("track.set_mute", [ChannelID.mcu, .accessibility, .cgEvent]),
    ("track.set_solo", [ChannelID.mcu, .accessibility, .cgEvent]),
    ("track.set_arm", [ChannelID.mcu, .accessibility, .cgEvent]),
    ("mixer.set_volume", [ChannelID.mcu, .accessibility]),
    ("mixer.set_pan", [ChannelID.mcu, .accessibility]),
    ("transport.goto_position", [ChannelID.mcu, .accessibility, .coreMIDI, .cgEvent]),
    ("plugin.get_param_verified", [ChannelID.osc, .accessibility]),
    ("plugin.get_channel_eq_state_verified", [ChannelID.osc, .accessibility]),
    ("plugin.plan_parameter_changes", [ChannelID.osc]),
    ("plugin.get_inventory", [ChannelID.osc, .accessibility]),
    ("mixer.set_send_level_verified", [ChannelID.osc, .accessibility]),
])
func issue1906RouteOrder(operation: String, expected: [ChannelID]) {
    #expect(ChannelRouter.v2RoutingTable[operation] == expected)
}

@Test func issue1906VolumeFallsBackToAXWhenMCUIsAbsent() async {
    let router = ChannelRouter()
    let accessibility = MockChannel(id: .accessibility)
    let mcu = MockChannel(id: .mcu, available: false)
    await router.register(accessibility)
    await router.register(mcu)

    let result = await router.route(operation: "mixer.set_volume", params: ["index": "0", "volume": "0.7"])
    #expect(result.isSuccess)
    #expect(await mcu.executedOps.isEmpty)
    #expect(await accessibility.executedOps.map(\.0) == ["mixer.set_volume"])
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

@Test func issue1906VolumePrefersMCUWhenAvailable() async {
    let router = ChannelRouter()
    let accessibility = MockChannel(id: .accessibility)
    let mcu = MockChannel(id: .mcu)
    await router.register(accessibility)
    await router.register(mcu)

    let result = await router.route(operation: "mixer.set_volume", params: ["index": "0", "volume": "0.7"])
    #expect(result.isSuccess)
    #expect(await mcu.executedOps.map(\.0) == ["mixer.set_volume"])
    #expect(await accessibility.executedOps.isEmpty)
}

// MARK: - MCU handler: readback and strip binding still required

private func bindingChannel(
    _ helper: WriteFollowingAXReadback
) -> (MCUChannel, MockMCUTransport) {
    let transport = MockMCUTransport()
    helper.sent = { await transport.sentBytes }
    let channel = MCUChannel(
        transport: transport, cache: StateCache(), axReadback: helper.readback, sleep: { _ in }
    )
    return (channel, transport)
}

private func faderSent(_ bytes: [[UInt8]]) -> Bool { bytes.contains { ($0.first ?? 0) & 0xF0 == 0xE0 } }

@Test func issue1906MCUVolumeWithoutAXReadingSendsNothingAndRefusesNonTerminally() async throws {
    let transport = MockMCUTransport()
    let channel = MCUChannel(transport: transport, cache: StateCache())

    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "0", "volume": "0.5"])
    #expect(!result.isSuccess)
    let obj = decode(result.message)
    #expect(obj["error"] as? String == "track_state_unreadable")
    #expect(!(try #require(obj["write_attempted"] as? Bool)))
    #expect(await transport.sentBytes.isEmpty)
}

@Test func issue1906MCUVolumeIsStateAOnlyAfterBindingAndTargetReadback() async throws {
    let (channel, transport) = bindingChannel(WriteFollowingAXReadback(volumes: [2: 0.5]))

    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "2", "volume": "0.5"])
    let obj = decode(result.message)
    #expect(result.isSuccess)
    #expect(try #require(obj["verified"] as? Bool))
    #expect(obj["verify_source"] as? String == "ax_readback")
    #expect(try #require(obj["selection_probe_attempted"] as? Bool))
    #expect(try #require(obj["selection_restored"] as? Bool))
    let sent = await transport.sentBytes
    let probe = try #require(sent.firstIndex(of: MCUProtocol.encodeButton(.select, strip: 2, on: true)))
    let fader = try #require(sent.firstIndex { ($0.first ?? 0) & 0xF0 == 0xE0 })
    #expect(probe < fader)
}

@Test func issue1906MCUVolumeEchoAloneIsNotStateA() async throws {
    // The fader moved somewhere, but the target track's AX fader never shows the value.
    let (channel, _) = bindingChannel(WriteFollowingAXReadback(volumes: [0: 0.5], post: .value(0.2)))

    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "0", "volume": "0.5"])
    let obj = decode(result.message)
    #expect(!(try #require(obj["verified"] as? Bool)))
    #expect(try #require(obj["write_attempted"] as? Bool))
    #expect(obj["verify_source"] as? String == "ax_readback")
}

@Test func issue1906MCUVolumeOnAWrongStripSendsNoFaderAndFallsThrough() async throws {
    // Stale bank: the Select probe on strip 2 selects track 3, so strip 2 is not track 2.
    let (channel, transport) = bindingChannel(
        WriteFollowingAXReadback(volumes: [2: 0.5], stripOffset: 1)
    )

    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "2", "volume": "0.5"])
    #expect(!result.isSuccess)
    let obj = decode(result.message)
    #expect(obj["error"] as? String == "bank_walk_unverified")
    #expect(!(try #require(obj["write_attempted"] as? Bool)))
    #expect(obj["observed_selected_track"] as? Int == 3)
    #expect(try #require(obj["selection_restored"] as? Bool))
    #expect(!faderSent(await transport.sentBytes))

    // The bank is now untrusted: the next strip write refuses before sending anything.
    let before = await transport.sentBytes.count
    let again = await channel.execute(operation: "mixer.set_volume", params: ["index": "2", "volume": "0.9"])
    #expect(!again.isSuccess)
    #expect(await transport.sentBytes.count == before)
}

@Test func issue1906RouterSetsVolumeThroughAXAfterAWrongStripRefusal() async throws {
    let router = ChannelRouter()
    let (mcu, _) = bindingChannel(WriteFollowingAXReadback(volumes: [2: 0.5], stripOffset: 1))
    await mcu.handleFeedback(.noteOn(channel: 0, note: 0x5E, velocity: 0x7F))
    let accessibility = MockChannel(id: .accessibility)
    await router.register(mcu)
    await router.register(accessibility)

    let result = await router.route(operation: "mixer.set_volume", params: ["index": "2", "volume": "0.5"])
    #expect(result.isSuccess)
    #expect(await accessibility.executedOps.map(\.0) == ["mixer.set_volume"])
}

@Test func issue1906MCUVolumeReadbackIsPolled() async throws {
    // The AX fader lags: the first three post-reads still show the old value.
    let reads = Counter()
    let transport = MockMCUTransport()
    let helper = WriteFollowingAXReadback(sent: { await transport.sentBytes })
    let base = helper.readback
    let readback = MCUChannel.AXReadback(
        readVolume: { _ in
            let n = await reads.next()
            return n <= 4 ? 0.1 : 0.5   // read 1 is the pre-read
        },
        readPan: { _ in nil },
        readSelectedTrack: base.readSelectedTrack
    )
    let channel = MCUChannel(transport: transport, cache: StateCache(), axReadback: readback, sleep: { _ in })

    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "0", "volume": "0.5"])
    #expect(try #require(decode(result.message)["verified"] as? Bool))
    #expect(await reads.value >= 5)
}

private actor Counter {
    var value = 0
    func next() -> Int { value += 1; return value }
}

@Test func issue1906MCUVolumeAlreadyAtTargetSendsNothing() async throws {
    let transport = MockMCUTransport()
    let readback = MCUChannel.AXReadback(readVolume: { _ in 0.5 }, readPan: { _ in nil })
    let channel = MCUChannel(transport: transport, cache: StateCache(), axReadback: readback)

    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "0", "volume": "0.5"])
    #expect(try #require(decode(result.message)["verified"] as? Bool))
    #expect(!(try #require(decode(result.message)["write_attempted"] as? Bool)))
    #expect(await transport.sentBytes.isEmpty)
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
    let (channel, transport) = bindingChannel(WriteFollowingAXReadback(stripOffset: 1))

    let result = await channel.execute(operation: "track.select", params: ["index": "2"])
    #expect(!result.isSuccess)
    let obj = decode(result.message)
    #expect(obj["error"] as? String == "bank_walk_unverified")
    #expect(obj["observed_selected_track"] as? Int == 3)
    #expect(try #require(obj["selection_restored"] as? Bool))

    // Bank untrusted: a further strip write sends nothing.
    let before = await transport.sentBytes.count
    let again = await channel.execute(operation: "track.select", params: ["index": "2"])
    #expect(!again.isSuccess)
    #expect(await transport.sentBytes.count == before)
}

@Test func issue1906MCUSelectConfirmedIsStateA() async throws {
    let (channel, _) = bindingChannel(WriteFollowingAXReadback())

    let result = await channel.execute(operation: "track.select", params: ["index": "2"])
    let obj = decode(result.message)
    #expect(result.isSuccess)
    #expect(try #require(obj["verified"] as? Bool))
    #expect(obj["verification_source"] as? String == "ax_selected_track")
}

// #1914 batch qualification: Logic quantized an MCU fader write onto its own 0...233 AX grid
// one raw step short (wanted 173/233 = 0.75789, landed 172/233 = 0.75526) and the 0.03 window
// called it landed, so the exact restore re-read failed. The fake Logic below lands every MCU
// fader write one raw step below the AX taper's step for the sent 14-bit value.
private actor QuantizingFader {
    var raw: Int
    init(raw: Int) { self.raw = raw }
    func apply(_ sent: [[UInt8]], from index: Int) -> Int {
        for message in sent.dropFirst(index) where (message.first ?? 0) & 0xF0 == 0xE0 && message.count == 3 {
            let v = Double(Int(message[1]) | (Int(message[2]) << 7)) / 16383.0
            raw = Int((AXValueExtractors.logicMixerFaderContractToPosition(v) * 233).rounded()) - 1
        }
        return sent.count
    }
    func set(_ r: Int) { raw = r }
}

private actor SeenCount { var n = 0; func set(_ v: Int) { n = v } }

@Test func issue1914MCUVolumeConvergesOnLogicsGridInsteadOfAcceptingAStepShort() async throws {
    let transport = MockMCUTransport()
    let helper = WriteFollowingAXReadback(sent: { await transport.sentBytes })
    let base = helper.readback
    let fader = QuantizingFader(raw: 151)   // 0.6473684 (the #1914 run's value before restore)
    let seen = SeenCount()
    let readback = MCUChannel.AXReadback(
        readVolume: { _ in
            let sent = await transport.sentBytes
            await seen.set(await fader.apply(sent, from: await seen.n))
            return AXValueExtractors.logicMixerFaderPositionToContract(Double(await fader.raw) / 233)
        },
        readPan: { _ in nil },
        readSelectedTrack: base.readSelectedTrack,
        selectTrack: base.selectTrack
    )
    let channel = MCUChannel(transport: transport, cache: StateCache(), axReadback: readback, sleep: { _ in })
    let wanted = 0.7578947368421053

    let result = await channel.execute(
        operation: "mixer.set_volume", params: ["index": "0", "volume": String(wanted)]
    )
    let obj = decode(result.message)
    #expect(try #require(obj["verified"] as? Bool))
    let observed = try #require(obj["observed"] as? Double)
    #expect(Int((AXValueExtractors.logicMixerFaderContractToPosition(observed) * 233).rounded()) == 173)
    #expect(abs(observed - wanted) < 1e-9)
}

@Test func issue1914MCUVolumeAStepOffIsNotAlreadyAtTarget() async throws {
    // 0.7552 is inside the old 0.03 window around 0.7579 but is a different Logic volume.
    let transport = MockMCUTransport()
    let readback = MCUChannel.AXReadback(readVolume: { _ in 0.7552631578947369 }, readPan: { _ in nil })
    let channel = MCUChannel(transport: transport, cache: StateCache(), axReadback: readback)

    let result = await channel.execute(
        operation: "mixer.set_volume", params: ["index": "0", "volume": "0.7578947368421053"]
    )
    // Before #1914 this answered State A "already at target" without sending; now it must try
    // to write (and here refuses, because no selection reader can bind the strip).
    #expect(!result.isSuccess)
}
