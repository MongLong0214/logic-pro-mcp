@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

// MCUChannel tests use MockMCUTransport to avoid CoreMIDI dependency.

/// AX readback that obeys the #1906 write contract: the first read of a track's fader (the
/// pre-read) differs from the target, so the write proceeds; later reads (the post-read) return
/// the target. With `sent` set, the selected track follows the MCU bytes the channel sent, as
/// Logic's does: it starts at `originalSelection`, bank presses move the window, and a Select
/// press on strip s selects `bank * 8 + s + stripOffset` (a non-zero offset is a stale bank).
/// Without `sent`, `readSelectedTrack` names another track first, then `selectedTrack`.
final class WriteFollowingAXReadback: @unchecked Sendable {
    private let lock = NSLock()
    private var volumeReads: [Int: Int] = [:]
    private var selectReads = 0
    private let volumes: [Int: Double]
    private let selectedTrack: Int?
    private let post: PostRead
    private let originalSelection: Int
    private let stripOffset: Int
    private var sentStorage: (@Sendable () async -> [[UInt8]])?
    /// AX selections, each applied after the first `at` sent messages; Logic shows that track's window.
    private var forced: [(at: Int, track: Int)] = []

    /// What the read after the send returns: the target, nil (AX cannot read), or a fixed value.
    enum PostRead: Sendable { case target, unreadable, value(Double) }

    init(
        volumes: [Int: Double] = [:], selectedTrack: Int? = nil, post: PostRead = .target,
        originalSelection: Int = 5, stripOffset: Int = 0,
        sent: (@Sendable () async -> [[UInt8]])? = nil
    ) {
        self.volumes = volumes
        self.selectedTrack = selectedTrack
        self.post = post
        self.originalSelection = originalSelection
        self.stripOffset = stripOffset
        self.sentStorage = sent
    }

    var sent: (@Sendable () async -> [[UInt8]])? {
        get { lock.withLock { sentStorage } }
        set { lock.withLock { sentStorage = newValue } }
    }

    var readback: MCUChannel.AXReadback {
        MCUChannel.AXReadback(
            readVolume: { track in
                guard let target = self.volumes[track] else { return nil }
                let n = self.nextVolumeRead(track)
                if n == 0 { return target < 0.5 ? target + 0.4 : target - 0.4 }
                switch self.post {
                case .target: return target
                case .unreadable: return nil
                case .value(let v): return v
                }
            },
            readPan: { _ in nil },
            readSelectedTrack: {
                if let sent = self.sent { return self.replaySelection(await sent()) }
                guard let target = self.selectedTrack else { return nil }
                return self.nextSelectRead() == 1 ? target + 1000 : target
            },
            selectTrack: self.sent == nil ? nil : { @Sendable (track: Int) async -> Bool in
                guard let sent = self.sent else { return false }
                let count = await sent().count
                self.lock.withLock { self.forced.append((at: count, track: track)) }
                return true
            }
        )
    }

    private func replaySelection(_ bytes: [[UInt8]]) -> Int {
        var bank = 0
        var selected = originalSelection
        let forced = lock.withLock { self.forced }
        for (index, message) in bytes.enumerated() {
            for force in forced where force.at == index { selected = force.track; bank = force.track / 8 }
            guard message.count == 3, message[0] == 0x90, message[2] > 0 else { continue }
            switch message[1] {
            case MCUProtocol.ButtonFunction.bankRight.rawValue: bank += 1
            case MCUProtocol.ButtonFunction.bankLeft.rawValue: bank = max(0, bank - 1)
            case 0x18...0x1F:
                let strip = Int(message[1]) - 0x18
                // A press that lands back on the original strip is the restore, not a probe.
                let landed = bank * 8 + strip
                selected = landed == originalSelection ? landed : landed + stripOffset
            default: break
            }
        }
        for force in forced where force.at >= bytes.count { selected = force.track; bank = force.track / 8 }
        return selected
    }

    private func nextVolumeRead(_ track: Int) -> Int {
        lock.withLock {
            let n = volumeReads[track, default: 0]
            volumeReads[track] = n + 1
            return n
        }
    }

