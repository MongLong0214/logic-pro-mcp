@preconcurrency import ApplicationServices
import Foundation
import Testing
import MCP
@testable import LogicProMCP

// v3.1.2 P0-2 regression — record_sequence used to verify track creation by
// polling `cache.getTracks().count` for 2s. The StatePoller runs every 3s
// (ServerConfig.statePollingIntervalNs), so the cache literally could not
// reflect the new track inside the verification window — every successful
// import false-failed on the first call (witnessed live 3×).
//
// The fix moves verification to a direct AX read (`allTrackHeaders().count`),
// removing the cache from the verification critical path entirely. These
// tests cover the dispatcher's new error-message wording (so the cache-poll
// path can never silently regress back) and verify the cache contents do not
// influence the verification outcome.

private actor RecordingMockChannel: Channel {
    nonisolated let id: ChannelID
    var importCalls: Int = 0
    let importResult: ChannelResult
    let onImport: (@Sendable (String) async -> Void)?
    let gotoRuntime: AXLogicProElements.Runtime?
    let dialogOutput: String?
    let gotoResult: ChannelResult?
    var transportReadbacks: [ChannelResult]
    var trackSelectResults: [ChannelResult]
    let moveResult: ChannelResult
    var moveParams: [String: String]?
    var operations: [String] = []
    var rawGotoResult: ChannelResult?

    init(id: ChannelID, importResult: ChannelResult,
         onImport: (@Sendable (String) async -> Void)? = nil,
         gotoRuntime: AXLogicProElements.Runtime? = nil, dialogOutput: String? = nil,
         gotoResult: ChannelResult? = nil,
         transportReadbacks: [ChannelResult] = [],
         trackSelectResults: [ChannelResult] = [.success(HonestContract.encodeStateA())],
         moveResult: ChannelResult = .success(HonestContract.encodeStateA())) {
        self.moveResult = moveResult
        self.id = id
        self.importResult = importResult
        self.onImport = onImport
        self.gotoRuntime = gotoRuntime
        self.dialogOutput = dialogOutput
        self.gotoResult = gotoResult
        self.transportReadbacks = transportReadbacks
        self.trackSelectResults = trackSelectResults
    }

    func start() async throws {}
    func stop() async {}

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        operations.append(operation)
        if operation == "transport.get_state", !transportReadbacks.isEmpty {
            return transportReadbacks.count > 1 ? transportReadbacks.removeFirst() : transportReadbacks[0]
        }
        if operation == "transport.goto_position", let gotoResult {
            rawGotoResult = gotoResult
            return gotoResult
        }
        if operation == "transport.goto_position", let gotoRuntime, let dialogOutput {
            let result = await AccessibilityChannel.gotoPositionViaBarSlider(
                params: params, runtime: gotoRuntime, isFrontmost: { true },
                activateLogic: { false }, sleepMicros: { _ in },
                executeDialogScript: { _ in .success(dialogOutput) },
                reconcileAfterDialogExecutionFailure: { false }, createDialogIssuanceLedger: { nil })
            rawGotoResult = result
            return result
        }
        if operation == "track.select" {
            return trackSelectResults.count > 1
                ? trackSelectResults.removeFirst()
                : trackSelectResults[0]
        }
        if operation == "edit.move_to_focused_track" {
            moveParams = params
            return moveResult
        }
        if operation == "midi.import_file" {
            importCalls += 1
            await onImport?(params["path"] ?? "")
            return importResult
        }
        if operation == "track.rename" || operation == "track.delete" { return .success(HonestContract.encodeStateA()) }
        // transport.goto_position is a precondition; succeed silently.
        return .success("ok")
    }

    func healthCheck() async -> ChannelHealth { .healthy(detail: "mock") }
}

private func recordSequencePosition(
    _ value: String?, components: [TransportPositionComponent] = TransportPositionComponent.allCases
) throws -> ChannelResult {
    var state = TransportState()
    if let value {
        state.position = value
        state.positionReadback = TransportPositionReadback(value: value, observedComponents: components)
    }
    state.lastUpdated = Date(timeIntervalSince1970: 0)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return .success(String(decoding: try encoder.encode(state), as: UTF8.self))
}

@Test func testRecordSequenceRejectsActualUnsafeGotoBeforeImport() async throws {
    let builder = FakeAXRuntimeBuilder()
    let runtime = AXLogicProElements.Runtime(
        logicProPID: { 4242 }, ax: builder.makeAXRuntime(),
        executeAppleScript: { _ in Issue.record("native script must not run"); return .error("inert") },
        onScreenWindowList: { nil },
        postPopupMenuEscape: { Issue.record("native escape must not run") })
    let channel = RecordingMockChannel(
        id: .accessibility, importResult: .error("bounded unexpected import"),
        gotoRuntime: runtime,
        dialogOutput: #"{"result":"DIALOG_SUBMISSION_ISSUED: Return may have been sent (AX error)"}"#,
        transportReadbacks: [try recordSequencePosition("2.1.1.1"), try recordSequencePosition("1.1.1.1")])
    let router = ChannelRouter()
    await router.register(channel)
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: ["notes": minimalNoteSpec()], router: router, cache: cache,
        trackHeaderCount: { Issue.record("unverified position must not discover import tracks"); return 0 },
        trackNameAt: { _ in Issue.record("unverified position must not read track names"); return nil },
        readRegions: { Issue.record("unverified position must not read import regions"); return .success([]) },
        settleReadback: { Issue.record("unverified position must not settle import") })
    let raw = try #require(await channel.rawGotoResult)
    #expect(raw.isSuccess)
    let rawObject = try #require(sharedJSONObject(raw.message))
    #expect(rawObject["state"] as? String == "B")
    #expect(try #require(rawObject["fallback_unsafe"] as? Bool))
    #expect(!(try #require(rawObject["safe_to_retry"] as? Bool)))
    #expect(await channel.importCalls == 0)
    #expect(!(await channel.operations).contains("midi.import_file"))
    #expect(try #require(result.isError))
    let text = sharedToolText(result)
    let prefix = "record_sequence failed to reset playhead to bar 1 (required for accurate import): "
    #expect(text.hasPrefix(prefix))
    let diagnostic = try #require(sharedJSONObject(String(text.dropFirst(prefix.count))))
    #expect(diagnostic["reason"] as? String == "readback_unavailable")
    #expect(diagnostic["dialog_input_target"] as? String == "unknown")
    #expect(try #require(diagnostic["fallback_unsafe"] as? Bool))
    #expect(builder.setCalls.isEmpty)
    #expect(builder.actionCalls.isEmpty)
}

@Test(arguments: ["dialog_ok", "route_state_a", "already_at_target"])
func testRecordSequenceVerifiesPositionBeforeImport(_ mode: String) async throws {
    let builder = FakeAXRuntimeBuilder()
    let runtime = AXLogicProElements.Runtime(
        logicProPID: { 4242 }, ax: builder.makeAXRuntime(),
        executeAppleScript: { _ in Issue.record("native script prohibited"); return .error("inert") },
        onScreenWindowList: { nil }, postPopupMenuEscape: { Issue.record("native escape prohibited") })
    let channel = RecordingMockChannel(
        id: .accessibility, importResult: .success("imported"),
        gotoRuntime: runtime, dialogOutput: #"{"result":"OK"}"#,
        gotoResult: mode == "route_state_a" ? .success(HonestContract.encodeStateA()) : nil,
        transportReadbacks: [try recordSequencePosition(mode == "already_at_target" ? "1.1.1.1" : "2.1.1.1"),
                             try recordSequencePosition("1.1.1.1")])
    let router = ChannelRouter()
    await router.register(channel)
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let counts = SequentialIntBox([1, 2])
    let regions = SequentialRegionReadBox([
        .success([]), .success([makeRegion(trackIndex: 1, startBar: 1, endBar: 2)])])
    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: ["notes": minimalNoteSpec()], router: router, cache: cache,
        trackHeaderCount: { counts.next() }, trackNameAt: { $0 == 1 ? "Imported Piano" : nil },
        readRegions: { regions.next() }, settleReadback: {})
    #expect(!(try #require(result.isError)))
    let object = recordSequenceJSONObject(result)
    #expect(try #require(object["verified"] as? Bool))
    #expect(object["target_track_index"] as? Int == 1)
    #expect(object["sequence_ref"] == nil)
    #expect(object["sequence_ref_unavailable"] as? String == "pre_write_identity_or_inventory_unavailable")
    #expect(await channel.importCalls == 1)
    if mode == "already_at_target" {
        #expect(await channel.operations == ["transport.get_state", "midi.import_file"])
        #expect(await channel.rawGotoResult == nil)
    } else {
        #expect(await channel.operations == ["transport.get_state", "transport.goto_position", "transport.get_state", "midi.import_file"])
        let raw = try #require(await channel.rawGotoResult)
        #expect(sharedJSONObject(raw.message)?["state"] as? String == (mode == "dialog_ok" ? "B" : "A"))
    }
    #expect(builder.setCalls.isEmpty)
    #expect(builder.actionCalls.isEmpty)
}

