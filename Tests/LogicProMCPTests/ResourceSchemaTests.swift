import Testing
import Foundation
import MCP
@testable import LogicProMCP

private func resourceText(_ result: ReadResource.Result) -> String {
    guard !result.contents.isEmpty else {
        Issue.record("Expected text resource content")
        return "{}"
    }
    if let text = result.contents[0].text {
        return text
    }
    Issue.record("Expected text resource content")
    return "{}"
}

private func toolText(_ result: CallTool.Result) -> String {
    guard !result.content.isEmpty else {
        Issue.record("Expected text tool content")
        return "{}"
    }
    switch result.content[0] {
    case .text(let text, _, _):
        return text
    default:
        break
    }
    Issue.record("Expected text tool content")
    return "{}"
}

private func qualificationHealthObservation() -> SystemDispatcher.LogicHealthObservation {
    .init(
        running: true,
        version: "11.2",
        bundleID: LogicProVariant.desktop.bundleID,
        variant: .desktop,
        uiLocale: "ko-KR",
        processMetadataResolved: true,
        variants: [
            .init(
                variant: .desktop,
                bundleID: LogicProVariant.desktop.bundleID,
                installed: true,
                running: true
            ),
            .init(
                variant: .creatorStudio,
                bundleID: LogicProVariant.creatorStudio.bundleID,
                installed: false,
                running: false
            ),
        ]
    )
}

private final class ProjectChooserHealthSampleCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var samples = 0

    func observe() -> Bool {
        lock.lock()
        samples += 1
        lock.unlock()
        return true
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return samples
    }
}

private actor LiveTransportStateChannel: Channel {
    nonisolated let id: ChannelID = .accessibility
    private let json: String
    private var operations: [String] = []

    private let delayedStop: Bool
    private let duringRead: @Sendable () async -> Void

    init(isPlaying: Bool = false, tempo: Double = 90.5, isCycleEnabled: Bool,
         delayedStop: Bool = false, duringRead: @escaping @Sendable () async -> Void = {}) {
        self.delayedStop = delayedStop
        self.duringRead = duringRead
        self.json = """
            {"isPlaying":\(isPlaying),"isRecording":false,"tempo":\(tempo),"position":"1.1.1.1","timePosition":"00:00:00.000","sampleRate":44100,"isCycleEnabled":\(isCycleEnabled),"observedCycleEnabled":\(isCycleEnabled),"isMetronomeEnabled":true,"lastUpdated":"2026-06-19T02:17:42.000Z"}
            """
    }

    func start() async throws {}
    func stop() async {}

    func execute(operation: String, params _: [String: String]) async -> ChannelResult {
        operations.append(operation)
        if operation == "transport.stop" { return .success("{}") }
        if operation == "transport.get_state" {
            if operations.contains("transport.stop") {
                await duringRead()
                if delayedStop && operations.count == 3 { return .success(json) }
                return .success(json.replacingOccurrences(of: "\"isPlaying\":true", with: "\"isPlaying\":false"))
            }
            await duringRead()
            return .success(json)
        }
        return .error("unexpected operation: \(operation)")
    }

    func executedOperations() -> [String] {
        operations
    }

    func healthCheck() async -> ChannelHealth {
        .healthy(detail: "live transport test channel")
    }
}

private actor FailingTransportStateChannel: Channel {
    nonisolated let id: ChannelID = .accessibility
    private let errorMessage: String

    private let duringRead: @Sendable () async -> Void

    init(errorMessage: String, duringRead: @escaping @Sendable () async -> Void = {}) {
        self.duringRead = duringRead
        self.errorMessage = errorMessage
    }

    func start() async throws {}
    func stop() async {}

    func execute(operation: String, params _: [String: String]) async -> ChannelResult {
        if operation == "transport.get_state" {
            await duringRead()
            return .error(errorMessage)
        }
        return .error("unexpected operation: \(operation)")
    }

    func healthCheck() async -> ChannelHealth {
        .healthy(detail: "failing transport test channel")
    }
}

private func normalizedHealthJSON(_ text: String) throws -> [String: Any] {
    var json = try sharedParseJSON(text) as! [String: Any]

    if var cache = json["cache"] as? [String: Any] {
        cache.removeValue(forKey: "transport_age_sec")
        json["cache"] = cache
    }

    if var mcu = json["mcu"] as? [String: Any] {
        mcu.removeValue(forKey: "last_feedback_at")
        json["mcu"] = mcu
    }

    if var permissions = json["permissions"] as? [String: Any] {
        permissions.removeValue(forKey: "post_event_access")
        json["permissions"] = permissions
    }

    json.removeValue(forKey: "logic_pro_version")
    json.removeValue(forKey: "process")
    return json
}

