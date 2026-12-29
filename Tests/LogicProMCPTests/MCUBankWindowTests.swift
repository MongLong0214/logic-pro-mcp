import Foundation
import Testing
@testable import LogicProMCP

// `mixer.bank` (#862) is verified by the MCU LCD upper row, never by the press having been sent.
// These tests drive the real MCUChannel against a fake surface that answers a bank press the way
// Logic does — by redrawing the upper row through the channel's own feedback path — and a sleeper
// that returns at once so every wait is a count, not a clock (#804).
//
// `LCDBankSurface` and `CountingSleeper` sit at file scope on purpose: MCUBankPublicPathTests
// drives the public dispatcher path through the same two fakes.

// MARK: - Fakes

func indexedLCDNames(_ windows: [String]) -> [Int: String] {
    Dictionary(uniqueKeysWithValues: windows.flatMap(MCUChannel.bankWindowStrips).enumerated().map { ($0.offset, $0.element) })
}

// Even button-only fixtures must supply both sides of the strip binding.
func singleBankMCU(
    transport: any MCUTransportProtocol, cache: StateCache, axReadback: MCUChannel.AXReadback? = nil,
    sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
) async -> MCUChannel {
    let names = (0..<8).map { "Row\($0)" }
    let window = LCDBankSurface.stripsRow(names, from: 0)
    let channel = MCUChannel(transport: transport, cache: cache, axReadback: axReadback,
                             stripNames: { indexedLCDNames([window]) }, sleep: sleep)
    await channel.handleFeedback(.sysEx(LCDBankSurface.lcdFrame(window, offset: 0)))
    return channel
}

/// A transport that behaves like Logic's MCU LCD for bank presses. On each bank press it answers
/// according to `Response`, delivering the redraw REENTRANTLY from inside `send` via
/// `MCUChannel.handleFeedback(.sysEx)`: the channel is suspended on `await transport.send`, so
/// the parser writes the row into StateCache before the channel's first poll — the same way
/// AutomationTargetSurface models Logic in MCUChannelTests.
actor LCDBankSurface: MCUTransportProtocol {
    enum Response: Sendable {
        /// Redraw the upper row with this text on every bank press.
        case redraw(row: String)
        /// Redraw the upper row with exactly the bytes it already holds.
        case redrawIdentical
        /// Never redraw.
        case ignore
        /// Logic's bank window as measured on 12.3 (#862, 2026-09-27): an ordered list of windows
        /// and a position that starts at `start` (seed the row with `windows[start]`). Each bank
        /// press moves one window in its direction and redraws the window it lands on; a press
        /// past either end redraws the window it is already on, byte for byte. With `silentAfter`
        /// set, every press after that many bank presses neither moves nor redraws — the second
        /// of two back-to-back presses that Logic absorbed.
        case windows([String], start: Int = 0, silentAfter: Int? = nil)
        /// Logic's bank window over a project of `names.count` strips (six-character LCD names),
        /// as measured on 12.3 (#1020, 2026-09-27): the window starts at strip 0; bank right moves
        /// it eight strips but never past the last full window, so the last bank stops at the last
        /// strip (21 strips: 0, 8, 13); bank left moves it back to the previous multiple of eight
        /// (13, 8, 0). A press that moves the window redraws the eight names it lands on; a press
        /// at either end redraws the row it is already on, byte for byte.
        case strips([String])
    }

    /// A non-bank button press, and the track its strip named at the offset the surface was on.
    struct ButtonPress: Sendable, Equatable {
        let function: MCUProtocol.ButtonFunction
        let track: Int
    }

    private(set) var sentBytes: [[UInt8]] = []
    private var channel: MCUChannel?
    private var response: Response
    private var currentRow: String
    private var windowPosition = 0
    private var bankPressesSeen = 0
    /// The strip the window starts at, for `.strips`.
    private(set) var stripOffset = 0
    /// Every non-bank button press (the release is not a press), with the track it landed on.
    private(set) var buttonPresses: [ButtonPress] = []
    /// For `.strips`: the next bank-left press returning to a nonzero bank moves the window as usual but redraws this row
    /// instead of the names it lands on — a row that is not the one the window came from.
    private var nextLeftRowOverride: String?

    func redrawNextBankLeft(as row: String) {
        nextLeftRowOverride = row
    }

    init(response: Response, currentRow: String = String(repeating: " ", count: 56)) {
        self.response = response
        self.currentRow = currentRow
        if case .windows(_, let start, _) = response { windowPosition = start }
    }

    func attach(channel: MCUChannel) {
        self.channel = channel
    }

    func setResponse(_ response: Response) {
        self.response = response
        bankPressesSeen = 0
        if case .windows(_, let start, _) = response { windowPosition = start }
    }

    /// What Logic does on connect: one full upper-row write. Without it the cache has never
    /// received a row and `mixer.bank` refuses before sending.
    func seedUpperRow(_ row: String) async {
        currentRow = row
        await deliverUpperRow(row)
    }

    func selectFeedback() async {
        await channel?.handleFeedback(.noteOn(channel: 0, note: 0x1E, velocity: 127))
    }

    func send(_ bytes: [UInt8]) async {
        sentBytes.append(bytes)
        guard let button = MCUProtocol.decodeButton(bytes), button.on else { return }
        guard button.function == .bankLeft || button.function == .bankRight else {
            buttonPresses.append(ButtonPress(function: button.function, track: landingOffset + button.strip))
            return
        }
        switch response {
        case .redraw(let row):
            currentRow = row
            await deliverUpperRow(row)
        case .redrawIdentical:
            await deliverUpperRow(currentRow)
        case .ignore:
            break
        case .windows(let windows, _, let silentAfter):
            bankPressesSeen += 1
            if let silentAfter, bankPressesSeen > silentAfter { return }
            let step = button.function == .bankRight ? 1 : -1
            windowPosition = min(max(windowPosition + step, 0), windows.count - 1)
            currentRow = windows[windowPosition]
            await deliverUpperRow(currentRow)
        case .strips(let names):
            let lastWindowStart = max(0, names.count - 8)
            if button.function == .bankRight {
                stripOffset = min(stripOffset + 8, lastWindowStart)
            } else {
                stripOffset = stripOffset % 8 == 0 ? max(0, stripOffset - 8) : stripOffset - stripOffset % 8
            }
            currentRow = Self.stripsRow(names, from: stripOffset)
            if button.function == .bankLeft, stripOffset > 0, let drift = nextLeftRowOverride {
                nextLeftRowOverride = nil
                currentRow = drift
            }
            await deliverUpperRow(currentRow)
        }
    }

    /// The row a `.strips` surface shows from `offset`: seven-character cells, padded to 56.
    static func stripsRow(_ names: [String], from offset: Int) -> String {
        names[offset..<min(offset + 8, names.count)]
            .map { $0.padding(toLength: 7, withPad: " ", startingAt: 0) }
            .joined()
            .padding(toLength: 56, withPad: " ", startingAt: 0)
    }

    /// The first strip under the surface: the window's offset for `.strips`, eight per window
    /// for `.windows`, and 0 for the responses that model no bank position.
    private var landingOffset: Int {
        switch response {
        case .strips: return stripOffset
        case .windows: return windowPosition * 8
        case .redraw, .redrawIdentical, .ignore: return 0
        }
    }

    func start(onReceive: @escaping @Sendable (MIDIFeedback.Event) -> Void) async throws {}
    func stop() {}

    /// An MCU LCD frame: F0 00 00 66 14 12 <offset> <chars> F7. Offsets below 0x38 are the upper row.
    static func lcdFrame(_ text: String, offset: UInt8) -> [UInt8] {
        MCUProtocol.sysExHeader + [0x12, offset] + Array(text.utf8) + [0xF7]
    }

    private func deliverUpperRow(_ row: String) async {
        guard let channel else { return }
        await channel.handleFeedback(.sysEx(Self.lcdFrame(row, offset: 0)))
    }
}