#if FAULT_TEST_SEAM
@Test func testRecordSequenceCannotCommitAnAlreadyObservedImport() async throws {
    let fixture = try EventListReadbackCollectorTests.recordingImportFixture()
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let project = ProjectInfo(name: "Fixture", filePath: "/Fixture.logicx")
    let control = StateCache()
    await control.updateProject(project)
    let identity = try #require(await control.currentProjectIdentity())
    let before = try #require(SelectedMIDIRegion.recordingBaseline(identity, runtime: fixture.runtime))
    let events = [SMFWriter.NoteEvent(pitch: 60, offsetTicks: 0, durationTicks: 480, velocity: 100, channel: 0)]
    let early = try RecordedMIDIIntent.fixture(events, before: before)
    let channel = RecordingMockChannel(id: .accessibility, importResult: .success("imported"),
        onImport: { path in
            let bytes = try? Data(contentsOf: URL(fileURLWithPath: path))
            #expect(bytes == early.artifact)
            fixture.publish()
            // The dispatcher could learn this identity only after the write.
            await cache.updateProject(project)
        }, transportReadbacks: [try recordSequencePosition("1.1.1.1")])
    let router = ChannelRouter()
    await router.register(channel)
    let region = makeRegion(name: "Region 1", trackIndex: 0, startBar: 1, endBar: 2)
    let regions = SequentialRegionReadBox([.success([]), .success([region])])
    let counts = SequentialIntBox([0, 1])
    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: ["notes": minimalNoteSpec(), "tempo": .int(120)], router: router, cache: cache,
        trackHeaderCount: { counts.next() }, trackNameAt: { _ in "Piano" },
        readRegions: { regions.next() }, settleReadback: {})
    let body = recordSequenceJSONObject(result)
    #expect(await channel.importCalls == 1)
    #expect(try #require(body["verified"] as? Bool))
    #expect(body["sequence_ref"] == nil)
    #expect(body["sequence_ref_unavailable"] as? String == "pre_write_identity_or_inventory_unavailable")

    // Both intents carry the same actual SMF and digest. Only the pre-import
    // inventory can prove the new physical event owner to the production registry.
    let observed = try await SelectedMIDIRegion.readCurrent(cache: cache, runtime: fixture.runtime)
    let ref = try #require(observed.binding?.boundRegion.targetRef.rawValue)
    let current = try #require(await cache.currentProjectIdentity())
    try #require(current == identity)
    let after = try #require(SelectedMIDIRegion.recordingBaseline(current, runtime: fixture.runtime))
    let late = try RecordedMIDIIntent.fixture(events, before: after)
    #expect(late.artifact == early.artifact)
    #expect(late.digest == early.digest)
    #expect(SelectedMIDIRegion.bindRecording(early, cache: cache, region: region,
                                              movedTo: nil, runtime: fixture.runtime) == early.id)
    let bound = try await SelectedMIDIRegion.readCurrent(cache: cache, reference: ref, sequence: early.id,
                                                        runtime: fixture.runtime)
    #expect(bound.binding == observed.binding)
    #expect(SelectedMIDIRegion.bindRecording(late, cache: cache, region: region,
                                              movedTo: nil, runtime: fixture.runtime) == nil)
    do {
        _ = try await SelectedMIDIRegion.readCurrent(cache: cache, reference: ref, sequence: late.id,
                                                     runtime: fixture.runtime)
        Issue.record("A late recording commitment reached the comparison path")
    } catch SelectedMIDIRegion.ReferenceFailure.sequence { }
}
#endif

@Test(arguments: ["wrong_position", "partial_after", "display_default", "missing_before", "missing_after",
                  "input_issued", "state_a_unsafe", "state_a_mismatch"])
func testRecordSequenceWithholdsImportWithoutVerifiedPosition(_ mode: String) async throws {
    let builder = FakeAXRuntimeBuilder()
    let runtime = AXLogicProElements.Runtime(
        logicProPID: { 4242 }, ax: builder.makeAXRuntime(),
        executeAppleScript: { _ in Issue.record("native script prohibited"); return .error("inert") },
        onScreenWindowList: { nil }, postPopupMenuEscape: { Issue.record("native escape prohibited") })
    let before: ChannelResult = mode == "missing_before" ? .error("injected unread pre-position")
        : try recordSequencePosition("2.1.1.1")
    let after: ChannelResult
    switch mode {
    case "wrong_position", "state_a_mismatch": after = try recordSequencePosition("3.1.1.1")
    case "partial_after": after = try recordSequencePosition("1.1", components: [.bar, .beat])
    case "display_default": after = try recordSequencePosition(nil)
    case "missing_after": after = .error("injected unread post-position")
    default: after = try recordSequencePosition("1.1.1.1")
    }
    let channel = RecordingMockChannel(
        id: .accessibility, importResult: .error("bounded unexpected import"),
        gotoRuntime: runtime,
        dialogOutput: mode == "input_issued"
            ? #"{"result":"DIALOG_INPUT_ISSUED: POSITION_INPUT_ARMED: position text may have been sent (AX error)"}"#
            : #"{"result":"OK"}"#,
        gotoResult: mode.hasPrefix("state_a") ? .success(HonestContract.encodeStateA(
            extras: mode == "state_a_unsafe" ? ["fallback_unsafe": true, "safe_to_retry": false] : [:])) : nil,
        transportReadbacks: [before, after])
    let router = ChannelRouter()
    await router.register(channel)
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: ["notes": minimalNoteSpec()], router: router, cache: cache,
        trackHeaderCount: { Issue.record("unverified position must not discover tracks"); return 0 },
        trackNameAt: { _ in Issue.record("unverified position must not read names"); return nil },
        readRegions: { Issue.record("unverified position must not read regions"); return .success([]) },
        settleReadback: { Issue.record("unverified position must not settle import") })
    #expect(try #require(result.isError))
    // A clean submission with a definite miss gets four more LCD reads
    // to settle. Exact record-sequence positioning never permits Play.
    let reads = Array(repeating: "transport.get_state", count: mode == "wrong_position" ? 5 : 1)
    #expect(await channel.operations == ["transport.get_state", "transport.goto_position"] + reads)
    #expect(await channel.importCalls == 0)
    let prefix = "record_sequence failed to reset playhead to bar 1 (required for accurate import): "
    let text = sharedToolText(result)
    #expect(text.hasPrefix(prefix))
    let diagnostic = try #require(sharedJSONObject(String(text.dropFirst(prefix.count))))
    #expect(diagnostic["state"] as? String == "B")
    #expect(!(try #require(diagnostic["verified"] as? Bool)))
    if mode == "wrong_position" {
        #expect(diagnostic["recovery_skipped"] as? String == "exact_position_required")
        #expect(diagnostic["observed"] as? String == "3.1.1.1")
    } else if mode == "input_issued" {
        #expect(diagnostic["verification_withheld"] as? String == "dialog_input_target")
        #expect(diagnostic["dialog_input_boundary"] as? String == "POSITION_INPUT_ARMED")
        #expect(try #require(diagnostic["fallback_unsafe"] as? Bool))
    } else if mode == "state_a_unsafe" {
        #expect(diagnostic["verification_withheld"] as? String == "fallback_unsafe")
    }
    #expect(builder.setCalls.isEmpty)
    #expect(builder.actionCalls.isEmpty)
}

// #1420 — Logic's default control-bar display mode ("Beats & Project") shows only bar and beat, so
// the seek's readback cannot reach State A there. record_sequence switches to Beats for the seek,
// reads the position again in that mode, and restores the original mode before importing; the
// import waits for that restore to be confirmed.
private final class DisplayModeLog: @unchecked Sendable {
    var switches = 0
    var events: [String] = []
}

private func recordSequenceRuntime(_ builder: FakeAXRuntimeBuilder) -> AXLogicProElements.Runtime {
    AXLogicProElements.Runtime(
        logicProPID: { 4242 }, ax: builder.makeAXRuntime(),
        executeAppleScript: { _ in Issue.record("native script prohibited"); return .error("inert") },
        onScreenWindowList: { nil }, postPopupMenuEscape: { Issue.record("native escape prohibited") })
}

private func displayModeLease() -> ControlBarDisplayMode.Lease {
    ControlBarDisplayMode.Lease(
        original: "Beats & Project", window: AXUIElementCreateApplication(142_100),
        windowTitle: "Untitled - Tracks", document: "file:///tmp/RecordSequence.logicx",
        popup: AXUIElementCreateApplication(142_101))
}

// "lagging_readback": live on Logic 12.4 the Playhead Position group still exposed bar and beat on
// the first reread after the switch; the seek's before-reading must wait for all four.
@Test(arguments: ["restored", "restore_refused", "lagging_readback"])
func testRecordSequenceSeeksInAFullPositionDisplayAndRestoresItBeforeImport(_ mode: String) async throws {
    let builder = FakeAXRuntimeBuilder()
    let partial = try recordSequencePosition("2.1", components: [.bar, .beat])
    let channel = RecordingMockChannel(
        id: .accessibility, importResult: .success("imported"),
        gotoRuntime: recordSequenceRuntime(builder), dialogOutput: #"{"result":"OK"}"#,
        transportReadbacks: (mode == "lagging_readback" ? [partial, partial, partial] : [partial])
            + [try recordSequencePosition("2.1.1.1"), try recordSequencePosition("1.1.1.1")])
    let router = ChannelRouter()
    await router.register(channel)
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let counts = SequentialIntBox([1, 2])
    let regions = SequentialRegionReadBox([
        .success([]), .success([makeRegion(trackIndex: 1, startBar: 1, endBar: 2)])])
    let log = DisplayModeLog()
    let lease = displayModeLease()
    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: ["notes": minimalNoteSpec()], router: router, cache: cache,
        trackHeaderCount: { log.events.append("import_tracks"); return counts.next() },
        trackNameAt: { $0 == 1 ? "Imported Piano" : nil },
        readRegions: { regions.next() }, settleReadback: {},
        selectFullPositionDisplay: { log.switches += 1; return .switched(lease) },
        restorePositionDisplay: {
            #expect($0 == lease)
            log.events.append("restore")
            return mode == "restore_refused" ? .refused("display_mode_changed_since_switch") : .restored
        })
    #expect(log.switches == 1)
    let object = recordSequenceJSONObject(result)
    #expect(object["display_mode_switched_from"] as? String == "Beats & Project")
    if mode != "restore_refused" {
        #expect(!(try #require(result.isError)))
        #expect(try #require(object["verified"] as? Bool))
        let displayModeRestored = try #require(object["display_mode_restored"] as? Bool)
        #expect(displayModeRestored)
        #expect(log.events.first == "restore")
        #expect(log.events.dropFirst().allSatisfy { $0 == "import_tracks" })
        let rereads = Array(repeating: "transport.get_state", count: mode == "lagging_readback" ? 3 : 1)
        #expect(await channel.operations == ["transport.get_state"] + rereads
            + ["transport.goto_position", "transport.get_state", "midi.import_file"])
        #expect(await channel.importCalls == 1)
    } else {
        #expect(try #require(result.isError))
        #expect(object["error"] as? String == "display_mode_restore_unverified")
        let displayModeRestored = try #require(object["display_mode_restored"] as? Bool)
        #expect(!displayModeRestored)
        #expect(object["display_mode_restore_refused"] as? String == "display_mode_changed_since_switch")
        #expect(log.events == ["restore"])
        #expect(await channel.importCalls == 0)
        #expect(!(await channel.operations).contains("midi.import_file"))
    }
    #expect(builder.setCalls.isEmpty)
    #expect(builder.actionCalls.isEmpty)
}