    private func nextSelectRead() -> Int {
        lock.withLock { selectReads += 1; return selectReads }
    }
}

@Test func testMCUChannelExecuteSetVolume() async {
    let transport = MockMCUTransport()
    let cache = StateCache()
    let channel = MCUChannel(
        transport: transport, cache: cache,
        axReadback: WriteFollowingAXReadback(volumes: [0: 0.7], sent: { await transport.sentBytes }).readback
    )

    let result = await channel.execute(
        operation: "mixer.set_volume",
        params: ["index": "0", "volume": "0.7"]
    )
    #expect(result.isSuccess)

    // Verify PitchBend was sent
    let sent = await transport.sentBytes
    #expect(!sent.isEmpty)
    #expect(sent.contains { $0.first == 0xE0 }) // PitchBend ch0 (after the #1906 Select probe)
}

/// Windows of eight distinct six-character names each, for `LCDBankSurface`'s bank model: every
/// bank step redraws a different upper row, so the verified bank walk behind every strip-relative
/// write (#1020) can witness each step.
private func distinctBankWindows(_ count: Int) -> [String] {
    (0..<count).map { bank in
        (0..<8).map { "W\(bank)S\($0)".padding(toLength: 7, withPad: " ", startingAt: 0) }.joined()
    }
}

/// A channel on a surface that banks the way Logic 12.3 does, with the upper row already drawn.
private func makeBankingChannel(
    windows: Int,
    axReadback: MCUChannel.AXReadback? = nil,
    following: WriteFollowingAXReadback? = nil
) async -> (channel: MCUChannel, surface: LCDBankSurface) {
    let rows = distinctBankWindows(windows)
    let surface = LCDBankSurface(response: .windows(rows))
    following?.sent = { await surface.sentBytes }
    let channel = MCUChannel(
        transport: surface, cache: StateCache(), axReadback: following?.readback ?? axReadback,
        sleep: CountingSleeper().closure
    )
    await surface.attach(channel: channel)
    await surface.seedUpperRow(rows[0])
    return (channel, surface)
}

@Test func testMCUBankingAtomic() async {
    let (channel, surface) = await makeBankingChannel(
        windows: 2, following: WriteFollowingAXReadback(volumes: [12: 0.5])
    )

    // Track 12 → needs banking (bank 1, strip 4)
    let result = await channel.execute(
        operation: "mixer.set_volume",
        params: ["index": "12", "volume": "0.5"]
    )
    #expect(result.isSuccess)

    // Verify banking sequence: bankRight → Select probe on strip 4 (#1906 strip binding) →
    // fader → bankLeft (restore), then the original selection (track 5) is selected again.
    let sent = await surface.sentBytes
    #expect(Array(sent.prefix(7)) == [
        MCUProtocol.encodeButton(.bankRight, on: true),
        MCUProtocol.encodeButton(.bankRight, on: false),
        MCUProtocol.encodeButton(.select, strip: 4, on: true),
        MCUProtocol.encodeButton(.select, strip: 4, on: false),
        MCUProtocol.encodeFader(track: 4, value: 0.5),
        MCUProtocol.encodeButton(.bankLeft, on: true),
        MCUProtocol.encodeButton(.bankLeft, on: false),
    ])
    #expect(sent.contains(MCUProtocol.encodeButton(.select, strip: 5, on: true)))
}

@Test func testMCUBankingQueueDuringBank() async {
    let (channel, _) = await makeBankingChannel(
        windows: 2, following: WriteFollowingAXReadback(volumes: [12: 0.5, 0: 0.8])
    )

    // Fire two commands that need different banks concurrently
    async let r1 = channel.execute(operation: "mixer.set_volume", params: ["index": "12", "volume": "0.5"])
    async let r2 = channel.execute(operation: "mixer.set_volume", params: ["index": "0", "volume": "0.8"])

    let result1 = await r1
    let result2 = await r2
    #expect(result1.isSuccess)
    #expect(result2.isSuccess)
}

@Test func testMCUConnectionStateTracking() async {
    let transport = MockMCUTransport()
    let cache = StateCache()
    let channel = MCUChannel(transport: transport, cache: cache)

    // Simulate feedback
    await channel.handleFeedback(.noteOn(channel: 0, note: 0x5E, velocity: 0x7F))

    let conn = await cache.getMCUConnection()
    #expect(conn.isConnected)
}

