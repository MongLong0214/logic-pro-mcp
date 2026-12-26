import CoreMIDI
import Foundation
import Testing
@testable import LogicProMCP

private enum MockPortManagerError: Error {
    case createFailed
}

/// Pack a MIDI 1.0 message into the UMP words CoreMIDI actually delivers.
///
/// Callers of the helper below pass MIDI bytes because that is what they mean — "a note-on". The
/// helper used to copy those bytes straight into the packet's `words` storage, which builds the
/// little-endian MEMORY IMAGE of a word rather than a word: `[0x90, 0x40, 0x7F, 0x00]` in memory is
/// the word `0x007F4090`, whose message type is 0 and whose status is `0x7F`. That is not what
/// CoreMIDI hands a `._1_0` destination, and it is exactly the mistake #736 fixed in production —
/// a fixture built the way the code READ rather than the way CoreMIDI WRITES.
///
/// A MIDI 1.0 channel-voice message is one UMP word:
///     (0x2 << 28) | (group << 24) | (status << 16) | (data1 << 8) | data2
private func umpWords(fromMIDI1 bytes: [UInt8]) -> [UInt32] {
    var words: [UInt32] = []
    var i = 0
    while i < bytes.count {
        let status = bytes[i]
        let dataCount: Int
        switch status & 0xF0 {
        case 0xC0, 0xD0: dataCount = 1
        case 0xF0: dataCount = 0
        default: dataCount = 2
        }
        let d1 = i + 1 < bytes.count ? UInt32(bytes[i + 1]) : 0
        let d2 = i + 2 < bytes.count ? UInt32(bytes[i + 2]) : 0
        words.append((UInt32(0x2) << 28) | (UInt32(status) << 16) | (d1 << 8) | d2)
        i += 1 + dataCount
    }
    return words
}

private func withTestMIDIEventList(
    bytes: [UInt8],
    numPackets: UInt32 = 1,
    wordCountOverride: UInt32? = nil,
    _ body: (UnsafePointer<MIDIEventList>) -> Void
) {
    let packetOffset = MemoryLayout<MIDIEventList>.offset(of: \MIDIEventList.packet) ?? 0
    let packetWordsOffset = MemoryLayout<MIDIEventPacket>.offset(of: \MIDIEventPacket.words) ?? 0
    let wordCount = Int(wordCountOverride ?? UInt32((bytes.count + 3) / 4))
    let paddedByteCount = max(0, wordCount * MemoryLayout<UInt32>.size)
    let packetSize = packetWordsOffset + paddedByteCount
    let bufferSize = packetOffset + Int(numPackets) * packetSize
    let raw = UnsafeMutableRawPointer.allocate(
        byteCount: max(bufferSize, MemoryLayout<MIDIEventList>.size),
        alignment: MemoryLayout<MIDIEventList>.alignment
    )
    raw.initializeMemory(as: UInt8.self, repeating: 0, count: max(bufferSize, MemoryLayout<MIDIEventList>.size))
    defer { raw.deallocate() }

    let list = raw.assumingMemoryBound(to: MIDIEventList.self)
    // CoreMIDI stamps the protocol on the list it delivers, and a zero here is not a protocol any
    // endpoint negotiates. Production ignores the field today, so the fixture still distinguishes
    // the endian bug either way — but a fixture that claims to be "what CoreMIDI delivers" should
    // not be leaving a field at a value CoreMIDI never sends. Noted by review 2026-09-09.
    list.pointee.protocol = ._1_0
    list.pointee.numPackets = numPackets

    if numPackets > 0 {
        // The words CoreMIDI would deliver, in word order — not the caller's bytes laid into memory.
        var words = umpWords(fromMIDI1: bytes)
        while words.count < wordCount { words.append(0) }
        var padded = [UInt8]()
        for word in words.prefix(max(wordCount, 1)) {
            padded.append(contentsOf: withUnsafeBytes(of: word.littleEndian) { Array($0) })
        }
        if padded.count < paddedByteCount {
            padded.append(contentsOf: repeatElement(0, count: paddedByteCount - padded.count))
        }
        for packetIndex in 0..<Int(numPackets) {
            let packetBase = raw.advanced(by: packetOffset + packetIndex * packetSize)
            let packet = packetBase.assumingMemoryBound(to: MIDIEventPacket.self)
            packet.pointee.wordCount = UInt32(wordCount)
            padded.withUnsafeBytes { source in
                packetBase.advanced(by: packetWordsOffset).copyMemory(
                    from: source.baseAddress!,
                    byteCount: paddedByteCount
                )
            }
        }
    }

    body(UnsafePointer(list))
}