/// Records every Duration the channel asks to sleep for and returns at once.
actor CountingSleeper {
    private(set) var requested: [Duration] = []

    func record(_ duration: Duration) {
        requested.append(duration)
    }

    func count(of duration: Duration) -> Int {
        requested.filter { $0 == duration }.count
    }

    nonisolated var closure: @Sendable (Duration) async -> Void {
        { [self] duration in await self.record(duration) }
    }
}

/// Holds the FIRST wait it is asked for open until the test releases it; every later wait returns
/// at once. At each wait it records how many messages the surface had been sent by then, so a test
/// can say what was on the wire at each of the walk's polls — all taken under the bank lock —
/// without reading a clock.
private actor GatedSleeper {
    private let surface: LCDBankSurface
    private var released = false
    private var held: CheckedContinuation<Void, Never>?
    private var holdWatcher: CheckedContinuation<Void, Never>?
    private(set) var sentCountAtEachWait: [Int] = []

    init(surface: LCDBankSurface) {
        self.surface = surface
    }

    func wait(_ duration: Duration) async {
        sentCountAtEachWait.append(await surface.sentBytes.count)
        guard !released, held == nil else { return }
        await withCheckedContinuation { continuation in
            held = continuation
            holdWatcher?.resume()
            holdWatcher = nil
        }
    }

    /// Returns once a wait is being held open.
    func untilHolding() async {
        guard held == nil else { return }
        await withCheckedContinuation { holdWatcher = $0 }
    }

    func release() {
        released = true
        held?.resume()
        held = nil
    }

    nonisolated var closure: @Sendable (Duration) async -> Void {
        { [self] duration in await self.wait(duration) }
    }
}

// MARK: - Fixtures

/// Eight six-character names plus a separator each: the 56-character upper row Logic draws.
private func lcdRow(_ names: [String]) -> String {
    precondition(names.count == 8)
    return names.map { $0.padding(toLength: 7, withPad: " ", startingAt: 0) }.joined()
}

private let bank0Names = ["Kick", "Snare", "HiHat", "Bass", "Keys", "Gtr L", "Gtr R", "Vox"]
private let bank1Names = ["Bass 2", "Synth", "Pad", "Lead", "Strngs", "Brass", "Perc", "FX"]
private let bank2Names = ["Choir", "Organ", "Piano", "Rhodes", "Clav", "Sub", "Arp", "Ride"]
private let bank3Names = ["Tom 1", "Tom 2", "Crash", "Room", "Ovhd", "Shaker", "Clap", "Snap"]
private let bank0Row = lcdRow(bank0Names)
private let bank1Row = lcdRow(bank1Names)
private let bank2Row = lcdRow(bank2Names)
private let bank3Row = lcdRow(bank3Names)
/// Four windows, four different rows: what a 32-track project's upper row walks through.
private let fourWindows = [bank0Row, bank1Row, bank2Row, bank3Row]

private let bankRightPress = MCUProtocol.encodeButton(.bankRight, on: true)
private let bankRightRelease = MCUProtocol.encodeButton(.bankRight, on: false)
private let bankLeftPress = MCUProtocol.encodeButton(.bankLeft, on: true)
private let bankLeftRelease = MCUProtocol.encodeButton(.bankLeft, on: false)
private let muteStrip2Press = MCUProtocol.encodeButton(.mute, strip: 2, on: true)
private let muteStrip2Release = MCUProtocol.encodeButton(.mute, strip: 2, on: false)

private struct BankRig {
    let channel: MCUChannel
    let surface: LCDBankSurface
    let sleeper: CountingSleeper
    let cache: StateCache
}

private func makeBankRig(response: LCDBankSurface.Response, seedUpperRow: String?) async -> BankRig {
    let surface = LCDBankSurface(response: response)
    let sleeper = CountingSleeper()
    let cache = StateCache()
    let channel = MCUChannel(transport: surface, cache: cache, sleep: sleeper.closure)
    await surface.attach(channel: channel)
    if let seedUpperRow {
        await surface.seedUpperRow(seedUpperRow)
    }
    return BankRig(channel: channel, surface: surface, sleeper: sleeper, cache: cache)
}

private func envelope(_ result: ChannelResult) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
}

// MARK: - Tests

@Suite("MCUBankWindowTests")
struct MCUBankWindowTests {
    // T1
    @Test func bankRightWithRedrawnRowIsStateA() async throws {
        let rig = await makeBankRig(response: .redraw(row: bank1Row), seedUpperRow: bank0Row)

        let result = await rig.channel.execute(operation: "mixer.bank", params: ["direction": "right"])

        #expect(result.isSuccess)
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
        #expect(obj["bank_presses_sent"] as? Int == 1)
        #expect(obj["window_before"] as? String == bank0Row)
        #expect(obj["window_after"] as? String == bank1Row)
        #expect(obj["upper_row_writes_observed"] as? Int == 1)
        #expect(obj["strips"] as? [String] == bank1Names)
        #expect(obj["bank_bookkeeping_before"] as? Int == 0)
        #expect(obj["bank_bookkeeping_after"] as? Int == 1)
        #expect(await rig.channel.currentBank == 1)

        let sent = await rig.surface.sentBytes
        #expect(sent == [bankRightPress, bankRightRelease])
        // The fresh poll and the one poll that shows the row held still; nothing else waits.
        #expect(await rig.sleeper.count(of: .milliseconds(25)) == 2)
        #expect(await rig.sleeper.requested.count == 2)
    }