@Test func testMCUChannelHealthCheck() async {
    let transport = MockMCUTransport()
    let cache = StateCache()
    let channel = MCUChannel(transport: transport, cache: cache)

    let health = await channel.healthCheck()
    // Without start(), should report basic status
    #expect(health.detail.count > 0)
}

@Test func issue736ObservedEmptyForeignCensusDoesNotClaimAnotherMCUOwner() async {
    let emptyForeignCensus = VirtualMIDIEndpointCensus(endpointCount: 0, hasForeignEndpoint: true)
    let transport = MockMCUTransport(endpointCensus: emptyForeignCensus)
    let channel = MCUChannel(transport: transport, cache: StateCache())

    let health = await channel.healthCheck()

    let doesNotClaimAnotherOwner = !health.detail.contains("did not create")
        && !health.detail.contains("Another server instance")
    #expect(doesNotClaimAnotherOwner)
}

@Test func testMCUStartRequiresFeedbackBeforeHealthy() async throws {
    let transport = MockMCUTransport()
    let cache = StateCache()
    let channel = MCUChannel(transport: transport, cache: cache)

    try await channel.start()

    let conn = await cache.getMCUConnection()
    #expect(!(conn.isConnected))
    #expect(!(conn.registeredAsDevice))

    let health = await channel.healthCheck()
    #expect(!(health.available))
    #expect(health.detail.contains("feedback not detected"))
}

@Test func testMCUChannelStartSendsHandshakeAndStopClearsConnection() async throws {
    let transport = MockMCUTransport()
    let cache = StateCache()
    let channel = MCUChannel(transport: transport, cache: cache)

    try await channel.start()

    let sentBeforeStop = await transport.sentBytes
    let connAfterStart = await cache.getMCUConnection()
    #expect(sentBeforeStop == [MCUProtocol.encodeDeviceQuery()])
    #expect(connAfterStart.portName == "LogicProMCP-MCU-Internal")
    #expect(await transport.startCount == 1)

    await channel.stop()

    let connAfterStop = await cache.getMCUConnection()
    #expect(!(connAfterStop.isConnected))
    #expect(await transport.stopCount == 1)
}

@Test func testMCUChannelStartCallbackRoutesFeedbackAndHandshakeRegistration() async throws {
    let transport = MockMCUTransport()
    let cache = StateCache()
    let channel = MCUChannel(transport: transport, cache: cache)

    try await channel.start()
    await transport.emit(.sysEx([0xF0, 0x00, 0x00, 0x66, 0x14, 0x01, 0x42, 0x00, 0x01, 0xF7]))

    // WS6: feedback is applied by the ordered consumer Task, so the cache update
    // lands after `emit` returns. Poll until the registration is observed rather
    // than reading before the drain runs (the prior `== true` was a dead
    // assertion that hid this ordering gap).
    var conn = await cache.getMCUConnection()
    for _ in 0..<100 where !conn.isConnected {
        try? await Task.sleep(nanoseconds: 5_000_000)  // 5ms
        conn = await cache.getMCUConnection()
    }
    #expect(conn.isConnected)
    #expect(conn.registeredAsDevice)
}

@Test func testMCUChannelTransportCommandsEmitExpectedBytes() async {
    let transport = MockMCUTransport()
    let channel = MCUChannel(transport: transport, cache: StateCache())

    // Each transport command is one press and its release (#862): a press alone is a held button.
    let cases: [(String, MCUProtocol.ButtonFunction)] = [
        ("transport.play", .play),
        ("transport.stop", .stop),
        ("transport.record", .record),
        ("transport.toggle_cycle", .cycle),
        ("transport.toggle_metronome", .click),
    ]

    for (operation, function) in cases {
        let result = await channel.execute(operation: operation, params: [:])
        #expect(result.isSuccess)
        let sent = await transport.sentBytes
        #expect(Array(sent.suffix(2)) == [
            MCUProtocol.encodeButton(function, on: true),
            MCUProtocol.encodeButton(function, on: false),
        ])
    }

    let sent = await transport.sentBytes
    #expect(sent == cases.flatMap { [
        MCUProtocol.encodeButton($0.1, on: true),
        MCUProtocol.encodeButton($0.1, on: false),
    ] })
}

