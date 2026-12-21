import Foundation
import Testing
@testable import LogicProMCP

// #1906 WP1: MCU-first writes that read Logic's own state before and after — the LCD name cell,
// the time display, the transport LEDs and the AX pan knob — and refuse non-terminally (nothing
// sent, or nothing more sent) whenever the reading cannot prove the write.

private func wp1Decode(_ s: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? [:]
}

// MARK: - LCD identity parser

@Test func wp1LCDExactNameMatches() {
    let cells = ["Kick", "Snare", "Bass", "", "", "", "", ""]
    #expect(MCULCDIdentity.verdict(trackName: "Snare", cells: cells, strip: 1) == .match)
}

@Test func wp1LCDSevenCharacterTruncationMatches() {
    // A name longer than the cell is drawn cut to it.
    let cells = ["Audio 1", "Lead Vo", "", "", "", "", "", ""]
    #expect(MCULCDIdentity.verdict(trackName: "Lead Vocal Double", cells: cells, strip: 1) == .match)
    #expect(MCULCDIdentity.cellCanShow("Lead Vo", name: "Lead Vocal Double"))
    // Eight characters never fit a cell.
    #expect(!MCULCDIdentity.cellCanShow("Lead Voc", name: "Lead Vocal Double"))
}

@Test func wp1LCDAbbreviationByDeletionMatches() {
    #expect(MCULCDIdentity.cellCanShow("BssGtr", name: "Bass Guitar"))
    #expect(!MCULCDIdentity.cellCanShow("GtrBss", name: "Bass Guitar"))
}

// Live 2026-12-19 (ko project): the 7-bit LCD drops Hangul, so "오디오 1" is drawn as "1".
@Test func wp1LCDComparesTheNameAsTheLCDCanDrawIt() {
    let cells = ["1", "2", "3", "4", "", "", "", ""]
    #expect(MCULCDIdentity.verdict(trackName: "오디오 1", cells: cells, strip: 0) == .match)
    #expect(MCULCDIdentity.verdict(trackName: "오디오 2", cells: cells, strip: 0) == .mismatch(observed: "1"))
    #expect(MCULCDIdentity.verdict(trackName: "베이스", cells: ["", "", "", "", "", "", "", ""], strip: 0) == .unavailable)
    #expect(MCULCDIdentity.verdict(trackName: "베이스", cells: cells, strip: 0) == .unavailable)
    #expect(MCULCDIdentity.lcdProjection("킥 Kick  2") == "Kick 2")
}

@Test func wp1LCDDuplicateNamesAreAmbiguous() {
    let cells = ["Audio 1", "Audio 1", "", "", "", "", "", ""]
    #expect(MCULCDIdentity.verdict(trackName: "Audio 1", cells: cells, strip: 0) == .ambiguous)
}

@Test func wp1LCDOtherTrackIsMismatch() {
    let cells = ["Kick", "Snare", "", "", "", "", "", ""]
    #expect(MCULCDIdentity.verdict(trackName: "Snare", cells: cells, strip: 0) == .mismatch(observed: "Kick"))
}

@Test func wp1LCDTrackOffTheVisibleBankOrBlankIsUnavailable() {
    let cells = ["Kick", "", "", "", "", "", "", ""]
    #expect(MCULCDIdentity.verdict(trackName: "Kick", cells: cells, strip: 9) == .unavailable)
    #expect(MCULCDIdentity.verdict(trackName: "Snare", cells: cells, strip: 1) == .unavailable)
    #expect(MCULCDIdentity.verdict(trackName: nil, cells: cells, strip: 0) == .unavailable)
}

@Test func wp1LCDKoreanNameHasNoDrawableIdentity() {
    // The 7-bit LCD cannot draw Hangul (live 2026-12-19: "오디오 1" arrived as "1"), so a name
    // with no ASCII left proves nothing; one with ASCII is compared on that part.
    let cells = ["", "", "", "", "", "", "", ""]
    #expect(MCULCDIdentity.verdict(trackName: "베이스 기타 더블", cells: cells, strip: 0) == .unavailable)
    #expect(MCULCDIdentity.verdict(trackName: "베이스 Bass 2", cells: ["Bass 2", "", "", "", "", "", "", ""],
                                   strip: 0) == .match)
}