    // T2
    @Test func ignoredPressIsEchoTimeoutAndLeavesBookkeeping() async throws {
        let rig = await makeBankRig(response: .ignore, seedUpperRow: bank0Row)

        let result = await rig.channel.execute(operation: "mixer.bank", params: ["direction": "right"])

        #expect(result.isSuccess)
        let obj = try envelope(result)
        #expect(obj["state"] as? String == "B")
        let verified = try #require(obj["verified"] as? Bool)
        #expect(!verified)
        #expect(obj["reason"] as? String == "echo_timeout_\(MCUChannel.echoTimeoutMs)ms")
        #expect(obj["direction"] as? String == "right")
        #expect(obj["bank_presses_sent"] as? Int == 1)
        #expect(obj["window_before"] as? String == bank0Row)
        #expect(obj["readback_source"] as? String == "mcu_lcd_upper_row")
        #expect(obj["upper_row_writes_observed"] as? Int == 0)
        #expect(obj["bank_bookkeeping_before"] as? Int == 0)
        #expect(obj["bank_bookkeeping_after"] as? Int == 0)
        #expect(obj["strips"] == nil)
        #expect(await rig.channel.currentBank == 0)

        let sent = await rig.surface.sentBytes
        #expect(sent == [bankRightPress, bankRightRelease])
        // The budget is spelled out here rather than read from the product, so a product that
        // shrank its own budget would disagree with this line instead of agreeing with itself.
        let budget = max(1, MCUChannel.echoTimeoutMs / 25)
        #expect(await rig.sleeper.count(of: .milliseconds(25)) == budget)
        #expect(await rig.sleeper.requested.count == budget)
    }

    // T3
    @Test func identicalRedrawIsNoopUnobservable() async throws {
        let rig = await makeBankRig(response: .redrawIdentical, seedUpperRow: bank0Row)

        let result = await rig.channel.execute(operation: "mixer.bank", params: ["direction": "left"])

        #expect(result.isSuccess)
        let obj = try envelope(result)
        #expect(obj["state"] as? String == "B")
        let verified = try #require(obj["verified"] as? Bool)
        #expect(!verified)
        #expect(obj["reason"] as? String == "noop_unobservable")
        #expect(obj["direction"] as? String == "left")
        #expect(obj["verify_source"] as? String == "mcu_lcd_upper_row")
        #expect(obj["bank_presses_sent"] as? Int == 1)
        #expect(obj["window_before"] as? String == bank0Row)
        #expect(obj["window_after"] as? String == bank0Row)
        #expect(obj["upper_row_writes_observed"] as? Int == 1)
        #expect(obj["strips"] == nil)
        #expect(obj["bank_bookkeeping_before"] as? Int == 0)
        #expect(obj["bank_bookkeeping_after"] as? Int == 0)
        let limitation = try #require(obj["surface_limitation"] as? String)
        #expect(limitation.contains("identical"))
        #expect(await rig.channel.currentBank == 0)

        let sent = await rig.surface.sentBytes
        #expect(sent == [bankLeftPress, bankLeftRelease])
    }

    // T4
    // The refusal carries the same four counters every other mixer.bank reply carries, at their
    // true values: nothing pressed, nothing moved, the parsed count requested. Count 3 rather than
    // the default 1 so `banks_requested` cannot be a constant that happens to match.
    @Test func neverReceivedRowRefusesBeforeSending() async throws {
        let rig = await makeBankRig(response: .redraw(row: bank1Row), seedUpperRow: nil)
        #expect(await rig.cache.mcuUpperRowWriteSequence == 0)

        let result = await rig.channel.execute(
            operation: "mixer.bank", params: ["direction": "right", "count": "3"]
        )

        #expect(!result.isSuccess)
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
        #expect(obj["terminal_scope"] as? String == "mcp_request_only")
        #expect(!(try #require(obj["human_intervention_required"] as? Bool)))
        #expect(obj["human_intervention_requests"] as? Int == 0)
        #expect(obj["human_dependent_transitions"] as? Int == 0)
        #expect(!(try #require(obj["safe_to_retry"] as? Bool)))
        #expect(try #require(obj["automatic_precondition_attempts_exhausted"] as? Bool))
        let hint = try #require(obj["hint"] as? String)
        #expect(hint.contains("never been received"))
        for request in ["install", "confirm", "retry", "manual"] {
            #expect(!hint.localizedCaseInsensitiveContains(request))
        }
        #expect(obj["bank_presses_sent"] as? Int == 0)
        #expect(obj["banks_moved"] as? Int == 0)
        #expect(obj["banks_requested"] as? Int == 3)
        let stepWindows = try #require(obj["step_windows"] as? [String])
        #expect(stepWindows.isEmpty)
        #expect(await rig.channel.currentBank == 0)

        let sent = await rig.surface.sentBytes
        #expect(sent.isEmpty)
        #expect(await rig.sleeper.requested.isEmpty)
    }

    // T5
    @Test func invalidParamsRefuseBeforeSending() async throws {
        // Seeded, so validation is the ONLY thing standing between the request and the wire.
        let rig = await makeBankRig(response: .redraw(row: bank1Row), seedUpperRow: bank0Row)

        let rejected: [[String: String]] = [
            ["direction": "up"],
            ["direction": "right", "count": "0"],
            ["direction": "right", "count": "32"],
            ["direction": "left", "count": "two"],
            [:],
        ]
        for params in rejected {
            let result = await rig.channel.execute(operation: "mixer.bank", params: params)
            #expect(!result.isSuccess, "\(params) must be refused")
            let obj = try envelope(result)
            #expect(obj["state"] as? String == "C", "\(params)")
            #expect(obj["error"] as? String == "invalid_params", "\(params)")
            #expect(obj["operation"] as? String == "mixer.bank", "\(params)")
            #expect(obj["channel"] as? String == "MCU", "\(params)")
            #expect(obj["bank_presses_sent"] as? Int == 0, "\(params)")
            #expect(obj["banks_moved"] as? Int == 0, "\(params)")
            let stepWindows = try #require(obj["step_windows"] as? [String], "\(params)")
            #expect(stepWindows.isEmpty, "\(params)")
            let hint = try #require(obj["hint"] as? String)
            #expect(hint.contains("mixer.bank requires"), "\(params): \(hint)")
        }

        let sent = await rig.surface.sentBytes
        #expect(sent.isEmpty)
        #expect(await rig.sleeper.requested.isEmpty)
        #expect(await rig.channel.currentBank == 0)
    }

    // T6
    @Test func lowerRowWriteLeavesSequenceAndUpperRowWriteAdvancesItByOne() async {
        let cache = StateCache()
        #expect(await cache.mcuUpperRowWriteSequence == 0)

        await cache.updateMCUDisplayRow(upper: false, text: "Kick", offset: 0x38)
        #expect(await cache.mcuUpperRowWriteSequence == 0)
        var snapshot = await cache.mcuUpperRowSnapshot()
        #expect(snapshot.sequence == 0)
        #expect(snapshot.row == String(repeating: " ", count: 56))

        await cache.updateMCUDisplayRow(upper: true, text: bank0Row, offset: 0)
        #expect(await cache.mcuUpperRowWriteSequence == 1)
        snapshot = await cache.mcuUpperRowSnapshot()
        #expect(snapshot.sequence == 1)
        #expect(snapshot.row == bank0Row)

        // A partial redraw is one write, and the snapshot carries the row as merged.
        await cache.updateMCUDisplayRow(upper: true, text: "Tom    ", offset: 7)
        #expect(await cache.mcuUpperRowWriteSequence == 2)
        snapshot = await cache.mcuUpperRowSnapshot()
        #expect(snapshot.row.hasPrefix("Kick   Tom    "))
        #expect(snapshot.row.count == 56)

        await cache.updateMCUDisplayRow(upper: false, text: "-3.0dB", offset: 0x38 + 7)
        #expect(await cache.mcuUpperRowWriteSequence == 2)

        await cache.updateMCUDisplay(MCUDisplayState(upperRow: bank1Row, lowerRow: String(repeating: " ", count: 56)))
        #expect(await cache.mcuUpperRowWriteSequence == 3)
        snapshot = await cache.mcuUpperRowSnapshot()
        #expect(snapshot.row == bank1Row)

        // The wire the resource reads is untouched.
        let display = await cache.getMCUDisplay()
        #expect(display.upperRow == bank1Row)
        #expect(display.lowerRow.count == 56)
    }

