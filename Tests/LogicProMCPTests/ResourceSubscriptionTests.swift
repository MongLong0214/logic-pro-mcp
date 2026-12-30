import Foundation
import MCP
import Testing
@testable import LogicProMCP

private actor ResourceNotificationSink {
    private var uris: [String] = []

    func send(uri: String) {
        uris.append(uri)
    }

    func snapshot() -> [String] {
        uris
    }

    func reset() {
        uris.removeAll()
    }
}

private func resourceResult(_ text: String, uri: String) -> ReadResource.Result {
    ReadResource.Result(contents: [.text(text, uri: uri, mimeType: "application/json")])
}

private final class ReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() async { lock.withLock { value += 1 } }
    func countNow() -> Int { lock.withLock { value } }
}

@Suite("ResourceSubscription")
struct ResourceSubscriptionTests {
    @Test("subscription_registry_add_remove_cleanup")
    func subscriptionRegistryAddRemoveCleanup() async throws {
        let registry = ResourceSubscriptionRegistry()

        try await registry.subscribe(uri: "logic://tracks")
        #expect(await registry.contains(uri: "logic://tracks"))

        try await registry.unsubscribe(uri: "logic://tracks")
        #expect(!(await registry.contains(uri: "logic://tracks")))

        try await registry.subscribe(uri: "logic://mixer")
        await registry.clear()
        #expect((await registry.subscribedURIs()).isEmpty)
    }

    @Test("unchanged_poll_emits_no_notification")
    func unchangedPollEmitsNoNotification() async throws {
        let registry = ResourceSubscriptionRegistry()
        let notifier = ResourceUpdateNotifier(registry: registry)
        let sink = ResourceNotificationSink()
        let cache = StateCache()
        let router = ChannelRouter()

        try await registry.subscribe(uri: "logic://tracks")
        await cache.updateTracks([TrackState(id: 0, name: "Kick", type: .audio)])
        await notifier.publishChangedResources(cacheKeys: [.tracks], cache: cache, router: router) { uri in
            await sink.send(uri: uri)
        }
        await sink.reset()

        await cache.updateTracks([TrackState(id: 0, name: "Kick", type: .audio)])
        await notifier.publishChangedResources(cacheKeys: [.tracks], cache: cache, router: router) { uri in
            await sink.send(uri: uri)
        }

        #expect(await sink.snapshot() == [])
    }

    @Test("changed_payload_emits_single_coalesced_notification")
    func changedPayloadEmitsSingleCoalescedNotification() async throws {
        let registry = ResourceSubscriptionRegistry()
        let notifier = ResourceUpdateNotifier(registry: registry)
        let sink = ResourceNotificationSink()
        let cache = StateCache()
        let router = ChannelRouter()

        try await registry.subscribe(uri: "logic://tracks")
        await cache.updateTracks([TrackState(id: 0, name: "Kick", type: .audio)])
        await notifier.publishChangedResources(cacheKeys: [.tracks], cache: cache, router: router) { uri in
            await sink.send(uri: uri)
        }
        await sink.reset()

        await cache.updateTracks([
            TrackState(id: 0, name: "Kick", type: .audio),
            TrackState(id: 1, name: "Bass", type: .audio),
        ])
        await notifier.publishChangedResources(cacheKeys: [.tracks, .tracks], cache: cache, router: router) { uri in
            await sink.send(uri: uri)
        }

        #expect(await sink.snapshot() == ["logic://tracks"])
    }

    @Test("volatile_fields_excluded_from_change_hash")
    func volatileFieldsExcludedFromChangeHash() throws {
        let first = #"{"cache_age_sec":0.01,"fetched_at":"2026-07-07T00:00:00Z","ax_occluded":false,"data":{"tracks":[{"id":0,"name":"Kick","fetched_at":"2026-07-07T00:00:00Z"}]}}"#
        let second = #"{"cache_age_sec":99.9,"fetched_at":"2026-07-07T00:01:39Z","ax_occluded":true,"data":{"tracks":[{"id":0,"name":"Kick","fetched_at":"2026-07-07T00:01:39Z"}]}}"#

        #expect(try ResourceContentHasher.stableDataHash(fromResourceText: first) == ResourceContentHasher.stableDataHash(fromResourceText: second))
    }

