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
        #expect(result.message.contains("cancelled"))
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
    private typealias Obs = AccessibilityChannel.DuplicateObservation

    private typealias Key = AccessibilityChannel.DuplicateRegionKey
    private static let r0 = Key.bars(0, 1, 5)
    private static let r1 = Key.bars(1, 3, 7)
    private static let r2 = Key.bars(2, 9, 13)

    private func state(_ r: ChannelResult) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(r.message.utf8)) as? [String: Any])?["state"] as? String
    }

    @Test func duplicateIsStateAOnlyWhenEachSourceTrackGainsItsCopies() {
        let before = Obs(regions: [Self.r0, Self.r1, Self.r2], selected: [Self.r0], complete: true)
        let copy0 = Key.bars(0, 5, 9)
        let ok = AccessibilityChannel.duplicateVerdict(scope: .selection, before: before, pressedWith: before,
                                                       after: Obs(regions: before.regions + [copy0], selected: [], complete: true))
        #expect(state(ok) == "A")
        let short = AccessibilityChannel.duplicateVerdict(scope: .selection, before: before, pressedWith: before,
                                                          after: Obs(regions: before.regions, selected: [], complete: true))
        #expect(short.message.contains("readback_mismatch"))
        let all = Obs(regions: before.regions, selected: before.regions, complete: true)
        // Measured 2026-12-11 (ko, 13.0): Repeat > Once moves a multi-region selection as one block,
        // by its last end minus its first start (1-2 and 2-3 landed at 3-4 and 4-5).
        let copies = all.regions.map { $0.shifted(by: 12) }
        let allOK = AccessibilityChannel.duplicateVerdict(scope: .selection, before: all, pressedWith: all,
                                                          after: Obs(regions: before.regions + copies, selected: [], complete: true))
        #expect(state(allOK) == "A")
        let partial = AccessibilityChannel.duplicateVerdict(scope: .selection, before: all, pressedWith: all,
                                                            after: Obs(regions: before.regions + copies, selected: [], complete: false))
        #expect(partial.message.contains("readback_unavailable"))
    }

    /// The count grows by one, but on track 2 while the selected region is on track 0.
    @Test func aCopyOnTheWrongTrackIsNotADuplicate() {
        let before = Obs(regions: [Self.r0, Self.r2], selected: [Self.r0], complete: true)
        let wrong = AccessibilityChannel.duplicateVerdict(
            scope: .selection, before: before, pressedWith: before,
            after: Obs(regions: before.regions + [Key.bars(2, 13, 17)], selected: [], complete: true))
        #expect(state(wrong) == "B")
        #expect(wrong.message.contains("copy_not_found_where_repeat_lands"))
        // A source region that vanished while its track grew is not a duplicate either.
        let moved = AccessibilityChannel.duplicateVerdict(
            scope: .selection, before: before, pressedWith: before,
            after: Obs(regions: [Self.r2, Key.bars(0, 5, 9), Key.bars(0, 9, 13)], selected: [], complete: true))
        #expect(moved.message.contains("source_region_missing_after_repeat"))
    }

    /// Adapter level: two regions in view, one selected, the second's AXHelp read fails. The
    /// enumeration drops it, so the read is not a full population, though the visible read alone
    /// says "1 selected of 1".
    @Test func aRegionWithUnreadableHelpIsNotAFullPopulation() throws {
        let builder = FakeAXRuntimeBuilder()
        let app = builder.element(1900), window = builder.element(1901), rail = builder.element(1902)
        let header0 = builder.element(1903), header1 = builder.element(1904), content = builder.element(1905)
        let seen = builder.element(1906), omitted = builder.element(1907)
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
                guard attribute == kAXHelpAttribute as String, builder.elementID(element) == omittedID else { return nil }
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            },
            setAttributeHandler: nil, performActionHandler: nil)
        guard case .success(let result) = AccessibilityChannel.enumerateRegionItems(runtime: runtime) else {
            Issue.record("enumeration failed"); return
        }
        #expect(result.regions.count == 1)
        #expect(result.coversWholeArrangement, "the viewport rule alone would call this complete")
        let observed = Obs(from: result, selectedIndices: try #require(Obs.selectedIndices(in: result, runtime: runtime.ax)), runtime: runtime.ax)
        #expect(observed.selectedCount == 1 && observed.regionCount == 1)
        #expect(!observed.complete)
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
        #expect(ChannelRouter.v2RoutingTable["transport.rewind"] == [.cgEvent])
        #expect(ChannelRouter.v2RoutingTable["transport.fast_forward"] == [.cgEvent])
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
    /// Runs inside the endpoint census, standing in for a request that expires while it runs.
    var duringCensus: (@Sendable () -> Void)?
    init(answerAfterMs delayMs: Int?, endpoints: Int = 1) { self.delayMs = delayMs; self.endpoints = endpoints }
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
        #expect(result.message.contains("cancelled"))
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
        #expect(result.message.contains("cancelled"))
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

    /// A refused MCU press on play is a confirmed no-send, so the next rung (CoreMIDI) still runs.
    @Test func aRefusedPlayPressFallsThroughToTheNextRung() async throws {
        let play = MCUProtocol.transportButton(.play)
        let router = try await router(refusing: MCUProtocol.encodeButton(play, strip: 0, on: true))
        let coreMIDI = MockChannel(id: .coreMIDI)
        await router.register(coreMIDI)
        let result = await router.route(operation: "transport.play")
        #expect(result.isSuccess)
        #expect(await coreMIDI.executedOps.map(\.0) == ["transport.play"])
    }

    /// A refused release after a sent press may have acted: no second rung presses again.
    @Test func aRefusedPlayReleaseDoesNotFallThrough() async throws {
        let play = MCUProtocol.transportButton(.play)
        let router = try await router(refusing: MCUProtocol.encodeButton(play, strip: 0, on: false))
        let coreMIDI = MockChannel(id: .coreMIDI)
        await router.register(coreMIDI)
        let result = await router.route(operation: "transport.play")
        #expect(!result.isSuccess)
        #expect(result.message.contains("mcu_press_sent"))
        #expect(await coreMIDI.executedOps.isEmpty)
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
        #expect(!(await mcu.executedOps.map(\.0).contains("transport.stop_wind")))
        // #1906: the ordinary stop takes the MCU rung first, so it is MCU that carries it.
        #expect(await mcu.executedOps.map(\.0).contains("transport.stop"))
        #expect(await cgEvent.executedOps.isEmpty)
    }
}