private actor MockServerPortManager: VirtualPortManaging {
    var sendOnlyNames: [String] = []
    var bidirectionalNames: [String] = []
    var sendOnlyError: MockPortManagerError?
    var bidirectionalError: MockPortManagerError?
    var receiveHandlerInstalled = false
    var bidirectionalHandler: (@Sendable (UnsafePointer<MIDIEventList>, UnsafeMutableRawPointer?) -> Void)?

    func setSendOnlyError(_ error: MockPortManagerError?) {
        sendOnlyError = error
    }

    func setBidirectionalError(_ error: MockPortManagerError?) {
        bidirectionalError = error
    }

    func createSendOnlyPort(name: String) throws -> MIDIPortManager.MIDIPortPair {
        sendOnlyNames.append(name)
        if let sendOnlyError {
            throw sendOnlyError
        }
        return .init(name: name, source: 101, destination: nil)
    }

    func createBidirectionalPort(
        name: String,
        onReceive: @escaping @Sendable (UnsafePointer<MIDIEventList>, UnsafeMutableRawPointer?) -> Void
    ) throws -> MIDIPortManager.MIDIPortPair {
        bidirectionalNames.append(name)
        receiveHandlerInstalled = true
        bidirectionalHandler = onReceive
        if let bidirectionalError {
            throw bidirectionalError
        }
        return .init(name: name, source: 201, destination: 202)
    }

    func emitBidirectionalBytes(
        _ bytes: [UInt8],
        numPackets: UInt32 = 1,
        wordCountOverride: UInt32? = nil
    ) {
        guard let bidirectionalHandler else { return }
        withTestMIDIEventList(bytes: bytes, numPackets: numPackets, wordCountOverride: wordCountOverride) { list in
            bidirectionalHandler(list, nil)
        }
    }
}

private final class PacketSinkRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var packets: [(MIDIEndpointRef, [UInt8])] = []

    func record(endpoint: MIDIEndpointRef, bytes: [UInt8]) {
        lock.lock()
        defer { lock.unlock() }
        packets.append((endpoint, bytes))
    }

    func snapshot() -> [(MIDIEndpointRef, [UInt8])] {
        lock.lock()
        defer { lock.unlock() }
        return packets
    }
}

private final class IngressDropRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var drops: [UInt64] = []

    func record(_ count: UInt64) {
        lock.lock()
        drops.append(count)
        lock.unlock()
    }

    func snapshot() -> [UInt64] {
        lock.lock()
        defer { lock.unlock() }
        return drops
    }
}

private actor FeedbackEventRecorder {
    var events: [String] = []

    func record(_ event: MIDIFeedback.Event) {
        switch event {
        case .noteOn(let channel, let note, let velocity):
            events.append("noteOn:\(channel):\(note):\(velocity)")
        case .noteOff(let channel, let note, let velocity):
            events.append("noteOff:\(channel):\(note):\(velocity)")
        case .controlChange(let channel, let controller, let value):
            events.append("cc:\(channel):\(controller):\(value)")
        case .sysEx(let bytes):
            events.append("sysex:\(bytes.map { String(format: "%02X", $0) }.joined(separator: "-"))")
        default:
            events.append("other")
        }
    }

    func snapshot() -> [String] {
        events
    }
}