// MARK: - MMC SysEx bytes and locate time

@Test func wp1MMCLocateTimeBytes() {
    let t = MMCLocateTime(hours: 1, minutes: 2, seconds: 3, frames: 4, subframes: 5)
    #expect(t.sysEx == [0xF0, 0x7F, 0x7F, 0x06, 0x44, 0x06, 0x01, 0x01, 0x02, 0x03, 0x04, 0x05, 0xF7])
    let c = t.components
    #expect([c.hours, c.minutes, c.seconds, c.frames, c.subframes] == [1, 2, 3, 4, 5])
    #expect(MMCLocateTime.max.components.hours == 23)
    #expect(MMCLocateTime.max.components.frames == 23)
    #expect(MMCLocateTime(index: -5).index == 0)
}

@Test func wp1GotoTargetParsing() {
    #expect(MCUGotoTarget("9.1.1.1") == .musical([9, 1, 1, 1]))
    #expect(MCUGotoTarget("00:00:08:12") == .smpte([0, 0, 8, 12]))
    #expect(MCUGotoTarget("9.1") == nil)
    #expect(MCUGotoTarget("0.1.1.1") == nil)
    #expect(MCUGotoTarget("24:00:00:00") == nil)
}

// MARK: - Time display parser

private func displayCCs(_ text: String) -> [(UInt8, UInt8)] {
    let chars = Array(text)
    precondition(chars.count == 10)
    return chars.enumerated().map { i, ch in (UInt8(0x49 - i), ch.asciiValue!) }
}

@Test func wp1TimeDisplayParsesBeatsAndSMPTE() {
    var d = MCUTimeDisplay()
    #expect(d.musicalPosition == nil)   // cold
    for (cc, v) in displayCCs("  9 1 1  1") { d.apply(cc: cc, value: v) }
    #expect(d.musicalPosition == nil)   // mode unknown
    d.mode = .beats
    #expect(d.musicalPosition == [9, 1, 1, 1])
    d.mode = .smpte
    #expect(d.musicalPosition == nil)
    var s = MCUTimeDisplay()
    s.mode = .smpte
    for (cc, v) in displayCCs("  1 2 312 ") { s.apply(cc: cc, value: v) }
    #expect(s.smptePosition == [1, 2, 3, 12])
    let outside = s.apply(cc: 0x3F, value: 0x30)
    #expect(!outside)
}

// MARK: - LED cache: cold until drawn, cold again after a reconnect

@Test func wp1LEDCacheIsColdAfterReconnect() async throws {
    let transport = MockMCUTransport()
    let channel = MCUChannel(transport: transport, cache: StateCache())
    try await channel.start()
    await channel.handleFeedback(.noteOn(channel: 0, note: 0x56, velocity: 0x7F))
    let flag1 = try #require(await channel.transportLEDs.cycle)
    #expect(flag1)
    await channel.stop()
    #expect(await channel.transportLEDs.cycle == nil)
    try await channel.start()
    #expect(await channel.transportLEDs.cycle == nil)
    #expect(await channel.timeDisplay.writes == 0)
}

private actor LEDLogic: MCUTransportProtocol {
    var sentBytes: [[UInt8]] = []
    var channel: MCUChannel?
    let flips: Bool
    init(flips: Bool) { self.flips = flips }
    func attach(_ c: MCUChannel) { channel = c }
    func send(_ bytes: [UInt8]) async {
        sentBytes.append(bytes)
        // Logic answers a Cycle press (note 0x56, velocity 127) by redrawing the LED.
        if flips, bytes == MCUProtocol.encodeButton(.cycle, on: true) {
            await channel?.handleFeedback(.noteOn(channel: 0, note: 0x56, velocity: 0x00))
        }
    }
    func start(onReceive: @escaping @Sendable (MIDIFeedback.Event) -> Void) async throws {}
    func stop() async {}
}