@Suite("Issue1692 duplicate population and landing") struct Issue1692DuplicateLandingTests {
    private typealias Obs = AccessibilityChannel.DuplicateObservation
    private typealias Key = AccessibilityChannel.DuplicateRegionKey
    private func state(_ r: ChannelResult) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(r.message.utf8)) as? [String: Any])?["state"] as? String
    }

    /// Same track, right count, wrong span: an unrelated region at bars 21-22 is not the copy of 1-5.
    @Test func aSameTrackRegionThatIsNotWhereRepeatLandsIsNotACopy() {
        let source = Key.bars(0, 1, 5)
        let before = Obs(regions: [source], selected: [source], complete: true)
        let wrong = AccessibilityChannel.duplicateVerdict(scope: .selection, before: before, pressedWith: before,
            after: Obs(regions: [source, Key.bars(0, 21, 22)], selected: [], complete: true))
        #expect(state(wrong) == "B")
        #expect(wrong.message.contains("copy_not_found_where_repeat_lands"))
    }

    /// Two sources on two tracks repeat as one block: each lands after the block's last end.
    @Test func aMultiTrackSelectionLandsAfterTheWholeSelection() {
        let a = Key.bars(0, 1, 3), b = Key.bars(1, 2, 5)
        let before = Obs(regions: [a, b], selected: [a, b], complete: true)
        let ok = AccessibilityChannel.duplicateVerdict(scope: .selection, before: before, pressedWith: before,
            after: Obs(regions: [a, b, a.shifted(by: 4), b.shifted(by: 4)], selected: [], complete: true))
        #expect(state(ok) == "A")
    }

    /// An unread track (-1) or span (-1, -1) is no identity: the read is not complete, so State B.
    @Test func unreadIdentitiesAreNotComparisonKeys() {
        let unread = Key.bars(-1, -1, -1)
        #expect(!unread.isRead)
        #expect(Key.bars(0, 1, 5).isRead)
        #expect(!AccessibilityChannel.DuplicateRegionKey(trackIndex: 0, startBar: 1, endBar: 5).isRead, "no frame, no identity")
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
    }
}