@Test func testTracksResponseIncludesAutomation() async {
    let cache = StateCache()
    var track = TrackState(id: 0, name: "Vocals", type: .audio)
    track.automationMode = .touch
    await cache.updateTracks([track])
    let router = ChannelRouter()

    let result = try! await ResourceHandlers.read(uri: "logic://tracks", cache: cache, router: router)
    // v3.1.0 (T7) — tracks resource is wrapped in cache envelope.
    let envelope = try! sharedParseJSON(resourceText(result)) as! [String: Any]
    let json = envelope["data"] as! [[String: Any]]
    #expect(envelope.keys.contains("cache_age_sec"))
    #expect(envelope.keys.contains("fetched_at"))
    #expect(json.count == 1)
    #expect(json[0]["automationMode"] as? String == "touch")
}

@Test func testTracksResponseIncludesTrimAutomationMode() async {
    let cache = StateCache()
    var track = TrackState(id: 0, name: "Lead", type: .audio)
    track.automationMode = .trim
    await cache.updateTracks([track])

    let result = try! await ResourceHandlers.read(uri: "logic://tracks", cache: cache, router: ChannelRouter())
    let envelope = try! sharedParseJSON(resourceText(result)) as! [String: Any]
    let json = envelope["data"] as! [[String: Any]]
    #expect(json.count == 1)
    #expect(json[0]["automationMode"] as? String == "trim")
}

@Test func unreadPanDoesNotHideTheTrackOrClaimCenter() async throws {
    let cache = StateCache()
    var track = TrackState(id: 0, name: "Lead", type: .audio)
    track.panObserved = false
    await cache.updateTracks([track])
    let result = try await ResourceHandlers.read(uri: "logic://tracks", cache: cache, router: ChannelRouter())
    let envelope = try #require(sharedJSONObject(resourceText(result)))
    let rows = try #require(envelope["data"] as? [[String: Any]])
    let row = try #require(rows.first)
    #expect(row["name"] as? String == "Lead")
    #expect(row["pan"] == nil)
    let observed = try #require(row["panObserved"] as? Bool)
    #expect(!observed)
    let unread = try #require(envelope["pan_unread"] as? [String: Any])
    #expect(unread["track_indices"] as? [Int] == [0])
    #expect(unread["reason"] as? String == "slider_range_or_value_unavailable")
}

@Test func unavailablePreReadStillAllowsOwnedWindStopAfterPoll() async throws {
    let cache = StateCache()
    let router = ChannelRouter()
    let wind = TransportWindState()
    await wind.started()
    await router.register(FailingTransportStateChannel(errorMessage: "AX unavailable", duringRead: {
        await cache.updateTransport(TransportState())
    }))
    let result = await TransportDispatcher.handle(command: "stop", params: [:], router: router,
                                                  cache: cache, windState: wind)
    #expect(toolText(result).contains("transport_pre_read_unavailable"))
    #expect(toolText(result).contains("mcu_stop_result"))
}

@Test func testStopCannotAdoptAnotherProjectOnRetry() async {
    let cache = StateCache()
    let router = ChannelRouter()
    await router.register(LiveTransportStateChannel(isPlaying: true, isCycleEnabled: true, delayedStop: true))
    let result = await TransportDispatcher.handle(command: "stop", params: [:], router: router, cache: cache,
        sleep: { _ in await cache.advanceProjectEpoch() })
    #expect(toolText(result).contains("stale_snapshot"))
}

@Test func testTransportStopRejectsSupersededRead() async throws {
    let cache = StateCache()
    let router = ChannelRouter()
    await router.register(LiveTransportStateChannel(isPlaying: true, isCycleEnabled: true, duringRead: {
        await cache.advanceProjectEpoch()
    }))
    let result = await TransportDispatcher.handle(command: "stop", params: [:], router: router, cache: cache)
    #expect(toolText(result).contains("stale_snapshot"))
    let current = await cache.getTransport()
    #expect(current.tempo != 90.5)
}

@Test func testTransportStateResourceRejectsSupersededRead() async throws {
    for changeEpoch in [true, false] {
        let cache = StateCache()
        let router = ChannelRouter()
        await router.register(LiveTransportStateChannel(isCycleEnabled: true, duringRead: {
            if changeEpoch { await cache.advanceProjectEpoch() }
            else { await cache.updateTransport(TransportState()) }
        }))
        let result = try await ResourceHandlers.read(uri: "logic://transport/state", cache: cache, router: router)
        #expect(resourceText(result).contains("stale_snapshot"))
        let routed = await TransportDispatcher.liveTransportState(router: router, cache: cache)
        #expect(routed == nil)
        let current = await cache.getTransport()
        #expect(current.tempo != 90.5)
    }
}