// The reviewer's counterexample: a playhead one sixteenth after 1.1.1.1 reads "1.1" in the default
// mode, and a region imported there keeps the same bar envelope, so a bar-level check would pass
// it. Read in the full display it is 1.1.2.1, and the import is withheld. A cancelled seek is
// refused the same way, and both still restore the display mode. Without a full display the
// partial reading is refused as before.
@Test(arguments: ["sub_beat_offset", "seek_cancelled", "switch_unavailable"])
func testRecordSequenceWithholdsImportWhenTheAnchorIsNotTickExact(_ mode: String) async throws {
    let builder = FakeAXRuntimeBuilder()
    let partialBefore = try recordSequencePosition("2.1", components: [.bar, .beat])
    let readbacks: [ChannelResult]
    switch mode {
    case "sub_beat_offset":
        readbacks = [partialBefore, try recordSequencePosition("2.1.1.1"), try recordSequencePosition("1.1.2.1")]
    case "seek_cancelled":
        readbacks = [partialBefore, try recordSequencePosition("2.1.1.1"), try recordSequencePosition("2.1.1.1")]
    default:
        readbacks = [partialBefore, try recordSequencePosition("1.1", components: [.bar, .beat])]
    }
    let channel = RecordingMockChannel(
        id: .accessibility, importResult: .error("bounded unexpected import"),
        gotoRuntime: recordSequenceRuntime(builder), dialogOutput: #"{"result":"OK"}"#,
        gotoResult: mode == "seek_cancelled" ? .error("Go to Position dialog was cancelled") : nil,
        transportReadbacks: readbacks)
    let router = ChannelRouter()
    await router.register(channel)
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let log = DisplayModeLog()
    let lease = displayModeLease()
    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: ["notes": minimalNoteSpec()], router: router, cache: cache,
        trackHeaderCount: { Issue.record("unverified position must not discover tracks"); return 0 },
        trackNameAt: { _ in Issue.record("unverified position must not read names"); return nil },
        readRegions: { Issue.record("unverified position must not read regions"); return .success([]) },
        settleReadback: { Issue.record("unverified position must not settle import") },
        selectFullPositionDisplay: {
            log.switches += 1
            return mode == "switch_unavailable" ? .unavailable("display_mode_popup_not_found") : .switched(lease)
        },
        restorePositionDisplay: { _ in log.events.append("restore"); return .restored })
    #expect(try #require(result.isError))
    #expect(await channel.importCalls == 0)
    #expect(!(await channel.operations).contains("midi.import_file"))
    #expect(log.switches == 1)
    let prefix = "record_sequence failed to reset playhead to bar 1 (required for accurate import): "
    let text = sharedToolText(result)
    #expect(text.hasPrefix(prefix))
    if mode == "switch_unavailable" {
        let diagnostic = try #require(sharedJSONObject(String(text.dropFirst(prefix.count))))
        #expect(diagnostic["state"] as? String == "B")
        #expect(diagnostic["display_mode_switch_unavailable"] as? String == "display_mode_popup_not_found")
        #expect(log.events.isEmpty)
    } else {
        #expect(log.events == ["restore"])
        if mode == "sub_beat_offset" {
            let diagnostic = try #require(sharedJSONObject(String(text.dropFirst(prefix.count))))
            #expect(diagnostic["state"] as? String == "B")
            #expect(!(try #require(diagnostic["verified"] as? Bool)))
            #expect(diagnostic["observed"] as? String == "1.1.2.1")
            #expect(diagnostic["display_mode_switched_from"] as? String == "Beats & Project")
            let displayModeRestored = try #require(diagnostic["display_mode_restored"] as? Bool)
            #expect(displayModeRestored)
        }
    }
    #expect(builder.setCalls.isEmpty)
    #expect(builder.actionCalls.isEmpty)
}

@Test func testRecordSequenceLeavesAFullPositionDisplayAlone() async throws {
    let builder = FakeAXRuntimeBuilder()
    let channel = RecordingMockChannel(
        id: .accessibility, importResult: .success("imported"),
        gotoRuntime: recordSequenceRuntime(builder), dialogOutput: #"{"result":"OK"}"#,
        transportReadbacks: [try recordSequencePosition("2.1.1.1"), try recordSequencePosition("1.1.1.1")])
    let router = ChannelRouter()
    await router.register(channel)
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let counts = SequentialIntBox([1, 2])
    let regions = SequentialRegionReadBox([
        .success([]), .success([makeRegion(trackIndex: 1, startBar: 1, endBar: 2)])])
    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: ["notes": minimalNoteSpec()], router: router, cache: cache,
        trackHeaderCount: { counts.next() }, trackNameAt: { $0 == 1 ? "Imported Piano" : nil },
        readRegions: { regions.next() }, settleReadback: {},
        selectFullPositionDisplay: { Issue.record("a full display must not be switched"); return .unavailable("inert") },
        restorePositionDisplay: { _ in Issue.record("nothing was switched to restore"); return .refused("inert") })
    #expect(!(try #require(result.isError)))
    let object = recordSequenceJSONObject(result)
    #expect(try #require(object["verified"] as? Bool))
    #expect(object["display_mode_switched_from"] == nil)
    #expect(object["display_mode_restored"] == nil)
}

@Test func testRecordSequenceStopsBeforeSeekAfterAnUnsettledDisplaySwitch() async throws {
    let builder = FakeAXRuntimeBuilder()
    let partial = try recordSequencePosition("2.1", components: [.bar, .beat])
    let channel = RecordingMockChannel(
        id: .accessibility, importResult: .error("unsettled display must not import"),
        gotoRuntime: recordSequenceRuntime(builder), dialogOutput: #"{"result":"OK"}"#,
        transportReadbacks: [partial])
    let router = ChannelRouter()
    await router.register(channel)
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let lease = displayModeLease()
    let log = DisplayModeLog()

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: ["notes": minimalNoteSpec()], router: router, cache: cache,
        trackHeaderCount: { Issue.record("unsettled display must not discover tracks"); return 0 },
        trackNameAt: { _ in Issue.record("unsettled display must not read names"); return nil },
        readRegions: { Issue.record("unsettled display must not read regions"); return .success([]) },
        settleReadback: { Issue.record("unsettled display must not settle import") },
        selectFullPositionDisplay: {
            .unsettled(lease, "display_mode_window_changed")
        },
        restorePositionDisplay: {
            #expect($0 == lease)
            log.events.append("restore")
            return .refused("display_mode_window_changed")
        })

    #expect(try #require(result.isError))
    let object = recordSequenceJSONObject(result)
    #expect(object["error"] as? String == "display_mode_switch_unsettled")
    #expect(object["failure_stage"] as? String == "display_mode_switch")
    #expect(object["display_mode_switch_unsettled"] as? String == "display_mode_window_changed")
    #expect(object["display_mode_restore_refused"] as? String == "display_mode_window_changed")
    #expect(log.events == ["restore"])
    #expect(await channel.operations == ["transport.get_state"])
    #expect(await channel.importCalls == 0)
    #expect(builder.setCalls.isEmpty)
    #expect(builder.actionCalls.isEmpty)
}

@Test func testRecordSequenceTrackCreationFailureRetainsDisplayModeDiagnostics() async throws {
    let builder = FakeAXRuntimeBuilder()
    let partial = try recordSequencePosition("2.1", components: [.bar, .beat])
    let channel = RecordingMockChannel(
        id: .accessibility, importResult: .success("imported"),
        gotoRuntime: recordSequenceRuntime(builder), dialogOutput: #"{"result":"OK"}"#,
        transportReadbacks: [
            partial, try recordSequencePosition("2.1.1.1"), try recordSequencePosition("1.1.1.1"),
        ])
    let router = ChannelRouter()
    await router.register(channel)
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let counts = SequentialIntBox([1, 1, 1, 1, 1, 1, 1])
    let lease = displayModeLease()
    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: ["notes": minimalNoteSpec()], router: router, cache: cache,
        trackHeaderCount: { counts.next() }, trackNameAt: { _ in nil },
        readRegions: { .success([]) }, settleReadback: {},
        selectFullPositionDisplay: { .switched(lease) },
        restorePositionDisplay: { _ in .restored })
    #expect(try #require(result.isError))
    let object = recordSequenceJSONObject(result)
    #expect(object["failure_stage"] as? String == "track_creation")
    #expect(object["display_mode_switched_from"] as? String == "Beats & Project")
    #expect(try #require(object["terminal"] as? Bool))
    #expect(!(try #require(object["human_intervention_required"] as? Bool)))
    #expect(!(try #require(object["safe_to_retry"] as? Bool)))
    #expect(try #require(object["automatic_precondition_attempts_exhausted"] as? Bool))
    let hint = try #require(object["hint"] as? String)
    #expect(!hint.localizedCaseInsensitiveContains("check Logic"))
    #expect(!hint.localizedCaseInsensitiveContains("retry"))
    let restored = try #require(object["display_mode_restored"] as? Bool)
    #expect(restored)
}

private func minimalNoteSpec() -> Value {
    .string("60,0,500,100,1")
}

private final class SequentialIntBox: @unchecked Sendable {
    private var values: [Int]

    init(_ values: [Int]) {
        self.values = values
    }

    func next() -> Int {
        guard !values.isEmpty else { return 0 }
        if values.count == 1 { return values[0] }
        return values.removeFirst()
    }
}