    @Test("audit_fallback_volatile_fields_excluded_from_change_hash")
    func auditFallbackVolatileFieldsExcludedFromChangeHash() throws {
        let first = #"{"schema":"logic_pro_mcp_project_audit.v1","generated_at":"2026-07-07T00:00:00Z","status":"degraded","project":{"name":"Song"},"findings":[{"id":"external_midi","severity":"warn"}]}"#
        let second = #"{"schema":"logic_pro_mcp_project_audit.v1","generated_at":"2026-07-07T00:01:39Z","status":"degraded","project":{"name":"Song"},"findings":[{"id":"external_midi","severity":"warn"}]}"#
        let changed = #"{"schema":"logic_pro_mcp_project_audit.v1","generated_at":"2026-07-07T00:01:39Z","status":"ok","project":{"name":"Song"},"findings":[]}"#

        #expect(try ResourceContentHasher.stableDataHash(fromResourceText: first) == ResourceContentHasher.stableDataHash(fromResourceText: second))
        #expect(try ResourceContentHasher.stableDataHash(fromResourceText: first) != ResourceContentHasher.stableDataHash(fromResourceText: changed))
    }

    @Test("mixer_fallback_volatile_fields_excluded_from_change_hash")
    func mixerFallbackVolatileFieldsExcludedFromChangeHash() throws {
        let first = #"{"cache_age_sec":0.1,"data_source":"ax_poll","fetched_at":"2026-07-07T00:00:00Z","mcu_last_feedback_age_ms":10,"strips":[{"trackIndex":0,"name":"Kick","level_db":"-12.0","cache_age_sec":0.2,"mcu_last_feedback_age_ms":11}]}"#
        let second = #"{"cache_age_sec":99.9,"data_source":"ax_poll","fetched_at":"2026-07-07T00:01:39Z","mcu_last_feedback_age_ms":500,"strips":[{"trackIndex":0,"name":"Kick","level_db":"-12.0","cache_age_sec":30.0,"mcu_last_feedback_age_ms":600}]}"#
        let changed = #"{"cache_age_sec":99.9,"data_source":"ax_poll","fetched_at":"2026-07-07T00:01:39Z","mcu_last_feedback_age_ms":500,"strips":[{"trackIndex":0,"name":"Kick","level_db":"-8.0","cache_age_sec":30.0,"mcu_last_feedback_age_ms":600}]}"#

        #expect(try ResourceContentHasher.stableDataHash(fromResourceText: first) == ResourceContentHasher.stableDataHash(fromResourceText: second))
        #expect(try ResourceContentHasher.stableDataHash(fromResourceText: first) != ResourceContentHasher.stableDataHash(fromResourceText: changed))
    }

