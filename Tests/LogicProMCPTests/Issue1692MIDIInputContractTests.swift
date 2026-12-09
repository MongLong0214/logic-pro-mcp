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
    private static let r0 = Key(trackIndex: 0, startBar: 1, endBar: 5)
    private static let r1 = Key(trackIndex: 1, startBar: 3, endBar: 7)
    private static let r2 = Key(trackIndex: 2, startBar: 9, endBar: 13)

    private func state(_ r: ChannelResult) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(r.message.utf8)) as? [String: Any])?["state"] as? String
    }

    @Test func duplicateIsStateAOnlyWhenEachSourceTrackGainsItsCopies() {
        let before = Obs(regions: [Self.r0, Self.r1, Self.r2], selected: [Self.r0], complete: true)
        let copy0 = Key(trackIndex: 0, startBar: 5, endBar: 9)
        let ok = AccessibilityChannel.duplicateVerdict(scope: .selection, before: before, pressedWith: before,
                                                       after: Obs(regions: before.regions + [copy0], selected: [], complete: true))
        #expect(state(ok) == "A")
        let short = AccessibilityChannel.duplicateVerdict(scope: .selection, before: before, pressedWith: before,
                                                          after: Obs(regions: before.regions, selected: [], complete: true))
        #expect(short.message.contains("readback_mismatch"))
        let all = Obs(regions: before.regions, selected: before.regions, complete: true)
        let copies = [copy0, Key(trackIndex: 1, startBar: 7, endBar: 11), Key(trackIndex: 2, startBar: 13, endBar: 17)]
        let allOK = AccessibilityChannel.duplicateVerdict(scope: .allRegions, before: before, pressedWith: all,
                                                          after: Obs(regions: before.regions + copies, selected: [], complete: true))
        #expect(state(allOK) == "A")
        let partial = AccessibilityChannel.duplicateVerdict(scope: .allRegions, before: before, pressedWith: all,
                                                            after: Obs(regions: before.regions + copies, selected: [], complete: false))
        #expect(partial.message.contains("readback_unavailable"))
    }

    /// The count grows by one, but on track 2 while the selected region is on track 0.
    @Test func aCopyOnTheWrongTrackIsNotADuplicate() {
        let before = Obs(regions: [Self.r0, Self.r2], selected: [Self.r0], complete: true)
        let wrong = AccessibilityChannel.duplicateVerdict(
            scope: .selection, before: before, pressedWith: before,
            after: Obs(regions: before.regions + [Key(trackIndex: 2, startBar: 13, endBar: 17)], selected: [], complete: true))
        #expect(state(wrong) == "B")
        #expect(wrong.message.contains("copies_not_on_the_source_tracks"))
        // A source region that vanished while its track grew is not a duplicate either.
        let moved = AccessibilityChannel.duplicateVerdict(
            scope: .selection, before: before, pressedWith: before,
            after: Obs(regions: [Self.r2, Key(trackIndex: 0, startBar: 5, endBar: 9), Key(trackIndex: 0, startBar: 9, endBar: 13)], selected: [], complete: true))
        #expect(moved.message.contains("source_region_missing_after_repeat"))
    }

    @Test func allRegionsRefusesAVisibleSubsetBeforeAnyPress() {
        let partial = Obs(regions: [Self.r0, Self.r1], selected: [Self.r0, Self.r1], complete: false)
        #expect(AccessibilityChannel.allRegionsGateFailure(before: partial, afterSelectAll: nil) == "coverage_incomplete_before_select_all")
        let whole = Obs(regions: [Self.r0, Self.r1, Self.r2], selected: [], complete: true)
        #expect(AccessibilityChannel.allRegionsGateFailure(before: whole, afterSelectAll: nil) == nil)
        #expect(AccessibilityChannel.allRegionsGateFailure(before: whole, afterSelectAll: Obs(regions: whole.regions, selected: [Self.r0, Self.r1], complete: true)) == "select_all_left_regions_unselected")
        #expect(AccessibilityChannel.allRegionsGateFailure(before: whole, afterSelectAll: Obs(regions: [Self.r0, Self.r1], selected: [Self.r0, Self.r1], complete: false)) == "coverage_incomplete_after_select_all")
        #expect(AccessibilityChannel.allRegionsGateFailure(before: whole, afterSelectAll: Obs(regions: whole.regions, selected: whole.regions, complete: true)) == nil)
    }

    /// Adapter level: two regions in view, one selected, the second's AXHelp read fails. The
    /// enumeration drops it, so the read is not a full population and all_regions refuses before
    /// pressing anything, though the visible read alone says "1 selected of 1".
    @Test func aRegionWithUnreadableHelpBlocksAllRegions() throws {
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
        let selection = try #require(AccessibilityChannel.selectedRegionObservation(from: result, runtime: runtime.ax))
        let observed = Obs(from: result, selected: selection.selected)
        #expect(observed.selectedCount == 1 && observed.regionCount == 1)
        #expect(!observed.complete)
        #expect(AccessibilityChannel.allRegionsGateFailure(before: observed, afterSelectAll: nil) == "coverage_incomplete_before_select_all")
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
        let mcu = MockChannel(id: .mcu)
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
    // Logic 13.0 (7801), ko, 2026-12-08: 255 Latin stored whole; 255 Hangul cut to 170 (510 bytes).
    @Test func renameAcceptsWhatLogicStoresAndRefusesWhatItWouldCut() {
        #expect(TrackDispatcher.renameNameFailure(String(repeating: "d", count: 255)) == nil)
        #expect(TrackDispatcher.renameNameFailure(String(repeating: "가", count: 170)) == nil)
        #expect(TrackDispatcher.renameNameFailure(String(repeating: "e", count: 256)) != nil)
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
    @Test func a511ByteMixedNameIsRefusedBeforeAnyWrite() async {
        let router = ChannelRouter()
        let ax = MockChannel(id: .accessibility)
        await router.register(ax)
        let name = String(repeating: "가", count: 170) + "a"   // 171 characters, 511 UTF-8 bytes
        #expect(name.utf8.count == 511)
        let result = await TrackDispatcher.handle(command: "rename", params: ["index": .int(0), "name": .string(name)],
                                                  router: router, cache: StateCache())
        #expect(isErr(result))
        #expect(text(result).contains("510 UTF-8 bytes"))
        #expect(await ax.executedOps.isEmpty)
    }
}