    // T7
    // Each press is its own step with its own readback: snapshot, press, poll until the row holds
    // still. State A for count 3 means three separate redraws to three different rows.
    @Test func countThreeIsThreeWitnessedSteps() async throws {
        let rig = await makeBankRig(response: .windows(fourWindows), seedUpperRow: bank0Row)

        let result = await rig.channel.execute(
            operation: "mixer.bank", params: ["direction": "right", "count": "3"]
        )

        #expect(result.isSuccess)
        let obj = try envelope(result)
        #expect(obj["state"] as? String == "A")
        #expect(obj["verify_source"] as? String == "mcu_lcd_upper_row")
        #expect(obj["bank_presses_sent"] as? Int == 3)
        #expect(obj["banks_moved"] as? Int == 3)
        #expect(obj["banks_requested"] as? Int == 3)
        let stepWindows = try #require(obj["step_windows"] as? [String])
        #expect(stepWindows == [bank1Row, bank2Row, bank3Row])
        #expect(Set(stepWindows).count == 3)
        #expect(obj["window_before"] as? String == bank0Row)
        #expect(obj["window_after"] as? String == bank3Row)
        #expect(obj["strips"] as? [String] == bank3Names)
        #expect(obj["upper_row_writes_observed"] as? Int == 3)
        #expect(obj["bank_bookkeeping_before"] as? Int == 0)
        #expect(obj["bank_bookkeeping_after"] as? Int == 3)
        #expect(await rig.channel.currentBank == 3)

        let sent = await rig.surface.sentBytes
        #expect(sent == Array(repeating: [bankRightPress, bankRightRelease], count: 3).flatMap { $0 })
        // Two polls per step (the fresh one and the one that shows the row held still), and no
        // other wait: the poll is what separates one press from the next.
        let waits = await rig.sleeper.requested
        #expect(waits == Array(repeating: Duration.milliseconds(25), count: 6))
    }

    // Bookkeeping is clamped to 0...31 on State A; it never goes negative on a left walk that
    // starts from a bank the bookkeeping never saw. At the left edge the walk then stops at once.
    @Test func bookkeepingClampsAtBankZeroOnStateA() async throws {
        let sixWindows = fourWindows + [lcdRow(bank1Names.reversed()), lcdRow(bank2Names.reversed())]
        let rig = await makeBankRig(response: .windows(sixWindows, start: 5), seedUpperRow: sixWindows[5])

        let result = await rig.channel.execute(
            operation: "mixer.bank", params: ["direction": "left", "count": "5"]
        )

        let obj = try envelope(result)
        #expect(obj["state"] as? String == "A")
        #expect(obj["bank_presses_sent"] as? Int == 5)
        #expect(obj["banks_moved"] as? Int == 5)
        #expect(obj["window_after"] as? String == bank0Row)
        #expect(obj["bank_bookkeeping_before"] as? Int == 0)
        #expect(obj["bank_bookkeeping_after"] as? Int == 0)
        #expect(await rig.channel.currentBank == 0)
        let sent = await rig.surface.sentBytes
        #expect(sent == Array(repeating: [bankLeftPress, bankLeftRelease], count: 5).flatMap { $0 })

        // Now at the left edge: the first press redraws unchanged, so the walk stops after one
        // press and answers exactly what a single press at the edge answers.
        let edge = await rig.channel.execute(
            operation: "mixer.bank", params: ["direction": "left", "count": "5"]
        )
        let edgeObj = try envelope(edge)
        #expect(edgeObj["state"] as? String == "B")
        #expect(edgeObj["reason"] as? String == "noop_unobservable")
        #expect(edgeObj["bank_presses_sent"] as? Int == 1)
        #expect(edgeObj["banks_moved"] as? Int == 0)
        #expect(edgeObj["banks_requested"] as? Int == 5)
        #expect(edgeObj["step_windows"] as? [String] == [bank0Row])
        #expect(edgeObj["bank_bookkeeping_after"] as? Int == 0)
        #expect(await rig.channel.currentBank == 0)
        #expect(await rig.surface.sentBytes.count == 12)
    }

    // (a) The measured Logic 12.3 behaviour: of two presses, the second is absorbed — no move, no
    // redraw. One bank was witnessed, so the reply says one, not two, and it is not State A.
    @Test func secondPressWithNoRedrawIsEchoTimeoutAfterOneBank() async throws {
        let rig = await makeBankRig(response: .windows(fourWindows, silentAfter: 1), seedUpperRow: bank0Row)

        let result = await rig.channel.execute(
            operation: "mixer.bank", params: ["direction": "right", "count": "2"]
        )

        #expect(result.isSuccess)
        let obj = try envelope(result)
        #expect(obj["state"] as? String == "B")
        let verified = try #require(obj["verified"] as? Bool)
        #expect(!verified)
        #expect(obj["reason"] as? String == "echo_timeout_\(MCUChannel.echoTimeoutMs)ms")
        #expect(obj["bank_presses_sent"] as? Int == 2)
        #expect(obj["banks_moved"] as? Int == 1)
        #expect(obj["banks_requested"] as? Int == 2)
        #expect(obj["step_windows"] as? [String] == [bank1Row, bank1Row])
        #expect(obj["window_before"] as? String == bank0Row)
        #expect(obj["window_after"] as? String == bank1Row)
        #expect(obj["upper_row_writes_observed"] as? Int == 1)
        #expect(obj["readback_source"] as? String == "mcu_lcd_upper_row")
        let rowQuiescent = try #require(obj["row_quiescent"] as? Bool)
        #expect(!rowQuiescent)
        #expect(obj["strips"] == nil)
        #expect(obj["bank_bookkeeping_before"] as? Int == 0)
        #expect(obj["bank_bookkeeping_after"] as? Int == 1)
        #expect(await rig.channel.currentBank == 1)

        let sent = await rig.surface.sentBytes
        #expect(sent == [bankRightPress, bankRightRelease, bankRightPress, bankRightRelease])
        // Step 1: fresh poll + quiescent poll. Step 2: the whole budget, spelled out here.
        let budget = max(1, MCUChannel.echoTimeoutMs / 25)
        #expect(await rig.sleeper.count(of: .milliseconds(25)) == 2 + budget)
        #expect(await rig.sleeper.requested.count == 2 + budget)
    }