@Test func testMCUChannelPanMasterAndStripButtonCommands() async {
    let transport = MockMCUTransport()
    // #1020: solo and arm read the track before pressing and confirm after; select reads the selected track (#1906).
    let soloPress = MCUProtocol.encodeButton(.solo, strip: 3, on: true)
    let armPress = MCUProtocol.encodeButton(.recArm, strip: 4, on: true)
    let channel = MCUChannel(
        transport: transport,
        cache: StateCache(),
        axReadback: MCUChannel.AXReadback(
            readVolume: { _ in nil },
            readPan: { _ in nil },
            readSelectedTrack: {
                await transport.sentBytes.contains(MCUProtocol.encodeButton(.select, strip: 5, on: true)) ? 5 : 0
            },
            readSoloed: { _ in await transport.sentBytes.contains(soloPress) },
            readArmed: { _ in await transport.sentBytes.contains(armPress) },
            readStripFaders: masterStripReadback(transport).readStripFaders
        )
    )

    let panClockwise = await channel.execute(
        operation: "mixer.set_pan",
        params: ["index": "1", "pan": "0.5"]
    )
    let panCounterClockwise = await channel.execute(
        operation: "mixer.set_pan",
        params: ["index": "2", "pan": "-0.4"]
    )
    let master = await channel.execute(
        operation: "mixer.set_master_volume",
        params: ["volume": "0.75"]
    )
    let solo = await channel.execute(
        operation: "track.set_solo",
        params: ["index": "3", "enabled": "1"]
    )
    let arm = await channel.execute(
        operation: "track.set_arm",
        params: ["index": "4", "enabled": "true"]
    )
    // track.select ignores the enabled flag by design — it's not a toggle,
    // so the channel always presses select (making the track selected).
    // The explicit "enabled:false" here verifies the override is applied.
    let select = await channel.execute(
        operation: "track.select",
        params: ["index": "5", "enabled": "false"]
    )

    // #1906 WP1: no AX pan reading, so the closed V-Pot loop refuses and sends nothing.
    #expect(!panClockwise.isSuccess)
    #expect(!panCounterClockwise.isSuccess)
    #expect(master.isSuccess)
    #expect(solo.isSuccess)
    #expect(arm.isSuccess)
    #expect(select.isSuccess)

    let sent = await transport.sentBytes
    #expect(sent == [
        MCUProtocol.encodeFader(track: 8, value: 0.75),
        MCUProtocol.encodeButton(.solo, strip: 3, on: true),
        MCUProtocol.encodeButton(.solo, strip: 3, on: false),
        MCUProtocol.encodeButton(.recArm, strip: 4, on: true),
        MCUProtocol.encodeButton(.recArm, strip: 4, on: false),
        MCUProtocol.encodeButton(.select, strip: 5, on: true),
        MCUProtocol.encodeButton(.select, strip: 5, on: false),
    ])
}

@Test func testMCUChannelPluginParamAndAutomationModes() async {
    let transport = AutomationTargetSurface(selectedTrack: 0, modes: [.off])
    let channel = MCUChannel(
        transport: transport,
        cache: StateCache(),
        axReadback: MCUChannel.AXReadback(
            readVolume: { _ in nil },
            readPan: { _ in nil },
            readAutomationMode: { track in await transport.mode(at: track) },
            readSelectedTrack: { await transport.selectedTrackIndex() }
        )
    )

    let pluginResult = await channel.execute(
        operation: "mixer.set_plugin_param",
        params: ["param": "9", "value": "0.8"]
    )
    #expect(!pluginResult.isSuccess)

    let automationModes: [(String, MCUProtocol.ButtonFunction)] = [
        ("read", .automationRead),
        ("write", .automationWrite),
        ("touch", .automationTouch),
        ("latch", .automationLatch),
        ("trim", .automationTrim),
    ]

    for (mode, function) in automationModes {
        let result = await channel.execute(
            operation: "track.set_automation",
            params: ["index": "0", "mode": mode]
        )
        #expect(result.isSuccess)
        let sent = await transport.sentBytes
        #expect(Array(sent.suffix(2)) == [
            MCUProtocol.encodeButton(function, on: true),
            MCUProtocol.encodeButton(function, on: false),
        ])
    }

    let invalidAutomation = await channel.execute(
        operation: "track.set_automation",
        params: ["mode": "preview"]
    )
    #expect(!invalidAutomation.isSuccess)
    #expect(invalidAutomation.message.contains("Unknown automation mode"))

    let sent = await transport.sentBytes
    #expect(!(sent.isEmpty))
}