@Test func wp1ToggleCycleIsStateAOnlyWhenTheLEDFlips() async throws {
    let logic = LEDLogic(flips: true)
    let channel = MCUChannel(transport: logic, cache: StateCache(), sleep: { _ in })
    await logic.attach(channel)
    await channel.handleFeedback(.noteOn(channel: 0, note: 0x56, velocity: 0x7F))

    let result = await channel.execute(operation: "transport.toggle_cycle", params: [:])
    let obj = wp1Decode(result.message)
    #expect(try #require(obj["verified"] as? Bool))
    let flag2 = try #require(obj["led_before"] as? Bool)
    #expect(flag2)
    let flag3 = try #require(obj["led_after"] as? Bool)
    #expect(!flag3)
    #expect(obj["verification_source"] as? String == "mcu_led")
}

@Test func wp1ToggleWithNoFlipIsNotVerified() async throws {
    let logic = LEDLogic(flips: false)
    let channel = MCUChannel(transport: logic, cache: StateCache(), sleep: { _ in })
    await channel.handleFeedback(.noteOn(channel: 0, note: 0x56, velocity: 0x7F))

    let result = await channel.execute(operation: "transport.toggle_cycle", params: [:])
    let obj = wp1Decode(result.message)
    #expect(!(try #require(obj["verified"] as? Bool)))
    #expect(obj["reason"] as? String == "readback_mismatch")
}

@Test func wp1ToggleWithColdLEDLeavesTheDecisionToTransportState() async throws {
    // Logic not running / not yet drawn: the press goes out (State B) and the dispatcher's
    // transport read before and after decides, exactly as before WP1.
    let logic = LEDLogic(flips: true)
    let channel = MCUChannel(transport: logic, cache: StateCache(), sleep: { _ in })
    let result = await channel.execute(operation: "transport.toggle_metronome", params: [:])
    let obj = wp1Decode(result.message)
    #expect(!(try #require(obj["verified"] as? Bool)))
    #expect(obj["led_state"] as? String == "cold")
}

// MARK: - set_pan closed V-Pot loop with AX readback

/// A pan knob that moves one Logic pan unit per V-Pot click on strip 0.
private final class PanKnob: @unchecked Sendable {
    private let lock = NSLock()
    private var step: Int
    private var seen = 0
    let moves: Bool
    let transport: MockMCUTransport
    init(step: Int, moves: Bool = true, transport: MockMCUTransport) {
        self.step = step; self.moves = moves; self.transport = transport
    }
    func read() async -> Double {
        let sent = await transport.sentBytes
        return lock.withLock {
            for m in sent.dropFirst(seen) where m.count == 3 && m[0] == 0xB0 && m[1] == 0x10 && moves {
                let clicks = Int(m[2] & 0x0F)
                step += (m[2] & 0x40) != 0 ? -clicks : clicks
                step = min(max(step, -64), 63)
            }
            seen = sent.count
            return AXValueExtractors.headerPanContract(raw: Double(step), range: .init(min: -64, max: 63))!
        }
    }
}

private func panChannel(knob: PanKnob, ring: Double?) async -> MCUChannel {
    let helper = WriteFollowingAXReadback(sent: { await knob.transport.sentBytes })
    let base = helper.readback
    let cache = StateCache()
    if let ring { await cache.updatePan(strip: 0, value: ring) }
    let readback = MCUChannel.AXReadback(
        readVolume: { _ in nil },
        readPan: { _ in await knob.read() },
        readSelectedTrack: base.readSelectedTrack,
        selectTrack: base.selectTrack
    )
    return MCUChannel(transport: knob.transport, cache: cache, axReadback: readback, sleep: { _ in })
}

@Test func wp1PanClosedLoopLandsOnTheRequestedStep() async throws {
    let transport = MockMCUTransport()
    let knob = PanKnob(step: 0, transport: transport)
    let channel = await panChannel(knob: knob, ring: 0)

    let result = await channel.execute(operation: "mixer.set_pan", params: ["index": "0", "pan": "0.5"])
    let obj = wp1Decode(result.message)
    #expect(result.isSuccess)
    #expect(try #require(obj["verified"] as? Bool))
    #expect(MCUChannel.panStep(try #require(obj["observed"] as? Double)) == MCUChannel.panStep(0.5))
    #expect(obj["verify_source"] as? String == "ax_readback")
    #expect((obj["vpot_sends"] as? Int ?? 0) >= 3)   // 15 + 15 + 2
    // The strip was bound by the Select probe before the first turn.
    let sent = await transport.sentBytes
    let probe = try #require(sent.firstIndex(of: MCUProtocol.encodeButton(.select, strip: 0, on: true)))
    let turn = try #require(sent.firstIndex { $0.count == 3 && $0[0] == 0xB0 && $0[1] == 0x10 })
    #expect(probe < turn)
}