private func waitForFeedbackEvents(
    _ recorder: FeedbackEventRecorder,
    expectedCount: Int,
    timeoutNanoseconds: UInt64 = 50_000_000
) async -> [String] {
    let intervalNanoseconds: UInt64 = 1_000_000
    var waitedNanoseconds: UInt64 = 0

    while waitedNanoseconds < timeoutNanoseconds {
        let events = await recorder.snapshot()
        if events.count >= expectedCount {
            return events
        }
        try? await Task.sleep(nanoseconds: intervalNanoseconds)
        waitedNanoseconds += intervalNanoseconds
    }

    return await recorder.snapshot()
}

@Test func testProductionKeyCmdTransportReadinessStartsUnavailable() async {
    let transport = ProductionKeyCmdTransport(portManager: MockServerPortManager())

    let readiness = await transport.readiness()

    #expect(!readiness.available)
    #expect(readiness.detail.contains("has not been prepared"))
}

@Test func testProductionKeyCmdTransportPrepareAndStopUpdateReadiness() async throws {
    let manager = MockServerPortManager()
    let transport = ProductionKeyCmdTransport(portManager: manager, portName: "KeyCmd-Test")

    try await transport.prepare()
    let ready = await transport.readiness()
    await transport.stop()
    let stopped = await transport.readiness()

    #expect(ready.available)
    #expect(ready.detail.contains("KeyCmd-Test"))
    #expect(!stopped.available)
    #expect(stopped.detail.contains("has not been prepared"))
    let names = await manager.sendOnlyNames
    #expect(names == ["KeyCmd-Test"])
}

@Test func testProductionKeyCmdTransportPrepareIsIdempotent() async throws {
    let manager = MockServerPortManager()
    let transport = ProductionKeyCmdTransport(portManager: manager, portName: "Idempotent-Port")

    try await transport.prepare()
    try await transport.prepare()

    let names = await manager.sendOnlyNames
    #expect(names == ["Idempotent-Port"])
}

@Test(arguments: [true, false])
func midiSetupRechecksArmedRowAfterAuthorization(changeSelection: Bool) async throws {
    let recorder = PacketSinkRecorder()
    let transport = ProductionKeyCmdTransport(
        portManager: MockServerPortManager(),
        packetSink: { endpoint, bytes in
            recorder.record(endpoint: endpoint, bytes: bytes)
            return noErr
        }
    )
    let channel = MIDIKeyCommandsChannel(transport: transport)
    try await channel.start()
    let fixture = MIDILearnFixture()
    let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)
    let outcome = await fixture.run(
        entry, channel: channel, changeSelectionDuringAuthorization: changeSelection
    )
    let packets = recorder.snapshot()
    if changeSelection {
        #expect(packets.isEmpty)
        // Disarm no longer needs our row selected (Logic deselects it on arm), so the refused
        // send is followed by the cleanup press.
        #expect(fixture.presses == 2)
        #expect(outcome == .failed(stage: "learn_send", cleanupConfirmed: false, writeAttempted: true))
    } else {
        #expect(packets.count == 1)
        #expect(packets.first?.1 == [0xBF, 98, 127])
        guard case .learnedAndObserved = outcome else {
            Issue.record("Expected an observed Learn assignment")
            return
        }
    }
}

@Test func testProductionKeyCmdTransportSendPreparesPortAndEmitsBytes() async throws {
    let manager = MockServerPortManager()
    let recorder = PacketSinkRecorder()
    let transport = ProductionKeyCmdTransport(
        portManager: manager,
        portName: "Send-Test",
        packetSink: { endpoint, bytes in
            recorder.record(endpoint: endpoint, bytes: bytes)
            return noErr
        }
    )

    try await transport.send([0x90, 0x3C, 0x64])

    let names = await manager.sendOnlyNames
    let packets = recorder.snapshot()
    #expect(names == ["Send-Test"])
    #expect(packets.count == 1)
    #expect(packets.first?.0 == 101)
    #expect(packets.first?.1 == [0x90, 0x3C, 0x64])
}