    // (b) The walk reaches the end of the mixer after one move: the next press redraws the same
    // row. One bank moved of three requested, and the third press is never sent.
    @Test func reachingTheEdgeAfterOneMoveIsReadbackMismatch() async throws {
        let rig = await makeBankRig(response: .windows([bank0Row, bank1Row]), seedUpperRow: bank0Row)

        let result = await rig.channel.execute(
            operation: "mixer.bank", params: ["direction": "right", "count": "3"]
        )

        #expect(result.isSuccess)
        let obj = try envelope(result)
        #expect(obj["state"] as? String == "B")
        let verified = try #require(obj["verified"] as? Bool)
        #expect(!verified)
        #expect(obj["reason"] as? String == "readback_mismatch")
        #expect(obj["verify_source"] as? String == "mcu_lcd_upper_row")
        #expect(obj["bank_presses_sent"] as? Int == 2)
        #expect(obj["banks_moved"] as? Int == 1)
        #expect(obj["banks_requested"] as? Int == 3)
        #expect(obj["step_windows"] as? [String] == [bank1Row, bank1Row])
        #expect(obj["window_before"] as? String == bank0Row)
        #expect(obj["window_after"] as? String == bank1Row)
        #expect(obj["upper_row_writes_observed"] as? Int == 2)
        let limitation = try #require(obj["surface_limitation"] as? String)
        #expect(limitation.contains("moved 1 of 3"))
        #expect(limitation.contains("unchanged"))
        #expect(obj["strips"] == nil)
        #expect(obj["bank_bookkeeping_before"] as? Int == 0)
        #expect(obj["bank_bookkeeping_after"] as? Int == 1)
        #expect(await rig.channel.currentBank == 1)

        let sent = await rig.surface.sentBytes
        #expect(sent == [bankRightPress, bankRightRelease, bankRightPress, bankRightRelease])
    }

    // (c) A single press answers with exactly the fields it answered before the per-step walk,
    // plus banks_moved / banks_requested / step_windows and the probe's two fields (#1020). The
    // legacy key sets are written out here, captured from a48a5cb5, so a field the walk dropped or
    // renamed shows up as a difference.
    @Test func singlePressKeepsItsWireFields() async throws {
        let connection: Set<String> = ["mcu_connected", "mcu_last_feedback_age_ms", "mcu_registered"]
        let common: Set<String> = [
            "state", "success", "verified", "operation", "channel", "direction",
            "bank_bookkeeping_before", "bank_bookkeeping_after", "bank_presses_sent",
            "upper_row_writes_observed", "window_before", "window_after",
        ]
        let added: Set<String> = [
            "banks_moved", "banks_requested", "step_windows", "requested_step_windows",
            "bank_steps_disambiguated", "bank_probe_unresolved",
        ]
        let cases: [(LCDBankSurface.Response, Set<String>, String, Int)] = [
            (.redraw(row: bank1Row), ["verify_source", "strips"], "A", 1),
            (.ignore, ["reason", "readback_source", "row_quiescent"], "B", 0),
            (.redrawIdentical, ["reason", "verify_source", "surface_limitation"], "B", 0),
        ]
        for (response, specific, state, moved) in cases {
            let rig = await makeBankRig(response: response, seedUpperRow: bank0Row)
            let result = await rig.channel.execute(operation: "mixer.bank", params: ["direction": "right"])
            let obj = try envelope(result)
            #expect(Set(obj.keys) == common.union(connection).union(specific).union(added), "\(response)")
            #expect(obj["state"] as? String == state, "\(response)")
            #expect(obj["bank_presses_sent"] as? Int == 1, "\(response)")
            #expect(obj["banks_moved"] as? Int == moved, "\(response)")
            #expect(obj["banks_requested"] as? Int == 1, "\(response)")
            let window = try #require(obj["window_after"] as? String)
            #expect(obj["step_windows"] as? [String] == [window], "\(response)")
            #expect(obj["requested_step_windows"] as? [String] == [window], "\(response)")
            #expect(obj["bank_bookkeeping_after"] as? Int == moved, "\(response)")
        }
    }

    // A strip index names a channel only relative to the bank Logic shows, and a mixer.bank walk
    // updates `currentBank` only after it ends. So a strip write for a track in the bank the
    // bookkeeping holds must not go out while a walk is suspended in a poll: Logic may already be
    // drawing the next bank, and strip 2 there is another track. The sleeper holds the walk's first
    // poll open, the mute is started while it is held, and none of its bytes may reach the wire
    // until the walk is done. testMCUBankingQueueDuringBank checks only that two concurrent calls
    // both succeed; this checks the order.
    @Test(.timeLimit(.minutes(1)))
    func stripWriteInTheCurrentBankWaitsForABankWalkHeldInItsPoll() async throws {
        let surface = LCDBankSurface(response: .redrawIdentical)
        let sleeper = GatedSleeper(surface: surface)
        let channel = MCUChannel(
            transport: surface,
            cache: StateCache(),
            // #1020: the mute reads track 2 before pressing and confirms after. The reading
            // follows the press onto the wire, so the confirm takes no poll of its own and the
            // sleeper still sees only the walk's polls.
            axReadback: MCUChannel.AXReadback(
                readMuted: { _ in await surface.sentBytes.contains(muteStrip2Press) }
            ),
            stripNames: { indexedLCDNames(fourWindows) },
            sleep: sleeper.closure
        )
        await surface.attach(channel: channel)
        await surface.seedUpperRow(bank0Row)

        let bank = Task {
            await channel.execute(operation: "mixer.bank", params: ["direction": "right"])
        }
        await sleeper.untilHolding()
        #expect(await surface.sentBytes == [bankRightPress, bankRightRelease])

        // Track 2 is strip 2 of bank 0, and bank 0 is what the bookkeeping holds mid-walk.
        #expect(await channel.currentBank == 0)
        let mute = Task {
            await channel.execute(operation: "track.set_mute", params: ["index": "2", "enabled": "true"])
        }
        // The mute either parks on the bank lock or puts bytes on the wire. Wait for whichever
        // happens — a condition, not a clock.
        while await channel.bankExclusionWaiterCount == 0, await surface.sentBytes.count == 2 {
            await Task.yield()
        }
        #expect(
            await surface.sentBytes == [bankRightPress, bankRightRelease],
            "a strip write went out while the mixer.bank walk was suspended in its poll"
        )
        #expect(await channel.bankExclusionWaiterCount == 1)

        await sleeper.release()
        let bankResult = await bank.value
        let muteResult = await mute.value

        let bankObj = try envelope(bankResult)
        #expect(bankObj["reason"] as? String == "noop_unobservable")
        #expect(bankObj["bank_presses_sent"] as? Int == 1)
        // Both polls the walk took ran under the lock, and each saw only the walk's own press.
        #expect(await sleeper.sentCountAtEachWait == [2, 2])