@Test func testTransportStateResourceIncludesCachedFields() async {
    let cache = StateCache()
    var transport = TransportState()
    transport.isPlaying = true
    transport.isCycleEnabled = true
    transport.tempo = 128.5
    transport.position = "9.1.1.1"
    transport.positionReadback = .init(value: transport.position, observedComponents: TransportPositionComponent.allCases)
    transport.observedTempo = 128.5
    transport.observedCycleEnabled = true
    transport.lastUpdated = Date()
    transport.timePosition = "00:01:23.456"
    await cache.updateTransport(transport)
    await cache.updateDocumentState(true)
    let router = ChannelRouter()

    let result = try! await ResourceHandlers.read(uri: "logic://transport/state", cache: cache, router: router)
    let envelope = try! sharedParseJSON(resourceText(result)) as! [String: Any]
    // v3.1.1 (T-9) — unified envelope: {cache_age_sec, fetched_at, data: {state, has_document}}
    #expect(envelope["cache_age_sec"] != nil)
    #expect(envelope["fetched_at"] != nil)
    let json = envelope["data"] as! [String: Any]
    let state = json["state"] as! [String: Any]
    #expect((state["isPlaying"] as? Bool)!)
    #expect((state["isCycleEnabled"] as? Bool)!)
    #expect(state["tempo"] as? Double == 128.5)
    #expect(state["position"] as? String == "9.1.1.1")
    #expect(state["timePosition"] as? String == "00:01:23.456")
    #expect((json["has_document"] as? Bool)!)
}

@Test func testTransportStateResourceRefreshesLiveStateBeforeServingCache() async {
    let cache = StateCache()
    var staleTransport = TransportState()
    staleTransport.isPlaying = true
    staleTransport.tempo = 128.0
    staleTransport.isCycleEnabled = false
    await cache.updateTransport(staleTransport)
    await cache.updateDocumentState(true)

    let router = ChannelRouter()
    let channel = LiveTransportStateChannel(isPlaying: false, tempo: 90.5, isCycleEnabled: true)
    await router.register(channel)

    let result = try! await ResourceHandlers.read(uri: "logic://transport/state", cache: cache, router: router)
    let envelope = try! sharedParseJSON(resourceText(result)) as! [String: Any]
    let json = envelope["data"] as! [String: Any]
    let state = json["state"] as! [String: Any]

    #expect(await channel.executedOperations() == ["transport.get_state", "transport.get_tempo"])
    #expect(envelope["observed_tempo"] == nil, "the declined tempo read must not promote the model's tempo")
    #expect(envelope["acquisition"] as? String == "request")
    #expect(envelope["source"] as? String == "ax_live")
    #expect(!((state["isPlaying"] as? Bool)!))
    #expect(state["tempo"] as? Double == 90.5)
    #expect((state["isCycleEnabled"] as? Bool)!)
    let cached = await cache.getTransport()
    #expect(!(cached.isPlaying))
    #expect(cached.tempo == 90.5)
    #expect(cached.isCycleEnabled)
}

@Test func unreadTransportKeepsNewerSameProjectCache() async throws {
    let cache = StateCache()
    let router = ChannelRouter()
    await router.register(FailingTransportStateChannel(errorMessage: "AX unavailable", duringRead: {
        var state = TransportState()
        state.position = "42.1.1.1"
        state.positionReadback = .init(value: state.position, observedComponents: TransportPositionComponent.allCases)
        state.lastUpdated = Date()
        await cache.updateTransport(state)
    }))
    let result = try await ResourceHandlers.read(uri: "logic://transport/state", cache: cache, router: router)
    let envelope = try #require(sharedJSONObject(resourceText(result)))
    #expect(envelope["acquisition"] as? String == "cache")
    #expect(envelope["refresh_error"] != nil)
    let unverified = try #require(envelope["unverified"] as? Bool)
    #expect(unverified)
    #expect(resourceText(result).contains("42.1.1.1"))
}