@Test(coreMIDIUnavailableInSandbox)
func testProductionKeyCmdTransportDefaultPacketSinkSmoke() async throws {
    let manager = MIDIPortManager()
    let transport = ProductionKeyCmdTransport(
        portManager: manager,
        portName: "LogicProMCP-KeyCmd-Smoke-\(UUID().uuidString)"
    )

    // The THIRD instance of the same defect, found by the ship gate after the
    // other two were fixed: a hardcoded -50 excuses exactly one environmental
    // status, so every other CoreMIDI refusal reads as a product failure. This
    // host returns -2 while MIDIServer is between launches.
    //
    // Same treatment as the other production smoke tests: probe BEFORE the
    // product path and again after a failure, and excuse only a refusal that
    // predated the product's own start. A refusal that appears only afterwards
    // may have been caused by the product and is never excused.
    let preflightProbe = coreMIDIRefusesAClientRightNow()
    do {
        try await manager.start()
    } catch let error as MIDIPortError {
        guard case .clientCreationFailed(let startStatus) = error else { throw error }
        let postFailureProbe = coreMIDIRefusesAClientRightNow()
        guard coreMIDIRefusalPredatedProductStart(before: preflightProbe, after: postFailureProbe),
              let preflight = preflightProbe, let postFailure = postFailureProbe else {
            throw error
        }
        reportCoreMIDIUnavailable(
            "testProductionKeyCmdTransportDefaultPacketSinkSmoke",
            startStatus: startStatus,
            preflightProbeStatus: preflight,
            postFailureProbeStatus: postFailure
        )
        return
    }
    try await transport.send([0x90, 0x3C, 0x64])

    let readiness = await transport.readiness()
    #expect(readiness.available)

    await transport.stop()
    await manager.stop()
}

@Test func testProductionKeyCmdTransportReadinessReflectsStartupFailure() async {
    let manager = MockServerPortManager()
    await manager.setSendOnlyError(.createFailed)
    let transport = ProductionKeyCmdTransport(portManager: manager, portName: "Broken-Port")

    await #expect(throws: MockPortManagerError.createFailed) {
        try await transport.prepare()
    }

    let readiness = await transport.readiness()
    #expect(!readiness.available)
    #expect(readiness.detail.contains("Broken-Port"))
}

@Test func testProductionKeyCmdTransportStopClearsStartupFailureState() async {
    let manager = MockServerPortManager()
    await manager.setSendOnlyError(.createFailed)
    let transport = ProductionKeyCmdTransport(portManager: manager, portName: "Recoverable-Port")

    await #expect(throws: MockPortManagerError.createFailed) {
        try await transport.prepare()
    }
    await transport.stop()

    let readiness = await transport.readiness()
    #expect(!readiness.available)
    #expect(readiness.detail.contains("has not been prepared"))
}

@Test func testProductionMCUTransportSendBeforeStartIsNoOp() async {
    let recorder = PacketSinkRecorder()
    let transport = ProductionMCUTransport(
        portManager: MockServerPortManager(),
        packetSink: { endpoint, bytes in
            recorder.record(endpoint: endpoint, bytes: bytes)
            return noErr
        }
    )

    await transport.send([0x01, 0x02, 0x03])

    let packets = recorder.snapshot()
    #expect(packets.isEmpty)
}

@Test func testProductionMCUTransportStartCreatesBidirectionalPort() async throws {
    let manager = MockServerPortManager()
    let transport = ProductionMCUTransport(portManager: manager)

    try await transport.start { _ in }

    let names = await manager.bidirectionalNames
    let handlerInstalled = await manager.receiveHandlerInstalled
    #expect(names == ["LogicProMCP-MCU-Internal"])
    #expect(handlerInstalled)
}