        #expect(muteResult.isSuccess)
        let muteObj = try envelope(muteResult)
        #expect(muteObj["track"] as? Int == 2)
        #expect(await surface.sentBytes == [bankRightPress, bankRightRelease, muteStrip2Press, muteStrip2Release])
        #expect(await channel.bankExclusionWaiterCount == 0)
        #expect(await channel.currentBank == 0)
    }

    @Test func bankWindowStripsSplitsSevenCharacterCellsAndTrimsTrailingSpaces() {
        #expect(MCUChannel.bankWindowStrips(bank0Row) == bank0Names)
        #expect(MCUChannel.bankWindowStrips(String(repeating: " ", count: 56)) == Array(repeating: "", count: 8))
        // A short row is padded to 56 before splitting, so cells keep their positions.
        #expect(MCUChannel.bankWindowStrips("Kick   Snare") == ["Kick", "Snare", "", "", "", "", "", ""])
    }
}

@Suite("MCU strip identity after connection")
struct MCUStripIdentityTests {
    @Test(arguments: [false, true], [false, true])
    func connectedAtBankThree(duplicate: Bool, initialLCD: Bool) async throws {
        let names = (0..<32).map { String(format: "T%02d", duplicate && $0 == 27 ? 11 : $0) }
        let windows = (0..<4).map { LCDBankSurface.stripsRow(names, from: $0 * 8) }
        let surface = LCDBankSurface(response: .windows(windows, start: 3))
        let channel = MCUChannel(transport: surface, cache: StateCache(),
            axReadback: .init(readSelectedTrack: { await surface.buttonPresses.last?.track ?? 1 }),
            stripNames: { indexedLCDNames(windows) }, sleep: { _ in })
        await surface.attach(channel: channel)
        if initialLCD { await surface.seedUpperRow(windows[3]) }
        let target = duplicate ? 11 : 3
        let result = await channel.execute(operation: "track.select", params: ["index": String(target)])
        #expect(channelResultIsVerified(result))
        #expect(await surface.buttonPresses == [.init(function: .select, track: target)])
        let presses = await surface.sentBytes.compactMap(MCUProtocol.decodeButton).filter { $0.on }.map(\.function)
        let left = Array(repeating: MCUProtocol.ButtonFunction.bankLeft, count: 4)
        #expect(presses == left + (duplicate ? [.bankRight, .select, .bankLeft] : [.select]))
    }