@Test func wp1PanAlreadyAtTargetSendsNothing() async throws {
    let transport = MockMCUTransport()
    let channel = await panChannel(knob: PanKnob(step: -16, transport: transport), ring: -0.25)
    let result = await channel.execute(operation: "mixer.set_pan", params: ["index": "0", "pan": "-0.25"])
    let obj = wp1Decode(result.message)
    #expect(try #require(obj["verified"] as? Bool))
    let flag4 = try #require(obj["write_attempted"] as? Bool)
    #expect(!flag4)
    #expect(await transport.sentBytes.isEmpty)
}

@Test func wp1PanWithAVPotNotShowingPanSendsNothing() async throws {
    // The V-Pot ring was never drawn (cold) or shows another value: it may be assigned to a send.
    for ring in [nil, 0.8] as [Double?] {
        let transport = MockMCUTransport()
        let channel = await panChannel(knob: PanKnob(step: 0, transport: transport), ring: ring)
        let result = await channel.execute(operation: "mixer.set_pan", params: ["index": "0", "pan": "0.5"])
        #expect(!result.isSuccess)
        #expect(wp1Decode(result.message)["error"] as? String == "surface_not_applicable")
        #expect(await transport.sentBytes.isEmpty)
    }
}

@Test func wp1PanThatDoesNotMoveRefusesNonTerminallySoAXSetsIt() async throws {
    let transport = MockMCUTransport()
    let channel = await panChannel(knob: PanKnob(step: 0, moves: false, transport: transport), ring: 0)
    let result = await channel.execute(operation: "mixer.set_pan", params: ["index": "0", "pan": "0.5"])
    #expect(!result.isSuccess)
    let obj = wp1Decode(result.message)
    #expect(obj["error"] as? String == "readback_mismatch")
    let flag5 = try #require(obj["write_attempted"] as? Bool)
    #expect(flag5)
    #expect(!HonestContract.isTerminalStateC(result.message))
}

@Test func wp1RouterSetsPanThroughAXWhenMCURefuses() async {
    let router = ChannelRouter()
    let mcu = MCUChannel(transport: MockMCUTransport(), cache: StateCache())
    await mcu.handleFeedback(.noteOn(channel: 0, note: 0x5E, velocity: 0x7F))
    let accessibility = MockChannel(id: .accessibility)
    await router.register(mcu)
    await router.register(accessibility)
    let result = await router.route(operation: "mixer.set_pan", params: ["index": "0", "pan": "0.5"])
    #expect(result.isSuccess)
    #expect(await accessibility.executedOps.map(\.0) == ["mixer.set_pan"])
}

// MARK: - LCD identity in the strip binding

@Test func wp1VolumeOnAStripWhoseLCDShowsAnotherTrackSendsNothing() async throws {
    let transport = MockMCUTransport()
    let helper = WriteFollowingAXReadback(volumes: [2: 0.5], sent: { await transport.sentBytes })
    let base = helper.readback
    let cache = StateCache()
    // Upper row: strip 2 shows "Piano", the track the caller named is "Drums".
    await cache.updateMCUDisplayRow(upper: true, text: "Kick   Snare  Piano  " + String(repeating: " ", count: 35), offset: 0)
    let readback = MCUChannel.AXReadback(
        readVolume: base.readVolume, readPan: { _ in nil },
        readSelectedTrack: base.readSelectedTrack, selectTrack: base.selectTrack,
        readTrackName: { _ in "Drums" }
    )
    let channel = MCUChannel(transport: transport, cache: cache, axReadback: readback, sleep: { _ in })

    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "2", "volume": "0.5"])
    #expect(!result.isSuccess)
    let obj = wp1Decode(result.message)
    #expect(obj["error"] as? String == "bank_walk_unverified")
    let flag6 = try #require(obj["write_attempted"] as? Bool)
    #expect(!flag6)
    let sent = await transport.sentBytes
    #expect(!sent.contains(MCUProtocol.encodeButton(.select, strip: 2, on: true)))
    #expect(!sent.contains { ($0.first ?? 0) & 0xF0 == 0xE0 })
}