@Test func testMCUChannelHealthReflectsHealthyAndStaleFeedbackModes() async {
    let cache = StateCache()
    let channel = MCUChannel(transport: MockMCUTransport(), cache: cache)

    var connected = await cache.getMCUConnection()
    connected.isConnected = true
    connected.registeredAsDevice = true
    connected.lastFeedbackAt = Date(timeIntervalSinceNow: -6)
    await cache.updateMCUConnection(connected)

    let staleHealth = await channel.healthCheck()
    #expect(staleHealth.available)
    #expect(staleHealth.detail.contains("device registration confirmed"))

    // #851 — the detail no longer says anything about staleness, in either direction. It used to
    // say THAT feedback was stale (never how long); that word was a SECOND derivation of a rule the
    // dispatcher also evaluates, and the two reads could straddle an arriving feedback event and
    // put a stale word beside a fresh boolean in one payload. It is rendered once now, by the
    // dispatcher, from the snapshot it publishes.
    #expect(!staleHealth.detail.contains("stale"))
    #expect(!staleHealth.detail.contains("feedback active"))

    // No clock in the prose either — the original reason this detail was trimmed. `last_feedback_at`
    // carries the age as a machine field; rendering it here too put one fact in two places and only
    // one of them is projected away for byte-stability, so the payload kept moving on its own.
    //
    // Asserted as "no digits" rather than "not (6s)": the defect is a clock in prose, and a reworded
    // "stale for 6 seconds" would pass a check written against the old spelling while being the
    // same defect.
    #expect(!staleHealth.detail.contains { $0.isNumber })

    // A second read a moment later must be byte-identical. This is the property the qualification
    // projection needs and the one the age broke: same connection state, same string.
    let staleAgain = await channel.healthCheck()
    #expect(staleAgain.detail == staleHealth.detail)

    connected.registeredAsDevice = false
    connected.lastFeedbackAt = Date()
    await cache.updateMCUConnection(connected)

    let activeHealth = await channel.healthCheck()
    #expect(activeHealth.available)
    #expect(activeHealth.detail.contains("device registration not confirmed"))
    // Same connection, opposite staleness — and the detail is UNCHANGED except for the registration
    // clause it does own. That is the property #851 needs: nothing in this string moves with the
    // clock, so it cannot disagree with a boolean taken at another instant.
    #expect(!activeHealth.detail.contains("stale"))
}

@Test func testMCUChannelUnknownOperationFails() async {
    let result = await MCUChannel(transport: MockMCUTransport(), cache: StateCache()).execute(
        operation: "mixer.flip_channel_strip",
        params: [:]
    )

    #expect(!result.isSuccess)
    #expect(result.message.contains("Unknown MCU operation"))
}

// MARK: - v3.1.2 P0-1 — Honest Contract envelope on remaining MCU surfaces.
// Pre-v3.1.2 these returned free-form `"select on for track 56"` /
// `"Transport: play"` / `"Automation mode: read"` strings; agents had to
// regex-parse to know whether the press landed. Now every MCU mutating op
// returns the same 3-state contract every other channel honors, with
// `readback_unavailable` because the MCU button surface is LED-only and the
// echo isn't yet plumbed to StateCache.

private func decodeMCUJSON(_ s: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? [:]
}

