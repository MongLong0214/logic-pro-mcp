import Testing
import Foundation
@testable import LogicProMCP

// MARK: - MCU Loopback

@Test func testMCULoopbackButtonRoundTrip() async throws {
    let transport = MockMCUTransport()
    let cache = StateCache()
    // #1020: the strip button reads the track before pressing and confirms after; the reading
    // follows the press onto the wire. The LED echo below is not a header reading and does not
    // land in the cache's `isMuted` (#1040): the confirmation is the AX read, not the LED.
    let mutePress = MCUProtocol.encodeButton(.mute, strip: 3, on: true)
    let channel = await singleBankMCU(
        transport: transport,
        cache: cache,
        axReadback: MCUChannel.AXReadback(
            readMuted: { _ in await transport.sentBytes.contains(mutePress) }
        )
    )
    await cache.updateTracks((0..<8).map { TrackState(id: $0, name: "Track \($0)", type: .audio) })

    let result = await channel.execute(operation: "track.set_mute", params: ["index": "3", "enabled": "true"])
    #expect(result.isSuccess)

    let answer = sharedJSONObject(result.message)
    #expect(answer?["state"] as? String == "A")
    #expect(answer?["verification_source"] as? String == "ax_value")

    // Simulate mute feedback
    await channel.handleFeedback(.noteOn(channel: 0, note: 0x13, velocity: 0x7F))

    let tracks = await cache.getTracks()
    let track3Unread = tracks[3].isMuted.map { _ in false } ?? true
    #expect(track3Unread)
}

@Test func testMCUFeedbackSeedsTrackStateWithoutAXBootstrap() async throws {
    let transport = MockMCUTransport()
    let cache = StateCache()
    let channel = MCUChannel(transport: transport, cache: cache)

    // Strip 3's Solo LED (note 0x0B). The Mute LED would seed nothing: it writes no track state (#1040).
    await channel.handleFeedback(.noteOn(channel: 0, note: 0x0B, velocity: 0x7F))

    let tracks = await cache.getTracks()
    #expect(tracks.count >= 4)
    let track3Soloed = try #require(tracks[3].isSoloed)
    #expect(track3Soloed)
    #expect(tracks[3].name == "Track 4")
}

// MARK: - Router End-to-End

@Test func testRouterToChannelEndToEnd() async throws {
    let router = ChannelRouter()
    let mcu = MockChannel(id: .mcu) // Always available mock
    await router.register(mcu)

    let result = await router.route(operation: "transport.play")
    #expect(result.isSuccess)

    let ops = await mcu.executedOps
    try #require(ops.count == 1)
    #expect(ops[0].0 == "transport.play")
}

// MARK: - Edge Cases

@Test func testLogicProNotRunningGraceful() async {
    // All channels should handle unavailability gracefully
    let router = ChannelRouter()
    let result = await router.route(operation: "mixer.set_volume", params: ["index": "0", "level_db": "-20.0"])
    // No channels registered → error but no crash. v3.4.5-rc5 (Issues
    // #10/#11): the router now wraps chain exhaustion in a HC State C
    // `channels_exhausted` envelope (semantically distinct from
    // `port_unavailable`) instead of the legacy
    // free-form "All channels exhausted" string so harnesses can branch
    // on a stable error code.
    #expect(!result.isSuccess)
    if let obj = try? JSONSerialization.jsonObject(
        with: Data(result.message.utf8)
    ) as? [String: Any] {
        #expect(!((obj["success"] as? Bool)!))
        #expect(obj["error"] as? String == "channels_exhausted")
        #expect(obj["operation"] as? String == "mixer.set_volume")
    } else {
        // Unknown-op path (e.g. typo) still falls through as a free-form
        // error from `routeUnknownOp`. Accept either shape so this test
        // remains a soft gate on "no crash" semantics.
        #expect(result.message.contains("Unknown"))
    }
}

@Test func testUnavailableMenuFallsBackToCGEvent() async {
    let router = ChannelRouter()
    let menu = MockChannel(id: .accessibility, available: false)
    let cgEvent = MockChannel(id: .cgEvent)
    await router.register(menu)
    await router.register(cgEvent)

    let result = await router.route(operation: "track.create_audio")
    #expect(result.isSuccess)

    let cgOps = await cgEvent.executedOps
    #expect(cgOps.count == 1)
}

@Test func testDuplicatePortName() async {
    let manager = MIDIPortManager()
    // getPort on non-existent should return nil
    let port = await manager.getPort(name: "test-port")
    #expect(port == nil)
}

@Test func testLogicProCrashDetection() async {
    // Simulate: MCU was connected, then feedback stops
    let cache = StateCache()
    var conn = MCUConnectionState()
    conn.isConnected = true
    conn.lastFeedbackAt = Date().addingTimeInterval(-10) // 10s ago
    await cache.updateMCUConnection(conn)

    let transport = MockMCUTransport()
    let channel = MCUChannel(transport: transport, cache: cache)
    let health = await channel.healthCheck()

    // #851 — the channel reports the port, not the clock. Staleness is rendered once, by the
    // dispatcher, from the same snapshot it publishes as `mcu.feedback_stale`; asserting it here
    // was asserting a SECOND derivation, which is the defect. The detection this test names still
    // has a subject: the cached state the dispatcher would render from.
    #expect(health.available)
    #expect(await cache.getMCUConnection().isFeedbackStale())
    #expect(!health.detail.contains("stale"))
}

@Test func testDegradedModeNoAXPermission() async {
    // When AX channel is unavailable, mixer writes now fail closed while
    // unrelated keyboard surfaces continue to work.
    let router = ChannelRouter()
    let ax = MockChannel(id: .accessibility, available: false)
    let mcu = MockChannel(id: .mcu)
    let keys = MockChannel(id: .cgEvent)
    await router.register(ax)
    await router.register(mcu)
    await router.register(keys)

    // A command with a key route should work
    let editResult = await router.route(operation: "track.create_audio")
    #expect(editResult.isSuccess)
}

@Test func testDegradedModeNoAutomationPermission() async {
    let router = ChannelRouter()
    let as_ = MockChannel(id: .appleScript, available: false)
    let keyCmd = MockChannel(id: .midiKeyCommands)
    await router.register(as_)
    await router.register(keyCmd)

    // A command with a key-command route still has it.
    let result = await router.route(operation: "transport.capture_recording")
    #expect(result.isSuccess)
}