@Test func wp1VolumeWithMatchingLCDReportsTheVerdict() async throws {
    let transport = MockMCUTransport()
    let helper = WriteFollowingAXReadback(volumes: [2: 0.5], sent: { await transport.sentBytes })
    let base = helper.readback
    let cache = StateCache()
    await cache.updateMCUDisplayRow(upper: true, text: "Kick   Snare  Drums  " + String(repeating: " ", count: 35), offset: 0)
    let readback = MCUChannel.AXReadback(
        readVolume: base.readVolume, readPan: { _ in nil },
        readSelectedTrack: base.readSelectedTrack, selectTrack: base.selectTrack,
        readTrackName: { _ in "Drums" }
    )
    let channel = MCUChannel(transport: transport, cache: cache, axReadback: readback, sleep: { _ in })
    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "2", "volume": "0.5"])
    let obj = wp1Decode(result.message)
    #expect(try #require(obj["verified"] as? Bool))
    #expect(obj["lcd_identity"] as? String == "match")
}

// Korean projects (LB-25): the LCD shows only the ASCII part of a name. "오디오 3" draws as "3" and
// matches; a Hangul-only name has no LCD identity, so the strip is bound by the bank offset and the
// Select probe's AX selection echo alone, and the write still goes out verified.
@Test(arguments: [("오디오 3", "1      2      3      ", "match"), ("드럼", "              ", "unavailable")])
func wp1VolumeOnAKoreanProjectBindsWithoutAnLCDName(name: String, row: String, verdict: String) async throws {
    let transport = MockMCUTransport()
    let helper = WriteFollowingAXReadback(volumes: [2: 0.5], sent: { await transport.sentBytes })
    let base = helper.readback
    let cache = StateCache()
    await cache.updateMCUDisplayRow(upper: true, text: row + String(repeating: " ", count: 56 - row.count), offset: 0)
    let readback = MCUChannel.AXReadback(
        readVolume: base.readVolume, readPan: { _ in nil },
        readSelectedTrack: base.readSelectedTrack, selectTrack: base.selectTrack,
        readTrackName: { _ in name }
    )
    let channel = MCUChannel(transport: transport, cache: cache, axReadback: readback, sleep: { _ in })
    let result = await channel.execute(operation: "mixer.set_volume", params: ["index": "2", "volume": "0.5"])
    let obj = wp1Decode(result.message)
    #expect(try #require(obj["verified"] as? Bool))
    #expect(obj["lcd_identity"] as? String == verdict)
}

// MARK: - goto_position: MMC locate, read back on the MCU time display

/// Logic at 120 BPM in 4/4, 960 ticks a beat, 4 divisions a beat, project start 01:00:00:00, end
/// at bar 200. A locate redraws only the digits that changed, as Logic does.
private actor SeekLogic {
    var channel: MCUChannel?
    var shown: [Character] = Array(repeating: " ", count: 10)
    var locates = 0
    let follows: Bool
    init(follows: Bool = true) { self.follows = follows }
    func attach(_ c: MCUChannel) { channel = c }

    static func text(ticks: Int) -> String {
        let bar = ticks / 3840 + 1, beat = (ticks % 3840) / 960 + 1
        let div = (ticks % 960) / 240 + 1, tick = ticks % 240 + 1
        func pad(_ n: Int, _ w: Int) -> String { let s = String(n); return String(repeating: " ", count: w - s.count) + s }
        return pad(bar, 3) + pad(beat, 2) + pad(div, 2) + pad(tick, 3)
    }

    func draw(_ text: String) async {
        let chars = Array(text)
        for i in 0..<10 where chars[i] != shown[i] {
            shown[i] = chars[i]
            await channel?.handleFeedback(.controlChange(channel: 0, controller: UInt8(0x49 - i), value: chars[i].asciiValue!))
        }
    }

    func prime(ticks: Int) async {
        await channel?.handleFeedback(.noteOn(channel: 0, note: 0x72, velocity: 0x7F))
        await draw(Self.text(ticks: ticks))
    }

    func locate(_ bytes: [UInt8]) async -> Bool {
        locates += 1
        guard follows, bytes.count == 13 else { return true }
        let seconds = Double((Int(bytes[7] & 0x1F) * 60 + Int(bytes[8])) * 60 + Int(bytes[9]))
            + (Double(bytes[10]) + Double(bytes[11]) / 100) / 24
        let elapsed = max(0, seconds - 3600)
        let ticks = min(Int(elapsed * 1920), 199 * 3840)
        await draw(Self.text(ticks: ticks))
        return true
    }
}