/// Test keys on a 100-point-per-bar arrange: bar b starts at x = (b - 1) * 100.
extension AccessibilityChannel.DuplicateRegionKey {
    static func bars(_ track: Int, _ start: Int, _ end: Int) -> Self {
        Self(trackIndex: track, startBar: start, endBar: end,
             x: start > 0 ? Double(start - 1) * 100 : -1, width: end > start ? Double(end - start) * 100 : -1)
    }
    func shifted(by bars: Int) -> Self {
        Self(trackIndex: trackIndex, startBar: startBar + bars, endBar: endBar + bars, x: x + Double(bars) * 100, width: width)
    }
}

@Suite("Issue1692 #1728 review witnesses") struct Issue1728ReviewTests {
    private typealias Obs = AccessibilityChannel.DuplicateObservation
    private typealias Key = AccessibilityChannel.DuplicateRegionKey
    private func state(_ r: ChannelResult) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(r.message.utf8)) as? [String: Any])?["state"] as? String
    }

    /// 4/4 at 100 pt per bar: a source at 1.2-1.4 (x 25, width 50) whole-bar keys as bars 1-1.
    /// Repeat lands it at 1.4-2.2 (x 75), which the help text calls bars 1-2: a correct
    /// cross-bar landing. An unrelated region inside bar 1 (x 10) keys as 1-1 and must not pass.
    @Test func aSubBarRepeatIsTiedToItsSourceByFrame() {
        let source = Key(trackIndex: 0, startBar: 1, endBar: 1, x: 25, width: 50)
        let before = Obs(regions: [source], selected: [source], complete: true)
        let landed = Key(trackIndex: 0, startBar: 1, endBar: 2, x: 75, width: 50)
        let ok = AccessibilityChannel.duplicateVerdict(scope: .selection, before: before, pressedWith: before,
            after: Obs(regions: [source, landed], selected: [], complete: true))
        #expect(state(ok) == "A")
        let impostor = Key(trackIndex: 0, startBar: 1, endBar: 1, x: 10, width: 50)
        let bad = AccessibilityChannel.duplicateVerdict(scope: .selection, before: before, pressedWith: before,
            after: Obs(regions: [source, impostor], selected: [], complete: true))
        #expect(state(bad) == "B")
        #expect(bad.message.contains("copy_not_found_where_repeat_lands"))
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
        let observed = Obs(from: strict, selectedIndices: try #require(Obs.selectedIndices(in: strict, runtime: runtime.ax)), runtime: runtime.ax)
        #expect(!observed.complete)
    }

    /// The deadline cancels the request's task; a press reached after that is not made.
    @Test func noNativePressAfterTheRequestWasCancelled() async {
        final class Presses: @unchecked Sendable { var count = 0 }
        let presses = Presses()
        let builder = FakeAXRuntimeBuilder()
        let item = builder.element(4900)
        builder.setAttribute(item, kAXEnabledAttribute as String, true)
        let runtime = builder.makeLogicRuntime(appElement: item, attributeValueResultHandler: nil, setAttributeHandler: nil,
                                               performActionHandler: { _, _ in presses.count += 1; return true })
        final class Box: @unchecked Sendable {
            let item: AXUIElement; let runtime: AXHelpers.Runtime
            init(_ item: AXUIElement, _ runtime: AXHelpers.Runtime) { self.item = item; self.runtime = runtime }
        }
        let box = Box(item, runtime.ax)
        let task = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return AccessibilityChannel.pressIfStillAuthorized(box.item, runtime: box.runtime).attempted
        }
        #expect(!(await task.value))
        #expect(presses.count == 0)
        #expect(AccessibilityChannel.pressIfStillAuthorized(item, runtime: runtime.ax).attempted)
        #expect(presses.count == 1)
    }
}