@Test func testTransportStateResourceMarksCachedFallbackAsUnverifiedWhenLiveRefreshFails() async throws {
    let cache = StateCache()
    var staleTransport = TransportState()
    staleTransport.isPlaying = true
    staleTransport.isRecording = true
    staleTransport.position = "96.1.1.1"
    staleTransport.positionReadback = .init(value: staleTransport.position, observedComponents: TransportPositionComponent.allCases)
    staleTransport.lastUpdated = Date(timeIntervalSinceNow: -42)
    await cache.updateTransport(staleTransport)
    await cache.updateDocumentState(true)

    let router = ChannelRouter()
    let channel = FailingTransportStateChannel(errorMessage: HonestContract.encodeStateC(
        error: .elementNotFound,
        hint: "Cannot locate transport bar"
    ))
    await router.register(channel)

    let result = try! await ResourceHandlers.read(uri: "logic://transport/state", cache: cache, router: router)
    let envelope = try! sharedParseJSON(resourceText(result)) as! [String: Any]
    let json = envelope["data"] as! [String: Any]
    let state = json["state"] as! [String: Any]

    #expect(envelope["source"] as? String == "cache")
    #expect((envelope["unverified"] as? Bool)!)
    #expect((envelope["stale"] as? Bool)!)
    #expect(envelope["refresh_error"] as? String == "element_not_found")
    #expect(try #require(envelope["terminal"] as? Bool))
    #expect(try #require(envelope["terminal_scope"] as? String) == "mcp_request_only")
    #expect(!(try #require(envelope["human_intervention_required"] as? Bool)))
    #expect(try #require(envelope["human_intervention_requests"] as? Int) == 0)
    #expect(try #require(envelope["human_dependent_transitions"] as? Int) == 0)
    #expect(try #require(envelope["automatic_refresh_attempts_exhausted"] as? Bool))
    let recoveryHint = try #require(envelope["recovery_hint"] as? String)
    #expect(recoveryHint.contains("automatic live transport refresh terminated"))
    for request in ["focus", "dismiss", "retry", "refresh_cache", "manually"] {
        #expect(!recoveryHint.localizedCaseInsensitiveContains(request))
    }
    #expect((envelope["cache_age_sec"] as? Double ?? 0) > 0)
    #expect((state["isPlaying"] as? Bool)!)
    #expect((state["isRecording"] as? Bool)!)
    #expect(state["position"] as? String == "96.1.1.1")
}

@Test func testTransportStateResourceSignalsStaleAfterClose() async {
    let cache = StateCache()
    var transport = TransportState()
    transport.isPlaying = true
    transport.tempo = 128.5
    await cache.updateTransport(transport)
    await cache.updateDocumentState(true)
    await cache.updateDocumentState(false)  // document closed
    let router = ChannelRouter()

    let result = try! await ResourceHandlers.read(uri: "logic://transport/state", cache: cache, router: router)
    let envelope = try! sharedParseJSON(resourceText(result)) as! [String: Any]
    // After document close, cache.lastUpdated falls back to .distantPast (or similar
    // sentinel). The envelope helper collapses to cache_age_sec:null in that case.
    let json = envelope["data"] as! [String: Any]
    let state = json["state"] as! [String: Any]
    #expect(state["isPlaying"] == nil)
    #expect(state["tempo"] == nil)
    #expect(!((json["has_document"] as? Bool)!))
}

@Test func testMixerResponseIncludesMCUStatus() async {
    let cache = StateCache()
    var conn = MCUConnectionState()
    conn.isConnected = true
    conn.registeredAsDevice = true
    await cache.updateMCUConnection(conn)
    var strip = ChannelStripState(trackIndex: 0)
    strip.levelDB = "-6.0"
    await cache.updateChannelStrips([strip])
    let router = ChannelRouter()

    let result = try! await ResourceHandlers.read(uri: "logic://mixer", cache: cache, router: router)
    let json = try! sharedParseJSON(resourceText(result)) as! [String: Any]
    #expect((json["mcu_connected"] as? Bool)!)
    #expect((json["registered"] as? Bool)!)
    let strips = json["strips"] as? [[String: Any]]
    #expect(strips?.count == 1)
    #expect(strips?.first?["level_db"] as? String == "-6.0")
    #expect(strips?.first?["volume"] == nil)
}

@Test func testTrackResourceReturnsRequestedIndex() async {
    let cache = StateCache()
    await cache.updateTracks([
        TrackState(id: 0, name: "Kick", type: .audio),
        TrackState(id: 1, name: "Bass", type: .softwareInstrument, levelDB: "-∞"),
    ])
    let router = ChannelRouter()

    let result = try! await ResourceHandlers.read(uri: "logic://tracks/1", cache: cache, router: router)
    let json = try! sharedParseJSON(resourceText(result)) as! [String: Any]
    #expect(json["id"] as? Int == 1)
    #expect(json["name"] as? String == "Bass")
    #expect(json["type"] as? String == "software_instrument")
    #expect(json["level_db"] as? String == "-∞")
    #expect(json["volume"] == nil)
}