@Test func testProductionMCUTransportReceiveParsesFeedbackEvents() async throws {
    let manager = MockServerPortManager()
    let recorder = FeedbackEventRecorder()
    let transport = ProductionMCUTransport(portManager: manager)

    try await transport.start { event in
        Task { await recorder.record(event) }
    }
    await manager.emitBidirectionalBytes([0x90, 0x40, 0x7F])

    let events = await waitForFeedbackEvents(recorder, expectedCount: 1)
    #expect(events == ["noteOn:0:64:127"])
}

@Test func testProductionMCUTransportReceiveIgnoresEmptyPacketLists() async throws {
    let manager = MockServerPortManager()
    let recorder = FeedbackEventRecorder()
    let transport = ProductionMCUTransport(portManager: manager)

    try await transport.start { event in
        Task { await recorder.record(event) }
    }
    await manager.emitBidirectionalBytes([], numPackets: 0)
    await Task.yield()

    let events = await recorder.snapshot()
    #expect(events.isEmpty)
}

@Test func testProductionMCUTransportRejectsOversizedWordCountWithoutTraversal() async throws {
    let manager = MockServerPortManager()
    let drops = IngressDropRecorder()
    let transport = ProductionMCUTransport(portManager: manager)

    try await transport.start(
        onReceive: { _ in Issue.record("oversized packet must not be parsed") },
        onIngressDrop: { count in drops.record(count) }
    )
    // `MIDIEventPacketNext` uses the declared word count to advance its raw
    // pointer. The production callback must reject this structure before it
    // traverses it, then report the drop to MCU health.
    await manager.emitBidirectionalBytes([0x90, 0x40, 0x7F], wordCountOverride: 65)

    #expect(drops.snapshot() == [1])
}

@Test func testProductionMCUTransportBoundsLargeValidPacketListWithoutFailingIngress() async throws {
    let manager = MockServerPortManager()
    let events = FeedbackEventRecorder()
    let malformedDrops = IngressDropRecorder()
    let workBudgetDrops = IngressDropRecorder()
    let transport = ProductionMCUTransport(portManager: manager)

    try await transport.start(
        onReceive: { event in Task { await events.record(event) } },
        onIngressDrop: { count in malformedDrops.record(count) },
        onCallbackWorkBudgetDrop: { count in workBudgetDrops.record(count) }
    )
    // This allocates and initializes every declared packet. It is a valid list
    // of 65 one-word note-ons, not the prior one-packet buffer with a forged
    // count. The callback may process only 64, but it must keep the ingress
    // alive and report exactly the one event it did not process.
    await manager.emitBidirectionalBytes([0x90, 0x40, 0x7F], numPackets: 65)

    let observed = await waitForFeedbackEvents(events, expectedCount: 64)
    #expect(observed.count == 64)
    #expect(malformedDrops.snapshot().isEmpty)
    #expect(workBudgetDrops.snapshot() == [1])
}

@Test func testProductionMCUTransportSendUsesPacketSinkAfterStart() async throws {
    let manager = MockServerPortManager()
    let recorder = PacketSinkRecorder()
    let transport = ProductionMCUTransport(
        portManager: manager,
        packetSink: { endpoint, bytes in
            recorder.record(endpoint: endpoint, bytes: bytes)
            return noErr
        }
    )

    try await transport.start { _ in }
    await transport.send([0x7F, 0x01])

    let packets = recorder.snapshot()
    #expect(packets.count == 1)
    #expect(packets.first?.0 == 201)
    #expect(packets.first?.1 == [0x7F, 0x01])
}

@Test func testProductionMCUTransportStopClearsPortAndDropsSubsequentSends() async throws {
    let manager = MockServerPortManager()
    let recorder = PacketSinkRecorder()
    let transport = ProductionMCUTransport(
        portManager: manager,
        packetSink: { endpoint, bytes in
            recorder.record(endpoint: endpoint, bytes: bytes)
            return noErr
        }
    )

    try await transport.start { _ in }
    await transport.stop()
    await transport.send([0x11, 0x22, 0x33])
    await Task.yield()

    let packets = recorder.snapshot()
    #expect(packets.isEmpty)
}

