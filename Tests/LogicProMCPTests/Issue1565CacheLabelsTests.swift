import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #1565 retest on 3.20.1 (issue comment 7282600504, sections 2-4). Values are the reporter's
/// measurements: `logic://tracks` answered `source: ax_live` with one `fetched_at` and
/// `cache_age_sec` 8.03 then 53.04; `system/health` answered `transport_age_sec: 63931819894.4`
/// on a never-populated transport cache; Logic read 3.4 % before a transport read and the timeout
/// reply sampled 102.9 % while the server's own read ran.
@Suite("#1565 cache labels, empty ages and CPU baseline", .serialized)
struct Issue1565CacheLabelsTests {
    private func fileReader() -> LogicProjectFileReader.Runtime {
        .init(
            currentDocumentPath: { nil },
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            readPlistData: { _ in nil },
            mtime: { _ in nil },
            sleep: { _ in }
        )
    }

    private func body(_ result: ReadResource.Result) throws -> [String: Any] {
        try #require(sharedJSONObject(sharedResourceText(result)))
    }

    /// Past the 5 s bound a cached answer is older than any live read would be.
    private static let pastLiveBound: Duration = .milliseconds(5_300)

    @Test("tracks and markers older than the live bound are labelled cache, and tracks refresh once")
    func staleCachedSnapshotsAreNotLabelledLive() async throws {
        let cache = StateCache()
        await cache.updateTracks([
            TrackState(id: 0, name: "Drums", type: .audio),
            TrackState(id: 1, name: "Bass", type: .audio),
        ])
        await cache.updateMarkers([MarkerState(id: 0, name: "Verse", position: "1 1 1 1")])
        try await Task.sleep(for: Self.pastLiveBound)

        let refreshes = RefreshCounter()
        let tracks = try body(await ResourceHandlers.read(
            uri: "logic://tracks", cache: cache, router: ChannelRouter(),
            fileReader: fileReader(), populateColdTracks: { await refreshes.bump() }
        ))
        // The read asks for a live refresh instead of replaying the old snapshot (3.20.1: zero).
        #expect(await refreshes.value == 1)
        // The refresh produced nothing new, so the answer is the old snapshot and says so.
        #expect(tracks["source"] as? String == "cache")
        #expect((tracks["cache_age_sec"] as? Double ?? 0) > 5)
        // The rows were still observed live once; their identities stay usable.
        let tracksReadable = try #require(tracks["readable"] as? Bool)
        #expect(tracksReadable)

        let markers = try body(await ResourceHandlers.read(
            uri: "logic://markers", cache: cache, router: ChannelRouter(), fileReader: fileReader()
        ))
        #expect(markers["source"] as? String == "cache")
        let markersReadable = try #require(markers["readable"] as? Bool)
        #expect(markersReadable)
    }

    @Test("a stale tracks read that gets a live refresh answers ax_live with the new fetch")
    func staleTracksReadRefreshes() async throws {
        let cache = StateCache()
        await cache.updateTracks([TrackState(id: 0, name: "Drums", type: .audio)])
        let first = await cache.tracksFetchedAt
        try await Task.sleep(for: Self.pastLiveBound)

        let tracks = try body(await ResourceHandlers.read(
            uri: "logic://tracks", cache: cache, router: ChannelRouter(), fileReader: fileReader(),
            populateColdTracks: {
                await cache.updateTracks([TrackState(id: 0, name: "Drums", type: .audio)])
            }
        ))
        #expect(await cache.tracksFetchedAt > first)
        #expect(tracks["source"] as? String == "ax_live")
        #expect((tracks["cache_age_sec"] as? Double ?? 99) <= 5)
    }

    @Test("a fresh tracks cache is still served without a refresh")
    func freshTracksCacheIsServedDirectly() async throws {
        let cache = StateCache()
        await cache.updateTracks([TrackState(id: 0, name: "Drums", type: .audio)])
        let refreshes = RefreshCounter()
        let tracks = try body(await ResourceHandlers.read(
            uri: "logic://tracks", cache: cache, router: ChannelRouter(),
            fileReader: fileReader(), populateColdTracks: { await refreshes.bump() }
        ))
        #expect(await refreshes.value == 0)
        #expect(tracks["source"] as? String == "ax_live")
    }

    @Test("project info labels by its oldest cached part, including a name-only record")
    func projectInfoLabelsByOldestContribution() async throws {
        let nameOnly = StateCache()
        await nameOnly.updateProject(ProjectInfo(name: "Fixture"))
        let mixed = StateCache()
        await mixed.updateProject(ProjectInfo(name: "Fixture", tempo: 98))
        try await Task.sleep(for: Self.pastLiveBound)
        // A fresh track count next to a cached tempo older than the bound.
        await mixed.updateTracks([TrackState(id: 0, name: "Drums", type: .audio)])

        for cache in [nameOnly, mixed] {
            let info = try body(await ResourceHandlers.read(
                uri: "logic://project/info", cache: cache, router: ChannelRouter(), fileReader: fileReader()
            ))
            #expect(info["source"] as? String == "cache")
            #expect((info["cache_age_sec"] as? Double ?? 0) > 5)
        }
    }

