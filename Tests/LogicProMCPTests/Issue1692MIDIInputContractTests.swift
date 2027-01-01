import ApplicationServices
import CoreMIDI
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #1692: chord size, zero duration and signed pitch bend, checked as the bytes the real
/// `MIDIEngine` hands to CoreMIDI. The sink stands in for `MIDIReceived` only; status-byte
/// assembly, 14-bit split and the order of note-ons and note-offs are the production code's.
private final class MIDIWireSink: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [MIDIEndpointRef: String] = [:]
    private var sent: [[UInt8]] = []
    /// Fail every send after this many have succeeded (nil = never fail).
    var failAfter: Int?
    /// Called after each successful send, outside the lock.
    var onSend: (@Sendable (Int) -> Void)?

    var messages: [[UInt8]] { lock.lock(); defer { lock.unlock() }; return sent }

    func runtime() -> MIDIEngine.Runtime {
        MIDIEngine.Runtime(
            createClient: { _, _ in (noErr, 11) },
            createSource: { [self] _, name in
                lock.lock(); names[22] = name; lock.unlock()
                return (noErr, 22)
            },
            createDestination: { _, _, _ in (noErr, 33) },
            disposeEndpoint: { _ in noErr },
            disposeClient: { _ in },
            sendMessage: { [self] _, bytes in
                lock.lock()
                if let failAfter, sent.count >= failAfter {
                    lock.unlock()
                    return -50
                }
                sent.append(bytes)
                let count = sent.count
                let hook = onSend
                lock.unlock()
                hook?(count)
                return noErr
            },
            endpointRuntime: .init(
                allEndpoints: { [self] in
                    lock.lock(); defer { lock.unlock() }
                    return .endpoints(Array(names.keys))
                },
                endpointName: { [self] endpoint in
                    lock.lock(); defer { lock.unlock() }
                    if let name = names[endpoint] { return .name(name) }
                    return .unknown("no such endpoint")
                },
                setUniqueID: { _, _ in noErr }
            ),
            acquireOwnershipLock: { .acquired(.testing {}) }
        )
    }
}

private func makeRouter(_ sink: MIDIWireSink) async throws -> ChannelRouter {
    let engine = MIDIEngine(runtime: sink.runtime())
    let channel = CoreMIDIChannel(engine: engine)
    try await channel.start()
    let router = ChannelRouter()
    await router.register(channel)
    return router
}

private func midi(_ command: String, _ params: [String: Value], _ router: ChannelRouter) async -> CallTool.Result {
    await MIDIDispatcher.handle(command: command, params: params, router: router, cache: StateCache())
}

private func isErr(_ result: CallTool.Result) -> Bool { result.isError ?? false }

private func text(_ result: CallTool.Result) -> String {
    result.content.compactMap { if case .text(let t, _, _) = $0 { return t } else { return nil } }.joined()
}

@Suite("Issue1692 MIDI input contracts") struct Issue1692MIDIInputContractTests {

    // MARK: chord size 1...128

    @Test func chordOf128NotesSendsEveryNoteOnThenEveryNoteOff() async throws {
        let sink = MIDIWireSink()
        let router = try await makeRouter(sink)
        let notes = (0..<128).map { Value.int($0) }
        let result = await midi("send_chord", ["notes": .array(notes), "velocity": .int(90), "duration_ms": .int(0)], router)
        #expect(!isErr(result), "\(text(result))")
        let expected = (0..<128).map { [UInt8(0x90), UInt8($0), 90] } + (0..<128).map { [UInt8(0x80), UInt8($0), 0] }
        #expect(sink.messages == expected)
    }

    @Test func chordBoundaries() async throws {
        let sink = MIDIWireSink()
        let router = try await makeRouter(sink)
        let one = await midi("send_chord", ["notes": .array([.int(60)]), "duration_ms": .int(0)], router)
        #expect(!isErr(one))
        #expect(sink.messages == [[0x90, 60, 100], [0x80, 60, 0]])

        let tooMany = await midi("send_chord", ["notes": .array((0..<129).map { .int($0 % 128) })], router)
        #expect(isErr(tooMany))
        #expect(text(tooMany).contains("1..128"))
        let none = await midi("send_chord", ["notes": .array([])], router)
        #expect(isErr(none))
        #expect(sink.messages.count == 2, "a refused chord must send nothing")
    }