private final class SequentialRegionReadBox: @unchecked Sendable {
    private var values: [TrackDispatcher.RecordSequenceRegionReadback]

    init(_ values: [TrackDispatcher.RecordSequenceRegionReadback]) {
        self.values = values
    }

    func next() -> TrackDispatcher.RecordSequenceRegionReadback {
        guard !values.isEmpty else { return .success([]) }
        if values.count == 1 { return values[0] }
        return values.removeFirst()
    }
}

private func makeRegion(
    name: String = "Imported Idea",
    trackIndex: Int,
    startBar: Int,
    endBar: Int,
    kind: String = "midi",
    rawHelp: String? = nil
) -> RegionInfo {
    RegionInfo(
        name: name,
        trackIndex: trackIndex,
        startBar: startBar,
        endBar: endBar,
        kind: kind,
        rawHelp: rawHelp
    )
}

private func recordSequenceJSONObject(_ result: CallTool.Result) -> [String: Any] {
    let text = sharedToolText(result)
    let data = Data(text.utf8)
    return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
}

@Test func testRecordSequenceUsesLiveAXNotCache() async {
    // Pre-fill the cache with 2 tracks so that under the OLD cache-poll
    // verification, `tracksBefore = 2` and `tracksAfter` would also stay 2
    // (no live import in this test sandbox), producing the legacy
    // "new track never appeared" cache-poll error.
    //
    // Under the NEW live-AX verification, the cache count is irrelevant —
    // verification reads AXLogicProElements.allTrackHeaders() directly. In a
    // headless sandbox that returns 0, so we expect the new error wording
    // ("live AX still shows N tracks") rather than the old wording. That
    // wording change is the regression tripwire: if anyone reverts the fix,
    // this test fails immediately.
    let cache = StateCache()
    await cache.updateTracks([
        TrackState(id: 0, name: "Old A", type: .softwareInstrument),
        TrackState(id: 1, name: "Old B", type: .softwareInstrument),
    ])
    // record_sequence requires hasDocument == true to even reach the AX
    // verification path; default is true but make the precondition explicit.
    await cache.updateDocumentState(true)

    let router = ChannelRouter()
    let ax = RecordingMockChannel(
        id: .accessibility,
        importResult: .success("imported")
    )
    await router.register(ax)
    let trackCounts = SequentialIntBox([0, 0])

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "bar": .int(1),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { trackCounts.next() },
        trackNameAt: { _ in nil },
        readRegions: { .success([]) },
        settleReadback: {}
    )
    let text = sharedToolText(result)

    // Either the new error wording (sandbox path, AX returns 0 tracks) or a
    // success (would only happen if a real Logic Pro session is running
    // headlessly during the test — extremely unlikely on CI). Both prove the
    // cache count (which we seeded at 2) is no longer the verification
    // signal. The OLD code would have produced "tracks before: 2, after: 2".
    #expect(
        !text.contains("tracks before: 2, after: 2"),
        "regression: legacy cache-poll error wording must never resurface — got: \(text)"
    )
    #expect(
        text.contains("live AX") || text.contains("created_track"),
        "expected new live-AX error wording or a success payload, got: \(text)"
    )
}

@Test func testRecordSequenceRejectsImportFailureWithImportHandlerWording() async {
    // If the import channel itself fails (State C from AX), the dispatcher
    // must surface that error and never run the verification path. This
    // protects against a future regression where the verification logic
    // accidentally swallows the import failure.
    let cache = StateCache()
    await cache.updateDocumentState(true)

    let router = ChannelRouter()
    let ax = RecordingMockChannel(
        id: .accessibility,
        importResult: .error("State C: ax_write_failed")
    )
    await router.register(ax)

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "bar": .int(1),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { 0 },
        trackNameAt: { _ in nil },
        readRegions: { .success([]) },
        settleReadback: {}
    )
    let text = sharedToolText(result)
    #expect(
        text.contains("midi.import_file"),
        "import-failure path must surface the import handler error, got: \(text)"
    )
}

@Test func testRecordSequenceSurfacesImportDialogSeenFlags() async throws {
    // #140 — when import_file fails with the new dialog_not_found envelope, the
    // record_sequence import_failure result must lift the dialog-seen flags to
    // its own top level so callers can tell an occluded session (no sheet ever
    // appeared) from a real import miss, rather than only burying them in
    // `detail`.
    let cache = StateCache()
    await cache.updateDocumentState(true)

    let importEnvelope = HonestContract.encodeStateC(
        error: .dialogNotFound,
        hint: "midi.import_file: file-open sheet did not appear",
        extras: [
            "requested": "/tmp/LogicProMCP/x.mid",
            "missing_element": "file_open_sheet",
            "file_open_dialog_seen": false,
            "tempo_dialog_seen": false,
        ]
    )

    let router = ChannelRouter()
    let ax = RecordingMockChannel(id: .accessibility, importResult: .error(importEnvelope))
    await router.register(ax)

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: ["notes": minimalNoteSpec(), "bar": .int(1)],
        router: router,
        cache: cache,
        trackHeaderCount: { 0 },
        trackNameAt: { _ in nil },
        readRegions: { .success([]) },
        settleReadback: {}
    )
    let obj = recordSequenceJSONObject(result)
    #expect(obj["error"] as? String == "import_failure")
    #expect(obj["import_error"] as? String == "dialog_not_found")
    #expect(obj["missing_element"] as? String == "file_open_sheet")
    let fileOpenSeen = try #require(obj["file_open_dialog_seen"] as? Bool)
    #expect(!fileOpenSeen)
    let tempoSeen = try #require(obj["tempo_dialog_seen"] as? Bool)
    #expect(!tempoSeen)
}

@Test func testRecordSequenceSurfacesSystemEventsAutomationDeniedImportError() async throws {
    let expectedHint = "System Events Automation is unavailable for the process responsible for launching this server (a launcher-permission gap, not a Logic limitation). The current operation terminated before further action; Logic Pro automation being granted is separate and not sufficient."
    let cache = StateCache()
    await cache.updateDocumentState(true)

    let stderr = "execution error: Not authorized to send Apple events to System Events. (-1743)"
    let importEnvelope = HonestContract.encodeStateC(
        error: .systemEventsAutomationDenied,
        hint: expectedHint,
        extras: AppleScriptErrorClassifier.systemEventsAutomationTerminalExtras([
            "osascript_stderr": stderr,
            "file_open_dialog_seen": false,
            "tempo_dialog_seen": false,
            "write_attempted": false,
        ])
    )

    let router = ChannelRouter()
    let ax = RecordingMockChannel(
        id: .accessibility,
        importResult: .error(importEnvelope),
        gotoResult: .success(HonestContract.encodeStateA()),
        transportReadbacks: [
            try recordSequencePosition("2.1.1.1"),
            try recordSequencePosition("1.1.1.1"),
        ]
    )
    await router.register(ax)

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: ["notes": minimalNoteSpec(), "bar": .int(1)],
        router: router,
        cache: cache,
        trackHeaderCount: { 0 },
        trackNameAt: { _ in nil },
        readRegions: { .success([]) },
        settleReadback: {}
    )

    let object = recordSequenceJSONObject(result)
    #expect(object["error"] as? String == "system_events_automation_denied")
    #expect(object["import_error"] as? String == "system_events_automation_denied")
    #expect(object["failure_stage"] as? String == "midi.import_file")
    #expect(object["osascript_stderr"] as? String == stderr)
    let hint = try #require(object["hint"] as? String)
    #expect(hint == expectedHint)
    let humanInterventionRequired = try #require(object["human_intervention_required"] as? Bool)
    let terminal = try #require(object["terminal"] as? Bool)
    let terminalScope = try #require(object["terminal_scope"] as? String)
    #expect(!humanInterventionRequired)
    #expect(object["human_intervention_requests"] as? Int == 0)
    #expect(object["human_dependent_transitions"] as? Int == 0)
    #expect(terminal)
    #expect(terminalScope == "mcp_request_only")
    let writeAttempted = try #require(object["write_attempted"] as? Bool)
    #expect(writeAttempted, "the outer result must retain its completed playhead write")
}

@Test func testRecordSequenceFailsClosedOnGMDeviceImportDowngrade() async throws {
    // #128 regression: PR #150 correctly downgraded the lower-level
    // `midi.import_file` result to State B when Logic created GM Device lanes,
    // but `record_sequence` only checked `importResult.isSuccess`. It then
    // verified region readback and re-promoted the take to success, allowing a
    // visually valid but external-MIDI arrangement to reach a silent Bounce.
    let cache = StateCache()
    await cache.updateDocumentState(true)

    let importEnvelope = HonestContract.encodeStateB(
        reason: .importedAsGMDevice,
        extras: [
            "requested": "/tmp/LogicProMCP/seq.mid",
            "track_count_before": 1,
            "track_count_after": 2,
            "observed_delta": 1,
            "audible": false,
            "gm_device_lanes": ["GM Device 1"],
            "imported_lanes": ["GM Device 1"],
            "file_open_dialog_seen": true,
            "tempo_dialog_seen": true,
        ]
    )

    let router = ChannelRouter()
    let ax = RecordingMockChannel(id: .accessibility, importResult: .success(importEnvelope))
    await router.register(ax)

    let trackCounts = SequentialIntBox([1, 2])
    let regionReads = SequentialRegionReadBox([
        .success([]),
        .success([makeRegion(trackIndex: 1, startBar: 1, endBar: 2)]),
    ])

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: ["notes": minimalNoteSpec(), "bar": .int(1)],
        router: router,
        cache: cache,
        trackHeaderCount: { trackCounts.next() },
        trackNameAt: { $0 == 1 ? "GM Device 1" : nil },
        readRegions: { regionReads.next() },
        settleReadback: {}
    )

    let isError = try #require(result.isError)
    #expect(isError)

    let object = recordSequenceJSONObject(result)
    let success = try #require(object["success"] as? Bool)
    #expect(!success)
    let verified = try #require(object["verified"] as? Bool)
    #expect(!verified)
    #expect(object["error"] as? String == "audibility_unverified")
    #expect(object["failure_stage"] as? String == "midi.import_file")
    #expect(object["import_reason"] as? String == "imported_as_gm_device")
    #expect(!((object["audible"] as? Bool)!))
    #expect(object["gm_device_lanes"] as? [String] == ["GM Device 1"])
    // No success-provenance leakage: region readback cannot override the
    // lower-level audible-routing downgrade.
    #expect(object["created_track"] == nil)
    #expect(object["verify_source"] == nil)
    #expect(object["recorded_to_track"] == nil)
}