@Test func testMCUChannelRejectsMissingOrInvalidDirectMutationParams() async {
    let transport = MockMCUTransport()
    let channel = MCUChannel(transport: transport, cache: StateCache())
    let cases: [(operation: String, params: [String: String], hintFragment: String)] = [
        ("mixer.set_volume", ["volume": "0.5"], "'index'"),
        ("mixer.set_volume", ["index": "0"], "'volume'"),
        ("mixer.set_volume", ["index": "0", "volume": "1.5"], "between 0.0 and 1.0"),
        ("mixer.set_pan", ["index": "0", "pan": "2"], "between -1.0 and 1.0"),
        ("mixer.set_master_volume", [:], "'volume'"),
        ("track.set_solo", ["index": "3"], "'enabled'"),
        ("track.set_arm", ["enabled": "true"], "'index'"),
        ("track.set_mute", ["index": "3", "enabled": "yes"], "'enabled'"),
        ("track.select", [:], "'index'"),
        ("track.set_automation", [:], "'mode'"),
        ("track.set_automation", ["mode": "preview"], "Unknown automation mode"),
    ]

    for item in cases {
        let result = await channel.execute(operation: item.operation, params: item.params)
        #expect(!result.isSuccess, "\(item.operation) should reject invalid params")
        let obj = decodeMCUJSON(result.message)
        #expect(!((obj["success"] as? Bool)!))
        #expect(obj["error"] as? String == "invalid_params")
        #expect(obj["operation"] as? String == item.operation)
        #expect(obj["channel"] as? String == "MCU")
        #expect(((obj["hint"] as? String)?.contains(item.hintFragment))!)
    }

    let sent = await transport.sentBytes
    #expect(sent.isEmpty)
}

@Test func testStripButtonReturnsHonestContractEnvelope() async {
    // Track 56 is bank 7: the walk steps seven verified banks out and seven back (#1020).
    let (channel, _) = await makeBankingChannel(
        windows: 8, axReadback: WriteFollowingAXReadback(selectedTrack: 56).readback
    )

    let result = await channel.execute(
        operation: "track.select",
        params: ["index": "56"]
    )
    #expect(result.isSuccess)
    let obj = decodeMCUJSON(result.message)
    #expect((obj["success"] as? Bool)!, "envelope must carry success:true")
    #expect((obj["verified"] as? Bool)!, "State A only because the AX selected-track read named track 56")
    #expect(obj["verification_source"] as? String == "ax_selected_track")
    #expect(obj["track"] as? Int == 56)
    #expect(obj["function"] as? String == "select")
    // track.select forces enabled:true regardless of the inbound flag (it's
    // not a toggle); the envelope mirrors that decision so callers can audit.
    #expect((obj["enabled"] as? Bool)!)

    // Mute / Solo / Arm honor the inbound enabled flag — and since #1020 they are sets, not
    // toggles: with no track reading this channel sends nothing and refuses non-terminally,
    // instead of the old State B behind a press that could have cleared the flag it was asked
    // to set.
    let mute = await channel.execute(
        operation: "track.set_mute",
        params: ["index": "3", "enabled": "false"]
    )
    #expect(!mute.isSuccess)
    let muteObj = decodeMCUJSON(mute.message)
    #expect(muteObj["function"] as? String == "mute")
    #expect(!((muteObj["enabled"] as? Bool)!))
    #expect(muteObj["state"] as? String == "C")
    #expect(muteObj["error"] as? String == "track_state_unreadable")
    #expect(!((muteObj["write_attempted"] as? Bool)!))
}

@Test func testSendTransportReturnsHonestContractEnvelope() async {
    let channel = MCUChannel(transport: MockMCUTransport(), cache: StateCache())

    for op in [
        "transport.play", "transport.stop", "transport.record", "transport.toggle_cycle",
        "transport.toggle_metronome"
    ] {
        let result = await channel.execute(operation: op, params: [:])
        #expect(result.isSuccess, "\(op) should produce State B envelope")
        let obj = decodeMCUJSON(result.message)
        #expect((obj["success"] as? Bool)!, "\(op): envelope success:true")
        #expect(!((obj["verified"] as? Bool)!), "\(op): MCU transport buttons are press-only")
        #expect(
            obj["reason"] as? String == "readback_unavailable",
            "\(op): expected readback_unavailable, got \(obj["reason"] ?? "nil")"
        )
        #expect(obj["function"] as? String == "transport")
        #expect(!(((obj["command"] as? String)?.isEmpty)!))
    }
}