    /// #1079 review R3: publishing reads each subscribed resource back from Logic, and a background
    /// cycle must not start such a read once the user is editing. The stop is asked before each
    /// read; after the first read it answers true, so the second resource is not read and the
    /// publication reports that it stopped. Mutation this kills: the stop not asked. The control is
    /// the same publication with a stop that never answers true.
    @Test("a publication stops before the next resource read once told to, and says so")
    func aPublicationStopsBeforeTheNextRead() async throws {
        for stopAfterFirst in [true, false] {
            let registry = ResourceSubscriptionRegistry()
            let notifier = ResourceUpdateNotifier(registry: registry)
            try await registry.subscribe(uri: "logic://tracks")
            try await registry.subscribe(uri: "logic://project/info")
            let reads = ReadCounter()
            let completed = await notifier.publishChangedResources(
                cacheKeys: [.tracks, .project],
                cache: StateCache(),
                router: ChannelRouter(),
                readResource: { uri, _, _ in
                    await reads.bump()
                    return resourceResult(#"{"data":{}}"#, uri: uri)
                },
                stopBeforeEachRead: { stopAfterFirst && reads.countNow() >= 1 }
            ) { _ in }
            if stopAfterFirst {
                #expect(reads.countNow() == 1, "read \(reads.countNow()) resources after the stop")
                #expect(!completed)
            } else {
                #expect(reads.countNow() == 2)
                #expect(completed)
            }
        }
    }

    /// Supplementary review S-03: one witness per check. Editing already on before the first read:
    /// nothing is read or notified (kills the pre-read check removed). Editing that begins during
    /// a read: that resource is not notified, and its content is not remembered, so a later
    /// publication notifies it (kills the post-read check removed). Editing that begins while a
    /// notification is sent: the next resource is not read (kills the pre-read check removed,
    /// since the post-read one alone lets the read happen).
    @Test("each of the notifier's two stop checks has its own witness")
    func eachStopCheckHasItsOwnWitness() async throws {
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var on = false
            func set() { lock.withLock { on = true } }
            var value: Bool { lock.withLock { on } }
        }
        let payload = #"{"data":{}}"#
        func setUp() async throws -> (ResourceSubscriptionRegistry, ResourceUpdateNotifier) {
            let registry = ResourceSubscriptionRegistry()
            try await registry.subscribe(uri: "logic://tracks")
            try await registry.subscribe(uri: "logic://project/info")
            return (registry, ResourceUpdateNotifier(registry: registry))
        }

        // Editing before the first read.
        do {
            let (_, notifier) = try await setUp()
            let reads = ReadCounter()
            let sink = ResourceNotificationSink()
            let completed = await notifier.publishChangedResources(
                cacheKeys: [.tracks], cache: StateCache(), router: ChannelRouter(),
                readResource: { uri, _, _ in await reads.bump(); return resourceResult(payload, uri: uri) },
                stopBeforeEachRead: { true }
            ) { uri in await sink.send(uri: uri) }
            #expect(reads.countNow() == 0, "read \(reads.countNow()) resources with editing already on")
            #expect(!completed)
            #expect(await sink.snapshot().isEmpty)
        }

        // Editing that begins during the first read.
        do {
            let (_, notifier) = try await setUp()
            let editing = Flag()
            let sink = ResourceNotificationSink()
            let completed = await notifier.publishChangedResources(
                cacheKeys: [.tracks], cache: StateCache(), router: ChannelRouter(),
                readResource: { uri, _, _ in editing.set(); return resourceResult(payload, uri: uri) },
                stopBeforeEachRead: { editing.value }
            ) { uri in await sink.send(uri: uri) }
            #expect(!completed)
            #expect(await sink.snapshot().isEmpty, "a resource read while editing began was notified")
            // Its content was not remembered: the same content is notified once nobody is editing.
            _ = await notifier.publishChangedResources(
                cacheKeys: [.tracks], cache: StateCache(), router: ChannelRouter(),
                readResource: { uri, _, _ in resourceResult(payload, uri: uri) },
                stopBeforeEachRead: { false }
            ) { uri in await sink.send(uri: uri) }
            #expect(await sink.snapshot().count == 2, "the cut-short read's content was remembered as published")
        }

        // Editing that begins while the first notification is sent.
        do {
            let (_, notifier) = try await setUp()
            let editing = Flag()
            let reads = ReadCounter()
            let completed = await notifier.publishChangedResources(
                cacheKeys: [.tracks], cache: StateCache(), router: ChannelRouter(),
                readResource: { uri, _, _ in await reads.bump(); return resourceResult(payload, uri: uri) },
                stopBeforeEachRead: { editing.value }
            ) { _ in editing.set() }
            #expect(reads.countNow() == 1, "read \(reads.countNow()) resources; the second began after editing did")
            #expect(!completed)
        }
    }

    @Test("a read for a notification does not move the project that close and save act on")
    func publishingKeepsTheSessionProject() async throws {
        let registry = ResourceSubscriptionRegistry(), cache = StateCache(), router = ChannelRouter()
        try await registry.subscribe(uri: "logic://project/info")
        await cache.updateProject(ProjectInfo(name: "B", filePath: "/Volumes/lpm/B.logicx"))
        await cache.setSessionProject("/Volumes/lpm/A.logicx")
        await ResourceUpdateNotifier(registry: registry).publishChangedResources(
            cacheKeys: [.project], cache: cache, router: router) { _ in }
        #expect(await cache.sessionProject == "/Volumes/lpm/A.logicx")
    }