@Test func testRecordSequenceReturnsVerifiedRegionReadbackPayload() async {
    let cache = StateCache()
    await cache.updateDocumentState(true)

    let router = ChannelRouter()
    let ax = RecordingMockChannel(id: .accessibility, importResult: .success("imported"))
    await router.register(ax)

    let trackCounts = SequentialIntBox([1, 2])
    let regionReads = SequentialRegionReadBox([
        .success([]),
        .success([makeRegion(name: "Audio", trackIndex: 1, startBar: 1, endBar: 2, kind: "audio")], complete: false),
        .success([makeRegion(trackIndex: 1, startBar: 1, endBar: 2)], complete: false),
        .success([], complete: false),
    ])

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "bar": .int(1),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { trackCounts.next() },
        trackNameAt: { $0 == 1 ? "Imported Piano" : nil },
        readRegions: { regionReads.next() },
        settleReadback: {}
    )

    #expect(!(result.isError!))
    let object = recordSequenceJSONObject(result)
    #expect((object["success"] as? Bool)!)
    #expect((object["verified"] as? Bool)!)
    #expect(object["created_track"] as? Int == 1)
    #expect(object["recorded_to_track"] as? Int == 1)
    #expect(object["target_track_index"] as? Int == 1)
    #expect(object["target_track_name"] as? String == "Imported Piano")
    #expect(object["region_name"] as? String == "Imported Idea")
    #expect(object["start_bar"] as? Int == 1)
    #expect(object["end_bar"] as? Int == 2)
    #expect(object["note_count"] as? Int == 1)
    #expect(object["verify_source"] as? String == "ax_region_delta")
}

@Test func testRecordSequenceDistinguishesWrongTrackImport() async {
    let cache = StateCache()
    await cache.updateDocumentState(true)

    let router = ChannelRouter()
    let ax = RecordingMockChannel(id: .accessibility, importResult: .success("imported"))
    await router.register(ax)

    let trackCounts = SequentialIntBox([1, 2])
    let regionReads = SequentialRegionReadBox([
        .success([]),
        .success([makeRegion(trackIndex: 0, startBar: 1, endBar: 2)]),
    ])

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "bar": .int(1),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { trackCounts.next() },
        trackNameAt: { $0 == 1 ? "Imported Piano" : nil },
        readRegions: { regionReads.next() },
        settleReadback: {}
    )

    #expect(result.isError!)
    let object = recordSequenceJSONObject(result)
    #expect(object["error"] as? String == "wrong_track_import")
    #expect(object["target_track_index"] as? Int == 1)
    #expect(object["observed_track_index"] as? Int == 0)
    #expect(object["observed_region_name"] as? String == "Imported Idea")
}

@Test func testRecordSequenceDistinguishesTimingMismatch() async {
    let cache = StateCache()
    await cache.updateDocumentState(true)

    let router = ChannelRouter()
    let ax = RecordingMockChannel(id: .accessibility, importResult: .success("imported"))
    await router.register(ax)

    let trackCounts = SequentialIntBox([1, 2])
    let regionReads = SequentialRegionReadBox([
        .success([]),
        .success([makeRegion(trackIndex: 1, startBar: 1, endBar: 3)]),
        .success([], complete: false),
    ])

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "bar": .int(1),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { trackCounts.next() },
        trackNameAt: { $0 == 1 ? "Imported Piano" : nil },
        readRegions: { regionReads.next() },
        settleReadback: {}
    )

    #expect(result.isError!)
    let object = recordSequenceJSONObject(result)
    #expect(object["region_count"] as? Int == 1)
    #expect(object["new_region_count"] as? Int == 1)
    #expect(object["error"] as? String == "timing_mismatch")
    #expect(object["region_name"] as? String == "Imported Idea")
    #expect(object["start_bar"] as? Int == 1)
    #expect(object["end_bar"] as? Int == 3)
    #expect(object["expected_end_bar"] as? Int == 2)
}

@Test func testRecordSequenceDistinguishesUnreadableReadback() async {
    let cache = StateCache()
    await cache.updateDocumentState(true)

    let router = ChannelRouter()
    let ax = RecordingMockChannel(id: .accessibility, importResult: .success("imported"))
    await router.register(ax)

    let trackCounts = SequentialIntBox([1, 2])
    let regionReads = SequentialRegionReadBox([
        .success([]),
        .success([makeRegion(trackIndex: 1, startBar: -1, endBar: -1, rawHelp: "MIDI Region")]),
    ])

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "bar": .int(1),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { trackCounts.next() },
        trackNameAt: { $0 == 1 ? "Imported Piano" : nil },
        readRegions: { regionReads.next() },
        settleReadback: {}
    )

    #expect(result.isError!)
    let object = recordSequenceJSONObject(result)
    #expect(object["error"] as? String == "unreadable_readback")
    #expect(object["region_name"] as? String == "Imported Idea")
    #expect(object["start_bar"] as? Int == -1)
    #expect(object["end_bar"] as? Int == -1)
}

// MARK: - GM Device relocation (target_track / target_expected_name)
//
// Logic 12.4 imports every SMF onto a new GM Device lane. With an explicit, name-corroborated
// Software Instrument target, record_sequence copies the region onto it and verifies it by region
// readback. These pin the safety boundary: refusals happen before the import, the take is copied
// rather than cut, and State A needs a NEW region on the target at the imported bars.

private func gmDowngradeEnvelope() -> String {
    HonestContract.encodeStateB(
        reason: .importedAsGMDevice,
        extras: [
            "track_count_before": 1,
            "track_count_after": 2,
            "observed_delta": 1,
            "audible": false,
            "gm_device_lanes": ["GM Device 1"],
            "imported_lanes": ["GM Device 1"],
            "file_open_dialog_seen": true,
            "tempo_dialog_seen": true,
        ]
    )
}

private func relocationRouter(
    importEnvelope: String = gmDowngradeEnvelope(),
    moveResult: ChannelResult = .success(HonestContract.encodeStateA())
) async throws -> (ChannelRouter, RecordingMockChannel, RecordingMockChannel) {
    let ax = RecordingMockChannel(
        id: .accessibility, importResult: .success(importEnvelope),
        transportReadbacks: [try recordSequencePosition("1.1.1.1")], moveResult: moveResult
    )
    let keys = RecordingMockChannel(id: .cgEvent, importResult: .error("keystroke channel never imports"))
    let router = ChannelRouter()
    await router.register(ax)
    await router.register(keys)
    return (router, ax, keys)
}

private func relocationTrackName(_ index: Int) -> String? {
    switch index {
    case 0: return "Deluxe Classic"
    case 1: return "GM Device 1"
    default: return nil
    }
}

private func relocationTrack(
    _ index: Int, _ name: String, _ type: TrackType, identity: String? = nil,
    selected: Bool? = nil
) -> RecordSequenceRelocationTrackObservation {
    RecordSequenceRelocationTrackObservation(
        index: index, name: name, type: type, testIdentity: identity ?? "track-\(index)",
        selectionReadback: selected
    )
}

private func physicalRelocationTrack(
    _ index: Int, _ name: String, _ type: TrackType, binding: AXTrackBinding.Binding,
    selected: Bool? = nil
) -> RecordSequenceRelocationTrackObservation {
    var track = TrackState(id: index, name: name, type: type)
    track.physicalBinding = binding
    track.selectionReadback = selected
    return RecordSequenceRelocationTrackObservation(track: track)
}

private struct PhysicalRelocationFixture {
    let builder = FakeAXRuntimeBuilder()
    let app: AXUIElement
    let window: AXUIElement
    let rail: AXUIElement
    let target: AXUIElement
    let gm: AXUIElement
    let unreadableChild: AXUIElement
    let stackDisclosure: AXUIElement
    let runtime: AXLogicProElements.Runtime
    let document = "file:///tmp/RecordSequenceRelocation.logicx"

    init() {
        app = builder.element(1_400_001)
        window = builder.element(1_400_002)
        rail = builder.element(1_400_003)
        target = builder.element(1_400_004)
        gm = builder.element(1_400_005)
        unreadableChild = builder.element(1_400_006)
        stackDisclosure = builder.element(1_400_007)
        builder.setAttribute(app, kAXWindowsAttribute as String, [window])
        builder.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
        builder.setAttribute(window, kAXDocumentAttribute as String, document)
        builder.setAttribute(rail, kAXRoleAttribute as String, kAXListRole as String)
        builder.setAttribute(rail, kAXIdentifierAttribute as String, "Track Headers")
        for header in [target, gm] {
            builder.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            builder.setChildren(header, [])
        }
        builder.setAttribute(stackDisclosure, kAXRoleAttribute as String, kAXDisclosureTriangleRole as String)
        builder.setAttribute(stackDisclosure, kAXValueAttribute as String, 1)
        builder.setChildren(window, [rail])
        builder.setChildren(rail, [target])
        runtime = builder.makeLogicRuntime(appElement: app)
    }