@Test func testSetAutomationReturnsHonestContractEnvelope() async {
    let channel = MCUChannel(transport: MockMCUTransport(), cache: StateCache())

    let result = await channel.execute(
        operation: "track.set_automation",
        params: ["index": "0", "mode": "write"]
    )
    #expect(result.isSuccess)
    let obj = decodeMCUJSON(result.message)
    #expect((obj["success"] as? Bool)!)
    #expect(!((obj["verified"] as? Bool)!))
    #expect(obj["reason"] as? String == "readback_unavailable")
    #expect(obj["mode"] as? String == "write")
    #expect(obj["function"] as? String == "set_automation")
}

@Test func setAutomationSelectsAndMutatesOnlyRequestedTrack() async {
    let transport = AutomationTargetSurface(
        selectedTrack: 0,
        modes: [.read, .read, .read]
    )
    let readback = MCUChannel.AXReadback(
        readVolume: { _ in nil },
        readPan: { _ in nil },
        readAutomationMode: { track in await transport.mode(at: track) },
        readSelectedTrack: { await transport.selectedTrackIndex() }
    )
    let channel = MCUChannel(
        transport: transport,
        cache: StateCache(),
        axReadback: readback
    )

    let result = await channel.execute(
        operation: "track.set_automation",
        params: ["index": "2", "mode": "write"]
    )
    let body = decodeMCUJSON(result.message)

    #expect(body["state"] as? String == "A")
    #expect((body["verified"] as? Bool)!)
    #expect(body["write_source"] == nil)
    #expect(body["verification_source"] == nil)
    #expect(await transport.mode(at: 0) == .read)
    #expect(await transport.mode(at: 2) == .write)
    #expect(await transport.events == ["select:2", "automation:write:2"])
}

@Test func setAutomationAlreadyMatchingRequestedTrackDoesNotMutateSelectedTrack() async {
    let transport = AutomationTargetSurface(
        selectedTrack: 0,
        modes: [.read, .read, .write]
    )
    let channel = MCUChannel(
        transport: transport,
        cache: StateCache(),
        axReadback: MCUChannel.AXReadback(
            readVolume: { _ in nil },
            readPan: { _ in nil },
            readAutomationMode: { track in await transport.mode(at: track) },
            readSelectedTrack: { await transport.selectedTrackIndex() }
        )
    )

    let result = await channel.execute(
        operation: "track.set_automation",
        params: ["index": "2", "mode": "write"]
    )
    let body = decodeMCUJSON(result.message)

    #expect(body["state"] as? String == "A")
    #expect((body["verified"] as? Bool)!)
    #expect(await transport.mode(at: 0) == .read)
    #expect(await transport.mode(at: 2) == .write)
    #expect(await transport.sentBytes.isEmpty)
}

@Test func setAutomationSelectionMismatchNeverSendsGlobalAutomation() async {
    let transport = AutomationTargetSurface(
        selectedTrack: 0,
        modes: [.read, .read, .read],
        selectionApplies: false
    )
    let channel = MCUChannel(
        transport: transport,
        cache: StateCache(),
        axReadback: MCUChannel.AXReadback(
            readVolume: { _ in nil },
            readPan: { _ in nil },
            readAutomationMode: { track in await transport.mode(at: track) },
            readSelectedTrack: { await transport.selectedTrackIndex() }
        )
    )

    let result = await channel.execute(
        operation: "track.set_automation",
        params: ["index": "2", "mode": "write"]
    )
    let body = decodeMCUJSON(result.message)

    #expect(body["state"] as? String == "B")
    #expect(!((body["verified"] as? Bool)!))
    #expect(body["reason"] as? String == "readback_mismatch")
    #expect((body["write_attempted"] as? Bool)!)
    #expect(!((body["automation_write_attempted"] as? Bool)!))
    #expect(body["observed_selected_track"] as? Int == 0)
    #expect(await transport.mode(at: 0) == .read)
    #expect(await transport.mode(at: 2) == .read)
    #expect(await transport.events == ["select:2"])
}