private func seekChannel(_ logic: SeekLogic) async -> MCUChannel {
    let channel = MCUChannel(
        transport: MockMCUTransport(), cache: StateCache(),
        mmcSend: { bytes in await logic.locate(bytes) }, sleep: { _ in }
    )
    await logic.attach(channel)
    return channel
}

@Test func wp1GotoLandsExactlyThroughMMCAndTheTimeDisplay() async throws {
    let logic = SeekLogic()
    let channel = await seekChannel(logic)
    await logic.prime(ticks: 3 * 3840)   // bar 4

    let result = await channel.execute(operation: "transport.goto_position", params: ["position": "9.1.1.1"])
    let obj = wp1Decode(result.message)
    #expect(result.isSuccess)
    #expect(try #require(obj["verified"] as? Bool))
    #expect(obj["observed"] as? [Int] == [9, 1, 1, 1])
    #expect(obj["verify_source"] as? String == "mcu_time_display")
    #expect((obj["mmc_locates_sent"] as? Int ?? 99) <= MCUChannel.seekProbeBudget)

    let sub = await channel.execute(operation: "transport.goto_position", params: ["position": "12.3.2.17"])
    #expect(wp1Decode(sub.message)["observed"] as? [Int] == [12, 3, 2, 17])
}

@Test func wp1GotoAlreadyThereSendsNothing() async throws {
    let logic = SeekLogic()
    let channel = await seekChannel(logic)
    await logic.prime(ticks: 8 * 3840)
    let result = await channel.execute(operation: "transport.goto_position", params: ["position": "9.1.1.1"])
    let obj = wp1Decode(result.message)
    #expect(try #require(obj["verified"] as? Bool))
    let flag7 = try #require(obj["write_attempted"] as? Bool)
    #expect(!flag7)
    #expect(await logic.locates == 0)
}

@Test func wp1GotoWithAColdDisplaySendsNothing() async throws {
    // Logic not running, or the surface never drew the time display since this connection.
    let logic = SeekLogic()
    let channel = await seekChannel(logic)
    let result = await channel.execute(operation: "transport.goto_position", params: ["position": "9.1.1.1"])
    #expect(!result.isSuccess)
    let obj = wp1Decode(result.message)
    #expect(obj["error"] as? String == "surface_not_applicable")
    let flag8 = try #require(obj["write_attempted"] as? Bool)
    #expect(!flag8)
    #expect(await logic.locates == 0)
}

@Test func wp1GotoInTheOtherDisplayModeOrWhilePlayingSendsNothing() async throws {
    let logic = SeekLogic()
    let channel = await seekChannel(logic)
    await logic.prime(ticks: 0)
    // SMPTE request while the display shows Beats.
    let smpte = await channel.execute(operation: "transport.goto_position", params: ["position": "01:00:08:00"])
    #expect(wp1Decode(smpte.message)["error"] as? String == "surface_not_applicable")
    // Play LED lit.
    await channel.handleFeedback(.noteOn(channel: 0, note: 0x5E, velocity: 0x7F))
    let playing = await channel.execute(operation: "transport.goto_position", params: ["position": "9.1.1.1"])
    #expect(wp1Decode(playing.message)["error"] as? String == "surface_not_applicable")
    #expect(await logic.locates == 0)
}

@Test func wp1GotoWhenLogicIgnoresMMCRefusesAndSkipsTheNextSeek() async throws {
    let logic = SeekLogic(follows: false)
    let channel = await seekChannel(logic)
    await logic.prime(ticks: 3 * 3840)
    let result = await channel.execute(operation: "transport.goto_position", params: ["position": "9.1.1.1"])
    #expect(!result.isSuccess)
    let obj = wp1Decode(result.message)
    #expect(obj["error"] as? String == "readback_mismatch")
    #expect(!HonestContract.isTerminalStateC(result.message))
    let first = await logic.locates
    #expect(first == 2)
    let again = await channel.execute(operation: "transport.goto_position", params: ["position": "9.1.1.1"])
    #expect(wp1Decode(again.message)["error"] as? String == "surface_not_applicable")
    #expect(await logic.locates == first)
}