@Suite("Issue1692 #1728 round 2 duplicate witnesses") struct Issue1728Round2DuplicateTests {
    private typealias Obs = AccessibilityChannel.DuplicateObservation
    private typealias Key = AccessibilityChannel.DuplicateRegionKey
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

    private enum Change: CaseIterable, Sendable {
        case none, emptySelection, outerGroup, scrollableTimeline, scrollableTracks, hidden, collapsedStack, otherFocus
        case selectError, subset, changedAtOnce, hiddenAfter, staleMenu, staysDisabled, lostOnRefresh
    }

    /// Drive the real selector, menu opening, press boundary and verdict. The same
    /// two exposed regions are present even when there can be more off screen.
    @Test func repeatingAllRequiresTheWholeFocusedPageAtEachBoundary() async throws {
        for change in Change.allCases {
            let help = "Region starts at 1 bars and ends at 2 bars, MIDI region."
            let (b, app, _) = arrange([(240, 60, help, change != .emptySelection), (300, 60, help, false)])
            let window = b.element(5901), rail = b.element(5902), content = b.element(5904)
            func node(_ id: Int, _ role: String, children: [AXUIElement] = []) -> AXUIElement {
                let e = b.element(id)
                b.setAttribute(e, kAXRoleAttribute, role)
                b.setAttribute(e, kAXWindowAttribute, window)
                b.setChildren(e, children)
                return e
            }
            b.setAttribute(window, kAXRoleAttribute, kAXWindowRole)
            b.setAttribute(window, kAXTitleAttribute, "Example")
            b.setAttribute(app, kAXFocusedWindowAttribute, window)
            b.setAttribute(app, kAXFrontmostAttribute, true)
            let focus = change == .otherFocus ? rail : (change == .none ? b.element(5910) : content)
            b.setAttribute(app, kAXFocusedUIElementAttribute, focus)
            let h = node(5920, kAXScrollBarRole), v = node(5921, kAXScrollBarRole)
            for (bar, axis, enabled) in [(h, kAXHorizontalOrientationValue, change == .scrollableTimeline),
                                          (v, kAXVerticalOrientationValue, change == .scrollableTracks)] {
                b.setAttribute(bar, kAXOrientationAttribute, axis)
                b.setAttribute(bar, kAXValueAttribute, 0)
                b.setAttribute(bar, kAXEnabledAttribute, enabled)
            }
            if change == .collapsedStack {
                let disclosure = node(5939, kAXDisclosureTriangleRole)
                b.setAttribute(disclosure, kAXValueAttribute, 0)
                b.setChildren(b.element(5903), [disclosure])
            }
            let headerArea = node(5922, kAXScrollAreaRole, children: [rail])
            let corner = node(5929, kAXGroupRole)
            b.setAttribute(corner, kAXPositionAttribute, axPoint(1083, 333))
            b.setAttribute(corner, kAXSizeAttribute, axSize(17, 17))
            let workspace = node(5923, kAXScrollAreaRole, children: [content, h, v, corner])
            let split = node(5924, kAXSplitGroupRole, children: [headerArea, workspace])
            for area in [content, workspace, headerArea] {
                let isHeader = CFEqual(area, headerArea)
                b.setAttribute(area, kAXPositionAttribute, axPoint(isHeader ? 0 : 200, 100))
                let width: CGFloat = isHeader ? 200 : (CFEqual(area, content) ? 883 : 900)
                b.setAttribute(area, kAXSizeAttribute, axSize(width, 250))
            }
            let hidden = node(5925, kAXCheckBoxRole)
            b.setAttribute(hidden, kAXDescriptionAttribute, AXLocalePolicy.trackHiddenViewControl.canonical)
            b.setAttribute(hidden, kAXValueAttribute, change == .hidden ? 0 : 1)
            let controls = node(5926, kAXGroupRole, children: [hidden])
            let legend = node(5927, kAXSplitGroupRole, children: [controls])
            let legendSplit = node(5928, kAXSplitGroupRole, children: [split, legend])
            let tracks = node(5937, kAXGroupRole, children: [legendSplit])
            let outer = node(5938, kAXGroupRole, children: [tracks])
            b.setChildren(window, [outer])
            if change == .outerGroup { b.setAttribute(app, kAXFocusedUIElementAttribute, outer) }
            if change == .emptySelection { b.setAttribute(app, kAXFocusedUIElementAttribute, tracks) }

            let select = node(5930, kAXMenuItemRole)
            let once = node(5931, kAXMenuItemRole)
            let repeatMenu = node(5932, kAXMenuItemRole, children: [node(5933, kAXMenuRole, children: [once])])
            let edit = node(5934, kAXMenuBarItemRole, children: [node(5935, kAXMenuRole, children: [select, repeatMenu])])
            b.setAttribute(app, kAXMenuBarAttribute, node(5936, kAXMenuBarRole, children: [edit]))
            b.setAttribute(edit, kAXTitleAttribute, AXLocalePolicy.editMenuBar.canonical)
            b.setAttribute(repeatMenu, kAXTitleAttribute, AXLocalePolicy.editRepeatMenuItem.canonical)
            b.setAttribute(once, kAXTitleAttribute, AXLocalePolicy.editRepeatOnceMenuItem.canonical)
            for e in [select, once, repeatMenu] {
                b.setAttribute(e, kAXIdentifierAttribute, CFEqual(e, select) ? "selectAll:" : "localMenuItemAction:")
                b.setAttribute(e, kAXEnabledAttribute, true)
            }
            for i in 0..<2 {
                let copy = node(5912 + i, kAXLayoutItemRole)
                b.setAttribute(copy, kAXPositionAttribute, axPoint(360 + CGFloat(i) * 60, 108))
                b.setAttribute(copy, kAXSizeAttribute, axSize(60, 24))
                b.setAttribute(copy, kAXHelpAttribute, help)
                b.setAttribute(copy, kAXSelectedAttribute, true)
            }
            let runtime = b.makeLogicRuntime(appElement: app, attributeValueHandler: { item, key in
                if key == kAXEnabledAttribute, CFEqual(item, b.element(5931)) {
                    if change == .changedAtOnce { b.setAttribute(b.element(5911), kAXSelectedAttribute, false) }
                    if change == .staysDisabled { return NSNumber(value: false) }
                    if (change == .staleMenu || change == .lostOnRefresh), b.attributeValue(item, "refreshed") == nil {
                        b.setAttribute(item, "stale", true)
                        return NSNumber(value: false)
                    }
                }
                return nil
            }, setAttributeHandler: nil, performActionHandler: { item, _ in
                let presses = b.attributeValue(item, "attempted") as? Int ?? 0
                b.setAttribute(item, "attempted", presses + 1)
                if CFEqual(item, b.element(5930)) {
                    b.setAttribute(b.element(5910), kAXSelectedAttribute, true)
                    b.setAttribute(b.element(5911), kAXSelectedAttribute, change != .subset)
                    return change != .selectError
                }
                if CFEqual(item, b.element(5931)) {
                    b.setChildren(b.element(5904), [5913, 5911, 5912, 5910].map(b.element))
                    if change == .hiddenAfter { b.setAttribute(b.element(5925), kAXValueAttribute, 0) }
                }
                return true
            })
            let result = await AccessibilityChannel.defaultDuplicateRegions(scope: .allRegions, runtime: runtime) {
                let leaf = b.element(5931)
                guard b.attributeValue(leaf, "stale") != nil else { return }
                b.setAttribute(leaf, "refreshed", true)
                if change == .lostOnRefresh { b.setAttribute(b.element(5911), kAXSelectedAttribute, false) }
            }
            let body = try #require(JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
            let shouldSelect = ![Change.scrollableTimeline, .scrollableTracks, .hidden, .collapsedStack, .otherFocus, .outerGroup].contains(change)
            let shouldRepeat = [Change.none, .emptySelection, .hiddenAfter, .staleMenu].contains(change)
            let selections = b.attributeValue(select, "attempted") as? Int ?? 0
            let repeats = b.attributeValue(once, "attempted") as? Int ?? 0
            #expect(selections == (shouldSelect ? 1 : 0), "\(change) \(result.message)")
            #expect(repeats == (shouldRepeat ? 1 : 0), "\(change) \(result.message)")
            let writeAttempted = try #require(body["write_attempted"] as? Bool)
            let repeatAttempted = try #require(body["repeat_attempted"] as? Bool)
            if shouldSelect { #expect(writeAttempted) } else { #expect(!writeAttempted) }
            if shouldRepeat { #expect(repeatAttempted) } else { #expect(!repeatAttempted) }
            #expect(state(result) == (shouldRepeat && change != .hiddenAfter ? "A" : shouldSelect ? "B" : "C"), "\(change) \(result.message)")
        }
    }

    /// Two Piano regions on one track, both bars 1-1. The second (x 160, width 15) is selected.
    /// The selected key must carry the second's frame, so its copy is expected at x 175.
    @Test func theSelectedSourceIsTheElementThatWasSelected() throws {
        let help = "Region starts at 1 bars and ends at 1 bars, MIDI region."
        let (builder, app, _) = arrange([(325, 20, help, false), (360, 15, help, true)])
        let runtime = builder.makeLogicRuntime(appElement: app, attributeValueResultHandler: nil,
                                               setAttributeHandler: nil, performActionHandler: nil)
        guard case .success(let result) = AccessibilityChannel.enumerateRegionItems(runtime: runtime, requiringCompleteTraversal: true) else {
            Issue.record("enumeration failed"); return
        }
        let indices = try #require(Obs.selectedIndices(in: result, runtime: runtime.ax))
        #expect(indices == [1])
        let observed = Obs(from: result, selectedIndices: indices, runtime: runtime.ax)
        #expect(observed.selected.map(\.x) == [360])
        #expect(observed.selected.map(\.width) == [15])
        let landed = Key(trackIndex: observed.selected[0].trackIndex, startBar: 1, endBar: 1, x: 375, width: 15)
        let pressed = Obs(regions: observed.regions, selected: observed.selected, complete: true)
        let verdict = AccessibilityChannel.duplicateVerdict(scope: .selection, before: pressed, pressedWith: pressed,
            after: Obs(regions: observed.regions + [landed], selected: [], complete: true))
        #expect(state(verdict) == "A")
    }

    /// A layout item with no AXHelp cannot be classified, so it may be a region: a population read
    /// with one is not complete.
    @Test func aLayoutItemWithNoHelpInvalidatesThePopulation() {
        let (builder, app, _) = arrange([(240, 100, "Region starts at 1 bars and ends at 2 bars, MIDI region.", true),
                                         (400, 100, nil, false)])
        let runtime = builder.makeLogicRuntime(appElement: app, attributeValueResultHandler: nil,
                                               setAttributeHandler: nil, performActionHandler: nil)
        guard case .success(let strict) = AccessibilityChannel.enumerateRegionItems(runtime: runtime, requiringCompleteTraversal: true) else {
            Issue.record("enumeration failed"); return
        }
        #expect(strict.layoutItemsWithUnreadableHelp == 1)
        #expect(!strict.coversWholePopulation)
    }

    /// The deadline wins the race while the worker's cancellation flag is still false: the press
    /// claims the deadline effect and loses, so nothing is pressed.
    @Test func aDeadlineThatWonBeforeThePressStopsIt() {
        final class Presses: @unchecked Sendable { var count = 0 }
        let presses = Presses()
        let builder = FakeAXRuntimeBuilder()
        let item = builder.element(6900)
        builder.setAttribute(item, kAXEnabledAttribute as String, true)
        let runtime = builder.makeLogicRuntime(appElement: item, attributeValueResultHandler: nil, setAttributeHandler: nil,
                                               performActionHandler: { _, _ in presses.count += 1; return true })
        let lost = OperationTraceContext(claimDeadlineEffect: { _ in false })
        let pressed = OperationTraceContext.$current.withValue(lost) {
            AccessibilityChannel.pressIfStillAuthorized(item, stage: "edit_duplicate_repeat_once", runtime: runtime.ax).attempted
        }
        #expect(!Task.isCancelled)
        #expect(!pressed)
        #expect(presses.count == 0)
        let won = OperationTraceContext(claimDeadlineEffect: { _ in true })
        #expect(OperationTraceContext.$current.withValue(won) {
            AccessibilityChannel.pressIfStillAuthorized(item, stage: "edit_duplicate_repeat_once", runtime: runtime.ax).attempted
        })
        #expect(presses.count == 1)
    }
}