    @Test func chordPartialFailureTurnsOffEveryNoteThatWentOut() async throws {
        let sink = MIDIWireSink()
        let router = try await makeRouter(sink)
        sink.failAfter = 3
        let result = await midi("send_chord", ["notes": .array([.int(60), .int(64), .int(67), .int(71), .int(74)]), "duration_ms": .int(0)], router)
        #expect(isErr(result))
        // Three note-ons reached the wire; the sink then refuses everything, so the note-offs are
        // attempted but cannot be recorded. Let it through again and the cleanup must land.
        #expect(sink.messages == [[0x90, 60, 100], [0x90, 64, 100], [0x90, 67, 100]])

        // Fail exactly the 4th send (a note-on) once, then accept: the note-offs must cover 60/64/67 only.
        let sink2 = MIDIWireSink()
        let failOnce = FailOnce(at: 4)
        let engine = MIDIEngine(runtime: failOnce.runtime(sink2))
        let channel = CoreMIDIChannel(engine: engine)
        try await channel.start()
        let r = await channel.execute(operation: "midi.send_chord", params: ["notes": "60,64,67,71,74", "duration_ms": "0", "velocity": "100", "channel": "0"])
        #expect(!r.isSuccess)
        #expect(sink2.messages == [
            [0x90, 60, 100], [0x90, 64, 100], [0x90, 67, 100],
            [0x80, 60, 0], [0x80, 64, 0], [0x80, 67, 0],
        ])
    }

    @Test func aNoteOffThatFailsOnceIsSentAgain() async throws {
        // Sends: on 60, on 64, on 67, off 60 (fails), off 64, off 67, then off 60 again.
        let sink = MIDIWireSink()
        let failOnce = FailOnce(at: 4)
        let channel = CoreMIDIChannel(engine: MIDIEngine(runtime: failOnce.runtime(sink)))
        try await channel.start()
        let r = await channel.execute(operation: "midi.send_chord", params: ["notes": "60,64,67", "duration_ms": "0", "velocity": "100", "channel": "0"])
        #expect(r.isSuccess, "\(r.message)")
        #expect(sink.messages == [
            [0x90, 60, 100], [0x90, 64, 100], [0x90, 67, 100],
            [0x80, 64, 0], [0x80, 67, 0], [0x80, 60, 0],
        ])
    }

    @Test func cancelledChordTurnsOffEveryNoteOnItSent() async throws {
        let sink = MIDIWireSink()
        let engine = MIDIEngine(runtime: sink.runtime())
        let channel = CoreMIDIChannel(engine: engine)
        try await channel.start()
        let task = Task {
            await channel.execute(operation: "midi.send_chord", params: ["notes": "60,64,67", "duration_ms": "30000", "velocity": "100", "channel": "0"])
        }
        // Wait (bounded) until all three note-ons are on the wire, then cancel during the hold.
        let deadline = Date().addingTimeInterval(5)
        while sink.messages.count < 3, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        task.cancel()
        let start = Date()
        let result = await task.value
        #expect(Date().timeIntervalSince(start) < 5, "cancel must cut the 30 s hold short")
        #expect(!result.isSuccess)
        #expect(sharedJSONObject(result.message)?["error"] as? String == "cancelled")
        #expect(sink.messages == [
            [0x90, 60, 100], [0x90, 64, 100], [0x90, 67, 100],
            [0x80, 60, 0], [0x80, 64, 0], [0x80, 67, 0],
        ])
    }

    // MARK: duration 0...30000

    @Test func zeroDurationNoteIsOnThenOffImmediately() async throws {
        let sink = MIDIWireSink()
        let router = try await makeRouter(sink)
        let start = Date()
        let result = await midi("send_note", ["note": .int(60), "velocity": .int(100), "duration_ms": .int(0)], router)
        #expect(!isErr(result), "\(text(result))")
        #expect(Date().timeIntervalSince(start) < 0.5)
        #expect(sink.messages == [[0x90, 60, 100], [0x80, 60, 0]])
    }

    @Test func durationBoundaries() async throws {
        let sink = MIDIWireSink()
        let router = try await makeRouter(sink)
        for bad in [-1, 30_001] {
            let note = await midi("send_note", ["note": .int(60), "duration_ms": .int(bad)], router)
            #expect(isErr(note))
            #expect(text(note).contains("0..30000"))
            let chord = await midi("send_chord", ["notes": .array([.int(60)]), "duration_ms": .int(bad)], router)
            #expect(isErr(chord))
        }
        #expect(sink.messages.isEmpty)
        // 30000 stays the accepted maximum (validated, not sent: the hold would take 30 s).
        let channel = CoreMIDIChannel(engine: MockCoreMIDIEngine())
        let over = await channel.execute(operation: "midi.send_note", params: ["note": "60", "duration_ms": "30001"])
        #expect(!over.isSuccess)
    }

    // MARK: pitch bend: unsigned `value` unchanged, signed `signed_value` added

    @Test func unsignedValueKeepsItsMeaning() async throws {
        let sink = MIDIWireSink()
        let router = try await makeRouter(sink)
        for v in [0, 8192, 16383] {
            let r = await midi("send_pitch_bend", ["value": .int(v)], router)
            #expect(!isErr(r), "\(text(r))")
        }
        #expect(sink.messages == [[0xE0, 0x00, 0x00], [0xE0, 0x00, 0x40], [0xE0, 0x7F, 0x7F]])
        for v in [-1, 16384] {
            let r = await midi("send_pitch_bend", ["value": .int(v)], router)
            #expect(isErr(r))
        }
        #expect(sink.messages.count == 3)
    }

    @Test func signedValueMapsCentreZeroToTheSameWire() async throws {
        let sink = MIDIWireSink()
        let router = try await makeRouter(sink)
        for v in [-8192, 0, 8191] {
            let r = await midi("send_pitch_bend", ["signed_value": .int(v), "channel": .int(2)], router)
            #expect(!isErr(r), "\(text(r))")
        }
        #expect(sink.messages == [[0xE1, 0x00, 0x00], [0xE1, 0x00, 0x40], [0xE1, 0x7F, 0x7F]])
        for v in [-8193, 8192] {
            let r = await midi("send_pitch_bend", ["signed_value": .int(v)], router)
            #expect(isErr(r))
            #expect(text(r).contains("-8192..8191"))
        }
        let both = await midi("send_pitch_bend", ["value": .int(8192), "signed_value": .int(0)], router)
        #expect(isErr(both))
        #expect(text(both).contains("not both"))
        let neither = await midi("send_pitch_bend", [:], router)
        #expect(isErr(neither))
        #expect(sink.messages.count == 3, "refusals send nothing")
    }
}

/// Fails exactly one send (the `at`-th, 1-based) and records the rest into `sink`.
private final class FailOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var attempts = 0
    let at: Int
    init(at: Int) { self.at = at }

    func runtime(_ sink: MIDIWireSink) -> MIDIEngine.Runtime {
        let base = sink.runtime()
        return MIDIEngine.Runtime(
            createClient: base.createClient,
            createSource: base.createSource,
            createDestination: base.createDestination,
            disposeEndpoint: base.disposeEndpoint,
            disposeClient: base.disposeClient,
            sendMessage: { [self] source, bytes in
                lock.lock(); attempts += 1; let n = attempts; lock.unlock()
                if n == at { return -50 }
                return base.sendMessage(source, bytes)
            },
            endpointRuntime: base.endpointRuntime,
            acquireOwnershipLock: base.acquireOwnershipLock
        )
    }
}