@Test func wp1GotoPastTheProjectEndIsNotReachedAndFallsThrough() async throws {
    let logic = SeekLogic()
    let channel = await seekChannel(logic)
    await logic.prime(ticks: 0)
    let result = await channel.execute(operation: "transport.goto_position", params: ["position": "500.1.1.1"])
    #expect(!result.isSuccess)
    #expect(wp1Decode(result.message)["error"] as? String == "readback_mismatch")
    #expect(!HonestContract.isTerminalStateC(result.message))
}

@Test func wp1GotoWithARefusedMMCSendReportsNothingSent() async throws {
    let channel = MCUChannel(
        transport: MockMCUTransport(), cache: StateCache(),
        mmcSend: { _ in false }, sleep: { _ in }
    )
    await channel.handleFeedback(.noteOn(channel: 0, note: 0x72, velocity: 0x7F))
    for (i, ch) in Array("  4 1 1  1").enumerated() {
        await channel.handleFeedback(.controlChange(channel: 0, controller: UInt8(0x49 - i), value: ch.asciiValue!))
    }
    let result = await channel.execute(operation: "transport.goto_position", params: ["position": "9.1.1.1"])
    let obj = wp1Decode(result.message)
    #expect(obj["error"] as? String == "port_unavailable")
    let flag9 = try #require(obj["write_attempted"] as? Bool)
    #expect(!flag9)
}

@Test func wp1GotoWithoutMMCWiringFallsThroughToAX() async {
    let router = ChannelRouter()
    let mcu = MCUChannel(transport: MockMCUTransport(), cache: StateCache())
    await mcu.handleFeedback(.noteOn(channel: 0, note: 0x72, velocity: 0x7F))
    let accessibility = MockChannel(id: .accessibility)
    await router.register(mcu)
    await router.register(accessibility)
    let result = await router.route(operation: "transport.goto_position", params: ["position": "9.1.1.1"])
    #expect(result.isSuccess)
    #expect(await accessibility.executedOps.map(\.0) == ["transport.goto_position"])
}

// #1906: a strip toggle that left the user's selection moved is never State A.
@Test(arguments: [true, false])
func wp1StripToggleReportsWhetherTheSelectionWasRestored(restored: Bool) throws {
    let landed = HonestContract.encodeStateA(extras: ["observed": true, "write_attempted": true])
    let out = MCUChannel.withProbeSelection(
        landed, probeExtras: ["selection_restored": restored, "selection_before": 0], restored: restored)
    let obj = wp1Decode(out)
    #expect(obj["state"] as? String == (restored ? "A" : "B"))
    let reported = try #require(obj["selection_restored"] as? Bool)
    if restored { #expect(reported) } else { #expect(!reported) }
    let observed = try #require(obj["observed"] as? Bool)
    #expect(observed)
    if !restored { #expect(obj["reason"] as? String == "selection_not_restored") }
}

/// Native #1972: restoring pan to Logic's centre (contract 1/127) from +7 stopped at +1, which the
/// qualification re-read as 3/127, because the loop mapped the request with x64 instead of the contract.
@Test func wp1PanRestoreToCentreLandsOnRawZero() async throws {
    let transport = MockMCUTransport()
    let knob = PanKnob(step: 7, transport: transport)
    let before = await knob.read()
    let channel = await panChannel(knob: knob, ring: before)
    let result = await channel.execute(operation: "mixer.set_pan", params: ["index": "0", "pan": "\(1.0 / 127)"])
    #expect(result.isSuccess)
    let observed = try #require(wp1Decode(result.message)["observed"] as? Double)
    #expect(abs(observed - 1.0 / 127) < 1e-12)
    #expect(MCUChannel.panStep(3.0 / 127) == 1)
    #expect(MCUChannel.panStep(1.0 / 127) == 0)
    #expect(MCUChannel.panStep(1) == 63 && MCUChannel.panStep(-1) == -64)
    #expect(MCUChannel.panStep(0) == 0)   // a request for centre lands on Logic's centre step, not -1
}