    @Test(arguments: ["track.select", "track.set_mute", "track.set_solo", "track.set_arm", "track.set_automation"])
    func noLCDCannotAuthorizeAStrip(_ operation: String) async throws {
        let cache = StateCache()
        let surface = LCDBankSurface(response: .ignore)
        let channel = MCUChannel(transport: surface, cache: cache,
            axReadback: .init(readSelectedTrack: { 1 }, readMuted: { _ in false },
                              readSoloed: { _ in false }, readArmed: { _ in false }),
            stripNames: { indexedLCDNames(fourWindows) }, sleep: { _ in })
        await surface.attach(channel: channel)
        await surface.seedUpperRow(bank0Row)
        await channel.stop() // the cache still contains a previously matching LCD
        let answer = await channel.execute(operation: operation, params: ["index": "3", "enabled": "true", "mode": "write"])
        #expect(answer.isNotSent)
        #expect(HonestContract.stateCErrorCode(answer.message) == "bank_walk_unverified")
        #expect(await surface.buttonPresses.isEmpty)
        #expect(await surface.sentBytes == [MCUProtocol.encodeButton(.bankLeft, on: true),
                                            MCUProtocol.encodeButton(.bankLeft, on: false)])
    }

    @Test func unreadPreviousSelectionDoesNotHideAnIdentifiedDestination() async throws {
        let surface = LCDBankSurface(response: .windows(fourWindows))
        let channel = MCUChannel(transport: surface, cache: StateCache(),
            axReadback: .init(readSelectedTrack: { await surface.buttonPresses.last?.track }),
            stripNames: { indexedLCDNames(fourWindows) }, sleep: { _ in })
        await surface.attach(channel: channel)
        await surface.seedUpperRow(bank0Row)
        let result = await channel.execute(operation: "track.select", params: ["index": "2"])
        #expect(channelResultIsVerified(result))
        #expect(await surface.buttonPresses == [.init(function: .select, track: 2)])
        let fields = try #require(decodedJSONObject(result.message))
        #expect(fields["selection_before_unread"] as? String != nil)
    }

    @Test(arguments: [3, 11, 19], ["success", "anchor", "destination"])
    func duplicateNameReturnsToVerifiedBank(target: Int, scenario: String) async throws {
        let names = (0..<24).map { $0 % 8 == 3 ? "Bass" : String(format: "T%02d", $0) }
        let windows = (0..<3).map { LCDBankSurface.stripsRow(names, from: $0 * 8) }
        let surface = LCDBankSurface(response: .strips(names))
        let channel = MCUChannel(transport: surface, cache: StateCache(),
            axReadback: .init(readSelectedTrack: { await surface.buttonPresses.last?.track ?? 9 }),
            stripNames: { indexedLCDNames(windows) }, sleep: { _ in })
        await surface.attach(channel: channel)
        await surface.seedUpperRow(windows[0])
        let moved = await channel.execute(operation: "mixer.bank", params: ["direction": "right"])
        try #require(channelResultIsVerified(moved))
        if scenario == "anchor" {
            await surface.setResponse(.windows([bank3Row, windows[1]], start: 1))
        } else if scenario == "destination" {
            await surface.setResponse(.windows([windows[0], windows[1], bank3Row], start: 1))
        }
        let result = await channel.execute(operation: "track.select", params: ["index": String(target)])
        let fields = try #require(decodedJSONObject(result.message))
        let restored = try #require(fields["bank_restored"] as? Bool)
        #expect(restored)
        #expect(fields["bank_bookkeeping_after"] as? Int == 1)
        #expect(await channel.currentBank == 1)
        let steps = try #require(fields["step_windows"] as? [String])
        #expect(steps.last == windows[1])
        if scenario == "anchor" || (scenario == "destination" && target == 19) {
            #expect(result.isNotSent)
            #expect(await surface.buttonPresses.isEmpty)
        } else {
            #expect(channelResultIsVerified(result))
            #expect(await surface.buttonPresses == [.init(function: .select, track: target)])
            if scenario == "success" { #expect(await surface.stripOffset == 8) }
        }
    }

    @Test func identicalRedrawAfterRenameCannotConfirmBankRestoration() async throws {
        let surface = LCDBankSurface(response: .strips(bank0Names + bank1Names))
        let channel = MCUChannel(transport: surface, cache: StateCache(),
            axReadback: .init(readSelectedTrack: { 9 }),
            stripNames: { indexedLCDNames([bank1Row, bank1Row]) }, sleep: { _ in })
        await surface.attach(channel: channel)
        await surface.seedUpperRow(bank0Row)
        let moved = await channel.execute(operation: "mixer.bank", params: ["direction": "right"])
        try #require(channelResultIsVerified(moved))
        #expect(await surface.stripOffset == 8)

        // Renaming the first bank leaves the displayed second bank unchanged.
        await surface.setResponse(.strips(bank1Names + bank1Names))
        let result = await channel.execute(operation: "track.select", params: ["index": "3"])
        #expect(result.isNotSent)
        #expect(await surface.stripOffset == 0)
        #expect(await surface.buttonPresses.isEmpty)
        let fields = try #require(decodedJSONObject(result.message))
        let restored = try #require(fields["bank_restored"] as? Bool)
        #expect(!restored)
        #expect(await channel.bankPositionUntrusted)
    }

    @Test func identicalBanksDoNotProveTheLeftEdge() async {
        let windows = Array(repeating: bank0Row, count: 4)
        let surface = LCDBankSurface(response: .windows(windows, start: 3))
        let channel = MCUChannel(transport: surface, cache: StateCache(),
            axReadback: .init(readSelectedTrack: { 1 }),
            stripNames: { indexedLCDNames(windows) }, sleep: { _ in })
        await surface.attach(channel: channel)
        await surface.seedUpperRow(bank0Row)
        let answer = await channel.execute(operation: "track.select", params: ["index": "3"])
        #expect(answer.isNotSent)
        #expect(await surface.buttonPresses.isEmpty)
    }

    @Test func aFullShiftToTheWrongWindowDoesNotPermitAToggle() async {
        let surface = LCDBankSurface(response: .windows([bank0Row, bank2Row]))
        let channel = MCUChannel(transport: surface, cache: StateCache(),
            axReadback: .init(readMuted: { _ in false }),
            stripNames: { indexedLCDNames(fourWindows) }, sleep: { _ in })
        await surface.attach(channel: channel)
        await surface.seedUpperRow(bank0Row)
        let answer = await channel.execute(operation: "track.set_mute", params: ["index": "11", "enabled": "true"])
        #expect(answer.isNotSent)
        #expect(await surface.buttonPresses.isEmpty)
        #expect(await surface.sentBytes.count == 4)
    }

    @Test func wrongLandingRestoresByCountWhenAXRefuses() async throws {
        let surface = LCDBankSurface(response: .windows(fourWindows, start: 3))
        let channel = MCUChannel(transport: surface, cache: StateCache(),
            axReadback: .init(readSelectedTrack: { await surface.buttonPresses.last?.track ?? 1 },
                              selectTrack: { _ in .notSent("AX selection refused") }),
            stripNames: { indexedLCDNames(fourWindows) }, sleep: { _ in })
        await surface.attach(channel: channel)
        await surface.seedUpperRow(bank0Row) // stale but apparently unique
        let answer = await channel.execute(operation: "track.select", params: ["index": "4"])
        let body = try #require(decodedJSONObject(answer.message))
        #expect(body["state"] as? String == "C")
        #expect(body["ax_refusal"] as? String == "AX selection refused")
        #expect(body["observed_selected_track"] as? Int == 28)
        #expect(body["selection_before"] as? Int == 1)
        let selectionRestored = try #require(body["selection_restored"] as? Bool)
        #expect(selectionRestored)
        #expect(await surface.buttonPresses.map(\.track) == [28, 1])
    }

    @Test func compensatedSelectKeepsItsReceiptWhenAXDeclines() async throws {
        let router = ChannelRouter()
        let probe = HonestContract.encodeStateC(error: .bankWalkUnverified, hint: "wrong landing", extras: [
            "operation": "track.select", "selection_probe_attempted": true,
            "selection_before": 1, "selection_restored": true, "write_attempted": true,
        ])
        await router.register(MockChannel(id: .mcu, failWith: probe))
        await router.register(MockChannel(id: .accessibility, notSent: "AX refused"))
        let result = await router.route(operation: "track.select", params: ["index": "3"])
        let body = try #require(decodedJSONObject(result.message))
        #expect(body["ax_refusal"] as? String == "AX refused")
        #expect(body["selection_before"] as? Int == 1)
        #expect(try #require(body["selection_restored"] as? Bool))
        #expect(try #require(body["write_attempted"] as? Bool))
    }

    @Test(arguments: [false, true])
    func fallbackReportsAXRefusal(missed: Bool) async throws {
        let router = ChannelRouter()
        let refusal = HonestContract.encodeStateC(error: .trackStateUnreadable, hint: "rail missing")
        await router.register(MockChannel(id: .accessibility, notSent: refusal))
        await router.register(MockChannel(id: .mcu, failWith: missed ? HonestContract.encodeStateC(
            error: .bankWalkUnverified, hint: "silent") : nil, successEnvelope: HonestContract.encodeStateA()))
        let answer = await router.route(operation: "track.set_automation", params: ["index": "3", "mode": "write"])
        let body = try #require(decodedJSONObject(answer.message))
        #expect(body["state"] as? String == (missed ? "C" : "A"))
        let ax = try #require(body["ax_refusal"] as? [String: Any])
        #expect(ax["hint"] as? String == "rail missing")
        #expect(ax["error"] as? String == "track_state_unreadable")
    }
}

private final class MixerLanding: @unchecked Sendable {
    typealias Rows = MCUChannel.Membership
    let original = Rows(headers: [5], strips: [5])
    private let lock = NSLock()
    private var landed: Rows?
    private var user: Rows?
    private var restores = 0
    var restoreCount: Int { lock.withLock { restores } }

    func land(_ rows: Rows, then selection: Rows?) {
        lock.withLock {
            if landed == nil { landed = rows; user = selection }
        }
    }

    func binding(names: [Int: String], restoreWorks: Bool, shift: Bool = false) -> MCUChannel.SelectBinding {
        .init(position: 6, names: names, before: original, read: {
            self.lock.withLock {
                let observed = self.landed ?? self.original
                if let user = self.user { self.landed = user; self.user = nil }
                return observed
            }
        }, restore: { expected in
            self.lock.withLock {
                self.restores += 1
                if self.landed == expected && restoreWorks { self.landed = self.original }
            }
        }, modifiersReleased: { !shift })
    }
}

extension MCUStripIdentityTests {
    @Test func sharedAndHiddenHeadersUseTheAssociatedMixerPosition() {
        let headers = ["A", "Bus", "Shared", "C", "D"]
        let strips = ["A", "Bus", "C", "Hidden1", "Hidden2", "D"]
        let before = MCUChannel.Membership(headers: [1], strips: [1])
        #expect(MCUChannel.SelectBinding.address(2, headers: headers, strips: strips, before: before) == nil)
        #expect(MCUChannel.SelectBinding.address(3, headers: headers, strips: strips, before: before) == 2)
        #expect(MCUChannel.SelectBinding.address(4, headers: headers, strips: strips, before: before) == 5)
    }