@Suite("Issue1692 duplicate scope and transport winding") struct Issue1692EditTransportContractTests {


    private func state(_ r: ChannelResult) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(r.message.utf8)) as? [String: Any])?["state"] as? String
    }

    @Test func duplicateRefusesAnUnknownScopeBeforeRouting() async {
        let router = ChannelRouter()
        let mock = MockChannel(id: .accessibility)
        await router.register(mock)
        let bad = await EditDispatcher.handle(command: "duplicate", params: ["scope": .string("everything")], router: router, cache: StateCache())
        #expect(isErr(bad))
        #expect(await mock.executedOps.isEmpty)
        _ = await EditDispatcher.handle(command: "duplicate", params: ["scope": .string("all_regions")], router: router, cache: StateCache())
        _ = await EditDispatcher.handle(command: "duplicate", params: [:], router: router, cache: StateCache())
        let ops = await mock.executedOps
        #expect(ops.map(\.1) == [["scope": "all_regions"], ["scope": "selection"]])
    }

    @Test func continuousWindingIsAnMCURouteAndTheBarStepIsUnchanged() async {
        #expect(ChannelRouter.v2RoutingTable["transport.rewind"] == [.accessibility])
        #expect(ChannelRouter.v2RoutingTable["transport.fast_forward"] == [.accessibility])
        #expect(ChannelRouter.v2RoutingTable["transport.rewind_continuous"] == [.mcu])
        #expect(ChannelRouter.v2RoutingTable["transport.fast_forward_continuous"] == [.mcu])

        let router = ChannelRouter()
        let mcu = MockChannel(id: .mcu, successEnvelope: #"{"state":"B","mcu_press_sent":true}"#)
        await router.register(mcu)
        let wind = TransportWindState()
        _ = await TransportDispatcher.handle(command: "fast_forward_continuous", params: [:], router: router, cache: StateCache(), windState: wind)
        _ = await TransportDispatcher.handle(command: "rewind_continuous", params: [:], router: router, cache: StateCache(), windState: wind)
        #expect(await mcu.executedOps.map(\.0) == ["transport.fast_forward_continuous", "transport.rewind_continuous"])
        // The wind is remembered for the next stop; only a verified stop clears it.
        #expect(await wind.isActive())
    }
}

@Suite("Issue1692 rename length") struct Issue1692RenameLengthTests {
    @Test func renameAcceptsWhatLogicStoresAndRefusesWhatItWouldCut() {
        for unit in ["a", "é", "가", "漢", "🎵", "e\u{301}"] {
            let width = unit.utf8.count
            let name = String(repeating: unit, count: 511 / width) + String(repeating: "a", count: 511 % width)
            #expect(name.utf8.count == 511)
            #expect(TrackDispatcher.renameNameFailure(name) == nil)
            #expect(TrackDispatcher.renameNameFailure(name + "a") != nil)
        }
        #expect(TrackDispatcher.renameNameFailure(String(repeating: "가", count: 171)) != nil)
        #expect(TrackDispatcher.renameNameFailure(String(repeating: "漢", count: 255)) != nil)
        #expect(TrackDispatcher.renameNameFailure(String(repeating: "a", count: 129)) == nil)
    }
}

/// Answers a Device Query with one feedback event after `delayMs`, as Logic does when it hears it.
private actor AnsweringMCUSurface: MCUTransportProtocol {
    private var onReceive: (@Sendable (MIDIFeedback.Event) -> Void)?
    private let delayMs: Int?
    private let endpoints: Int
    private(set) var queries = 0
    private(set) var unplugged = 0
    func unplug() { unplugged += 1 }
    /// Runs inside the endpoint census, standing in for a request that expires while it runs.
    var duringCensus: (@Sendable () -> Void)?
    init(answerAfterMs delayMs: Int?, endpoints: Int = 1) { self.delayMs = delayMs; self.endpoints = endpoints }
    func drawRow() {
        onReceive?(.sysEx(MCUProtocol.sysExHeader + [0x12, 0] + Array(repeating: 65, count: 56) + [0xF7]))
    }
    func setDuringCensus(_ hook: @escaping @Sendable () -> Void) { duringCensus = hook }
    func start(onReceive: @escaping @Sendable (MIDIFeedback.Event) -> Void) async throws { self.onReceive = onReceive }
    func endpointCensus() -> VirtualMIDIEndpointCensus {
        duringCensus?()
        return .init(endpointCount: endpoints, hasForeignEndpoint: false)
    }
    func stop() {}
    func send(_ bytes: [UInt8]) {
        guard bytes == MCUProtocol.encodeDeviceQuery() else { return }
        queries += 1
        guard let delayMs, let sink = onReceive else { return }
        if delayMs == 0 { sink(.pitchBend(channel: 8, value: 0)); return }   // answers inside the send
        Task {
            try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            sink(.pitchBend(channel: 8, value: 0))
        }
    }
}

@Suite("Issue1692 first MCU call waits for Logic's feedback") struct Issue1692MCUFirstFeedbackTests {
    @Test func handshakeBeforeDisplayDoesNotNeedAnotherQuery() async throws {
        let surface = AnsweringMCUSurface(answerAfterMs: 0)
        let cache = StateCache()
        let mcu = MCUChannel(transport: surface, cache: cache)
        try await mcu.start()
        try #require(await mcu.awaitFirstFeedback() != nil)
        let drawing = Task {
            try await Task.sleep(for: .milliseconds(50))
            await surface.drawRow()
        }
        _ = await mcu.awaitInitialDisplay(for: "mixer.bank")
        #expect(await cache.mcuUpperRowSnapshot().sequence > 0)
        #expect(await surface.queries == 1)
        try await drawing.value
        await mcu.stop()
    }