@Test func testProductionMCUTransportStartSurfacesPortCreationFailure() async {
    let manager = MockServerPortManager()
    await manager.setBidirectionalError(.createFailed)
    let transport = ProductionMCUTransport(portManager: manager)

    await #expect(throws: MockPortManagerError.createFailed) {
        try await transport.start { _ in }
    }
}

@Test func testLogicProServerStartupErrorDescriptionSortsFailures() {
    let error = LogicProServer.StartupError.channelStartupFailed([
        .midiKeyCommands: "preset missing",
        .appleScript: "permission denied",
        .mcu: "handshake failed",
    ])

    let description = String(describing: error)

    #expect(description == "Channel startup failed — AppleScript: permission denied; MCU: handshake failed; MIDIKeyCommands: preset missing")
}

@Test func testServerCatalogSnapshotIncludesCommercialSurface() {
    let snapshot = ServerCatalog.snapshot(channelIDs: [.mcu, .midiKeyCommands, .scripter, .coreMIDI])

    #expect(snapshot.channelIDs == [.mcu, .midiKeyCommands, .scripter, .coreMIDI])
    #expect(snapshot.toolNames == [
        "logic_transport",
        "logic_tracks",
        "logic_mixer",
        "logic_midi",
        "logic_edit",
        "logic_navigate",
        "logic_project",
        "logic_audio",
        "logic_system",
        "logic_plugins",
    ])
    let expectedResources: Set<String> = [
        "logic://system/health",
        "logic://transport/state",
        "logic://tracks",
        "logic://mixer",
        "logic://markers",
        "logic://project/info",
        "logic://project/audit",
        "logic://project/cleanup-plan",
        "logic://midi/ports",
        "logic://mcu/state",
        "logic://library/inventory",
        "logic://stock-plugins",
        "logic://stock-plugins/census",
        "logic://stock-plugins/capabilities",
        "logic://stock-instruments",
        "logic://session-players",
        "logic://workflow-skills",
        "logic://workflow-skills/schema",
    ]
    #expect(expectedResources.isSubset(of: Set(snapshot.resourceURIs)))
    let expectedTemplates: Set<String> = [
        "logic://tracks/{index}",
        "logic://tracks/{index}/regions",
        "logic://mixer/{strip}",
        "logic://stock-plugins/{id}",
        "logic://stock-plugins/search?query={query}",
        "logic://stock-instruments/{id}",
        "logic://stock-instruments/search?query={query}",
        "logic://session-players/{id}",
        "logic://workflow-plans/session?prompt={prompt}",

        "logic://workflow-skills/{id}",
        "logic://workflow-skills/search?query={query}",
        "logic://system/operations",
    ]
    #expect(expectedTemplates.isSubset(of: Set(snapshot.templateURIs)))
    #expect(snapshot.startupBanner == "Starting logic-pro-mcp v3.23.0 — 10 tools, \(snapshot.resourceURIs.count) resources, 4 channels")
}

@Test func testServerCatalogStartupBannerUsesProvidedChannelCount() {
    let banner = ServerCatalog.startupBanner(channelCount: 7)
    #expect(banner == "Starting logic-pro-mcp v3.23.0 — 10 tools, \(ResourceProvider.resources.count) resources, 7 channels")
}

@Test func testLogicProServerCompositionSnapshotMatchesExpectedOrder() async {
    let server = LogicProServer(pollerRuntime: .fastTest)

    let snapshot = await server.compositionSnapshot()

    #expect(snapshot.channelIDs == [
        .mcu,
        .midiKeyCommands,
        .scripter,
        .osc,
        .coreMIDI,
        .accessibility,
        .cgEvent,
        .appleScript,
    ])
    #expect(snapshot.toolNames.count == 10)
    #expect(snapshot.resourceURIs.contains("logic://system/health"))
    #expect(snapshot.startupBanner == "Starting logic-pro-mcp v3.23.0 — 10 tools, \(ResourceProvider.resources.count) resources, 8 channels")
}