    @Test(arguments: ["correct", "stale", "several", "none", "failed", "user", "shared", "ignored", "shift"])
    func selectMissRestoresOnlyItsOwnLanding(_ scenario: String) async throws {
        let model = MixerLanding()
        let surface = LCDBankSurface(response: .windows(fourWindows, start: scenario == "stale" ? 3 : 0))
        let window = bank0Row
        let names = indexedLCDNames(fourWindows)
        let rows: [Int]
        switch scenario {
        case "several": rows = [2, 3]
        case "none": rows = []
        case "correct": rows = [7]
        case "stale": rows = [30]
        default: rows = [4]
        }
        let landing = MCUChannel.Membership(headers: rows, strips: scenario == "correct" ? [6] : rows)
        let user = MCUChannel.Membership(headers: [1], strips: [1])
        let channel = MCUChannel(transport: surface, cache: StateCache(), selectBinding: { _ in
            scenario == "shared" ? nil : model.binding(names: names, restoreWorks: scenario != "failed", shift: scenario == "shift")
        }, sleep: { _ in
            if scenario != "ignored" { await surface.selectFeedback() }
            model.land(landing, then: scenario == "user" ? user : nil)
        })
        await surface.attach(channel: channel)
        await surface.seedUpperRow(window)
        let answer = await channel.execute(operation: "track.select", params: ["index": "7"])
        let body = try #require(decodedJSONObject(answer.message))
        if scenario == "shared" {
            #expect(answer.isNotSent)
            #expect(await surface.sentBytes.isEmpty)
            return
        }
        let sent = await surface.buttonPresses.map(\.track)
        #expect(sent == [scenario == "stale" ? 30 : 6])
        if scenario == "correct" {
            #expect(channelResultIsVerified(answer))
        } else if ["failed", "user", "ignored", "shift"].contains(scenario) {
            #expect(body["state"] as? String == "B")
            #expect(body["reason"] as? String == "selection_changed")
            #expect(body["observed_selected_track"] as? Int == (scenario == "user" ? 1 : 4))
            #expect(model.restoreCount == (scenario == "failed" ? 1 : 0))
        } else {
            #expect(body["state"] as? String == "C")
            let restored = try #require(body["selection_restored"] as? Bool)
            #expect(restored)
            #expect(model.restoreCount == 1)
        }
    }

    @Test(arguments: ["track.set_mute", "track.set_automation"])
    func missedControlProbeCannotSendTheControl(_ operation: String) async throws {
        let model = MixerLanding()
        let surface = LCDBankSurface(response: .windows(fourWindows, start: 3))
        let names = indexedLCDNames(fourWindows)
        let channel = MCUChannel(transport: surface, cache: StateCache(),
            axReadback: .init(readMuted: { _ in false }),
            selectBinding: { _ in model.binding(names: names, restoreWorks: true) },
            sleep: { _ in
                await surface.selectFeedback()
                model.land(.init(headers: [30], strips: [30]), then: nil)
            })
        await surface.attach(channel: channel)
        await surface.seedUpperRow(bank0Row)
        let result = await channel.execute(operation: operation, params: ["index": "7", "enabled": "true", "mode": "write"])
        #expect(result.isNotSent)
        #expect(await surface.buttonPresses == [.init(function: .select, track: 30)])
        #expect(model.restoreCount == 1)
    }

    @Test func restoringSelectionCanChangeTheBank() async throws {
        let model = MixerLanding()
        let surface = LCDBankSurface(response: .windows(fourWindows, start: 0))
        let names = indexedLCDNames(fourWindows)
        let channel = MCUChannel(transport: surface, cache: StateCache(),
            axReadback: .init(readMuted: { _ in await surface.buttonPresses.count == 2 }),
            selectBinding: { _ in model.binding(names: names, restoreWorks: true) },
            sleep: { _ in
                model.land(.init(headers: [7], strips: [6]), then: nil)
                if model.restoreCount > 0 { await surface.seedUpperRow(bank1Row) }
            })
        await surface.attach(channel: channel)
        await surface.seedUpperRow(bank0Row)
        let result = await channel.execute(operation: "track.set_mute", params: ["index": "7", "enabled": "true"])
        let body = try #require(decodedJSONObject(result.message))
        let selectionRestored = try #require(body["selection_restored"] as? Bool)
        let bankRestored = try #require(body["bank_restored"] as? Bool)
        #expect(selectionRestored)
        #expect(!bankRestored)
        #expect(await channel.bankPositionUntrusted)
    }

    @Test func addressedStacksDoNotInheritTheSelection() {
        #expect(!ChannelRouter.inheritsSelection("track.stack", ["action": "read"]))
        #expect(!ChannelRouter.inheritsSelection("track.stack", ["action": "create", "indices": "1,2"]))
        #expect(!ChannelRouter.inheritsSelection("track.stack", ["action": "move", "indices": "2", "after_index": "0"]))
        #expect(!ChannelRouter.inheritsSelection("track.stack", ["action": "flatten", "stack_index": "3"]))
        #expect(ChannelRouter.inheritsSelection("track.stack", ["action": "flatten", "indices": "3"]))
    }

    @Test func restoredGroupCanContinueToAX() async throws {
        let router = ChannelRouter()
        let probe = HonestContract.encodeStateC(error: .bankWalkUnverified, hint: "wrong landing", extras: [
            "operation": "track.select", "selection_probe_attempted": true,
            "selection_before_tracks": [2, 5], "selection_restored": true, "write_attempted": true,
        ])
        await router.register(MockChannel(id: .mcu, failWith: probe))
        await router.register(MockChannel(id: .accessibility, successEnvelope: HonestContract.encodeStateA()))
        let answer = await router.route(operation: "track.select", params: ["index": "7"])
        #expect(channelResultIsVerified(answer))
        let receipt = try #require(decodedJSONObject(answer.message)?["mcu_select_probe"] as? [String: Any])
        #expect(receipt["selection_before_tracks"] as? [Int] == [2, 5])
    }

    @Test func failedRestoreBlocksImplicitEditUntilVerifiedSelection() async throws {
        let router = ChannelRouter()
        let uncertain = HonestContract.encodeStateB(reason: .selectionChanged, extras: ["selection_restored": false])
        await router.register(MockChannel(id: .mcu, successEnvelope: uncertain))
        let ax = MockChannel(id: .accessibility, successEnvelope: HonestContract.encodeStateA())
        await router.register(ax)
        _ = await router.route(operation: "track.select", params: ["index": "6"])
        let denied = await router.route(operation: "track.delete")
        #expect(decodedJSONObject(denied.message)?["reason"] as? String == "selection_changed")
        let paste = await router.route(operation: "edit.paste")
        #expect(decodedJSONObject(paste.message)?["reason"] as? String == "selection_changed")
        #expect(await ax.executedOps.isEmpty)
        let explicit = await router.route(operation: "track.rename", params: ["index": "2", "name": "Bass"])
        #expect(channelResultIsVerified(explicit))
        let stillDenied = await router.route(operation: "edit.paste")
        #expect(!stillDenied.isSuccess)
        await router.register(MockChannel(id: .mcu, successEnvelope: HonestContract.encodeStateA()))
        let selected = await router.route(operation: "track.select", params: ["index": "5"])
        #expect(channelResultIsVerified(selected))
        let edit = await router.route(operation: "track.delete")
        #expect(channelResultIsVerified(edit))
    }
}