    @Test func aFreshChannelWaitsForTheFirstFeedbackInsteadOfRefusing() async throws {
        let surface = AnsweringMCUSurface(answerAfterMs: 200)
        let mcu = MCUChannel(transport: surface, cache: StateCache())
        try await mcu.start()
        #expect(!(await mcu.healthCheck().available), "no feedback yet right after start")
        let waited = await mcu.awaitFirstFeedback(timeoutMs: 1_500)
        #expect(waited != nil)
        #expect(await mcu.healthCheck().available)
    }

    @Test func aReplyThatArrivesDuringStartIsNotErased() async throws {
        let mcu = MCUChannel(transport: AnsweringMCUSurface(answerAfterMs: 0), cache: StateCache())
        try await mcu.start()
        #expect(await mcu.awaitFirstFeedback(timeoutMs: 1_000) != nil)
    }

    @Test func zeroEndpointsAreRefusedWithoutWaiting() async throws {
        let mcu = MCUChannel(transport: AnsweringMCUSurface(answerAfterMs: nil, endpoints: 0), cache: StateCache())
        try await mcu.start()
        let started = Date()
        #expect(await mcu.awaitFirstFeedback(timeoutMs: 1_500) == nil)
        #expect(Date().timeIntervalSince(started) < 1)
    }

    /// #2040: a surface that is bound already says nothing by itself; the setup plugs its port in anew and is greeted.
    @Test func aBoundSilentSurfaceIsHeardAfterItsPortIsPluggedInAnew() async throws {
        let surface = AnsweringMCUSurface(answerAfterMs: 0)
        let cache = StateCache()
        let mcu = MCUChannel(transport: surface, cache: cache)
        try await mcu.start()
        try #require(await mcu.awaitFirstFeedback() != nil)
        let before = try #require(await cache.getMCUConnection().lastFeedbackAt)
        let router = ChannelRouter()
        await router.register(mcu)
        #expect(await router.replugMCU() == nil)
        #expect(await surface.unplugged == 1)
        try #require(await mcu.awaitFirstFeedback() != nil)
        #expect(try #require(await cache.getMCUConnection().lastFeedbackAt) > before)
        #expect(await surface.queries == 2)
    }

    @Test func aWaitAfterAnUnansweredOneAsksAgain() async throws {
        let surface = AnsweringMCUSurface(answerAfterMs: nil)
        let mcu = MCUChannel(transport: surface, cache: StateCache())
        try await mcu.start()
        #expect(await mcu.awaitFirstFeedback(timeoutMs: 100) == nil)
        #expect(await surface.queries == 1, "the first wait relies on the start query and sends nothing")
        #expect(await mcu.awaitFirstFeedback(timeoutMs: 100) == nil)
        #expect(await surface.queries == 2)
    }

    @Test func aRequestThatExpiresDuringTheCensusSendsNoRetryQuery() async throws {
        let surface = AnsweringMCUSurface(answerAfterMs: nil)
        let mcu = MCUChannel(transport: surface, cache: StateCache())
        try await mcu.start()
        #expect(await mcu.awaitFirstFeedback(timeoutMs: 50) == nil)
        #expect(await surface.queries == 1)
        let authority = AuthorityFlag()
        await surface.setDuringCensus { authority.expire() }
        #expect(await mcu.awaitFirstFeedback(timeoutMs: 50, mayQuery: { authority.held }) == nil)
        #expect(await surface.queries == 1, "an expired request sends no new Device Query")
    }

    @Test func silenceStillRefusesAfterTheBound() async throws {
        let surface = AnsweringMCUSurface(answerAfterMs: nil)
        let mcu = MCUChannel(transport: surface, cache: StateCache())
        try await mcu.start()
        let started = Date()
        #expect(await mcu.awaitFirstFeedback(timeoutMs: 300) == nil)
        #expect(Date().timeIntervalSince(started) < 2)
        #expect(!(await mcu.healthCheck().available))
    }
}

private final class AuthorityFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = true
    var held: Bool { lock.withLock { value } }
    func expire() { lock.withLock { value = false } }
}