@Test func testTrackResourceRejectsMissingIndex() async throws {
    let cache = StateCache()
    await cache.updateTracks([TrackState(id: 0, name: "Kick", type: .audio)])
    let router = ChannelRouter()

    // #200: out-of-range indexed-template reads return a typed, classifiable
    // index_out_of_range body (with the requested index + available count) rather
    // than a raw JSON-RPC -32602.
    let result = try await ResourceHandlers.read(uri: "logic://tracks/99", cache: cache, router: router)
    let obj = sharedJSONObject(sharedResourceText(result))
    #expect(!((obj?["success"] as? Bool)!))
    #expect(obj?["error"] as? String == "index_out_of_range")
    #expect(obj?["requested_index"] as? Int == 99)
    #expect(obj?["available_count"] as? Int == 1)
}

@Test func testTracksAndProjectResourcesReturnEmptyDataWhenNoDocumentOpen() async throws {
    // Post-hardening: hasDocument gate was removed because the StatePoller's
    // view of "document open" can flap during normal Logic UI activity. When
    // hasDocument is false the cache returns its empty-state representation
    // (empty array / empty struct) — clients distinguish this from missing.
    let cache = StateCache()
    let router = ChannelRouter()
    await cache.updateDocumentState(false)

    let tracks = try await ResourceHandlers.read(uri: "logic://tracks", cache: cache, router: router)
    #expect((tracks.contents.first?.text?.contains("["))!)

    let project = try await ResourceHandlers.read(uri: "logic://project/info", cache: cache, router: router)
    #expect(project.contents.first?.text != nil)

    let mixer = try await ResourceHandlers.read(uri: "logic://mixer", cache: cache, router: router)
    #expect(mixer.contents.first?.text != nil)
}

@Test(processInspectionUnavailableInSandbox)
func testHealthResponseMCUFields() async {
    let cache = StateCache()
    var conn = MCUConnectionState()
    conn.isConnected = true
    conn.registeredAsDevice = false
    conn.lastFeedbackAt = Date()
    conn.portName = "LogicProMCP-MCU-Internal"
    await cache.updateMCUConnection(conn)
    let router = ChannelRouter()

    let result = await SystemDispatcher.handle(
        command: "health",
        params: [:],
        router: router,
        cache: cache,
        logicHealthObservation: { qualificationHealthObservation() }
    )
    let json = try! sharedParseJSON(toolText(result)) as! [String: Any]
    let mcu = (json["mcu"] as? [String: Any]) ?? [:]
    let connected = mcu["connected"] as? Bool
    let registered = mcu["registered_as_device"] as? Bool
    let portName = mcu["port_name"] as? String
    let lastFeedbackAt = mcu["last_feedback_at"] as? String
    #expect(connected!)
    #expect(!(registered!))
    #expect(portName == "LogicProMCP-MCU-Internal")
    #expect(lastFeedbackAt != nil)
}

@Test(processInspectionUnavailableInSandbox)
func testHealthResponseProcessFields() async {
    let cache = StateCache()
    let router = ChannelRouter()

    let result = await SystemDispatcher.handle(
        command: "health",
        params: [:],
        router: router,
        cache: cache,
        logicHealthObservation: { qualificationHealthObservation() }
    )
    let json = try! sharedParseJSON(toolText(result)) as! [String: Any]
    let process = (json["process"] as? [String: Any]) ?? [:]
    let memoryMB = process["memory_mb"] as? Double
    let cpuPercent = process["cpu_percent"] as? Double
    let cpuPercentStatus = process["cpu_percent_status"] as? String
    let cpuPercentUnits = process["cpu_percent_units"] as? String
    let cpuSampleWindowSec = process["cpu_sample_window_sec"] as? Double
    let uptimeSec = process["uptime_sec"] as? Int
    #expect((memoryMB ?? -1) >= 0)
    #expect((cpuPercent ?? -1) >= 0)
    #expect(["warming_up", "sampled"].contains(cpuPercentStatus ?? ""))
    #expect(cpuPercentUnits == "single_core_lifetime_average")
    #expect((cpuSampleWindowSec ?? -1) >= 0)
    #expect((uptimeSec ?? -1) >= 0)
}