    func inventory(
        includeGM: Bool, selectedIndex: Int? = nil, unreadableShapeIndex: Int? = nil,
        changedStackShapeIndex: Int? = nil
    ) -> [RecordSequenceRelocationTrackObservation] {
        let headers = includeGM ? [target, gm] : [target]
        builder.setChildren(rail, headers)
        return headers.enumerated().map { index, header in
            if index == unreadableShapeIndex {
                builder.setChildren(header, [unreadableChild])
            } else if index == changedStackShapeIndex {
                builder.setChildren(header, [stackDisclosure])
            } else {
                builder.setChildren(header, [])
            }
            let binding = AXTrackBinding.Binding(
                window: window, header: header, document: document, runtime: runtime,
                observedStackHeader: index == unreadableShapeIndex ? nil : index == changedStackShapeIndex,
                observedHeaders: headers
            )
            return physicalRelocationTrack(
                index, index == 0 ? "Deluxe Classic" : "GM Device 1",
                index == 0 ? .softwareInstrument : .externalMIDI,
                binding: binding, selected: selectedIndex.map { $0 == index }
            )
        }
    }
}

private final class PhysicalRelocationUnreadableShapeBox: @unchecked Sendable {
    private let lock = NSLock()
    private let fixture: PhysicalRelocationFixture
    private var call = 0

    init(_ fixture: PhysicalRelocationFixture) {
        self.fixture = fixture
    }

    func next() -> [RecordSequenceRelocationTrackObservation]? {
        lock.withLock {
            defer { call += 1 }
            switch call {
            case 0, 1:
                return fixture.inventory(includeGM: false)
            case 2:
                return fixture.inventory(includeGM: true)
            default:
                return fixture.inventory(includeGM: true, selectedIndex: 0, unreadableShapeIndex: 1)
            }
        }
    }
}

private final class PhysicalRelocationRecycledCarrierBox: @unchecked Sendable {
    private let lock = NSLock()
    private let fixture: PhysicalRelocationFixture
    private var call = 0

    init(_ fixture: PhysicalRelocationFixture) {
        self.fixture = fixture
    }

    func next() -> [RecordSequenceRelocationTrackObservation]? {
        lock.withLock {
            defer { call += 1 }
            switch call {
            case 0, 1:
                return fixture.inventory(includeGM: false)
            case 2:
                return fixture.inventory(includeGM: true)
            default:
                return fixture.inventory(includeGM: true, selectedIndex: 0, changedStackShapeIndex: 0)
            }
        }
    }
}

private final class SequentialRelocationInventoryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [[RecordSequenceRelocationTrackObservation]?]

    init(_ values: [[RecordSequenceRelocationTrackObservation]?]) {
        self.values = values
    }

    func next() -> [RecordSequenceRelocationTrackObservation]? {
        lock.withLock {
            guard values.count > 1 else { return values.first ?? nil }
            return values.removeFirst()
        }
    }
}

@Test(arguments: [
    ("Wrong Name", 0, "target_name_mismatch"),
    ("GM Device 1", 1, "target_not_software_instrument"),
    ("Deluxe Classic", 5, "target_track_not_found"),
])
func testRecordSequenceRelocationPreflightRefusesBeforeImport(
    _ expectedName: String, _ index: Int, _ expectedError: String
) async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let (router, ax, keys) = try await relocationRouter()

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "target_track": .int(index),
            "target_expected_name": .string(expectedName),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { 2 },
        trackNameAt: relocationTrackName,
        relocationTrackInventory: {
            [
                relocationTrack(0, "Deluxe Classic", .softwareInstrument),
                relocationTrack(1, "GM Device 1", .externalMIDI),
            ]
        },
        readRegions: { .success([]) },
        settleReadback: {}
    )

    #expect(try #require(result.isError))
    let object = recordSequenceJSONObject(result)
    #expect(object["error"] as? String == expectedError)
    #expect(object["failure_stage"] as? String == "relocation_preflight")
    #expect(!(try #require(object["write_attempted"] as? Bool)))
    #expect(await ax.importCalls == 0)
    #expect(await keys.operations.isEmpty)
}

@Test(arguments: [TrackType.audio, .externalMIDI, .unknown])
func testRecordSequenceRelocationRequiresPositiveSoftwareInstrumentType(_ type: TrackType) async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let (router, ax, keys) = try await relocationRouter()

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "target_track": .int(0),
            "target_expected_name": .string("Deluxe Classic"),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { 1 },
        trackNameAt: relocationTrackName,
        relocationTrackInventory: { [relocationTrack(0, "Deluxe Classic", type)] },
        targetStripReading: { _ in .undetermined },
        readRegions: { .success([]) },
        settleReadback: {}
    )

    #expect(try #require(result.isError))
    let object = recordSequenceJSONObject(result)
    #expect(object["error"] as? String == "target_not_software_instrument")
    #expect(object["failure_stage"] as? String == "relocation_preflight")
    #expect(!(try #require(object["write_attempted"] as? Bool)))
    #expect(await ax.importCalls == 0)
    #expect(await keys.operations.isEmpty)
}

private final class StripReadingBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [AXLogicProElements.StripReading]
    private var seenNames: [String] = []

    init(_ values: [AXLogicProElements.StripReading]) {
        self.values = values
    }

    var names: [String] { lock.withLock { seenNames } }

    func next(_ name: String) -> AXLogicProElements.StripReading {
        lock.withLock {
            seenNames.append(name)
            return values.count > 1 ? values.removeFirst() : (values.first ?? .undetermined)
        }
    }
}

@Test(arguments: [AXLogicProElements.StripReading.type(.audio), .type(.externalMIDI), .undetermined])
func testRecordSequenceRelocationRefusesUnknownHeaderWhenStripIsNotInstrument(
    _ reading: AXLogicProElements.StripReading
) async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let (router, ax, keys) = try await relocationRouter()
    let strips = StripReadingBox([reading])

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "target_track": .int(0),
            "target_expected_name": .string("Deluxe Classic"),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { 1 },
        trackNameAt: relocationTrackName,
        relocationTrackInventory: { [relocationTrack(0, "Deluxe Classic", .unknown)] },
        targetStripReading: { strips.next($0) },
        readRegions: { .success([]) },
        settleReadback: {}
    )

    #expect(try #require(result.isError))
    let object = recordSequenceJSONObject(result)
    #expect(object["error"] as? String == "target_not_software_instrument")
    #expect(!(try #require(object["write_attempted"] as? Bool)))
    #expect(strips.names == ["Deluxe Classic"])
    #expect(await ax.importCalls == 0)
    #expect(await keys.operations.isEmpty)
}

@Test func testRecordSequenceRelocationDoesNotConsultStripForAHeaderThatNamesAnotherType() async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let (router, ax, _) = try await relocationRouter()
    let strips = StripReadingBox([.instrumentFamily])

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "target_track": .int(0),
            "target_expected_name": .string("Deluxe Classic"),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { 1 },
        trackNameAt: relocationTrackName,
        relocationTrackInventory: { [relocationTrack(0, "Deluxe Classic", .drummer)] },
        targetStripReading: { strips.next($0) },
        readRegions: { .success([]) },
        settleReadback: {}
    )

    #expect(try #require(result.isError))
    #expect(recordSequenceJSONObject(result)["error"] as? String == "target_not_software_instrument")
    #expect(strips.names.isEmpty)
    #expect(await ax.importCalls == 0)
}

/// Logic 13 (#1565): the header reads `unknown` for every track, including the Software
/// Instrument that create_instrument verified through the inspector strip's MIDI effect slot.
private func unknownHeaderRelocationInventories() -> SequentialRelocationInventoryBox {
    SequentialRelocationInventoryBox([
        [relocationTrack(0, "Deluxe Classic", .unknown, identity: "target")],
        [relocationTrack(0, "Deluxe Classic", .unknown, identity: "target")],
        [
            relocationTrack(0, "Deluxe Classic", .unknown, identity: "target"),
            relocationTrack(1, "GM Device 1", .externalMIDI, identity: "gm"),
        ],
        [
            relocationTrack(0, "Deluxe Classic", .unknown, identity: "target", selected: true),
            relocationTrack(1, "GM Device 1", .externalMIDI, identity: "gm", selected: false),
        ],
    ])
}

@Test(arguments: [true, false])
func testRecordSequenceRelocatesToAnUnknownHeaderTargetOnInspectorStripEvidence(_ stripHolds: Bool) async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let (router, ax, keys) = try await relocationRouter()

    let gmRegion = makeRegion(name: "MIDI Region", trackIndex: 1, startBar: 1, endBar: 2)
    let trackCounts = SequentialIntBox([1, 2])
    let inventories = unknownHeaderRelocationInventories()
    let strips = StripReadingBox(stripHolds ? [.instrumentFamily] : [.instrumentFamily, .undetermined])
    let regionReads = SequentialRegionReadBox([
        .success([]), .success([gmRegion]),
    ])

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "target_track": .int(0),
            "target_expected_name": .string("Deluxe Classic"),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { trackCounts.next() },
        trackNameAt: relocationTrackName,
        relocationTrackInventory: { inventories.next() },
        targetStripReading: { strips.next($0) },
        readRegions: { regionReads.next() },
        settleReadback: {}
    )

    let moved = await ax.operations.contains("edit.move_to_focused_track")
    #expect(await keys.operations.isEmpty)
    // Read once at preflight and once again with the target selected.
    #expect(strips.names == ["Deluxe Classic", "Deluxe Classic"])
    if stripHolds {
        #expect(!(try #require(result.isError as Bool?)), "got: \(sharedToolText(result))")
        let object = recordSequenceJSONObject(result)
        #expect(try #require(object["verified"] as? Bool))
        #expect(object["recorded_to_track"] as? Int == 0)
        #expect(moved)
    } else {
        #expect(try #require(result.isError))
        let object = recordSequenceJSONObject(result)
        #expect(object["error"] as? String == "target_changed")
        #expect(object["failure_stage"] as? String == "relocation_move_boundary")
        #expect(!moved, "nothing may be moved once the strip no longer vouches for the target")
    }
    #expect(await ax.importCalls == 1)
}