/// send_note through the server's deadline runner, which forwards the caller's cancel to the work.
@Suite("Issue1692 send_note cancellation through the server") struct Issue1692SendNoteCancellationTests {
    @Test(arguments: [false, true], [0, 2])
    func cancelSequence(key: Bool, after: Int) async throws {
        let sink = MIDIWireSink()
        let router = try await makeRouter(sink)
        let transport = MockKeyCmdTransport()
        let channel = MIDIKeyCommandsChannel(transport: transport)
        try await channel.start()
        let delay = after == 0 ? 500 : 0
        let notes = (0..<10).map { "\(60 + $0),\($0 * 500 + delay),2000,64" }.joined(separator: ";")
        let task = Task {
            if key {
                return await channel.execute(operation: "midi.play_sequence.keycmd", params: ["notes": notes]).message
            }
            let result = await LogicProServer.runWithDeadline(tool: "logic_midi", command: "play_sequence") {
                await midi("play_sequence", ["notes": .string(notes)], router)
            }
            return text(result)
        }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let count = key ? await transport.sentBytes.count : sink.messages.count
            if count >= after { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        if after == 0 { try await Task.sleep(for: .milliseconds(20)) }
        task.cancel()
        let message = await task.value
        let body = try #require(sharedJSONObject(message))
        #expect(body["error"] as? String == "cancelled")
        #expect(body["note_on_count"] as? Int == after)
        #expect(body["note_off_count"] as? Int == after)
        let attempted = try #require(body["write_attempted"] as? Bool)
        do {
            let held = attempted == (after > 0)
            #expect(held)
        }
        let bytes = key ? await transport.sentBytes : sink.messages
        let expected: [[UInt8]] = after == 0 ? [] : [[144,60,64], [144,61,64], [128,60,0], [128,61,0]]
        #expect(bytes == expected)
    }

    @Test func cancellationDuringFinalHoldLeavesFinishedNotesAlone() async throws {
        let sink = MIDIWireSink()
        let router = try await makeRouter(sink)
        let task = Task { await midi("play_sequence", ["notes": .string("60,0,50,64;61,0,3000,64")], router) }
        let deadline = Date().addingTimeInterval(2)
        while sink.messages.count < 3, Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        let result = await task.value
        #expect(sharedJSONObject(text(result))?["error"] as? String == "cancelled")
        #expect(sink.messages == [[144, 60, 64], [144, 61, 64], [128, 60, 0], [128, 61, 0]])
    }

    @Test func failedCancellationOffIsReported() async throws {
        let sink = MIDIWireSink()
        sink.failAfter = 1
        let router = try await makeRouter(sink)
        let task = Task { await midi("play_sequence", ["notes": .string("60,0,3000")], router) }
        let deadline = Date().addingTimeInterval(2)
        while sink.messages.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(1)) }
        task.cancel()
        let message = await task.value
        let body = try #require(sharedJSONObject(text(message)))
        #expect(body["error"] as? String == "cancelled")
        #expect(body["note_cleanup_status"] as? String == "send_failed")
    }

    private func serverSendNote(_ router: ChannelRouter) -> Task<CallTool.Result, Never> {
        Task {
            await LogicProServer.runWithDeadline(tool: "logic_midi", command: "send_note") {
                await midi("send_note", ["note": .int(60), "velocity": .int(100), "duration_ms": .int(30_000)], router)
            }
        }
    }

    @Test func aNoteCancelledBeforeItStartsSendsNothing() async throws {
        let sink = MIDIWireSink()
        let router = try await makeRouter(sink)
        let task = serverSendNote(router)
        task.cancel()
        let result = await task.value
        #expect(isErr(result))
        #expect(sink.messages.isEmpty)
    }

    @Test func aNoteCancelledDuringItsHoldIsTurnedOffAndReportedCancelled() async throws {
        let sink = MIDIWireSink()
        let router = try await makeRouter(sink)
        let task = serverSendNote(router)
        let deadline = Date().addingTimeInterval(5)
        while sink.messages.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        task.cancel()
        let started = Date()
        let result = await task.value
        #expect(Date().timeIntervalSince(started) < 5, "cancel must cut the 30 s hold short")
        #expect(isErr(result))
        #expect(text(result).contains("cancelled"))
        #expect(sink.messages == [[0x90, 60, 100], [0x80, 60, 0]])
    }

    @Test func aKeyCmdNoteCancelledDuringItsHoldIsTurnedOffAndReportedCancelled() async throws {
        let transport = MockKeyCmdTransport()
        let channel = MIDIKeyCommandsChannel(transport: transport)
        try await channel.start()
        let task = Task {
            await channel.execute(operation: "midi.send_note.keycmd",
                                  params: ["note": "60", "velocity": "100", "channel": "0", "duration_ms": "30000"])
        }
        let deadline = Date().addingTimeInterval(5)
        while await transport.sentBytes.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        task.cancel()
        let result = await task.value
        #expect(!result.isSuccess)
        #expect(sharedJSONObject(result.message)?["error"] as? String == "cancelled")
        #expect(await transport.sentBytes.count == 2)
    }

    @Test func aKeyCmdNoteCancelledBeforeItStartsSendsNothing() async throws {
        let transport = MockKeyCmdTransport()
        let channel = MIDIKeyCommandsChannel(transport: transport)
        try await channel.start()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await channel.execute(operation: "midi.send_note.keycmd",
                                         params: ["note": "60", "velocity": "100", "channel": "0", "duration_ms": "0"])
        }
        let result = await task.value
        #expect(!result.isSuccess)
        #expect(await transport.sentBytes.isEmpty)
    }
}

@Suite("Issue1692 KeyCmd chord cancellation") struct Issue1692KeyCmdChordCancellationTests {
    @Test func aCancelledKeyCmdChordTurnsOffWhatItStartedAndSaysSo() async throws {
        let transport = MockKeyCmdTransport()
        let channel = MIDIKeyCommandsChannel(transport: transport)
        try await channel.start()
        let task = Task {
            await channel.execute(operation: "midi.send_chord.keycmd",
                                  params: ["notes": "60,64,67", "velocity": "100", "channel": "0", "duration_ms": "30000"])
        }
        let deadline = Date().addingTimeInterval(5)
        while await transport.sentBytes.count < 3, Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        task.cancel()
        let started = Date()
        let result = await task.value
        #expect(Date().timeIntervalSince(started) < 5, "cancel must cut the 30 s hold short")
        #expect(!result.isSuccess)
        #expect(sharedJSONObject(result.message)?["error"] as? String == "cancelled")
        let sent = await transport.sentBytes
        #expect(sent.count == 6)
        #expect(sent.prefix(3).allSatisfy { $0.first.map { $0 & 0xF0 } == 0x90 })
        #expect(sent.suffix(3).allSatisfy { $0.first.map { $0 & 0xF0 } == 0x80 })
    }
}

@Suite("Issue1692 rename byte boundary through the dispatcher") struct Issue1692RenameDispatcherTests {
    @Test func a512ByteMixedNameIsRefusedBeforeAnyWrite() async {
        let router = ChannelRouter()
        let ax = MockChannel(id: .accessibility)
        await router.register(ax)
        let name = String(repeating: "가", count: 170) + "ab"
        #expect(name.utf8.count == 512)
        let result = await TrackDispatcher.handle(command: "rename", params: ["index": .int(0), "name": .string(name)],
                                                  router: router, cache: StateCache())
        #expect(isErr(result))
        #expect(text(result).contains("511 UTF-8 bytes"))
        #expect(await ax.executedOps.isEmpty)
    }
}

// MARK: - #1715 review: wind send outcome, wind scope, duplicate population and landing