/// 13.0.1, 12-29: with Logic stopped, health said `logic_pro_running: false` and `logic_pro_has_document: true`.
@Test(processInspectionUnavailableInSandbox)
func testHealthOfAStoppedLogicHasNoDocument() async throws {
    let result = await SystemDispatcher.handle(
        command: "health", params: [:], router: ChannelRouter(), cache: StateCache(),
        logicHealthObservation: {
            .init(running: false, version: "unknown", bundleID: "unknown", variant: .unknown, uiLocale: "unknown",
                  processMetadataResolved: false, variants: [])
        },
        projectChooserVisible: { false }
    )
    let json = try #require(sharedJSONObject(toolText(result)))
    let logicProRunning = try #require(json["logic_pro_running"] as? Bool)
    #expect(!logicProRunning)
    let logicProHasDocument = try #require(json["logic_pro_has_document"] as? Bool)
    #expect(!logicProHasDocument)
}

@Test(processInspectionUnavailableInSandbox)
func testHealthResponseIncludesExactProjectChooserObservation() async throws {
    let cache = StateCache()
    let router = ChannelRouter()
    let samples = ProjectChooserHealthSampleCounter()
    await cache.updateDocumentState(true)

    let result = await SystemDispatcher.handle(
        command: "health",
        params: [:],
        router: router,
        cache: cache,
        logicHealthObservation: { qualificationHealthObservation() },
        projectChooserVisible: { samples.observe() }
    )
    let json = try! sharedParseJSON(toolText(result)) as! [String: Any]
    let chooserVisible = try #require(json["logic_pro_project_chooser_visible"] as? Bool)
    let hasDocument = try #require(json["logic_pro_has_document"] as? Bool)
    #expect(chooserVisible)
    #expect(!hasDocument)
    #expect(samples.count == 1)
}

@Test(processInspectionUnavailableInSandbox)
func testHealthResponseOmitsRemovedExternalClickDependencySection() async throws {
    let cache = StateCache()
    let router = ChannelRouter()

    let result = await SystemDispatcher.handle(command: "health", params: [:], router: router, cache: cache)
    let json = try #require(sharedParseJSON(toolText(result)) as? [String: Any])
    #expect(json["dependencies"] == nil)
}

@Test func testMixerResponseIncludesPluginParams() async {
    let cache = StateCache()
    var strip = ChannelStripState(trackIndex: 0)
    strip.plugins = [PluginSlotState(index: 0, name: "Channel EQ", isBypassed: false)]
    await cache.updateChannelStrips([strip])
    let router = ChannelRouter()

    let result = try! await ResourceHandlers.read(uri: "logic://mixer", cache: cache, router: router)
    let json = try! sharedParseJSON(resourceText(result)) as! [String: Any]
    let strips = (json["strips"] as? [[String: Any]]) ?? []
    let firstStrip = strips.first ?? [:]
    let plugins = (firstStrip["plugins"] as? [[String: Any]]) ?? []
    let firstPlugin = plugins.first ?? [:]
    let pluginName = firstPlugin["name"] as? String
    #expect(plugins.count == 1)
    #expect(pluginName == "Channel EQ")
}

@Test func testProjectInfoResourceIncludesMetadata() async {
    let cache = StateCache()
    var project = ProjectInfo()
    project.name = "Commercial Mix"
    project.sampleRate = 48000
    project.trackCount = 42
    project.filePath = "/tmp/commercial.logicx"
    await cache.updateProject(project)
    let router = ChannelRouter()

    // This is a cache-envelope unit test. Do not let an unrelated project open
    // in the host Logic process contradict the synthetic /tmp fixture path.
    let result = try! await ResourceHandlers.read(uri: "logic://project/info", cache: cache,
        router: router, fileReader: .unavailable)
    let envelope = try! sharedParseJSON(resourceText(result)) as! [String: Any]
    // v3.1.8 (Issue #7) — readProjectInfo now wraps in cache envelope. The
    // ProjectInfo body lives inside `data`. `source` is "ax_live" because the
    // cache was just written.
    let json = envelope["data"] as! [String: Any]
    #expect(json["name"] as? String == "Commercial Mix")
    #expect(json["sampleRate"] as? Int == 48000)
    #expect(json["bitDepth"] == nil)
    #expect(json["trackCount"] as? Int == 42)
    #expect(json["filePath"] as? String == "/tmp/commercial.logicx")
    #expect(envelope["source"] != nil)
}

@Test func testMIDIPortsResourcePassesThroughRouterListing() async throws {
    let cache = StateCache()
    let router = ChannelRouter()
    let coreMIDI = MockChannel(id: .coreMIDI)
    await router.register(coreMIDI)

    let result = try! await ResourceHandlers.read(uri: "logic://midi/ports", cache: cache, router: router)

    let json = try! sharedParseJSON(resourceText(result)) as! [String: Any]
    #expect(json["message"] as? String == "Mock: midi.list_ports")
    let ops = await coreMIDI.executedOps
    try #require(ops.count == 1)
    #expect(ops[0].0 == "midi.list_ports")
}

