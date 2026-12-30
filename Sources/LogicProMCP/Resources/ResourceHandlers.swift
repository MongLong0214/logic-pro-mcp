import Foundation
import MCP

/// Handles MCP resource read requests for logic:// URIs.
struct ResourceHandlers {}

extension ISO8601DateFormatter {
    nonisolated(unsafe) static let cacheFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

extension ResourceHandlers {
    /// Catalog routing also validates paths, queries and IDs. On a cold
    /// session keep the result so a valid request need only be read once.
    static func catalogRead(uri: String) throws -> ReadResource.Result? {
        if uri == "logic://stock-plugins" || uri.hasPrefix("logic://stock-plugins/") || uri.hasPrefix("logic://stock-plugins?") {
            return try readStockPluginResource(uri: uri)
        }

        if uri == "logic://stock-instruments" || uri.hasPrefix("logic://stock-instruments/") || uri.hasPrefix("logic://stock-instruments?") {
            return try readStockInstrumentResource(uri: uri)
        }

        if uri == "logic://session-players" || uri.hasPrefix("logic://session-players/") || uri.hasPrefix("logic://session-players?") {
            return try readSessionPlayerResource(uri: uri)
        }

        if uri == "logic://workflow-plans" || uri.hasPrefix("logic://workflow-plans/") || uri.hasPrefix("logic://workflow-plans?") {
            return try readWorkflowPlanResource(uri: uri)
        }

        if uri == "logic://workflow-skills" || uri.hasPrefix("logic://workflow-skills/") || uri.hasPrefix("logic://workflow-skills?") {
            return try readWorkflowSkillResource(uri: uri)
        }

        return nil
    }

    static func hasReadRoute(_ uri: String) -> Bool {
        if uri == "logic://system/operations" || ResourceProvider.resources.contains(where: { $0.uri == uri }) {
            return true
        }
        for root in ["logic://tracks/", "logic://mixer/"] where uri.hasPrefix(root) {
            var index = uri.dropFirst(root.count)
            if root == "logic://tracks/", index.hasSuffix("/regions") {
                index = index.dropLast("/regions".count)
            }
            return Int(index) != nil
        }
        return false
    }

    /// Handle a ReadResource request by URI.
    /// `fileReader` (v3.1.8): injectable LogicProjectFileReader.Runtime for
    /// project-info, tracks, audit and cleanup-plan. Inert unless given.
    static func read(
        uri: String,
        cache: StateCache,
        router: ChannelRouter,
        targetRegistry: TargetRegistry? = nil,
        fileReader: LogicProjectFileReader.Runtime = .unavailable,
        populateColdTracks: (@Sendable () async -> Void)? = nil,
        populateColdMixer: (@Sendable () async -> Void)? = nil,
        countsAsAccess: Bool = true
    ) async throws -> ReadResource.Result {
        // Health must be side-effect free so the resource stays aligned with the tool contract.
        if uri == "logic://system/health" {
            return try await readSystemHealth(cache: cache, router: router, uri: uri)
        }
        if uri == "logic://system/operations" {
            return ReadResource.Result(contents: [
                .text(
                    encodeJSON(OperationCatalog.snapshot(), compact: true),
                    uri: uri,
                    mimeType: "application/json"
                )
            ])
        }

        if countsAsAccess { await cache.recordToolAccess() }

        if let result = try catalogRead(uri: uri) { return result }

        // hasDocument gate removed (post-hardening): the StatePoller's view
        // of "document open" can flap during normal Logic UI activity (focus
        // switches, plugin windows). Sustained-read tests showed 80/200 reads
        // erroring even when Logic clearly has a project open. Cache returns
        // empty data when state is genuinely empty — let the client distinguish
        // empty from missing rather than blanket-erroring on stale flags.

        // Handle parameterized URIs like logic://tracks/{index}/regions and logic://tracks/{index}
        if uri.hasPrefix("logic://tracks/") {
            let remainder = String(uri.dropFirst("logic://tracks/".count))
            if remainder.hasSuffix("/regions") {
                let indexStr = String(remainder.dropLast("/regions".count))
                if let index = Int(indexStr) {
                    return try await readTrackRegions(at: index, cache: cache, router: router, uri: uri)
                }
            }
            if let index = Int(remainder) {
                return try await readTracks(cache: cache, uri: uri, targetRegistry: targetRegistry,
                    fileReader: fileReader, index: index, populateColdTracks: populateColdTracks)
            }
        }

        if let populateColdMixer,
           uri == "logic://mixer" || (uri.hasPrefix("logic://mixer/") && Int(uri.dropFirst("logic://mixer/".count)) != nil),
           isPastLiveBound(await cache.mixerFetchedAt) {
            await populateColdMixer()
        }

        // logic://mixer/{strip} — individual channel strip by index.
        if uri.hasPrefix("logic://mixer/") {
            let indexStr = String(uri.dropFirst("logic://mixer/".count))
            if let index = Int(indexStr) {
                return try await readMixerStrip(
                    at: index,
                    cache: cache,
                    uri: uri,
                    targetRegistry: targetRegistry,
                    router: router
                )
            }
        }

        switch uri {
        case "logic://transport/state":
            return try await readTransportState(
                cache: cache,
                router: router,
                uri: uri,
                targetRegistry: targetRegistry
            )

        case "logic://tempo/map":
            return try await readTempoMap(router: router, uri: uri)

        case "logic://tracks":
            // #1603: before the first population the cache answers placeholders or an empty
            // list. Wait (bounded by the caller) for the first live read instead.
            // #1565: the same holds for a snapshot older than a live read: 3.20.1 refreshed only
            // the first time, and a poller cycle held up past its track walk (by a slow transport
            // read, or the idle back-off) left later reads replaying one fetch. The caller wakes
            // the background poller, whose guards still apply, and waits for its next track
            // commit; if none lands within the caller's bound, the old snapshot is answered as
            // `source: cache`.
            return try await readTracks(
                cache: cache,
                uri: uri,
                targetRegistry: targetRegistry,
                fileReader: fileReader,
                populateColdTracks: populateColdTracks
            )

        case "logic://mixer":
            return try await readMixer(cache: cache, uri: uri, targetRegistry: targetRegistry, router: router)

        case "logic://markers":
            return try await readMarkers(cache: cache, uri: uri)

        case "logic://project/info":
            if let populateColdTracks {
                let snapshot = await cache.auditSnapshot()
                let stamp = snapshot.project.lastUpdated
                if isPastLiveBound(stamp > .distantPast ? stamp : snapshot.projectFetchedAt) {
                    await populateColdTracks()
                }
            }
            return try await readProjectInfo(
                cache: cache,
                uri: uri,
                fileReader: fileReader,
                targetRegistry: targetRegistry
            )

        case "logic://project/audit":
            return try await readProjectAudit(cache: cache, uri: uri, fileReader: fileReader)

        case "logic://project/cleanup-plan":
            return try await readProjectCleanupPlan(cache: cache, uri: uri, fileReader: fileReader)

        case "logic://midi/ports":
            return try await readMIDIPorts(router: router, uri: uri)

        case "logic://mcu/state":
            return try await readMCUState(cache: cache, uri: uri)

        case "logic://library/inventory":
            return try await readLibraryInventory(uri: uri)

        default:
            throw MCPError.invalidParams("Unknown resource URI: \(uri)")
        }
    }

}
