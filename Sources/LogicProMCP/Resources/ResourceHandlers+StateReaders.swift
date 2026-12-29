import Foundation
import MCP

/// Live-state resource readers (transport, tracks, mixer, project,
/// MIDI ports, markers, MCU, system health) backed by StateCache.
extension ResourceHandlers {
    // MARK: - Individual resource handlers

    static func readTempoMap(router: ChannelRouter, uri: String) async throws -> ReadResource.Result {
        let reading = await router.route(operation: "project.get_tempo_map")
        guard reading.isSuccess, let bytes = reading.message.data(using: .utf8),
              let observation = try? JSONDecoder().decode(AccessibilityChannel.TempoMapObservation.self, from: bytes) else {
            let body = reading.isSuccess ? HonestContract.encodeStateC(error: .readbackUnavailable,
                hint: "The live Tempo List returned no decodable target-bound observation.",
                extras: ["source": "unavailable", "readable": false, "complete": false,
                    "coverage": "unavailable", "data": NSNull(), "write_attempted": false]) : reading.message
            return .init(contents: [.text(body, uri: uri, mimeType: "application/json")])
        }
        let body = wrapWithCacheEnvelope(bodyJSON: encodeJSON(observation.snapshot), fetchedAt: Date(),
            extras: ["source": "ax_live", "readable": true, "complete": false, "coverage": "partial",
                "project_file_path": observation.projectFilePath, "generation": observation.generation,
                "reason": "tempo_list_count_agreement_only",
                "observation_source": "ax_tempo_list_two_pass_count_agreement"])
        return .init(contents: [.text(body, uri: uri, mimeType: "application/json")])
    }

    static func readTransportState(
        cache: StateCache,
        router: ChannelRouter,
        uri: String,
        targetRegistry: TargetRegistry? = nil
    ) async throws -> ReadResource.Result {
        ReadTimeline.mark("transport_read_route")
        let version = await cache.currentVersion(for: .transport)
        let liveRefresh = await readLiveTransportState(router: router)
        ReadTimeline.mark(liveRefresh.state == nil ? "transport_live_unavailable" : "transport_live_read")
        if let liveState = liveRefresh.state {
            guard await cache.updateTransport(liveState, ifCurrent: version) else { return staleResource(uri) }
        }

        // A missed AX read has no observation to conflict with a newer same-project poll.
        let expectedRevision: UInt64
        if liveRefresh.state == nil {
            expectedRevision = await cache.sectionRevision(.transport)
        } else {
            expectedRevision = version.sectionRevision &+ 1
        }
        let snapshot = await cache.auditSnapshot()
        let state = snapshot.transport
        let hasDocument = snapshot.hasDocument
        let axOccluded = snapshot.axOccluded
        // v3.1.1 (T-9) — unified `{cache_age_sec, fetched_at, data}` envelope.
        // v3.1.4 — `ax_occluded` added so clients can detect when the
        // StatePoller is preserving cache through a modal-dialog or
        // plugin-window AX occlusion.
        let inner = encodeJSON(state)
        let body = """
            {"state":\(inner),"has_document":\(hasDocument)}
            """
        var extras = transportStateEnvelopeExtras(liveRefresh: liveRefresh, cachedState: state)
        // #1906: what Logic last sent the OSC surface, with ages, beside the AX reading.
        if let echo = await oscEcho(router: router)?["transport"] { extras["osc_echo"] = echo }
        // The state model preserves a historical 120 default. Only the existing observed-tempo
        // channel read supplies gap-sizing evidence; absence must not become that default.
        if liveRefresh.state != nil {
            ReadTimeline.mark("observed_tempo_route")
            if let observedTempo = await TransportDispatcher.observedTempo(router: router) {
                extras["observed_tempo"] = observedTempo
            }
            ReadTimeline.mark("observed_tempo_done")
        }
        if FeatureFlags.adr006VersionedCache {
            extras.merge(versionedCacheExtras(
                projectEpoch: await targetRegistry?.currentProjectEpoch ?? 0,
                sectionRevision: await cache.sectionRevision(.transport),
                droppedStaleWrites: await cache.droppedStaleWriteCount(for: .transport),
                bodyJSON: body
            )) { _, new in new }
        }
        let current = await cache.currentVersion(for: .transport)
        guard current.projectEpoch == version.projectEpoch,
              current.sectionRevision == expectedRevision
        else { return staleResource(uri) }
        // #1565: where this read spent its time (`ReadTimeline`), when it ran under one.
        if let timeline = ReadTimeline.current {
            timeline.record("response_encode")
            let snapshot = timeline.snapshot()
            timeline.publish(snapshot)
            extras["read_timing"] = snapshot
        }
        let json = wrapWithCacheEnvelope(
            bodyJSON: body,
            fetchedAt: state.lastUpdated,
            axOccluded: axOccluded,
            extras: extras
        )
        return ReadResource.Result(
            contents: [.text(json, uri: uri, mimeType: "application/json")]
        )
    }

    struct LiveTransportStateReadback: Sendable {
        let state: TransportState?
        let errorCode: String?
    }

    /// Live transport refresh shared by the `logic://transport/state`
    /// resource and post-write dispatcher verification.
    static func readLiveTransportState(router: ChannelRouter) async -> LiveTransportStateReadback {
        let result = await router.route(operation: "transport.get_state")
        guard result.isSuccess else {
            return LiveTransportStateReadback(
                state: nil,
                errorCode: HonestContract.stateCErrorCode(result.message) ?? "live_transport_read_failed"
            )
        }
        guard let state = decodeTransportState(result.message) else {
            return LiveTransportStateReadback(
                state: nil,
                errorCode: "undecodable_live_transport_state"
            )
        }
        return LiveTransportStateReadback(state: state, errorCode: nil)
    }