@Test func setAutomationUnreadableAXModeIsUnavailableNotSyntheticOff() async {
    let builder = FakeAXRuntimeBuilder()
    let unreadableHeader = builder.element(9_100)
    builder.setAttribute(unreadableHeader, kAXTitleAttribute as String, "Bare Track")
    let axRuntime = builder.makeAXRuntime()
    let transport = AutomationTargetSurface(selectedTrack: 0, modes: [.read])
    let channel = MCUChannel(
        transport: transport,
        cache: StateCache(),
        axReadback: MCUChannel.AXReadback(
            readVolume: { _ in nil },
            readPan: { _ in nil },
            readAutomationMode: { _ in
                AXValueExtractors.extractTrackAutomationModeIfReadable(
                    from: unreadableHeader,
                    runtime: axRuntime
                )
            },
            readSelectedTrack: { await transport.selectedTrackIndex() }
        )
    )

    let result = await channel.execute(
        operation: "track.set_automation",
        params: ["index": "0", "mode": "write"]
    )
    let body = decodeMCUJSON(result.message)

    #expect(body["state"] as? String == "B")
    #expect(!((body["verified"] as? Bool)!))
    #expect(body["reason"] as? String == "readback_unavailable")
    #expect(body["observed_mode"] == nil)
}

// MARK: - Mock Transport

actor MockMCUTransport: MCUTransportProtocol {
    var sentBytes: [[UInt8]] = []
    var startCount = 0
    var stopCount = 0
    private let endpointCensusValue: VirtualMIDIEndpointCensus
    private var onReceive: (@Sendable (MIDIFeedback.Event) -> Void)?

    init(endpointCensus: VirtualMIDIEndpointCensus = .none) {
        endpointCensusValue = endpointCensus
    }

    func send(_ bytes: [UInt8]) {
        sentBytes.append(bytes)
    }

    func start(onReceive: @escaping @Sendable (MIDIFeedback.Event) -> Void) async throws {
        startCount += 1
        self.onReceive = onReceive
    }

    func endpointCensus() -> VirtualMIDIEndpointCensus {
        endpointCensusValue
    }

    func stop() {
        stopCount += 1
        sentBytes.removeAll()
    }

    func emit(_ event: MIDIFeedback.Event) {
        onReceive?(event)
    }
}

private actor AutomationTargetSurface: MCUTransportProtocol {
    private var currentBank = 0
    private var selectedTrack: Int
    private var modes: [AutomationMode]
    private let selectionApplies: Bool
    private(set) var sentBytes: [[UInt8]] = []
    private(set) var events: [String] = []

    init(
        selectedTrack: Int,
        modes: [AutomationMode],
        selectionApplies: Bool = true
    ) {
        self.selectedTrack = selectedTrack
        self.modes = modes
        self.selectionApplies = selectionApplies
    }

    func send(_ bytes: [UInt8]) {
        sentBytes.append(bytes)
        guard let button = MCUProtocol.decodeButton(bytes), button.on else { return }
        switch button.function {
        case .bankLeft:
            currentBank = max(0, currentBank - 1)
        case .bankRight:
            currentBank += 1
        case .select:
            let requestedTrack = currentBank * 8 + button.strip
            events.append("select:\(requestedTrack)")
            if selectionApplies {
                selectedTrack = requestedTrack
            }
        case .automationRead:
            setSelectedMode(.read)
        case .automationWrite:
            setSelectedMode(.write)
        case .automationTrim:
            setSelectedMode(.trim)
        case .automationTouch:
            setSelectedMode(.touch)
        case .automationLatch:
            setSelectedMode(.latch)
        default:
            break
        }
    }

    func mode(at track: Int) -> AutomationMode? {
        modes.indices.contains(track) ? modes[track] : nil
    }

    func selectedTrackIndex() -> Int { selectedTrack }

    func start(onReceive: @escaping @Sendable (MIDIFeedback.Event) -> Void) async throws {}
    func stop() {}

    private func setSelectedMode(_ mode: AutomationMode) {
        guard modes.indices.contains(selectedTrack) else { return }
        modes[selectedTrack] = mode
        events.append("automation:\(mode.rawValue):\(selectedTrack)")
    }
}