/// A port manager for `ProductionMCUTransport`: the port is "created", the bytes go to the sink.
private actor WindPortManager: VirtualPortManaging {
    func createSendOnlyPort(name: String) throws -> MIDIPortManager.MIDIPortPair { .init(name: name, source: 301, destination: nil) }
    func createBidirectionalPort(
        name: String,
        onReceive: @escaping @Sendable (UnsafePointer<MIDIEventList>, UnsafeMutableRawPointer?) -> Void
    ) throws -> MIDIPortManager.MIDIPortPair { .init(name: name, source: 401, destination: 402) }
}

/// The production MCU channel behind a healthy face, so the router sends to it.
private actor HealthyMCUFront: Channel {
    nonisolated let id: ChannelID = .mcu
    let inner: MCUChannel
    init(_ inner: MCUChannel) { self.inner = inner }
    func start() async throws {}
    func stop() async {}
    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        await inner.execute(operation: operation, params: params)
    }
    func healthCheck() async -> ChannelHealth { .healthy(detail: "test front") }
}

@Suite("Issue1692 wind send outcome and scope") struct Issue1692WindSendTests {
    /// The production transport with a sink that refuses the given button bytes (MIDIReceived != noErr).
    private func router(refusing refused: [UInt8]) async throws -> ChannelRouter {
        let transport = ProductionMCUTransport(portManager: WindPortManager(), packetSink: { _, bytes in
            bytes == refused ? OSStatus(-50) : noErr
        })
        let mcu = MCUChannel(transport: transport, cache: StateCache())
        try await mcu.start()
        let router = ChannelRouter()
        await router.register(HealthyMCUFront(mcu))
        return router
    }