    private static func transportStateEnvelopeExtras(
        liveRefresh: LiveTransportStateReadback,
        cachedState: TransportState
    ) -> [String: Any] {
        if liveRefresh.state != nil {
            return ["source": "ax_live", "acquisition": "request"]
        }

        let hasCachedState = cachedState.lastUpdated > .distantPast
        var extras: [String: Any] = [
            "acquisition": hasCachedState ? "cache" : "default",
            "source": hasCachedState ? "cache" : "default",
            "unverified": true,
            "stale": hasCachedState,
            "recovery_hint": "automatic live transport refresh terminated without a verified state; "
                + "the cached or default state remains unverified.",
            "automatic_refresh_attempts_exhausted": true,
            "terminal": true,
            "terminal_scope": "mcp_request_only",
            "human_intervention_required": false,
            "human_intervention_requests": 0,
            "human_dependent_transitions": 0,
        ]
        if let errorCode = liveRefresh.errorCode {
            extras["refresh_error"] = errorCode
        }
        return extras
    }

    private static func decodeTransportState(_ json: String) -> TransportState? {
        guard let data = json.data(using: .utf8) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)

            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: value) {
                return date
            }

            let wholeSeconds = ISO8601DateFormatter()
            wholeSeconds.formatOptions = [.withInternetDateTime]
            if let date = wholeSeconds.date(from: value) {
                return date
            }

            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid transport lastUpdated timestamp: \(value)"
            )
        }
        return try? decoder.decode(TransportState.self, from: data)
    }

    /// #1565: the one rule for `source` on a cached section. `ax_live` only while the cached
    /// observation is no older than a live read would be; past that it is `cache`, and
    /// `cache_age_sec` says how old. 3.20.1 labelled a 53 s old tracks snapshot `ax_live`.
    static let liveSourceMaxAgeSec: TimeInterval = 5

    /// The label and the age it rests on, from one clock reading. Pass the same `now` to
    /// `wrapWithCacheEnvelope` so `source` and `cache_age_sec` cannot disagree.
    static func cacheFreshness(fetchedAt: Date, now: Date) -> (source: String, ageSec: Double) {
        let age = now.timeIntervalSince(fetchedAt)
        return (age <= liveSourceMaxAgeSec ? "ax_live" : "cache", age)
    }

    static func observedSource(fetchedAt: Date, now: Date) -> String {
        cacheFreshness(fetchedAt: fetchedAt, now: now).source
    }

    /// Whether a cached observation is older than `liveSourceMaxAgeSec` (or was never made).
    static func isPastLiveBound(_ fetchedAt: Date, now: Date = Date()) -> Bool {
        now.timeIntervalSince(fetchedAt) > liveSourceMaxAgeSec
    }

    private static func staleResource(_ uri: String) -> ReadResource.Result {
        let body = HonestContract.encodeStateC(error: .staleSnapshot,
            hint: "Project identity could not be confirmed. Retry this resource after the next poll.",
            extras: ["uri": uri, "retryable": true])
        return .init(contents: [.text(body, uri: uri, mimeType: "application/json")])
    }

    /// v3.1.8 (Issue #7) — tier-merged track list read.
    ///
    /// Tier order:
    ///   1. Cache. If non-empty AND not Inspector-contaminated, surface as-is.
    ///      Source: "ax_live" after an AX population read, otherwise "cache"
    ///      for scalar-only feedback before that first read.
    ///   2. LogicProjectFileReader's `NumberOfTracks`. Synthesise placeholder
    ///      rows (`name: "Track 1".."Track \(N)"`, `placeholder: true`).
    ///      Source: "ax_live_with_file_count" if poller has run before but
    ///      came up empty; "project_file" if poller never ran.
    ///   3. Empty array. Source: "default".
    ///
    /// Inspector contamination guard: when AX traversal
    /// returns >= 3 entries whose names ALL end in `:`, treat the data as the
    /// Inspector subtree leaking through (Logic Pro 12.x failure mode where a
    /// non-arrange panel is focused). Drop those rows and fall to Tier 2/3.
    /// The threshold of 3 prevents a legitimate single track named "MyMix:"
    /// from triggering false-positive contamination detection.
    ///
    /// **Critical (G5)**: this function is read-only with respect to cache.
    /// Placeholder rows are NEVER written back via `cache.updateTracks(...)`.
    /// Doing so would poison name-routed write actions like
    /// `track.select { name: "Track 5" }` in `TrackDispatcher.swift:44`.
    static func readTracks(
        cache: StateCache,
        uri: String,
        targetRegistry: TargetRegistry? = nil,
        fileReader: LogicProjectFileReader.Runtime
    ) async throws -> ReadResource.Result {
        if await cache.railIdentityUncertain { return staleResource(uri) }
        let targetSnapshot: TargetRegistrySnapshot?
        if FeatureFlags.adr002TargetRef, let targetRegistry {
            let current = await targetRegistry.currentSnapshot
            targetSnapshot = current.allowsReferences ? current : nil
        } else {
            targetSnapshot = nil
        }
        // Rows and their observation time must come from the same actor turn: a later AX
        // commit must not certify scalar-only rows already sampled by this resource.
        let cacheState = await cache.auditSnapshot()
        let liveTracks = TrackReferenceIssuance.liveInventory(cacheState.tracks)
        let cacheFetchedAt = cacheState.tracksFetchedAt
        let axOccluded = cacheState.axOccluded
        // One clock reading for the label and the envelope's age (#1565).
        let now = Date()

        var tracksOut: [TrackState] = []
        var source: String
        // Rows an AX read observed (at any age). `source` separately says whether that read is
        // recent enough to count as live (#1565).
        var observedLive = false

        if !liveTracks.isEmpty {
            tracksOut = liveTracks
            // MCU feedback can create scalar-only rows before the first AX population read.
            // Retain those cached values, but do not claim their generated names were observed.
            observedLive = cacheFetchedAt > .distantPast
            source = observedLive ? observedSource(fetchedAt: cacheFetchedAt, now: now) : "cache"
        } else {
            // Tier 2: synthesise placeholders from file count.
            let metadata = await LogicProjectFileReader.read(runtime: fileReader)
            if let count = metadata?.trackCount, count > 0 {
                tracksOut = (0..<count).map { idx in
                    TrackState(
                        id: idx,
                        name: "Track \(idx + 1)",
                        type: .unknown,
                        placeholder: true
                    )
                }
                source = cacheFetchedAt > .distantPast
                    ? "ax_live_with_file_count"
                    : "project_file"
            } else {
                source = "default"
            }
        }

        let body: String
        if FeatureFlags.adr002TargetRef, let targetRegistry, let targetSnapshot {
            // Only rows observed live carry an identity; the file-count tiers synthesise names.
            var references: [TargetReference?] = Array(repeating: nil, count: tracksOut.count)
            if observedLive {
                guard let issued = await TrackReferenceIssuance.issue(
                    for: tracksOut,
                    registry: targetRegistry,
                    snapshot: targetSnapshot
                ) else {
                    return staleResource(uri)
                }
                references = issued.byRow
            }
            var payload: [[String: Any]] = []
            payload.reserveCapacity(tracksOut.count)
            for (track, reference) in zip(tracksOut, references) {
                var object = jsonObject(track) as? [String: Any] ?? [:]
                if let reference {
                    object["track_ref"] = reference.rawValue
                }
                payload.append(object)
            }
            body = encodeJSONObject(payload)
        } else {
            body = encodeJSON(tracksOut)
        }
        // Say whether this was observed, the way logic://markers already does. Without these a
        // consumer reading `data` cannot tell "the project has no tracks" from "nothing has been
        // read yet" — and before the first live read this document answers `data: []` for a project
        // that demonstrably has tracks. `ax_live` is the only source that saw the real thing; the
        // file-count tiers synthesise placeholder names from a count, and cold scalar feedback
        // can populate cache rows without observing their identities.
        let collapsedStacks = collapsedTrackStacks(in: tracksOut)
        // This legacy cache holds exposed rows, not a request-owned project population witness.
        // No collapsed stack does not rule out hidden tracks: the same live project measured
        // 32 exposed rows with an unsaved hidden 33rd track. Preserve row readability and refs,
        // but never turn the absence of a known omission into proof of complete membership.
        let complete = false
        var extras: [String: Any] = [
            "source": source,
            "readable": observedLive,
            "complete": complete,
            "verified_empty": observedLive && complete && tracksOut.isEmpty,
        ]
        let unreadPan = tracksOut.indices.filter { tracksOut[$0].panObserved == false }
        if !unreadPan.isEmpty {
            extras["pan_unread"] = [
                "track_indices": unreadPan,
                "reason": "slider_range_or_value_unavailable",
            ] as [String: Any]
        }
        if source != "default" || FeatureFlags.adr006VersionedCache {
            extras["acquisition"] = liveTracks.isEmpty ? source : "cache"
        }
        if observedLive {
            extras["observed_at_unix"] = cacheFetchedAt.timeIntervalSince1970
            if !collapsedStacks.isEmpty {
                extras["reason"] = "collapsed_track_stack"
                extras["collapsed_stacks"] = collapsedStacks
            } else {
                extras["reason"] = "track_population_not_verified"
            }
        } else if source == "cache" {
            extras["reason"] = "no_live_track_read_yet"
        } else {
            extras["reason"] = tracksOut.isEmpty
                ? "no_live_track_read_yet"
                : "track_names_synthesised_from_project_file"
        }
        if FeatureFlags.adr006VersionedCache {
            extras.merge(versionedCacheExtras(
                projectEpoch: await targetRegistry?.currentProjectEpoch ?? 0,
                sectionRevision: await cache.sectionRevision(.tracks),
                droppedStaleWrites: await cache.droppedStaleWriteCount(for: .tracks),
                bodyJSON: body
            )) { _, new in new }
        }
        let json = wrapWithCacheEnvelope(
            bodyJSON: body,
            fetchedAt: cacheFetchedAt,
            axOccluded: axOccluded,
            extras: extras,
            now: now
        )
        return ReadResource.Result(
            contents: [.text(json, uri: uri, mimeType: "application/json")]
        )
    }

    /// #200: an out-of-range / empty-state indexed-template read returns a typed,
    /// classifiable resource body (State C `index_out_of_range`) instead of a raw
    /// JSON-RPC `-32602`. `availableIndices` is the EXACT set of valid indices for
    /// the observed collection — `0..<count` for the positionally-indexed track list, but
    /// the actual `trackIndex` values for the mixer (whose strips are keyed by
    /// `trackIndex`, NOT array position, so a strip set can be non-contiguous,
    /// e.g. {0, 2, 4}). The hint therefore never asserts a contiguous `0..<N`
    /// range (which would mislead a client past a gap); it points at the parent
    /// collection and the body carries `available_indices` as the machine truth. The cached
    /// track rail has no whole-project membership witness; a known collapsed stack is labelled
    /// explicitly, but its absence cannot turn the visible row count into project inventory.
    static func indexOutOfRangeResult(
        uri: String,
        requestedIndex: Int,
        availableIndices: [Int],
        collection: String,
        inventoryComplete: Bool = true,
        extras additionalExtras: [String: Any] = [:]
    ) -> ReadResource.Result {
        let availability = inventoryComplete
            ? "\(availableIndices.count) \(collection)(s) available."
            : "\(availableIndices.count) \(collection)(s) visible, but the inventory is incomplete."
        var extras: [String: Any] = [
            "uri": uri,
            "requested_index": requestedIndex,
            "available_count": availableIndices.count,
            "available_indices": availableIndices,
            "collection": collection,
        ]
        extras.merge(additionalExtras) { _, new in new }
        let body = HonestContract.encodeStateC(
            error: .indexOutOfRange,
            hint: "No \(collection) at index \(requestedIndex); \(availability) Read the parent collection resource for the current valid indices.",
            extras: extras
        )
        return ReadResource.Result(
            contents: [.text(body, uri: uri, mimeType: "application/json")]
        )
    }

    static func readTrack(at index: Int, cache: StateCache, uri: String) async throws -> ReadResource.Result {
        let tracks = await cache.getTracks()
        if tracks.indices.contains(index) {
            let track = tracks[index]
            let json = encodeJSON(track)
            return ReadResource.Result(
                contents: [.text(json, uri: uri, mimeType: "application/json")]
            )
        }
        // Tracks are positionally indexed (`getTrack(at:)` uses `tracks.indices`),
        // so the valid set is 0..<count.
        let collapsedStacks = collapsedTrackStacks(in: tracks)
        var extras: [String: Any] = ["reason": "track_population_not_verified"]
        if !collapsedStacks.isEmpty {
            extras["reason"] = "collapsed_track_stack"
            extras["collapsed_stacks"] = collapsedStacks
        }
        return indexOutOfRangeResult(
            uri: uri,
            requestedIndex: index,
            availableIndices: Array(0..<tracks.count),
            collection: "track",
            inventoryComplete: false,
            extras: extras
        )
    }

    private static func collapsedTrackStacks(in tracks: [TrackState]) -> [[String: Any]] {
        tracks.enumerated().compactMap { index, track in
            guard track.stackCollapsed == true else { return nil }
            return ["index": index, "name": track.name]
        }
    }

    /// B1 (#11) — `data_source` for `logic://mixer` strips: how fresh the AX poll that read them is.
    /// `.distantPast` means no successful mixer poll has
    /// happened (the AX poll requires the Mixer panel to be visible), so the
    /// honest label is `mixer_not_visible` rather than a false freshness claim.
    /// Threshold mirrors `readProjectInfo`'s 5s `ax_live` window.
    static func mixerDataSource(fetchedAt: Date, now: Date = Date(), freshThreshold: Double = 5.0) -> String {
        guard fetchedAt > .distantPast else { return "mixer_not_visible" }
        return now.timeIntervalSince(fetchedAt) <= freshThreshold ? "ax_poll" : "cache_stale"
    }

    static let staleProjectIssuanceMessage = "project target snapshot became stale during resource emission"

    /// A stale snapshot is thrown, not published as a missing reference: the reader observed a
    /// project the registry has already moved past.
    static func routingProjectBinding(for issuance: ProjectIssuance) throws -> RoutingProjectBinding {
        switch issuance {
        case .issued(let reference):
            return .issued(reference)
        case .unobserved(let reason):
            return .unavailable(reason: reason)
        case .stale:
            throw MCPError.internalError(staleProjectIssuanceMessage)
        }
    }

    static func readMixer(
        cache: StateCache,
        uri: String,
        targetRegistry: TargetRegistry? = nil,
        router: ChannelRouter? = nil
    ) async throws -> ReadResource.Result {
        if await cache.railIdentityUncertain { return staleResource(uri) }
        // The one capture `inspect_session` builds from, so the graph and that report's routing
        // section come from the same reading (#291). This read runs after every poll, outside
        // the #199 deadline: the inert file reader keeps it to cache and registry reads, with no
        // project-file or AppleScript read.
        let capture = await SessionPopulationObservation.capture(
            cache: cache,
            targetRegistry: targetRegistry,
            fileReader: .unavailable
        )
        let strips = capture.channelStrips.map(\.withRowLevels)
        let conn = await cache.getMCUConnection()
        let fetchedAt = capture.mixerFetchedAt
        let axOccluded = capture.before.axOccluded
        let stripsJSON: String
        var project = RoutingProjectBinding.referencesUnavailable
        if capture.targetSnapshot != nil {
            // The mixer issues through the same path as logic://tracks, so reading it first binds
            // the same trk_ references rather than finding none (#291 R0).
            guard capture.issued != nil, capture.mixerReferences != nil else {
                return staleResource(uri)
            }
            var payload: [[String: Any]] = []
            payload.reserveCapacity(strips.count)
            for (row, strip) in strips.enumerated() {
                var object = jsonObject(strip) as? [String: Any] ?? [:]
                if let reference = capture.mixerReference(at: row) {
                    object["mixer_strip_ref"] = reference.rawValue
                }
                payload.append(object)
            }
            stripsJSON = encodeJSONObject(payload)
            // From the cached name and poller-filled bundle path only.
            if let issuance = capture.projectIssuance {
                if case .stale = issuance { return staleResource(uri) }
                project = try routingProjectBinding(for: issuance)
            }
        } else {
            stripsJSON = encodeJSON(strips)
        }
        let (age, iso) = cacheEnvelope(fetchedAt: fetchedAt)
        let agePart = (age as? Double).map { "\($0)" } ?? "null"
        let isoPart = (iso as? String).map { "\"\($0)\"" } ?? "null"
        // B1 (#11): provenance + MCU triplet so a duplicate-and-readback harness
        // can decide whether to trust the strips. `registered` is kept as a
        // one-release alias of `mcu_registered` for existing parsers.
        let dataSource = mixerDataSource(fetchedAt: fetchedAt)
        let routingGraph = RoutingGraphPublication.publish(capture: capture, project: project)
        let routingGraphJSON = encodeJSON(routingGraph)
        let ageMsPart = conn.lastFeedbackAgeMs().map { "\($0)" } ?? "null"
        let versionedFragment: String
        if FeatureFlags.adr006VersionedCache {
            versionedFragment = encodeExtrasFragment(versionedCacheExtras(
                projectEpoch: await targetRegistry?.currentProjectEpoch ?? 0,
                sectionRevision: await cache.sectionRevision(.mixer),
                droppedStaleWrites: await cache.droppedStaleWriteCount(for: .mixer),
                bodyJSON: stripsJSON
            ))
        } else {
            versionedFragment = ""
        }
        var oscFragment = ""
        if let router, let echo = await oscEcho(router: router) {
            oscFragment = encodeExtrasFragment(["osc_echo": ["source": echo["source"] ?? ("osc_echo" as Any),
                "bank": echo["bank"] ?? [Any](), "selected_strip": echo["selected_strip"] ?? NSNull()]])
        }
        let json = """
            {"cache_age_sec":\(agePart),"data_source":"\(dataSource)","fetched_at":\(isoPart),"ax_occluded":\(axOccluded),"mcu_connected":\(conn.isConnected),"mcu_registered":\(conn.registeredAsDevice),"mcu_last_feedback_age_ms":\(ageMsPart),"registered":\(conn.registeredAsDevice),"strips":\(stripsJSON),"routing_graph":\(routingGraphJSON)\(versionedFragment)\(oscFragment)}
            """
        return ReadResource.Result(
            contents: [.text(json, uri: uri, mimeType: "application/json")]
        )
    }

    private static func sameProjectBundle(_ cachedPath: String, _ observed: URL) -> Bool {
        let cached = URL(fileURLWithPath: cachedPath).resolvingSymlinksInPath()
        let current = observed.resolvingSymlinksInPath()
        if cached.path == current.path { return true }
        guard let left = try? FileManager.default.attributesOfItem(atPath: cached.path),
              let right = try? FileManager.default.attributesOfItem(atPath: current.path),
              left[.type] as? FileAttributeType == .typeDirectory,
              right[.type] as? FileAttributeType == .typeDirectory,
              let leftDevice = left[.systemNumber] as? NSNumber, let rightDevice = right[.systemNumber] as? NSNumber,
              let leftInode = left[.systemFileNumber] as? NSNumber, let rightInode = right[.systemFileNumber] as? NSNumber
        else { return false }
        return leftDevice == rightDevice && leftInode == rightInode
    }

    /// v3.1.8 (Issue #7) — tier-merged project info read.
    ///
    /// Tier order:
    ///   1. Cache (live AX poll) — preferred when `lastUpdated > .distantPast`
    ///      (poller has written real data). Source: "ax_live" if recent
    ///      (< 5s), else "cache".
    ///   2. Live track cache — fills `trackCount` from the same trusted
    ///      cache used by `logic://tracks` when ProjectInfo itself is name-only
    ///      and file metadata has no positive count.
    ///   3. LogicProjectFileReader — reads MetaData.plist for tempo /
    ///      sample-rate / tsig / trackCount. Source:
    ///      "project_file" + last_saved_age_sec extra.
    ///   4. Struct defaults (ProjectInfo()). Source: "default".
    ///
    /// **Critical**: this function is read-only — it MUST NOT call
    /// `cache.updateProject(...)`. The poller is the sole writer to cache
    /// for project state. Mixing file values into cache would poison live
    /// reads from other resource paths (cache is a shared mutable surface).
    static func readProjectInfo(
        cache: StateCache,
        uri: String,
        fileReader: LogicProjectFileReader.Runtime,
        targetRegistry: TargetRegistry? = nil
    ) async throws -> ReadResource.Result {
        if await cache.railIdentityUncertain { return staleResource(uri) }
        let targetSnapshot: TargetRegistrySnapshot?
        if FeatureFlags.adr002TargetRef, let targetRegistry {
            let current = await targetRegistry.currentSnapshot
            targetSnapshot = current.allowsReferences ? current : nil
        } else {
            targetSnapshot = nil
        }
        let snapshot = await cache.auditSnapshot()
        let cached = snapshot.project
        let projectFetchedAt = snapshot.projectFetchedAt
        let cachedTransport = snapshot.transport
        let cachedTracks = snapshot.tracks
        let tracksFetchedAt = snapshot.tracksFetchedAt
        // Cache is "fresh" if either (a) the poller has timestamped a write,
        // or (b) ProjectInfo's own lastUpdated is non-default. Either signal
        // means downstream consumers wrote real data.
        let cacheFresh = projectFetchedAt > .distantPast || cached.lastUpdated > .distantPast
        let transportFresh = cachedTransport.lastUpdated > .distantPast

        // Per-field merge: the existing AX `defaultGetProjectInfo`
        // populates ONLY `name` + `lastUpdated`; tempo / timeSignature /
        // trackCount stay at struct defaults (120, "4/4", 0). A whole-record
        // "cache fresh wins" rule would therefore mask the file's correct
        // values whenever the poller has run at least once. Instead, we:
        //   1. Start with cached values (preserves the AX-only `name`).
        //   2. Fill tempo from live transport when available.
        //   3. Fill sample-rate from saved metadata only; otherwise unknown (nil).
        //   4. Fill trackCount from the trusted live track cache when
        //      ProjectInfo itself is still at its default count.
        //   5. Fill any remaining defaults from file metadata.
        //   6. `source` is "ax_live"/"cache" if any non-default field came
        //      from cache; otherwise "project_file"; otherwise "default".
        // The project identity read is intentionally performed for every
        // resource request.  A live AX cache entry must never mask the exact
        // on-disk document path: clients use this path as their write boundary.
        let identityFetchedAt = Date()
        // A temporary Logic bundle is not a saved document or a save/close target.
        let unsaved = await cache.hasUnsavedRail
        let metadata = unsaved ? nil : await LogicProjectFileReader.read(runtime: fileReader)
        if let metadata,
           let path = cached.filePath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty,
           !sameProjectBundle(path, metadata.bundlePath) {
            // Positive current-document evidence contradicts this cached owner.
            // Do not mix projects, retarget the cache or issue its old reference.
            return staleResource(uri)
        }

        var info = cacheFresh ? cached : ProjectInfo()

        var fileContributed = false
        var cacheContributedLive = false
        // #1565: when the cached record was observed, not when it was committed. The AX reader
        // stamps `lastUpdated` at the title read; the poller may await a document-path lookup
        // before committing, so the commit time can be seconds later. The commit time stands in
        // only for a record that carries no observation stamp.
        let cachedProjectReferenceDate: Date? = cached.lastUpdated > .distantPast
            ? cached.lastUpdated
            : (projectFetchedAt > .distantPast ? projectFetchedAt : nil)
        var cacheContributionDates: [Date] = []

        // tempo
        if cacheFresh && cached.tempo != 120.0 {
            cacheContributedLive = true
            if let date = cachedProjectReferenceDate { cacheContributionDates.append(date) }
        } else if transportFresh {
            info.tempo = cachedTransport.tempo
            cacheContributedLive = true
            cacheContributionDates.append(cachedTransport.lastUpdated)
        } else if let tempo = metadata?.tempo {
            info.tempo = tempo
            fileContributed = true
        }
        if let sampleRate = metadata?.sampleRate {
            info.sampleRate = sampleRate
            fileContributed = true
        }
        // Otherwise unknown: the transport value is the struct default (nothing
        // measures it live), so it must not be reported as the project's rate.
        // timeSignature
        if cacheFresh && cached.timeSignature != "4/4" {
            cacheContributedLive = true
            if let date = cachedProjectReferenceDate { cacheContributionDates.append(date) }
        } else if let tsig = metadata?.timeSignatureString {
            info.timeSignature = tsig
            fileContributed = true
        }
        // trackCount
        if cacheFresh && cached.trackCount != 0 {
            cacheContributedLive = true
            if let date = cachedProjectReferenceDate { cacheContributionDates.append(date) }
        } else if let trackCount = trustedLiveTrackCount(cachedTracks, fetchedAt: tracksFetchedAt) {
            info.trackCount = trackCount
            cacheContributedLive = true
            cacheContributionDates.append(tracksFetchedAt)
        } else if let count = metadata?.trackCount, count > 0 {
            info.trackCount = count
            fileContributed = true
        }
        // AX does not expose a trustworthy absolute project path, so the validated
        // current-document bundle path fills `filePath` independently of AX cache
        // freshness — that is the point of #489, since a fresh cache used to leave the
        // caller with no path at all.
        //
        // It FILLS, it does not override. A cache record that already carries a path is
        // the more specific answer, and overriding it would replace a caller-visible
        // value with a different one on every read.
        if (info.filePath ?? "").isEmpty, let bp = metadata?.bundlePath {
            info.filePath = bp.path
        }
        if !ResourceUpdateNotifier.isPublishing, let path = info.filePath, !path.isEmpty { await cache.setSessionProject(path) }
        // The remaining file fields only replace struct defaults when the
        // project cache has not produced a live record.
        if !cacheFresh, metadata != nil {
            info.lastUpdated = metadata?.metadataMTime ?? .distantPast
        }

        // #1565: a whole-response freshness claim rests on its OLDEST cached contribution. A
        // fresh cache always contributes at least the name, at the project record's own date.
        if cacheFresh, let date = cachedProjectReferenceDate { cacheContributionDates.append(date) }
        let oldestCacheContribution = cacheContributionDates.min()
        let now = Date()
        var source: String
        var lastSavedAgeSec: Double?
        if !cacheFresh && !fileContributed && !cacheContributedLive {
            source = "default"
        } else if cacheContributedLive {
            // Cache supplied at least one real value — ax_live or cache by its oldest part.
            source = observedSource(fetchedAt: oldestCacheContribution ?? .distantPast, now: now)
        } else if fileContributed {
            source = "project_file"
            if let mt = metadata?.metadataMTime {
                lastSavedAgeSec = max(0, now.timeIntervalSince(mt))
            }
        } else {
            // Edge: cache fresh but every field is at default (e.g. project just
            // opened, AX poller wrote name="Untitled" only, file unreadable). The name is still
            // cached data, labelled by its age like any other (#1565).
            source = observedSource(fetchedAt: oldestCacheContribution ?? .distantPast, now: now)
        }
        info.source = source
        info.lastSavedAgeSec = lastSavedAgeSec

        var extras: [String: Any] = ["source": source]
        if metadata != nil {
            extras["identity_source"] = "current_document_project_file"
            extras["identity_fetched_at"] = ISO8601DateFormatter.cacheFormatter.string(from: identityFetchedAt)
        }
        if let age = lastSavedAgeSec { extras["last_saved_age_sec"] = age }

        var body = encodeJSON(info)
        if FeatureFlags.adr002TargetRef, let targetRegistry, let targetSnapshot {
            // `cached`, not `info`: `info.filePath` may be the fill from this read's project file,
            // and the mixer cannot issue from that.
            let issuance = await ProjectReferenceIssuance.issue(
                cached: cached,
                registry: targetRegistry,
                snapshot: targetSnapshot
            )
            switch issuance {
            case .issued(let reference):
                var object = (jsonObject(info) as? [String: Any]) ?? [:]
                object["project_ref"] = reference.rawValue
                body = encodeJSONObject(object)
            case .unobserved:
                break
            case .stale:
                return staleResource(uri)
            }
        }
        if FeatureFlags.adr006VersionedCache {
            extras.merge(versionedCacheExtras(
                projectEpoch: await targetRegistry?.currentProjectEpoch ?? 0,
                sectionRevision: await cache.sectionRevision(.project),
                droppedStaleWrites: await cache.droppedStaleWriteCount(for: .project),
                bodyJSON: body
            )) { _, new in new }
        }
        let envelope = wrapWithCacheEnvelope(
            bodyJSON: body,
            fetchedAt: (source == "ax_live" || source == "cache")
                ? oldestCacheContribution
                : (source == "project_file" ? identityFetchedAt : nil),
            axOccluded: snapshot.axOccluded,
            extras: extras,
            now: now
        )
        return ReadResource.Result(
            contents: [.text(envelope, uri: uri, mimeType: "application/json")]
        )
    }

    private static func trustedLiveTrackCount(_ tracks: [TrackState], fetchedAt: Date) -> Int? {
        guard fetchedAt > .distantPast,
              !tracks.isEmpty,
              !TrackReferenceIssuance.isInspectorContaminated(tracks),
              tracks.allSatisfy({ $0.placeholder != true }) else {
            return nil
        }
        return tracks.count
    }

    static func readMIDIPorts(router: ChannelRouter, uri: String) async throws -> ReadResource.Result {
        let result = await router.route(operation: "midi.list_ports")
        let payload: String
        if result.isSuccess,
           let data = result.message.data(using: .utf8),
           (try? JSONSerialization.jsonObject(with: data)) != nil {
            payload = result.message
        } else if result.isSuccess {
            payload = encodeJSON(["message": result.message])
        } else {
            payload = encodeJSON(["error": result.message])
        }
        return ReadResource.Result(
            contents: [.text(payload, uri: uri, mimeType: "application/json")]
        )
    }

    static func readProjectAudit(
        cache: StateCache, uri: String, fileReader: LogicProjectFileReader.Runtime
    ) async throws -> ReadResource.Result {
        // #432: source the blocking-dialog signal from the cache (populated every
        // poll by StatePoller from AXLogicProElements.blockingDialogInfo()) rather
        // than making a live AX call here — resources are cache-only projections.
        // This is the SAME authoritative signal the #431 tool audit passes live, so
        // the resource now surfaces `export_blocked_by_modal_dialog` instead of a
        // false green and agrees with the tool for the same blocking-modal state.
        let report = await ProjectSessionAudit.buildAudit(
            cache: cache,
            fileReader: fileReader,
            blockingDialogButtons: await cache.getBlockingDialogButtons()
        )
        // Honest Contract: never emit a success-shaped body that is missing the
        // schema/read_only contract fields. On encode failure, fail loud.
        do {
            let json = try encodeJSONStrict(report, compact: true)
            return ReadResource.Result(contents: [.text(json, uri: uri, mimeType: "application/json")])
        } catch {
            throw MCPError.internalError("audit encode failed: \(error.localizedDescription)")
        }
    }

    static func readProjectCleanupPlan(
        cache: StateCache, uri: String, fileReader: LogicProjectFileReader.Runtime
    ) async throws -> ReadResource.Result {
        let report = await ProjectSessionAudit.buildCleanupPlan(cache: cache, fileReader: fileReader)
        do {
            let json = try encodeJSONStrict(report, compact: true)
            return ReadResource.Result(contents: [.text(json, uri: uri, mimeType: "application/json")])
        } catch {
            throw MCPError.internalError("cleanup_plan encode failed: \(error.localizedDescription)")
        }
    }

    static func readTrackRegions(
        at index: Int,
        cache: StateCache,
        router: ChannelRouter,
        uri: String
    ) async throws -> ReadResource.Result {
        // The regions read returns an empty array for an index with no regions —
        // already a classifiable empty-state — and its live-route "no JSON-RPC
        // response" hang is bounded by the resource-read deadline (#199), NOT by a
        // track-count short-circuit: the cache can hold regions for a track whose
        // header isn't in the track array, so track_count is not a reliable
        // existence proxy here.
        let observedProject = await cache.currentProjectIdentity()
        if case .success(let payload) = await router.route(operation: "region.get_regions"),
           let inventory = try? RegionInfo.decodeInventoryPayload(payload) {
            _ = await cache.updateRegions(
                inventory.regions.map { $0.asRegionState() },
                complete: inventory.isComplete,
                ifCurrent: observedProject
            )
        }
        let regions = await cache.getRegions().filter { $0.trackIndex == index }
        let json = encodeJSON(regions)
        return ReadResource.Result(
            contents: [.text(json, uri: uri, mimeType: "application/json")]
        )
    }

    static func readMixerStrip(
        at index: Int,
        cache: StateCache,
        uri: String,
        targetRegistry: TargetRegistry? = nil,
        router: ChannelRouter? = nil
    ) async throws -> ReadResource.Result {
        if await cache.railIdentityUncertain { return staleResource(uri) }
        // The individual endpoint bootstraps project/track issuance through the same capture as
        // the collection. Reading this first must not require a preliminary public resource read.
        let capture = await SessionPopulationObservation.capture(
            cache: cache, targetRegistry: targetRegistry, fileReader: .unavailable)
        guard let row = capture.channelStrips.firstIndex(where: { $0.trackIndex == index }) else {
            // Mixer strips are keyed by `trackIndex` (not array position), so the
            // valid set is the actual trackIndex values — possibly non-contiguous.
            return indexOutOfRangeResult(
                uri: uri,
                requestedIndex: index,
                availableIndices: capture.channelStrips.map(\.trackIndex).sorted(),
                collection: "channel strip"
            )
        }
        let strip = capture.channelStrips[row].withRowLevels
        // B2 (#11): give the single-strip read the same envelope + provenance as
        // logic://mixer, so a harness reading an individual strip gets the same
        // freshness signal instead of a bare, undated object.
        let fetchedAt = capture.mixerFetchedAt
        let (age, iso) = cacheEnvelope(fetchedAt: fetchedAt)
        let agePart = (age as? Double).map { "\($0)" } ?? "null"
        let isoPart = (iso as? String).map { "\"\($0)\"" } ?? "null"
        let dataSource = mixerDataSource(fetchedAt: fetchedAt)
        let stripJSON: String
        if capture.targetSnapshot != nil {
            var object = jsonObject(strip) as? [String: Any] ?? [:]
            guard capture.issued != nil, capture.mixerReferences != nil else {
                return staleResource(uri)
            }
            if let reference = capture.mixerReference(at: row) {
                object["mixer_strip_ref"] = reference.rawValue
            }
            stripJSON = encodeJSONObject(object)
        } else {
            stripJSON = encodeJSON(strip)
        }
        var oscFragment = ""
        if let router, let echo = await oscEcho(router: router),
           let block = oscStripEcho(echo, trackIndex: strip.trackIndex, name: strip.name) {
            oscFragment = encodeExtrasFragment(["osc_echo": block])
        }
        let json = """
            {"cache_age_sec":\(agePart),"data_source":"\(dataSource)","fetched_at":\(isoPart),"strip":\(stripJSON)\(oscFragment)}
            """
        return ReadResource.Result(
            contents: [.text(json, uri: uri, mimeType: "application/json")]
        )
    }

    /// v3.1.8 (Issue #7) — markers wrapped in cache envelope with source attribution.
    /// Markers come from cache (populated by StatePoller's hardened AX walker).
    /// Source: "ax_live" if cache populated, "default" if empty/unread.
    /// `ax_occluded` flag in the envelope flags untrusted-empty (Logic UI focus
    /// stole AX away from the arrange area mid-poll).
    /// v3.2 — wire 형식 DTO. 도메인 `MarkerState` 의 `positionSource` (camelCase) →
    /// JSON `position_source` (snake_case) 변환 + derived `is_canonical` 추가.
    /// SRP — 도메인 model 과 wire schema 책임 분리.
    private struct MarkerWireDTO: Encodable {
        let id: Int
        let name: String
        let position: String
        let positionSource: PositionSource
        let isCanonical: Bool

        enum CodingKeys: String, CodingKey {
            case id, name, position
            case positionSource = "position_source"
            case isCanonical = "is_canonical"
        }
    }

    /// Marker 배열을 wire JSON (snake_case `position_source` + derived
    /// `is_canonical`) 으로 직렬화한다.
    static func encodeMarkersWire(_ markers: [MarkerState]) -> String {
        let dtos = markers.map { m in
            MarkerWireDTO(
                id: m.id,
                name: m.name,
                position: m.position,
                positionSource: m.positionSource,
                isCanonical: m.positionSource.isCanonical
            )
        }
        return encodeJSON(dtos)
    }

    static func readMarkers(cache: StateCache, uri: String) async throws -> ReadResource.Result {
        // One actor turn: rows, their timestamp, readability and failure belong together (#1565).
        let snapshot = await cache.markerSnapshot()
        let markers = snapshot.markers
        let fetchedAt = snapshot.fetchedAt
        let axOccluded = snapshot.axOccluded
        let readable = snapshot.readable
        let attempted = snapshot.pollAttempted
        let pollFailure = snapshot.pollFailure
        let body = encodeMarkersWire(markers)
        let now = Date()
        let source = readable ? observedSource(fetchedAt: fetchedAt, now: now) : (markers.isEmpty ? "unreadable" : "cache")
        // A stable, length-prefixed projection lets mutation oracles bind a reported survivor set
        // to this independent marker-resource read without trusting a producer-supplied summary.
        let positionMultiset = markers
            .map(\.position)
            .map { "\($0.lengthOfBytes(using: .utf8)):\($0)" }
            .sorted()
            .joined()
        var extras: [String: Any] = [
            "source": source,
            "readable": readable,
            "verified_empty": readable && markers.isEmpty,
            "position_multiset": positionMultiset,
            // `false` includes a cache/unreadable result. A cached marker list cannot provide an
            // independent post-write canonicality proof, even if its stale rows happen to parse.
            "positions_canonical": readable && markers.allSatisfy { $0.positionSource == .parser },
        ]
        if !readable {
            // `readable == false` is the INITIAL value as well as a poll outcome, and the poller
            // visits markers only every fifth tick — so a read in a process's first seconds sees
            // a value nobody measured. Naming the closed Marker List window there attributes a
            // cause that was never observed: measured 2026-08-17, a read at t+4s reported
            // `marker_list_not_open` while the window was open and the channel path read it.
            //
            // The question is whether anything has TRIED, which `fetchedAt` cannot answer — it
            // advances only on a successful read, so a poll that ran and failed leaves it at
            // `.distantPast` exactly like a poll that never ran. Keying on that would have moved
            // the false attribution rather than removed it.
            extras["reason"] = attempted
                ? (pollFailure?.rawValue ?? StateCache.MarkerPollFailure.channelUnavailable.rawValue)
                : "markers_not_polled_yet"
            if pollFailure == .listNotOpen || pollFailure == .identityUnverified
                || pollFailure == .rowsUnreadable {
                extras["operation"] = "nav.get_markers"
                extras["terminal"] = true
                extras["terminal_scope"] = "mcp_request_only"
                extras["human_intervention_required"] = false
                extras["human_intervention_requests"] = 0
                extras["human_dependent_transitions"] = 0
                extras["write_attempted"] = false
                extras["safe_to_retry"] = false
                if pollFailure == .listNotOpen {
                    extras["failure_stage"] = "marker_list_not_open_for_passive_read"
                    extras["automated_alternative"] = "logic_navigate.capture_markers"
                    extras["automatic_attempts_exhausted"] = true
                } else if pollFailure == .identityUnverified {
                    extras["failure_stage"] = "marker_list_identity_unverified"
                } else {
                    extras["failure_stage"] = "marker_list_rows_unreadable"
                }
            }
        }
        let envelope = wrapWithCacheEnvelope(
            bodyJSON: body,
            fetchedAt: fetchedAt,
            axOccluded: axOccluded,
            extras: extras,
            now: now
        )
        return ReadResource.Result(
            contents: [.text(envelope, uri: uri, mimeType: "application/json")]
        )
    }

    /// Wire-format wrapper for `logic://mcu/state`. MCU LCD bytes can carry raw
    /// control characters straight from hardware SysEx decode; routing the
    /// payload through `JSONEncoder` guarantees RFC 8259-valid escaping for
    /// `\n`, `\r`, `\t`, and U+0000-U+001F — which a hand-rolled emitter missed
    /// and which could have produced unparseable JSON. The members are the
    /// Codable StateModels structs directly (audit P2 #25 — no hand-mapping).
    /// `encodeJSON` sorts keys, so the wire shape is byte-identical to the prior
    /// hand-mapped DTO (same field set, same custom date strategy).
    private struct MCUStateDTO: Encodable {
        let connection: MCUConnectionState
        let display: MCUDisplayState
    }

    static func readMCUState(cache: StateCache, uri: String) async throws -> ReadResource.Result {
        let conn = await cache.getMCUConnection()
        let display = await cache.getMCUDisplay()
        let dto = MCUStateDTO(connection: conn, display: display)
        let json = encodeJSON(dto, compact: true)
        return ReadResource.Result(
            contents: [.text(json, uri: uri, mimeType: "application/json")]
        )
    }

    static func readSystemHealth(
        cache: StateCache,
        router: ChannelRouter,
        uri: String
    ) async throws -> ReadResource.Result {
        // Delegate to SystemDispatcher for canonical source (PRD §4.3.2, T8 fix)
        let toolResult = await SystemDispatcher.handle(
            command: "health", params: [:], router: router, cache: cache
        )
        // Extract text from tool result
        let json: String
        if case .text(let text, _, _) = toolResult.content.first {
            json = text
        } else {
            json = "{}"
        }
        return ReadResource.Result(
            contents: [.text(json, uri: uri, mimeType: "application/json")]
        )
    }
}