    @Test("unsubscribe_during_read_suppresses_notify_and_hash_update")
    func unsubscribeDuringReadSuppressesNotifyAndHashUpdate() async throws {
        let registry = ResourceSubscriptionRegistry()
        let notifier = ResourceUpdateNotifier(registry: registry)
        let sink = ResourceNotificationSink()
        let cache = StateCache()
        let router = ChannelRouter()
        let payload = #"{"data":{"tracks":[{"id":0,"name":"Kick"}]}}"#

        try await registry.subscribe(uri: "logic://tracks")
        await notifier.publishChangedResources(
            cacheKeys: [.tracks],
            cache: cache,
            router: router,
            readResource: { uri, _, _ in
                try await registry.unsubscribe(uri: uri)
                return resourceResult(payload, uri: uri)
            }
        ) { uri in
            await sink.send(uri: uri)
        }

        #expect(await sink.snapshot() == [])

        try await registry.subscribe(uri: "logic://tracks")
        await notifier.publishChangedResources(
            cacheKeys: [.tracks],
            cache: cache,
            router: router,
            readResource: { uri, _, _ in resourceResult(payload, uri: uri) }
        ) { uri in
            await sink.send(uri: uri)
        }

        #expect(await sink.snapshot() == ["logic://tracks"])
    }

    @Test("initialize_subscribe_change_emits_resource_updated_frame")
    func initializeSubscribeChangeEmitsResourceUpdatedFrame() async throws {
        let server = LogicProServer(pollerRuntime: .fastTest)
        let transport = MCPProtocolProbeTransport()
        try await server.startProtocolProbe(transport: transport)
        defer { Task { await server.stopProtocolProbe() } }

        await transport.queueJSON(probeInitializeFrame(id: 1))
        _ = try await waitForProbeResponse(transport, id: 1)

        await transport.queueJSON(probeRequestFrame(
            id: 2,
            method: "resources/subscribe",
            params: #"{"uri":"logic://tracks"}"#
        ))
        _ = try await waitForProbeResponse(transport, id: 2)

        await server.replaceTracksForTesting([TrackState(id: 0, name: "Kick", type: .audio)])
        await server.publishResourceChangesForTesting([.tracks])

        let notification = try await waitForProbeNotification(
            transport,
            method: "notifications/resources/updated"
        )
        let params = try #require(notification["params"] as? [String: Any])
        #expect(params["uri"] as? String == "logic://tracks")
    }
}

@Test func everyPublishedResourceComparesRealReadsAgainstItsBaseline() async throws {
    let registry = ResourceSubscriptionRegistry()
    let notifier = ResourceUpdateNotifier(registry: registry)
    let cache = StateCache()
    let router = ChannelRouter()
    let sink = ResourceNotificationSink()
    let uris = ["transport/state", "project/info", "tracks", "tracks/0", "mixer", "mixer/0",
                "markers", "project/audit", "project/cleanup-plan"].map { "logic://" + $0 }
    let keys: [ResourceCacheKey] = [.transport, .project, .tracks, .mixer, .markers]
    await cache.updateDocumentState(true)
    await cache.updateProject(ProjectInfo(name: "Song", lastUpdated: Date()))
    await cache.updateTracks([TrackState(id: 0, name: "Bass", type: .audio)])
    await cache.updateChannelStrips([ChannelStripState(trackIndex: 0, levelDB: "-3.0")])
    await cache.updateTransport(TransportState(lastUpdated: Date()))
    await cache.updateMarkers([])
    for uri in uris {
        try await registry.subscribe(uri: uri) {
            try await ResourceHandlers.read(uri: uri, cache: cache, router: router, countsAsAccess: false)
        }
    }
    for _ in 0..<2 {
        await notifier.publishChangedResources(cacheKeys: keys, cache: cache, router: router) {
            await sink.send(uri: $0)
        }
    }
    #expect(await sink.snapshot() == [])
    await cache.updateProject(ProjectInfo(name: "Song", tempo: 97, lastUpdated: Date()))
    await cache.updateTracks([TrackState(id: 0, name: "Kick", type: .audio), TrackState(id: 1, name: "Kick", type: .audio)])
    await cache.updateChannelStrips([ChannelStripState(trackIndex: 0, levelDB: "-6.0")])
    await cache.updateTransport(TransportState(isPlaying: true, lastUpdated: Date()))
    await cache.updateMarkers([MarkerState(id: 1, name: "Verse", position: "1.1.1.1", positionSource: .parser)])
    for _ in 0..<2 {
        await notifier.publishChangedResources(cacheKeys: keys, cache: cache, router: router) {
            await sink.send(uri: $0)
        }
    }
    #expect(await sink.snapshot() == uris.sorted())
}