    private func object(_ result: CallTool.Result) -> [String: Any] {
        let text = result.content.compactMap { if case .text(let t, _, _) = $0 { return t } else { return nil } }.joined()
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:]
    }

    @Test func aRefusedPressStartsNoWindAndSaysNothingWasSent() async throws {
        let ff = MCUProtocol.transportButton(.fastForward)
        let router = try await router(refusing: MCUProtocol.encodeButton(ff, strip: 0, on: true))
        let result = await TransportDispatcher.handle(command: "fast_forward_continuous", params: [:], router: router, cache: StateCache())
        #expect(try #require(result.isError))
        #expect(result.content.description.contains("mcu_press_sent"))
        #expect(!(await router.windState.isActive()))
    }

    @Test func aRefusedReleaseAfterASentPressKeepsTheWindPending() async throws {
        let rw = MCUProtocol.transportButton(.rewind)
        let router = try await router(refusing: MCUProtocol.encodeButton(rw, strip: 0, on: false))
        let result = await TransportDispatcher.handle(command: "rewind_continuous", params: [:], router: router, cache: StateCache())
        #expect(try #require(result.isError))
        #expect(await router.windState.isActive(), "the press went out, so the wind may be running")
    }

    @Test func aRefusedMCUStopIsNotReportedSent() async throws {
        let stop = MCUProtocol.transportButton(.stop)
        let router = try await router(refusing: MCUProtocol.encodeButton(stop, strip: 0, on: true))
        await router.windState.started()
        let result = await TransportDispatcher.handle(command: "stop", params: [:], router: router, cache: StateCache(), sleep: { _ in })
        let outer = object(result)
        #expect(!(try #require(outer["mcu_press_sent"] as? Bool)))
        #expect(!(try #require(outer["mcu_release_sent"] as? Bool)))
        #expect(!(try #require(outer["ordinary_stop_sent"] as? Bool)))
        // The outer answer: nothing was sent, so no write was attempted and nothing succeeded.
        #expect(try #require(result.isError))
        #expect(outer["state"] as? String == "C")
        #expect(!(try #require(outer["success"] as? Bool)))
        #expect(!(try #require(outer["write_attempted"] as? Bool)))
        #expect(await router.windState.isActive())
    }

    /// #1728 review: the MCU Stop press went out but its release was refused. No further Stop is
    /// sent (exactly one press packet), the receipt says so, and the wind stays pending.
    @Test func aRefusedMCUStopReleaseSendsNoFurtherStop() async throws {
        let stop = MCUProtocol.transportButton(.stop)
        let pressBytes = MCUProtocol.encodeButton(stop, strip: 0, on: true)
        final class Sent: @unchecked Sendable {
            private var stored: [[UInt8]] = []; private let lock = NSLock()
            func add(_ b: [UInt8]) { lock.withLock { stored.append(b) } }
            func reset() { lock.withLock { stored.removeAll() } }
            var packets: [[UInt8]] { lock.withLock { stored } }
        }
        let sent = Sent()
        let transport = ProductionMCUTransport(portManager: WindPortManager(), packetSink: { _, bytes in
            sent.add(bytes)
            return bytes == MCUProtocol.encodeButton(stop, strip: 0, on: false) ? OSStatus(-50) : noErr
        })
        let mcu = MCUChannel(transport: transport, cache: StateCache())
        try await mcu.start()
        let router = ChannelRouter()
        await router.register(HealthyMCUFront(mcu))
        await router.windState.started()
        sent.reset()
        let result = await TransportDispatcher.handle(command: "stop", params: [:], router: router, cache: StateCache(), sleep: { _ in })
        let outer = object(result)
        #expect(try #require(result.isError))
        #expect(outer["state"] as? String == "B")
        #expect(try #require(outer["mcu_press_sent"] as? Bool))
        #expect(!(try #require(outer["mcu_release_sent"] as? Bool)))
        #expect(!(try #require(outer["ordinary_stop_sent"] as? Bool)))
        #expect(sent.packets.filter { $0 == pressBytes }.count == 1)
        #expect(await router.windState.isActive())
    }

    /// A refused MCU press is a confirmed no-send, so the next channel still runs.
    @Test func aRefusedPressGoesOnToTheNextChannel() async throws {
        let cycle = MCUProtocol.transportButton(.cycle)
        let router = try await router(refusing: MCUProtocol.encodeButton(cycle, strip: 0, on: true))
        let ax = MockChannel(id: .accessibility)
        await router.register(ax)
        let result = await router.route(operation: "transport.toggle_cycle", params: ["state_known": "true"])
        #expect(result.isSuccess)
        #expect(await ax.executedOps.map(\.0) == ["transport.toggle_cycle"])
    }

    /// A refused release after a sent press may have acted: no second channel presses again.
    @Test func aRefusedReleaseDoesNotGoOn() async throws {
        let cycle = MCUProtocol.transportButton(.cycle)
        let router = try await router(refusing: MCUProtocol.encodeButton(cycle, strip: 0, on: false))
        let ax = MockChannel(id: .accessibility)
        await router.register(ax)
        let result = await router.route(operation: "transport.toggle_cycle", params: ["state_known": "true"])
        #expect(!result.isSuccess)
        #expect(result.message.contains("mcu_press_sent"))
        #expect(await ax.executedOps.isEmpty)
    }

    /// The wind belongs to the router that started it: a fresh router's Stop is the ordinary one.
    @Test func aFreshRouterTakesTheOrdinaryStopPath() async throws {
        let winding = ChannelRouter()
        await winding.register(MockChannel(id: .mcu, successEnvelope: #"{"state":"B","mcu_press_sent":true}"#))
        _ = await TransportDispatcher.handle(command: "fast_forward_continuous", params: [:], router: winding, cache: StateCache())
        #expect(await winding.windState.isActive())

        let fresh = ChannelRouter()
        let mcu = MockChannel(id: .mcu)
        let cgEvent = MockChannel(id: .cgEvent)
        await fresh.register(mcu); await fresh.register(cgEvent)
        #expect(!(await fresh.windState.isActive()))
        _ = await TransportDispatcher.handle(command: "stop", params: [:], router: fresh, cache: StateCache(), sleep: { _ in })
        // The ordinary stop needs a reading of the transport, and there is none here.
        #expect(await mcu.executedOps.isEmpty)
        #expect(await cgEvent.executedOps.isEmpty)
    }
}

@Suite("Issue1692 duplicate population and landing") struct Issue1692DuplicateLandingTests {
    private func state(_ r: ChannelResult) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(r.message.utf8)) as? [String: Any])?["state"] as? String
    }

    /// Adapter level: the second region's ROLE read fails, so the best-effort walk drops it before
    /// the help counter sees it. The complete walk marks the population unproven.
    @Test func aFailedRoleReadInvalidatesThePopulation() throws {
        let builder = FakeAXRuntimeBuilder()
        let app = builder.element(2900), window = builder.element(2901), rail = builder.element(2902)
        let header0 = builder.element(2903), header1 = builder.element(2904), content = builder.element(2905)
        let seen = builder.element(2906), omitted = builder.element(2907)
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setChildren(window, [rail, content])
        builder.setAttribute(window, kAXPositionAttribute as String, axPoint(0, 0))
        builder.setAttribute(window, kAXSizeAttribute as String, axSize(1_200, 400))
        builder.setAttribute(rail, kAXRoleAttribute as String, kAXGroupRole as String)
        builder.setAttribute(rail, kAXDescriptionAttribute as String, "Tracks header")
        builder.setChildren(rail, [header0, header1])
        for (i, h) in [header0, header1].enumerated() {
            builder.setAttribute(h, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            builder.setAttribute(h, kAXPositionAttribute as String, axPoint(0, CGFloat(100 + 60 * i)))
            builder.setAttribute(h, kAXSizeAttribute as String, axSize(200, 40))
        }
        builder.setAttribute(content, kAXRoleAttribute as String, kAXGroupRole as String)
        builder.setAttribute(content, kAXDescriptionAttribute as String, "Tracks contents")
        builder.setChildren(content, [seen, omitted])
        for (i, r) in [seen, omitted].enumerated() {
            builder.setAttribute(r, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            builder.setAttribute(r, kAXDescriptionAttribute as String, "MIDI Region")
            builder.setAttribute(r, kAXHelpAttribute as String, "Region starts at 1 bars and ends at 2 bars, MIDI region.")
            builder.setAttribute(r, kAXPositionAttribute as String, axPoint(240, CGFloat(108 + 60 * i)))
            builder.setAttribute(r, kAXSizeAttribute as String, axSize(320, 24))
        }
        builder.setAttribute(seen, kAXSelectedAttribute as String, true)
        let omittedID = builder.elementID(omitted)
        let runtime = builder.makeLogicRuntime(
            appElement: app,
            attributeValueResultHandler: { element, attribute in
                guard attribute == kAXRoleAttribute as String, builder.elementID(element) == omittedID else { return nil }
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            },
            setAttributeHandler: nil, performActionHandler: nil)
        guard case .success(let strict) = AccessibilityChannel.enumerateRegionItems(runtime: runtime, requiringCompleteTraversal: true) else {
            Issue.record("enumeration failed"); return
        }
        #expect(strict.layoutTraversalIncomplete)
        #expect(!strict.coversWholePopulation)
        let response = AccessibilityChannel.defaultGetRegions(runtime: runtime)
        let inventory = try #require(JSONSerialization.jsonObject(with: Data(response.message.utf8)) as? [String: Any])
        let complete = try #require(inventory["complete"] as? Bool)
        #expect(!complete)
        #expect(inventory["scope"] as? String == "visible_arrange_area")
    }
}


@Suite("Issue1692 #1728 review witnesses") struct Issue1728ReviewTests {
    private func state(_ r: ChannelResult) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(r.message.utf8)) as? [String: Any])?["state"] as? String
    }

    /// A stack header whose role read fails: the best-effort rail drops it, the verified rail read
    /// does not, so the population is unproven.
    @Test func aStackHeaderWithAnUnreadableRoleIsNotAFullPopulation() throws {
        let builder = FakeAXRuntimeBuilder()
        let app = builder.element(3900), window = builder.element(3901), rail = builder.element(3902)
        let header0 = builder.element(3903), stack = builder.element(3904), content = builder.element(3905)
        let region = builder.element(3906)
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setChildren(window, [rail, content])
        builder.setAttribute(window, kAXPositionAttribute as String, axPoint(0, 0))
        builder.setAttribute(window, kAXSizeAttribute as String, axSize(1_200, 400))
        builder.setAttribute(rail, kAXRoleAttribute as String, kAXGroupRole as String)
        builder.setAttribute(rail, kAXDescriptionAttribute as String, "Tracks header")
        builder.setChildren(rail, [header0, stack])
        for (i, h) in [header0, stack].enumerated() {
            builder.setAttribute(h, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            builder.setAttribute(h, kAXPositionAttribute as String, axPoint(0, CGFloat(100 + 60 * i)))
            builder.setAttribute(h, kAXSizeAttribute as String, axSize(200, 40))
        }
        builder.setAttribute(content, kAXRoleAttribute as String, kAXGroupRole as String)
        builder.setAttribute(content, kAXDescriptionAttribute as String, "Tracks contents")
        builder.setChildren(content, [region])
        builder.setAttribute(region, kAXRoleAttribute as String, kAXLayoutItemRole as String)
        builder.setAttribute(region, kAXDescriptionAttribute as String, "MIDI Region")
        builder.setAttribute(region, kAXHelpAttribute as String, "Region starts at 1 bars and ends at 2 bars, MIDI region.")
        builder.setAttribute(region, kAXPositionAttribute as String, axPoint(240, 108))
        builder.setAttribute(region, kAXSizeAttribute as String, axSize(320, 24))
        builder.setAttribute(region, kAXSelectedAttribute as String, true)
        let stackID = builder.elementID(stack)
        let runtime = builder.makeLogicRuntime(
            appElement: app,
            attributeValueResultHandler: { element, attribute in
                guard attribute == kAXRoleAttribute as String, builder.elementID(element) == stackID else { return nil }
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            },
            setAttributeHandler: nil, performActionHandler: nil)
        guard case .success(let strict) = AccessibilityChannel.enumerateRegionItems(runtime: runtime, requiringCompleteTraversal: true) else {
            Issue.record("enumeration failed"); return
        }
        #expect(!strict.coversWholePopulation)
    }

}


