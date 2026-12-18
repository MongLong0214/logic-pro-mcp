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
    ("mixer.set_pan", [ChannelID.accessibility]),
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

// MARK: - MCU handler: readback still required

private actor VolumeTrack {
    var value: Double?
    init(_ value: Double?) { self.value = value }
    func set(_ v: Double?) { value = v }
}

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

@Test func issue1906MCUVolumeEchoAloneIsNotStateA() async throws {
    // The AX fader reads before the write but never shows the new value: the echo, even if
    // it came, cannot say which track moved.
    let track = VolumeTrack(0.2)
    let readback = MCUChannel.AXReadback(
        readVolume: { _ in await track.value },
        readPan: { _ in nil }
    )
    let transport = MockMCUTransport()
    let channel = MCUChannel(transport: transport, cache: StateCache(), axReadback: readback)
    let echo = Task.detached(priority: .high) {
        while !Task.isCancelled {
            await channel.handleFeedback(.pitchBend(channel: 0, value: UInt16(0.5 * 16383.0)))
            try? await Task.sleep(nanoseconds: 8_000_000)
        }
    }
    defer { echo.cancel() }

    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "0", "volume": "0.5"])
    echo.cancel()
    let obj = decode(result.message)
    #expect(!(try #require(obj["verified"] as? Bool)))
    #expect(try #require(obj["write_attempted"] as? Bool))
    #expect(obj["verify_source"] as? String == "ax_readback")
}

@Test func issue1906MCUVolumeIsStateAOnTargetTrackAXReadback() async throws {
    let track = VolumeTrack(0.2)
    let transport = MockMCUTransport()
    let readback = MCUChannel.AXReadback(
        readVolume: { _ in
            // Logic moved the fader once the MCU bytes went out.
            if await !transport.sentBytes.isEmpty { await track.set(0.5) }
            return await track.value
        },
        readPan: { _ in nil }
    )
    let channel = MCUChannel(transport: transport, cache: StateCache(), axReadback: readback)

    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "0", "volume": "0.5"])
    let obj = decode(result.message)
    #expect(result.isSuccess)
    #expect(try #require(obj["verified"] as? Bool))
    #expect(obj["verify_source"] as? String == "ax_readback")
    #expect(obj["observed_ax_before"] as? Double == 0.2)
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

@Test func issue1906MCUSelectUnconfirmedIsStateB() async throws {
    let transport = MockMCUTransport()
    let readback = MCUChannel.AXReadback(
        readVolume: { _ in nil }, readPan: { _ in nil }, readSelectedTrack: { 0 }
    )
    let channel = MCUChannel(transport: transport, cache: StateCache(), axReadback: readback, sleep: { _ in })

    let result = await channel.execute(operation: "track.select", params: ["index": "2"])
    let obj = decode(result.message)
    #expect(!(try #require(obj["verified"] as? Bool)))
    #expect(try #require(obj["write_attempted"] as? Bool))
    #expect(obj["observed"] as? Int == 0)
}

@Test func issue1906MCUSelectConfirmedIsStateA() async throws {
    let transport = MockMCUTransport()
    let readback = MCUChannel.AXReadback(
        readVolume: { _ in nil }, readPan: { _ in nil },
        readSelectedTrack: { await transport.sentBytes.isEmpty ? 0 : 2 }
    )
    let channel = MCUChannel(transport: transport, cache: StateCache(), axReadback: readback)

    let result = await channel.execute(operation: "track.select", params: ["index": "2"])
    let obj = decode(result.message)
    #expect(result.isSuccess)
    #expect(try #require(obj["verified"] as? Bool))
    #expect(obj["verification_source"] as? String == "ax_selected_track")
}
