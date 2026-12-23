import Testing
@testable import LogicProMCP

// WS6 / AC1 + AC2 (audit-concurrency MCU race + audit-completeness bank-offset).
//
// The production MCU feedback path used to fan every parsed event into an
// unstructured Task{} at TWO sites (MCUChannel + ProductionMCUTransport), so
// an actor admitted events in scheduling order rather than arrival order —
// pitch-bend echoes could land last-write-wins out of order and flip a mixer
// write to a false State A/B. WS6 replaces both fan-outs with ONE ordered
// AsyncStream single-consumer drained in start() and cancelled in stop().
//
// These tests reuse the module-internal MockMCUTransport (declared in
// MCUChannelTests.swift): `emit()` invokes the channel's feedback sink exactly
// as the CoreMIDI callback would.

/// The MCU message that writes `text` at the start of the LCD's upper row.
private func lcd(_ text: String) -> MIDIFeedback.Event {
    .sysEx([0xF0, 0x00, 0x00, 0x66, 0x14, 0x12, 0x00] + Array(text.utf8) + [0xF7])
}

/// Polls the cached upper row until it starts with `text` or two seconds have passed.
private func row(of cache: StateCache, reaches text: String) async -> Bool {
    for _ in 0..<200 {
        if await cache.getMCUDisplay().upperRow.hasPrefix(text) { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return false
}

// MARK: - AC1: ordered single-consumer + lifecycle

@Test func testBurstFeedbackProcessedInFIFOOrder() async throws {
    // 255 writes of the same cells. One ordered consumer leaves the last; the per-event Task{} fan-out
    // this replaced left whichever landed last.
    let cache = StateCache()
    let transport = MockMCUTransport()
    let channel = MCUChannel(transport: transport, cache: cache)
    try await channel.start()

    for value in 1...255 { await transport.emit(lcd(String(format: "%03d", value))) }
    let drained = await row(of: cache, reaches: "255")
    #expect(drained)
    try? await Task.sleep(nanoseconds: 50_000_000)
    #expect(await cache.getMCUDisplay().upperRow.hasPrefix("255"))

    await channel.stop()
}

@Test func testStartStopStartCreatesFreshStream() async throws {
    let cache = StateCache()
    let transport = MockMCUTransport()
    let channel = MCUChannel(transport: transport, cache: cache)

    try await channel.start()
    await channel.stop()
    try await channel.start()

    await transport.emit(lcd("fresh"))
    let processed = await row(of: cache, reaches: "fresh")
    #expect(processed)
    #expect(await transport.startCount == 2)

    await channel.stop()
}

@Test func testFeedbackAfterStopIsIgnored() async throws {
    let cache = StateCache()
    let transport = MockMCUTransport()
    let channel = MCUChannel(transport: transport, cache: cache)
    try await channel.start()

    await transport.emit(lcd("before"))
    let processed = await row(of: cache, reaches: "before")
    #expect(processed)

    await channel.stop()

    let after = await cache.getMCUDisplay().upperRow
    await transport.emit(lcd("late!!"))
    try? await Task.sleep(nanoseconds: 200_000_000)  // allow any stray task to run
    #expect(await cache.getMCUDisplay().upperRow == after)
    #expect(!after.hasPrefix("late!!"))
}