@Suite("Issue1692 #1728 round 2 duplicate witnesses") struct Issue1728Round2DuplicateTests {
    private func state(_ r: ChannelResult) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(r.message.utf8)) as? [String: Any])?["state"] as? String
    }

    /// One track, one header, and the given layout items in the content group.
    private func arrange(_ items: [(x: CGFloat, width: CGFloat, help: String?, selected: Bool)])
        -> (FakeAXRuntimeBuilder, AXUIElement, [AXUIElement]) {
        let builder = FakeAXRuntimeBuilder()
        let app = builder.element(5900), window = builder.element(5901), rail = builder.element(5902)
        let header = builder.element(5903), content = builder.element(5904)
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setChildren(window, [rail, content])
        builder.setAttribute(window, kAXPositionAttribute as String, axPoint(0, 0))
        builder.setAttribute(window, kAXSizeAttribute as String, axSize(1_200, 400))
        builder.setAttribute(rail, kAXRoleAttribute as String, kAXGroupRole as String)
        builder.setAttribute(rail, kAXDescriptionAttribute as String, "Tracks header")
        builder.setChildren(rail, [header])
        builder.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
        builder.setAttribute(header, kAXPositionAttribute as String, axPoint(0, 100))
        builder.setAttribute(header, kAXSizeAttribute as String, axSize(200, 40))
        builder.setAttribute(content, kAXRoleAttribute as String, kAXGroupRole as String)
        builder.setAttribute(content, kAXDescriptionAttribute as String, "Tracks contents")
        var elements: [AXUIElement] = []
        for (i, item) in items.enumerated() {
            let r = builder.element(5910 + i)
            builder.setAttribute(r, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            builder.setAttribute(r, kAXDescriptionAttribute as String, "Piano")
            if let help = item.help { builder.setAttribute(r, kAXHelpAttribute as String, help) }
            builder.setAttribute(r, kAXPositionAttribute as String, axPoint(item.x, 108))
            builder.setAttribute(r, kAXSizeAttribute as String, axSize(item.width, 24))
            builder.setAttribute(r, kAXSelectedAttribute as String, item.selected)
            elements.append(r)
        }
        builder.setChildren(content, elements)
        return (builder, app, elements)
    }


    /// A layout item with no AXHelp cannot be classified, so it may be a region: a population read
    /// with one is not complete.
    @Test func aLayoutItemWithNoHelpInvalidatesThePopulation() throws {
        let (builder, app, _) = arrange([(240, 100, "Region starts at 1 bars and ends at 2 bars, MIDI region.", true),
                                         (400, 100, nil, false)])
        let runtime = builder.makeLogicRuntime(appElement: app, attributeValueResultHandler: nil,
                                               setAttributeHandler: nil, performActionHandler: nil)
        guard case .success(let strict) = AccessibilityChannel.enumerateRegionItems(runtime: runtime, requiringCompleteTraversal: true) else {
            Issue.record("enumeration failed"); return
        }
        #expect(strict.layoutItemsWithUnreadableHelp == 1)
        #expect(!strict.coversWholePopulation)
        let response = AccessibilityChannel.defaultGetRegions(runtime: runtime)
        let payload = try JSONDecoder().decode(RegionInventoryPayload.self, from: Data(response.message.utf8))
        #expect(!payload.isComplete)
        #expect(payload.returnedCount == 1)
    }

}