@Suite("Issue1733 duplicate review witnesses") struct Issue1733DuplicateReviewTests {
    private typealias Obs = AccessibilityChannel.DuplicateObservation
    private typealias Key = AccessibilityChannel.DuplicateRegionKey
    private func state(_ r: ChannelResult) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(r.message.utf8)) as? [String: Any])?["state"] as? String
    }

    /// DUP-MATCH: three narrow regions at 240, 244, 246; repeating the first lands a copy at 242.
    /// Every order of the after read gives the same answer.
    @Test func theMatchDoesNotDependOnReadOrder() {
        let a = Key(trackIndex: 0, startBar: 1, endBar: 1, x: 240, width: 2)
        let b = Key(trackIndex: 0, startBar: 1, endBar: 1, x: 244, width: 2)
        let c = Key(trackIndex: 0, startBar: 1, endBar: 1, x: 246, width: 2)
        let copy = Key(trackIndex: 0, startBar: 1, endBar: 1, x: 242, width: 2)
        let before = Obs(regions: [a, b, c], selected: [a], complete: true)
        for order in [[a, copy, b, c], [a, b, c, copy], [copy, c, b, a], [b, a, c, copy]] {
            let verdict = AccessibilityChannel.duplicateVerdict(scope: .selection, before: before, pressedWith: before,
                after: Obs(regions: order, selected: [], complete: true))
            #expect(state(verdict) == "A", "order \(order.map(\.x))")
        }
    }

    /// DUP-PRESS-STATUS: an AX error after the call was issued is still an attempt, with its status kept.
    @Test func aPressThatReturnsAnErrorIsStillAnAttempt() {
        let builder = FakeAXRuntimeBuilder()
        let item = builder.element(7900)
        builder.setAttribute(item, kAXEnabledAttribute as String, true)
        let runtime = builder.makeLogicRuntime(appElement: item, attributeValueResultHandler: nil, setAttributeHandler: nil,
                                               performActionHandler: { _, _ in false })
        let press = AccessibilityChannel.pressIfStillAuthorized(item, runtime: runtime.ax)
        #expect(press.attempted)
        #expect(press.status != "pressed")
        builder.setAttribute(item, kAXEnabledAttribute as String, false)
        let disabled = AccessibilityChannel.pressIfStillAuthorized(item, runtime: runtime.ax)
        #expect(!disabled.attempted && disabled.status == "disabled")
    }

    /// DUP-ORDER-REFUSAL: the same regions and selection read in another order are the same scene.
    @Test func theSceneDoesNotDependOnReadOrder() {
        let a = Key.bars(0, 1, 2), b = Key.bars(1, 1, 2)
        let first = Obs(regions: [a, b], selected: [a], complete: true)
        #expect(first.sameScene(as: Obs(regions: [b, a], selected: [a], complete: true)))
        #expect(!first.sameScene(as: Obs(regions: [b, a], selected: [b], complete: true)))
        #expect(!first.sameScene(as: Obs(regions: [a, a, b], selected: [a], complete: true)))
    }

    /// DUP-COVERAGE: a copy that lands past the window's visible edge is not observed, so State B.
    @Test func aCopyOutsideTheViewIsNotStateA() {
        let a = Key.bars(0, 1, 2)
        var before = Obs(regions: [a], selected: [a], complete: true)
        before.visibleX = 0...150
        var after = Obs(regions: [a, a.shifted(by: 1)], selected: [], complete: true)
        after.visibleX = 0...150
        #expect(state(AccessibilityChannel.duplicateVerdict(scope: .selection, before: before, pressedWith: before, after: after)) == "B")
        after.visibleX = 0...400
        before.visibleX = 0...400
        #expect(state(AccessibilityChannel.duplicateVerdict(scope: .selection, before: before, pressedWith: before, after: after)) == "A")
    }
}