@Test(processInspectionUnavailableInSandbox)
func testHealthResponseMCUDisconnected() async {
    let cache = StateCache()
    let router = ChannelRouter()
    let result = await SystemDispatcher.handle(command: "health", params: [:], router: router, cache: cache)
    let json = try! sharedParseJSON(toolText(result)) as! [String: Any]
    let mcu = (json["mcu"] as? [String: Any]) ?? [:]
    let connected = mcu["connected"] as? Bool
    let registered = mcu["registered_as_device"] as? Bool
    #expect(!(connected!))
    #expect(!(registered!))
}

@Test func testMCUDisplayState() async {
    let cache = StateCache()
    await cache.updateMCUDisplayRow(upper: true, text: "Vocals", offset: 0)
    let display = await cache.getMCUDisplay()
    #expect(display.upperRow.hasPrefix("Vocals"))
}

@Test(arguments: ["self", "inherited", "unavailable"], [true, false])
func test1655HealthSerializesMeasuredPermissions(_ context: String, granted: Bool) async throws {
    let path = "/opt/homebrew/Cellar/logic-pro-mcp/private-sentinel/bin/LogicProMCP"
    let principal = TCCResponsibility.principal(
        selfPID: 42, responsiblePID: { pid in context == "unavailable" ? nil : (context == "self" ? pid : 43) },
        pathForPID: { _ in path })
    let response = await SystemDispatcher.handle(
        command: "health", params: [:], router: ChannelRouter(), cache: StateCache(),
        healthPermissions: {
            var snapshot = PermissionChecker.PermissionStatus(
                accessibility: !granted, automationLogicPro: !granted, postEventAccess: granted)
            snapshot.principal = principal
            return snapshot
        },
        logicHealthObservation: { qualificationHealthObservation() }, projectChooserVisible: { false })
    let text = toolText(response)
    let body = try #require(try sharedParseJSON(text) as? [String: Any])
    let permissions = try #require(body["permissions"] as? [String: Any])
    let postEvent = try #require(permissions["post_event_access"] as? Bool)
    if granted { #expect(postEvent) } else { #expect(!postEvent) }
    #expect(!text.contains("private-sentinel"))
    if context == "unavailable" {
        #expect(permissions["tcc_principal"] == nil)
        #expect(permissions["tcc_principal_is_self"] == nil)
        #expect(permissions["tcc_principal_summary"] == nil)
    } else {
        let measured = try #require(principal)
        let isSelf = try #require(permissions["tcc_principal_is_self"] as? Bool)
        if context == "self" { #expect(isSelf) } else { #expect(!isSelf) }
        #expect(permissions["tcc_principal"] as? String == measured.displayName)
        #expect(permissions["tcc_principal_summary"] as? String == measured.summaryLine)
    }
}

@Test(processInspectionUnavailableInSandbox)
func testHealthResponseFullSchema() async throws {
    let cache = StateCache()
    let router = ChannelRouter()
    let mockChannel = MockChannel(id: .mcu)
    await router.register(mockChannel)

    let result = await SystemDispatcher.handle(
        command: "health",
        params: [:],
        router: router,
        cache: cache,
        logicHealthObservation: { qualificationHealthObservation() }
    )
    let json = try! sharedParseJSON(toolText(result)) as! [String: Any]
    _ = try #require(json["logic_pro_running"] as? Bool)
    #expect(json["logic_pro_version"] as? String != nil)
    #expect(json["logic_pro_bundle_id"] as? String != nil)
    #expect(json["logic_pro_bundle_id"] as? String == LogicProVariant.desktop.bundleID)
    #expect(json["logic_pro_variant"] as? String == "desktop")
    #expect(json["logic_pro_ui_locale"] as? String == "ko-KR")
    let variants = json["logic_pro_variants"] as? [[String: Any]]
    #expect(variants?.count == 2)
    let desktopRunning = try #require(variants?.first(where: { $0["variant"] as? String == "desktop" })?["running"] as? Bool)
    #expect(desktopRunning)
    let creatorInstalled = try #require(variants?.first(where: { $0["variant"] as? String == "creator_studio" })?["installed"] as? Bool)
    #expect(!creatorInstalled)
    _ = try #require(json["process_metadata_resolved"] as? Bool)
    #expect(json["mcu"] as? [String: Any] != nil)
    #expect(json["channels"] as? [[String: Any]] != nil)
    #expect(json["cache"] as? [String: Any] != nil)
    let permissions = json["permissions"] as? [String: Any]
    #expect(permissions != nil)
    #expect(permissions?["accessibility_status"] as? String != nil)
    #expect(permissions?["automation_status"] as? String != nil)
    _ = try #require(permissions?["automation_verifiable"] as? Bool)
    #expect(permissions?["automation_granted"] == nil || permissions?["automation_granted"] as? Bool != nil)
    #expect(json["process"] as? [String: Any] != nil)
}

@Test(processInspectionUnavailableInSandbox)
func testHealthResponseExposesChannelVerificationStatus() async {
    let cache = StateCache()
    let router = ChannelRouter()
    await router.register(MockChannel(id: .midiKeyCommands, healthOverride: .healthy(
        detail: "Preset installation is not verifiable programmatically",
        verificationStatus: .unattendedUnavailable
    )))
    await router.register(MockChannel(id: .scripter, healthOverride: .healthy(
        detail: "Scripter insertion is not verifiable programmatically",
        verificationStatus: .unattendedUnavailable
    )))

    let result = await SystemDispatcher.handle(command: "health", params: [:], router: router, cache: cache)
    let json = try! sharedParseJSON(toolText(result)) as! [String: Any]
    let channels = (json["channels"] as? [[String: Any]]) ?? []
    let byName: [String: [String: Any]] = Dictionary(uniqueKeysWithValues: channels.compactMap { entry in
        guard let name = entry["channel"] as? String else { return nil }
        return (name, entry)
    })

    #expect(byName["MIDIKeyCommands"]?["verification_status"] as? String == "unattended_unavailable")
    #expect(!((byName["MIDIKeyCommands"]?["ready"] as? Bool)!))
    #expect(byName["Scripter"]?["verification_status"] as? String == "unattended_unavailable")
    #expect(!((byName["Scripter"]?["ready"] as? Bool)!))
}

@Test func channelVerificationStatusHasNoManualFallbackState() {
    #expect(ChannelVerificationStatus(rawValue: "manual_validation_required") == nil)
}

@Test(processInspectionUnavailableInSandbox)
func testSystemHealthToolMatchesResource() async {
    let cache = StateCache()
    let router = ChannelRouter()
    let mockChannel = MockChannel(id: .mcu)
    await router.register(mockChannel)

    let toolResult = await SystemDispatcher.handle(command: "health", params: [:], router: router, cache: cache)
    let resourceResult = try! await ResourceHandlers.read(uri: "logic://system/health", cache: cache, router: router)
    let toolJSON = try! normalizedHealthJSON(toolText(toolResult))
    let resourceJSON = try! normalizedHealthJSON(resourceText(resourceResult))
    #expect(toolJSON as NSDictionary == resourceJSON as NSDictionary)
}

@Test func testResourceHandlersRejectUnknownURI() async {
    let cache = StateCache()
    let router = ChannelRouter()

    await #expect(throws: MCPError.self) {
        try await ResourceHandlers.read(uri: "logic://unknown/resource", cache: cache, router: router)
    }
}

@Test func singleTrackWaitsForPopulationAndSharesListEvidence() async throws {
    let cache = StateCache()
    let registry = TargetRegistry()
    let router = ChannelRouter()
    try await FeatureFlags.withAdr002TargetRefForTests(true) {
        let single = try await ResourceHandlers.read(uri: "logic://tracks/0", cache: cache, router: router,
            targetRegistry: registry, populateColdTracks: {
                await cache.updateTracks([TrackState(id: 0, name: "Bass", type: .audio)])
            })
        let list = try await ResourceHandlers.read(uri: "logic://tracks", cache: cache, router: router,
            targetRegistry: registry)
        let row = try #require(sharedJSONObject(sharedResourceText(single)))
        let envelope = try #require(sharedJSONObject(sharedResourceText(list)))
        let rows = try #require(envelope["data"] as? [[String: Any]])
        let first = try #require(rows.first)
        #expect(row["data"] == nil)
        #expect(row["track_ref"] as? String != nil)
        #expect(row["cache_age_sec"] as? Double != nil)
        for (key, value) in first { #expect((value as? NSObject) == (row[key] as? NSObject)) }
        for key in ["fetched_at", "source", "readable", "ax_occluded"] {
            let value = try #require(envelope[key] as? NSObject)
            #expect(value == (row[key] as? NSObject))
        }
        let version = await cache.currentVersion(for: .tracks)
        _ = await cache.deferUnidentifiedRail(ifCurrent: version, ambiguous: true)
        let stale = try await ResourceHandlers.read(uri: "logic://tracks/0", cache: cache, router: router)
        #expect(sharedJSONObject(sharedResourceText(stale))?["error"] as? String == "stale_snapshot")
    }
}