@Test func testRecordSequenceRelocationRejectsDuplicateExpectedNameBeforeAnyWrite() async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let (router, ax, keys) = try await relocationRouter()

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "target_track": .int(0),
            "target_expected_name": .string("Deluxe Classic"),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { 2 },
        trackNameAt: relocationTrackName,
        relocationTrackInventory: {
            [
                relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "first"),
                relocationTrack(1, "Deluxe Classic", .softwareInstrument, identity: "second"),
            ]
        },
        readRegions: { .success([]) },
        settleReadback: {}
    )

    #expect(try #require(result.isError))
    let object = recordSequenceJSONObject(result)
    #expect(object["error"] as? String == "target_name_ambiguous")
    #expect(!(try #require(object["write_attempted"] as? Bool)))
    #expect(await ax.importCalls == 0)
    #expect(await keys.operations.isEmpty)
}

@Test func testRecordSequenceRelocationWrongTargetOffBarDoesNotSeekOrImport() async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let channel = RecordingMockChannel(
        id: .accessibility,
        importResult: .success(gmDowngradeEnvelope()),
        gotoResult: .success("goto delivered"),
        transportReadbacks: [
            try recordSequencePosition("2.1.1.1"),
            try recordSequencePosition("1.1.1.1"),
        ]
    )
    let keys = RecordingMockChannel(id: .cgEvent, importResult: .error("unused"))
    let router = ChannelRouter()
    await router.register(channel)
    await router.register(keys)

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "target_track": .int(0),
            "target_expected_name": .string("Wrong Name"),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { 1 },
        trackNameAt: relocationTrackName,
        relocationTrackInventory: { [relocationTrack(0, "Deluxe Classic", .softwareInstrument)] },
        readRegions: { .success([]) },
        settleReadback: {}
    )

    #expect(try #require(result.isError))
    let object = recordSequenceJSONObject(result)
    #expect(object["error"] as? String == "target_name_mismatch")
    #expect(!(try #require(object["write_attempted"] as? Bool)))
    #expect(!(await channel.operations).contains("transport.goto_position"))
    #expect(await channel.importCalls == 0)
    #expect(await keys.operations.isEmpty)
}

@Test func testRecordSequenceRelocationRenewsTargetAfterSeekBeforeImport() async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let channel = RecordingMockChannel(
        id: .accessibility,
        importResult: .success(gmDowngradeEnvelope()),
        gotoResult: .success("goto delivered"),
        transportReadbacks: [
            try recordSequencePosition("2.1.1.1"),
            try recordSequencePosition("1.1.1.1"),
        ]
    )
    let keys = RecordingMockChannel(id: .cgEvent, importResult: .error("unused"))
    let router = ChannelRouter()
    await router.register(channel)
    await router.register(keys)
    let inventories = SequentialRelocationInventoryBox([
        [relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "target")],
        [relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "replacement")],
    ])

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "target_track": .int(0),
            "target_expected_name": .string("Deluxe Classic"),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { 1 },
        trackNameAt: relocationTrackName,
        relocationTrackInventory: { inventories.next() },
        readRegions: { .success([]) },
        settleReadback: {}
    )

    #expect(try #require(result.isError))
    let object = recordSequenceJSONObject(result)
    #expect(object["error"] as? String == "target_changed")
    #expect(object["failure_stage"] as? String == "relocation_preimport")
    #expect(try #require(object["write_attempted"] as? Bool))
    #expect((await channel.operations).contains("transport.goto_position"))
    #expect(await channel.importCalls == 0)
    #expect(await keys.operations.isEmpty)
}

/// Seen live on 13.0: the region already on the target was gone after the move.
@Test func testRecordSequenceRelocationDoesNotImportOverARegionOnTheTarget() async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let (router, ax, _) = try await relocationRouter()
    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: ["notes": minimalNoteSpec(), "target_track": .int(0), "target_expected_name": .string("Deluxe Classic")],
        router: router, cache: cache, trackHeaderCount: { 1 }, trackNameAt: relocationTrackName,
        relocationTrackInventory: { [relocationTrack(0, "Deluxe Classic", .softwareInstrument)] },
        readRegions: { .success([makeRegion(name: "Old", trackIndex: 0, startBar: 1, endBar: 9)]) },
        settleReadback: {}
    )
    #expect(try #require(result.isError))
    #expect(recordSequenceJSONObject(result)["error"] as? String == "target_bars_occupied")
    #expect(await ax.importCalls == 0)
}

@Test func testRecordSequenceRelocationRequiresExpectedName() async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let (router, ax, _) = try await relocationRouter()

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: ["notes": minimalNoteSpec(), "target_track": .int(0)],
        router: router,
        cache: cache,
        trackHeaderCount: { 1 },
        trackNameAt: relocationTrackName,
        readRegions: { .success([]) },
        settleReadback: {}
    )

    #expect(try #require(result.isError))
    #expect(sharedToolText(result).contains("target_expected_name"))
    #expect(await ax.importCalls == 0)
}

/// Before: an import that landed on a new instrument track was a verified success there, and the named target
/// got nothing (seen live on 13.0).
@Test(arguments: [true, false])
func testRecordSequenceRelocatesImportByMoveAndVerifiesTarget(gm: Bool) async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let (router, ax, keys) = try await relocationRouter(
        importEnvelope: gm ? gmDowngradeEnvelope() : HonestContract.encodeStateA(extras: ["track_count_before": 1, "track_count_after": 2]))
    let lane = gm ? relocationTrack(1, "GM Device 1", .externalMIDI, identity: "gm", selected: false)
        : relocationTrack(1, "Studio Grand", .unknown, identity: "gm", selected: false)

    let gmRegion = makeRegion(name: "MIDI Region", trackIndex: 1, startBar: 1, endBar: 2)
    let trackCounts = SequentialIntBox([1, 2])
    let inventories = SequentialRelocationInventoryBox([
        [relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "target")],
        [relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "target")],
        [
            relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "target"),
            lane,
        ],
        [
            relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "target", selected: true),
            lane,
        ],
    ])
    let regionReads = SequentialRegionReadBox([
        .success([]),                   // pre-import snapshot
        .success([gmRegion]),           // source region on the GM lane
    ])

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "target_track": .int(0),
            "target_expected_name": .string("Deluxe Classic"),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { trackCounts.next() },
        trackNameAt: relocationTrackName,
        relocationTrackInventory: { inventories.next() },
        readRegions: { regionReads.next() },
        settleReadback: {}
    )

    let isError = try #require(result.isError as Bool?)
    #expect(!isError, "expected State A, got: \(sharedToolText(result))")
    let object = recordSequenceJSONObject(result)
    #expect(try #require(object["success"] as? Bool))
    #expect(try #require(object["verified"] as? Bool))
    #expect(object["recorded_to_track"] as? Int == 0)
    #expect(object["imported_track_index"] as? Int == 1)
    #expect(object["relocation"] as? String == "import_moved_to_target")
    #expect(object["verify_source"] as? String == "arrange_regions")
    #expect(try #require(object["imported_track_retained"] as? Bool))

    #expect(await ax.importCalls == 1)
    #expect(await ax.operations.filter { $0 == "track.select" }.count == 1)
    // Before: Copy, a second track selection, the playhead at bar 1, and Paste, all through the clipboard.
    #expect(await ax.moveParams == ["from_track": "1", "region": "MIDI Region", "to_track": "0", "to_track_name": "Deluxe Classic"])
    let sent = await ax.operations
    #expect(!sent.contains("edit.copy"))
    #expect(!sent.contains("edit.paste"))
    #expect(await keys.operations.isEmpty)
}

/// The inspector shows the selected track only. Before, a target that was not selected was refused as no instrument.
@Test(arguments: [true, false])
func testRecordSequenceSelectsAnUnselectedTargetToReadItsType(_ instrument: Bool) async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let (router, ax, _) = try await relocationRouter()
    let target = relocationTrack(0, "Deluxe Classic", .unknown, identity: "target", selected: false)
    let shown = SequentialIntBox([0])
    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: ["notes": minimalNoteSpec(), "target_track": .int(0), "target_expected_name": .string("Deluxe Classic")],
        router: router, cache: cache, trackHeaderCount: { shown.next() }, trackNameAt: relocationTrackName,
        relocationTrackInventory: { [target] }, targetStripReading: { _ in instrument ? .instrumentFamily : .type(.audio) },
        readRegions: { .success([]) }, settleReadback: {})
    #expect(await ax.operations.first == "track.select")
    let refused = recordSequenceJSONObject(result)["error"] as? String == "target_not_software_instrument"
    if instrument { #expect(!refused) } else { #expect(refused) }
    if !instrument { #expect(await ax.importCalls == 0) }
}

/// The emptied import track goes only when it is read as empty and the same. A name another track also has is
/// changed first, and the track is read again under its own.
@Test(arguments: ["emptied", "region still there", "incomplete reading", "name shared", "name shared and kept", "tracks changed"])
func testRecordSequenceDeletesOnlyItsOwnEmptiedTrack(_ scene: String) async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let (router, ax, _) = try await relocationRouter()
    let target = relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "target")
    let chosen = relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "target", selected: true)
    let shared = scene.hasPrefix("name shared"), removed = scene == "emptied" || scene == "name shared"
    let lane = relocationTrack(1, shared ? "Deluxe Classic" : "GM Device 1", .externalMIDI, identity: "gm", selected: false)
    let changed = relocationTrack(1, "Vocals", .audio, identity: "other", selected: false)
    let renamed = relocationTrack(1, scene == "name shared" ? "Imported take" : lane.name, .externalMIDI, identity: "gm", selected: true)
    let trackCounts = SequentialIntBox([1, 2])
    let inventories = SequentialRelocationInventoryBox([[target], [target], [target, lane], [chosen, lane], [chosen, scene == "tracks changed" ? changed : lane], [target, renamed]])
    let source = makeRegion(name: "MIDI Region", trackIndex: 1, startBar: 1, endBar: 2)
    let moved = makeRegion(name: "MIDI Region", trackIndex: 0, startBar: 1, endBar: 2)
    let regionReads = SequentialRegionReadBox([
        .success([]), .success([source]),
        scene == "region still there" ? .success([moved, source]) : .success([moved], complete: scene != "incomplete reading"),
    ])
    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: ["notes": minimalNoteSpec(), "target_track": .int(0), "target_expected_name": .string("Deluxe Classic")],
        router: router, cache: cache, trackHeaderCount: { trackCounts.next() }, trackNameAt: { shared ? "Deluxe Classic" : relocationTrackName($0) },
        relocationTrackInventory: { inventories.next() }, readRegions: { regionReads.next() }, settleReadback: {})
    let object = recordSequenceJSONObject(result)
    let verified = try #require(object["verified"] as? Bool), retained = try #require(object["imported_track_retained"] as? Bool)
    #expect(verified)
    if removed { #expect(!retained) } else { #expect(retained) }
    #expect(await ax.operations.filter { $0 == "track.delete" }.count == (removed ? 1 : 0))
    #expect(await ax.operations.filter { $0 == "track.rename" }.count == (shared ? 1 : 0))
    let hasHint = object["cleanup_hint"] != nil
    if removed { #expect(!hasHint) } else { #expect(hasHint) }
}

@Test func testRecordSequenceRelocationRefusesUnreadablePhysicalShapeBeforeTheMove() async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let (router, ax, _) = try await relocationRouter()
    let fixture = PhysicalRelocationFixture()
    let initial = fixture.inventory(includeGM: false)
    let initialBinding = try #require(initial.first?.physicalBinding)
    #expect(initialBinding.matches(initialBinding))
    #expect(initialBinding.currentIndex() == 0)
    let inventories = PhysicalRelocationUnreadableShapeBox(fixture)
    let gmRegion = makeRegion(name: "MIDI Region", trackIndex: 1, startBar: 1, endBar: 2)
    let regionReads = SequentialRegionReadBox([
        .success([]),
        .success([gmRegion]),
    ])

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "target_track": .int(0),
            "target_expected_name": .string("Deluxe Classic"),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { 1 },
        trackNameAt: relocationTrackName,
        relocationTrackInventory: { inventories.next() },
        readRegions: { regionReads.next() },
        settleReadback: {}
    )

    #expect(try #require(result.isError))
    let object = recordSequenceJSONObject(result)
    #expect(object["error"] as? String == "target_changed")
    #expect(object["failure_stage"] as? String == "relocation_move_boundary")
    #expect(await ax.importCalls == 1)
    #expect((await ax.operations).filter { $0 == "track.select" }.count == 1)
    #expect(!(await ax.operations).contains("edit.move_to_focused_track"))
    #expect(fixture.builder.setCalls.isEmpty)
    #expect(fixture.builder.actionCalls.isEmpty)
}