    /// Review (#1672): the AX reader stamps the title when it reads it; the poller may commit the
    /// record seconds later. Freshness is the observation's age, not the commit's.
    @Test("a project title observed 7 s before its commit is labelled by its observation")
    func projectObservationAgeNotCommitAge() async throws {
        let cache = StateCache()
        var info = ProjectInfo(name: "Fixture")
        info.lastUpdated = Date().addingTimeInterval(-7)   // AX title read 7 s ago
        await cache.updateProject(info)                     // committed now
        await cache.updateTracks([TrackState(id: 0, name: "Drums", type: .audio)])  // fresh count
        let reply = try body(await ResourceHandlers.read(
            uri: "logic://project/info", cache: cache, router: ChannelRouter(), fileReader: fileReader()
        ))
        #expect(reply["source"] as? String == "cache")
        #expect((reply["cache_age_sec"] as? Double ?? 0) >= 7)
    }

    @Test("the label and the age on the wire come from one clock reading")
    func labelAndAgeAgree() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        for age in [0.0, 4.999, 5.0, 5.001, 53.04] {
            let fetchedAt = now.addingTimeInterval(-age)
            let freshness = ResourceHandlers.cacheFreshness(fetchedAt: fetchedAt, now: now)
            let envelope = try #require(sharedJSONObject(ResourceHandlers.wrapWithCacheEnvelope(
                bodyJSON: "[]", fetchedAt: fetchedAt, extras: ["source": freshness.source], now: now
            )))
            let wireAge = try #require(envelope["cache_age_sec"] as? Double)
            #expect(abs(wireAge - age) < 1e-6)
            let source = try #require(envelope["source"] as? String)
            #expect(source == (wireAge <= 5 ? "ax_live" : "cache"))
        }
    }

    @Test("a marker read never pairs rows with another commit's fetched_at")
    func markerReadIsOneSnapshot() async throws {
        let cache = StateCache()
        let written = WrittenMarkers()
        let writer = Task {
            for round in 0..<300 {
                let name = "M\(round)"
                await cache.updateMarkers([MarkerState(id: 0, name: name, position: "1 1 1 1")])
                written.record(fetchedAt: await cache.getMarkersFetchedAt(), name: name)
            }
        }
        var reads: [(fetchedAt: String, name: String)] = []
        for _ in 0..<300 {
            let markers = try body(await ResourceHandlers.read(
                uri: "logic://markers", cache: cache, router: ChannelRouter(), fileReader: fileReader()
            ))
            guard let fetchedAt = markers["fetched_at"] as? String else { continue }
            let data = try #require(markers["data"] as? [[String: Any]])
            let name = try #require(data.first?["name"] as? String)
            reads.append((fetchedAt, name))
        }
        await writer.value
        for read in reads {
            let committed = written.names(at: read.fetchedAt)
            #expect(committed.contains(read.name), "rows \(read.name) and fetched_at \(read.fetchedAt) came from different commits")
        }
    }

    @Test("health reports a null transport age with a reason before any transport fetch")
    func healthTransportAgeIsNullBeforeAnyFetch() async throws {
        let health = try body(await ResourceHandlers.read(
            uri: "logic://system/health", cache: StateCache(), router: ChannelRouter()
        ))
        let cacheSection = try #require(health["cache"] as? [String: Any])
        // 3.20.1 answered 63931819894.4 here: seconds since 0001-01-01.
        #expect(cacheSection.keys.contains("transport_age_sec"))
        #expect(cacheSection["transport_age_sec"] is NSNull)
        #expect(cacheSection["transport_age_reason"] as? String == "no_transport_fetch_yet")
    }

    @Test("health reports the real transport age once transport was fetched")
    func healthTransportAgeAfterFetch() async throws {
        let cache = StateCache()
        var state = TransportState()
        state.lastUpdated = Date()
        await cache.updateTransport(state)
        let health = try body(await ResourceHandlers.read(
            uri: "logic://system/health", cache: cache, router: ChannelRouter()
        ))
        let cacheSection = try #require(health["cache"] as? [String: Any])
        let age = try #require(cacheSection["transport_age_sec"] as? Double)
        #expect(age >= 0 && age < 5)
        #expect(cacheSection["transport_age_reason"] == nil)
    }

    @Test("a CPU sample taken during the read is reported as such and names no CPU cause")
    func duringReadCPUIsNotACause() async throws {
        let result = try await LogicProServer.runResourceReadWithDeadline(
            uri: "logic://transport/state", deadlineOverride: 0.05,
            livenessProbe: { LogicLiveness(windowOnScreen: true, cpuPercent: 102.9) }
        ) {
            try? await Task.sleep(nanoseconds: 400_000_000)
            return ReadResource.Result(contents: [])
        }
        let reply = try body(result)
        #expect(reply["logic_cpu_percent_at_deadline"] as? Double == 102.9)
        #expect(reply.keys.contains("logic_cpu_percent_before_read"))
        #expect(reply["logic_cpu_percent"] == nil)
        let causes = reply["likely_causes"] as? [String] ?? []
        #expect(!causes.contains { $0.contains("Browser") || $0.contains("busy") })
    }
}

private final class WrittenMarkers: @unchecked Sendable {
    private let lock = NSLock()
    /// Commits in the same millisecond share one ISO timestamp, so each maps to a set.
    private var byTimestamp: [String: Set<String>] = [:]
    func record(fetchedAt: Date, name: String) {
        lock.lock(); defer { lock.unlock() }
        byTimestamp[ISO8601DateFormatter.cacheFormatter.string(from: fetchedAt), default: []].insert(name)
    }
    func names(at fetchedAt: String) -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        return byTimestamp[fetchedAt] ?? []
    }
}

private actor RefreshCounter { var value = 0; func bump() { value += 1 } }