@Test func resourcesWithoutPollersRefuseSubscriptions() async throws {
    let registry = ResourceSubscriptionRegistry()
    let published: Set<String> = ["transport/state", "project/info", "tracks", "mixer", "markers",
                                  "project/audit", "project/cleanup-plan"]
    let silent = ResourceProvider.resources.map(\.uri).filter { !published.contains(String($0.dropFirst(8))) }
    for uri in silent + ["logic://tracks/0/regions", "logic://mixer/x", "logic://tracks/{index}"] {
        await #expect(throws: MCPError.self) { try await registry.subscribe(uri: uri) }
    }
}

@Test func subscriptionKeepsNestedInputNamesAndDropsOnlyReadingMetadata() throws {
    let initial = #"{"data":{"source":"cache","lastUpdated":1,"lastSavedAgeSec":2,"data_source":"cache","observed_at_unix":1,"acquisition":"cache","osc_echo":{},"graph":{"snapshot_id":"a","source":"Input 1"}}}"#
    let next = #"{"data":{"source":"ax_live","graph":{"snapshot_id":"b","source":"Input 1"}}}"#
    let changed = next.replacingOccurrences(of: "Input 1", with: "Input 2")
    let hash = try ResourceContentHasher.stableDataHash(fromResourceText: initial)
    #expect(try ResourceContentHasher.stableDataHash(fromResourceText: next) == hash)
    #expect(try ResourceContentHasher.stableDataHash(fromResourceText: changed) != hash)
}

@Test func failedBaselineAndResubscriptionNotifyOnFirstPublication() async throws {
    let registry = ResourceSubscriptionRegistry()
    let notifier = ResourceUpdateNotifier(registry: registry)
    let cache = StateCache()
    let router = ChannelRouter()
    let sink = ResourceNotificationSink()
    let uri = "logic://tracks"
    try await registry.subscribe(uri: uri) {
        try await ResourceHandlers.read(uri: uri, cache: cache, router: router)
    }
    await cache.updateTracks([TrackState(id: 0, name: "Bass", type: .audio)])
    await notifier.publishChangedResources(cacheKeys: [.tracks], cache: cache, router: router) { await sink.send(uri: $0) }
    try await registry.unsubscribe(uri: uri)
    try await registry.subscribe(uri: uri) { throw MCPError.internalError("failed") }
    await notifier.publishChangedResources(cacheKeys: [.tracks], cache: cache, router: router) { await sink.send(uri: $0) }
    #expect(await sink.snapshot() == [uri, uri])
}

@Test func failedTransportPublicationKeepsGoodBaseline() async throws {
    let registry = ResourceSubscriptionRegistry(), sink = ResourceNotificationSink()
    let notifier = ResourceUpdateNotifier(registry: registry)
    let uri = "logic://transport/state"
    let good = #"{"data":{"tempo":120}}"#
    try await registry.subscribe(uri: uri) {
        .init(contents: [.text(good, uri: uri, mimeType: "application/json")])
    }
    for body in [HonestContract.encodeStateC(error: .staleSnapshot), good, #"{"data":{"tempo":90}}"#] {
        await notifier.publishChangedResources(cacheKeys: [.transport], cache: StateCache(), router: ChannelRouter(),
            readResource: { _, _, _ in .init(contents: [.text(body, uri: uri, mimeType: "application/json")]) },
            notify: { await sink.send(uri: $0) })
    }
    #expect(await sink.snapshot() == [uri])
}