@Test func testRecordSequenceRelocationRefusesRecycledPhysicalCarrierBeforeTheMove() async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let (router, ax, _) = try await relocationRouter()
    let fixture = PhysicalRelocationFixture()
    let inventories = PhysicalRelocationRecycledCarrierBox(fixture)
    let gmRegion = makeRegion(name: "MIDI Region", trackIndex: 1, startBar: 1, endBar: 2)
    let regionReads = SequentialRegionReadBox([
        .success([]),
        .success([gmRegion]),
    ])

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "target_track": .int(0),
            "target_expected_name": .string("Deluxe Classic"),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { 1 },
        trackNameAt: relocationTrackName,
        relocationTrackInventory: { inventories.next() },
        readRegions: { regionReads.next() },
        settleReadback: {}
    )

    #expect(try #require(result.isError))
    let object = recordSequenceJSONObject(result)
    #expect(object["error"] as? String == "target_changed")
    #expect(object["failure_stage"] as? String == "relocation_move_boundary")
    #expect(await ax.importCalls == 1)
    #expect((await ax.operations).filter { $0 == "track.select" }.count == 1)
    #expect(!(await ax.operations).contains("edit.move_to_focused_track"))
    #expect(fixture.builder.setCalls.isEmpty)
    #expect(fixture.builder.actionCalls.isEmpty)
}

@Test func testRecordSequenceRelocationRefusesUnverifiedTargetSelectionBeforeTheMove() async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let ax = RecordingMockChannel(
        id: .accessibility,
        importResult: .success(gmDowngradeEnvelope()),
        transportReadbacks: [try recordSequencePosition("1.1.1.1")],
        trackSelectResults: [
            .success(HonestContract.encodeStateB(reason: .readbackMismatch)),
        ]
    )
    let keys = RecordingMockChannel(id: .cgEvent, importResult: .error("keystroke channel never imports"))
    let router = ChannelRouter()
    await router.register(ax)
    await router.register(keys)

    let gmRegion = makeRegion(name: "MIDI Region", trackIndex: 1, startBar: 1, endBar: 2)
    let trackCounts = SequentialIntBox([1, 2])
    let inventories = SequentialRelocationInventoryBox([
        [relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "target")],
        [relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "target")],
        [
            relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "target"),
            relocationTrack(1, "GM Device 1", .externalMIDI, identity: "gm"),
        ],
    ])
    let regionReads = SequentialRegionReadBox([
        .success([]),
        .success([gmRegion]),
    ])

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "target_track": .int(0),
            "target_expected_name": .string("Deluxe Classic"),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { trackCounts.next() },
        trackNameAt: relocationTrackName,
        relocationTrackInventory: { inventories.next() },
        readRegions: { regionReads.next() },
        settleReadback: {}
    )

    #expect(try #require(result.isError))
    let object = recordSequenceJSONObject(result)
    #expect(object["error"] as? String == "select_failed")
    #expect(object["failure_stage"] as? String == "relocation_select_target")
    #expect((await ax.operations).filter { $0 == "track.select" }.count == 1)
    #expect(!(await ax.operations).contains("edit.move_to_focused_track"))
}

@Test(arguments: [true, false])
func testRecordSequenceRelocationReportsAMoveThatIsNotProved(_ sent: Bool) async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let (router, ax, keys) = try await relocationRouter(moveResult: sent
        ? .success(HonestContract.encodeStateB(reason: .readbackMismatch))
        : .error(HonestContract.encodeStateC(error: .selectionNotExclusive, hint: "nothing sent")))

    let gmRegion = makeRegion(name: "MIDI Region", trackIndex: 1, startBar: 1, endBar: 2)
    let trackCounts = SequentialIntBox([1, 2])
    let inventories = SequentialRelocationInventoryBox([
        [relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "target")],
        [relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "target")],
        [
            relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "target"),
            relocationTrack(1, "GM Device 1", .externalMIDI, identity: "gm"),
        ],
        [
            relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "target", selected: true),
            relocationTrack(1, "GM Device 1", .externalMIDI, identity: "gm", selected: false),
        ],
    ])
    let regionReads = SequentialRegionReadBox([.success([]), .success([gmRegion])])

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "target_track": .int(0),
            "target_expected_name": .string("Deluxe Classic"),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { trackCounts.next() },
        trackNameAt: relocationTrackName,
        relocationTrackInventory: { inventories.next() },
        readRegions: { regionReads.next() },
        settleReadback: {}
    )

    #expect(try #require(result.isError))
    let object = recordSequenceJSONObject(result)
    #expect(object["error"] as? String == (sent ? "move_unverified" : "move_failed"))
    #expect(!(try #require(object["safe_to_retry"] as? Bool)))
    #expect(!(try #require(object["verified"] as? Bool)))
    let hint = try #require(object["hint"] as? String)
    #expect(hint.contains("still on track 1") == !sent)
    #expect(object["recorded_to_track"] == nil)
    #expect(await ax.operations.filter { $0 == "edit.move_to_focused_track" }.count == 1)
    #expect(await keys.operations.isEmpty)
}

@Test(arguments: ["replaced", "reordered", "type_changed", "selection_changed"])
func testRecordSequenceRelocationRenewsExactTargetImmediatelyBeforeTheMove(_ mode: String) async throws {
    let cache = StateCache()
    await cache.updateDocumentState(true)
    let (router, ax, _) = try await relocationRouter()

    let baseline = [
        relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "target"),
        relocationTrack(1, "Pads", .softwareInstrument, identity: "pads"),
    ]
    let imported = baseline + [relocationTrack(2, "GM Device 1", .externalMIDI, identity: "gm")]
    let changed: [RecordSequenceRelocationTrackObservation]
    switch mode {
    case "replaced":
        changed = [
            relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "replacement"),
            imported[1], imported[2],
        ]
    case "reordered":
        changed = [
            relocationTrack(0, "Pads", .softwareInstrument, identity: "pads"),
            relocationTrack(1, "Deluxe Classic", .softwareInstrument, identity: "target"),
            imported[2],
        ]
    case "type_changed":
        changed = [
            relocationTrack(0, "Deluxe Classic", .audio, identity: "target"),
            imported[1], imported[2],
        ]
    default:
        changed = [
            relocationTrack(0, "Deluxe Classic", .softwareInstrument, identity: "target", selected: false),
            imported[1], imported[2],
        ]
    }
    let inventories = SequentialRelocationInventoryBox([
        baseline, baseline, imported, changed,
    ])
    let gmRegion = makeRegion(name: "MIDI Region", trackIndex: 2, startBar: 1, endBar: 2)
    let regionReads = SequentialRegionReadBox([.success([]), .success([gmRegion])])

    let result = await TrackDispatcher.handleRecordSequenceSMF(
        params: [
            "notes": minimalNoteSpec(),
            "target_track": .int(0),
            "target_expected_name": .string("Deluxe Classic"),
        ],
        router: router,
        cache: cache,
        trackHeaderCount: { mode == "before" ? 2 : 3 },
        trackNameAt: { index in index == 2 ? "GM Device 1" : relocationTrackName(index) },
        relocationTrackInventory: { inventories.next() },
        readRegions: { regionReads.next() },
        settleReadback: {}
    )

    #expect(try #require(result.isError))
    let object = recordSequenceJSONObject(result)
    #expect(object["error"] as? String == "target_changed")
    #expect(object["failure_stage"] as? String == "relocation_move_boundary")
    #expect(!(await ax.operations).contains("edit.move_to_focused_track"))
}
